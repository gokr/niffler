## Catalog — the live registry of components and their tools.
##
## Populated by reg.publish / reg.depart on the bus. Presence = connection;
## hard crashes are cleaned up by the supervisor matching pid → component.
## Every change is announced as ev.catalog.updated so discovery and UIs stay
## fresh; each conversation keeps its own immutable direct-tool snapshot.

import std/[algorithm, json, os, sets, strutils, tables, times]
{.push warning[Deprecated]: off.}
import std/sha1
{.pop.}
import natsnim
import ../sdk/envelope
import ../sdk/niffler/canonicaljson
export canonicaljson
import schema_validation
when defined(posix):
  import std/posix

type
  ToolReg* = object
    name*: string
    schema*: JsonNode
    component*: string

  SlashParam* = object
    name*: string
    kind*: string        ## string | bool | int | enum (default string)
    description*: string
    source*: JsonNode    ## nil or {tool, args} — completion candidates source
    default*: JsonNode   ## optional default value
    values*: seq[string] ## optional inline completion candidates (enums)

  SlashCommand* = object
    name*: string        ## command word; unique across the catalog
    description*: string
    tool*: string        ## target tool in the same component (defaults to name)
    component*: string
    params*: seq[SlashParam]

  ComponentReg* = object
    name*: string
    version*: string
    description*: string  ## the component's own one-sentence statement of
                          ## what it is for (reg.publish "description").
                          ## Optional: an older peer announces none.
    pid*: int            ## primary/compatibility PID (first live replica)
    pids*: seq[int]      ## all live replicas of this logical component
    client*: bool       ## interactive frontend (UI) — keeps an autostarted core alive
    tools*: seq[ToolReg]
    slash*: seq[SlashCommand]
    registeredAt*: float  ## epochTime of reg.publish (uptime for UIs)

  Rejection* = object
    reason*: string      ## the refusal text, as echoed on core's stdout
    at*: float           ## epochTime of the refusal

  Catalog* = ref object
    nc*: NatsConnection
    components*: Table[string, ComponentReg]
    toolIndex*: Table[string, string]   ## tool name -> component name
    slashIndex*: Table[string, string]  ## slash command name -> component name
    rejections*: Table[string, Rejection] ## recent fatal refusals: name -> reason
    ## onChange fires before ev.catalog.updated is published; the system core
    ## uses it to checkpoint the merged slash table into the store.
    onChange*: proc (cat: Catalog)
    ## ownsRoot answers "does that root belong to this harness?" — the system
    ## core wires it to its own NIF_ROOT; a session runner leaves it nil (it
    ## owns no children and must accept the system's snapshot). Nil disables
    ## the check. See the reg.publish guard for why a registration depends on
    ## it.
    ownsRoot*: proc (root: string): bool {.closure.}
    sub*: ptr natsSubscription

proc newCatalog*(nc: NatsConnection): Catalog =
  result = Catalog(nc: nc,
                   components: initTable[string, ComponentReg](),
                   toolIndex: initTable[string, string](),
                   slashIndex: initTable[string, string](),
                   rejections: initTable[string, Rejection]())
  # Core's tools are handled locally in dispatch. discover/invoke stay direct;
  # lifecycle controls remain in the full catalog as on-demand capabilities.
  let corePid = getCurrentProcessId()
  var coreReg = ComponentReg(name: "core", version: "0.1.0",
                             description: "The harness control plane: discovery " &
                             "(catalog, discover, invoke), toolset profiles, " &
                             "session control and inspection, context_status, " &
                             "and spawning/killing/removing components.",
                             pid: corePid, pids: @[corePid],
                             registeredAt: epochTime())
  coreReg.tools.add(ToolReg(name: "spawn", component: "core",
    schema: %*{
      "type": "object",
      "description": "Start a compiled component binary (optionally as identical stateless process replicas). Core waits until the component is registered in the catalog (NIF_SPAWN_WAIT_MS, default 5000) and reports ok only then; a refused registration (e.g. a tool name that already exists — names are globally unique, prefix yours) or a timeout fails the call with the catalog's reason and a bounded tail of var/logs/<name>.log, and rolls the attempt back (replicas stopped, nothing persisted), so the name is free for an immediate corrected re-spawn. To stop the logical group: core.kill (restored on next boot) or core.remove (forgotten permanently)",
      "properties": {
        "name": {"type": "string", "description": "Component name (must match its registration)"},
        "binary": {"type": "string", "description": "Path to the compiled binary (relative to the Niffler root or absolute)"},
        "args": {"type": "array", "items": {"type": "string"}, "description": "Argument vector passed to the binary; persisted across restarts and boot restore"},
        "replicas": {"type": "integer", "minimum": 1, "maximum": 16, "description": "Number of identical stateless component processes to run in the NATS queue group (default 1)"}
      },
      "required": ["name", "binary"],
      "x-harness": {"approval": "always", "onDemand": true}
    }))
  coreReg.tools.add(ToolReg(name: "kill", component: "core",
    schema: %*{
      "type": "object",
      "description": "Stop every process replica of a running logical component. It stays persisted in the store and is restored on the next boot; use remove to delete it for good",
      "properties": {"name": {"type": "string", "description": "Component name"}},
      "required": ["name"],
      "x-harness": {"approval": "always", "onDemand": true}
    }))
  coreReg.tools.add(ToolReg(name: "remove", component: "core",
    schema: %*{
      "type": "object",
      "description": "Stop every replica of a logical component and delete its persisted record — it will not be restored on the next boot",
      "properties": {"name": {"type": "string", "description": "Component name"}},
      "required": ["name"],
      "x-harness": {"approval": "always", "onDemand": true}
    }))
  coreReg.tools.add(ToolReg(name: "catalog", component: "core",
    schema: %*{
      "type": "object",
      "description": "Inspect the component catalog (list = LLM toolset)",
       "properties": {
         "op": {"type": "string",
                "enum": ["list", "schemas"]},
         "tools": {"type": "array", "items": {"type": "string"},
                   "maxItems": 16}
       },
      "required": ["op"],
      "x-harness": {"onDemand": true}
    }))
  coreReg.tools.add(ToolReg(name: "status", component: "core",
    schema: %*{
      "type": "object",
      "description": "Report the live set of components the supervisor is running and their health. Source of truth is the supervisor (process state), cross-referenced with the catalog. Corresponds to the UI's Live components view.",
      "properties": {},
      "x-harness": {"onDemand": true}
    }))
  coreReg.tools.add(ToolReg(name: "doctor", component: "core",
    schema: %*{
      "type": "object",
      "description": "Machine-readable one-shot health report: bus and store reachability, llm availability (component registered + active provider/model), systemprompt component presence, catalog size, conversation count, plus a self-test fan-out — every component that registers the standard selftest tool (docs/WIRE.md) is asked to check itself and its checks are collected here, with the components that register none listed under selftestMissing (coverage, not a failure). All probes are read-only (deep lsp selftest spawns real language servers against throwaway fixtures). Use it to diagnose a harness before debugging anything else, or from scripts/CI as a cheap liveness gate.",
      "properties": {
        "deep": {"type": "boolean", "description": "Thorough mode: components run live end-to-end probes (lsp boots every configured language server). Slower — minutes are normal"},
        "ask": {"type": "boolean", "description": "After producing the report, ask the conversation's LLM to interpret it. The report is appended as a user message; default false"}
      },
      # The tool's own transport budget, and deliberately generous. The fan-out
      # is SEQUENTIAL (core serves one call at a time) with a per-component
      # timeout, so a quick pass can legitimately take 10s per component and a
      # deep pass 120s (lsp boots every configured language server). Declaring
      # it is what makes the number discoverable: catalog {op: components}
      # publishes it as toolTimeouts, and a client that awaits this call
      # directly — a slash command is exactly that — must wait for it instead
      # of applying the control-plane norm. Without it, `/doctor` reported
      # "core.doctor: context deadline exceeded" after 10s while core was still
      # collecting self tests, which reads as a broken doctor.
      "x-harness": {"onDemand": true, "timeoutMs": 240000}
    }))
  # NO slash declaration for `doctor`, deliberately. niffler-tui hosts it as a
  # built-in (/doctor), and a declaration with the same name would be shadowed
  # silently (docs/WIRE.md: built-ins win) — dead weight nobody can see. The
  # component-side surface earns its place only when it adds something a
  # built-in does not: parsing the command line, completing an argument from a
  # tool, and working in a UI that has no builtin. `/doctor` does none of that
  # (two booleans, one render), so the builtin is the whole surface. Its
  # `x-harness.timeoutMs` and its description are what a client needs — both
  # live on the tool above.
  coreReg.tools.add(ToolReg(name: "prompt_preview", component: "core",
    schema: %*{
      "type": "object",
      "description": "Inspect the composed request context of a conversation without sending anything: where the system prompt came from (component vs minimal fallback), which project context files feed it, the frozen direct tool names, schemas discovered so far, any frozen tool allowlist, and message/token counts. Read-only provenance for debugging prompt or tool-selection problems. Called without sessionId (or with an empty one) it answers about the CURRENT session. Never sends a request and never mutates anything.",
      "properties": {
        "sessionId": {"type": "string",
                      "description": "Conversation id (conv-*). Omit or leave empty to preview the current session"}
      },
      "x-harness": {"onDemand": true}
    }))
  coreReg.tools.add(ToolReg(name: "conversation_list", component: "core",
    schema: %*{
      "type": "object",
      "description": "List this harness's conversations, newest first: id, title, when it started, the model that answered it, its message count and its workspace. Use it to DISCOVER what work has been done here before searching it — context_recall {mode: \"search\", scope: \"all\"} finds text but cannot tell you which conversations exist. Then read one with session_info, or search it with context_recall.",
      "properties": {
        "limit": {"type": "integer", "minimum": 1, "maximum": 200,
                  "description": "How many to return, newest first (default 20)"},
        "workspace": {"type": "string",
                      "description": "Only conversations whose workspace is this path (a repo or worktree); omit for every conversation. Matches the stored cwd, so a worktree's conversations are distinct from its primary's"},
        "after": {"type": "string",
                  "description": "Cursor: return conversations older than this id (from a previous reply's `nextAfter`)"}
      },
      "x-harness": {"onDemand": true, "effect": "read", "replay": "safe"}
    }))
  coreReg.tools.add(ToolReg(name: "session_branch", component: "core",
    schema: %*{
      "type": "object",
      "description": "Client-only: branch a conversation at a completed-turn boundary — create a NEW root conversation whose history is the replay-valid prefix of the source up to that turn (no model call, no token spend). The derived conversation continues like any other and can be branched again; its provenance is recorded in sessionmeta.origin and reported by session_info.",
      "properties": {
        "sessionId": {"type": "string", "description": "The conversation to branch FROM (conv-*)"},
        "from": {"type": ["integer", "string"],
                 "description": "The completed-turn boundary to cut at: a 1-based completed-turn ordinal, or a message id that ENDS a completed turn. Omit for the newest completed turn."},
        "title": {"type": "string", "description": "Optional title for the derived conversation (default: the source's title)"},
        "cwd": {"type": "string", "description": "If provided, must match the source workspace"},
        "model": {"type": "string"}, "provider": {"type": "string"},
        "thinking": {"type": "string"}, "toolset": {"type": "string"},
        "profile": {"type": "string", "description": "Optional toolset name for the derived conversation (resolved on its first call, frozen there)"}
      },
      "required": ["sessionId"],
      # HIDDEN client tool, like `session` and `agent_fork` (issue #67 asks
      # for the decision to be explicit). Branching rewinds a CONVERSATION and
      # creates a new root one: that is a human/client operation on their own
      # history, reached over svc.core.call exactly like `session`. A model
      # does not need it (it cannot start a turn in a new conversation without
      # the client opening it) and letting it fork other conversations would
      # rewrite the human's conversation list for no model-side benefit.
      "x-harness": {"hidden": true, "writes": {"none": true},
                    "effect": "write"}
    }))
  coreReg.tools.add(ToolReg(name: "session_info", component: "core",
    schema: %*{
      "type": "object",
      "description": "Summarize a conversation: id, title, model, thinking effort, context window and token usage, message counts by role. Without sessionId: the current conversation. With an id: that conversation (enumerate stored ones with conversation_list).",
      "properties": {
        "sessionId": {"type": "string",
                      "description": "Conversation id (conv-*). Omit or leave empty to summarize the current session"}
      },
      "x-harness": {"onDemand": true}
    }))
  coreReg.tools.add(ToolReg(name: "context_status", component: "core",
    schema: %*{
      "type": "object",
      "description": "Inspect context pressure or explain missing history: window, last persisted tokens used (not a live request measurement), shared warning/trim thresholds, lossy trim watermark and recall ref, compaction failure attribution, installed projection coverage, and retained compaction-input metadata. Omit sessionId during a turn to inspect the CURRENT conversation. Read-only; never compacts or retries. Retained inputs may be stale or still in flight, not necessarily retryable. Store reads are not an atomic snapshot.",
      "properties": {
        "sessionId": {"type": "string",
                      "description": "Conversation id (conv-*). Omit or leave empty to report the current session"}
      },
      "x-harness": {"onDemand": true, "effect": "read", "replay": "safe"}
    }))
  coreReg.tools.add(ToolReg(name: "discover", component: "core",
    schema: %*{
      "type": "object",
      # Read-only introspection, and it MUST say so: a session runner forwards
      # core tools through the dispatch gate, and without the read effect the
      # WRITE default gave `discover` an opaque claim over the whole
      # conversation workspace — a plain discovery call then refused every
      # writer in that workspace (and was refused by them) while it ran, with
      # the refusal naming core's own tool. Observed live: conversation A's
      # `discover` blocked by conversation B's `bash`, both in one tree.
      #
      # ONLY the effect is declared: discover is a DIRECT tool (no onDemand),
      # and adding onDemand here would drop it from every conversation's frozen
      # toolset — a different, much larger change than this fix.
      "x-harness": {"effect": "read", "replay": "safe"},
      "description": "Find capabilities: no query lists component routing hints; component lists tool summaries. For exact schemas use discover {tools:[name]}, then invoke.",
      "properties": {
        "query": {"type": "string", "description": "Case-insensitive keywords (word-AND)"},
        "component": {"type": "string", "description": "Component tool summaries"},
        "limit": {"type": "integer", "minimum": 0, "maximum": 200,
                  "description": "Max summaries (0 = all)"},
        "after": {"type": "string", "description": "Page cursor: copy nextAfter"},
        "tools": {"type": "array", "items": {"type": "string"}, "maxItems": 16,
                  "description": "Exact tool names for full schemas; empty = omitted"}
      }
    }))
  coreReg.tools.add(ToolReg(name: "invoke", component: "core",
    schema: %*{
      "type": "object",
      "description": "Call a discovered tool with its schema-matching arguments. Target approval and timeout apply.",
      "properties": {
        "tool": {"type": "string", "description": "Exact discovered tool name"},
        "arguments": {"type": "object", "description": "Target arguments, unchanged"},
        "sticky": {"type": "boolean", "description": "Add to direct tools after success (prefix change)"}
      },
      "required": ["tool", "arguments"]
    }))
  coreReg.tools.add(ToolReg(name: "toolset", component: "core",
    schema: %*{
      "type": "object",
      "description": "Named toolsets: persistent selector lists resolved into a conversation's direct toolset at its first turn. ops: list (with resolved size estimate), get, save, delete. Selectors: component name, component.tool, -name to exclude; unresolvable names are skipped and reported.",
      "properties": {
        "op": {"type": "string", "enum": ["list", "get", "save", "delete"], "description": "Operation"},
        "name": {"type": "string", "description": "Toolset name (get/save/delete)"},
        "tools": {"type": "array", "items": {"type": "string"}, "description": "save: selector list applied on top of the fundamental direct set"},
        "note": {"type": "string", "description": "save: what the toolset is for"}
      },
      "required": ["op"],
      "x-harness": {"onDemand": true}
    }))
  # The pre-rename tool name stays REGISTERED and routed: a released TUI (and
  # any script) calls "profile", and the store holds docs saved under that
  # name. Deprecated, not removed — the alias is how the rename ships without
  # a synchronization window. See the routing in dispatch.nim.
  coreReg.tools.add(ToolReg(name: "profile", component: "core",
    schema: %*{
      "type": "object",
      "description": "Deprecated alias for the toolset tool (pre-rename name); use toolset.",
      "properties": {
        "op": {"type": "string", "enum": ["list", "get", "save", "delete"]},
        "name": {"type": "string"},
        "tools": {"type": "array", "items": {"type": "string"}},
        "note": {"type": "string"}
      },
      "required": ["op"],
      "x-harness": {"onDemand": true, "hidden": true}
    }))
  coreReg.tools.add(ToolReg(name: "session", component: "core",
    schema: %*{
      "type": "object",
      "description": "Run one conversation turn or update its selection (used by UIs)",
      "properties": {
        "sessionId": {"type": "string"},
        "content": {"type": "string"},
        "attachments": {"type": "array", "maxItems": 8,
          "description": "Dropped images for this turn: an array of {type:\"image\", name?, mimeType, data (base64), width?, height?}. Validated in core (MIME allowlist checked against the magic bytes, 4MB per image, 4.5MB per turn, max 8); a refusal fails the call and persists nothing. Attachments ARE content: a call with images and no content runs a turn. Pixels are stored apart from the message (kind \"attachment\") so resume and list stay under the bus payload limit; the provider request gets text plus image_url parts, newest-first within NIF_ATTACH_BUDGET."},
        "title": {"type": "string", "description": "Rename the conversation (shown in session lists); non-empty updates the title, empty/absent leaves it"},
        "provider": {"type": "string", "description": "Conversation provider pin (stored nickname); empty clears it back to the harness-global default. A non-empty model pins the provider it resolves under when this is absent, so model and provider always travel together"},
        "model": {"type": "string", "description": "Conversation model override; empty clears it"},
        "thinking": {"type": "string", "enum": ["none", "minimal", "low", "medium", "high", "xhigh", "max"],
                     "description": "Per-conversation thinking effort forwarded to the LLM as reasoning_effort; empty clears it (provider default). `none` is explicit no-reasoning and is distinct from empty, which means the provider's default; the rest run shallow to deepest. Which levels a model actually takes varies - models_list carries the advisory reasoning_efforts list, and a rejected level is retried once without the field rather than failing the turn"},
        "cwd": {"type": "string", "description": "Conversation workspace inside NIF_ROOT; immutable after creation"},
        "toolset": {"type": "string", "description": "Named toolset resolved into the direct toolset when the conversation is first built; ignored on resume (the snapshot is byte-stable)"},
        "profile": {"type": "string", "description": "Deprecated alias for toolset (pre-rename name); accepted on the first call only, exactly like toolset"},
        "agent": {"type": "string", "description": "Birth-only named agent definition (store kind agent). Supplies persona, toolset, model, thinking, cwd and budgets; explicit arguments win. Definitions cannot grant auto approvals."},
        "persona": {"type": "string", "description": "Named persona (store kind 'persona'): an identity document resolved into the system prompt when the conversation is first built, and recorded in the header beside it. Birth-only like profile — ignored on resume, because a conversation's prompt prefix is frozen. Editing the persona document never rewrites a live conversation; start a new one to pick up the change."},
        "notice": {"type": "object", "description": "Runtime machinery marker, set by components rather than clients: {kind: \"heartbeat\", id} runs a scheduled turn (components/heartbeat; the id must name a heartbeat record, budgeted per day). Clients that hand-roll one are refused."},
        "admission": {"type": "object",
                      "description": "Durable admission (docs/WIRE.md): {key, policyVersion?} makes this turn idempotent. The runner records the key with the normalized birth settings and their digest BEFORE any turn starts, so an exact retry returns the existing acceptance or terminal receipt and runs nothing, the same key with different work is refused, and a record left running refuses rather than executing twice. Used by delegating requesters that cannot tell a lost reply from a turn that never started; ordinary turns omit it."},
        "stop": {"type": "boolean", "description": "Cancel a RUNNING turn from another process: publishes the same __cancel control a UI emits on the runner's steer channel (the flag is raised between rounds; an in-flight tool finishes first). The reply reports that the request was SENT, not that the turn ended — confirm the outcome from the record. This is the surface a delegating harness uses, since it has no bus connection to the peer."},
        "wake": {"type": "boolean", "description": "Wake a dormant conversation: run a turn that folds pending background-settlement notices in, so a parent learns its subagents finished without the human asking. Declined (no turn) when wakes are disabled via NIF_AGENT_WAKES=0, when the consecutive-wake budget (NIF_AGENT_WAKES, default 3) is spent, or when nothing is pending. Used by the agent component, not UIs."},
        "discovery": {"type": "object", "description": "Per-call discovery projection passed to the discover tool ({include?, exclude?, components?}); presence of the key replaces the turn's default projection. The handler honours it; the argument was omitted from this schema (A124 — UIs sent it schemaless)"},
        "tools": {"type": "array", "items": {"type": "string"}, "maxItems": 16,
                  "description": "Per-conversation tool allowlist frozen at first call (the header carries it); empty/absent leaves the fundamental direct set"},
        "maxRounds": {"type": "integer", "minimum": 1,
                      "description": "Per-turn LLM round budget (frozen at first call with the value 1..NIF_MAX_TURN_ROUNDS); ignored on resume"},
        "maxCalls": {"type": "integer", "minimum": 1, "maximum": 500,
                     "description": "Per-turn total tool-dispatch budget (frozen at first call); ignored on resume"},
        "maxTokens": {"type": "integer", "minimum": 1,
                      "description": "Per-turn cumulative token budget (frozen at first call); ignored on resume"}
      },
      "required": ["sessionId"],
      "x-harness": {"hidden": true}
    }))
  coreReg.tools.add(ToolReg(name: "activity_list", component: "core",
    schema: %*{
      "type": "object",
      "description": "Latest durable completion per conversation. Page the entire snapshot on reconnect; after is a session-id page cursor, NOT an incremental completion cursor. No acknowledgement side effects.",
      "properties": {
        "after": {"type": "string"},
        "limit": {"type": "integer", "minimum": 1, "maximum": 1000}
      },
      "x-harness": {"hidden": true, "effect": "read", "replay": "safe"}
    }))
  coreReg.tools.add(ToolReg(name: "admission_get", component: "core",
    schema: %*{
      "type": "object",
      "description": "Read one durable task admission (the worker-side idempotency receipt a delegated turn was started under) by its session and the requester's key. Returns the normalized birth-policy digest, the lifecycle state (accepted = provably not started, running = a turn may have started, settled = this activation's terminal receipt with turnId, outcome and usage) and the receipt itself. An unknown admission is not success or failure; read-only, never starts or resumes work.",
      "properties": {
        "session": {"type": "string", "description": "Conversation the admitted turn runs in"},
        "key": {"type": "string", "description": "The requester-chosen admission key, exactly as submitted"}
      },
      "required": ["session", "key"],
      "x-harness": {"onDemand": true, "effect": "read", "replay": "safe"}
    }))
  coreReg.tools.add(ToolReg(name: "session_prepare", component: "core",
    schema: %*{
      "type": "object",
      "description": "Ensure a conversation's session runner is alive and return its direct call subject, without running a turn. Used by components that drive subagent sessions mid-turn (core's session tool would forward the call and the busy runner would refuse it).",
      "properties": {"sessionId": {"type": "string"}},
      "required": ["sessionId"],
      "x-harness": {"hidden": true}
    }))
  coreReg.tools.add(ToolReg(name: "sandbox_inherit", component: "core",
    schema: %*{
      "type": "object",
      "description": "Snapshot a parent conversation's sandbox policy into a child at birth. Core owns policy storage and revisioning, so a component asks rather than duplicating the rule. Birth path only; the child's own control path cannot widen what it received.",
      "properties": {
        "parent": {"type": "string", "description": "Conversation whose effective policy is copied"},
        "sessionId": {"type": "string", "description": "The child conversation being created"},
        "workspace": {"type": "string", "description": "The child's workspace, added as a root so an inherited policy is usable in a different tree"}
      },
      "required": ["parent", "sessionId"],
      "x-harness": {"hidden": true}
    }))
  coreReg.tools.add(ToolReg(name: "ui", component: "core",
    schema: %*{
      "type": "object",
      "description": "Interactive-client registry: register a client UUID, renew its lease, claim/release conversations, query the owner. Core assigns display numbers ('Niffler 1', 'Niffler 2', ...). Coordination between cooperating UIs, not authentication.",
      "properties": {
        "op": {"type": "string", "enum": ["register", "renew", "release", "claim", "release_session", "owner"]},
        "ui": {"type": "string", "description": "Client UUID (register/renew/release/claim/release_session)"},
        "session": {"type": "string", "description": "Conversation id (claim/release_session/owner)"}
      },
      "required": ["op"],
      "x-harness": {"hidden": true}
    }))
  result.components["core"] = coreReg
  for t in coreReg.tools:
    result.toolIndex[t.name] = "core"
  var sub: ptr natsSubscription
  let st = natsConnection_SubscribeSync(addr sub, nc.conn, "reg.>".cstring)
  if not checkStatus(st):
    raise newException(IOError, "subscribe reg.>: " & getErrorString(st))
  result.sub = sub

proc normalizeToolSchema*(schema: JsonNode): JsonNode =
  ## Drop invalid/missing root fields from a component-registered schema.
  ## OpenAI tool calling requires parameters to be a JSON Schema of
  ## 'type:"object"'. Components (especially LLM-authored Go ones) routinely
  ## omit 'type'; normalize here so *every* catalog read — the LLM tools
  ## parameter, ev.catalog.updated, a store-resume rebuild — is already valid.
  if schema == nil or schema.kind != JObject:
    return %*{"type": "object", "properties": {}}
  result = schema
  if result{"type"} == nil or result{"type"}.kind == JNull or
      result{"type"}.getStr("").len == 0:
    result["type"] = %"object"
  if result{"properties"} == nil or result{"properties"}.kind != JObject:
    result["properties"] = %*{}

proc schemaFingerprint*(schema: JsonNode): string =
  ## SHA-1 is an identity checksum here, not a security boundary.
  result = $secureHash(canonicalJson(normalizeToolSchema(schema)))

proc isHidden*(schema: JsonNode): bool
proc toolSchema*(cat: Catalog, tool: string): JsonNode

proc selectedSchemas*(cat: Catalog, requested: JsonNode): JsonNode =
  ## Return a deterministic, bounded schema snapshot for typed Fabric runs.
  if requested == nil or requested.kind != JArray or requested.len == 0:
    return %*{"error": "catalog schemas needs a non-empty tools array"}
  if requested.len > 16:
    return %*{"error": "catalog schemas returns at most 16 tools"}
  var names: seq[string]
  var seen = initHashSet[string]()
  for node in requested:
    if node.kind != JString or node.getStr("").len == 0:
      return %*{"error": "catalog schema names must be non-empty strings"}
    let name = node.getStr("")
    if name notin seen:
      seen.incl(name)
      names.add(name)
  names.sort()
  var tools = newJArray()
  for name in names:
    let owner = cat.toolIndex.getOrDefault(name)
    let schema = cat.toolSchema(name)
    if owner.len == 0 or schema == nil or schema.isHidden():
      return %*{"error": "one or more requested tools are not available"}
    let normalized = normalizeToolSchema(schema).copy()
    let boundsError = validateSchemaBounds(normalized)
    if boundsError.len > 0:
      return %*{"error": "tool schema is not available: " & boundsError}
    let reg = cat.components[owner]
    tools.add(%*{"name": name, "component": owner, "version": reg.version,
                 "schema": normalized,
                 "fingerprint": schemaFingerprint(normalized)})
    if ($(%*{"tools": tools})).len > 512_000:
      return %*{"error": "catalog schema snapshot exceeds 512000 bytes"}
  result = %*{"tools": tools}

proc isHidden*(schema: JsonNode): bool =
  schema != nil and schema{"x-harness"}{"hidden"}.getBool(false)

proc isOnDemand*(schema: JsonNode): bool =
  schema != nil and schema{"x-harness"}{"onDemand"}.getBool(false)

proc sortedTools(cat: Catalog): seq[ToolReg] =
  for comp in cat.components.values:
    for tool in comp.tools:
      result.add(tool)
  result.sort(proc(a, b: ToolReg): int = cmp(a.name, b.name))

proc sortedComponentNames*(cat: Catalog): seq[string] =
  for name in cat.components.keys:
    result.add(name)
  result.sort()

proc promptTools*(cat: Catalog): JsonNode =
  ## Direct, non-hidden tools as stable [{name, schema}] for LLM requests.
  result = newJArray()
  for tool in cat.sortedTools():
    if tool.schema.isHidden() or tool.schema.isOnDemand():
      continue
    result.add(%*{"name": tool.name,
                  "schema": normalizeToolSchema(tool.schema)})

proc resolveProfile*(cat: Catalog, base: JsonNode,
                     selectors: seq[string]): tuple[direct, missing: JsonNode] =
  ## Expand named tool-profile selectors against the live catalog.
  ## base is the fundamental direct set (promptTools); selectors, in order:
  ## "comp" (every non-hidden tool of that component), "comp.tool" (one
  ## exact tool) and "-name" (exclude — may trim the base or an earlier
  ## add). Selectors that resolve to nothing are reported in `missing`
  ## with no unknown/hidden distinction — same name-free rule as invoke,
  ## so a profile cannot become a hidden-name oracle. Output is
  ## name-sorted: the same catalog state always resolves to the same
  ## byte-identical direct set, and profiles are resolved exactly once
  ## per conversation (first turn), frozen thereafter.
  var schemas = newJObject()   # name -> {component, schema}
  if base != nil and base.kind == JArray:
    for tool in base:
      let name = tool{"name"}.getStr("")
      if name.len > 0:
        schemas[name] = %*{"component": cat.toolIndex.getOrDefault(name),
                           "schema": tool{"schema"}}
  var missing = newJArray()
  var excluded: seq[string]
  for sel in selectors:
    if sel.len == 0: continue
    if sel[0] == '-':
      excluded.add(sel[1 ..^ 1])
    elif sel.contains('.'):
      let parts = sel.split('.')
      let name = parts[^1]
      let schema = cat.toolSchema(name)
      if schema == nil or schema.isHidden() or
          cat.toolIndex.getOrDefault(name) != parts[0]:
        missing.add(%sel)
      else:
        schemas[name] = %*{"component": cat.toolIndex.getOrDefault(name),
                           "schema": normalizeToolSchema(schema)}
    elif cat.components.hasKey(sel):
      for tool in cat.components[sel].tools:
        if not tool.schema.isHidden():
          schemas[tool.name] = %*{"component": sel, "schema": tool.schema}
    else:
      missing.add(%sel)
  result.missing = missing
  for name in excluded:
    if schemas.hasKey(name): delete(schemas, name)
  var names: seq[string]
  for name in schemas.keys: names.add(name)
  names.sort()
  result.direct = newJArray()
  for name in names:
    var entry = schemas[name]
    entry["name"] = %name
    result.direct.add(entry)

proc profileTokens*(direct: JsonNode): int =
  ## Rough prompt cost of a resolved direct set: ~4 serialized chars per
  ## token plus fixed per-tool overhead. Good enough for the budget
  ## guardrail and profile listings; the exact number shows up in
  ## ev.session.<id>.context usage once the conversation runs.
  if direct == nil or direct.kind != JArray: return 0
  for tool in direct:
    result += ($(tool{"schema"})).len div 4 + 16

proc shortDescription(schema: JsonNode, cap = 200): string =
  result = schema{"description"}.getStr("").splitWhitespace().join(" ")
  # A declared hint wins: it is the routing sentence the component wants read
  # first, and it is not a truncation of the doc comment.
  let declared = schema{"x-harness"}{"hint"}.getStr("").splitWhitespace().join(" ")
  if declared.len > 0:
    result = declared
  if result.len > cap:
    # Snap the cut to a UTF-8 boundary: descriptions can contain CJK text
    # (e.g. a localized tool doc comment), and a split rune would make the
    # hint JSON invalid.
    var cut = cap - 3
    while cut > 0 and (result[cut].uint8 and 0xC0) == 0x80:
      dec cut
    result = result[0 ..< cut] & "..."

proc toolHint(tool: ToolReg): JsonNode =
  %*{"name": tool.name, "description": shortDescription(tool.schema)}

proc declaredHint(schema: JsonNode): string =
  ## A component may state its own routing sentence in the schema. It is used
  ## verbatim: for a component whose choice is between shapes (fabric: one-shot
  ## batch vs long-lived guest; agent: spawn vs run vs continue) the tools' own
  ## doc comments cannot carry that, and 65 MCP tools certainly cannot.
  schema{"x-harness"}{"hint"}.getStr("").splitWhitespace().join(" ")

proc wordHits(words: seq[string], text: string): int =
  ## How many query words occur — the approximate fallback's rank when no
  ## haystack satisfies the primary word-AND contract.
  for w in words:
    if text.contains(w): inc result

proc anyWordIn(words: seq[string], text: string): bool =
  words.len == 0 or wordHits(words, text) > 0

proc keywordsOf(schema: JsonNode): seq[string] =
  ## `x-harness.keywords` (a string array): the words a model is likely to
  ## search with, declared by the component, never shown. Same declaration
  ## pattern as `derivable`/`releaseHints` — core names no tool.
  let v = schema{"x-harness"}{"keywords"}
  if v != nil and v.kind == JArray:
    for item in v:
      if item.kind == JString and item.getStr("").len > 0:
        result.add item.getStr("").toLowerAscii()

proc searchText(tool: ToolReg, component, componentDescription = ""): string =
  ## The one haystack `discover` matches against: tool name, description, the
  ## declared `x-harness.hint` (the routing sentence — searchable, not only
  ## displayed), declared keywords, and the owning component's name (so a
  ## query naming the component reaches its tools even when the tool name
  ## does not repeat it).
  result = tool.name.toLowerAscii() & " " &
    tool.schema{"description"}.getStr("").toLowerAscii() & " " &
    component.toLowerAscii()
  if componentDescription.len > 0:
    result &= " " & componentDescription.toLowerAscii()
  let hint = declaredHint(tool.schema)
  if hint.len > 0: result &= " " & hint.toLowerAscii()
  for kw in keywordsOf(tool.schema): result &= " " & kw

proc allWordsIn(words: seq[string], text: string): bool =
  ## Every whitespace-separated query word must appear in the haystack.
  ## Models search with keyword phrases ("mechanical fan-out") that rarely
  ## occur verbatim in descriptions — bench evidence (t13): a two-word
  ## query missed fabric entirely and the fallback was a 19KB empty-query
  ## catalog dump. Word-AND keeps single-word behavior identical.
  if words.len == 0: return true
  for w in words:
    if not text.contains(w): return false
  return true

const registryHintCount = 3
  ## Registry lines carry at most this many when-to-use sentences per
  ## component; the rest is a count, because a 65-tool MCP server listed even
  ## by name costs kilobytes on every call (measured: 9KB names-only for 201
  ## tools, 40KB with descriptions).

const registryBudgetBytes = 6000
  ## Hard ceiling for each registry page, including cursor metadata.

proc visibleTools(reg: ComponentReg): seq[ToolReg] =
  for tool in reg.tools:
    if not tool.schema.isHidden():
      result.add(tool)
  result.sort(proc(a, b: ToolReg): int = cmp(a.name, b.name))

proc componentLine(reg: ComponentReg, hintCount = registryHintCount,
                   hintCap = 110): JsonNode =
  ## One registry line per component: what it is, how much of it there is, and
  ## a few when-to-use sentences — the routing signal the roster in the
  ## system prompt used to carry, but fetched on demand instead of re-sent in
  ## every request prefix.
  let tools = visibleTools(reg)
  var onDemandCount = 0
  for tool in tools:
    if tool.schema.isOnDemand(): inc onDemandCount
  result = %*{"name": reg.name, "version": reg.version,
              "tools": tools.len, "onDemand": onDemandCount,
              "direct": tools.len - onDemandCount}
  if reg.description.len > 0: result["description"] = %reg.description
  if hintCount == 0:
    return
  var declared: seq[ToolReg] = @[]
  var derived: seq[ToolReg] = @[]
  for tool in tools:
    if tool.schema.isOnDemand():
      if declaredHint(tool.schema).len > 0: declared.add(tool)
      else: derived.add(tool)
  # A component's own statements come first, then its tools in name order.
  var picked: seq[ToolReg] = declared
  for tool in derived:
    if picked.len >= hintCount: break
    picked.add(tool)
  if picked.len > hintCount: picked.setLen(hintCount)
  var hints = newJArray()
  for tool in picked:
    hints.add(%*{"tool": tool.name,
                 "hint": shortDescription(tool.schema, hintCap)})
  if hints.len > 0:
    result["hints"] = hints
    result["more"] = %max(0, onDemandCount - hints.len)

proc componentSummary(reg: ComponentReg, words: seq[string],
                      limit = 0, approximate = false): JsonNode =
  ## exact (default): every query word must match, today's behaviour.
  ## approximate: ANY word may match, ranked by how many query words hit, so a
  ## natural-language query gets a ranked list instead of an empty result;
  ## `discover` falls back to it only when the exact search found nothing.
  let componentMatches =
    if approximate: anyWordIn(words, reg.name.toLowerAscii())
    else: allWordsIn(words, reg.name.toLowerAscii())
  var direct: seq[tuple[name: string, node: JsonNode]] = @[]
  var onDemand: seq[tuple[name: string, node: JsonNode]] = @[]
  var tools: seq[ToolReg] = @[]
  for tool in reg.tools:
    tools.add(tool)
  tools.sort(proc(a, b: ToolReg): int = cmp(a.name, b.name))
  for tool in tools:
    if tool.schema.isHidden():
      continue
    let haystack = searchText(tool, reg.name, reg.description)
    let toolMatches =
      if approximate: anyWordIn(words, haystack)
      else: allWordsIn(words, haystack)
    if not (componentMatches or toolMatches):
      continue
    let hint = toolHint(tool)
    if tool.schema.isOnDemand():
      onDemand.add (tool.name, hint)
    else:
      direct.add (tool.name, hint)
  if direct.len == 0 and onDemand.len == 0:
    return nil
  if approximate:
    # Rank by query-word hits (the component name already counted as one when
    # it matched), ties by the existing name order: deterministic.
    proc hitScore(name: string): int =
      let tool = block:
        var found: ToolReg
        for t in reg.tools:
          if t.name == name: found = t; break
        found
      max(wordHits(words, searchText(tool, reg.name, reg.description)),
          (if componentMatches: 1 else: 0))
    proc byScore(a, b: tuple[name: string, node: JsonNode]): int =
      result = cmp(hitScore(b.name), hitScore(a.name))
      if result == 0: result = cmp(a.name, b.name)
    direct.sort(byScore)
    onDemand.sort(byScore)
  if limit > 0:
    # `component` + `query` filters inside a component; without a bound, one
    # MCP server answers with dozens of tools and kilobytes of descriptions.
    if direct.len > limit:
      direct = direct[0 ..< limit]
    if onDemand.len > limit:
      onDemand = onDemand[0 ..< limit]
  var d = newJArray()
  for entry in direct: d.add entry.node
  var od = newJArray()
  for entry in onDemand: od.add entry.node
  result = %*{"name": reg.name, "version": reg.version,
              "direct": d, "onDemand": od}
  if reg.description.len > 0: result["description"] = %reg.description

proc registryAnswer(cat: Catalog, after: string): JsonNode =
  ## Sorted capability pages only (the administrative catalog is unchanged).
  ## Spend on one routing hint per on-demand component before extra hints.
  ## Reduce density first, then page; nextAfter is the last component name,
  ## resumed exclusively with discover {after: nextAfter} on the live catalog.
  var names: seq[string]
  for name in cat.sortedComponentNames():
    if name > after and visibleTools(cat.components[name]).len > 0:
      names.add(name)
  for density in [(registryHintCount, 110), (1, 110), (1, 60)]:
    var components = newJArray()
    for name in names:
      components.add(componentLine(cat.components[name], density[0], density[1]))
    result = %*{"components": components, "count": components.len}
    if ($result).len <= registryBudgetBytes:
      return
  var components = newJArray()
  for i, name in names:
    let line = componentLine(cat.components[name], 1, 60)
    var candidate = components.copy()
    candidate.add(line)
    var page = %*{"components": candidate, "count": candidate.len}
    if i < names.high:
      page["hasMore"] = %true
      page["nextAfter"] = %name
    if ($page).len > registryBudgetBytes:
      if components.len == 0:
        return %*{"error": "component routing entry exceeds registry budget"}
      return result
    components = candidate
    result = page

proc discover*(cat: Catalog, args: JsonNode): JsonNode =
  ## Return deterministic component hints or selected non-hidden schemas.
  let component = args{"component"}.getStr("").strip()
  let requested = args{"tools"}
  if component.len == 0:
    if requested != nil and requested.kind != JNull and
        not (requested.kind == JArray and requested.len == 0):
      # Tool-name lookup across ALL components: callers often know the tool
      # name but not which component owns it (observed in bench: models
      # repeatedly passed tools without a component and got a bare error).
      if requested.kind != JArray:
        return %*{"error": "discover tools must be an array"}
      if requested.len > 16:
        return %*{"error": "discover returns at most 16 tool schemas"}
      var names: seq[string] = @[]
      for node in requested:
        if node.kind != JString or node.getStr("").len == 0:
          return %*{"error": "discover tool names must be non-empty strings"}
        let name = node.getStr("")
        if name notin names:
          names.add(name)
      names.sort()
      var schemas = newJArray()
      var notFound = newJArray()
      for name in names:
        let owner = cat.toolIndex.getOrDefault(name)
        var found = false
        if owner.len > 0:
          for tool in cat.components[owner].tools:
            if tool.name == name and not tool.schema.isHidden():
              schemas.add(%*{"name": tool.name, "component": owner,
                             "schema": normalizeToolSchema(tool.schema)})
              found = true
              break
        if not found:
          notFound.add(%name)
      if schemas.len == 0:
        return %*{"error": "one or more requested tools are not discoverable"}
      result = %*{"tools": schemas}
      if notFound.len > 0:
        result["notFound"] = notFound
      return result
    let query = args{"query"}.getStr("").strip().toLowerAscii()
    let words = query.split(Whitespace)
    if query.len == 0:
      return registryAnswer(cat, args{"after"}.getStr(""))
    var components = newJArray()
    for name in cat.sortedComponentNames():
      let summary = componentSummary(cat.components[name], words)
      if summary != nil:
        components.add(summary)
    result = %*{"components": components, "count": components.len}
    if components.len == 0:
      # Approximate fallback: ANY word may match, ranked by hit count. Only
      # reached when the exact word-AND search found nothing, so a precise
      # query keeps today's behaviour and a natural-language question
      # ("recover old history") gets a ranked list instead of a dead end.
      for name in cat.sortedComponentNames():
        let summary = componentSummary(cat.components[name], words,
                                       approximate = true)
        if summary != nil:
          components.add(summary)
      if components.len > 0:
        result = %*{"components": components, "count": components.len,
                    "approximate": true,
                    "next": "Approximate match: no component matched every keyword; results are ranked by how many words matched. Add keywords or use discover {tools:[name]} for exact names."}
      else:
        result["next"] = %"Every keyword must match; try fewer keywords or discover {tools:[name]} for exact names."
    return result

  if not cat.components.hasKey(component):
    return %*{"error": "no discoverable component '" & component & "'"}
  # `query` filters inside the component and `limit` bounds it: one MCP server
  # answers with dozens of tools otherwise (65 tools x ~200 chars = 10KB).
  let words = args{"query"}.getStr("").strip().toLowerAscii().split(Whitespace)
  var limit = args{"limit"}.getInt(0)
  if limit < 0: limit = 0
  if limit > 200: limit = 200
  let summary = componentSummary(cat.components[component], words, limit = limit)
  if summary == nil:
    result = %*{"error": "no discoverable component '" & component & "'"}
    if words.len > 0 and visibleTools(cat.components[component]).len > 0:
      result["next"] = %"Every keyword must match; try fewer keywords or discover {tools:[name]} for exact names."
      result["error"] = %(result["error"].getStr() & ". " & result["next"].getStr())
    return result
  if requested == nil or requested.kind == JNull or
      (requested.kind == JArray and requested.len == 0):
    return %*{"component": summary}
  if requested.kind != JArray:
    return %*{"error": "discover tools must be an array"}
  if requested.len > 16:
    return %*{"error": "discover returns at most 16 tool schemas"}

  var names: seq[string] = @[]
  for node in requested:
    if node.kind != JString or node.getStr("").len == 0:
      return %*{"error": "discover tool names must be non-empty strings"}
    let name = node.getStr("")
    if name notin names:
      names.add(name)
  names.sort()

  var schemas = newJArray()
  let reg = cat.components[component]
  for name in names:
    var found = false
    for tool in reg.tools:
      if tool.name == name and not tool.schema.isHidden():
        schemas.add(%*{"name": tool.name,
                       "schema": normalizeToolSchema(tool.schema)})
        found = true
        break
    if not found:
      return %*{"error": "one or more requested tools are not discoverable in component '" &
                           component & "'"}
  return %*{"component": component, "tools": schemas}

proc toolSchema*(cat: Catalog, tool: string): JsonNode =
  let comp = cat.toolIndex.getOrDefault(tool)
  if comp.len == 0: return nil
  for t in cat.components[comp].tools:
    if t.name == tool: return t.schema

proc sortedSlashCommands*(cat: Catalog): seq[SlashCommand] =
  for comp in cat.components.values:
    for cmd in comp.slash:
      result.add(cmd)
  result.sort(proc(a, b: SlashCommand): int = cmp(a.name, b.name))

proc slashTable*(cat: Catalog): JsonNode =
  ## Merged slash-command table — the store checkpoint and snapshot shape
  ## (docs/WIRE.md). Name-sorted, every entry already validated.
  var cmds = newJArray()
  for cmd in cat.sortedSlashCommands():
    var node = %*{"name": cmd.name, "description": cmd.description,
                  "component": cmd.component, "tool": cmd.tool}
    if cmd.params.len > 0:
      var params = newJArray()
      for p in cmd.params:
        var pn = %*{"name": p.name, "kind": p.kind}
        if p.description.len > 0: pn["description"] = %p.description
        if p.source != nil: pn["source"] = p.source
        if p.default != nil: pn["default"] = p.default
        if p.values.len > 0: pn["values"] = %p.values
        params.add(pn)
      node["params"] = %params
    cmds.add(node)
  %*{"updatedAt": epochTime(), "commands": cmds}

proc slashList*(reg: ComponentReg): JsonNode =
  ## Per-component slash surface for catalog snapshots.
  var cmds = newJArray()
  for cmd in reg.slash:
    var node = %*{"name": cmd.name, "description": cmd.description,
                  "tool": cmd.tool}
    if cmd.params.len > 0:
      var params = newJArray()
      for p in cmd.params:
        var pn = %*{"name": p.name, "kind": p.kind}
        if p.description.len > 0: pn["description"] = %p.description
        if p.source != nil: pn["source"] = p.source
        if p.default != nil: pn["default"] = p.default
        if p.values.len > 0: pn["values"] = %p.values
        params.add(pn)
      node["params"] = %params
    cmds.add(node)
  cmds

proc announce(cat: Catalog) =
  let env = Envelope(v: 1, id: newId(), kind: ekEvent,
                     payload: cat.promptTools())
  if cat.onChange != nil:
    try:
      cat.onChange(cat)
    except CatchableError:
      discard  # checkpointing is best effort
  cat.nc.publish("ev.catalog.updated", env.encode())

const RejectionFreshSeconds = 60.0

proc clearRejection*(cat: Catalog, name: string) =
  ## Forget a recorded refusal of `name`. Called when the component registers
  ## (the refusal is history) and by core.spawn before starting a group, so a
  ## corrected re-spawn under the same name is not failed by the previous
  ## attempt's refusal.
  if cat.rejections.hasKey(name): cat.rejections.del(name)

proc noteRejection(cat: Catalog, name, reason: string, label = "") =
  ## Record one FATAL registration refusal for `name` (still echoed as
  ## before) so a spawn waiter can report the real cause instead of a
  ## timeout. Slash-command refusals are non-fatal (the component still
  ## registers) and are not recorded here.
  echo "catalog: rejecting " & (if label.len > 0: label else: name) &
       " — " & reason
  if cat.rejections.len >= 128:
    var stale: seq[string]
    for k, v in cat.rejections:
      if epochTime() - v.at > RejectionFreshSeconds: stale.add(k)
    for k in stale: cat.rejections.del(k)
    if cat.rejections.len >= 128: cat.rejections.clear()
  cat.rejections[name] = Rejection(reason: reason, at: epochTime())

proc lastRejection*(cat: Catalog, name: string): string =
  ## Reason of a recent fatal refusal of `name` ("" when none) — how
  ## core.spawn explains a failed spawn without parsing core's stdout.
  if not cat.rejections.hasKey(name): return ""
  let r = cat.rejections[name]
  if epochTime() - r.at > RejectionFreshSeconds: return ""
  r.reason

proc dropRegistration(cat: Catalog, name, reason: string) =
  ## Remove one logical component and its tool/slash indexes.
  # clear unconditionally: a name that never registered (a refused spawn's
  # rollback) still has a recorded refusal to forget.
  cat.clearRejection(name)
  if not cat.components.hasKey(name): return
  for t in cat.components[name].tools:
    if cat.toolIndex.getOrDefault(t.name) == name:
      cat.toolIndex.del(t.name)
  for s in cat.components[name].slash:
    if cat.slashIndex.getOrDefault(s.name) == name:
      cat.slashIndex.del(s.name)
  cat.components.del(name)
  echo "catalog: " & name & " " & reason
  cat.announce()

var rootWarnings: Table[string, bool]

proc warnMissingRoot(name: string) =
  ## Say once per component that a registration arrived WITHOUT a root, so an
  ## unvouchable publisher is visible instead of silently trusted. Not a
  ## refusal: older SDKs and hand-rolled publishers predate the field, and a
  ## harness must not break them on upgrade.
  if rootWarnings.hasKey(name): return
  rootWarnings[name] = true
  echo "catalog: " & name & " registered without a root — cannot verify it " &
       "serves this harness (an older SDK?); a component from ANOTHER root " &
       "answering this bus's calls looks exactly like this"

proc registrationTrace*(subject: string, node: JsonNode): string =
  ## Bounded identity evidence, independent of the store and persisted in core.log.
  ## JSON quoting keeps an announced path/name from forging another log line.
  let identity = %*{"subject": subject, "name": node{"name"}.getStr("")[0 ..<
      min(node{"name"}.getStr("").len, 128)],
    "pid": node{"pid"}.getInt(0), "root": node{"root"}.getStr("")[0 ..<
      min(node{"root"}.getStr("").len, 4096)],
    "version": node{"version"}.getStr("")[0 ..<
      min(node{"version"}.getStr("").len, 128)],
    "client": node{"client"}.getBool(false)}
  "[" & now().utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'") &
    "] catalog: registration " & $identity

proc handle(cat: Catalog, subject, data: string, reply = "") =
  var node: JsonNode
  try:
    node = data.parseJson()
  except CatchableError:
    return
  let name = node{"name"}.getStr("")
  if name.len == 0: return
  # Only the system catalog owns admission. Runners seed snapshots and must
  # not multiply diagnostic traffic. Record BEFORE admission, including refused
  # and legacy publishers: a later PID count alone cannot identify a stray store.
  if cat.ownsRoot != nil:
    echo registrationTrace(subject, node)

  var admissionAnswered = false
  proc admissionReply(ok: bool) =
    if reply.len == 0 or cat.ownsRoot == nil or admissionAnswered: return
    let verdict = %*{"ok": ok, "name": name, "pid": node{"pid"}.getInt(0),
      "reason": (if ok: "" else: cat.lastRejection(name))}
    cat.nc.publish(reply, $verdict)
    admissionAnswered = true
  defer: admissionReply(false)

  # "core" is the control plane itself — its tools are seeded above and
  # must not be spoofable or replaceable by a bus citizen (docs/ARCHITECTURE.md)
  if name == "core":
    cat.noteRejection(name, "reserved component name")
    return

  if subject in ["reg.publish", "reg.admit"]:
    # Admission requests have exactly one authority; runner catalogs follow
    # the ordinary reg.publish sent once the component is actually serving.
    if subject == "reg.admit" and cat.ownsRoot == nil: return
    var reg = ComponentReg(name: name,
                           version: node{"version"}.getStr(""),
                           description: node{"description"}.getStr(""),
                           pid: node{"pid"}.getInt(0),
                           client: node{"client"}.getBool(false),
                           registeredAt: epochTime())
    # Snapshot seeding can carry the whole live replica set; ordinary
    # reg.publish carries only this process's pid.
    let announcedPids = node{"pids"}
    if announcedPids != nil and announcedPids.kind == JArray:
      for p in announcedPids:
        let pid = p.getInt(0)
        if pid > 0 and pid notin reg.pids: reg.pids.add(pid)
    if reg.pid > 0 and reg.pid notin reg.pids:
      reg.pids.add(reg.pid)
    if reg.pid <= 0 and reg.pids.len > 0:
      reg.pid = reg.pids[0]
    if name == "store" and reg.pids.len != 1:
      cat.noteRejection(name, "SINGLE-WRITER VIOLATION: store must announce " &
        "exactly one positive PID, incoming pids=" & $reg.pids)
      return
    # A NON-CLIENT component must serve THIS core's root.
    #
    # The catalog trusts whoever publishes reg.publish, which assumed every
    # publisher on the bus serves this harness. That assumption breaks when a
    # component of another root — a test root, a second clone, a dev checkout
    # — lands on the same bus: it subscribes with queue group == component
    # name, so it joins THIS harness's `store` (or `llm`, `provider`, ...)
    # queue group and answers a SLICE of the calls from a different, often
    # empty database. The result is indistinguishable from data loss:
    # `provider_get` returns a definitive not-found for a nickname that
    # exists, /fav lists nothing, a session cannot read its own transcript —
    # intermittently, because the foreign replica takes only some of the
    # queue. That is the 2026-11-10 21:35/22:36 incidents (the database was
    # intact throughout; foreign processes were answering).
    #
    # Root identity, not pid: a stub llm a test starts from the SAME root is
    # a legitimate stand-in, while any process from another root is by
    # definition reading another database. It also needs no supervisor state,
    # so it works for components core did not spawn.
    #
    # Interactive clients are exempt: a UI answers no tool subject, so it
    # cannot misroute a call, and older clients do not announce a root.
    if not reg.client and cat.ownsRoot != nil:
      let announced = (if node{"root"} != nil: node{"root"}.getStr("")
                       else: "")
      if announced.len > 0 and not cat.ownsRoot(announced):
        cat.noteRejection(name, "that process serves root " & announced &
          ", not this harness — refusing a foreign component that would " &
          "join the '" & name & "' queue group on this bus and answer " &
          "this harness's calls from another database (a second root/clone " &
          "attached to this bus; give that root its own bus)")
        return
      # An announcement WITHOUT a root cannot be vouched for. Accept it (older
      # SDKs and hand-rolled publishers must keep working) but say so once per
      # name: a silent accept is exactly how the foreign-replica bug hid.
      if announced.len == 0:
        warnMissingRoot(name)
    # tool names are unique across the whole catalog (docs/WIRE.md). A clash
    # refuses the ENTIRE registration, before any state changes: a component
    # that joins minus its colliding tool shows up "installed" while silently
    # doing nothing — a loud missing component beats a broken one.
    let tools = node{"tools"}
    if tools != nil:
      if tools.kind != JArray:
        cat.noteRejection(name, "tools must be an array")
        return
      var names = initHashSet[string]()
      for t in tools:
        let tname = t{"name"}.getStr("")
        if tname.len == 0 or tname in names:
          cat.noteRejection(name, "missing or duplicate tool name")
          return
        names.incl(tname)
        let owner = cat.toolIndex.getOrDefault(tname)
        if owner.len > 0 and owner != name and tname != "selftest":
          cat.noteRejection(name, "tool '" & tname &
               "' already provided by " & owner &
               " (refused; use component-prefixed tool names)")
          return
        reg.tools.add(ToolReg(name: tname,
                              schema: normalizeToolSchema(t{"schema"}),
                              component: name))
    # A second process with the same logical name is a NATS queue-group
    # replica. It must advertise an identical tool contract; then only its
    # PID joins the existing registration. This keeps global tool identity
    # singular while the service has N workers.
    if cat.components.hasKey(name):
      var current = cat.components[name]
      # The mandatory persistence service is single-writer, never a replica
      # group. Re-announcing its existing PID after recovery is legitimate.
      # This is an admission alarm, not NATS subscription fencing: SDKs must
      # refuse the wrong bus BEFORE they subscribe.
      if name == "store" and reg.pids != current.pids:
        cat.noteRejection(name, "SINGLE-WRITER VIOLATION: extra store refused; " &
          "recorded pids=" & $current.pids & ", incoming pids=" & $reg.pids &
          ". A foreign subscription may already be answering store calls; " &
          "inspect the preceding registration identity and NATS connections")
        return
      var compatible = current.client == reg.client and
                       current.tools.len == reg.tools.len
      if compatible:
        for incoming in reg.tools:
          var found = false
          for existing in current.tools:
            if existing.name == incoming.name and
                schemaFingerprint(existing.schema) ==
                  schemaFingerprint(incoming.schema):
              found = true
              break
          if not found:
            compatible = false
            break
      if not compatible:
        cat.noteRejection(name,
          "registration contract differs from the live group",
          label = "replica " & name)
        return
      for pid in reg.pids:
        if pid notin current.pids: current.pids.add(pid)
      if current.pid <= 0 and current.pids.len > 0:
        current.pid = current.pids[0]
      current.version = reg.version
      if reg.description.len > 0: current.description = reg.description
      cat.components[name] = current
      cat.clearRejection(name)
      echo "catalog: " & name & " replica registered (" &
           $current.pids.len & " live)"
      admissionReply(true)
      cat.announce()
      return
    for t in reg.tools:
      # the standard selftest tool (docs/WIRE.md) exists on every
      # implementing component by design; it is addressed per subject by
      # /doctor and never dispatched by bare name, so it stays out of the
      # global tool index (which would make discover/invoke ambiguous)
      if t.name != "selftest":
        cat.toolIndex[t.name] = name
    # Slash commands: declarative UI surface (docs/WIRE.md). Validated here
    # so every catalog read and the store checkpoint is already sane.
    if node{"slash"} != nil and node{"slash"}.kind == JArray:
      for s in node{"slash"}:
        if reg.slash.len >= 32:
          echo "catalog: rejecting " & name & " — too many slash commands"
          break
        let sname = s{"name"}.getStr("").toLowerAscii().strip()
        if sname.len == 0 or sname.len > 32 or
           not sname.allCharsInSet({'a'..'z', '0'..'9', '-', '_'}):
          echo "catalog: rejecting " & name & " — invalid slash command name"
          continue
        let sowner = cat.slashIndex.getOrDefault(sname)
        if sowner.len > 0 and sowner != name:
          echo "catalog: rejecting " & name & " — slash '" & sname &
               "' already provided by " & sowner
          continue
        var cmd = SlashCommand(name: sname,
                               description: s{"description"}.getStr(""),
                               tool: s{"tool"}.getStr(""),
                               component: name)
        if cmd.tool.len == 0: cmd.tool = sname
        var targetOK = false
        for t in reg.tools:
          if t.name == cmd.tool: targetOK = true
        if not targetOK:
          echo "catalog: rejecting " & name & " — slash '" & sname &
               "' targets unknown tool '" & cmd.tool & "'"
          continue
        if s{"params"} != nil and s{"params"}.kind == JArray:
          for p in s{"params"}:
            if cmd.params.len >= 16: break
            var param = SlashParam(name: p{"name"}.getStr(""),
                                   kind: p{"kind"}.getStr("string"),
                                   description: p{"description"}.getStr(""),
                                   source: p{"source"},
                                   default: p{"default"})
            if param.name.len == 0: continue
            if param.kind notin ["string", "bool", "int", "enum"]:
              param.kind = "string"
            if p{"values"} != nil and p{"values"}.kind == JArray:
              for v in p{"values"}:
                if v.kind == JString: param.values.add(v.getStr(""))
            cmd.params.add(param)
        reg.slash.add(cmd)
        cat.slashIndex[sname] = name
    cat.components[name] = reg
    cat.clearRejection(name)
    echo "catalog: " & name & " v" & reg.version & " registered (" &
         $reg.tools.len & " tools, " & $reg.slash.len & " slash commands)"
    # Reply before checkpointing: the store is not subscribed until admission
    # succeeds, so a checkpoint request here must not delay its admission.
    admissionReply(true)
    cat.announce()

  elif subject == "reg.depart":
    if cat.components.hasKey(name):
      let pid = node{"pid"}.getInt(0)
      # A foreign process may not retire OUR registration: a depart is only
      # honoured for a pid this registry actually holds (an unowned pid was
      # refused at publish time, and guessing here would let any bus citizen
      # erase a component).
      var reg = cat.components[name]
      if pid > 0 and reg.pids.len > 0:
        var remaining: seq[int]
        for livePid in reg.pids:
          if livePid != pid: remaining.add(livePid)
        # Ignore a stale/duplicate/foreign departure rather than dropping
        # peers.
        if remaining.len == reg.pids.len: return
        if remaining.len > 0:
          reg.pids = remaining
          reg.pid = remaining[0]
          cat.components[name] = reg
          echo "catalog: " & name & " replica departed (" &
               $remaining.len & " live)"
          cat.announce()
          return
      cat.dropRegistration(name, "departed")

proc applyReg*(cat: Catalog, node: JsonNode) =
  ## Inject one registration payload ({name, version, pid, pids?, tools}) as if it
  ## had arrived on reg.publish — used by session runners to seed their
  ## catalog from the system's snapshot taken at startup.
  handle(cat, "reg.publish", $node)

proc arriveForTest*(cat: Catalog, subject, data: string) =
  ## Feed one raw registration message through the same admission path as the
  ## bus subscription (tests pin refusals that `applyReg` cannot express, e.g.
  ## a foreign `reg.depart`). Not used by core.
  handle(cat, subject, data)

proc clientCount*(cat: Catalog): int =
  ## Registered interactive frontends (reg.publish with "client": true).
  ## An autostarted core exits when this returns to zero.
  for comp in cat.components.values:
    if comp.client: inc result

proc isInteractiveClient*(cat: Catalog, name: string): bool =
  ## Whether a component name is a REGISTERED interactive frontend — a human at
  ## a terminal (the TUI, the cli driver, a web UI).
  ##
  ## This is the only signal core has for "a human is speaking" on a bus call:
  ## the envelope's `caller` is self-declared and not authentication
  ## (docs/WIRE.md), but a name that is a live `client: true` registration is
  ## at least a claim the catalog can check, and it is what routes approvals.
  ## It is used ONLY to decide whether a POLICY change needs a prompt: a caller
  ## that is not one (empty, a component, a session runner) must ask the human
  ## instead of widening its own fence (see applyLiveControls `roots`).
  if name.len == 0: return false
  let reg = cat.components.getOrDefault(name)
  reg.client and (reg.pid > 0 or reg.pids.len > 0)

proc announceDeparture*(cat: Catalog, name: string, pid: int) =
  ## Tell the bus that one registered pid is gone. A component normally
  ## publishes its own reg.depart; when the SUPERVISOR observes the death
  ## instead, this core is the supervisor of record for that pid and peers
  ## depend on hearing it — a catalog that keeps a dead pid keeps advertising
  ## a service nothing can reach (for a session runner that is fatal:
  ## ensureRunner's presence test skips the replacement and every turn is
  ## published into the void — the stuck conversation conv-86b2545d9f27,
  ## 2026-10-14). reg.publish/reg.depart are bare JSON, not envelopes. The
  ## reg.depart handler ignores a pid it does not hold (stale duplicate), so
  ## the announcement converges in one pass and never loops.
  cat.nc.publish("reg.depart", $ %*{"name": name, "pid": pid})

proc dropReplica*(cat: Catalog, name: string, pid: int) =
  ## Called by the supervisor when one process dies without reg.depart. Keep
  ## the logical component registered while another queue-group replica lives,
  ## and announce the death so other catalogs on the bus drop the same pid
  ## (announceDeparture).
  if not cat.components.hasKey(name): return
  var reg = cat.components[name]
  if pid > 0 and reg.pids.len > 0:
    var remaining: seq[int]
    for livePid in reg.pids:
      if livePid != pid: remaining.add(livePid)
    if remaining.len == reg.pids.len: return
    cat.announceDeparture(name, pid)
    if remaining.len > 0:
      reg.pids = remaining
      reg.pid = remaining[0]
      cat.components[name] = reg
      echo "catalog: " & name & " replica lost (" & $remaining.len & " live)"
      cat.announce()
      return
  cat.dropRegistration(name, "lost (last process died)")

proc dropComponent*(cat: Catalog, name: string) =
  ## Remove an entire logical component (all replicas), used by explicit
  ## core.kill/core.remove. Crashes use dropReplica instead.
  cat.dropRegistration(name, "removed")

proc pidAlive*(pid: int): bool =
  ## Liveness probe for a registered pid: signal 0 asks the kernel whether the
  ## process exists without delivering anything. Platforms without a cheap
  ## equivalent (and any pid <= 0) assume presence, never death.
  when defined(posix):
    if pid <= 0: return false
    result = kill(Pid(pid), 0) == 0
  else:
    result = pid > 0

proc registrationAlive*(reg: ComponentReg): bool =
  ## Does this registration still describe a running process? Presence in the
  ## catalog is no proof of life: a component that dies without a reg.depart
  ## (SIGKILL, a drain timeout, a death its own core never announced) leaves
  ## its registration behind, and so does a replica mirrored from another
  ## harness on the bus whose process is long gone. Callers that must not act
  ## on a corpse ask here instead of testing "hasKey" — see
  ## ensureRunner/dropPhantom. A registration naming no pid at all counts as
  ## alive: spawning on missing information is the worse error. pid reuse can
  ## keep a dead entry looking alive for a while — the same trade-off
  ## reapDeadClients accepts for the cheap probe.
  if reg.pids.len > 0:
    for pid in reg.pids:
      if pidAlive(pid): return true
    return false
  if reg.pid > 0: return pidAlive(reg.pid)
  return true

proc dropPhantom*(cat: Catalog, name: string): bool =
  ## Drop a registration whose every pid is gone (registrationAlive) so a
  ## liveness-testing caller can proceed; returns true when one was dropped.
  ## Distinct from dropComponent: nothing is running here to stop, and the
  ## entry is removed because it is a lie, not because a human asked.
  if not cat.components.hasKey(name): return false
  if registrationAlive(cat.components[name]): return false
  cat.dropRegistration(name, "lost (phantom: no live pid)")
  return true

var lastClientSweep = 0.0

proc reapDeadClients*(cat: Catalog) =
  ## Interactive clients are external processes — no supervisor matches their
  ## pid to a component, so a TUI that hard-exits (SIGKILL, closed terminal,
  ## a /restart successor replacing it) leaves a stale registration until the
  ## next boot. Sweep them by pid liveness: a client whose process is gone is
  ## dropped (dropReplica removes the entry once its last pid dies). Rate
  ## limited inside cat.pump, so every pump site (core loop, runners, dispatch
  ## idle slots) gets it for free. pid reuse can briefly keep a stale entry
  ## alive — acceptable for a 0-tool presence signal; the ui registry's
  ## leases remain the conversation-ownership authority. Only the system
  ## catalog reaps (onChange is set by niffler.nim alone): runners follow
  ## the same reg.> stream from their own copy, and their announce would be
  ## noise on the bus.
  when not defined(posix): return
  if cat.onChange == nil: return
  when not defined(posix): return
  var dead: seq[string]
  for name, reg in cat.components:
    if not reg.client: continue
    var alive = false
    for pid in reg.pids:
      if pidAlive(pid): alive = true
    if not alive and reg.pids.len > 0:
      dead.add(name)
  for name in dead:
    cat.dropRegistration(name, "lost (client process gone)")

proc pump*(cat: Catalog) =
  ## Drain pending registration messages; call from event gaps in the loop.
  if epochTime() - lastClientSweep >= 30.0:
    lastClientSweep = epochTime()
    reapDeadClients(cat)
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, cat.sub, 1)
    if st == NATS_TIMEOUT: break
    if not checkStatus(st): break
    let subject = $natsMsg_GetSubject(msg)
    let data = $natsMsg_GetData(msg)
    let replyPtr = natsMsg_GetReply(msg)
    let reply = if replyPtr == nil: "" else: $replyPtr
    natsMsg_Destroy(msg)
    cat.handle(subject, data, reply)
