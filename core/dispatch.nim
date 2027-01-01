## Dispatch — route a tool call to its component over the bus.
##
## Core's own tools (spawn, catalog, discover) are handled locally; everything else
## goes to svc.<component>.call as a request/reply call envelope.
## The approval interceptor (x-harness.approval, see approval.nim) gates
## both paths: core tools here, component tools below.

import ../sdk/niffler/checkpointhistory
import std/[algorithm, json, monotimes, os, osproc, sets, strutils, times,
            tables]
import yaml/tojson
import natsnim
import ../sdk/envelope
import ../sdk/subjects
import ../sdk/checkout
import ../sdk/niffler/canonicaljson
import ../sdk/niffler/sandboxpolicy
import ../sdk/niffler/costmeter
import ../sdk/niffler/procutil
import ../sdk/niffler/forkcut
import approval
import catalog
import compaction
import notices
import schema_validation
import admission
import taskpolicy
import supervisor
import uireg
import workspace

type
  PriceBook* = ref object
    ## Per-model catalog price, as `llm_resolve` reported it (issue #82).
    ## A model with no entry is UNPRICED, never free: an unavailable catalog
    ## must not read as a $0.00 turn.
    raw*: Table[string, JsonNode]
    parsed*: Table[string, tuple[seen: bool, price: ModelPrice]]

  CoreTools* = object
    nc*: NatsConnection
    cat*: Catalog
    sup*: Supervisor                      ## nil in session runners (no children)
    root*: string                         ## harness root (var/, components/, sdk/)
    instanceId*, instanceName*: string    ## system-core routing metadata; never prompt context
    approval*: Approval
    coreSub*: ptr natsSubscription        ## svc.core.call (set by niffler.nim; nil in runners)
    callSub*: ptr natsSubscription        ## svc.session.<id>.call (set by session.nim:
                                          ## the runner's own surface, pumped from
                                          ## dispatch's idle slot while a turn runs so a
                                          ## mid-turn call is refused with "busy" instead
                                          ## of waiting for a client deadline to expire)
    pending*: PendingCalls                ## session call forwarding state
    runner*: bool                         ## true in a session runner: core tools go over the bus
    # Streaming turn channel: while a session turn is running, runTurn installs
    # a subscription on ev.llm.token and dispatchToolCall pumps it during its
    # blocking wait so live deltas reach the UI without a second thread.
    # A ref so mutations survive CoreTools' by-value copies (constructed once
    # in niffler.nim or session.nim, shared everywhere).
    tokenStream*: TokenStream
    steerStream*: SteerStream          ## steering queue (see SteerStream below)
    mapStream*: MapStream              ## repo-map auto-append channel (runners only;
                                       ## components/repoMap publishes on
                                       ## svc.session.<id>.map, pumpMap drains,
                                       ## runTurn appends once — docs/research/REPOMAP.md)
    diagStream*: DiagStream            ## async LSP-diagnostics channel (runners only;
                                       ## the lsp component publishes on
                                       ## svc.session.<id>.diag, pumpDiag drains,
                                       ## runTurn appends — see DiagStream)
    # --- cost meter (issue #82) ------------------------------------------
    # A ref, like memoryStream above and for the same reason: CoreTools is an
    # object copied by value, so a plain Table would be filled in one copy and
    # read empty from another.
    priceBook*: PriceBook
                         ## the catalog `cost` block per model, as
                         ## `llm_resolve` reported it, plus its memoized parse.
                         ## A model with no entry is UNPRICED, never free.
    memoryStream*: MemoryStream        ## durable-memory recall channel (runners only;
                                       ## components/memory publishes on
                                       ## svc.session.<id>.memory, pumpMemory
                                       ## drains, runTurn appends — docs/research/MEMORY.md)
    adviseStream*: AdviseStream        ## turn-bound advisory queue (runners only)
    activeTurn*: ActiveTurn            ## live turn identity (set by runTurn)
    sessionAllowlist*: ref seq[string] ## frozen per-session tool allowlist
    liveControls*: proc(args: JsonNode, caller: string): JsonNode
      ## Runner-side hook: apply a `session` call that carries ONLY live
      ## conversation controls (model, thinking, roots, …) while a turn is
      ## running. Returns nil when the call is not eligible (the pump then
      ## keeps its `busy` refusal), an {"error": …} object when the control
      ## was refused, or the applied readback. Set by the session runner
      ## (core/session.nim); nil in the system core, where turns do not run —
      ## a nil hook means every mid-turn call keeps being refused.
      ##
      ## Why a hook: `conversation` imports `dispatch`, so the control rules
      ## (applyLiveControls) cannot be referenced from here directly. Same
      ## dependency rule that moved the wake-budget predicate down into
      ## core/notices.nim (docs/research/CONTROL-MIDTURN.md).
                                       ## (empty/nil = unrestricted; set once
                                       ## by handleSessionCall, enforced at
                                       ## this gate for every dispatch)
    nested*: NestedState               ## nested-call proxy (session runners only)
    prepareSession*: proc(sessionId: string): JsonNode {.closure.}
      ## Delegated child-runner preparation (set by the system harness after
      ## CoreTools exists): ensure a conversation header + session runner and
      ## return {subject}. Serves the "session_prepare" core tool so a
      ## component (agent) can drive a subagent mid-turn without an extra
      ## hop through svc.core.call (which would forward and the busy runner
      ## would refuse).
    uiReg*: UiRegistry                   ## numbered interactive clients with
                                         ## renewable leases (system core only;
                                         ## nil in runners — they forward "ui"
                                         ## over the bus like any core tool)
    routeSession*: proc(env: Envelope, reply: string) {.closure.}
                                         ## system-core session forwarder;
                                         ## nil in unit/direct contexts
    lockState*: LockState                ## write-lease bookkeeping for this
                                         ## CoreTools (WRITE-ARBITRATION.md);
                                         ## a ref so mutations survive the
                                         ## by-value copies of CoreTools
  TokenStream* = ref object
    sub*: ptr natsSubscription
    session*: string                ## "" = not streaming a turn
    cb*: proc(sid, content, reasoning: string) {.closure.}

  # Steering channel: a sync subscription on svc.session.<id>.steer that
  # pumpSteer drains during dispatch's idle slot, appending each injected
  # user message to queue for runTurn to consume between LLM rounds (Pi-style
  # steering: you can type while the agent works and it is folded into the
  # running turn instead of starting a new one). A ref, like tokenStream, so
  # mutations survive CoreTools' by-value copies.
  SteerStream* = ref object
    sub*: ptr natsSubscription
    queue*: seq[string]      # injected user messages (drained by runTurn)
    folded*: seq[string]     # in history, awaiting the next model dispatch
    notices*: seq[JsonNode]  # settlement notices (drained by runTurn)
    cancelRequested*: bool   # a __cancel control message arrived (agent_stop)
    cancelAt*: float         # when it arrived (stale cancels self-expire)
  # Repo-map auto-append channel (svc.session.<id>.map): the repomap
  # component builds a workspace map on ev.workspace.opened and publishes
  # it here; pumpMap drains the subscription, runTurn appends it once via
  # drainMap (append-only history, never the frozen prefix — the doctrine
  # in docs/research/REPOMAP.md).
  MapStream* = ref object
    sub*: ptr natsSubscription
    queue*: seq[tuple[workspace, map: string]]
    appended*: HashSet[string]
      ## One map per WORKSPACE, not per conversation: a conversation that
      ## changes workspace (`/worktree add`, `/worktree close`, an explicit
      ## `session {cwd}`) must get the map of the tree it is now in. Keyed on
      ## a bare bool, the first map was appended for the conversation's
      ## lifetime and a moved conversation kept describing the tree it had
      ## left — a model reading a stale map is worse off than one with none,
      ## because it reasons confidently about the wrong files.
  # Asynchronous LSP-diagnostics channel (svc.session.<id>.diag): the edit
  # tool asks the lsp component for diagnostics WITHOUT waiting (a cold
  # rust-analyzer/jdtls needs minutes, and every edit used to pay a 25s
  # timeout to learn nothing — 39 of those waits in the Multilingual-10 run).
  # The component publishes the rendered result here when the server finally
  # answers, or a one-line note when it gives up; pumpDiag drains the
  # subscription and drainDiagnostics appends it as history — append-only,
  # never the frozen prefix.
  DiagStream* = ref object
    sub*: ptr natsSubscription
    queue*: seq[tuple[path, text: string, clean: bool]]
  # Durable-memory recall channel (svc.session.<id>.memory): the memory
  # component decides ONCE per conversation (at its first turn, and again after
  # a compaction) which of its facts the model should see unasked, and
  # publishes the rendered block here. The runner drains it and appends it as
  # history — append-only, so the frozen prefix is never touched
  # (docs/research/MEMORY.md §4). A lane of its own, not the repo-map one:
  # drainMapQueue keeps at most ONE map per conversation, so sharing would let
  # a map starve the recall block (or the reverse).
  MemoryStream* = ref object
    sub*: ptr natsSubscription
    queue*: seq[string]        # rendered recall blocks, oldest first
    appended*: bool            # at most one block per conversation lifetime
    writeback*: string         # the one-shot memory REVIEW prompt owed after a
                               # compaction/trim (issue #259-class: "is what was
                               # just summarized worth keeping?"). Separate from
                               # `queue` because it is not a recall: it is not
                               # subject to the once-per-conversation rule and
                               # has its own drain.
    writebackState*: tuple[inFlight: bool, lastPromptAt: float,
                           factsAtStart: int, failedAt: float]
                               # one-at-a-time + cooldown bookkeeping. A ref via
                               # MemoryStream for the same reason `appended`
                               # lives here: CoreTools is copied by value.
  # Raised from a dispatch's idle slot when a turn cancellation arrives
  # while that dispatch is in flight: the caller stops waiting for the
  # reply immediately. The callee keeps running (NATS request/reply has no
  # cancel semantics — its own timeout bounds it); the turn ends now
  # instead of after the tool finishes.
  TurnCancelled* = object of CatchableError
  ComponentCallError = object of ValueError
    ## An acknowledged terminal component error, not a transport timeout.
  ComponentExitedError* = object of IOError
    ## The component that owns an in-flight call lost its last live replica
    ## while the call was in flight (issue #116). Distinct from a timeout: the
    ## work stopped because the process died, not because it was slow, so the
    ## remedy is "wait for it to come back and retry", not "raise the cap".
    ## The `code` a client sees is `component-exited`.
  # Turn-bound advisory channel (svc.session.<id>.advise): the expert peer's
  # request/reply surface. pumpAdvise answers each request immediately —
  # accepted only while the named turn is still live — and queues accepted
  # payloads for runTurn to fold in as distinctly marked user messages.
  # A ref, like steerStream, so runTurn's state survives by-value copies.
  AdviseStream* = ref object
    sub*: ptr natsSubscription
    queue*: seq[JsonNode]    # accepted advisory payloads (drained by runTurn)
    lastContent*: string     # naive dedupe: reject an exact repeat
  # Identity of the turn currently running in this process, maintained by
  # runTurn so pumpAdvise can bind advice to it (stale-turn rejection).
  ActiveTurn* = ref object
    session*: string         ## active conversation ("" = no live turn)
    id*: string              ## turnId of the live turn
    advisories*: int         ## accepted advisor messages this turn
    model*: string           ## the turn's RESOLVED model ("" = unresolved)
    provider*: string        ## the turn's resolved provider ("" = unresolved)
    thinkingEffort*: string  ## "" (provider default) | low | medium | high | max
    ## Provenance only (issue #101): these are the values the LLM call actually
    ## used, so a command that prints them is truthful. They are read at
    ## dispatch time and exported to a child process environment — never part
    ## of the request prefix, never in a schema, so the prompt cache is
    ## untouched. An unresolved value stays "" and is then omitted from the
    ## child env entirely rather than exported empty or stale.
  # Nested-call proxy state (svc.session.<id>.tool): session-context tools
  # (fabric, agent) receive {session, lease} in args; the runner's pump
  # validates nested calls against the live lease before re-entering the one
  # dispatch gate. A ref, like tokenStream, so runTurn's set survives
  # CoreTools' by-value copies. Nil in the system core (turns run in runners).
  NestedState* = ref object
    sub*: ptr natsSubscription
    session*: string         ## active conversation ("" = no live turn)
    workspace*: string       ## absolute per-conversation workspace, root by default
    workspaceRoots*: seq[string]
      ## The conversation's workspace set (core/workspace.nim): the primary
      ## plus its git worktrees and same-origin sibling checkouts, computed
      ## once and cached here (a ref, so the cache survives CoreTools' by-value
      ## copies). Injected as private __workspace context for tools that
      ## declare the workspace policy — never the prompt, never a schema.
      ## Human-granted roots join this set, so the SAME list feeds the write
      ## fence (locks) and component path acceptance: a grant that only one of
      ## them honored would be the bug where `write` is allowed but its lock
      ## is still refused.
    rootsKey*: string
      ## Cache key for workspaceRoots: the primary plus the granted roots the
      ## cached list was built from. A grant appearing or being revoked must
      ## rebuild the set on the next call, but a store read on every dispatch
      ## is wasted work — compare this instead.
    graphSig*: string
      ## SECOND, independent invalidation condition (WORKTREES.md §4.2a): a
      ## signature of the repository's checkout graph, so a worktree created
      ## by `git worktree add` — by the new verb, by bash, or by hand in
      ## another terminal — is admitted on the NEXT dispatch instead of
      ## staying invisible for the runner's lifetime.
      ##
      ## Kept separate from rootsKey because the two answer different
      ## questions: a grant must still rebuild when the graph is unchanged,
      ## and a new tree must rebuild when nothing was granted.
    sandboxCached*: JsonNode
      ## The encoded policy last handed to components, with the monotonic stamp
      ## it was read at. A cross-process decision (another client can call
      ## `session {sandbox}` at any moment) cannot be cached forever, so this
      ## expires — see sandboxPolicyFor.
    sandboxAt*: int64
      ## getMonoTime().ticks when sandboxCached was read (0 = never).
    sandboxKey*: string
      ## Invalidation stamp for the conversation's effective sandbox policy
      ## (core/dispatch.nim loadSandboxPolicy). Empty forces a reload on the
      ## next dispatch; set to the policy revision once loaded, so a human
      ## update between calls is picked up without a runner restart and a
      ## steady-state dispatch does no store read.
    isolation*: string
      ## Per-conversation write scope (WORKTREES.md §4.5): "shared" (default)
      ## or "worktree". Human-only — never in the `session` tool schema, next
      ## to `roots` — and mutable between calls like a grant, so it never
      ## enters the prompt prefix.
      ##
      ## It narrows ONLY the claim path: workspaceRootsFor returns just the
      ## conversation's own tree, so lock_acquire refuses a write anywhere
      ## else. Reads stay unnarrowed on purpose (there is no read fence), which
      ## is what keeps "compare against the primary" working — the whole reason
      ## the primary stays in the set.
    checkoutCached*: Checkout
      ## The workspace's own git shape, computed with the set so both share one
      ## staleness rule. Feeds __workspace.worktree, so a component can tell
      ## "a linked worktree of X" from "a plain checkout" without shelling git
      ## itself (WORKTREES.md §4.2b).
    leases*: Table[string, NestedLease]
    ## Active session-context leases, KEYED BY LEASE ID (P2.5 B). One lease
    ## per in-flight session-context dispatch: each entry carries its own
    ## deadline, and a dispatch removes only its own key on exit, so two
    ## overlapping session-context calls can neither clobber nor
    ## prematurely restore each other (the old single-string lease was the
    ## latent hazard that made parallel session-context dispatch unsafe).
    ## The wave scheduler still refuses sessionContext today — this makes
    ## the invariant "leases are per-call" true regardless of dispatch
    ## policy.

  NestedLease* = object
    deadline*: MonoTime      ## monotonic limit for this lease
    hasDeadline*: bool

  LockState* = ref object
    ## Write-lease bookkeeping for one CoreTools (WRITE-ARBITRATION.md). A ref
    ## so mutations survive CoreTools' by-value copies, like NestedState.
    leases*: Table[string, bool]
      ## Keys (sessionId:callId) of leases THIS CoreTools took: release is
      ## skipped for a call we never guarded, and a take cannot double-release.
    warned*: bool
      ## The one-shot "locks component absent" notice — absence is fail-open,
      ## so it must be said once, not on every write.
  SessionForward* = ref object
    ## An in-flight session request owned by the system core. Keeping the
    ## runner request on its own inbox lets the core route several different
    ## conversations without blocking its svc.core.call pump.
    env*: Envelope
    reply*: string
    sub*: ptr natsSubscription
    runnerPid*: int
    deadline*: MonoTime

  PendingCalls* = ref object
    forwards*: seq[SessionForward]
    rerouted*: HashSet[string]     ## env ids already re-routed once after a
                                   ## 503 (bounds the stale-runner retry)

proc dispatchToolCall*(ct: CoreTools, tool: string, args: JsonNode,
                       defaultTimeoutMs: int = 120000,
                       deadlineMs: int = 0): JsonNode

proc dispatchSubjectCall*(ct: CoreTools, subject: string, tool: string,
                         args: JsonNode, timeoutMs: int, caller = ""): JsonNode

# --- store helpers ----------------------------------------------------------
# Typed access to the store component for core, mirroring sdk.nim's
# storeclient. Core deliberately imports only the pure SDK modules
# (envelope/subjects — never the Component machinery), so this lives here
# and speaks the store's subject directly: no tool routing, which also
# makes it safe to call from inside dispatchToolCall's own path (the spawn
# depth guard). Semantics: not-found reads as nil/empty; refusals and an
# unreachable store raise.

const toolPairRepairKind* = "toolpairrepair"
  ## Durable ledger of tool-pairing repairs and of writes that were lost
  ## (core/conversation.nim: recordToolPairRepair). One doc per conversation,
  ## id = the conversation id. Read-only surface: `context_status`.

const toolIntentKind* = "toolintent"
  ## One doc per IN-FLIGHT tool call (issue #143), written immediately before
  ## the call goes on the wire and deleted once its fate is settled: id =
  ## `<convId>:<turnId>:<callId>`. Its only job is to make the crashed window
  ## legible — a call that was issued and whose result never landed leaves a
  ## record behind, so a resumed conversation can say "this may already have
  ## run" instead of pretending it never started.
  ##
  ## Deliberately not a journal of every call: a settled call's evidence is the
  ## transcript itself, and one doc per call kept forever would grow with
  ## history for no reader. Records are swept with the conversation by
  ## `conversation_delete` (ids under `<convId>:`).

proc storeGetItem*(ct: CoreTools, kind, id: string,
                   timeoutMs = 5000): tuple[value: JsonNode, rev: int] =
  ## Fetch a document from the store; (nil, 0) when not-found. An
  ## unreachable store (or any refusal other than not-found) raises.
  let r = dispatchSubjectCall(ct, "svc.store.call", "get",
                              %*{"kind": kind, "id": id}, timeoutMs)
  if r{"ok"}.getBool(false):
    return (r{"value"}, r{"rev"}.getInt(0))
  if r{"code"}.getStr("") != "not-found":
    raise newException(IOError, r{"error"}.getStr("store get failed"))

# --- core's own configuration domain --------------------------------------
# Core is a bus citizen (svc.core.call) and `config` routes an owner request to
# `svc.<owner>.call`, so core can own a declared domain exactly like a
# component: `owner: "core"`, `ownerTool: "core_config"`.
#
# This closes the gap that kept a handful of core-enforced knobs env-only.
# CONFIG-CONTRACT.md's rule is that an env var a component ENFORCES is a
# setting; core was the exception only because nobody had wired an owner tool,
# not for any architectural reason.
#
# Values live in their own store document (kind `core-settings`, id `main`) —
# config never writes it, core does — and readers fall back to the historical
# env spelling so an existing deployment is unchanged. The cache is
# process-scoped and loaded once at boot: core passes CoreTools BY VALUE
# through dispatch, so a field would be copied away (same reason
# deniedApprovals above is module-level).

const coreSettingsKind* = "core-settings"
const coreSettingsId* = "main"

var coreSettingsCache: JsonNode = nil
var coreSettingsRev = 0

proc loadCoreSettings*(ct: CoreTools) =
  ## Read the persisted values once, at boot. Best effort: an absent store or
  ## an unreachable one leaves the env fallbacks in force, which is exactly how
  ## a component behaves when its owner record is missing.
  try:
    let (value, rev) = ct.storeGetItem(coreSettingsKind, coreSettingsId)
    coreSettingsCache = if value == nil or value.kind != JObject: newJObject()
                        else: value.copy()
    coreSettingsRev = rev
  except CatchableError:
    coreSettingsCache = nil     # unknown: keep asking env

proc coreSettingInt*(name, envName: string, dflt: int): int =
  ## One integer setting. The stored value wins; the env spelling is the
  ## migration fallback; the default is last. A value that is present but
  ## unparseable falls through rather than inventing zero.
  if coreSettingsCache != nil and coreSettingsCache{name} != nil and
      coreSettingsCache{name}.kind == JInt:
    return coreSettingsCache{name}.getInt(dflt)
  let raw = getEnv(envName, "").strip()
  if raw.len > 0:
    try: return parseInt(raw)
    except ValueError: discard
  dflt

proc coreSettingBool*(name, envName: string, dflt: bool): bool =
  if coreSettingsCache != nil and coreSettingsCache{name} != nil and
      coreSettingsCache{name}.kind == JBool:
    return coreSettingsCache{name}.getBool(dflt)
  let raw = getEnv(envName, "").strip().toLowerAscii()
  if raw in ["1", "true", "yes", "on"]: return true
  if raw in ["0", "false", "no", "off"]: return false
  dflt

let coreConfigDeclaration* = %*{
  "domain": "core", "version": 1, "owner": "core", "ownerTool": "core_config",
  "title": "Core turn and context limits",
  "description": "Knobs core itself enforces: how much of the context window " &
    "images may occupy, how many times an empty completion is re-asked, and " &
    "whether re-obtainable tool results may be elided, and whether the model's " &
    "release hints are honored. Values take effect on the next turn; no restart needed.",
  "kind": coreSettingsKind, "id": coreSettingsId,
  "scope": "instance", "application": "next turn",
  "schema": {
    "type": "object",
    "properties": {
      "attachBudget": {"type": "integer", "minimum": 1000, "default": 5000000,
        "x-config": {
          "title": "Image budget per request (estimated tokens)",
          "description": "Ceiling on image parts in one provider request. Newest images win; older ones become a text marker naming the file. Raise it to carry more concurrent screenshots, lower it to protect the window"}},
      "emptyReplyRetries": {"type": "integer", "minimum": 0, "maximum": 10,
        "default": 2, "x-config": {
          "title": "Re-asks after an empty completion",
          "description": "An empty completion (no content, no tool calls) is not an answer; it is re-asked this many times before the turn fails. 0 fails immediately"}},
      "stubDerivable": {"type": "boolean", "default": true, "x-config": {
        "title": "Elide re-obtainable tool results",
        "description": "Allow the context manager to stub tool results whose producing tool declares them re-obtainable (x-harness.derivable). Tier 1 (results a later write superseded) is unaffected"}},
      "releaseHints": {"type": "boolean", "default": true, "x-config": {
        "title": "Honor model release hints",
        "description": "Let the context manager act on the model's own release preferences (x-harness.releaseHints tool) when it reduces context. Off ignores them; the stale repair and the other tiers are unaffected"}}},
    "additionalProperties": false}}

proc coreConfigOp*(ct: CoreTools, args: JsonNode): JsonNode =
  ## The owner protocol `config` calls: get / patch / reset, compare-and-set on
  ## the store revision so a stale edit is a visible conflict rather than a
  ## lost decision. Core is the ONLY writer of this document.
  let op = args{"op"}.getStr("")
  case op
  of "get":
    var values = newJObject()
    if coreSettingsCache != nil:
      for key in ["attachBudget", "emptyReplyRetries", "stubDerivable",
                  "releaseHints"]:
        if coreSettingsCache{key} != nil: values[key] = coreSettingsCache[key]
    return %*{"ok": true, "values": values, "rev": coreSettingsRev}
  of "patch":
    let patch = args{"patch"}
    if patch == nil or patch.kind != JObject:
      return %*{"ok": false, "error": "patch must be an object"}
    for key in patch.keys:
      if key notin ["attachBudget", "emptyReplyRetries", "stubDerivable",
                    "releaseHints"]:
        return %*{"ok": false, "error": "unknown core setting " & key}
    var next = if coreSettingsCache == nil: newJObject() else: coreSettingsCache.copy()
    for key, v in patch:
      case key
      of "attachBudget", "emptyReplyRetries":
        if v.kind != JInt: return %*{"ok": false, "error": key & " must be an integer"}
        if key == "attachBudget" and v.getInt(0) < 1000:
          return %*{"ok": false, "error": "attachBudget must be at least 1000"}
        if key == "emptyReplyRetries" and
            (v.getInt(0) < 0 or v.getInt(0) > 10):
          return %*{"ok": false, "error": "emptyReplyRetries must be 0..10"}
      of "stubDerivable", "releaseHints":
        if v.kind != JBool: return %*{"ok": false, "error": key & " must be a boolean"}
      else: discard
      next[key] = v
    # A caller-supplied expectRev is authoritative: it is the human's/UI's view
    # of the revision, and honouring our own cached one instead would turn a
    # stale edit into a silent overwrite — the lost-update shape the revision
    # exists to prevent.
    var expectRev = if coreSettingsRev == 0 and coreSettingsCache == nil: -1
                    else: coreSettingsRev
    if args{"expectRev"} != nil and args{"expectRev"}.kind == JInt:
      expectRev = args{"expectRev"}.getInt(expectRev)
    let r = dispatchSubjectCall(ct, "svc.store.call", "put",
      %*{"kind": coreSettingsKind, "id": coreSettingsId, "value": next,
         "expectRev": expectRev}, 8000)
    if not r{"ok"}.getBool(false):
      if r{"code"}.getStr("") == "rev-conflict":
        return %*{"ok": false, "code": "rev-conflict",
                  "error": "core settings changed since rev " & $coreSettingsRev &
                           "; reload and re-apply"}
      return %*{"ok": false, "error": r{"error"}.getStr("store put failed")}
    coreSettingsCache = next
    coreSettingsRev = r{"rev"}.getInt(coreSettingsRev + 1)
    return %*{"ok": true, "values": next, "rev": coreSettingsRev}
  of "reset":
    let r = dispatchSubjectCall(ct, "svc.store.call", "put",
      %*{"kind": coreSettingsKind, "id": coreSettingsId, "value": newJObject(),
         "expectRev": coreSettingsRev}, 8000)
    if not r{"ok"}.getBool(false):
      return %*{"ok": false, "error": r{"error"}.getStr("store put failed")}
    coreSettingsCache = newJObject()
    coreSettingsRev = r{"rev"}.getInt(coreSettingsRev + 1)
    return %*{"ok": true, "values": newJObject(), "rev": coreSettingsRev}
  else:
    return %*{"ok": false, "error": "core_config op must be get, patch or reset"}

type StoreRevisionConflictError* = object of IOError
  ## The store refused a conditional write; distinguish it from an outage.

proc storePutRev*(ct: CoreTools, kind, id: string, value: JsonNode,
                  expectRev = 0, timeoutMs = 5000): int =
  ## Upsert a document into the store; returns the new revision. Refusals
  ## (rev-conflict) and outages raise — callers that tolerate a lost race
  ## catch CatchableError, same split as the SDK storeclient.
  let r = dispatchSubjectCall(ct, "svc.store.call", "put",
    %*{"kind": kind, "id": id, "value": value, "expectRev": expectRev},
    timeoutMs)
  if not r{"ok"}.getBool(false):
    if r{"code"}.getStr("") == "rev-conflict":
      raise newException(StoreRevisionConflictError,
        r{"error"}.getStr("store revision conflict"))
    raise newException(IOError, r{"error"}.getStr("store put failed"))
  return r{"rev"}.getInt(0)

proc storeListItems*(ct: CoreTools, kind: string, idPrefix = "",
                     limit = 100, timeoutMs = 5000): seq[JsonNode] =
  ## List documents of a kind in id order, returning the raw items
  ## ({id, rev, value}); empty when none. An unreachable store raises.
  let r = dispatchSubjectCall(ct, "svc.store.call", "list",
    %*{"kind": kind, "idPrefix": idPrefix, "limit": limit}, timeoutMs)
  if not r{"ok"}.getBool(false):
    raise newException(IOError, r{"error"}.getStr("store list failed"))
  let items = r{"items"}
  if items != nil and items.kind == JArray:
    for item in items:
      result.add(item)

proc storeListAll*(ct: CoreTools, kind: string, idPrefix = "",
                   pageLimit = 1000, timeoutMs = 5000, after = ""): seq[JsonNode] =
  ## List EVERY document of a kind (id order) by paging the store's cursor
  ## to exhaustion. Use this instead of a single capped `list` whenever the
  ## caller must see the whole kind — resume, migration, audit.
  ##
  ## `after` starts the read at an exclusive id cursor: everything up to
  ## and including that id is skipped. Compaction's projection reload uses
  ## it to read only the span its checkpoint does not already represent
  ## (docs/research/COMPACTION.md §6.2 reload step 4).
  ##
  ## INCOMPLETE IS AN ERROR, never a short list: a store that claims more
  ## pages and then hands back no cursor (or a cursor that does not advance)
  ## used to end the loop quietly, and every caller treats the result as the
  ## whole kind — for resume that meant a low high-water mark and the next
  ## append OVERWROTE history. A caller that cannot tell "the kind ended" from
  ## "the read stopped" cannot be allowed to guess, so this raises instead and
  ## the resume refuses (fail closed) rather than picking a continuation id
  ## from a partial view.
  ##
  ## Malformed pages and non-advancing cursors raise, as do outages.
  var cursor = after
  var pages = 0
  while true:
    var args = %*{"kind": kind, "idPrefix": idPrefix, "limit": pageLimit}
    if cursor.len > 0:
      args["after"] = %cursor
    let r = dispatchSubjectCall(ct, "svc.store.call", "list", args, timeoutMs)
    if not r{"ok"}.getBool(false):
      raise newException(IOError, r{"error"}.getStr("store list failed"))
    let items = r{"items"}
    if items == nil or items.kind != JArray:
      raise newException(IOError, "store list returned malformed items for kind " & kind)
    for item in items:
      result.add(item)
    if not r{"hasMore"}.getBool(false):
      break
    let nextAfter = r{"nextAfter"}.getStr("")
    if items.len == 0 or nextAfter.len == 0 or nextAfter <= cursor:
      raise newException(IOError, "store list of kind " & kind &
        " reported more pages but no advancing cursor after " & $result.len &
        " item(s) — refusing to treat a partial read as complete")
    cursor = nextAfter
    inc pages
    if pages > 10_000:
      raise newException(IOError,
        "store list page limit exhausted for kind " & kind)

proc storeDel*(ct: CoreTools, kind, id: string, timeoutMs = 5000) =
  ## Delete a document; idempotent.
  discard dispatchSubjectCall(ct, "svc.store.call", "del",
                              %*{"kind": kind, "id": id}, timeoutMs)

# --- tool dispatch intent (issue #143) -------------------------------------
#
# Core persists the assistant message that DECLARES tool_calls before
# dispatching, and each result after it completes. Between those two writes
# nothing said a call was ever issued, so a runner killed inside the dispatch
# window left the stored transcript unable to distinguish "dispatched, effect
# landed, result lost" from "never dispatched". These records close exactly
# that window and nothing else: they are written before the publish and swept
# once a projection carrying the results has loaded.
#
# Best-effort on purpose. A store that refuses the write must not fail a turn:
# the record improves the honest wording of a post-crash report, and losing it
# degrades to today's vaguer (still honest) message.

proc toolIntentId*(convId, turnId, callId: string): string =
  convId & ":" & turnId & ":" & callId

proc argsDigest*(args: JsonNode): string =
  ## A short, stable fingerprint of the arguments a call was issued with:
  ## enough to tell two calls apart in a `toolintent` record, never a
  ## re-executable copy of them. Canonical JSON sorts object keys, so the digest
  ## does not move when a caller reorders them.
  if args == nil: return ""
  var h = 0
  for ch in canonicalJson(args):
    h = (h * 31 + ord(ch)) and 0x7FFFFFFF
  $h

proc replayDeclaration*(ct: CoreTools, tool: string): string =
  ## How this tool behaves if the same call is issued twice after a crash.
  ## `x-harness.replay: "safe"` is the only declaration that means anything;
  ## anything else — absent, an unknown value, an unregistered tool — is
  ## `never`, because guessing "safe" is how a lost `plugin_install` becomes a
  ## second install. Read from the LIVE schema at dispatch time, so a rebuilt
  ## component cannot run under its previous declaration.
  let schema = ct.cat.toolSchema(tool)
  if schema != nil and schema{"x-harness"}{"replay"}.getStr("") == "safe":
    return "safe"
  "never"

type ToolIntent* = tuple[turnId, callId, tool, component, argsDigest,
                         replay: string]

proc recordToolIntents*(ct: CoreTools, entries: openArray[ToolIntent]) =
  ## Persist the intent to dispatch, BEFORE the calls are published. An
  ## unconditional upsert (`expectRev = 0`), so a call id re-issued by a
  ## resumed turn rewrites its own record instead of conflicting with it.
  if ct.nested == nil or ct.nested.session.len == 0: return
  for e in entries:
    try:
      discard ct.storePutRev(toolIntentKind,
        toolIntentId(ct.nested.session, e.turnId, e.callId),
        %*{"conversationId": ct.nested.session, "turnId": e.turnId,
           "callId": e.callId, "tool": e.tool, "component": e.component,
           "argsDigest": e.argsDigest, "replay": e.replay,
           "startedAt": epochTime()}, expectRev = 0, timeoutMs = 2000)
    except CatchableError:
      discard

proc loadToolIntents*(ct: CoreTools, convId: string): JsonNode =
  ## The records still present at load time, keyed by call id, in the shape
  ## `healToolPairing` consumes: `{callId: {tool, replay, component}}`. An
  ## unreachable store answers an empty object, so the repair falls back to its
  ## evidence-free wording — the same thing a harness without this record says.
  result = newJObject()
  try:
    for item in ct.storeListAll(toolIntentKind, convId & ":"):
      let v = item{"value"}
      if v == nil or v.kind != JObject: continue
      let callId = v{"callId"}.getStr("")
      if callId.len == 0: continue
      result[callId] = %*{"tool": v{"tool"}.getStr(""),
                          "replay": v{"replay"}.getStr(""),
                          "component": v{"component"}.getStr("")}
  except CatchableError:
    result = newJObject()

const toolReceiptKind* = "toolreceipt"
  ## One doc per SETTLED tool call that the host actually observed (issue #151):
  ## id = `<convId>:<turnId>:<callId>`, so it sorts beside its intent record and
  ## the conversation's own sweep reclaims it.
  ##
  ## Unlike `toolintent` (a WINDOW marker, deleted once the result commits), a
  ## receipt is KEPT: it is the durable answer to "did this child really run
  ## that command / write that file?", and the evidence a completion claim is
  ## adjudicated against. It holds only what the adjudicator needs — the tool,
  ## its normalized path-shaped argument, the command's leading token and the
  ## outcome — never the raw arguments: a receipt is evidence for a REVIEWER,
  ## not a second transcript.
  ##
  ## Scope: write-effect and command tools only. A `read` receipt would let a
  ## child "corroborate" a read it never did, and nothing reads one.

proc toolReceiptId*(convId, turnId, callId: string): string =
  convId & ":" & turnId & ":" & callId

proc receiptCandidate*(tool: string, args: JsonNode, ok: bool):
    tuple[kind, path, command: string] =
  ## What (if anything) to record about this call. Deliberately narrow and
  ## DATA-driven — a per-tool `case` in core would put component knowledge
  ## where the architecture forbids it, so this reads the two schema
  ## declarations that already exist (`x-harness.effect`, `x-harness.workspace`)
  ## and derives the rest from the tool's arguments.
  result.kind = ""
  if args == nil or args.kind != JObject: return
  # A command receipt: the command's leading token, which is what a claim names.
  let cmd = args{"command"}.getStr("")
  if cmd.len > 0:
    result.kind = "command"
    let toks = cmd.strip().splitWhitespace()
    if toks.len > 0: result.command = toks[0]
    return
  # A write receipt: the first path-shaped argument. `x-harness.workspace`
  # names those fields; without it nothing path-shaped is inferred, because a
  # guessed path is worse than no receipt.
  for field in ["path", "file", "target"]:
    let v = args{field}.getStr("")
    if v.len > 0:
      result.kind = "write"
      result.path = v
      return
  let paths = args{"paths"}
  if paths != nil and paths.kind == JArray and paths.len > 0:
    result.kind = "write"
    result.path = paths[0].getStr("")

proc recordToolReceipt*(ct: CoreTools, turnId, callId, tool: string,
                        args: JsonNode, ok: bool, effect, replay: string,
                        error: string) =
  ## Persist what the host OBSERVED about a settled call (issue #151).
  ##
  ## Best-effort by construction, exactly like the intent record: evidence is a
  ## convenience for the adjudicator, and a store refusal must never fail a
  ## working turn. Absence then reads as "cannot be checked" — never as
  ## "contradicted" — which is the honest answer.
  ##
  ## Only a WRITE-effect or command tool produces one, and only path-shaped
  ## arguments are kept.
  if ct.nested == nil or ct.nested.session.len == 0: return
  let cand = receiptCandidate(tool, args, ok)
  if cand.kind.len == 0: return
  try:
    var doc = %*{"kind": cand.kind, "tool": tool, "ok": ok,
                 "callId": callId, "turnId": turnId,
                 "effect": effect, "replay": replay, "at": epochTime()}
    if cand.path.len > 0: doc["path"] = %cand.path
    if cand.command.len > 0: doc["command"] = %cand.command
    if cand.kind == "command": doc["failedCmd"] = %(not ok)
    if error.len > 0: doc["error"] = %error
    discard ct.storePutRev(toolReceiptKind,
      toolReceiptId(ct.nested.session, turnId, callId), doc,
      expectRev = 0, timeoutMs = 2000)
  except CatchableError:
    discard

proc loadToolReceipts*(ct: CoreTools, convId: string,
                       limit = 400): seq[JsonNode] =
  ## Every receipt the host kept for this conversation, oldest first. An
  ## unreachable store answers empty, so the adjudicator reports
  ## "cannot be checked" rather than accusing anyone.
  result = @[]
  if convId.len == 0: return
  try:
    for item in ct.storeListAll(toolReceiptKind, convId & ":"):
      let v = item{"value"}
      if v != nil and v.kind == JObject: result.add v
  except CatchableError:
    discard
  if result.len > limit:
    result = result[result.len - limit .. ^1]

proc settleToolIntent*(ct: CoreTools, convId, turnId, callId: string) =
  ## Delete one record once its result has been committed: from that moment the
  ## transcript is the record, and a leftover entry would make the next load
  ## report a loss that never happened. This is the LIVE half of the sweep
  ## (clearToolIntentIds is the load half); together they keep the kind bounded
  ## to calls genuinely in flight or genuinely lost.
  if convId.len == 0 or callId.len == 0: return
  try:
    ct.storeDel(toolIntentKind, toolIntentId(convId, turnId, callId),
                timeoutMs = 2000)
  except CatchableError:
    discard

proc clearToolIntentIds*(ct: CoreTools, convId: string,
                         callIds: openArray[string]) =
  ## Delete the named calls' records. Called once a projection has loaded and a
  ## record's fate is settled — its result is in the projection, or the repair
  ## reported it and the model has been told. Records for calls this load
  ## cannot see are left alone: they may belong to a live turn whose result is
  ## what gets lost next. Best-effort, like the write.
  if callIds.len == 0: return
  try:
    var wanted = initHashSet[string]()
    for c in callIds: wanted.incl c
    for item in ct.storeListAll(toolIntentKind, convId & ":"):
      let v = item{"value"}
      let callId = if v == nil or v.kind != JObject: "" else: v{"callId"}.getStr("")
      if callId.len == 0 or callId notin wanted: continue
      try: ct.storeDel(toolIntentKind, item{"id"}.getStr(""))
      except CatchableError: discard
  except CatchableError:
    discard

proc contextStatus*(ct: CoreTools, sessionId: string): JsonNode =
  ## Read-only context health for one conversation: the numbers an operator (or
  ## the model itself) needs to see a loss coming, and to reconstruct one that
  ## already happened.
  ##
  ## Every field is a projection of state that already exists (header,
  ## projection record, compaction_input records, notice nodes). Nothing here
  ## mutates, sends, or starts a run: it is the read half only, so it is safe to
  ## call mid-turn. Usage is the last persisted sample, not a live request
  ## measurement; independent store reads are not an atomic snapshot.
  var doc = %*{"sessionId": sessionId}
  let header = ct.storeGetItem("conversation", sessionId)
  if header.value == nil:
    return %*{"error": "no conversation '" & sessionId & "'"}
  let h = header.value
  # The window and the two lines. The same arithmetic the runner uses
  # (trimThreshold with the declared output reserve), so the numbers a UI shows
  # are the numbers admission acts on rather than a second estimate.
  let window = h{"context"}.getInt(0)
  let lines = contextThresholds(window, h{"output"}.getInt(0))
  let trimAt = lines.trimAt
  let warnAt = lines.warnAt
  let used = h{"contextUsed"}.getInt(0)
  doc["window"] = %window
  doc["used"] = %used
  doc["usageSource"] = %"last-persisted"
  doc["trimAt"] = %trimAt
  doc["warnAt"] = %warnAt
  doc["outputReserve"] = %lines.reserve
  if h{"promptTokens"} != nil: doc["promptTokens"] = h{"promptTokens"}
  if window > 0:
    doc["usedPercent"] = %int(used.float * 100.0 / window.float)
    doc["trimPercent"] = %int(trimAt.float * 100.0 / window.float)
    doc["headroomTokens"] = %max(trimAt - used, 0)
    # The one-line verdict a caller should act on, rather than making every
    # consumer re-derive it from three numbers.
    doc["state"] = %(if used >= trimAt: "trim-needed"
                     elif used >= warnAt: "warning"
                     else: "ok")
  # Loss accounting: what a trim dropped, and why compaction did not prevent it.
  let trimThrough = h{"trimThrough"}.getInt(0)
  if h{"reclaimable"} != nil: doc["reclaimable"] = h{"reclaimable"}
  doc["trimThrough"] = %trimThrough
  if trimThrough > 0:
    doc["lostRecallRef"] = %*{"source": "canonical",
                              "id": sessionId & ":" & align($1, 6, '0')}
  let failures = h{"compactFailures"}.getInt(0)
  if failures > 0:
    doc["compactFailures"] = %failures
    doc["compactReason"] = %h{"compactReason"}.getStr("")
  # The projection: which generation is installed and what it covers, so a
  # caller can tell "summarized" from "only ever trimmed".
  let projection = ct.storeGetItem("context_projection", sessionId)
  if projection.value != nil and projection.value.kind == JObject:
    doc["projection"] = %*{
      "generation": projection.value{"generation"}.getInt(0),
      "covered": projection.value{"covered"},
      "retained": projection.value{"retained"}.len,
      "prunes": projection.value{"prunes"}.len}
  else:
    doc["projection"] = newJNull()
  # Retained inputs may belong to failed, orphaned or in-flight attempts.
  # Presence alone is not a retryability verdict. Never inline their pages.
  var snapshots = newJArray()
  try:
    for item in ct.storeListAll("compaction_input", sessionId & ":"):
      let id = item{"id"}.getStr("")
      if ":p" in id: continue
      let v = item{"value"}
      snapshots.add(%*{"id": id,
                       "trigger": (if v != nil: v{"trigger"}.getStr("") else: ""),
                       "createdAt": (if v != nil: v{"createdAt"}.getFloat(0.0) else: 0.0),
                       "canonicalHigh": (if v != nil: v{"canonicalHigh"}.getInt(0) else: 0),
                       "bytes": (if v != nil: v{"contentBytes"}.getInt(0) else: 0)})
  except CatchableError as e:
    doc["snapshotError"] = %e.msg
  doc["retainedSnapshots"] = snapshots
  # Tool-pair repairs: a tool result that never reached the store (an outage, a
  # runner killed mid-persist) is repaired when the projection loads, and this
  # ledger is the durable record of what was lost — the transcript itself keeps
  # its gap, because canonical history is never rewritten.
  try:
    let repaired = ct.storeGetItem(toolPairRepairKind, sessionId).value
    doc["toolPairRepair"] =
      if repaired != nil and repaired.kind == JObject: repaired else: newJNull()
  except CatchableError as e:
    doc["toolPairRepairError"] = %e.msg
  # Surviving dispatch records (kind toolintent, issue #143): calls that were
  # issued and whose fate this conversation has not settled yet. They are the
  # evidence behind the wording of a synthesized result, and reading them here
  # is what lets an operator see the same thing the model was told.
  try:
    let intents = ct.loadToolIntents(sessionId)
    doc["dispatchIntents"] = intents
  except CatchableError as e:
    doc["dispatchIntentsError"] = %e.msg
  # Omission notices are synthetic projection nodes, NOT canonical messages.
  # Report durable loss attribution instead of scanning the entire transcript
  # (which cannot find the runner's notices). This is not their rendered text.
  var notices = newJArray()
  if trimThrough > 0:
    notices.add(%*{"kind": "history_omitted_without_summary",
      "through": trimThrough, "recallRef": doc["lostRecallRef"],
      "compactFailures": failures,
      "compactReason": h{"compactReason"}.getStr("")})
  doc["lossNotices"] = notices
  doc

proc invokeTool(ct: CoreTools, args: JsonNode,
                defaultTimeoutMs: int): JsonNode =
  let target = args{"tool"}.getStr("")
  let arguments = args{"arguments"}
  if target.len == 0 or arguments == nil or arguments.kind != JObject:
    raise newException(ValueError,
      "invoke needs tool and an arguments object")
  var name = target
  if ct.cat.toolSchema(name) == nil and name.contains('.'):
    # tolerate "component.tool" spellings (the LLM writes them naturally);
    # the tool namespace is flat, bare names are canonical
    name = name.split('.')[^1]
  let schema = ct.cat.toolSchema(name)
  # deliberately name-free: the error must be identical for unknown and
  # hidden tools, or invoke becomes an existence oracle (tests/t_discover.nim)
  if name == "invoke" or schema == nil or schema.isHidden():
    raise newException(ValueError,
      "tool is not available through invoke — discover lists the exact names")
  # Dispatch the RESOLVED bare name: the dotted spelling is accepted at the
  # lookup, but the tool namespace is flat — dispatching the raw string sent
  # the tolerated `component.tool` spelling to the component as its literal
  # tool name (A632).
  return ct.dispatchToolCall(name, arguments, defaultTimeoutMs)

proc spawnWaitMs(): int =
  ## core.spawn's registration wait (NIF_SPAWN_WAIT_MS, default 5000 ms,
  ## clamped to 250..120000). The wait ends early on a recorded refusal —
  ## the knob only bounds how long a silent component may take to register.
  let raw = getEnv("NIF_SPAWN_WAIT_MS", "5000").strip()
  try: result = parseInt(raw)
  except CatchableError: result = 5000
  result = max(250, min(result, 120_000))

proc awaitSpawnRegistration(ct: CoreTools, name: string, waitMs: int): bool

proc claimRootsFor*(primary, isolation: string,
                    granted: openArray[string] = []): seq[string] =
  ## The ONE rule for "which trees may this conversation WRITE to". Both the
  ## write fence (workspaceRootsFor, which feeds lock_acquire) and the model's
  ## readback (session_info.workspace.writable) call it, so the fence a
  ## conversation is TOLD about is the fence it actually has. Two independent
  ## computations of the same policy is how a report starts lying.
  ##
  ## `shared` = the whole discovered set; `worktree` = the conversation's own
  ## tree plus the human's GRANTS.
  ##
  ## Grants survive isolation on purpose. Isolation narrows what git
  ## DISCOVERY hands the conversation — the primary and its siblings arrive
  ## automatically, so a worktree conversation could edit `main` without
  ## deciding to. A grant is the opposite kind of fact: a human said "this tree
  ## too", explicitly, in this conversation. Dropping it made `/roots add`
  ## silently stop working the moment isolation was on, and a fence that
  ## discards deliberate human decisions to be conservative is not conservative
  ## — it is just wrong about what the human asked for.
  let own = normalizeRoot(primary)
  var kept: seq[string]
  if isolation != "worktree":
    for r in computeWorkspaceRoots(primary):
      if r notin kept: kept.add r
  if own.len > 0 and own notin kept: kept.add own
  for g in granted:
    if g.len > 0 and g notin kept: kept.add g
  # The conversation's own tree is first: it is the one every relative path
  # resolves against and the one a caller means by "here". Built explicitly
  # rather than reordered in place, so the rule stays readable.
  if own.len == 0: return kept
  var ordered = @[own]
  for r in kept:
    if r != own: ordered.add r
  ordered

# --- conversation sandbox policy (stage A: persist, don't enforce) ----------
#
# The effective policy is a SECURITY decision, so it lives in its own store
# document with a revision and compare-and-set writes, not in the conversation
# header's best-effort merge helper. Two reasons, both about failure modes a
# header write has and this one must not:
#
# - a swallowed write failure would leave the live policy and the reloaded one
#   different, and the reloaded one is what the next turn actually gets;
# - a header merge is last-writer-wins, so two concurrent human edits could
#   silently drop one — here a stale revision is an explicit refusal.
#
# `enabled` is NOT enforcement. Nothing reads it to confine anything yet: it
# records what the human asked for, and every readback says `enforced: false`
# until a stage that actually confines something lands. See
# docs/research/SANDBOX-NEXT-SLICE.md.
const SandboxPolicyKind = "sandboxpolicy"

proc sandboxPolicyId(session: string): string = session & ":policy"

proc loadSandboxPolicy*(ct: CoreTools, session, workspace: string):
    tuple[policy: SandboxPolicy, rev: int, persisted: bool] =
  ## Only an absent record means the initially-off default. Store failures and
  ## malformed records must propagate: treating either as off disables a
  ## previously enabled policy exactly when its authority is unavailable.
  if session.len == 0 or workspace.len == 0:
    raise newException(ValueError, "sandbox policy needs a session and workspace")
  result.policy = initialSandboxPolicy(workspace)
  let item = ct.storeGetItem(SandboxPolicyKind, sandboxPolicyId(session))
  if item.value == nil: return
  result.policy = decodeSandboxPolicy(item.value)
  result.rev = item.rev
  result.persisted = true

proc saveSandboxPolicy*(ct: CoreTools, session: string, policy: SandboxPolicy,
                        expectRev: int): tuple[ok: bool, rev: int, error: string] =
  ## Persist an edited policy. Positive revisions are compare-and-set; -1 is
  ## create-only, and 0 is an unconditional upsert per the store contract.
  if session.len == 0:
    return (false, 0, "a conversation id is required")
  try:
    let rev = ct.storePutRev(SandboxPolicyKind, sandboxPolicyId(session),
                             encodeSandboxPolicy(policy), expectRev = expectRev)
    return (true, rev, "")
  except StoreRevisionConflictError:
    return (false, 0, "the policy changed since you looked at it (revision conflict) — reload and re-apply")
  except CatchableError as e:
    return (false, 0, "could not persist the policy: " & e.msg)

proc inheritSandboxPolicyFor*(ct: CoreTools, parentSession, childSession,
                              childWorkspace: string) =
  ## Snapshot the parent's policy into a child at birth. An unreadable parent
  ## or failed child write raises: defaulting to off would widen authority.
  ## Existing-child revocation remains a separate lifecycle decision.
  if parentSession.len == 0 or childSession.len == 0:
    raise newException(ValueError, "sandbox inheritance needs parent and child")
  let parent = ct.loadSandboxPolicy(parentSession, childWorkspace).policy
  var inherited = inheritSandboxPolicy(parent)
  if inherited.enabled:
    # A child-supplied cwd is not an authority grant. Resolve aliases before
    # checking containment; siblings must be explicitly approved by the human.
    # realPathOf, not expandFilename: a child workspace whose directory does not
    # exist yet makes expandFilename RAISE, surfacing as an obscure OS error
    # instead of a policy refusal. realPathOf resolves through the deepest
    # existing ancestor, so an unchosen directory is simply compared.
    let workspace = realPathOf(childWorkspace)
    var allowed = false
    for root in inherited.writeRoots:
      let resolved = realPathOf(root)
      if workspace == resolved or workspace.startsWith(resolved & DirSep):
        allowed = true
    if not allowed:
      raise newException(ValueError, "child workspace is outside sandbox write roots")
  elif childWorkspace.len > 0:
    inherited.ensureWorkspace(childWorkspace)
  let saved = ct.saveSandboxPolicy(childSession, inherited, expectRev = -1)
  if not saved.ok:
    raise newException(IOError, "sandbox inheritance failed: " & saved.error)



# Forward declarations: handleCoreTool (below) runs the hook gate for core's
# own tools, while the gate itself is defined near dispatchToolCall where the
# component-side gate lives. Same-cycle definitions, so these declarations are
# the ordering bridge.
proc enforceHookGate*(ct: CoreTools, tool, component, effect: string,
                      args: JsonNode): string
proc consumeHookAskGrant*(tool: string, args: JsonNode): bool
proc clearHookAskGrant*()

# --- session_branch (issue #67) -------------------------------------------
# A human's "branch this conversation at this completed turn": a NEW root
# conversation whose history is the balanced replay-valid prefix up to that
# boundary. Reuses the agent component's fork cut (sdk/niffler/forkcut is the
# single implementation) and the same store-ownership exception: the copy
# happens before the derived conversation's runner exists, so there is no
# concurrent writer for its id.
#
# Why this is core and not a component: branching is a client/human operation
# on core-owned records, the same authorization path that may call `session`
# today — it must not need a parent conversation, an agent job, or depth
# authorization. The model-facing fork (`agent_spawn {fork}`) and the hidden
# peer fork (`agent_fork`) stay where they are.

proc sessionBranch(ct: CoreTools, args: JsonNode): JsonNode =
  ## Use a completed boundary to start an independent conversation. Only the
  ## client chooses this cut; the model's delegation path stays supervised.
  let source = args{"sessionId"}.getStr("").strip()
  if source.len == 0:
    return %*{"error": "session_branch needs sessionId", "code": "bad-request"}
  let header = ct.storeGetItem("conversation", source).value
  # Select and copy the SAME read. A second list could race source deletion
  # or replacement, leaving validated indices pointing into another log.
  let items = ct.storeListAll("message", source & ":")
  if items.len == 0 and header == nil:
    return %*{"error": "no conversation '" & source & "'", "code": "no-such-conversation"}
  var values: seq[JsonNode]
  for item in items:
    let value = item{"value"}
    if value == nil or value.kind != JObject or item{"id"}.getStr("").len == 0 or
        value{"conversationId"}.getStr(source) != source:
      return %*{"error": "invalid source transcript", "code": "branch-source-invalid"}
    values.add value
  let blocks = forkBlocks(values)
  if blocks.len == 0:
    return %*{"error": "nothing to branch: no completed turn", "code": "no-completed-turn"}
  let boundary = args{"from"}
  var turns = blocks.len
  if boundary != nil:
    turns = boundary.getInt(0)
    if boundary.kind == JString:
      for i, span in blocks:
        if items[span.stop - 1]{"id"}.getStr("") == boundary.getStr():
          turns = i + 1
          break
    if turns < 1 or turns > blocks.len:
      return %*{"code": "branch-boundary-invalid",
        "error": "from must name a completed turn (1.." & $blocks.len &
                 ") or its final assistant message id"}
  let upto = items[blocks[turns - 1].stop - 1]{"id"}.getStr()
  let requested = args{"cwd"}.getStr("").strip()
  let inherited = header{"cwd"}.getStr("").strip()
  let cwd = normalizeRoot(if inherited.len == 0: ct.root else: inherited)
  if not dirExists(cwd) or (requested.len > 0 and normalizeRoot(
      if requested.isAbsolute: requested else: ct.root / requested) != cwd):
    return %*{"code": "bad-request", "error": "branch requires the source workspace"}
  let thinking = args{"thinking"}.getStr(header{"thinkingEffort"}.getStr(""))
  if thinking notin ["", "none", "minimal", "low", "medium", "high", "xhigh", "max"]:
    return %*{"code": "bad-request", "error": "invalid thinking effort"}
  let profile = args{"toolset"}.getStr(args{"profile"}.getStr("")).strip()
  if profile.len > 0 and ct.storeGetItem("toolset", profile).value == nil and
      ct.storeGetItem("profile", profile).value == nil:
    return %*{"code": "bad-request", "error": "unknown toolset: " & profile}
  let child = "conv-" & newId()
  let plan = copyPlan(values, blocks[0 ..< turns], child)
  let origin = %*{"session": source, "atSeq": upto, "reason": "branch"}
  let cut = %*{"source": source, "uptoId": upto, "copied": plan.records.len,
               "copiedTurns": turns, "skipped": plan.skipped}
  let title = args{"title"}.getStr(header{"title"}.getStr(""))
  let provider = args{"provider"}.getStr(header{"providerOverride"}.getStr(""))
  let model = args{"model"}.getStr(if args{"provider"} != nil: ""
                                   else: header{"modelOverride"}.getStr(""))
  var seed = %*{"title": title, "providerOverride": provider, "modelOverride": model,
                "thinkingEffort": thinking, "createdAt": epochTime(),
                "cwd": cwd, "cwdPinned": true, "messageCount": plan.records.len}
  if args{"profile"} != nil or args{"toolset"} != nil:
    seed["branchToolset"] = %profile
  # Fork ownership exception: one create-only seed before the new id has a
  # runner. Publish the discoverable header LAST. A missing acknowledgement
  # is ambiguous, so never overwrite or roll back a possibly live session.
  for i, rec in plan.records:
    discard ct.storePutRev("message", child & ":" & align($(i + 1), 6, '0'),
                           rec, expectRev = -1)
  discard ct.storePutRev("sessionmeta", child, %*{"origin": origin, "branch": cut},
                         expectRev = -1)
  discard ct.storePutRev("conversation", child, seed, expectRev = -1)
  %*{"ok": true, "sessionId": child, "cwd": cwd, "title": title,
     "provenance": {"source": source, "uptoId": upto, "copiedTurns": turns,
                    "copiedMessages": plan.records.len, "skipped": plan.skipped}}

proc handleCoreTool*(ct: CoreTools, tool: string, args: JsonNode): JsonNode =
  # A direct core-tool call (not via dispatchToolCall) starts a fresh gate
  # context, so a stale hook-ask grant cannot leak into it.
  clearHookAskGrant()
  # The hook gate for core's OWN tools (issue #146). This is the one place
  # every path reaches: a direct svc.core.call from a component or the cli,
  # a runner's forwarded core-tool call, and the local branch in
  # dispatchToolCall. Putting it here is what makes "the gate runs for core
  # tools too" true instead of true only for the runner path.
  # `catalog` is EXEMPT, and the reason is bootstrap: a session runner seeds
  # its entire tool catalog from `catalog {op: "snapshot"}` through this gate.
  # Gating it meant a dead policy component made the seed fail, so every tool
  # in the new runner became "not available" with an error that named the
  # wrong thing — the policy would have bricked the harness instead of
  # refusing one call. It is read-only introspection; the actions worth
  # policing are the tool calls the catalog leads to.
  if tool != "catalog":
    let gateSchema = ct.cat.toolSchema(tool)
    let gateEffect = if gateSchema == nil: "write"
                     else: gateSchema{"x-harness"}{"effect"}.getStr("write")
    let refusal = ct.enforceHookGate(tool, "core", gateEffect, args)
    if refusal.len > 0:
      return %*{"error": refusal, "code": "E_HOOK_DENIED"}
  # the self-extension / destructive tools change the harness — human gate first
  if tool in ["spawn", "kill", "remove", "conversation_delete"] and
      ct.approval != nil:
    # A hook ask already put this exact call to the human.
    if consumeHookAskGrant(tool, args):
      echo "core: " & tool & " already approved through a hook ask"
    elif not ct.approval.ask(tool, args):
      return %*{"error": "approval denied for " & tool}
  case tool
  of "session_branch":
    try: return ct.sessionBranch(args)
    except CatchableError as e:
      return %*{"code": "store-unreachable", "error": "branch not confirmed: " & e.msg}
  of "core_config":
    ## Core's own declared configuration domain (see coreConfigOp). Hidden
    ## infrastructure: `config` is its only caller.
    return coreConfigOp(ct, args)
  of "activity_list":
    ## Latest durable completion per conversation, not a time-ordered log.
    let limit = args{"limit"}.getInt(100)
    if limit < 1 or limit > 1000:
      raise newException(ValueError, "activity_list limit must be 1..1000")
    let page = dispatchSubjectCall(ct, "svc.store.call", "list",
      %*{"kind": "activity", "after": args{"after"}.getStr(""), "limit": limit}, 5000)
    if not page{"ok"}.getBool(false):
      raise newException(IOError, "activity store list failed")
    var items = newJArray()
    if page{"items"} != nil:
      for item in page["items"]: items.add(item["value"])
    return %*{"items": items, "hasMore": page{"hasMore"}.getBool(false),
              "nextAfter": page{"nextAfter"}.getStr("")}
  of "ui":
    ## Numbered interactive clients with renewable leases (core/uireg.nim).
    ## UIs claim conversations so a second TUI is told who owns one instead
    ## of silently joining its stream. Coordination only — see the module
    ## comment for the trust boundary.
    if ct.uiReg == nil:
      return %*{"error": "ui registry is not available in this context"}
    return handleUi(ct.uiReg, args)
  of "spawn":
    ## Register and start a built component binary; it announces itself on
    ## connect and becomes available through discover/invoke. Persisted via
    ## the store component so it survives restarts (persistence of shape).
    ## The call reports ok only after the registration landed in the catalog
    ## (#79): a refused registration or a timeout fails the call with the
    ## catalog's reason and a log tail, and rolls the attempt back — no
    ## false success, no poisoned name, no persisted broken shape.
    let name = args{"name"}.getStr("")
    let binary = args{"binary"}.getStr("")
    let replicas = args{"replicas"}.getInt(1)
    if name.len == 0 or binary.len == 0:
      return %*{"error": "spawn needs name and binary"}
    if replicas < 1 or replicas > 16:
      return %*{"error": "spawn replicas must be between 1 and 16"}
    # Optional argv passed through to the binary (e.g. mcp-bridge --server fs).
    # Persisted in the component record so boot restore relaunches the same
    # instances; every replica of a name shares the same argv.
    var spawnArgs: seq[string]
    if args{"args"} != nil:
      if args{"args"}.kind != JArray:
        return %*{"error": "spawn args must be an array of strings"}
      for a in args{"args"}:
        if a.kind != JString:
          return %*{"error": "spawn args must be strings"}
        spawnArgs.add(a.getStr())
    for child in ct.sup.children:
      if child.name == name:
        return %*{"error": "component already supervised: " & name}
    let abs = if binary.startsWith("/"): binary else: ct.sup.root / binary
    if not fileExists(abs):
      return %*{"error": "binary not found: " & abs}
    # A previous attempt's refusal must not fail this one: the wait below
    # ends early on a recorded rejection, so a stale record would report the
    # old reason for a corrected component that is registering fine (the
    # documented fix-the-name-and-spawn-again flow).
    ct.cat.clearRejection(name)
    for i in 0 ..< replicas:
      discard ct.sup.addChild(name, abs, rpOnFailure, spawnArgs)
      ct.sup.startChild(ct.sup.children[^1])
    let waitMs = spawnWaitMs()
    if not awaitSpawnRegistration(ct, name, waitMs):
      let refusal = ct.cat.lastRejection(name)
      let timedOut = refusal.len == 0
      # Roll back before reading the logs: stopping the replicas flushes
      # their last lines. Nothing is persisted and no catalog entry remains,
      # so the name is free for an immediate corrected re-spawn.
      discard ct.sup.removeChild(name)
      ct.cat.dropComponent(name)
      let tail = ct.sup.childLogTail(name, replicas, 20)
      let detail = if timedOut:
                     "did not register within " & $waitMs &
                     " ms (raise NIF_SPAWN_WAIT_MS for slow components)"
                   else: refusal & " — fix the name, rebuild and spawn again"
      # The MESSAGE is the only channel a bus caller has: core tools reached
      # through svc.core.call (the model via its runner, the cli, an
      # operator) come back as an error envelope, which keeps `error` and
      # drops the rest of the payload. So the evidence rides the text; the
      # structured fields are for in-process callers.
      var msg = "spawn failed — " & detail
      if tail.len > 0:
        var t = tail.replace("\n", " | ")
        if t.len > 1200: t = t[0 ..< 1200] & "…"
        msg &= " (log tail: " & t & ")"
      return %*{"ok": false, "name": name, "replicas": replicas,
                "error": msg, "logTail": tail}
    try:
      discard ct.storePutRev("component", name,
        %*{"name": name, "binary": abs, "policy": "on-failure",
           "replicas": replicas, "args": spawnArgs,
           "addedAt": epochTime()})
    except CatchableError as e:
      # Honest failure: the component runs and is registered, but the shape
      # will not survive a restart — the caller must know (a store outage
      # is not a plain success).
      return %*{"ok": false, "name": name, "replicas": replicas,
                "registered": true,
                "error": "spawn started component '" & name &
                  "' and it is registered, but its record was not persisted " &
                  "(store unreachable): " & e.msg &
                  " — it will not be restored on the next boot; kill it and " &
                  "spawn again once the store is back, or core.remove it"}
    var toolNames = newJArray()
    for t in ct.cat.components[name].tools:
      if t.name != "selftest": toolNames.add(%t.name)
    return %*{"ok": true, "name": name, "replicas": replicas,
              "tools": toolNames}
  of "kill":
    ## Stop a running component: drain, then terminate. It stays persisted
    ## in the store and is restored on the next boot.
    let name = args{"name"}.getStr("")
    if name.len == 0:
      return %*{"error": "kill needs name"}
    if not ct.sup.removeChild(name):
      return %*{"error": "no such component: " & name}
    ct.cat.dropComponent(name)
    return %*{"ok": true, "name": name, "persisted": true}
  of "remove":
    ## Stop a component AND delete its persisted record, so it does not
    ## come back on the next boot.
    let name = args{"name"}.getStr("")
    if name.len == 0:
      return %*{"error": "remove needs name"}
    discard ct.sup.removeChild(name)
    ct.cat.dropComponent(name)
    try:
      ct.storeDel("component", name)
    except CatchableError as e:
      echo "core: warning — component record not deleted (store down?): " & e.msg
    return %*{"ok": true, "name": name, "persisted": false}
  of "toolset", "profile":
    ## Named toolsets (store kind "toolset"; pre-rename docs under "profile"):
    ## persistent selector lists resolved once into a conversation's direct
    ## toolset at its first turn. Admin-time surface — onDemand, so
    ## conversations that never touch it pay nothing. list/get resolve against
    ## the live catalog to report toolCount/estTokens/missing for pickers and
    ## budget checks; save/delete just manage the stored selector list.
    ##
    ## "profile" is the pre-rename tool name, routed here unchanged: a released
    ## TUI calls it, and the tool stays REGISTERED (hidden) so those calls keep
    ## working. Same for the response key below `toolsets`/`profiles`. The
    ## whole alias surface is deleted together once clients have moved.
    let preRename = tool == "profile"
    let label = if preRename: "profile" else: "toolset"
    let op = args{"op"}.getStr("")
    case op
    of "list":
      # Both kinds, deduped by name with "toolset" winning: a store may hold
      # docs saved before the rename under the old kind.
      var items = newJArray()
      var seen = initHashSet[string]()
      for kind in ["toolset", "profile"]:
        for item in ct.storeListItems(kind):
          let key = item{"id"}.getStr("")
          if key.len == 0 or key in seen: continue
          seen.incl(key)
          let doc = item{"value"}
          var selectors: seq[string]
          if doc{"tools"} != nil and doc{"tools"}.kind == JArray:
            for sel in doc{"tools"}:
              if sel.getStr("").len > 0: selectors.add(sel.getStr(""))
          let (direct, missing) = ct.cat.resolveProfile(ct.cat.promptTools(),
                                                        selectors)
          items.add(%*{"name": key, "kind": kind,
                       "tools": doc{"tools"}, "note": doc{"note"}.getStr(""),
                       "toolCount": direct.len, "estTokens": profileTokens(direct),
                       "missing": missing})
      # Both response keys, so old and new readers work: the renamed key is
      # canonical, the old one is the deprecated alias.
      return %*{"toolsets": items, "profiles": items}
    of "get":
      let name = args{"name"}.getStr("")
      if name.len == 0:
        return %*{"error": label & " get needs name"}
      var (doc, rev) = ct.storeGetItem("toolset", name)
      if doc == nil:
        (doc, rev) = ct.storeGetItem("profile", name)
      if doc == nil:
        return %*{"error": "toolset '" & name & "' not found"}
      var selectors: seq[string]
      if doc{"tools"} != nil and doc{"tools"}.kind == JArray:
        for sel in doc{"tools"}:
          if sel.getStr("").len > 0: selectors.add(sel.getStr(""))
      let (direct, missing) = ct.cat.resolveProfile(ct.cat.promptTools(), selectors)
      var names = newJArray()
      for tool in direct: names.add(tool{"name"})
      return %*{"name": name, "tools": doc{"tools"}, "note": doc{"note"},
                "resolved": names, "missing": missing,
                "estTokens": profileTokens(direct), "rev": rev}
    of "save":
      let name = args{"name"}.getStr("")
      let tools = args{"tools"}
      if name.len == 0 or tools == nil or tools.kind != JArray:
        return %*{"error": label & " save needs name and a tools selector array"}
      # New saves land under the current kind. A pre-rename doc of the same
      # name is NOT deleted here: leaving it means a rollback to an older
      # binary still finds what it wrote, which is the point of a rename with
      # an alias window.
      discard ct.storePutRev("toolset", name,
        %*{"name": name, "tools": tools, "note": args{"note"}.getStr(""),
           "updatedAt": epochTime()})
      return %*{"ok": true, "name": name}
    of "delete":
      let name = args{"name"}.getStr("")
      if name.len == 0:
        return %*{"error": label & " delete needs name"}
      # Delete BOTH kinds: removal is removal, and a leftover pre-rename doc
      # would resurrect the toolset on the next list.
      ct.storeDel("toolset", name)
      ct.storeDel("profile", name)
      return %*{"ok": true, "name": name}
    else:
      return %*{"error": label & " op must be list, get, save or delete"}
  of "conversation_delete":
    ## Delete a conversation and everything hanging off it: the runner
    ## (killed first — a live turn would resurrect records), the header,
    ## every message, the frozen toolset snapshot, subagent lineage, and
    ## any durable agent jobs pointing at this session. This is the
    ## conversation-deletion surface agent lineage cleanup waited on.
    let sessionId = args{"sessionId"}.getStr("")
    if sessionId.len == 0:
      return %*{"error": "conversation_delete needs sessionId"}
    var deleted = 0
    if ct.sup != nil:
      discard ct.sup.removeChild(subjects.runnerName(sessionId))
      ct.cat.dropComponent(subjects.runnerName(sessionId))
    try:
      discard ct.dispatchToolCall("del",
        %*{"kind": "conversation", "id": sessionId})
      inc deleted
    except CatchableError as e:
      echo "core: warning — conversation header not deleted: " & e.msg
    try:
      # storeListAll pages: a single `list` clamps limit to 1000, so asking
      # for 10_000 here silently left every message past the first 1000 in
      # the store after a delete.
      for item in ct.storeListAll("message", sessionId & ":"):
        try:
          discard ct.dispatchToolCall("del",
            %*{"kind": "message", "id": item{"id"}.getStr("")})
          inc deleted
        except CatchableError:
          discard
      # Per-conversation component state lives in one document per
      # (conversation, thing), addressed under the session id, so it goes with
      # the conversation that owns it instead of lingering in the store
      # forever: edit's undo records and seen digests, the async LSP verdicts,
      # and the skills load ledger (which stops a repeat skill_load from
      # re-delivering a body the conversation already holds).
      # `toolintent` belongs here too: its records are addressed under the
      # conversation id, and a leaked one would make this conversation's id
      # report a dispatch that belongs to history nobody can read any more.
      # `toolreceipt` (the host's settled-call receipts, ids
      # `<convId>:<turnId>:<callId>`) is the one kind of these that outlives
      # its call by design, so the conversation's own sweep is what reclaims
      # it — leave it out and a delete strands evidence forever.
      for kind in ["edit-undo", "edit-seen", "diagnostic", "skill-load",
                   toolIntentKind, toolReceiptKind]:
        for item in ct.storeListAll(kind, sessionId & ":"):
          try:
            discard ct.dispatchToolCall("del",
              %*{"kind": kind, "id": item{"id"}.getStr("")})
            inc deleted
          except CatchableError:
            discard
    except CatchableError as e:
      echo "core: warning — conversation messages not deleted: " & e.msg
    # Attachment pixels are their own docs (kinds "attachment" metadata +
    # "attachmentdata" pixels, ids under the session's message keys — see
    # core/attachments.nim). Deleting the messages leaves them orphaned and
    # permanently unreferenced, so sweep them with the rest of the
    # conversation. Enumerating the METADATA kind is what makes this work:
    # a `list` page of pixel docs would exceed the bus max_payload after two
    # images and the reply would never arrive. Both kinds are swept by the
    # same derived id, and the pixels kind is swept by prefix too, so a
    # metadata write that failed cannot strand an orphan. The kind names live
    # here (attachments.nim is deliberately pure, like compaction.nim) beside
    # the writer that uses them — keep the two in step.
    try:
      for kind in ["attachment", "attachmentdata"]:
        try:
          for item in ct.storeListAll(kind, sessionId & ":"):
            try:
              ct.storeDel(kind, item{"id"}.getStr(""))
            except CatchableError:
              discard
        except CatchableError as e:
          echo "core: warning — conversation " & kind & " docs not deleted: " & e.msg
    except CatchableError as e:
      echo "core: warning — conversation attachments not deleted: " & e.msg
    for slot in 0 .. checkpointDepth:
      try: ct.storeDel(checkpointKind, checkpointSlot(sessionId, slot))
      except CatchableError as e: echo "core: checkpoint cleanup: " & e.msg
    for rec in [("context_projection", sessionId),
                ("session", sessionId & ":tools"),
                ("activity", sessionId),
                ("sessionmeta", sessionId)]:
      try:
        discard ct.dispatchToolCall("del",
          %*{"kind": rec[0], "id": rec[1]})
        inc deleted
      except CatchableError:
        discard
    try:
      let jobs = ct.dispatchToolCall("list",
        %*{"kind": "agentjob", "limit": 10_000})
      let items = jobs{"items"}
      if items != nil:
        for item in items:
          if item{"value"}{"sessionId"}.getStr("") == sessionId:
            try:
              discard ct.dispatchToolCall("del",
                %*{"kind": "agentjob", "id": item{"id"}.getStr("")})
              inc deleted
            except CatchableError:
              discard
    except CatchableError:
      discard
    return %*{"ok": true, "sessionId": sessionId, "deleted": deleted}
  of "admission_get":
    ## Read-only receipt read for a delegated turn's worker-side admission
    ## (docs/FLEET.md §4). The requester uses this to reconcile an activation
    ## whose reply it lost; it never starts, resumes or repairs work itself.
    let admSession = args{"session"}.getStr("").strip()
    let admKey = args{"key"}.getStr("")
    if admSession.len == 0 or admKey.len == 0:
      return %*{"error": "admission_get needs session and key"}
    if not validAdmissionKey(admKey):
      return %*{"error": "admission key must be 1..128 of [A-Za-z0-9._:-]"}
    try:
      let found = ct.storeGetItem(admissionKind,
        admissionDocId(admSession, admKey))
      if found.value == nil:
        return %*{"ok": true, "known": false, "session": admSession,
                  "key": admKey,
                  "note": "no admission recorded: no turn was accepted under this key"}
      return %*{"ok": true, "known": true,
                "state": found.value{"state"}.getStr(""),
                "ageSeconds": max(0.0, epochTime() -
                  found.value{"acceptedAt"}.getFloat(0)),
                "admission": publicAdmission(found.value)}
    except CatchableError as e:
      return %*{"error": "admission unreadable: " & e.msg}
  of "session_prepare":
    ## Delegated child-runner preparation for components (agent): returns the
    ## runner's direct subject WITHOUT running a turn — going through the
    ## session tool instead would forward the call and the mid-turn runner
    ## would refuse it with "busy".
    if ct.prepareSession == nil:
      return %*{"error": "session_prepare is not available in this context"}
    return ct.prepareSession(args{"sessionId"}.getStr(""))
  of "sandbox_inherit":
    ## Snapshot a parent's sandbox policy into a child at birth. Core owns this
    ## because it owns policy storage and revisioning; the agent component asks
    ## rather than growing a second copy of the rule. Only the BIRTH path may
    ## call it, and the child's own human control path cannot widen what it
    ## received (a session with a parent is refused sandbox changes).
    let parent = args{"parent"}.getStr("")
    let child = args{"sessionId"}.getStr("")
    if parent.len == 0 or child.len == 0 or parent == child:
      return %*{"error": "sandbox_inherit needs distinct parent and sessionId"}
    ct.inheritSandboxPolicyFor(parent, child, args{"workspace"}.getStr(""))
    let inherited = ct.loadSandboxPolicy(child, args{"workspace"}.getStr(""))
    return %*{"ok": true, "enabled": inherited.policy.enabled,
              "rev": inherited.rev}
  of "catalog":
    # A late-joining client seeds from this snapshot. Drain registrations that
    # arrived before its request so the snapshot cannot lag the live bus.
    ct.cat.pump()
    if args{"op"}.getStr("") == "list":
      ## `root`/`gitHash` identify the owning harness: attach/probe logic
      ## (core boot, ensureHarness in both SDKs) only ever attaches to a bus
      ## whose core serves THIS root — a foreign core on 4222 must never be
      ## adopted, and users can see which clone they are talking to.
      return %*{"tools": ct.cat.promptTools(), "root": ct.root,
                "gitHash": harnessGitHash(ct.root),
                # The wake budget as an instance fact. A TUI reads THIS shape
                # (catalog {op: list}) at bootstrap, so the readout must be here
                # and not only on the component view: it decides whether a
                # background completion will bring an idle conversation back.
                # 0 = wakes disabled. Single-sourced from notices.wakeBudget.
                "maxWakes": wakeBudget(),
                "instanceId": ct.instanceId, "name": ct.instanceName}
    if args{"op"}.getStr("") == "components":
      ## component→tools view for bus clients that missed the registrations
      ## (cli seeds its catalog from this)
      var comps = newJObject()
      # Each tool's declared x-harness.timeoutMs, in the SAME reply. A client
      # that must await a call (cli) needs the budget, and giving it here keeps
      # that a single round trip: a second catalog request before dispatch
      # would insert itself into the seed-then-dispatch ordering every such
      # client relies on (tests/t_cli_catalog.nim pins exactly that).
      # Absent entries mean "no declared cap" — the old default applies.
      var timeouts = newJObject()
      for name in ct.cat.sortedComponentNames():
        let reg = ct.cat.components[name]
        var tools = newJArray()
        for t in reg.tools:
          tools.add(%t.name)
          let declared = t.schema{"x-harness"}{"timeoutMs"}.getInt(0)
          if declared > 0: timeouts[t.name] = %declared
        comps[name] = tools
      return %*{"components": comps, "toolTimeouts": timeouts, "root": ct.root,
                "gitHash": harnessGitHash(ct.root), "taskScopeVersion": 1,
                "admissionPolicyVersion": admissionPolicyVersion,
                "taskPolicyVersion": taskPolicyVersion,
                "delegationPolicyVersion": delegationPolicyVersion,
                # Whether a background settlement can start a turn of its own
                # (0 = wakes disabled). Published because it is the answer to a
                # question only the CLIENT can put to a human: "if this job
                # finishes while I am idle, will the conversation come back to
                # me?". The rule itself stays single-sourced in notices.nim;
                # this is a readout, not a second policy.
                "maxWakes": wakeBudget(),
                "instanceId": ct.instanceId, "name": ct.instanceName}
    if args{"op"}.getStr("") == "schemas":
      return ct.cat.selectedSchemas(args{"tools"})
    if args{"op"}.getStr("") == "snapshot":
      ## Full registration view ({name, version, pid, tools with schemas}) —
      ## session runners (and any late-joining client) seed their catalog
      ## from this, then follow reg.> live from there. Plus per-component
      ## details for UIs: lang/src from the manifest, binary path + file
      ## size/mtime from disk, registeredAt for uptime.
      var langTable = newTable[string, JsonNode]()
      var binaryTable = newTable[string, string]()
      for c in ct.sup.children:
        binaryTable[c.name] = c.binary
      try:
        let mpath = ct.root / "manifest.yaml"
        if fileExists(mpath):
          let nodes = loadToJson(readFile(mpath))
          if nodes.len > 0:
            for c in nodes[0]{"components"}:
              let cn = c{"name"}.getStr("")
              if cn.len > 0: langTable[cn] = c
      except CatchableError:
        discard
      var comps = newJArray()
      for name in ct.cat.sortedComponentNames():
        let reg = ct.cat.components[name]
        if name == "core": continue  # seeded locally by every newCatalog
        var tools = newJArray()
        for t in reg.tools:
          tools.add(%*{"name": t.name, "schema": t.schema})
        var entry = %*{"name": name, "version": reg.version, "pid": reg.pid,
                       "pids": reg.pids, "replicas": max(reg.pids.len, 1),
                       "tools": tools, "registeredAt": reg.registeredAt}
        if reg.description.len > 0: entry["description"] = %reg.description
        # The interactive-client flag must survive snapshot reseeding: a child
        # session runner (subagent) routes its fallback approvals through
        # clientCount() — a dropped flag makes every approval there deny.
        if reg.client:
          entry["client"] = %true
        if reg.slash.len > 0:
          entry["slash"] = slashList(reg)
        let m = langTable.getOrDefault(name)
        if m != nil:
          if m{"build"}{"lang"}.getStr("").len > 0:
            entry["lang"] = %m{"build"}{"lang"}.getStr("")
          if m{"build"}{"src"}.getStr("").len > 0:
            entry["src"] = %m{"build"}{"src"}.getStr("")
        let binary = binaryTable.getOrDefault(name)
        if binary.len > 0:
          entry["binary"] = %binary
          try:
            entry["size"] = %getFileSize(binary)
            entry["mtime"] = %getLastModificationTime(binary).toUnixFloat()
          except CatchableError:
            discard
        comps.add(entry)
      return %*{"components": comps, "root": ct.root,
                "gitHash": harnessGitHash(ct.root), "taskScopeVersion": 1,
                "admissionPolicyVersion": admissionPolicyVersion,
                "taskPolicyVersion": taskPolicyVersion,
                "delegationPolicyVersion": delegationPolicyVersion,
                "maxWakes": wakeBudget(),
                "instanceId": ct.instanceId, "name": ct.instanceName}
    return %*{"error":
      "catalog op must be 'list', 'components', 'snapshot' or 'schemas'"}
  of "discover":
    ct.cat.pump()
    return ct.cat.discover(args)
  of "status":
    ## Live components: supervised process state plus every current catalog
    ## registration (core and external clients included), cross-referenced
    ## with tool schemas and manifest build metadata.
    if ct.sup == nil:
      return %*{"error": "no supervisor here (session runner?)"}
    let now = epochTime()
    # manifest build metadata: name -> {lang, src} from manifest.yaml
    var langTable = newTable[string, JsonNode]()
    try:
      let mpath = ct.root / "manifest.yaml"
      if fileExists(mpath):
        let nodes = loadToJson(readFile(mpath))
        if nodes.len > 0:
          for c in nodes[0]{"components"}:
            let cn = c{"name"}.getStr("")
            if cn.len > 0: langTable[cn] = c
    except CatchableError:
      discard
    var childTable = initTable[string, seq[Child]]()
    var names: seq[string] = @[]
    for child in ct.sup.children:
      childTable.mgetOrPut(child.name, @[]).add(child)
      if child.name notin names: names.add(child.name)
    for name in ct.cat.components.keys:
      if name notin names:
        names.add(name)
    names.sort()

    var comps = newJArray()
    for name in names:
      let children = childTable.getOrDefault(name)
      let reg = ct.cat.components.getOrDefault(name)
      let supervised = children.len > 0
      var runningReplicas = 0
      var wantedReplicas = 0
      var restartTotal = 0
      for child in children:
        if child.process != nil and child.process.running():
          inc runningReplicas
        if child.wanted: inc wantedReplicas
        restartTotal += child.restarts
      let livePids = if reg.pids.len > 0: reg.pids else:
                       (if reg.pid > 0: @[reg.pid] else: @[])
      let replicas = if supervised: children.len else: livePids.len
      let running = if name == "core": true
                    elif supervised: runningReplicas > 0
                    else: livePids.len > 0
      var tools = newJArray()
      for t in reg.tools:
        tools.add(%*{"name": t.name, "schema": t.schema})
      var entry = %*{
        "name": name,
        "version": reg.version,
        "running": running,
        "wanted": if supervised: wantedReplicas > 0 else: true,
        "policy": if supervised: $children[0].policy
                  elif name == "core": "core" else: "external",
        "restarts": restartTotal,
        "replicas": replicas,
        "runningReplicas": if supervised: runningReplicas else: livePids.len,
        "pid": reg.pid,
        "pids": livePids,
        "registeredAt": reg.registeredAt,
        "tools": tools}
      var binary = ""
      if supervised:
        binary = children[0].binary
        entry["binary"] = %binary
      let m = langTable.getOrDefault(name)
      if m != nil:
        entry["lang"] = %m{"build"}{"lang"}.getStr("")
        entry["src"] = %m{"build"}{"src"}.getStr("")
      if binary.len > 0:
        try:
          entry["size"] = %getFileSize(binary)
          entry["mtime"] = %getLastModificationTime(binary).toUnixFloat()
        except CatchableError:
          discard
      comps.add(entry)
    return %*{"components": comps, "at": now}
  of "conversation_list":
    ## Discovery for the model: which conversations exist. `context_recall`
    ## {mode: "search", scope: "all"} finds TEXT but cannot tell you what there
    ## is to search, and `session_info` needs an id you already hold — so
    ## "what have we worked on in this repo?" had no answer from inside a
    ## conversation at all. A human could always enumerate (`cli call list`,
    ## the tty shell's `sessions`); this is the same view for the model.
    ##
    ## Paged with an id cursor rather than an offset: ids embed a creation
    ## time, so "older than this id" is a stable boundary even while a
    ## concurrent conversation is being written. Newest first.
    let wantLimit = max(1, min(args{"limit"}.getInt(20), 200))
    let wantWorkspace = args{"workspace"}.getStr("").strip()
    let afterId = args{"after"}.getStr("").strip()
    var rows: seq[JsonNode] = @[]
    let all = try:
        ct.storeListItems("conversation", "", 1000, 10_000)
      except CatchableError as e:
        return %*{"error": "conversation_list could not read the store: " & e.msg}
    var over = false
    if all.len >= 1000: over = true
    # Newest first: the id carries the creation time, so sorting ids descending
    # is the chronology without a second index.
    var ids: seq[string] = @[]
    for item in all:
      let id = item{"id"}.getStr("")
      if id.len > 0: ids.add id
    ids.sort(proc(a, b: string): int = cmp(b, a))
    for id in ids:
      if afterId.len > 0 and cmp(id, afterId) >= 0: continue
      var item: JsonNode = nil
      for it in all:
        if it{"id"}.getStr("") == id: item = it
      if item == nil: continue
      let v = item{"value"}
      if v == nil or v.kind != JObject: continue
      let cwd = v{"cwd"}.getStr("")
      if wantWorkspace.len > 0 and not cwd.startsWith(wantWorkspace): continue
      # A conversation with no header fields at all is a shell someone created
      # and never used; it is not "work done here", so it does not belong in a
      # discovery list. `createdAt` is written with the header, so its absence
      # identifies that case without another read.
      if v{"createdAt"} == nil: continue
      var row = %*{"id": id,
                   "title": v{"title"}.getStr(""),
                   "createdAt": v{"createdAt"}.getFloat(0)}
      for f in ["model", "provider", "cwd", "messageCount"]:
        if v{f} != nil: row[f] = v{f}
      rows.add row
      if rows.len >= wantLimit:
        break
    var reply = %*{"count": rows.len, "conversations": %rows,
                 "scope": "newest first"}
    if wantWorkspace.len > 0: reply["workspace"] = %wantWorkspace
    if rows.len >= wantLimit and rows.len > 0:
      # More may exist past the page: hand back the cursor rather than letting
      # a caller believe it has seen everything.
      let last = rows[^1]
      if last != nil and last{"id"} != nil: reply["nextAfter"] = last{"id"}
      reply["hasMore"] = %true
    else:
      reply["hasMore"] = %false
    if over:
      # The store's own list cap. Named explicitly so a shorter-than-asked list
      # is never misread as "that is all there was".
      reply["truncated"] = %true
      reply["notice"] = %("the store returned its 1000-document page cap; " &
        "narrow with workspace or page with after to see the rest")
    reply
  of "session_info":
    ## Read-only conversation introspection for the LLM: the current session
    ## (its runner injects the session id when the arg is absent — see
    ## dispatchToolCall) or any other stored conversation. Header fields come
    ## from the conversation doc (kept fresh by the turn loop), message counts
    ## from the persisted transcript.
    let sessionId = args{"sessionId"}.getStr("").strip()
    if sessionId.len == 0:
      return %*{"error": "session_info needs sessionId (a session runner injects its own id for the current session)"}
    var info = %*{"sessionId": sessionId}
    try:
      let header = ct.storeGetItem("conversation", sessionId)
      if header.value == nil:
        return %*{"error": "no conversation '" & sessionId & "'"}
      for f in ["title", "createdAt", "model", "modelOverride", "provider",
                "thinkingEffort", "cwd", "context", "contextUsed",
                "agent", "persona", "toolset",
                "promptTokens", "cachePrompt", "cacheRead", "cacheHitRate"]:
        if header.value{f} != nil:
          info[f] = header.value{f}
      # Cumulative spend (issue #82): a READ path for cli/the UI/the TUI, so a
      # client does not have to accumulate status frames to learn what a
      # conversation has cost. `usd` is null when ANY response was unpriced —
      # the total is then unknown, and a number would be a claim the harness
      # cannot make.
      if header.value{"costMicroUsd"} != nil:
        let micros = header.value{"costMicroUsd"}.getInt(0)
        let unpriced = header.value{"costUnpriced"}.getBool(false)
        info["cost"] = %*{"unpriced": unpriced,
                          "microUsd": (if unpriced: newJNull() else: %micros),
                          "usd": (if unpriced: newJNull()
                                  else: %usd(micros))}
        if unpriced:
          info["cost"]["reason"] = %("at least one response in this " &
            "conversation used a model with no catalog price, so the total " &
            "is unknown")
      # subagent lineage (the agent component records kind sessionmeta)
      let meta = ct.storeGetItem("sessionmeta", sessionId)
      if meta.value != nil and meta.value{"parent"} != nil:
        info["parent"] = meta.value{"parent"}
      if meta.value != nil and meta.value{"origin"} != nil:
        info["origin"] = meta.value{"origin"}
      if meta.value != nil and meta.value{"fork"} != nil:
        # fork provenance (P1.4): where this conversation's history came from
        info["fork"] = meta.value{"fork"}
      if meta.value != nil and meta.value{"branch"} != nil:
        # branch provenance (issue #67): the completed-turn cut this
        # conversation was derived from. `origin` above carries the same
        # source/atSeq in the shared vocabulary; `branch` adds the counts a
        # UI shows ("branched at turn 3, 12 messages copied").
        info["branch"] = meta.value{"branch"}
      if meta.value != nil:
        # lineage enrichment (P4.12): the activation ledger and retirement
        # state live in the caller's own record
        if meta.value{"activations"} != nil:
          info["activations"] = meta.value{"activations"}
        if meta.value{"firstActivationAt"} != nil:
          info["firstActivationAt"] = meta.value{"firstActivationAt"}
        if meta.value{"closed"}.getBool(false):
          info["closed"] = %true
      # The model's view of where its work lives (WORKTREES.md §4.6). Until
      # this existed the model had only `cwd` and had to shell git to learn it
      # was in a linked worktree of a repository whose primary it may also
      # reach — the exact fact that decides whether "commit" should land here
      # or merge back.
      #
      # Computed from the STORED header cwd, not from this process's cwd: a
      # runner may have been started without one, and session_info is also how
      # a conversation inspects OTHER conversations.
      let wsPath = header.value{"cwd"}.getStr("")
      if wsPath.len > 0 and dirExists(wsPath):
        let shape = checkoutShape(wsPath)
        var ws = %*{"root": normalizeRoot(wsPath)}
        var roots = newJArray()
        # The full set this conversation considers its own — including the
        # primary when it is a worktree, which is what makes a merge possible
        # to reason about. `writable` below says which of them a WRITE may
        # touch; reads are not fenced.
        let set = computeWorkspaceRoots(wsPath)
        for r in set: roots.add(%r)
        ws["roots"] = roots
        ws["linked"] = %(shape.kind == ckLinkedWorktree)
        ws["primaryRoot"] = %(if shape.primaryRoot.len > 0: shape.primaryRoot
                              else: "")
        ws["branch"] = %shape.branch
        ws["submodule"] = %(shape.kind == ckSubmodule)
        # isolation narrows the CLAIM set (see workspaceRootsFor); report it in
        # the same breath so "can I write to the primary?" is answerable from
        # this one field rather than by inference.
        #
        # It is derived with THE SAME RULE as workspaceRootsFor rather than
        # re-implemented: two independent computations of "what may I write"
        # can disagree, and then the model is told a fence it does not have.
        let scope = header.value{"isolation"}.getStr("")
        let iso = if scope.len > 0: scope else: "shared"
        ws["isolation"] = %iso
        var grants: seq[string]
        let grantedDoc = header.value{"grantedRoots"}
        if grantedDoc != nil and grantedDoc.kind == JArray:
          for g in grantedDoc:
            if g.kind == JString: grants.add g.getStr("")
        var writable = newJArray()
        for r in claimRootsFor(wsPath, iso, grants): writable.add(%r)
        ws["writable"] = writable
        info["workspace"] = ws
      elif wsPath.len > 0:
        # The stored workspace directory is GONE (a removed or closed worktree,
        # a deleted tree). Report that plainly instead of falling through to the
        # harness-root default, which would read as if the conversation were
        # happily working at the root. The next session call settles the
        # fallback (recordLostWorkspace); until then this is the only honest
        # answer, and a client can show the human what happened.
        info["workspace"] = %*{"root": wsPath, "missing": true,
                               "fallback": ct.root}
      # children are counted from the CHILDREN's records, not the caller's
      # own (a root parent has no sessionmeta of its own but still has
      # children) — a count, not the roster (agent_list is the roster tool)
      var children = 0
      var descendants = newJArray()
      for item in ct.storeListAll("sessionmeta", ""):
        let value = item{"value"}
        let supervised = value{"parent"}.getStr("") == sessionId
        if supervised: inc children
        if supervised or value{"origin"}{"session"}.getStr("") == sessionId:
          var descendant = %*{"sessionId": item{"id"}.getStr(""),
                              "supervised": supervised}
          for field in ["origin", "fork", "branch", "closed"]:
            if value{field} != nil: descendant[field] = value[field]
          descendants.add descendant
      info["descendants"] = descendants
      if children > 0:
        info["children"] = %children
      # role counts from the message log (zero-padded ids → store key order
      # = message order). The store caps a list at 1000 items; flag the cut.
      # completionTotal is Σ completion_tokens over assistant messages with
      # reported usage — the session's total output (persisted per message).
      # storeListAll pages the whole kind: a single capped list would undercount
      # every conversation longer than the 1000-item cap.
      var byRole = newJObject()
      var total = 0
      var completionTotal = 0
      for item in ct.storeListAll("message", sessionId & ":"):
        inc total
        let v = item{"value"}
        let role = v{"role"}.getStr("")
        let key = if role.len > 0: role else: "unknown"
        byRole[key] = %(byRole{key}.getInt(0) + 1)
        completionTotal += v{"usage"}{"completion_tokens"}.getInt(0)
      info["messageCount"] = %total
      info["messagesByRole"] = byRole
      info["completionTokens"] = %completionTotal
      if total >= 1000:
        info["truncated"] = %true
    except CatchableError as e:
      info["warning"] = %("store unavailable: " & e.msg)
    return info
  of "context_status":
    let sid = args{"sessionId"}.getStr("").strip()
    if sid.len == 0:
      return %*{"error": "context_status needs sessionId (a session runner injects its own id for the current session)"}
    return contextStatus(ct, sid)
  of "prompt_preview":
    ## Read-only provenance for the composed request context (CodeWhale's
    ## /preview-request, bounded to what Niffler durably knows): the system
    ## prompt's source and the frozen direct/ discovered tool split, without
    ## sending anything or printing full prompt bytes (they can contain
    ## project instructions). Follows session_info: the session runner
    ## injects its own id when the arg is absent.
    let sessionId = args{"sessionId"}.getStr("").strip()
    if sessionId.len == 0:
      return %*{"error": "prompt_preview needs sessionId (a session runner injects its own id for the current session)"}
    var info = %*{"sessionId": sessionId}
    try:
      let header = ct.dispatchToolCall("get",
        %*{"kind": "conversation", "id": sessionId})
      if not header{"ok"}.getBool(false):
        return %*{"error": "no conversation '" & sessionId & "'"}
      let sp = header{"value"}{"systemPrompt"}.getStr("")
      if sp.len > 0:
        info["promptSource"] = %"frozen in conversation header"
        info["promptBytes"] = %sp.len
        info["usesFallbackPrompt"] = %sp.contains("fallback prompt")
        info["projectContextFiles"] = %count(sp, "<project_instructions path=")
      else:
        info["promptSource"] = %"not resolved yet (no turn has run)"
      let exposure = ct.dispatchToolCall("get",
        %*{"kind": "session", "id": sessionId & ":tools"})
      if exposure{"ok"}.getBool(false) and exposure{"value"} != nil:
        var direct, discovered: seq[string] = @[]
        for t in exposure{"value"}{"direct"}:
          direct.add(t{"name"}.getStr(""))
        for t in exposure{"value"}{"discovered"}:
          discovered.add(t{"name"}.getStr(""))
        info["directTools"] = %direct
        info["discoveredTools"] = %discovered
      # The frozen tool allowlist (subagent scoping) also shapes what the
      # conversation can actually reach — the expert advisory peer reads it
      # here to keep its steers session-visible.
      let allow = header{"value"}{"toolAllowlist"}
      if allow != nil and allow.kind == JArray:
        var allowlist: seq[string] = @[]
        for t in allow: allowlist.add(t.getStr(""))
        info["toolAllowlist"] = %allowlist
      for f in ["model", "modelOverride", "provider", "thinkingEffort"]:
        if header{"value"}{f} != nil:
          info[f] = header{"value"}{f}
      # message/token accounting, same source as session_info
      let listed = ct.dispatchToolCall("list",
        %*{"kind": "message", "idPrefix": sessionId & ":", "limit": 1000})
      var total = 0
      if listed{"items"} != nil:
        for item in listed{"items"}: inc total
      info["messageCount"] = %total
      if total >= 1000: info["truncated"] = %true
      for f in ["context", "contextUsed", "promptTokens"]:
        if header{"value"}{f} != nil:
          info[f] = header{"value"}{f}
    except CatchableError as e:
      info["warning"] = %("store unavailable: " & e.msg)
    return info
  of "doctor":
    ## One-shot machine-readable health report (CodeWhale borrow):
    ## everything core can probe read-only from its seat — bus (implicitly
    ## alive, we answered), store, llm provider/model, systemprompt,
    ## catalog size, conversations. Each probe reports ok plus a short
    ## detail string; the whole report never executes anything.
    ## `ask` rides the userMessage convention (docs/WIRE.md): the client
    ## renders the report and submits the interpretation prompt as a user
    ## turn — core stays a read-only health provider and never writes
    ## conversation history.
    var doc = %*{"at": epochTime(), "checks": newJArray()}
    proc check(name: string, ok: bool, detail: string) =
      doc{"checks"}.add(%*{"name": name, "ok": ok, "detail": detail})
    # store: echo a roundtrip + count conversations
    try:
      let listed = ct.dispatchToolCall("list",
        %*{"kind": "conversation", "limit": 1000})
      if listed{"ok"}.getBool(false):
        var n = 0
        if listed{"items"} != nil:
          for item in listed{"items"}: inc n
        check("store", true, "reachable, " & $n & " conversation(s)")
        doc["conversations"] = %n
      else:
        check("store", false, "list returned an error")
    except CatchableError as e:
      check("store", false, e.msg)
    # systemprompt component: registered?
    ct.cat.pump()
    if ct.cat.components.hasKey("systemprompt"):
      check("systemprompt", true, "registered")
    else:
      check("systemprompt", false,
            "not registered — conversations degrade to the minimal fallback prompt")
    # llm: component registered + active provider from the store
    var llmOk = ct.cat.components.hasKey("llm")
    if llmOk:
      check("llm", true, "registered")
      try:
        let active = ct.dispatchToolCall("get",
          %*{"kind": "provider", "id": "active"})
        if active{"ok"}.getBool(false) and active{"value"}{"nickname"}.getStr("").len > 0:
          doc["activeProvider"] = active{"value"}{"nickname"}
          check("provider", true, "active provider set: " &
            active{"value"}{"nickname"}.getStr(""))
        else:
          check("provider", false,
                "no active provider — llm falls back to NIF_OPENAI_*")
      except CatchableError:
        check("provider", false, "provider component/store unreachable — llm falls back to NIF_OPENAI_*")
    else:
      check("llm", false, "not registered — sessions cannot run turns")
    # catalog size
    var nTools = 0
    for _, reg in ct.cat.components:
      nTools += reg.tools.len
    doc["components"] = %ct.cat.components.len
    doc["tools"] = %nTools
    check("catalog", true, $ct.cat.components.len & " component(s), " &
      $nTools & " tool(s)")
    # self-test fan-out (docs/WIRE.md, "Self tests"): every component that
    # registers the standard hidden selftest tool is asked to check itself.
    # Sequential on purpose — core serves one call at a time — with a
    # per-component timeout; a timeout is a failed check, not a crash.
    let deep = args{"deep"}.getBool(false)
    let stTimeout = if deep: 120_000 else: 10_000
    doc{"selftest"} = newJArray()
    var stNames: seq[string]
    var stMissing: seq[string]
    for name, reg in ct.cat.components:
      if name == "core" or reg.client: continue
      var implements = false
      for t in reg.tools:
        if t.name == "selftest":
          implements = true
          break
      if implements: stNames.add(name)
      else: stMissing.add(name)
    stNames.sort()
    stMissing.sort()
    # Docs/WIRE.md promises the report NAMES the components without a self
    # test (the mechanism is opt-in, so this is coverage information, never a
    # failure): keeping it silent made the promise false and hid the gaps
    # four components were found to have.
    doc["selftestMissing"] = %stMissing
    var stFailed = 0
    for name in stNames:
      let t0 = epochTime()
      var entry = %*{"component": name}
      try:
        let r = dispatchSubjectCall(ct, "svc." & name & ".call", "selftest",
                                    %*{"deep": deep}, stTimeout, caller = "doctor")
        entry["summary"] = %r{"summary"}.getStr("")
        entry["checks"] = (if r{"checks"} != nil: r{"checks"} else: newJArray())
        entry["ok"] = %r{"ok"}.getBool(false)
        if not entry["ok"].getBool(false): inc stFailed
      except CatchableError as e:
        entry["ok"] = %false
        entry["summary"] = %("no answer within " & $stTimeout & "ms: " & e.msg)
      entry["ms"] = %int((epochTime() - t0) * 1000)
      doc{"selftest"}.add(entry)
    doc["selftestComponents"] = %stNames.len
    check("selftest", stFailed == 0,
          (if stNames.len == 0: "no component registers a self test"
           else: $stNames.len & " component(s) probed" &
             (if deep: " (deep)" else: " (quick)")) &
             (if stFailed > 0: " — " & $stFailed & " failed" else: ""))
    var markdown: seq[string] = @[
      "# Niffler doctor",
      "",
      "| Check | Status | Details |",
      "|---|---|---|"]
    for item in doc{"checks"}:
      let name = item{"name"}.getStr("unknown")
      let state = if item{"ok"}.getBool(false): "✅ OK" else: "❌ FAIL"
      let detail = item{"detail"}.getStr("").replace("|", "\\|").replace("\n", " ")
      markdown.add("| " & name & " | " & state & " | " & detail & " |")
    for item in doc{"selftest"}:
      let name = item{"component"}.getStr("unknown")
      let state = if item{"ok"}.getBool(false): "✅ OK" else: "❌ FAIL"
      let detail = item{"summary"}.getStr("").replace("|", "\\|").replace("\n", " ")
      markdown.add("| selftest/" & name & " | " & state & " | " & detail & " |")
    if stMissing.len > 0:
      # Named gaps, never a failure: the self-test seam is opt-in (WIRE.md),
      # and this is the coverage report the docs promise.
      markdown.add("| selftest (not implementing) | ℹ️ info | " &
        stMissing.join(", ") & " |")
    let report = markdown.join("\n")
    doc["text"] = %report
    if args{"ask"}.getBool(false):
      doc["userMessage"] = %("Interpret this Niffler doctor report. Explain any failed or suspicious checks, distinguish real failures from unavailable optional components, and give concrete next steps. Use only the report as evidence; do not claim to have run additional checks.\n\n" & report)
    return doc
  else:
    return %*{"error": "core has no tool '" & tool & "'"}

proc pumpSessionForwards*(ct: CoreTools) =
  ## Complete session requests that the system core forwarded without
  ## blocking its main svc.core.call pump. The session runner remains the
  ## serialization boundary for one conversation; this loop only lets
  ## different runner processes make progress at the same time.
  if ct.pending == nil: return
  var reroutes: seq[tuple[env: Envelope, reply: string]]
  var i = 0
  while i < ct.pending.forwards.len:
    let forward = ct.pending.forwards[i]
    var remove = false
    var response: Envelope
    var responseError = ""
    var errorCode = "boom"
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, forward.sub, 1)
    if st == NATS_OK:
      let data = $natsMsg_GetData(msg)
      natsMsg_Destroy(msg)
      try:
        response = decode(data)
        if response.id != forward.env.id:
          responseError = "session runner reply id mismatch"
      except CatchableError as e:
        responseError = "invalid session runner reply: " & e.msg
      remove = true
    elif st == NATS_NO_RESPONDERS:
      # 503: NO subscriber on the runner's call subject. The registration is
      # stale — the runner unsubscribed as it retired, but its reg.depart is
      # not in this catalog yet (or was lost). The request had no subscriber,
      # so nothing ran it and it is safe to re-route: drop the stale entry and
      # let ensureRunner spawn a replacement (tests/t_agentfork, CI run
      # 50695823978: "session runner inbox: no responders available for
      # request" 300ms after a runner had been idle-retired). Retry ONCE per
      # envelope id; a second 503 is reported normally.
      let sid = if forward.env.args != nil:
                  forward.env.args{"sessionId"}.getStr("")
                else: ""
      if sid.len > 0 and forward.env.id notin ct.pending.rerouted:
        ct.pending.rerouted.incl(forward.env.id)
        let rname = runnerName(sid)
        if ct.cat.components.hasKey(rname) and
            (forward.runnerPid <= 0 or
             ct.cat.components[rname].pid == forward.runnerPid):
          # Only drop the entry this forward was routed against: a NEWER
          # runner may already be registered (a replacement), and dropping
          # that would retire a live process's registration.
          ct.cat.dropComponent(rname)
        natsSubscription_Destroy(forward.sub)
        ct.pending.forwards.delete(i)
        # Re-route AFTER the loop: routeSessionCall -> ensureRunner pumps
        # this same forward list (pumpSessionForwards is re-entrant), and
        # mutating the seq we are iterating would corrupt the scan.
        reroutes.add((forward.env, forward.reply))
        continue
      errorCode = "session-runner-exited"
      responseError = "session runner exited before replying; turn outcome unknown"
      remove = true
    elif st != NATS_TIMEOUT:
      responseError = "session runner inbox: " & getErrorString(st)
      remove = true
    elif forward.runnerPid > 0 and not pidAlive(forward.runnerPid):
      # Check the process that accepted this forward, not the catalog name:
      # a replacement runner cannot reply to an older request.
      errorCode = "session-runner-exited"
      responseError = "session runner exited before replying; turn outcome unknown"
      remove = true
    elif getMonoTime() >= forward.deadline:
      errorCode = "session-forward-timeout"
      responseError = "session request timed out; turn outcome unknown"
      remove = true

    if remove:
      # The re-route guard is per in-flight call: once this forward is done,
      # forget the id so a long-lived core does not accumulate them.
      ct.pending.rerouted.excl(forward.env.id)
      if responseError.len > 0:
        response = errorEnvelope(forward.env.id, errorCode, responseError)
      try:
        if forward.reply.len > 0:
          ct.nc.publish(forward.reply, response.encode())
      except CatchableError:
        discard
      natsSubscription_Destroy(forward.sub)
      ct.pending.forwards.delete(i)
    else:
      inc i
  for (env, reply) in reroutes:
    if ct.routeSession != nil:
      ct.routeSession(env, reply)
    else:
      try:
        if reply.len > 0:
          ct.nc.publish(reply, errorEnvelope(env.id, "session-runner-exited",
            "session runner exited before replying; turn outcome unknown").encode())
      except CatchableError: discard

proc pumpCoreWhileBusy*(ct: CoreTools) =
  ## Serve core's own svc.core.call surface while a turn dispatch is
  ## blocked waiting for a component reply. Without this, a component
  ## calling back into core (plugin_install → core.spawn) would deadlock
  ## against the in-flight turn: core waits for the install, the install
  ## waits for core. Session calls — control and turn-starting alike — ride
  ## their own forwarding inboxes (routeSession) and are completed by
  ## pumpSessionForwards, so this pump never blocks on a runner and turns
  ## never nest in it: separate conversations' turns overlap, and a
  ## conversation mid-turn refuses further turns itself with code "busy"
  ## (pumpBusyCall) — decided by the process that actually knows the turn
  ## state. A dropped user message is not possible: the forward either
  ## reaches a runner or the caller gets an explicit error reply.
  pumpSessionForwards(ct)
  if ct.coreSub == nil: return
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, ct.coreSub, 1)
    if st == NATS_TIMEOUT: break
    if not checkStatus(st): break
    let data = $natsMsg_GetData(msg)
    let reply = $natsMsg_GetReply(msg)
    natsMsg_Destroy(msg)
    let env = decode(data)
    if reply.len == 0: continue
    if env.kind != ekCall:
      ct.nc.publish(reply, errorEnvelope(env.id, "bad-envelope",
        "expected a call envelope").encode())
      continue
    if env.tool == "session":
      # All session calls — control and turn-starting alike — ride their own
      # forwarding inbox; the target runner serves them now (refusing with
      # "busy" when its conversation is mid-turn) and the reply completes
      # via pumpSessionForwards. Nothing is stashed: this pump never blocks
      # on a runner, so unrelated conversations overlap freely.
      if ct.routeSession == nil:
        ct.nc.publish(reply, errorEnvelope(env.id, "no-tool",
          "session routing is unavailable").encode())
      else:
        ct.routeSession(env, reply)
      continue
    var resp: Envelope
    try:
      let r = if env.tool == "invoke":
                ct.dispatchToolCall(env.tool, env.args)
              else:
                ct.handleCoreTool(env.tool, env.args)
      if r{"error"} != nil:
        # Keep a structured refusal CODE on the envelope (branch-boundary-
        # invalid, no-completed-turn, E_HOOK_DENIED, …): a client routes on
        # the code, and flattening to "boom" hides it.
        let code = r{"code"}.getStr("")
        resp = errorEnvelope(env.id, (if code.len > 0: code else: "boom"),
                             r{"error"}.getStr("core tool error"))
      else:
        resp = resultEnvelope(env.id, r)
    except CatchableError as e:
      resp = errorEnvelope(env.id, "boom", e.msg)
    ct.nc.publish(reply, resp.encode())

proc awaitSpawnRegistration(ct: CoreTools, name: string, waitMs: int): bool =
  ## Bounded wait for a spawn's registration (core.spawn). Pumps while
  ## waiting: a blocked core would delay unrelated conversations (session
  ## forwards ride pumpSessionForwards) and any nested plugin_install →
  ## spawn. Ends early on a recorded FATAL refusal so the caller gets the
  ## catalog's reason instead of a timeout.
  let deadline = epochTime() + float(max(0, waitMs)) / 1000.0
  while true:
    ct.cat.pump()
    if ct.cat.components.hasKey(name): return true
    if ct.cat.lastRejection(name).len > 0: return false
    if epochTime() >= deadline: return false
    pumpCoreWhileBusy(ct)
    sleep(10)

proc pumpBusyCall*(ct: CoreTools) =
  ## Serve the one session call that must work DURING a turn, and refuse the
  ## rest.
  ##
  ## The runner's main loop is blocked inside the turn, so without this its own
  ## svc.session.<id>.call subscription is unserviced until the turn ends — and
  ## a client with a deadline gives up first: the TUI's /export waits 10s and
  ## then reports "request svc.core.call: context deadline exceeded", which
  ## reads like a hang rather than "come back in a minute". Answering
  ## immediately with code "busy" (the same contract agent_run uses for a
  ## mid-turn child) makes the refusal explicit and instant.
  ##
  ## Read-only ops are refused too: servicing them means re-entering
  ## handleSessionCall on the same session while runTurn holds its context —
  ## precisely the state the no-nesting rule protects. The caller retries once
  ## the turn ends.
  ##
  ## `session {stop: true}` is the EXCEPTION, and it has to be served here:
  ## it is the only way a caller with no bus subscription of its own — a Fleet
  ## requester across the country — can cancel a RUNNING turn, and refusing it
  ## with "busy" refused it exactly when it was needed. It is safe to serve in
  ## this pump because it needs no session state at all: it publishes the same
  ## `__cancel` control the UI emits on the steer channel (here, then
  ## returns). The reply still says "requested", never "stopped": publishing
  ## succeeds whether or not a runner is listening, so claiming an outcome
  ## would be a claim about state nobody verified — the caller confirms from
  ## the job record.
  if ct.callSub == nil: return
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, ct.callSub, 1)
    if st == NATS_TIMEOUT: break
    if not checkStatus(st): break
    let data = $natsMsg_GetData(msg)
    let reply = $natsMsg_GetReply(msg)
    natsMsg_Destroy(msg)
    if reply.len == 0: continue
    var env: Envelope
    try:
      env = decode(data)
    except CatchableError:
      continue
    if env.kind != ekCall:
      ct.nc.publish(reply, errorEnvelope(env.id, "bad-envelope",
        "expected a call envelope").encode())
      continue
    # Cancel is the one mid-turn op that does not read or mutate session state.
    # A missing sessionId is still a bad request, not a cancel of nothing.
    if env.tool == "session" and env.args != nil and
        env.args{"stop"}.getBool(false):
      let sessionId = env.args{"sessionId"}.getStr("")
      if sessionId.len == 0:
        ct.nc.publish(reply, errorEnvelope(env.id, "bad-request",
          "session stop needs sessionId").encode())
        continue
      let subject = sessionSteerSubject(sessionId)
      let cancel = Envelope(v: 1, id: newId(), kind: ekEvent,
                            payload: %*{"__cancel": true})
      try:
        ct.nc.publish(subject, cancel.encode())
      except CatchableError as e:
        ct.nc.publish(reply, errorEnvelope(env.id, "boom",
          "cannot publish the cancel control: " & e.msg).encode())
        continue
      ct.nc.publish(reply, resultEnvelope(env.id, %*{
        "ok": true, "stopped": "requested", "sessionId": sessionId,
        "subject": subject,
        "note": "the runner raises its cancel flag between rounds; an " &
                "in-flight tool runs to completion, so confirm the " &
                "outcome from the task record rather than assuming it"
      }).encode())
      continue
    # Live conversation controls (docs/research/CONTROL-MIDTURN.md) are
    # served here too, and for the same reason `stop` is: they need no live
    # turn context. Each is read by a turn only when it STARTS (model,
    # thinking, provider go into the request; approvals are consulted per
    # dispatch; limits are snapshotted; a granted root feeds the workspace set
    # the fence recomputes per dispatch), so applying one mid-turn is honest —
    # it takes effect from the next turn on, never inside the running one.
    # The eligibility test lives with the rules (the hook returns nil for
    # anything that is not purely a live control, including `cwd`,
    # `isolation`, `sandbox`, `compact`, `export`, `invoke` and real turns).
    if ct.liveControls != nil:
      var applied: JsonNode = nil
      try:
        applied = ct.liveControls(env.args, env.caller)
      except CatchableError as e:
        ct.nc.publish(reply, errorEnvelope(env.id, "boom",
          "cannot apply the control mid-turn: " & e.msg).encode())
        continue
      if applied != nil:
        if applied{"error"} != nil:
          ct.nc.publish(reply, errorEnvelope(env.id,
            applied{"code"}.getStr("control"),
            applied{"error"}.getStr("control refused")).encode())
        else:
          ct.nc.publish(reply, resultEnvelope(env.id, applied).encode())
        continue
    ct.nc.publish(reply, errorEnvelope(env.id, "busy",
      "the conversation is mid-turn — retry when the turn finishes").encode())

const componentDeparturePollMs = 500
  ## How often a blocked dispatch asks the catalog whether the component it is
  ## waiting on still has a live replica (issue #116). 500 ms keeps the
  ## acceptance target (~2 s to notice a reap) with a negligible cost: the
  ## probe is a `kill(pid, 0)` per replica, only while a call is in flight.

type
  ProgressWatch* = ref object
    ## No-progress detection for one turn (issue #135).
    ##
    ## A model that keeps re-issuing the same call with the same arguments and
    ## getting the same result is looping: it burns the whole round budget (1000
    ## by default) and reports `budget-exhausted`, honest about spend and
    ## dishonest about cause. A ring of fingerprints detects it so the turn can
    ## end `stuck` instead.
    ##
    ## A fingerprint is (tool, canonicalized args, result digest). Tool+args
    ## alone is NOT sufficient and would be dangerous: re-reading a file that
    ## changed between calls, polling a build whose output differs, or two
    ## agent children returning different replies are all identical at the call
    ## level and completely healthy. Requiring the RESULT to repeat as well is
    ## what makes this safe to act on — a call whose answer keeps changing is
    ## progress, however repetitive the request looks.
    prints*: seq[string]   ## ring of recent fingerprints, oldest first
    run*: int              ## consecutive identical fingerprints, most recent
    last*: string          ## the most recent fingerprint
    steered*: bool         ## the single steer has been spent
    limit*: int            ## identical-run threshold (NIF_STUCK_REPEATS)

const stuckRingSize = 32
  ## Fingerprints kept. Only the CURRENT consecutive run decides anything, so
  ## this is a memory bound, not a threshold.

proc stuckRepeats*(): int =
  ## Identical-run threshold. 0 disables detection. Default 4: three repeats
  ## of an identical call-and-result is still plausibly a retry, the fourth is
  ## a loop. Configurable because a deliberate poll loop is a legitimate shape.
  try:
    result = max(parseInt(getEnv("NIF_STUCK_REPEATS", "4")), 0)
  except CatchableError:
    result = 4

proc canonicalArgs*(args: JsonNode): string =
  ## Stable text for an argument object. std/json preserves insertion order, so
  ## two calls built the same way serialize identically. A differing key order
  ## would only make detection MISS a loop (a false negative), never end
  ## healthy work (a false positive) — the safe direction.
  if args == nil: return ""
  $args

proc noteProgress*(watch: ProgressWatch, tool: string, args: JsonNode,
                   resultDigest: string) =
  ## Feed one completed dispatch into the detector.
  ##
  ## Deaths are deliberately NOT repetitions (issue #135 acceptance 5): a call
  ## that died with `[component-exited]` or a transport failure means the turn
  ## is being interrupted, not that it is going nowhere. `resultDigest` is ""
  ## for those and the run resets.
  if watch == nil or watch.limit <= 0: return
  if resultDigest.len == 0:
    watch.run = 0
    watch.last = ""
    return
  let fp = tool & "|" & canonicalArgs(args) & "|" & resultDigest
  if fp == watch.last:
    inc watch.run
  else:
    watch.run = 1
    watch.last = fp
  watch.prints.add(fp)
  if watch.prints.len > stuckRingSize:
    watch.prints.delete(0)

proc newProgressWatch*(): ProgressWatch =
  ProgressWatch(prints: @[], run: 0, last: "", limit: stuckRepeats())

proc livePids*(ct: CoreTools, comp: string): seq[int] =
  ## The pids of `comp` the kernel still reports alive, read from the CURRENT
  ## registration. Empty when the component is unknown or entirely gone.
  if comp.len == 0 or ct.cat == nil: return
  if not ct.cat.components.hasKey(comp): return
  let reg = ct.cat.components[comp]
  var candidates = reg.pids
  if reg.pid > 0 and candidates.find(reg.pid) < 0: candidates.add(reg.pid)
  for pid in candidates:
    if pidAlive(pid): result.add(pid)

proc dispatchLost*(ct: CoreTools, comp: string,
                   sentTo: seq[int]): bool =
  ## Did the in-flight call to `comp` lose every process it could have reached?
  ##
  ## `sentTo` is the live pid set captured at dispatch. The call is lost when
  ## the CURRENT live set shares no pid with it: either the group died, or it
  ## died and was RESTARTED — and a restarted process is a different process
  ## that never received this request, so "a replica is alive again" is not
  ## recovery. Comparing sets (rather than "is anything alive?") is what makes
  ## the answer honest under a supervisor restart, and it stays safe for a
  ## multi-replica group: a surviving replica that could have taken the call
  ## keeps the caller waiting (issue #116 acceptance 4).
  ##
  ## An empty `sentTo` means the registration named no pid at dispatch, so
  ## there is nothing to compare and the caller is left to its own timeout.
  if sentTo.len == 0: return false
  let now = ct.livePids(comp)
  for pid in now:
    if sentTo.find(pid) >= 0: return false
  return true

proc turnProvenance*(ct: CoreTools): JsonNode =
  ## The live turn's resolved model/provider/reasoning, for a child process
  ## environment (issue #101). Empty object when nothing is resolved — a
  ## genuinely-unset value must never become an empty or stale variable.
  ## One definition for both dispatch paths so the serial and parallel
  ## results cannot drift.
  result = newJObject()
  if ct.activeTurn == nil: return
  if ct.activeTurn.model.len > 0: result["model"] = %ct.activeTurn.model
  if ct.activeTurn.provider.len > 0: result["provider"] = %ct.activeTurn.provider
  if ct.activeTurn.thinkingEffort.len > 0:
    result["reasoning"] = %ct.activeTurn.thinkingEffort

proc departureCheck(ct: CoreTools, tool, subject: string,
                    sentTo: seq[int]): string =
  ## The structured error for a call whose component just died, or "" while it
  ## is reachable. Prefers the tool's own component (toolIndex) and falls back
  ## to the subject so an explicit `svc.<comp>.call` is covered too.
  if ct.cat == nil: return ""
  var comp = ct.cat.toolIndex.getOrDefault(tool)
  if comp.len == 0 and subject.startsWith("svc.") and subject.endsWith(".call"):
    comp = subject["svc.".len ..< subject.len - ".call".len]
  # Core is the caller here: a "dead core" check would be core probing itself.
  if comp.len == 0 or comp == "core": return ""
  if not ct.dispatchLost(comp, sentTo): return ""
  return "[component-exited] " & comp & " died while '" & tool &
    "' was in flight — the call was lost with it. The conversation is intact: " &
    "once " & comp & " re-registers, retry the call."

proc streamPollMs*(ct: CoreTools): int64 =
  ## Reply-wait timeout for a dispatch. The live token pump (pumpTokenStream)
  ## only runs in the idle slot *between* waits, so the wait length is the
  ## streaming cadence: a 100 ms wait batched deltas into 3-5-word chunks
  ## every ~107 ms no matter how fast the model produced them. While a token
  ## stream is attached (a streaming turn) poll tightly instead; idle
  ## dispatches keep the cheap long wait.
  if ct.tokenStream != nil and ct.tokenStream.sub != nil: 5 else: 100

proc pumpTokenStream*(ct: CoreTools) =
  ## Drain ev.llm.token frames matching the active streaming turn and forward
  ## each parsed delta to the turn's callback. Called from the dispatch idle
  ## slot so a blocking turn call keeps the live token stream flowing.
  if ct.tokenStream == nil or ct.tokenStream.sub == nil: return
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, ct.tokenStream.sub, 1)
    if st == NATS_TIMEOUT: break
    if not checkStatus(st): break
    let data = $natsMsg_GetData(msg)
    natsMsg_Destroy(msg)
    let env = decode(data)
    if env.kind != ekEvent or env.payload == nil: continue
    let p = env.payload
    if p{"sessionId"}.getStr("") != ct.tokenStream.session: continue
    if ct.tokenStream.cb != nil:
      ct.tokenStream.cb(p{"sessionId"}.getStr(""),
                        p{"content"}.getStr(""),
                        p{"reasoning"}.getStr(""))

proc pumpSteer*(ct: CoreTools, discardControls = false) =
  ## Drain svc.session.<id>.steer messages and enqueue each injected user
  ## message for runTurn to fold into the running turn. Steer is fire-and-forget
  ## from the client, so there is no reply; the queue is drained by runTurn at
  ## the top of every LLM round and again before it would emit "done" (giving a
  ## queued steer the chance to keep the agent working — the Pi pattern).
  ## A payload carrying __cancel: true is a CONTROL message (agent_stop's
  ## turn abort), not user content: it raises the cancel flag runTurn checks
  ## between rounds instead of being folded into the conversation.
  if ct.steerStream == nil or ct.steerStream.sub == nil: return
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, ct.steerStream.sub, 1)
    if st == NATS_TIMEOUT: break
    if not checkStatus(st): break
    let data = $natsMsg_GetData(msg)
    natsMsg_Destroy(msg)
    let env = decode(data)
    if env.kind != ekEvent or env.payload == nil: continue
    if env.payload{"__cancel"}.getBool(false):
      # discardControls: this drain belongs to the START of a turn, so a
      # queued control is a leftover from a turn that is no longer running
      # (or a duplicate from the client pressing stop twice). Raising the flag
      # here would cancel the turn that is just beginning — the reported
      # "I must type continue twice" bug. It is dropped instead.
      if not discardControls:
        ct.steerStream.cancelRequested = true
        ct.steerStream.cancelAt = epochTime()
      continue
    # A settlement notice rides the same subject but is NOT user content:
    # it is runtime machinery about a subagent, delivered structurally so the
    # transcript can tell it apart from something the human typed. Queued
    # separately and folded in by drainNotices as a marked message.
    if env.payload{"notice"} != nil and
        env.payload{"notice"}.kind == JObject:
      ct.steerStream.notices.add(env.payload{"notice"})
      continue
    let content = env.payload{"content"}.getStr("")
    if content.len > 0:
      ct.steerStream.queue.add(content)

proc pumpMap*(ct: CoreTools) =
  ## Drain svc.session.<id>.map — the repomap component's auto-append
  ## publications (one per conversation, built on ev.workspace.opened).
  ## Queue for drainMap; runTurn appends via ctxAppend so the map is
  ## append-only history, cache-stable for the conversation's lifetime.
  if ct.mapStream == nil or ct.mapStream.sub == nil: return
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, ct.mapStream.sub, 1)
    if st == NATS_TIMEOUT: break
    if not checkStatus(st): break
    let data = $natsMsg_GetData(msg)
    natsMsg_Destroy(msg)
    let env = decode(data)
    if env.kind != ekEvent or env.payload == nil: continue
    let ws = env.payload{"workspace"}.getStr("")
    let map = env.payload{"map"}.getStr("")
    if ws.len > 0 and map.len > 0:
      ct.mapStream.queue.add((ws, map))

proc pumpDiag*(ct: CoreTools) =
  ## Drain svc.session.<id>.diag — the lsp component's asynchronous
  ## diagnostics publications (one per edited file, delivered when the server
  ## answered instead of making the edit wait). Queue for drainDiagnostics;
  ## runTurn appends it as append-only history.
  if ct.diagStream == nil or ct.diagStream.sub == nil: return
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, ct.diagStream.sub, 1)
    if st == NATS_TIMEOUT: break
    if not checkStatus(st): break
    let data = $natsMsg_GetData(msg)
    natsMsg_Destroy(msg)
    let env = decode(data)
    if env.kind != ekEvent or env.payload == nil: continue
    let path = env.payload{"path"}.getStr("")
    let text = env.payload{"text"}.getStr("")
    if path.len == 0 or text.len == 0: continue
    ct.diagStream.queue.add((path, text, env.payload{"clean"}.getBool(false)))

proc pumpMemory*(ct: CoreTools) =
  ## Drain svc.session.<id>.memory — the memory component's recall block for
  ## this conversation. Queue for drainMemory, which runTurn appends as
  ## append-only history; the frozen prefix is untouched (docs/research/MEMORY.md
  ## §4). Never blocks: the component decides what is worth sending, so the
  ## runner carries only the rendered text.
  if ct.memoryStream == nil or ct.memoryStream.sub == nil: return
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, ct.memoryStream.sub, 1)
    if st == NATS_TIMEOUT: break
    if not checkStatus(st): break
    let data = $natsMsg_GetData(msg)
    natsMsg_Destroy(msg)
    let env = decode(data)
    if env.kind != ekEvent or env.payload == nil: continue
    let text = env.payload{"block"}.getStr("")
    if text.len > 0:
      ct.memoryStream.queue.add text

proc pumpAdvise*(ct: CoreTools) =
  ## Drain svc.session.<id>.advise — turn-bound advisory requests from the
  ## expert peer. Each request is answered immediately: accepted only while
  ## the named turn is still active (one advisory per turn, no exact repeat),
  ## otherwise rejected with a stable reason. Fire-and-forget steer is for
  ## user type-ahead; autonomous advice must not leak into a later turn, so
  ## this surface is request/reply and fail-closed. Also serviced while the
  ## runner's main loop is idle (session.nim), so a late advise gets a
  ## rejection reply instead of sitting queued for the next turn.
  if ct.adviseStream == nil or ct.adviseStream.sub == nil: return
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, ct.adviseStream.sub, 1)
    if st != NATS_OK: break  # timeout or error: nothing (more) to do now
    let data = $natsMsg_GetData(msg)
    let reply = $natsMsg_GetReply(msg)
    natsMsg_Destroy(msg)
    if reply.len == 0: continue
    var env: Envelope
    try:
      env = decode(data)
    except CatchableError:
      let resp = errorEnvelope(newId(), "bad-envelope",
        "expected a call envelope on the advise subject")
      ct.nc.publish(reply, resp.encode())
      continue
    let p = env.args
    let sessionId = p{"sessionId"}.getStr("")
    let turnId = p{"turnId"}.getStr("")
    let content = p{"content"}.getStr("")
    var reason = ""
    var accepted = false
    if env.kind != ekCall or env.tool != "advise":
      reason = "bad-envelope"
    elif ct.activeTurn == nil or ct.activeTurn.session.len == 0:
      reason = "no-active-turn"
    elif sessionId.len == 0 or sessionId != ct.activeTurn.session:
      reason = "wrong-session"
    elif turnId.len == 0 or turnId != ct.activeTurn.id:
      reason = "stale-turn"
    elif content.len == 0:
      reason = "empty"
    elif content == ct.adviseStream.lastContent:
      reason = "duplicate"
    elif ct.activeTurn.advisories >= 1:
      reason = "advisory-limit"
    else:
      accepted = true
      ct.activeTurn.advisories += 1
      ct.adviseStream.lastContent = content
      ct.adviseStream.queue.add(p)
    try:
      let resp = resultEnvelope(env.id,
        %*{"accepted": accepted, "reason": reason})
      ct.nc.publish(reply, resp.encode())
    except CatchableError as e:
      stderr.writeLine("core: advise reply publish failed: " & e.msg)

proc handleNestedCall*(ct: CoreTools, env: Envelope): Envelope =
  ## Admission + dispatch for one nested tool call from a session-context
  ## program (arrives on svc.session.<id>.tool, pumped from the idle slot).
  ## Every check here fails closed: no live turn, no matching lease, hidden
  ## or internal target, or a missing required argument — all denied before
  ## dispatchToolCall re-enters the single gate (approval, timeout).
  if env.kind != ekCall:
    return errorEnvelope(env.id, "no-call", "expected a call envelope")
  if env.args == nil or env.args.kind != JObject:
    return errorEnvelope(env.id, "bad-args", "tool arguments must be an object")
  # lease: the in-flight session-context tool owns the proxy; a request
  # without a live lease (stale, guessed, or no turn running) is denied.
  # Leases are keyed by id (P2.5 B): each session-context dispatch owns its
  # entry, so one completing cannot invalidate another still in flight.
  if ct.nested == nil or ct.nested.session.len == 0 or ct.nested.leases.len == 0:
    return errorEnvelope(env.id, "no-session",
      "nested calls are only valid while a session-context tool is running")
  let lease = env.args{"__session"}{"lease"}.getStr("")
  var leaseData: NestedLease
  if lease.len == 0 or not ct.nested.leases.hasKey(lease):
    return errorEnvelope(env.id, "bad-lease", "stale or unknown nested-call lease")
  leaseData = ct.nested.leases[lease]
  # The lease's validity window gates EVERYTHING else (fail closed early):
  # an expired outer call is denied before tool resolution, argument
  # validation, or dispatch can look at it.
  if not leaseData.hasDeadline:
    return errorEnvelope(env.id, "expired", "nested-call deadline is unavailable")
  let outerMs = (leaseData.deadline - getMonoTime()).inMilliseconds.int
  if outerMs <= 0:
    return errorEnvelope(env.id, "expired", "nested-call deadline expired")
  let tool = env.tool
  # internal and recursive surfaces are never reachable from a program:
  # chat/session are core wiring, invoke would bypass admission, and
  # fabric-in-fabric would recurse through the proxy.
  if tool in ["fabric", "agent", "chat", "session", "invoke", "session_prepare",
              "ui"]:
    return errorEnvelope(env.id, "denied",
      "tool '" & tool & "' is not reachable through nested calls")
  let comp = ct.cat.toolIndex.getOrDefault(tool)
  if comp.len == 0:
    return errorEnvelope(env.id, "no-tool",
      "no component provides tool '" & tool & "' — is it registered?")
  let schema = ct.cat.toolSchema(tool)
  if schema != nil and schema.isHidden():
    return errorEnvelope(env.id, "denied",
      "tool '" & tool & "' is hidden and not reachable through nested calls")
  let expected = env.args{"__session"}{"catalog"}
  if expected != nil:
    let reg = ct.cat.components[comp]
    if expected{"component"}.getStr("") != comp or
        expected{"version"}.getStr("") != reg.version or
        expected{"fingerprint"}.getStr("") != schemaFingerprint(schema):
      return errorEnvelope(env.id, "catalog-changed",
        "tool '" & tool & "' changed after the Fabric schema snapshot")
  # __session is private proxy context. Validate it above, then remove it from
  # the copy that reaches approval, session events, and the target component.
  let cleanArgs = env.args.copy()
  let requestedMs = cleanArgs{"__session"}{"remainingMs"}.getInt(0)
  cleanArgs.delete("__session")
  let invalid = validateToolArgs(schema, cleanArgs)
  if invalid.len > 0:
    return errorEnvelope(env.id, "bad-args", invalid)
  let remainingMs = if requestedMs > 0: min(outerMs, requestedMs)
                    else: outerMs
  if remainingMs <= 0:
    return errorEnvelope(env.id, "expired", "nested-call deadline expired")
  try:
    result = resultEnvelope(env.id,
      ct.dispatchToolCall(tool, cleanArgs, deadlineMs = remainingMs))
  except CatchableError as e:
    result = errorEnvelope(env.id, "boom", e.msg)

proc pumpNested*(ct: CoreTools) =
  ## Drain svc.session.<id>.tool — nested calls from a running session-context
  ## program — and answer each through the normal dispatch gate. Called from
  ## dispatchSubjectCall's idle slot, like pumpSteer: the runner is blocked
  ## waiting for the fabric/agent reply and keeps its service surfaces alive.
  if ct.nested == nil or ct.nested.sub == nil: return
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, ct.nested.sub, 1)
    if st != NATS_OK: break  # timeout or error: nothing (more) to do now
    let data = $natsMsg_GetData(msg)
    let hasReply = $natsMsg_GetReply(msg)
    natsMsg_Destroy(msg)
    if hasReply.len == 0: continue
    let env = decode(data)
    let resp = handleNestedCall(ct, env)
    ct.nc.publish(hasReply, resp.encode())

const partialReplyGraceMs = 1_000

proc partialArgs(args: JsonNode, reason, errorText: string): JsonNode =
  ## Preserve a component's completed-but-partial result across a dispatch
  ## timeout/cancel. The marker is private machine data; conversation's tool
  ## projection renders the human-facing wording without trusting a component
  ## to phrase cancellation consistently.
  if args != nil and args.kind == JObject:
    result = args.copy()
  else:
    result = %*{"value": args}
  result["__partial"] = %true
  result["__partialReason"] = %reason
  result["__toolError"] = %true
  result["error"] = %errorText

proc waitPartialReply(ct: CoreTools, sub: ptr natsSubscription,
                      graceMs: int, reason, errorText: string): JsonNode =
  ## After publishing cancel.<component>, give cooperative components a short
  ## grace period to return the bytes they captured before termination. A
  ## component that does not answer remains a normal timeout/cancel error.
  let deadline = epochTime() + graceMs.float / 1000.0
  while epochTime() < deadline:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, sub, 25)
    if st == NATS_OK:
      let reply = decode($natsMsg_GetData(msg))
      natsMsg_Destroy(msg)
      if reply.kind == ekResult:
        return partialArgs(reply.args, reason, errorText)
      return nil
    if st != NATS_TIMEOUT and not checkStatus(st): return nil
  nil

proc publishToolCancel(ct: CoreTools, subject, tool, sessionId: string) =
  ## NATS request/reply has no cancellation primitive; components opt into the
  ## side channel and match the injected session id. Keep this helper shared by
  ## the turn-cancel and ordinary timeout paths.
  if not subject.startsWith("svc.") or not subject.endsWith(".call"): return
  let comp = subject["svc.".len ..< subject.len - ".call".len]
  if comp.len == 0: return
  try:
    ct.nc.publish("cancel." & comp,
      Envelope(v: 1, id: newId(), kind: ekEvent,
               payload: %*{"sessionId": sessionId, "tool": tool,
                           "ts": epochTime()}).encode())
  except CatchableError:
    discard

proc dispatchSubjectCall*(ct: CoreTools, subject: string, tool: string,
                          args: JsonNode, timeoutMs: int, caller = ""): JsonNode =
  ## Request/reply to an explicit subject (svc.<comp>.call or a scoped
  ## session subject). While waiting for the reply, keep the service surface
  # alive: core's own tools (so a component calling back into core mid-turn
  # cannot deadlock), the catalog, the supervisor, the live token stream.
  let env = callEnvelope(tool, args, caller)
  let data = env.encode()
  let inbox = "_INBOX." & newId()
  # NIF_LOG_LEVEL=debug: how long this dispatch waited for the callee's reply —
  # publish to reply, which for a model call is the whole provider round trip.
  # Note the line lands in whichever process ran the dispatch: the session
  # runner compiles this module too and calls the llm component directly, so
  # the runner<->core hop is not in the model-call path at all (measured: 1ms).
  # Budget and method: bench/README.md, "Model-call overhead".
  let coreTiming = getEnv("NIF_LOG_LEVEL", "") == "debug"
  let dispAt = getMonoTime()
  var sub: ptr natsSubscription
  var st = natsConnection_SubscribeSync(addr sub, ct.nc.conn, inbox.cstring)
  if not checkStatus(st):
    raise newException(IOError, "subscribe inbox: " & getErrorString(st))
  defer: natsSubscription_Destroy(sub)
  st = natsConnection_PublishRequest(ct.nc.conn, subject.cstring,
                                     inbox.cstring, data.cstring,
                                     data.len.cint)
  if not checkStatus(st):
    raise newException(IOError, "publish request: " & getErrorString(st) &
      " (" & $data.len & " bytes; bus max_payload " &
      $natsConnection_GetMaxPayload(ct.nc.conn) & " bytes)")
  let deadline = epochTime() + timeoutMs.float / 1000.0
  # Liveness of the CALLEE, checked on a coarse cadence inside this loop
  # (issue #116): a component that dies mid-call can never answer, so waiting
  # out the tool's own cap (up to 15 minutes for delegated tools) reports a
  # lie — "timed out" for work that stopped instantly. Only a real reap is a
  # signal; a merely slow but registered component keeps its full cap, and a
  # multi-replica group with a survivor is never failed.
  var departAt = epochTime() + componentDeparturePollMs.float / 1000.0
  # The processes this request could have reached, captured NOW (before any
  # death) so the probe can tell "the same group is still there" from "a
  # restarted process that never saw this request".
  var sentTo: seq[int]
  block:
    var comp = ct.cat.toolIndex.getOrDefault(tool)
    if comp.len == 0 and subject.startsWith("svc.") and
        subject.endsWith(".call"):
      comp = subject["svc.".len ..< subject.len - ".call".len]
    if comp.len > 0 and comp != "core": sentTo = ct.livePids(comp)
  while epochTime() < deadline:
    var msg: ptr natsMsg
    let ns = natsSubscription_NextMsg(addr msg, sub, streamPollMs(ct))
    if ns == NATS_OK:
      let resp = decode($natsMsg_GetData(msg))
      natsMsg_Destroy(msg)
      if coreTiming:
        # echo, not the SDK's ev.log: core imports only the pure SDK modules
        # (never the Component machinery), and this line belongs in the
        # dispatching process's own log either way.
        echo "dispatch " & tool & " wait=" &
          $int((getMonoTime() - dispAt).inMilliseconds) & "ms"
      if resp.kind == ekError:
        raise newException(ComponentCallError,
          resp.error{"message"}.getStr("component error"))
      return resp.args
    # idle slot: keep core responsive to its own tools, the catalog, and the
    # live LLM token stream (so streaming thinking reaches the UI while we wait)
    pumpCoreWhileBusy(ct)
    ct.cat.pump()
    if ct.sup != nil:
      ct.sup.pump(ct.cat)
    if epochTime() >= departAt:
      departAt = epochTime() + componentDeparturePollMs.float / 1000.0
      # Probe AFTER the supervisor pumped: a death reaped just now is visible
      # here in the same tick, so the caller learns within ~2 polls of the reap.
      let gone = departureCheck(ct, tool, subject, sentTo)
      if gone.len > 0:
        publishToolCancel(ct, subject, tool,
          if ct.activeTurn != nil: ct.activeTurn.session else: "")
        raise newException(ComponentExitedError, gone)
    pumpTokenStream(ct)
    pumpSteer(ct)
    pumpBusyCall(ct)
    pumpMap(ct)
    pumpDiag(ct)
    pumpMemory(ct)
    # Turn cancellation while THIS dispatch is in flight: stop waiting for
    # the reply (TurnCancelled). Only during a live turn, and only for a
    # fresh cancel — non-turn dispatches (model selection, session_prepare)
    # and stale flags are unaffected. The callee would keep running (NATS
    # request/reply has no cancel semantics), so also ask it to abandon the
    # in-flight work: components opt in by subscribing their own
    # cancel.<component> subject and matching the session id (bash kills
    # the command's process group; components without a subscription drop
    # the message).
    if ct.steerStream != nil and ct.steerStream.cancelRequested and
        ct.activeTurn != nil and ct.activeTurn.session.len > 0 and
        epochTime() - ct.steerStream.cancelAt <= 30.0:
      let sessionId = ct.activeTurn.session
      publishToolCancel(ct, subject, tool, sessionId)
      let partial = waitPartialReply(ct, sub, partialReplyGraceMs, "cancelled",
                                     "cancelled by request")
      if partial != nil: return partial
      raise newException(TurnCancelled, "cancelled by request")
    pumpAdvise(ct)
    pumpNested(ct)
  # The component may have captured useful output before its timeout. Ask it
  # to stop and briefly accept a final partial result; otherwise retain the
  # established timeout error shape.
  let sessionId = if ct.activeTurn != nil: ct.activeTurn.session else: ""
  publishToolCancel(ct, subject, tool, sessionId)
  let timeoutError = "tool '" & tool & "' (" & subject & ") timed out after " &
                     $timeoutMs & "ms"
  let partial = waitPartialReply(ct, sub, partialReplyGraceMs, "timed_out",
                                 timeoutError)
  if partial != nil: return partial
  raise newException(IOError, timeoutError)

proc grantedRootsFor*(ct: CoreTools, session: string): seq[string] =
  ## Human-granted extra roots for a conversation, from the store.
  ##
  ## Why the store and not the conversation header: a grant is a security
  ## decision, so its persistence must not share the header's best-effort
  ## update helper (a swallowed write failure would leave the live policy and
  ## the reloaded policy different). One document per session id; a store that
  ## is down yields no grants, which fails closed toward the primary workspace.
  result = @[]
  if session.len == 0: return
  try:
    let item = ct.storeGetItem("grantedroot", session & ":roots")
    if item.value == nil: return
    let decoded = decodeSandboxPolicy(item.value)
    for r in decoded.writeRoots:
      if r notin result: result.add r
  except CatchableError:
    # Unreachable store or an unreadable/legacy record: no grants. Never widen
    # on a parse failure, and never treat malformed data as an implicit deny of
    # the workspace itself.
    result = @[]

proc saveGrantedRoots*(ct: CoreTools, session, workspace: string,
                       roots: seq[string]): bool =
  ## Persist the granted-root set for a conversation. Returns false on a store
  ## failure so the caller refuses the grant rather than activating a live
  ## policy that would not survive a restart.
  if session.len == 0 or workspace.len == 0: return false
  var policy = initialSandboxPolicy(workspace)
  for r in roots:
    policy.addGrant(r)
  try:
    discard ct.storePutRev("grantedroot", session & ":roots",
                           encodeSandboxPolicy(policy))
    return true
  except CatchableError:
    return false

proc graphSignature*(primary: string): string =
  ## A cheap signature of the checkout graph: if it changes, the workspace set
  ## may have changed. One `stat`, not a git invocation, on the dispatch path.
  ##
  ## `git worktree add/remove` creates or deletes a directory under
  ## `<commonDir>/worktrees/`, so that directory IS the signal. Three measured
  ## facts (WORKTREES.md §4.2a), each load bearing:
  ##
  ## - **Sub-second precision is required.** Two `worktree add`s inside one
  ##   second share `st_mtime` at SECOND granularity (measured:
  ##   …0336904597 vs …0342904512 ns, same second). A seconds-based signature
  ##   silently keeps the second tree invisible — exactly the bug this exists
  ##   to kill. `getFileInfo().lastWriteTime.nanosecond` carries it.
  ## - **Absence is a value.** git DELETES `<commonDir>/worktrees/` when the
  ##   last worktree goes, so a failed stat must encode "no such directory"
  ##   rather than leave the previous signature (and its stale set) in place.
  ## - **`size` is NOT a usable backstop.** Measured: the directory's `st_size`
  ##   stayed 4096 across adds and removes, because it reflects the directory
  ##   inode, not its entry count. Counting entries would be correct but costs a
  ##   `readdir` on every dispatch; mtime alone is enough, so that is what this
  ##   uses. Do not re-add `size` believing it adds safety — it adds nothing.
  if primary.len == 0: return ""
  let shape = checkoutShape(primary)
  if shape.kind == ckNone: return "nodir"
  result = shape.commonDir
  if shape.commonDir.len == 0: return result
  try:
    let info = getFileInfo(shape.commonDir / "worktrees")
    let stamp = info.lastWriteTime
    result.add "\n" & $stamp.toUnix & "." & $stamp.nanosecond
  except CatchableError:
    result.add "\nabsent"   # no worktrees, or git removed the directory

proc workspaceRootsFor*(ct: CoreTools): seq[string] =
  ## The conversation's workspace set: the primary workspace plus the trees
  ## that belong to the same project (core/workspace.nim).
  ##
  ## Recomputed only when one of two INDEPENDENT things moved:
  ## - `rootsKey` — the primary or the human-granted roots changed;
  ## - `graphSig` — the repository's checkout graph changed, so a worktree
  ##   created mid-conversation is admitted on the next dispatch without a
  ##   grant and without a runner restart.
  ## Neither replaces the other (a grant must rebuild when the graph is
  ## unchanged; a new tree must rebuild when nothing was granted).
  let primary = if ct.nested != nil: ct.nested.workspace else: ""
  if primary.len == 0: return @[]
  # Human grants join the set the write fence and components both consult. The
  # cache key includes them, so a grant or revocation rebuilds the set on the
  # next call without a store read on every dispatch.
  var granted = grantedRootsFor(ct, if ct.nested != nil: ct.nested.session else: "")
  var key = normalizeRoot(primary)
  for g in granted: key.add "\n" & g
  let sig = graphSignature(primary)
  if ct.nested.workspaceRoots.len == 0 or ct.nested.rootsKey != key or
      ct.nested.graphSig != sig:
    ct.nested.workspaceRoots = computeWorkspaceRoots(primary)
    for g in granted:
      let added = addWorkspaceRoot(ct.nested.workspaceRoots, g)
      if not added.ok:
        echo "core: granted root not added: " & added.error
    ct.nested.rootsKey = key
    ct.nested.graphSig = sig
    ct.nested.checkoutCached = checkoutShape(primary)
  if ct.nested.isolation == "worktree":
    # Isolation narrows the CLAIM set to the conversation's own tree plus the
    # human's grants — never the auto-discovered primary or its siblings.
    # Everything else stays visible to reads (there is no read fence) and to
    # components that use the set to ACCEPT work; only the write claim narrows.
    # Same rule as session_info's readback (claimRootsFor).
    return claimRootsFor(primary, ct.nested.isolation, granted)
  ct.nested.workspaceRoots

const SandboxCacheTtlMs = 2000'i64
  ## How long a dispatch may reuse a policy snapshot. The value is a HUMAN
  ## decision that another process can change at any moment, so it must not be
  ## cached for a runner's lifetime; it also must not cost a store round trip on
  ## every tool call. Two seconds bounds both, and an update inside the window
  ## is late rather than lost.

proc sandboxPolicyFor*(ct: CoreTools): JsonNode =
  ## The conversation's effective sandbox policy, as handed to components.
  ##
  ## This is the ONE place the decision is read for dispatch, so every path
  ## (serial, parallel, invoke, nested) sees the same snapshot for the same
  ## conversation — a policy that one path honored and another ignored would be
  ## the whole failure mode this stage exists to rule out. Cached briefly, and
  ## only for a live session: a direct bus call has no conversation, so it has
  ## no policy and gets none (a caller cannot borrow another's reach).
  if ct.nested == nil or ct.nested.session.len == 0: return nil
  if ct.nested.sandboxCached != nil and ct.nested.sandboxKey == ct.nested.session and
      ct.nested.sandboxAt > 0 and
      getMonoTime().ticks - ct.nested.sandboxAt < SandboxCacheTtlMs:
    return ct.nested.sandboxCached
  let session = ct.nested.session
  var doc: JsonNode = nil
  try:
    # loaded with the CURRENT workspace so an unpersisted conversation still
    # reports the default it is running under rather than nothing.
    let loaded = ct.loadSandboxPolicy(session, ct.nested.workspace)
    doc = encodeSandboxPolicy(loaded.policy)
    # The conversation's OWN workspace is always inside its own policy
    # (`ensureWorkspace`), resolved HERE against the runner's authoritative
    # cwd. Without it a conversation whose workspace MOVED (a worktree move, a
    # repin) would have every filesystem tool refuse the single tree it works
    # in — a sandbox refusing its own home. It cannot widen beyond the tree
    # relative paths already resolve from, and it leaves enablement and deny
    # rules untouched. Deliberately NOT folded into loadSandboxPolicy: the
    # inheritance path passes the CHILD's workspace to that loader, and a
    # loader that widened would make `sandbox_inherit`'s containment check
    # vacuous.
    if loaded.policy.enabled:
      var effective = loaded.policy
      effective.ensureWorkspace(ct.nested.workspace)
      doc = encodeSandboxPolicy(effective)
    doc["rev"] = %loaded.rev
    doc["persisted"] = %loaded.persisted
    # Stamped HERE, not left for a consumer to infer. A component that had to
    # guess whether the document it received was enforced would eventually guess
    # optimistically, and "configured" would silently become "sandboxed" in some
    # component's own wording. False until a stage that confines something.
    doc["enforced"] = %false
    # WHICH halves actually act on the policy. `enforced` answers the
    # whole-conversation question (still no); this answers "is a confined read
    # actually confined", which since issue #91 item 3 is yes for the file
    # tools and the policy-driven shell guard. A reader that saw only
    # `enforced: false` would conclude reads are unconfined and stop there.
    doc["seams"] = %*{"filesystem": "enforced", "shell": "enforced"}
  except CatchableError:
    # Unreadable policy must not read as "no policy": a component that sees nil
    # would take its unrestricted path. An explicit unreadable marker lets an
    # enforcing component fail closed once any of them enforce.
    doc = %*{"version": SandboxPolicyVersion, "enabled": false,
             "unreadable": true, "enforced": false}
  doc["session"] = %session
  ct.nested.sandboxCached = doc
  ct.nested.sandboxAt = getMonoTime().ticks
  ct.nested.sandboxKey = session
  doc

proc injectSandboxContext*(ct: CoreTools, schema, callArgs: JsonNode) =
  ## Private per-dispatch sandbox policy for tools that declare they want it
  ## (`x-harness.sandbox` in their schema — data, not a component-name list in
  ## core, so a new component opts in without touching this file).
  ##
  ## Two rules make this trustworthy rather than decorative:
  ##
  ## - any caller-supplied `__sandbox` is DELETED first. Tool arguments come
  ##   from the model; a policy a caller can write is not a policy. This is the
  ##   same reason `__session` is overwritten rather than trusted.
  ## - a tool that does not declare it does not receive it, and does not keep a
  ##   smuggled copy on its way through.
  ##
  ## Injected after the model's message exists and never into a schema or the
  ## frozen prompt, so the request prefix is untouched (prompt-cache discipline,
  ## same as __workspace).
  if callArgs == nil or callArgs.kind != JObject: return
  # Nim's json.delete RAISES KeyError ("key not in object") on an absent key —
  # unlike the JS/Go map APIs a reader may assume. This runs on EVERY dispatch
  # (including core's own catalog seeding, where nothing declares the field), so
  # the unconditional form aborted the runner's catalog seed and left it
  # tool-blind: every invoke then answered "not available through invoke",
  # which reads like a missing tool rather than a one-line bug here.
  if callArgs.hasKey("__sandbox"): callArgs.delete("__sandbox")
  if schema == nil: return
  if schema{"x-harness"}{"sandbox"} == nil: return
  let policy = ct.sandboxPolicyFor()
  if policy == nil: return
  callArgs["__sandbox"] = policy

proc injectWorkspaceContext*(ct: CoreTools, schema, callArgs: JsonNode) =
  ## Private per-call context for tools that declare the workspace policy
  ## (x-harness.workspace): the trees this conversation considers its own.
  ##
  ## It is invisible to the provider — injected after the model's message is
  ## written, and never rendered into the frozen system prompt or a tool schema
  ## — so a worktree that appears mid-conversation widens what components accept
  ## without changing one byte of the request prefix (AGENTS.md, prompt-cache
  ## discipline). Components that do not care ignore the field; one that does
  ## (lsp) indexes a sibling checkout as the tree it actually is instead of
  ## refusing it as "outside the workspace".
  if schema == nil or callArgs == nil or callArgs.kind != JObject: return
  if schema{"x-harness"}{"workspace"} == nil: return
  let roots = workspaceRootsFor(ct)
  if roots.len == 0: return
  var arr = newJArray()
  for r in roots: arr.add(%r)
  var ws = %*{"root": roots[0], "roots": arr}
  # The git shape of the conversation's own tree (WORKTREES.md §4.2b). Purely
  # additive: a component that only reads root/roots keeps working. It exists
  # for the consumers that cannot infer it from a path — bash's guard (which
  # tree the sandbox root really is, and that it is a linked worktree of
  # another checkout) — and it is the same fact session_info reports, so the
  # model and a component can never disagree about where the work is.
  if ct.nested != nil and ct.nested.checkoutCached.kind != ckNone:
    let co = ct.nested.checkoutCached
    ws["primary"] = %(if co.primaryRoot.len > 0: co.primaryRoot
                      else: roots[0])
    ws["worktree"] = %*{
      "linked": co.kind == ckLinkedWorktree,
      "branch": co.branch,
      "primaryRoot": co.primaryRoot,
      "submodule": co.kind == ckSubmodule}
  callArgs["__workspace"] = ws

proc applyWorkspace*(schema, args: JsonNode, workspace: string) =
  ## Resolve schema-declared path arguments against the active conversation's
  ## workspace. Core knows no component names: components opt in with
  ## x-harness.workspace {pathFields, defaultPathFields, pathArrayFields
  ## (string items), pathObjectArrayFields ([{field, pathField}]), cwdField}.
  ## Path-shaped fields are resolved against the conversation workspace when
  ## relative; cwdField is the same — a relative value is workspace-relative
  ## ("components/models"), never cwd-relative, so it can bound the
  ## pathFields it is paired with.
  if schema == nil or args == nil or args.kind != JObject or workspace.len == 0:
    return
  let policy = schema{"x-harness"}{"workspace"}
  if policy == nil or policy.kind != JObject: return

  proc resolve(raw: string): string =
    if raw.len == 0 or raw == ".": return workspace
    if raw.isAbsolute(): return raw
    workspace / raw

  let pathFields = policy{"pathFields"}
  if pathFields != nil and pathFields.kind == JArray:
    for field in pathFields:
      let name = field.getStr("")
      if name.len > 0 and args{name} != nil and args{name}.kind == JString:
        args[name] = %resolve(args{name}.getStr(""))
  let defaults = policy{"defaultPathFields"}
  if defaults != nil and defaults.kind == JArray:
    for field in defaults:
      let name = field.getStr("")
      if name.len > 0 and (args{name} == nil or args{name}.getStr("") in ["", "."]):
        args[name] = %workspace
  # Fields declared as WRITE paths (x-harness.writes.paths) are path-shaped too,
  # and an array-valued one (git_commit's `paths`) holds files the tool will
  # write. Without this, a relative entry reaches the component unresolved, the
  # write fence evaluates it against the wrong base, and an isolated
  # conversation is refused for a path that IS inside its tree. `pathArrayFields`
  # is the equivalent declaration for read/target paths; this covers the write
  # fields that were never declared either way.
  let writePaths = schema{"x-harness"}{"writes"}{"paths"}
  if writePaths != nil and writePaths.kind == JArray:
    for field in writePaths:
      let name = field.getStr("")
      if name.len == 0 or args{name} == nil: continue
      if args{name}.kind == JString:
        args[name] = %resolve(args{name}.getStr(""))
      elif args{name}.kind == JArray:
        var arr = args{name}
        for item in mitems arr:
          if item.kind == JString:
            item = %resolve(item.getStr(""))

  let arrays = policy{"pathArrayFields"}
  if arrays != nil and arrays.kind == JArray:
    for field in arrays:
      let name = field.getStr("")
      if name.len > 0 and args{name} != nil and args{name}.kind == JArray:
        var arr = args{name}  # JsonNode is a ref: iterate and patch in place
        for item in mitems arr:
          if item.kind == JString:
            item = %resolve(item.getStr(""))
  let objArrays = policy{"pathObjectArrayFields"}
  if objArrays != nil and objArrays.kind == JArray:
    for spec in objArrays:
      if spec == nil or spec.kind != JObject: continue
      let name = spec{"field"}.getStr("")
      let pathField = spec{"pathField"}.getStr("path")
      if name.len == 0: continue
      if args{name} != nil and args{name}.kind == JArray:
        var arr = args{name}  # JsonNode is a ref: iterate and patch in place
        for item in mitems arr:
          if item.kind != JObject: continue
          let p = item{pathField}
          if p != nil and p.kind == JString:
            item[pathField] = %resolve(p.getStr(""))
  let cwdField = policy{"cwdField"}.getStr("")
  if cwdField.len > 0:
    if args{cwdField} == nil or args{cwdField}.kind != JString or
       args{cwdField}.getStr("") in ["", "."]:
      args[cwdField] = %workspace
    elif not args{cwdField}.getStr("").isAbsolute():
      # Resolve like pathFields, not against the process cwd: a caller that
      # sends a relative root ("components/models") means it relative to the
      # workspace it also resolved `path` against.
      args[cwdField] = %resolve(args{cwdField}.getStr(""))

proc checkToolAllowlist(ct: CoreTools, tool: string) =
  ## Enforce the same session scope on serial and parallel dispatches.
  # Per-session tool allowlist (subagent scoping): a conversation frozen
  # with a tools list may dispatch only those tools. Exempt: the runner
  # machinery a session needs to exist — "chat" (turns) and the store
  # quartet the runner itself persists through (transcript, headers,
  # exposure) — plus any hidden tool whose schema declares
  # x-harness.runner: true (§4.1, docs/research/COMPACTION.md). Requiring
  # hidden makes the claim enforceable: it is never offered to the model,
  # so a differently-named compactor
  # or recall tool works in allowlisted sessions without a core edit.
  # Trade-off: a model in an allowlisted session can still read/write the
  # shared KV store directly; scoping targets capabilities (bash, edit,
  # git, fabric, agent), not the transcript store the session needs to
  # exist.
  if ct.sessionAllowlist == nil or ct.sessionAllowlist[].len == 0:
    return
  if tool in ct.sessionAllowlist[]:
    return
  if tool in ["chat", "put", "get", "list", "del"]:
    return
  let schema = ct.cat.toolSchema(tool)
  if schema != nil and schema{"x-harness"}{"runner"}.getBool(false) and
      schema{"x-harness"}{"hidden"}.getBool(false):
    return
  raise newException(ValueError,
    "tool '" & tool & "' is not in this session's tool allowlist")

proc agentMaxDepth*(): int =
  ## NIF_AGENT_MAX_DEPTH (default 1): how deep delegation may nest. The
  ## caller's lineage depth must be BELOW this number to spawn — 0 forbids
  ## delegation entirely (even a root may not spawn). Keeping the default at
  ## 1 is deliberate: raising it changes the trust shape of the harness and
  ## should be an explicit act, and the team design (DSH-STEAL §5) assumes 1.
  ## An unreadable or negative value falls back to the default.
  try:
    let v = parseInt(getEnv("NIF_AGENT_MAX_DEPTH", "1").strip())
    return if v < 0: 1 else: v
  except CatchableError:
    return 1

proc lineageDepth*(ct: CoreTools, session: string, cap: int): int =
  ## Count sessionmeta.parent links from `session` up to a root: a root (no
  ## lineage record, or a record without a parent) is depth 0, its spawned
  ## children are 1, grandchildren 2. Bounded by the cap: the walk stops as
  ## soon as the depth passes it, so a (corrupt) lineage cycle cannot loop —
  ## it just exceeds the cap and is denied. Fail closed: a store error while
  ## verifying lineage returns cap + 1 (denied) — spawning cannot be
  ## verified, so it is not allowed.
  var cur = session
  var depth = 0
  while depth <= cap:
    var meta: JsonNode
    try:
      meta = ct.storeGetItem("sessionmeta", cur, 5_000).value
    except CatchableError:
      return cap + 1
    let parent = if meta != nil: meta{"parent"}.getStr("") else: ""
    if parent.len == 0:
      return depth
    inc depth
    cur = parent
  return depth

proc leaseIdFor(sessionId, callId: string): string =
  ## The lease key. Kept identical to the locks component's own derivation so
  ## core can release a lease it took without a second round trip.
  if callId.len > 0:
    sessionId & ":" & callId
  else:
    sessionId & ":" & $epochTime()

proc globClaim*(p: string): string =
  ## The stripe to claim for one declared path that may be a glob pattern.
  ##
  ## A resolved glob reaches the gate as a literal string (`/ws/**/*.go`), and
  ## the gate must not expand it: that would mean a filesystem walk in the
  ## dispatch path, duplicating the component's matcher, and it would race the
  ## component's own expansion. Instead claim the one directory the pattern
  ## cannot escape — the last separator BEFORE the first wildcard.
  ##
  ##   /ws/**/*.go      → /ws      (every match is under /ws)
  ##   /ws/src/*.go     → /ws/src
  ##   /ws/a*b/c.go     → /ws      (cut at the separator before `a*b`)
  ##   /ws/plain.go     → /ws/plain.go  (no wildcard: the file itself)
  ##
  ## Over-claiming is the safe direction: it can refuse a write that would have
  ## been fine, never allow one that conflicts. `*` and `?` are the only
  ## metacharacters the component's matcher understands, so finding one is the
  ## whole test.
  var wild = -1
  for i in 0 ..< p.len:
    if p[i] == '*' or p[i] == '?':
      wild = i
      break
  if wild < 0: return p
  var cut = -1
  for i in 0 ..< wild:
    if p[i] == '/': cut = i
  if cut <= 0: return ""   # no directory prefix: the caller uses the workspace
  p[0 ..< cut]

proc harnessClaimBase*(harnessRoot: string): string =
  ## The one directory a `x-harness.writes.harness` claim may live under:
  ## `$NIF_ROOT/var`, the harness's runtime state. Everything else under the
  ## root is the control plane — `core/`, `components/`, `sdk/` — which a
  ## workspace write guard must never appear to own (SANDBOX-PLAN §6: the
  ## agent edits the harness's own source tree, and no lease over it is
  ## meaningful). Empty when the root is unknown, which makes every harness
  ## claim invalid rather than silently unguarded.
  if harnessRoot.len == 0: return ""
  normalizeRoot(harnessRoot / "var")

proc harnessClaimsFor*(schema: JsonNode, harnessRoot: string): seq[string] =
  ## The harness-state paths a call will write, from
  ## `x-harness.writes: {"harness": ["var/plugins"]}` — paths relative to
  ## $NIF_ROOT (WRITE-ARBITRATION proposal A, phase 2).
  ##
  ## Why this shape exists at all: `plugins` and `mcp` mutate harness state
  ## (`var/plugins/<pkg>`, the MCP config), not conversation files. The two
  ## older shapes cannot express that — a workspace `paths` value would be
  ## refused by the fence as [E_WRITE_OUTSIDE], and the opaque root claim
  ## names the conversation workspace, which those tools never touch: for a
  ## client launched in a project directory (`NIF_ROOT` != workspace) the real
  ## write went completely unguarded while the claim covered an unrelated
  ## tree. Claiming the right directory is the whole point.
  ##
  ## Every entry is confined to `$NIF_ROOT/var`. An entry that escapes it (or
  ## an unknown harness root) is refused here and reported loudly; the caller
  ## then takes NO claim rather than the workspace-root fallback, because a
  ## lease over a tree the tool never touches reads as protection while
  ## guarding nothing. A declaration is static, so this cannot be corrected per
  ## call — the warning is the signal that it needs fixing.
  result = @[]
  if schema == nil: return
  let w = schema{"x-harness"}{"writes"}
  if w == nil or w.kind != JObject: return
  let listed = w{"harness"}
  if listed == nil or listed.kind != JArray: return
  let base = harnessClaimBase(harnessRoot)
  for entry in listed:
    let raw = entry.getStr("").strip()
    if raw.len == 0: continue
    if base.len == 0:
      echo "core: refusing a harness write claim: the harness root is unknown"
      continue
    if raw.isAbsolute():
      echo "core: refusing harness write claim '" & raw &
           "' — entries are relative to $NIF_ROOT, not absolute paths"
      continue
    # Entries are written the way they appear in the repo — "var/plugins",
    # relative to $NIF_ROOT — while the confinement test is against
    # $NIF_ROOT/var. Resolving against the root (not the base) is what makes
    # the two spellings agree.
    let resolved = normalizeRoot(normalizeRoot(harnessRoot) / raw)
    # normalizeRoot resolves symlinks and collapses "..", so this containment
    # test is the real gate, not a spelling check: a "..":-laden or absolute
    # entry cannot reach outside $NIF_ROOT/var through it. Everything past var/
    # is the control plane the agent edits as ordinary work.
    if resolved.len == 0 or resolved != base and
       not resolved.startsWith(base & "/"):
      echo "core: refusing harness write claim '" & raw &
           "' — outside " & base & "; the harness control plane is not claimable"
      continue
    result.add(resolved)

proc opaqueClaimRoot*(args, wsPolicy: JsonNode, roots: openArray[string],
                      primary: string, isolation = ""): string =
  ## The tree an opaque writer REALLY writes: the workspace-set root that
  ## contains its resolved `cwdField` (deepest match wins), else the primary.
  ## (WORKTREES.md §4.4.)
  ##
  ## The defect this closes: an opaque writer's claim was always
  ## `@[workspace]` — the conversation's PRIMARY — regardless of what the call
  ## touched. A `bash` with `cwd: <sibling>` therefore wrote the sibling
  ## unclaimed: the fence admitted the path (it is in the set) but no lease
  ## covered it, so a concurrent writer in another conversation could interleave
  ## with it freely. With worktrees that is the everyday case — the whole point
  ## of a tree is running builds there.
  ##
  ## Fail-safe by design: no `cwdField`, an unresolved value, or a cwd outside
  ## every root all keep the coarse primary claim, exactly as before. A
  ## conservative oversized claim serializes too much; claiming nothing would
  ## guard nothing, which is strictly worse.
  ##
  ## Cost: `containingRoot` is a normalized string comparison over the
  ## already-cached, already-normalized set — no stat, no git.
  if primary.len == 0: return ""
  # `cwdField` is declared under x-harness.workspace (the same node
  # applyWorkspace reads), NOT directly under x-harness.
  if wsPolicy != nil:
    let cwdField = wsPolicy{"cwdField"}.getStr("")
    if cwdField.len > 0 and args != nil:
      let v = args{cwdField}
      if v != nil and v.kind == JString:
        let cwd = v.getStr("")
        # applyWorkspace already resolved a relative cwd against the
        # conversation workspace, so this is normally absolute; a value that
        # escaped that resolution is given a chance here anyway.
        if cwd.len > 0 and cwd != ".":
          let resolved = if cwd.isAbsolute(): cwd else: primary / cwd
          let root = containingRoot(resolved, roots)
          if root.len > 0: return root
          # Isolation narrows the claim set to this tree alone, so a cwd
          # OUTSIDE that set must never fall back to the primary: doing so
          # claims a tree we are forbidden to write and let an isolated
          # conversation's bash run against the primary unleased.
          if isolation == "worktree": return ""
  primary

# --- approval-denial memo (per turn, per conversation) ----------------------
# A denied approval is a DECISION, not a transient error: re-asking inside the
# same turn cannot produce a different answer, so the gate refuses immediately
# from this memo instead of making the model wait out another full approval
# timeout.
#
# Measured failure this fixes: four audit subagents called `bash`, the first
# prompt went unanswered for its full 300 s and was denied, and the model
# retried — each retry burning another timeout until the tool-call budget ended
# the turn with no work done. A denial still does NOT end the turn (two shipped
# contracts require that a denial is just a tool result), but a repeat now costs
# milliseconds.
#
# Module-level on purpose, NOT a CoreTools field: CoreTools is passed BY VALUE
# through dispatchToolCall/runTurn and some paths construct it with nil streams
# (transcriptFor), so a ref field either gets copied away or dereferenced while
# nil. Process-scoped state keyed by the conversation is the honest shape here —
# one runner process serves exactly one conversation.
var deniedApprovals: HashSet[string]

proc approvalDeniedThisTurn*(session, tool: string): bool =
  deniedApprovals.contains(session & "\x00" & tool)

proc noteApprovalDenial*(session, tool: string) =
  deniedApprovals.incl(session & "\x00" & tool)

proc clearApprovalDenials*() =
  ## Called at every turn start: a new turn asks again, because a human may have
  ## changed their mind since the last one.
  deniedApprovals.clear()

proc writePathsFor*(schema, args: JsonNode, workspace: string,
                    harnessRoot: string = "",
                    roots: openArray[string] = [],
                    isolation = "", primaryRoot = ""): seq[string] =
  ## The paths a call will write, from its `x-harness.writes` declaration
  ## (docs/research/WRITE-ARBITRATION.md). Path-bound writers name their file
  ## arguments — already workspace-resolved by applyWorkspace — and an opaque
  ## writer (`bash`, `builder`) claims the workspace root itself. Core knows no
  ## component names; a component that declares nothing is treated as opaque,
  ## the conservative default, so forgetting to declare loses no protection.
  ##
  ## A declared value carrying a wildcard is claimed as its literal base
  ## directory (globClaim) — otherwise the stripe would be the pattern text,
  ## which prefix-matches no real file and would guard nothing.
  if workspace.len == 0: return @[]
  let policy = if schema != nil: schema{"x-harness"} else: nil
  # Orchestrators re-enter this gate for each nested call. An outer root claim
  # would block those calls (and child conversations) against their own parent.
  # Read-effect tools do not mutate files; internal runner machinery such as
  # chat must never hold a filesystem claim across a whole model round.
  if policy != nil and (policy{"sessionContext"}.getBool(false) or
      policy{"effect"}.getStr("") == "read" or
      (policy{"hidden"}.getBool(false) and policy{"runner"}.getBool(false))):
    return @[]
  let w = if schema != nil: schema{"x-harness"}{"writes"} else: nil
  # `writes: {"roots": true}` — this call legitimately touches EVERY root of the
  # set (a whole-repo formatter, a cross-tree build). It exists so that
  # "claim everything" is a statement rather than the accident an omitted
  # declaration used to be. Nothing shipped needs it yet.
  if w != nil and w.kind == JObject and w{"roots"}.getBool(false):
    if isolation == "worktree": return @[workspace]
    if roots.len == 0: return @[workspace]
    var all: seq[string]
    for r in roots:
      if r notin all: all.add r
    return all
  # An opaque writer claims the tree it actually works in, not the conversation
  # primary (opaqueClaimRoot / WORKTREES.md §4.4). Falls back to the primary
  # whenever the cwd cannot be resolved, so this is never WEAKER than before.
  var claimRoots = @roots
  # Explicit per-call primary target, never a persistent grant. Only the
  # runner's checkout-derived primary is eligible, and only an exact cwd match
  # (not an arbitrary sibling or a directory beneath the primary).
  if w != nil and w{"primary"}.getBool(false) and primaryRoot.len > 0:
    let cwdField = policy{"workspace"}{"cwdField"}.getStr("")
    let target = if cwdField.len > 0 and args != nil:
                   args{cwdField}.getStr("") else: ""
    if target.len > 0 and normalizeRoot(target) == normalizeRoot(primaryRoot):
      claimRoots.add(normalizeRoot(primaryRoot))
  let opaqueRoot = opaqueClaimRoot(args,
    if policy != nil: policy{"workspace"} else: nil, claimRoots, workspace,
    isolation)
  if opaqueRoot.len == 0:
    raise newException(ValueError, "[E_WRITE_OUTSIDE] " &
      "the declared cwd is outside this isolated conversation's workspace")
  if w == nil or w.kind != JObject: return @[opaqueRoot]
  if w{"root"}.getBool(false): return @[opaqueRoot]
  # `{"none": true}` — this call takes NO write lease. It is the honest
  # statement for a tool that mutates no filesystem path at all, and it exists
  # because the alternative is a lie with a cost: the opaque default claims the
  # conversation workspace, which such a tool never touches, so the lease
  # serializes unrelated conversations while guarding nothing real. `mcp`'s
  # mutating tools are the case that found this — they write store documents,
  # and the store already serializes its own writers (one process, serialized
  # handlers, `expectRev` CAS) so a filesystem lease would have been redundant
  # as well as misdirected.
  #
  # Deliberately spelled "none" and not "store": the key must say what the
  # GATE does (claim nothing), not where the tool's writes happen to land.
  # "store" read as "claim the store", which is exactly backwards.
  if w{"none"}.getBool(false): return @[]
  # Harness-state claims are absolute paths outside the conversation workspace
  # and are returned on their own: the fence below accepts them only because
  # the caller also passes harnessClaimBase as an accepted root, and only for
  # a call that actually declared them.
  let harness = harnessClaimsFor(schema, harnessRoot)
  if harness.len > 0: return harness
  # A declaration that NAMES harness paths but produced none (an escaped entry,
  # an unknown root) must not fall through to the workspace-root claim: the
  # call really writes harness state, and claiming the wrong tree would be
  # worse than claiming nothing, because it reads as protection. The warning
  # was already printed by harnessClaimsFor.
  if w{"harness"} != nil and w{"harness"}.kind == JArray and w{"harness"}.len > 0:
    return @[]
  result = @[]
  var claimed: seq[string] = @[]
  proc add(raw: string) =
    if raw.len == 0: return
    let c = globClaim(raw)
    if c.len > 0: claimed.add(c) else: claimed.add(workspace)
  let fields = w{"paths"}
  if fields != nil and fields.kind == JArray:
    for f in fields:
      let name = f.getStr("")
      if name.len == 0 or args == nil: continue
      let v = args{name}
      if v == nil: continue
      if v.kind == JString:
        add(v.getStr(""))
      elif v.kind == JArray:
        for it in v:
          if it.kind == JString: add(it.getStr(""))
  # A path-bound declaration that matched nothing is still a write somewhere
  # in the workspace: fall back to the root rather than guard nothing.
  if claimed.len == 0: claimed.add(opaqueRoot)
  return claimed

proc acquireWriteLease(ct: CoreTools, tool, callId: string,
                       paths: seq[string], timeoutMs: int,
                       primaryClaim = ""): bool =
  ## Ask the locks component for a write lease before dispatching. Returns
  ## true when the call may proceed.
  ##
  ## Fail-closed where it matters, fail-open where it does not (the proposal's
  ## rule): the locks component being ABSENT means no arbitration — a warning,
  ## like repomap absent, so a minimal boot is not broken by a capability that
  ## only matters with concurrent writers. The component being PRESENT but
  ## unreachable is a refusal: a lock table existed a moment ago and a write
  ## must not silently go unguarded.
  if ct.cat.toolIndex.getOrDefault("lock_acquire").len == 0:
    if not ct.lockState.warned:
      ct.lockState.warned = true
      echo "core: locks component absent — writes are unarbitrated"
    return true
  var arr = newJArray()
  for p in paths: arr.add(%p)
  var roots = newJArray()
  for r in workspaceRootsFor(ct): roots.add(%r)
  if primaryClaim.len > 0: roots.add(%primaryClaim)
  # A harness-state claim lives outside the conversation's working set, so the
  # fence would refuse it as [E_WRITE_OUTSIDE]. It is accepted here only
  # because the call DECLARED harness paths (harnessClaimsFor already proved
  # every one of them sits under $NIF_ROOT/var), and only for this call: the
  # accepted-root set is per-request, never a widening of the conversation's
  # workspace.
  if harnessClaimsFor(ct.cat.toolSchema(tool), ct.root).len > 0:
    let base = harnessClaimBase(ct.root)
    if base.len > 0: roots.add(%base)
  let sessionId = if ct.nested != nil: ct.nested.session else: ""
  var r: JsonNode
  try:
    r = dispatchSubjectCall(ct, "svc.locks.call", "lock_acquire", %*{
      "root": paths[0], "roots": roots, "paths": arr,
      "sessionId": sessionId, "tool": tool, "callId": callId,
      "ttlMs": max(timeoutMs + 60000, 600000)}, 10_000)
  except CatchableError as e:
    raise newException(ValueError,
      "[E_WRITE_BUSY] locks component unreachable: " & e.msg &
      " — refusing " & tool & " rather than writing unguarded")
  if r != nil and r{"ok"}.getBool(false):
    ct.lockState.leases[leaseIdFor(sessionId, callId)] = true
    return true
  raise newException(ValueError,
    if r != nil and r{"error"}.getStr("").len > 0: r{"error"}.getStr("E_WRITE_BUSY")
    else: "[E_WRITE_BUSY] " & tool & " refused by the locks component")

proc releaseWriteLease(ct: CoreTools, callId: string) =
  ## Best-effort release: the TTL is the backstop, so a failed release costs a
  ## window, never a wedge. Never raises into the tool result path.
  let sessionId = if ct.nested != nil: ct.nested.session else: ""
  let key = leaseIdFor(sessionId, callId)
  if not ct.lockState.leases.hasKey(key): return
  ct.lockState.leases.del(key)
  if ct.cat.toolIndex.getOrDefault("lock_release").len == 0: return
  try:
    discard dispatchSubjectCall(ct, "svc.locks.call", "lock_release",
                                %*{"leaseId": key}, 5_000)
  except CatchableError:
    discard

const hookPreflightTool* = "hooks_preflight"
  ## The hooks component's pre-tool policy oracle (issue #146). Core asks it
  ## once per dispatch; it never executes a hook itself.

proc hookGateTimeoutMs*(): int =
  ## Bounded budget that rides the caller's existing dispatch wait. A slow or
  ## hanging hook cannot extend a turn beyond it, and the ceiling matches the
  ## component's own per-hook clamp.
  var v = 2000
  try:
    v = parseInt(getEnv("NIF_HOOKS_GATE_TIMEOUT_MS", "2000"))
  except CatchableError:
    discard
  clamp(v, 200, 10_000)

type
  HookGateVerdict* = enum
    hgAllow, hgAsk, hgDeny

  HookGateDecision* = object
    verdict*: HookGateVerdict
    reason*: string
    hookId*: string
    policyError*: string
    strict*: bool

proc hookGateDecision*(ct: CoreTools, tool, component, effect: string,
                       args: JsonNode, callId: string): HookGateDecision =
  ## Ask the hooks component's preflight tool, once, for a verdict on a call
  ## that is about to run. The ABSENCE of the component is the normal,
  ## unchanged path: no probe, no timeout, no latency (asserted in t_hooks_veto).
  ##
  ## A policy is a property of a RUNNING component, like every other optional
  ## capability in this harness. If the component is killed, the policy is
  ## gone and dispatch returns to today's behavior — the same rule as "memory
  ## down costs the recall, never the turn". This is not a hole the model can
  ## use: `core.kill`/`core.remove`/`conversation_delete` go through this same
  ## gate (they are core tools, and `spawn/kill/remove` already require a
  ## human), so a policy that forbids removing it is enforced before the kill.
  ## An operator with a shell can always remove a policy file too; the gate
  ## protects against the AGENT's choices, not the operator's.
  result.verdict = hgAllow
  if tool == hookPreflightTool:
    return
  let gateSchema = ct.cat.toolSchema(hookPreflightTool)
  if gateSchema == nil:
    return
  result.strict = gateSchema{"x-harness"}{"strict"}.getBool(false)
  let session = if ct.nested != nil: ct.nested.session else: ""
  let turnId = if ct.activeTurn != nil: ct.activeTurn.id else: ""
  let caller = if ct.approval != nil: ct.approval.caller else: ""
  # The write paths are part of the hook's matching surface (the policy's
  # `paths` globs), resolved the SAME way the write-arbitration gate resolves
  # them so a policy and a lock cannot disagree about what a call touches.
  # Resolution is best-effort here: a path that cannot be resolved will be
  # refused by the write gate below anyway, and a policy that cannot see it
  # must not be the thing that decides.
  var writes: seq[string] = @[]
  let schema = ct.cat.toolSchema(tool)
  if schema != nil:
    let ws = if ct.nested != nil: ct.nested.workspace else: ""
    let iso = if ct.nested != nil: ct.nested.isolation else: ""
    try:
      writes = writePathsFor(schema, args, ws, ct.root,
                             workspaceRootsFor(ct), iso)
    except CatchableError:
      writes = @[]
  let req = %*{"tool": tool, "component": component, "effect": effect,
               "args": (if args == nil: newJObject() else: args),
               "writes": writes,
               "argsDigest": argsDigest(args),
               "sessionId": session, "caller": caller,
               "turnId": turnId, "callId": callId}
  var reply: JsonNode
  try:
    reply = ct.dispatchSubjectCall("svc.hooks.call", hookPreflightTool,
                                   req, hookGateTimeoutMs(), caller = "core")
  except CatchableError as e:
    # A gate that cannot answer is fail-OPEN unless it declared itself strict
    # (an operator who marked a hook strict is asking for the opposite default,
    # docs/research/OPENHANDS.md §3.5).
    if result.strict:
      result.verdict = hgDeny
      result.reason = "pre-tool hook unavailable: " & e.msg
    else:
      result.verdict = hgAllow
      result.policyError = "pre-tool hook unavailable: " & e.msg
    return
  if reply == nil:
    if result.strict:
      result.verdict = hgDeny
      result.reason = "pre-tool hook gave no answer"
    return
  let policyErr = reply{"policyError"}.getStr("")
  if policyErr.len > 0:
    result.policyError = policyErr
    # A policy that cannot be read must not silently become allow. The
    # component reports the error precisely so the GATE can decide the
    # posture; a strict gate refuses, an ordinary one stays out of the way.
    if result.strict:
      result.verdict = hgDeny
      result.reason = "hook policy error: " & policyErr
      return
  case reply{"verdict"}.getStr("allow")
  of "deny":
    result.verdict = hgDeny
    result.reason = reply{"reason"}.getStr("blocked by hook policy")
    result.hookId = reply{"hookId"}.getStr("")
  of "ask":
    result.verdict = hgAsk
    result.reason = reply{"reason"}.getStr("a hook requires human approval")
    result.hookId = reply{"hookId"}.getStr("")
  else:
    result.verdict = hgAllow
    result.reason = reply{"reason"}.getStr("")

var hookAskGrantKey = ""
  ## The call a hook-ask human verdict just approved, keyed by tool+args digest.
  ## It is consumed by the SAME dispatch's later approval check so a hook ask
  ## does not produce a second prompt. Module-level because CoreTools is copied
  ## by value and this is a per-call edge, not durable state.
  ##
  ## The window between setting and consuming is synchronous (no pump, no
  ## nested dispatch), so re-entrancy cannot corrupt it; a stale key is also
  ## cleared at the start of every dispatch.

proc hookGrantKey(tool: string, args: JsonNode): string =
  tool & "\0" & argsDigest(args)

proc consumeHookAskGrant*(tool: string, args: JsonNode): bool =
  ## True exactly once for the call the human already approved through a hook
  ## ask. The caller then skips its own prompt.
  let key = hookGrantKey(tool, args)
  if hookAskGrantKey.len > 0 and hookAskGrantKey == key:
    hookAskGrantKey = ""
    return true
  false

proc clearHookAskGrant*() =
  hookAskGrantKey = ""

proc advisoryFor(ct: CoreTools, comp, tool: string, schema: JsonNode,
                 callArgs: JsonNode): JsonNode

proc enforceHookGate*(ct: CoreTools, tool, component, effect: string,
                      args: JsonNode): string =
  ## Run the pre-tool hook gate for one dispatch and return a non-empty
  ## refusal message when the call must not run.
  ##
  ## Ordering is the design: hooks run FIRST (cheap, deterministic), the
  ## existing human gate stays LAST. A hook allow never bypasses
  ## x-harness.approval; a hook deny never reaches the human. When a hook asks
  ## and the human grants, the grant is remembered for THIS call so the
  ## approval gate below does not ask twice.
  let callId = newId()
  let decision = hookGateDecision(ct, tool, component, effect, args, callId)
  if decision.policyError.len > 0 and decision.verdict != hgDeny:
    echo "core: hook gate note for " & tool & ": " & decision.policyError
  case decision.verdict
  of hgDeny:
    let who = if decision.hookId.len > 0: " [" & decision.hookId & "]" else: ""
    echo "core: " & tool & " DENIED by hook" & who & ": " & decision.reason
    return "[E_HOOK_DENIED] " & decision.reason &
      " — blocked by pre-tool hook policy" &
      (if decision.hookId.len > 0: " (" & decision.hookId & ")" else: "") &
      "; this is a policy denial, not an approval decline. Choose another " &
      "approach or ask the user to change the policy."
  of hgAsk:
    # Route into the EXISTING approval transport (no second prompt mechanism).
    let reason = if decision.reason.len > 0:
                   decision.reason
                 else:
                   "a pre-tool hook requires human approval"
    if ct.approval == nil:
      echo "core: " & tool & " hook asks a human but no approval gate exists"
      return "[E_HOOK_DENIED] " & reason &
        " (no human is reachable to approve it)"
    let saved = ct.approval.hookNote
    ct.approval.hookNote = reason
    # The hook-ask IS the human prompt for this call (a grant is remembered
    # and the later x-harness.approval check consumes it), so the pre-approval
    # advisory read belongs here too — otherwise a hook-asked install would be
    # the one prompt without findings.
    let savedAdvisory = ct.approval.advisory
    if ct.approval.willConsultHuman(tool, args):
      ct.approval.advisory = advisoryFor(ct, component, tool,
                                         ct.cat.toolSchema(tool), args)
    else:
      ct.approval.advisory = nil
    var granted = false
    try:
      granted = ct.approval.ask(tool, args)
    finally:
      ct.approval.hookNote = saved
      ct.approval.advisory = savedAdvisory
    if not granted:
      return "[E_HOOK_ASK_DENIED] " & reason &
        " (a human did not approve it)"
    hookAskGrantKey = hookGrantKey(tool, args)
  of hgAllow:
    discard
  ""

const advisoryTimeoutMsDefault = 3000
  ## Bound on the pre-approval advisory read (NIF_ADVISORY_TIMEOUT_MS, clamped
  ## 200..10000). It rides the dispatch wait like the hook gate: a slow
  ## advisory tool costs a human a bounded pause, never a stalled turn.

proc advisoryTimeoutMs*(): int =
  var v = advisoryTimeoutMsDefault
  try:
    v = parseInt(getEnv("NIF_ADVISORY_TIMEOUT_MS", $advisoryTimeoutMsDefault))
  except CatchableError:
    discard
  clamp(v, 200, 10_000)

proc advisoryFor(ct: CoreTools, comp, tool: string, schema: JsonNode,
                 callArgs: JsonNode): JsonNode =
  ## The pre-approval advisory read (x-harness.advisory): the component's own
  ## hidden advisory tool answers, for THIS call's arguments, with
  ## {findings: [{kind, detail, line}]}. Best-effort by design — a missing
  ## tool, an unreachable component, a timeout or a malformed reply is
  ## silence (no advisory), never a refusal: an advisory cannot veto a call,
  ## it can only inform the human who is about to approve it.
  if schema == nil: return nil
  let advisoryTool = schema{"x-harness"}{"advisory"}.getStr("")
  if advisoryTool.len == 0: return nil
  if ct.cat.toolSchema(advisoryTool) == nil: return nil
  try:
    let reply = dispatchSubjectCall(ct, "svc." & comp & ".call",
                                    advisoryTool,
                                    %*{"tool": tool, "args": callArgs},
                                    advisoryTimeoutMs(), caller = "core")
    if reply != nil and reply{"findings"} != nil and
        reply{"findings"}.kind == JArray and reply{"findings"}.len > 0:
      return reply{"findings"}
  except CatchableError:
    discard
  nil

proc dispatchToolCall*(ct: CoreTools, tool: string, args: JsonNode,
                       defaultTimeoutMs: int = 120000,
                       deadlineMs: int = 0): JsonNode =
  clearHookAskGrant()
  if tool == "invoke":
    return invokeTool(ct, args, defaultTimeoutMs)
  ct.checkToolAllowlist(tool)

  # session_info / prompt_preview / context_status with no sessionId mean "my own
  # conversation": while a turn is live (ct.nested.session is set only
  # inside runTurn) the runner injects its own session id before the call
  # reaches the system, so the model's introspection always answers about
  # the conversation it is running in. Direct (non-session) callers have no
  # live nested session and get the tool's clear "needs sessionId" error
  # instead.
  if tool in ["session_info", "prompt_preview", "context_status"] and ct.nested != nil and
      ct.nested.session.len > 0 and args{"sessionId"}.getStr("").len == 0:
    args["sessionId"] = %ct.nested.session

  # Core tools: executed locally by the system harness; in a session runner
  # they are forwarded over the bus (svc.core.call) — one implementation.
  #
  # The hook gate runs for core's own tools too, before the local handler:
  # "every dispatch" means a hook can veto `spawn`/`kill`/`conversation_delete`
  # exactly like a component tool. (Runners do not execute locally; their call
  # reaches the system below, where the same gate applies.)
  # A hand-written list of core's LOCAL tools, and it has to be kept in step by
  # hand: `conversation_list` was registered in the catalog, had a handler, and
  # was still unreachable because it was missing HERE — the catalog said the
  # tool existed while dispatch routed it to svc.<component>.call and answered
  # "core has no tool". Two lists of the same fact is the bug; the handler's
  # own fallthrough (`core has no tool`) is what makes a missing entry look
  # like a missing tool.
  if tool in ["spawn", "catalog", "kill", "remove", "status", "discover",
              "session_info", "conversation_list", "activity_list",
              "prompt_preview", "context_status",
              "doctor", "ui", "admission_get", "sandbox_inherit",
              "conversation_delete", "toolset", "profile", "core_config",
              "session_branch"] and
      not ct.runner:
    let r = ct.handleCoreTool(tool, args)
    if r{"error"} != nil:
      raise newException(ValueError, r{"error"}.getStr("core tool error"))
    return r

  let comp = ct.cat.toolIndex.getOrDefault(tool)
  if comp.len == 0:
    raise newException(ValueError,
      "no component provides tool '" & tool & "' — is it registered?")

  let schema = ct.cat.toolSchema(tool)
  let callArgs = if args == nil: newJObject() else: args.copy()
  if ct.nested != nil:
    applyWorkspace(schema, callArgs, ct.nested.workspace)
  # Write arbitration (docs/research/WRITE-ARBITRATION.md): a tool that mutates
  # files takes a lease over them before it runs, so two conversations cannot
  # interleave writes to one path. Read-only tools declare nothing and pay
  # nothing; the lease is released on every exit below and its TTL is the
  # backstop for a runner that dies mid-call.
  let hasDeadline = deadlineMs > 0
  let deadline = if hasDeadline:
                   getMonoTime() + initDuration(milliseconds = deadlineMs)
                 else: MonoTime()
  if hasDeadline and getMonoTime() >= deadline:
    raise newException(IOError, "tool '" & tool & "' deadline expired")
  # Hook gate first (issue #146): a deterministic policy veto is cheap and
  # runs before the human gate, so a denial never reaches the human. An
  # "ask" verdict goes through the SAME approval transport below.
  if comp != "core":
    let schemaEffect = if schema == nil: "write"
                       else: schema{"x-harness"}{"effect"}.getStr("write")
    let refusal = ct.enforceHookGate(tool, comp, schemaEffect, callArgs)
    if refusal.len > 0:
      raise newException(ValueError, refusal)

  # approval gate: x-harness.approval == "always" needs a human (or NIF_AUTO_APPROVE)
  if schema != nil and schema{"x-harness"}{"approval"}.getStr("") == "always":
    # A hook "ask" ALREADY put this exact call to the human through this same
    # gate; asking again would show the same modal twice. The grant is keyed
    # to tool+args and consumed once.
    if consumeHookAskGrant(tool, callArgs):
      echo "core: " & tool & " already approved through a hook ask"
    else:
      # A denial already given this turn is final for this turn: refuse at once
      # rather than making the same call wait out another full approval timeout.
      # The message says "already denied in this turn" so a model (and a human
      # reading the transcript) can tell a fresh refusal from a cached one.
      let gateSession = if ct.nested != nil: ct.nested.session else: ""
      if approvalDeniedThisTurn(gateSession, tool):
        raise newException(ValueError, "approval denied for tool '" & tool &
          "' (already denied in this turn — ask the human, or continue without it)")
      # Pre-approval advisories (x-harness.advisory): when a human is about
      # to be asked, ask the component's own advisory tool what it found
      # about THIS call and ride the findings on the request. The gate is
      # unchanged — the findings inform the human, they do not decide.
      var savedAdvisory: JsonNode = nil
      if ct.approval != nil:
        savedAdvisory = ct.approval.advisory
        if ct.approval.willConsultHuman(tool, callArgs):
          ct.approval.advisory = advisoryFor(ct, comp, tool, schema, callArgs)
        else:
          ct.approval.advisory = nil
      var granted = false
      try:
        granted = ct.approval != nil and ct.approval.ask(tool, callArgs)
      finally:
        if ct.approval != nil:
          ct.approval.advisory = savedAdvisory
      if not granted:
        noteApprovalDenial(gateSession, tool)
        raise newException(ValueError, "approval denied for tool '" & tool & "'")
      if hasDeadline and getMonoTime() >= deadline:
        raise newException(IOError,
          "tool '" & tool & "' deadline expired while awaiting approval")

  # per-tool timeout from its schema (x-harness.timeoutMs): the tool's OWN
  # transport cap. A deadline-bounded caller keeps its bound (min of the
  # remaining budget and the cap) — the schema value never RAISES a caller's
  # explicit deadline; an unbounded caller (deadlineMs 0) gets the schema
  # value, defaulting only when the tool declares none. Long operations that
  # need more than the schema cap declare it in their schema (A614).
  var timeoutMs = defaultTimeoutMs
  if schema != nil:
    let toolCap = schema{"x-harness"}{"timeoutMs"}.getInt(0)
    if toolCap > 0:
      timeoutMs = if hasDeadline: min(timeoutMs, toolCap) else: toolCap
  if hasDeadline:
    timeoutMs = min(timeoutMs,
      (deadline - getMonoTime()).inMilliseconds.int)
    if timeoutMs <= 0:
      raise newException(IOError, "tool '" & tool & "' deadline expired")

  # Acquire only after approval and timeout resolution: waiting for a human
  # must not consume the lease lifetime or prevent unrelated writers.
  var primaryClaim = ""
  if ct.nested != nil and schema{"x-harness"}{"writes"}{"primary"}.getBool(false):
    # Refresh checkout facts via the existing graph cache, not caller context.
    discard workspaceRootsFor(ct)
    let shape = ct.nested.checkoutCached
    let cwdField = schema{"x-harness"}{"workspace"}{"cwdField"}.getStr("")
    let target = if cwdField.len > 0: callArgs{cwdField}.getStr("") else: ""
    if shape.kind == ckLinkedWorktree and shape.primaryRoot.len > 0 and
        target.len > 0 and normalizeRoot(target) == normalizeRoot(shape.primaryRoot):
      primaryClaim = normalizeRoot(shape.primaryRoot)
  let writePaths =
    if ct.nested != nil:
      # The workspace SET is passed so an opaque writer's claim can follow its
      # resolved cwd into a worktree (WORKTREES.md §4.4) instead of always
      # claiming the conversation primary.
      writePathsFor(schema, callArgs, ct.nested.workspace, ct.root,
                    workspaceRootsFor(ct),
                    if ct.nested != nil: ct.nested.isolation else: "",
                    primaryRoot = primaryClaim)
    else: @[]
  let lockCallId = if writePaths.len > 0: newId() else: ""
  if writePaths.len > 0:
    discard acquireWriteLease(ct, tool, lockCallId, writePaths, timeoutMs, primaryClaim)
  var writeCompleted = false
  var writeCancelled = false
  defer:
    # A TRANSPORT TIMEOUT is not proof the remote writer stopped (the callee
    # may still be running with nobody waiting), so its claim is kept until
    # expiry rather than allowing another write immediately.
    #
    # A TURN CANCEL is different evidence. The cancel side-channel is
    # cooperative and synchronous: publishing cancel.<component> makes the
    # callee abandon the work and answer (bash kills the command's process
    # group, then replies), and the dispatch below waits out that grace period
    # before it raises. So a cancel that reaches here has already stopped the
    # writer — and by construction nobody will ever report this call done.
    # Holding the claim anyway wedges the conversation's own retry for the
    # whole lifetime (transport timeout + 60s, minimum 10 minutes) and locks
    # other conversations out of a file that is no longer being written.
    # "Stopped, not wedged" is the contract; the locks component also clears a
    # stale same-session claim on acquire, which covers a runner that died
    # before reaching this point.
    if lockCallId.len > 0 and (writeCompleted or writeCancelled):
      releaseWriteLease(ct, lockCallId)

  # Cancel-aware tools (x-harness.sessionId): inject the live session id
  # as private context so the component can match cancel.<component>
  # messages (published by the runner when a turn is cancelled mid-dispatch)
  # against its in-flight work. Advisory only — unlike sessionContext it
  # carries no lease, admits non-session callers (cli scripting sees ""),
  # and does not fail closed without a live turn.
  if schema != nil and schema{"x-harness"}{"sessionId"}.getBool(false):
    callArgs["__session"] = %*{"session":
      (if ct.nested != nil: ct.nested.session else: "")}
    # Provenance for the child process (issue #101): the RESOLVED model,
    # provider and thinking effort of the live turn, so a command can report
    # what drove it or call back into the harness without a model-authored id.
    # Only session-dispatched calls get this (the same gate as the session id):
    # a direct `cli` call is not inside a turn and must not inherit an ambient
    # identity. Values are copied, not read later, because the turn's fields
    # are cleared when it ends.
    let prov = turnProvenance(ct)
    if prov.len > 0: callArgs["__session"]["provenance"] = prov

  # Workspace-declaring tools (x-harness.workspace) also learn the
  # conversation's workspace *set*: the primary plus its git worktrees and
  # same-origin sibling checkouts. Private context, injected after the model's
  # message exists — it never enters the request prefix, so worktree awareness
  # costs no cache miss (core/workspace.nim).
  injectWorkspaceContext(ct, schema, callArgs)
  # The sandbox policy takes the SAME path (stage B): one decision, injected
  # here and on the parallel wave path below, never readable from arguments.
  injectSandboxContext(ct, schema, callArgs)

  # Session-context tools (fabric, agent): inject the calling session plus a
  # lease for the nested-call proxy. Leases are KEYED (P2.5 B): each dispatch
  # registers its own lease with its own deadline and removes exactly that
  # key on exit — overlapping session-context dispatches (if a future policy
  # allows them) cannot clobber or prematurely restore one another.
  if schema != nil and schema{"x-harness"}{"sessionContext"}.getBool(false):
    if ct.nested == nil or ct.nested.session.len == 0:
      raise newException(ValueError,
        "tool '" & tool & "' needs a live session (no conversation turn is running)")
    let lease = newId()
    ct.nested.leases[lease] = NestedLease(
      deadline: getMonoTime() + initDuration(milliseconds = timeoutMs),
      hasDeadline: true)
    defer:
      ct.nested.leases.del(lease)
    # caller is private proxy context: the interactive component driving this
    # turn. Session-context components (agent) forward it to child runners so
    # approvals raised inside a subagent route to the original human's client.
    let turnCaller = if ct.approval != nil: ct.approval.caller else: ""
    callArgs["__session"] = %*{"session": ct.nested.session,
                                "lease": lease,
                                "remainingMs": timeoutMs,
                                "caller": turnCaller}
    # Depth guard at dispatch time (x-harness.noSpawn): delegation depth is
    # capped by NIF_AGENT_MAX_DEPTH (default 1 — subagents cannot spawn
    # subagents). The check MUST live here, not in the component's handler:
    # the handler blocks its component's pump for the child's whole turn, so
    # a request from that child would queue behind it and circular-wait
    # forever. The tool stays VISIBLE at the cap — each start rejects with
    # an errored result naming the limit and the caller's depth, so the
    # model learns why instead of finding a hidden tool.
    if schema{"x-harness"}{"noSpawn"}.getBool(false):
      let maxDepth = agentMaxDepth()
      let depth = lineageDepth(ct, ct.nested.session, maxDepth)
      if depth >= maxDepth:
        raise newException(ValueError,
          "subagent depth " & $depth & " exceeds NIF_AGENT_MAX_DEPTH=" &
          $maxDepth & " (subagents cannot spawn subagents)")
    return dispatchSubjectCall(ct, "svc." & comp & ".call", tool,
                               callArgs, timeoutMs)

  try:
    result = dispatchSubjectCall(ct, "svc." & comp & ".call", tool, callArgs, timeoutMs)
    writeCompleted = true
  except TurnCancelled:
    # The dispatch above published the cancel side-channel and waited out the
    # grace period for the callee to abandon the work: the writer has stopped,
    # so the claim can go now instead of pinning the workspace to its TTL for
    # a turn that is already over.
    writeCancelled = true
    raise
  except ComponentCallError:
    # A terminal error reply also acknowledges the handler finished. Keeping
    # this claim would make a failed edit block its own next attempt.
    writeCompleted = true
    raise

# ---------------------------------------------------------------------------
# Parallel dispatch — fan out a wave of tool calls over the bus
# ---------------------------------------------------------------------------
#
# x-harness.parallel (docs/WIRE.md) marks a tool safe to dispatch concurrently
# with other parallel-safe tools in the same assistant message. The runner
# fires the whole wave at once (distinct inbox reply subjects), then collects
# replies by round-robin polling — no threads, no asyncdispatch. This
# parallelizes calls to *different* components (read ∥ grep ∥ git_status);
# same-component calls still serialize in one process, but stateless logical
# components can run multiple NATS queue-group process replicas.

type
  ToolCallOutcome* = object
    ok*: bool
    value*: JsonNode   ## result payload when ok
    error*: string     ## human error text when not ok

proc isParallelSafeTool*(ct: CoreTools, tool: string): bool =
  ## True when the session runner may dispatch this tool concurrently with
  ## other parallel-safe tools in the same assistant message. Opt-in via
  ## x-harness.parallel; approval-gated, session-context, core and unknown
  ## tools are never parallel (they are the serial spine of a turn).
  let schema = ct.cat.toolSchema(tool)
  if schema == nil: return false
  let x = schema{"x-harness"}
  if x == nil or x.kind != JObject: return false
  if x{"approval"}.getStr("") == "always": return false
  if x{"sessionContext"}.getBool(false): return false
  # Writers must traverse the serial dispatch gate where claims are acquired.
  # The wave publisher does not own write leases. Unknown effects are writes.
  if ct.cat.toolIndex.getOrDefault("lock_acquire").len > 0 and
      x{"effect"}.getStr("write") != "read": return false
  x{"parallel"}.getBool(false)

proc dispatchToolCalls*(ct: CoreTools,
                        calls: openArray[tuple[tool: string, args: JsonNode]],
                        defaultTimeoutMs: int = 120000): seq[ToolCallOutcome] =
  ## Fan out N tool calls to their component processes concurrently (distinct
  ## inbox reply subjects, published in one pass, replies collected by
  ## round-robin polling). Results are returned in input order regardless of
  ## completion order, so the transcript keeps tool_calls / tool_result
  ## pairing intact for strict backends.
  ##
  ## Callers must only pass parallel-safe component tools (isParallelSafeTool);
  ## per-call errors are reported in the outcome, never raised — one slow or
  ## failing call must not fail the whole wave.
  result = newSeq[ToolCallOutcome](calls.len)
  type
    Pending = object
      sub: ptr natsSubscription
      tool: string
      timeoutMs: int
      deadline: float
      done: bool
      ok: bool
      value: JsonNode
      error: string
  var pending = newSeq[Pending](calls.len)
  # Resolve every target and fire every request before waiting on any reply,
  # so all components start working at once.
  for i, call in calls:
    try:
      ct.checkToolAllowlist(call.tool)
    except ValueError as e:
      pending[i] = Pending(done: true, tool: call.tool, error: e.msg)
      continue
    let comp = ct.cat.toolIndex.getOrDefault(call.tool)
    if comp.len == 0:
      pending[i] = Pending(done: true, tool: call.tool,
        error: "no component provides tool '" & call.tool &
               "' — is it registered?")
      continue
    let schema = ct.cat.toolSchema(call.tool)
    var timeoutMs = defaultTimeoutMs
    if schema != nil:
      timeoutMs = schema{"x-harness"}{"timeoutMs"}.getInt(timeoutMs)
    # Workspace resolution happens here exactly like the serial path:
    # parallel-safe tools (read, files, grep, git_*) resolve
    # relative paths against the conversation workspace, never the harness
    # root.
    let callArgs = if call.args == nil: newJObject() else: call.args.copy()
    if ct.nested != nil:
      applyWorkspace(schema, callArgs, ct.nested.workspace)
    # The hook gate is a serial preflight here too: parallel waves are a
    # scheduling optimization, not a policy bypass. A deny/ask must be
    # settled before the wave fires, because the whole point of a deny is
    # that the target never receives the call. Ask prompts are handled one
    # at a time by the same approval gate; the wave itself stays parallel.
    if comp.len > 0:
      clearHookAskGrant()
      let effect = if schema == nil: "write"
                   else: schema{"x-harness"}{"effect"}.getStr("write")
      let refusal = ct.enforceHookGate(call.tool, comp, effect, callArgs)
      if refusal.len > 0:
        pending[i] = Pending(done: true, tool: call.tool, error: refusal)
        continue
    # Session-scoped tools must see the live session id on this path too:
    # dispatchToolCall injects it, but parallel-safe waves bypass that
    # function — without this, read's seen-state (unchanged stubs, E_STALE,
    # the batching hint) silently never engages (read is parallel: true).
    if schema != nil and schema{"x-harness"}{"sessionId"}.getBool(false):
      callArgs{"__session"} = %*{"session":
        (if ct.nested != nil: ct.nested.session else: "")}
      let prov = turnProvenance(ct)
      if prov.len > 0: callArgs["__session"]["provenance"] = prov
    injectWorkspaceContext(ct, schema, callArgs)
    injectSandboxContext(ct, schema, callArgs)
    let env = callEnvelope(call.tool, callArgs)
    let data = env.encode()
    let inbox = "_INBOX." & newId()
    var sub: ptr natsSubscription
    let st = natsConnection_SubscribeSync(addr sub, ct.nc.conn, inbox.cstring)
    if not checkStatus(st):
      pending[i] = Pending(done: true, tool: call.tool,
        error: "subscribe inbox for '" & call.tool & "': " & getErrorString(st))
      continue
    pending[i] = Pending(sub: sub, tool: call.tool, timeoutMs: timeoutMs,
                         deadline: epochTime() + timeoutMs.float / 1000.0)
    let ps = natsConnection_PublishRequest(ct.nc.conn,
      ("svc." & comp & ".call").cstring, inbox.cstring, data.cstring,
      data.len.cint)
    if not checkStatus(ps):
      natsSubscription_Destroy(pending[i].sub)
      pending[i] = Pending(done: true, tool: call.tool,
        error: "publish request '" & call.tool & "': " & getErrorString(ps))
  # Make sure every request is on the wire before we start polling replies.
  let flush = natsConnection_FlushTimeout(ct.nc.conn,
    min(defaultTimeoutMs, 1000).int64)
  if not checkStatus(flush):
    discard  # polling still converges; flush is only a liveness hint
  defer:
    for i in 0 ..< calls.len:
      if pending[i].sub != nil:
        natsSubscription_Destroy(pending[i].sub)
  # Collect replies. Round-robin polling keeps core's service surface alive (a
  # component calling back into core mid-wave cannot deadlock) and streams LLM
  # tokens / steering while the wave is in flight.
  var departAt = epochTime() + componentDeparturePollMs.float / 1000.0
  # Per-call pid sets the wave could have reached, captured before collection
  # starts (see dispatchLost for why a set and not a boolean).
  var sentTo = newSeq[seq[int]](calls.len)
  for i in 0 ..< calls.len:
    let comp = ct.cat.toolIndex.getOrDefault(calls[i].tool)
    if comp.len > 0 and comp != "core": sentTo[i] = ct.livePids(comp)
  while true:
    var allDone = true
    let now = epochTime()
    for i in 0 ..< calls.len:
      if pending[i].done: continue
      allDone = false
      if now >= pending[i].deadline:
        pending[i].done = true
        let comp = ct.cat.toolIndex.getOrDefault(pending[i].tool)
        let subject = "svc." & comp & ".call"
        let timeoutError = "tool '" & pending[i].tool & "' timed out after " &
                           $pending[i].timeoutMs & "ms"
        let sessionId = if ct.activeTurn != nil: ct.activeTurn.session else: ""
        publishToolCancel(ct, subject, pending[i].tool, sessionId)
        let partial = waitPartialReply(ct, pending[i].sub,
                                       partialReplyGraceMs, "timed_out",
                                       timeoutError)
        if partial != nil:
          pending[i].value = partial
          pending[i].error = timeoutError
        else:
          pending[i].error = timeoutError
        continue
      var msg: ptr natsMsg
      let ns = natsSubscription_NextMsg(addr msg, pending[i].sub, streamPollMs(ct))
      if ns == NATS_OK:
        let resp = decode($natsMsg_GetData(msg))
        natsMsg_Destroy(msg)
        pending[i].done = true
        if resp.kind == ekError:
          pending[i].error = resp.error{"message"}.getStr("component error")
        else:
          pending[i].ok = true
          pending[i].value = resp.args
    if allDone: break
    # idle slot (same set as dispatchSubjectCall): keep core's own tools, the
    # catalog, the supervisor, the live LLM token stream, steering, advice and
    # nested-call surfaces serviced while we wait.
    pumpCoreWhileBusy(ct)
    ct.cat.pump()
    if ct.sup != nil:
      ct.sup.pump(ct.cat)
    if epochTime() >= departAt:
      departAt = epochTime() + componentDeparturePollMs.float / 1000.0
      # Same liveness contract as the single-call path, per pending call: a
      # wave fails only the calls whose own component died, so a surviving
      # component's work still completes (issue #116 acceptance 4).
      for i in 0 ..< calls.len:
        if pending[i].done: continue
        let comp = ct.cat.toolIndex.getOrDefault(pending[i].tool)
        let gone = departureCheck(ct, pending[i].tool,
                                  "svc." & comp & ".call", sentTo[i])
        if gone.len > 0:
          pending[i].done = true
          pending[i].error = gone
    pumpTokenStream(ct)
    pumpSteer(ct)
    pumpBusyCall(ct)
    pumpMap(ct)
    pumpDiag(ct)
    pumpMemory(ct)
    pumpAdvise(ct)
    pumpNested(ct)
    # Turn cancellation while this WAVE is in flight, same contract as the
    # single-call dispatchSubjectCall path: stop waiting on the remaining
    # calls (marking them cancelled, with a partial result when the callee
    # answers the cancel side-channel in time) instead of running the whole
    # wave out to its timeouts for a caller that is gone. The round loop
    # then sees cancelRequested at its next round boundary and ends the turn.
    if ct.steerStream != nil and ct.steerStream.cancelRequested and
        ct.activeTurn != nil and ct.activeTurn.session.len > 0 and
        epochTime() - ct.steerStream.cancelAt <= 30.0:
      let sessionId = ct.activeTurn.session
      for i in 0 ..< calls.len:
        if pending[i].done: continue
        let comp = ct.cat.toolIndex.getOrDefault(pending[i].tool)
        let subject = "svc." & comp & ".call"
        publishToolCancel(ct, subject, pending[i].tool, sessionId)
        let partial = waitPartialReply(ct, pending[i].sub,
                                       partialReplyGraceMs, "cancelled",
                                       "cancelled by request")
        if partial != nil:
          pending[i].value = partial
        pending[i].error = "cancelled by request"
        pending[i].done = true
      break
  for i in 0 ..< calls.len:
    result[i] = ToolCallOutcome(ok: pending[i].ok,
                                value: pending[i].value,
                                error: pending[i].error)
