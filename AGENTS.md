# AGENTS.md — Niffler

Niffler is a minimal, self-extending agent harness.
It replaces, not extends, the old Niffler codebase (now at `~/git/niffler-old`);
only its **Nim style guidelines** (in `~/git/niffler-old/CLAUDE.md`) apply here:
camelCase, `fmt("...")` as a proc call, no asyncdispatch, doc comments with `##`.

Design rationale: [docs/research/REBOOT.md](docs/research/REBOOT.md). The one
wire spec: [docs/WIRE.md](docs/WIRE.md). Why core is core:
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). Read these before changing
anything structural.

Localized docs (`README.zh.md`, `README.zh-TW.md`, `docs/MANUAL.zh.md`,
`docs/MANUAL.zh-TW.md`) are **AI autotranslations** of the English source and
carry a banner saying so. Change the English first, then refresh the
translations; section headings stay in English so cross-document anchors keep
working in every language.

## What this is (architecture invariants)

- Core speaks exactly one protocol: JSON envelopes over NATS. Core never imports
  component code; components never import core. The envelope codec
  (`sdk/envelope.nim`) is pure `std/json` runtime data — keep it that way so SDKs
  stay portable (~77 lines; the Go SDK mirrors the Nim one 1:1).
- Everything is a separate process component: `bash`, `builder`, `store`,
  `plugins`, `skills`, `fetch`, `edit`, `grep`, `git`, `lsp`, `processes`,
  `observe`, `logfile`, `models`, `provider`, `llm`, `mcp`, `jev` are peers.
  Adding a
  capability = write source → `builder.build`
  → `core.spawn`; `replicas: N` (1–16) is only for stateless or externally
  coordinated components and uses their existing NATS queue group. Removing
  one logical group = `core.kill` (temporary) or `core.remove` (also deletes
  the persisted record). The agent does this to itself,
  mid-conversation — that is the architecture's validation criterion.
- One conversation = one process: the system harness (`niffler.nim`) is the
  irreducible root; it ensures a **session runner** (`var/bin/session <id>`,
  `core/session.nim`) per conversation and forwards `session` tool calls to
  `svc.session.<id>.call` (clients keep calling `svc.core.call`). Runners are
  internal children (restart `never`), ephemeral, and resume from the store;
  killing one loses only the in-flight turn. **Turns never nest within a
  conversation** (its runner serves one turn at a time; a second turn is
  refused with `busy`), but **separate conversations run concurrently**: core
  never blocks on a runner — every session call, turn-starting included,
  rides a private forwarding inbox (`routeSessionCall`), so a long turn in
  one conversation cannot delay another's. The tty REPL
  (`core/tty.nim`) is an **admin shell**, not a conversation UI: status
  commands only (help/status/catalog/tools/sessions) — the LLM chat lives in
  the web UI and the niffler-tui plugin; scripting goes through the `cli`
  component.
- The default Nim SDK pump has **no callbacks and no threads**: handlers poll
  `natsSubscription_NextMsg` on the main thread, serialized, with normal GC.
  Never use `asyncdispatch`. Components that explicitly need internal
  concurrency may own threads; prefer `std/threads` + `std/locks` for
  long-lived/shared-state component workers, and `taskpools` for isolated
  input/output jobs. Keep the concurrency boundary component-local and make
  shared state explicit rather than adding `{.gcsafe.}` ceremony to every SDK
  handler. Stateless process replicas are the other same-component option; do
  not replicate single-writer or process-local mutable state (`store`, current
  `edit` undo state). Go tools serialize by default but may explicitly use the
  SDK's `ToolConcurrent` after a shared-state audit. Go dispatch is queued, not
  callback-blocking: a NATS callback only enqueues, the per-component delivery
  loop starts serialized handlers only when no concurrent handler runs, and a
  background/management tool must never be the serial lane's head-of-line
  blocker for hot reads — register audited read tools `ToolConcurrent`
  (`llm`, `provider` and `models` do).
  **The Nim pump has no threads, so a NIM HANDLER THAT BLOCKS MUST PUMP.**
  One process serves one component's `svc.<name>.call` queue group with a
  single loop; a handler that waits on its child shell (or an HTTP call, or a
  cross-component request) holds that loop, and every other session's call to
  the SAME component sits in the NATS queue until it returns. That is pure
  head-of-line blocking — not a lock: the write gate REFUSES with
  `[E_WRITE_BUSY]` instead of waiting, so a caller that merely hangs (no
  error, then it suddenly runs when the other session is cancelled) is
  waiting on the pump. Measured on the two-session probe: an `echo` sat
  2.86 s behind a `sleep 3` in `bash`.
  The seams, in order of preference:
  - **`sdk/procutil.runCmd`'s wait loop already pumps** — the SDK installs
    `procutil.onWait` in `run()` (keeps taps current and serves queued calls
    re-entrantly, bounded by `maxReentrantDepth`). So a handler that waits on
    a subprocess through `runCmd`/`runArgv` is safe by construction; do not
    hand-roll a `sleep`/`poll` wait loop instead. If you must write one, call
    `tick(comp)` in every slice (`components/processes` does).
  - **`comp.request` / `requestEnvelope` already pump** (they poll the reply
    inbox through `tick`). Never call `natsConnection_Request` directly from a
    handler — that is the blocking form and it holds the pump (SDK clients
    like `cli`/`console` may).
  - **`tick` serves events too, not just calls and taps**: a `comp.on`
    subscription handler (e.g. `ev.workspace.opened`, memory's
    `ev.session.>`) is served while a handler blocks, so an event no longer
    waits out another conversation's long handler. Only `ev.sys.drain` stays
    main-loop only (it is the shutdown barrier), and a `withExclusive`
    section defers events like calls (taps stay live — cancellation rides
    them). For a short bounded pause INSIDE a handler use
    `c.sleepPumping(ms)` instead of `sleep(ms)` — it ticks in ~25 ms slices
    (`processes.killEntry`, `lsp.dispose`, the lsp hover settle do).
  - **Re-entrancy is stacking, not parallelism.** A nested handler is another
    frame on the same thread, bounded by `maxReentrantDepth` (8); past it the
    call waits in the queue. That means **module-level mutable state is shared
    between an outer handler and a nested one** — a single-slot global that a
    wrapper publishes for its handler (`components/grep`'s `gCallGate`,
    `components/edit`'s outline budget, `skills`' `activeWorkspace`) must be
    save/restore (`defer`), and `c.sessionContext` is saved/restored by the
    SDK around every dispatch for exactly this reason. A per-call counter
    that is RESET at the handler's start is the subtle one: resetting it while
    an outer call is mid-flight corrupts the outer call. A **check-then-act**
    sequence over shared state (decide from a table, then persist through a
    bus call, which pumps) goes inside `withExclusive` — a nested handler then
    serves no queued call until it ends (`locks`' acquire/release; a nested
    acquire between the conflict check and the table update would grant the
    same path twice). `tests/t_sdk_pump` pins both seams.
  - **HTTP from a handler goes through `niffler/httpx`** (one `curl` request
    through `runArgv`'s pumped wait loop), never `std/httpclient`, which
    blocks the thread and holds the pump (`plugins`, `skills`, `observe`,
    `jev`, `von`). CPU-bound loops yield with `tick(comp)` between units of
    work (`repomap` per file/directory).
  - The other option is `replicas: N` in the manifest (stateless or externally
    coordinated components — `grep` runs 4). Do not replicate a component
    holding single-writer state (`store`, `locks`), and do not replicate one
    whose state is process-local and must stay coherent (`edit` undo).
  Periodic work that no request can carry goes through the SDKs' **idle seam**
  (`onIdle`, all three SDKs — docs/MANUAL.md "Idle work"): Nim runs it in the
  pump loop, serialized like a handler, TS on the promise chain, Go on a ticker
  goroutine under the serial handler lock. Reach for it instead of a thread
  whenever "every N seconds" is all you need — `components/processes` reaps its
  background children that way.
  **Two rules for the seam, both learned by breaking them:**
  - *Never block in it.* It runs on the pump thread, so a request/reply there
    (a store read, a `config_declare`) stalls every message the component owes
    for the whole timeout — and a component run standalone (which is how every
    contract test starts one) has nobody to answer. Keep it to short,
    best-effort work; if you need a timeout, make it ~1s, not the 5–10s
    default. Periodic state that must follow another component belongs on an
    **event subscription** (`ev.config.updated` in the settings surface), not
    on a poll.
  - *One handler per component (Nim).* A second `onIdle` **replaces** the
    first, silently. `lsp` already owned the seam for async diagnostics, so a
    settings refresh registered separately killed the pump — with the failure
    surfacing only as a downstream test timing out. Register once and fold the
    jobs together (or ask whether the work belongs on an event instead).
    In Go, register `OnIdle` **before** `Connect`: the SDK starts the idle loop
    inside `Connect`, so a handler added afterwards never runs at all.
  The Nim and Go SDKs also watch connection health: a bus unhealthy past
  `NIF_RECONNECT_GRACE_S` (default 180 s) triggers a **re-attach** (re-resolve
  the URL, redial, rebuild every subscription, re-publish `reg.publish`) instead
  of leaving the component alive but deaf. A component that defers its announce
  (the Go SDK's `DeferAnnounce`, e.g. `mcp-bridge`) must register
  `onReattached` / `OnReattached` to re-publish its own contract on the fresh
  connection; a Go client that must reconcile durable state after *any*
  recovered connection (a short reconnect included) registers `OnReconnected`.
  The TypeScript SDK does the same with a periodic `flush()` probe and the
  same `NIF_RECONNECT_GRACE_S`, and exposes `onReattached` for components that
  defer their own announce — all three SDKs now cover a bus outage.
- **An external runtime the harness must own gets a launcher component,
  enabled by a spawn record — never a manifest autostart.** `von` (the Python
  decision runtime behind `jev`) is the worked example: built by `make build`
  but absent from `manifest.yaml`, started as a kernel-cleaned child
  (`setpriv --pdeathsig`, the supervisor's own wrapper), adopting an instance
  already serving, reporting state through a status tool, and enabling via
  `core.spawn` (`make von-up`) so the supervisor's PDEATHSIG/restart/drain
  semantics apply unchanged. A stock harness must never pay for an optional
  runtime (`make install-jev` stays out of `make setup`). Built-but-unspawned
  binaries have precedent (`cli`, `console`).
- NATS is the only bus. The removed barrel store's embedded-KV pubsub was
  deliberately unused; nothing else carries messages either.
- **One root, one bus** (docs/research/BUS-OWNERSHIP.md). A component's call
  subject is a queue group named after the component, so ANY process that
  subscribes — from any root — takes a share of that harness's calls. A foreign
  `store` therefore answers some of them from another (usually empty) database,
  and the result is indistinguishable from data loss: `provider_get` returns a
  definitive not-found for a nickname that exists, favorites list nothing, a
  session cannot read its transcript — intermittently. Three guards, all
  load-bearing: a component never INVENTS a bus (no well-known-port fallback;
  the chain ends in an explicit failure) and refuses to stay on one whose core
  answers for a different root (`enforceBusRoot`, all three SDKs — it must run
  before the subscribe, since subscribing is what misroutes); core refuses a
  `reg.publish` whose announced `root` is not its own (interactive clients and
  root-less legacy registrations are exempt, the latter logged once so an
  unvouchable publisher stays visible); and core admits at most one `store` PID
  per bus — both shipped store engines call `RequireAdmission()`, so a second
  store is refused before it takes any call, even from the same root. Admission
  is cooperative, not authentication: retire binaries that never request it.
  Never add a well-known-port fallback to a component's connect path, and never
  let a test or dev root attach to a live harness's bus — `tests/helpers.nim`'s
  bus-wide `ev.sys.drain` is enough to take a whole harness down.
- Naming: components lowercase-hyphens (`logfile`), tools lowercase
  underscores. Tool names are globally unique — core rejects duplicates at
  registration. Prose here writes `component.tool` for readability
  (`builder.build`, `core.spawn`); the callable names are flat (`build`,
  `spawn`), and only the `invoke` gateway tolerates dotted spellings.
- **Language-agnostic core; support for language X is always a plugin or
  config.** General components (edit, grep, bash, git, ...) must not encode
  knowledge of specific languages — no hardcoded language lists, grammars,
  per-language heuristics, or `case language` branches in shared components.
  Language support is added as **data** (declarative registries: server
  commands, extension maps, patterns in config) or as a **plugin component**
  implementing a generic seam — e.g. the `lsp` component: any language
  server is one config entry; an exotic transport is a plugin that answers the
  same normalized contract. When a feature seems to need per-language code in
  a shared component, extract a registry or provider seam instead. The test:
  adding support for language X must require zero edits outside new config
  entries or a new plugin component.
- Schema extensions core honors: `x-harness.hidden` (tool invisible to the LLM,
  e.g. `chat`), `x-harness.onDemand` (kept out of a conversation's frozen
  direct toolset; reachable via `discover` + `invoke` — docs/MANUAL.md,
  "Progressive tool discovery"),
  `x-harness.hint` (the when-to-use sentence `discover`'s component registry
  shows for a tool instead of the first sentence of its description — the
  routing line a component contributes to the no-argument registry;
  docs/WIRE.md "x-harness schema extensions"),
  `x-harness.approval` (**enforced**: terminal y/N prompt; session-driven
  requests route to the caller's private UI approval subject with broadcast
  fallback; deny when no human is reachable — `NIF_AUTO_APPROVE=1` bypasses),
  `x-harness.timeoutMs` (see `components/builder/main.nim`),
  `x-harness.effect` (`"read"` | `"write"`, default write — how the fabric
  batch host schedules items: reads fill the concurrency cap together,
  writes run exclusively),
  `x-harness.writes` (`{"paths": [...]}` names the argument fields holding the
  files a tool will change; `{"root": true}` claims the whole conversation
  workspace for an opaque writer like bash/builder; declaring nothing
  also counts as opaque — the dispatch gate takes a `locks`-component lease
  over the claim before the call runs, so two conversations cannot interleave
  writes to one file; disjoint paths stay parallel. A conflict is a normal
  tool error naming the holder, `[E_WRITE_BUSY] …`, and the lease expires
  after a bounded lifetime if the runner dies. Session dispatch uses at least
  its transport timeout + 60s (minimum 10 minutes); acknowledged terminal
  replies and a turn cancel release (the cancel side-channel is synchronous —
  the writer has stopped), unknown transport outcomes retain the claim, and
  `lock_acquire` supersedes a stale claim of the calling conversation that
  overlaps the requested paths, so a stopped write never wedges its own retry.
  Read-effect tools and session-context orchestrators take no outer claim
  (nested tool calls acquire independently). Cooperative coordination only,
  not OS fencing. docs/research/WRITE-ARBITRATION.md),
  `x-harness.sessionId` (runner injects `__session.session` as private
  context so the component can match `cancel.<component>` messages against
  its in-flight call — bash kills the command's process group; docs/WIRE.md
  "Cancellation"), `x-harness.sessionContext` (fabric/agent: injects
  `__session` with the live session + a lease for the nested-call proxy),
  `x-harness.noSpawn` (subagents cannot spawn subagents, checked at dispatch
  time), `x-harness.workspace` (path-shaped arguments resolved against the
  conversation workspace), `x-harness.parallel` (`true` = safe to dispatch
  concurrently with other `parallel` tools in the same message), and
  `x-harness.runner` (`true` on a hidden tool = exempt from a subagent's
  frozen tool allowlist, for replaceable runner machinery — compaction,
  recall; docs/WIRE.md "x-harness schema extensions").
- **Before making an env var a setting, find its authoritative reader**
  (`rg -n 'NIF_X' core/ sdk/`). If core enforces it, a component-level config
  domain is a lie: `config_patch` would change the component's mirror while the
  rule keeps refusing — accepted and ignored, the worst shape of failure. This
  is how the `agent.delegation` slice failed (`maxDepth` lives in
  `core/dispatch.nim`, `wakes` in `core/conversation.nim`); six other owner
  domains passed the same check. Secrets, deployment paths, subscription sets
  and test seams stay in env by category. Detail:
  docs/research/CONFIG-CONTRACT.md "The rule that decides whether a variable
  may be a domain".
- **Rename a SYMBOL, never a string that looks like one.** `%*{"maxBytes": v}`
  makes a JSON key and an identifier textually identical, so a regex rename
  silently rewrites reply/document keys and the build cannot see it — it has
  happened twice (logfile's retained caps, observe's `byteCap`/`max`/
  `captureByteCap`), each time finding the JSON key, never the call site.
  Rename the definition and let the compiler list the call sites, or use an
  LSP rename (specified in docs/research/SEMANTIC-EDIT.md; verified that
  `nimtortoise` reports `renameProvider: true` and
  rewrites the definition *and* its call, leaving the string key alone). Both
  are symbol-aware; a textual substitution is not. `lsp` exposes the seven
  READ operations today — `findReferences` + a manual edit is the
  no-new-code workaround, and an approval-gated `rename` op
  (`workspace/applyEdit`) is the missing write half.
- Tool doc comments are the LLM's only window into a tool: all prose lines of
  the first comment block join into the schema description, `- param: text`
  lines become parameter docs. Write *when-to-use* guidance there — the LLM
  decides tool choice from that text alone.
- **A tool result's `images` array is the only way a component returns
  something the model *sees*** (docs/WIRE.md "Tool results"). A result's
  `text` string is the whole text channel; `images` is the pixel channel, and
  core — not the component — bounds whatever arrives: byte-sniffed MIME
  allowlist, 4 per result / 4 MB each / 4.5 MB per result, stored as
  attachment documents under the tool message, materialized through the same
  budget and projection rule as a human's dropped image. A refusal never
  fails the turn (the reason is appended to the tool's text). Core never
  re-encodes, so an oversized capture is the component's to shrink. Build the
  entry with the SDK helper (`resultImage`/`withImages`, Go
  `ResultImage`/`WithImages`) rather than a hand-rolled object.
- **Subagent settlement is push, not poll** (docs/WIRE.md "Settlement
  notices"): a background child that settles while its parent is idle
  **wakes** the parent — the agent component publishes a fire-and-forget
  `session {wake: true}` call, the runner folds the pending notices and runs
  one bounded turn. The budget is `NIF_AGENT_WAKES` (default 3) consecutive
  wake turns, derived from the stored wake-marked messages and reset by the
  human's next message; a decline persists nothing and the notice waits for
  the pull lane. A busy parent is injected instead, and a turn cannot close
  over a settlement (the would-stop drain folds it as one more step;
  `NIF_AGENT_NOTICE_HOLD=0` disables that hold).
- **Prompt-cache discipline** (borrowed from CodeWhale, see
  docs/research/CODEWHALE.md): a conversation's request prefix — the frozen
  system prompt (persisted in the conversation header,
  `core/conversation.nim:resolveSystemPrompt`) plus the frozen direct tool
  schemas (`<sessionId>:tools` store doc) — must stay byte-stable for the
  conversation's lifetime; history only grows (steer, advice, discover
  schemas and subagent settlement notices all enter as appended messages).
  Any new contributor to the
  session context must state its effect: **frozen prefix** or **append-only
  history**. Never splice a volatile fact (time, a file edit, a catalog
  change) into the head; append it as a user/tool-role message instead. Tool
  profiles resolve into the frozen direct set when a conversation starts.
  `invoke {sticky: true}` is the explicit exception: it appends one normalized
  schema to the persisted direct set, changing the request prefix once; the
  append is durable and never removes or rewrites earlier tools.
  Cache hits are surfaced per turn in `ev.session.<id>.context` status events
  (the nested `cache {prompt, read, hitRate}`, plus the header's
  `cachePrompt`/`cacheRead`/`cacheHitRate`); intentional prefix rebuilds are
  `reset:prune` (dead schema removal), `reset:compact` (checkpoint),
  `reset:trim` (lossy trim) and `reset:tools` (only when a sticky `invoke`
  actually grows the direct set). Model switches can also miss the provider
  cache and must not be presented as one of these rebuild reasons.
- **Subagent continuation is append-only by construction**
  (docs/WIRE.md "Subagent continuation"): `agent_run`/`agent_spawn
  {session}` send content only — no preamble, no system prompt, no model/
  thinking/tools/budgets (all frozen at the child's first turn) — so a
  continued child's cached prefix survives. Authorization is the durable
  lineage relation (`sessionmeta.parent` == caller) and every failure
  refuses explicitly (unknown / self / root / foreign / closed / store
  unreachable); `agent_run` refuses a mid-turn child with `code: "busy"`
  (checked AFTER authorization — the caller is always mid-turn during its
  own agent_run), `agent_spawn` queues. Each accepted turn advances
  `sessionmeta.activations`/`firstActivationAt`; background continuations
  stamp `continued`/`activation` on their `agentjob` record; `close: true`
  sets `sessionmeta.closed` after the turn (records survive; only further
  continuation refuses).
- **Fork is the one store-ownership exception** (docs/WIRE.md "Subagent
  fork"): `agent` writes `message` records when seeding a forked child — a
  one-time copy performed before the child's runner exists, so there is no
  concurrent writer for that session id and no lost-update window. The copy
  site states the exception in a comment. Everything else about the fork is
  append-only and derived: provenance (`sessionmeta.fork`), replayable
  completed turns even after an interrupted turn, no usage/summary/error/
  toolset carry-over.

## Commands

The Makefile is the front door:

```bash
make all              # build core + all components
make build            # core + components into var/bin
make install          # PATH entries: niffler, niffler-cli, niffler-console
                      # + the niffler-tui wrapper (asks; WITH_TUI=1 to force,
                      # NIF_BIN_DIR=~/bin to override the bin dir)
make uninstall        # remove those PATH entries again
make run              # build, then ./var/bin/niffler (interactive harness)
./var/bin/niffler     # the harness itself (admin shell) — UIs autostart it too
./var/bin/niffler --minimal  # boot only store + bash + llm + systemprompt; skip persisted extras
niffler-tui           # the client: autostarts core on demand; the last
                      # interactive client stops it
make test             # the full gate: the bus-contract suite (Nim/Go only)
make test-server      # the whole bus-contract suite: smoke + every
                      # `tests/t_*.nim` — each owns a private NATS server +
                      # temporary NIF_ROOT, so component targets can overlap a
                      # live harness — plus the Go unit tests
make gotest           # Go unit tests + vet (+ `-race` for sdk/go, mcp,
                      # mcp-bridge): sdk/go, components/{models,provider,llm,
                      # llm-openai,store-sqlite,store-tidb,nats,mcp,mcp-bridge}
                      # (also part of make test)
make recover          # stop everything, rebuild shipped binaries, wipe
                      # spawned-component records, restart (--recover)
make down             # stop stray harnesses/components + nats-server (e.g. a
                      # detached core holding the store's flock so a fresh
                      # store refuses to start — var/store.db.lock for sqlite
                      # (var/store.db.lock); also check
                      # var/logs/<name>.log — the supervisor writes child
                      # output there and shows its tail when a child dies)
make down-here        # the scoped variant: only this checkout's harness,
                      # components and spawned bus (bench worktrees and other
                      # clones survive; the global `down` stays for the
                      # stray-everything case)
make install-lsp      # idempotent installer for the lsp component's default
                      # language servers (failures non-fatal per language)
make install-jev      # install the Von runtime behind the jev advisor (opt-in,
                      # ~5.4 GB; deliberately NOT part of `make setup`)
make von-up           # enable the supervised Von launcher: a persisted
                      # core.spawn record (`make von-down` removes it again).
                      # jev's tools are advisory only; a missing backend is a
                      # normal failure and `von_status` reports readiness
                      # (docs/research/JEV-SPIKE.md)
make setup            # install prerequisites for the platform (Ubuntu/macOS)
make doctor           # check prerequisites, report what's missing
```

The nimble tasks are a subset, not a second front door — the Makefile builds
directly and compiles more than `nimble all` does:

```bash
nimble all            # build core plus most shipped components into var/bin,
                      # but NOT store-sqlite and store-tidb —
                      # lsp, repomap, processes, jev or von — use `make build`
                      # (or `make all`) for the complete set
nimble smoke          # legacy: the original end-to-end script (bash + store).
                      # Prefer `make test` — the full bus-contract suite.
```

- There is no test framework — `tests/` holds plain scripts (helpers.nim +
  one `t_*.nim` per component) that exit non-zero on failure. Run
  `make test` after bus/SDK changes.
- Binaries land in `var/bin/`; `var/` is gitignored runtime state (build cache,
  the store data file — `var/store.db` (barrel roots are refused at boot; use a
  roots — and `nats-url` of the last spawned bus).
- Lifecycle has no launcher script: any UI's first act is the SDK's
  `ensureHarness` — probe (env → `var/nats-url` → 127.0.0.1:4222) for a live
  core, else spawn `var/bin/niffler` detached with `NIF_AUTOSTART=1`.
  Interactive frontends register `client: true`; an autostarted core exits
  when the last one departs (idle 10s) or none arrives (boot grace 60s).
  Manually started cores never self-terminate. To debug a failed autostart,
  run `./var/bin/niffler` by hand and watch boot.

### Experimental side project: the desktop UI

`gokr/niffler-ui` is a Wails-hosted SPA client that lives in its own repository
and is **not part of this harness**: nothing here builds, installs or tests it,
`make install-ui` no longer exists, and its code is behind `niffler-tui` — treat
it as an experimental, currently unmaintained spin-off rather than an official
client. It still speaks the wire contract (a NATS client; Wails is hosting, not
architecture), so the plugin lifecycle can install it as a package like any
other: `cli install gokr/niffler-ui`.

## Releasing

Cut a release from a green `main` — no open PR that should ship, and the gate
run on the exact commit being tagged. The order below is the ritual; the
v0.2.0 cut (`docs: changelog 0.2.0 …, website + README point at the release`)
is the precedent for steps 2–6, and the 0.5.0 cut (harness `v0.5.0` published
beside client `v0.10.0`) for steps 7–8.

1. **Freeze and verify.** `make build && make test` (plus `make doctor` for the
   prerequisite report) on the commit to tag; for SDK, bus or
   conversation-loop changes also run a live harness by hand. Merge or hold the
   nightly docs/website PRs — the bots keep filing them, and a release must not
   be cut from a half-merged window.
2. **Bump the package version.** `niffler.nimble`'s `version =` is the only
   version field the release moves; component and bus registrations carry
   independent `0.x` versions and stay put.
3. **Cut the changelog.** Rename `## [Unreleased]` to `## [X.Y.Z] — YYYY-MM-DD`
   and put a short headline summary of the release above the accumulated detail
   (the v0.2.0/v0.3.0 cuts open with a paragraph or two the announcement can
   quote), then re-add an empty `## [Unreleased]` on top. Nothing in the
   section may describe unshipped behavior.
4. **Move the release pointers.** `README.md` ("The current release is …"),
   `README.zh.md`, `README.zh-TW.md` and the website's release line
   (`website/index.html`'s `release-line`, published at
   `niffler.flatout.works`) all still name the previous release.
5. **Refresh the translations last.** English first, then the localized
   READMEs/manuals and the website locales — they are AI autotranslations of
   the English source, so cutting them ahead of it just bakes in staleness.
   Section headings stay in English so anchors keep working in every language.
6. **Tag and publish.** An annotated tag whose message is the release summary
   (the v0.2.0 tag body is the model), then a GitHub release from that tag.
   The tag *is* the release; `make release` only picks release *build flags*
   for local benchmarking and is not part of this step.
7. **Release the plugins that ship fixed code, and the client in the same
   window.** Plugins install at a repo's latest GitHub *release*, so a merged
   fix reaches users only once its repo is released. `gokr/niffler-tui` is the
   one that matters most: it is the client people actually launch, so a harness
   release without it ships half a product. Its number is independent of the
   harness's (0.5.0 shipped beside client 0.10.0) — "synced" means one window
   and cross-referencing notes, not a shared number. The client repo has no
   `AGENTS.md` of its own, so this ritual is the only place it is written down.

   a. **Find the baseline from `git describe --tags --abbrev=0`, never
      `git tag --sort=-creatordate`.** Marker tags (`pre-rebase-1895339`)
      sort first and are not releases; `git describe` ignores non-ancestors
      and names the last real one. Then compare the manifest against it:
      `niffler.json`'s `version` vs that tag. Untagged bumps accumulate
      silently — `0.8.0`, `0.9.0` and `0.9.1` were each bumped with no tag, so
      the newest *installable* client stayed `v0.7.0`. Cut the accumulated
      versions as ONE release (0.10.0) and say so in the notes; do not tag the
      skipped numbers retroactively.
   b. **Audit the client changelog before renaming it.** `git log --no-merges
      --format=%s <lasttag>..HEAD` against the `[Unreleased]` bullets: a
      feature commit with no line is the normal failure mode (the client
      section was missing three features and three fixes; the harness section
      five entries). A prose *mention* is not an entry — grep the shipped
      surface names (`/config`, `/tasks`, `fleet_task_*`, `NIF_*`) rather than
      trusting the section to be complete.
   c. **Write the standalone notes first**, `RELEASE-NOTES-vX.Y.Z.md`, and
      commit the file *in* the release commit so it is reachable from the tag:
      executive summary, a section per subsystem, Upgrading, Migration notes,
      Known limitations, and the paired version named up front. The client
      keeps only `CHANGELOG.md`; the notes live in the harness repo.
   d. **Commit everything before tagging.** `git status --porcelain` empty in
      the client repo, `make build && make test` green there: the notes
      describe the tag's contents, so an uncommitted tree turns them into a
      claim about nothing.
   e. **Order harness → client, minutes apart.** The harness release defines
      what the client can claim; cutting the client second lets its notes name
      an already-published harness version.
   f. **Annotated tag with the announcement as its body, then a GitHub release
      from it**, matching the precedent bodies (`v0.2.0` here, `v0.7.0`/`v0.10.0`
      for the client), and confirm each shows as **Latest**.

   Writing outside the conversation's workspace is fenced (`E_WRITE_OUTSIDE`),
   so a client release driven from a harness conversation needs the root
   granted first: `session {roots: {add: ["/path/to/niffler-tui"]}}` — the
   0.5.0 feature, and the reason it exists. The experimental desktop UI
   (`gokr/niffler-ui`) is not released with the harness.
8. **Verify the pair.** `git ls-remote --tags origin | grep <tag>` shows both
   the tag object and its peeled commit; `origin/main` equals local `HEAD` in
   both repos; `gh release list` shows both as Latest. Then check the notes'
   "Full changelog" pointer: renaming `[Unreleased]` → `[X.Y.Z]` makes a
   previously correct pointer stale, so it must be repointed in the release
   commit.

## Environment and gotchas

- **Nim packages come from nimble.** `niffler.nimble` requires `yaml`,
  `htmlparser` and `checksums` from nimble, plus `gokr/natsnim` and
  `gokr/natsnim` (GitHub URL). Run `make setup`
  to install native prerequisites and Nim packages before building;
  `make build` does not install them. `config.nims` scans `~/.nimble/pkgs2` so plain
  `nim c` invocations (builder, smoke test) resolve them without nimble.paths.
- **`.env` (gitignored) holds a real API key** (`NIF_OPENAI_API_KEY`, NIF_OPENAI_*
  pointed at DeepSeek). Components load it via `sdk/dotenv.nim`; existing shell
  env wins. Never commit it. Full env var reference: docs/MANUAL.md.
- **The clone is the home of an instance.** `NIF_NATS_URL` in the process
  environment → attach to exactly that bus (can be remote; tests/bench set
  it). Declared in `.env` (or the well-known default `4222`) → this is the
  harness's **home bus**: claimed when free, attached to only when the
  answering core serves *our root* (the catalog carries `root` + `gitHash`;
  `ensureHarness` in both SDKs checks the same), yielded loudly to a
  foreign core or a bare nats-server (isolated random bus instead; own
  leftover nats are reclaimed via `var/nats-pid`). `NIF_NATS_SPAWN=1` (dev
  clones) → always an isolated core-owned bus on a random port, never 4222.
  Core is started without PDEATHSIG (UI-detached autostart lifecycle);
  every spawned child (components, nats) carries it — `setpriv
  --pdeathsig TERM` supervisor-side, `PR_SET_PDEATHSIG` in both SDKs and
  the nats component — so nothing survives its harness, even on SIGKILL.
  Core writes `var/nats-url`; standalone clients (`cli`, `console`)
  resolve it against their binary's clone, never the cwd.
- The `store` component is single-writer: exactly one process owns its
  database (sqlite, **default**: `var/store.db` + flock; tidb:
  `NIF_STORE_TIDB_DSN` cluster — no flock, the DSN is shared network state and
  row locks arbitrate; selected with `NIF_STORE_BACKEND=sqlite|tidb` — see
  docs/research/STORE_V2.md and docs/research/COMPACTION.md §2). Never run two
  file-backed stores against the same file. Independently of the file lock, core
  admits one `store` PID per bus (`reg.admit`); a second store on the same bus —
  even from another root, and even sharing a TiDB DSN — is refused before it
  subscribes. The Nim/bitbarrel engine and
  `niffler-store-migrate` were removed in 0.4.0: a harness with history in
  `var/barrel-db` refuses to boot rather than open an empty SQLite database over
  it (move it with a 0.3.x checkout).
- `list` is a page, not a complete view: capped at 1000 items, with
  `hasMore` + an `nextAfter` cursor (`after` to continue). Core's full-kind
  reads use `storeListAll` (core/dispatch.nim) / `storeListAll`
  (sdk/niffler) because a single capped list silently truncated long
  transcripts on resume.
- **Reading a conversation (session transcript) from the store**: the store
  keeps full history even though in-memory context gets trimmed. While the
  harness that owns the database is on the bus:
  `./var/bin/cli call list '{"kind":"conversation"}'` enumerates sessions
  (id, title, model, createdAt), then
  `./var/bin/cli call list '{"kind":"message","idPrefix":"<convId>:","limit":1000}'`
  returns the transcript in order (page with `after: <nextAfter>` for
  conversations longer than 1000 messages) and
  `./var/bin/cli call get '{"kind":"conversation","id":"<convId>"}'` the
  header. Mind which store answers: the bus may host a different harness
  (test or debug NIF_ROOT) — `readlink /proc/$(pgrep -f 'bin/store' | head -1)/cwd`
  shows which root the serving store owns. Offline (no harness), values are
  plain JSON inside `var/store.db` (sqlite is just SQLite — `sqlite3
  var/store.db 'select kind, count(*) from docs group by kind'`) or inside
  `var/store.db` is just SQLite, so carving works in a pinch; the cli
  path is the supported way.
- `llm` is Go (`sdk/go`); the builder gives agent-written Go components a
  `go.mod` with a `replace niffler.dev/sdk => <root>/sdk/go` automatically.
  It streams live tokens as `ev.llm.token` deltas; core re-emits them as
  `ev.session.<id>.token` for the active turn. `components/llm-openai` is the
  minimal non-streaming example adapter.
- TypeScript components (`sdk/ts`, npm package `niffler-sdk`) build with
  `builder.build {lang: "ts", ...}`: npm install (registry access needed)
  + tsc, producing a node wrapper binary; the builder wires the SDK via a
  `file:` dependency in the generated package.json. Handlers may be async;
  the SDK serializes them through a promise chain (the Nim single-thread
  model).
- `--minimal` is a boot profile, not a lockdown: it starts only `store`,
  `bash`, `llm`, and `systemprompt` (without it a conversation would degrade
  to core's baked-in fallback prompt; compaction stays out — the runner's
  deterministic prune/stub/trim rungs need no component), does not restore
  persisted spawned components (records
  remain), and uses `NIF_OPENAI_*` without `models`/`provider`. Session runners
  still start on demand; a normal boot restores the full shape.
- Harness in service mode (for the UI, no tty):
  `NIF_NATS_URL=... NIF_OPENAI_API_KEY=... ./var/bin/niffler < /dev/null`
- Session turns run in **session runner processes** (`var/bin/session <id>`),
  spawned on demand by the system and present in the catalog as
  `session-<id>` (0 tools). Missing `var/bin/session` → session calls fail
  with "session runner binary missing — run `make build`". Runners resume
  conversations from the store, so they are disposable; a runner whose
  conversation id came from a killed runner is recreated automatically.
- **Wails packages build with `wails build`, never `go build`.** A Wails
  client package is built through its package recipe; a plain `go build`
  overwrites the binary with a stub that prints "Wails applications will not
  build without the correct build tags." `go vet` is fine; only `wails build
  -tags webkit2_41` (Linux) produces the real app. (The experimental desktop
  UI, `gokr/niffler-ui`, is the one Wails package this project knows of; it is
  not part of the release.)
- **Go SDK is `package sdk`.** `import sdk "niffler.dev/sdk"` → identifier
  `sdk` (`sdk.New`, `sdk.Component`). That's the alias the builder/LLM
  naturally writes; don't write `niffler.New` — Go will say
  "imported as niffler.dev/sdk and not used" / "undefined: sdk".

## Debugging the bus — prove the stack without the LLM

The fastest diagnosis is a one-shot bus probe: call `svc.core.call` exactly
as the UI's `Chat.svelte` does, straight over NATS. Tests written as
one-time `nim c -r` scripts in `tests/`; they share `sdk`'s envelope and
run in the same cwd, so `--path:sdk` resolves imports.

Probe a session turn (uses core's own session service; no UI involved):

```nim
import std/[json, os, times]
import natsnim
import niffler/sdk
let nc = connect(getEnv("NIF_NATS_URL", "nats://127.0.0.1:4222"))
let data = callEnvelope("session",
  %*{"sessionId": "probe-" & $int(epochTime()), "content": "Ping"}).encode()
var msg: ptr natsMsg
let st = natsConnection_Request(addr msg, nc.conn, "svc.core.call",
                                data.cstring, data.len.cint, 120_000)
doAssert checkStatus(st)
let r = decode($natsMsg_GetData(msg))
echo (if r.kind == ekResult: "OK " & $r.args else: "FAIL " & $r.error)
```

Build & run, no leftover files:

```bash
nim c --hints:off --path:sdk -o:/tmp/probe tests/probe.nim
NIF_NATS_URL=nats://127.0.0.1:4222 /tmp/probe; rm -f tests/probe.nim /tmp/probe
```

- `make test` is the scripted end-to-end suite (spawns its own NATS per
  test). Prefer it for repeat checks; one-off probes for something
  specific (was this tool registered? does spawn work? LLM roundtrip?).
- To inspect what core actually advertises to the LLM (catches bad schemas):
  call `catalog {op: list}` and check each tool's `schema.type` is `"object"`.
- `./var/bin/console` (not in the manifest) — subscribes `>` and renders
  every envelope readably; run it in a second terminal to follow any
  harness activity live. Better than `nats sub '>'` (decoded envelopes).
- `./var/bin/cli` (not in the manifest) — drive the harness from a script:
  `catalog` / `wait <comp>` / `call <tool> '<json>'` / `install <repo>[@<ref>]`,
  each exiting 0 on success. Its catalog seeds from core (`catalog {op:
  components}`) so it works against an already-running harness. This is
  the preferred way to CI a plugin repo: boot the harness, `cli install`,
  `cli call` the tools, assert on output.
- Never wrap a single HttpClient across multiple GitHub (or any) API calls:
  a stale pooled connection (server closed it, e.g. after a 404) hangs the
  next read forever — fresh client per call (see plugins' resolveTag).
- An interactive client registers on the bus with 0 tools — grep core's stdout
  for `catalog: tui-` to prove `niffler-tui`'s bridge connected (the
  experimental desktop UI would show up as `catalog: ui v`).
- Killing all component processes leaves the NATS server orphaned; either
  use the harness's own spawn (`./var/bin/niffler` spawns nats if `NIF_NATS_URL`
  unset) or `pkill -f nats-server; pkill -f niffler/var/bin` before a cold start.

## Working in this repo

- Prefer dogfooding: to try a new tool, build it as a component through the
  harness's own `builder` + `core.spawn` before hard-wiring anything into core.
- **Component ecosystem**: third-party packages are GitHub repos with a
  `niffler.json` manifest + the `niffler-component` topic. The shipped
  `plugins` component installs them (`plugin_search`/`install`/`update`/
  `remove`) — clone into `var/plugins/<pkg>@<ref>/`, always build from
  source via `builder.build`, then `core.spawn` service components. Manifest
  entries with `"interactive": true` are built into `var/bin` but not spawned;
  the user starts those terminal clients manually.
  Sample package: `gokr/niffler-weather`. Install records: store kind
  `plugin`. Never loop over a possibly-missing JSON key in component code —
  `{}` returns nil and iterating nil SIGSEGVs (json.nim items iterator).
- Verification = `make build && make test` (bus-contract suite, see
  docs/MANUAL.md#testing), plus a live harness run for
  conversation-loop changes. Repository build writes are serialized by
  `scripts/with-build-lock.sh` (flock on `.niffler-build.lock`; exclusive
  for builds/clean, shared for test runs); `make build` holds one lock
  across the whole generation. Remove build artifacts with `make clean`,
  never a bare `rm -rf var`.
- **Trust a green test run — don't re-run to see "more" output.** Individual
  `make test-<component>` targets print each check as `OK: …` and end with
  `<NAME> TEST PASSED`, and the exit code reflects the whole suite.
  `make test-server` pools the suite (`scripts/run-tests.sh`): it prints one
  `ok <time> <name> — <NAME> TEST PASSED` line per test and ends with
  `run-tests: N passed in …s`, keeping each test's full output in
  `var/test-logs/<name>.log` (and dumping the tail of any failure
  immediately). If that summary prints and the command exits 0, capture the
  tail once and move on; re-running the same green suite only to see more of
  the output is wasted work. Rerun *only* when there is a failure to diagnose
  or you changed code since the last run.
- **A failed/partial run is the only case that needs investigation**: when
  the suite breaks, re-run the *narrowest* target that reproduces it
  (`make test-core`, `make test-bash`, …) with output captured, and fix
  before re-running broadly.
- Milestone status and open quests live in `docs/PLAN.md` — update it when you
  complete one.
