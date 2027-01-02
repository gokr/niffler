# Changelog

All notable changes to Niffler are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
aims for [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- **Advisory checks on skills and MCP installs.** A poisoned `SKILL.md` or a
  slopsquatted MCP package now produces informational findings, never a
  refusal: `ok` and the tool's outcome stay unchanged, and clean input carries
  no `warnings` field. `skill_load`, `skill_resource` and `skill_install`
  report a `warnings` array (`{kind, detail, line}`) and lead the result's
  `text` projection with a summary line for four classes —
  `invisible-unicode` (zero-width, bidi overrides, tag characters, variation
  selectors, stray C0 controls), `shell-bootstrap` (fetched payload piped into
  `sh`/`bash`/`python`, `eval $(curl …)`), `credential-path` (`~/.ssh`,
  `~/.aws`, …) and `hook-config` (`.claude/settings.json`, `.cursorrules`).
  `skill_list` and `skill_audit` carry the same warnings per entry, and
  `skill_install` now records the cloned `commit` SHA. `mcp_add`/`mcp_edit`
  inspect the probed contract's tool and prompt descriptions with the same
  vocabulary and, for an `npx`/`uvx` spec, look the package up in its registry
  before the probe (`package-not-found`, `package-new` under
  `packageMinAgeDays`, `package-stub`, `package-install-scripts`), silent on
  any failure; a failed probe prepends the advisory line to `error`. The
  lookup is configured in the new `mcp.packages` domain (`packageCheck`,
  `packageMinAgeDays`, `packageCheckTimeoutMs`) and points at test/proxy
  registries via `NIF_MCP_NPM_REGISTRY` / `NIF_MCP_PYPI_REGISTRY`. The
  MCP bridge also strips invisible characters from every advertised tool and
  prompt description so the catalog a human reads and the tokens the model
  reads cannot disagree. Wire format, manuals and localized manuals document
  the convention.

- **Pre-approval advisories (`x-harness.advisory`).** Findings from the
  advisory read used to arrive in the transcript only after the approval
  verdict they were meant to inform. A gated tool can now name a hidden
  advisory tool on its own component (`x-harness.advisory`); before putting
  the call to a human, core asks it over `svc.<comp>.call` with `{tool, args}`,
  bounded by `NIF_ADVISORY_TIMEOUT_MS` (default 3000, clamped 200..10000), and
  rides the reply's `findings` on the approval request as `advisories:
  [{kind, detail, line}]`. `skill_install` (`skill_advisories`) and
  `mcp_add`/`mcp_edit` (`mcp_advisories`) are wired; the tty prompt prints
  `! hook:` and `! advisory:` lines, and the client renders a capped advisory
  block. Absent tool, timeout or malformed reply is silence, never a refusal;
  the read is skipped when the call will not reach a human (auto-approved
  conversation, task policy, `NIF_AUTO_APPROVE`). A hook `ask` prompt uses the
  same path, so the hook reason and the advisory findings both appear on the
  request.
- **The store has a batched write: `put_many`.** One call writes a batch of
  documents of one kind in a single transaction — all or nothing, `put`'s
  `expectRev` semantics per entry, reply `{ok, written, revs}` — and both
  engines (sqlite, tidb) implement it. It is hidden and engine-internal (a
  session caller is refused harness-managed kinds like for `put`), and it is
  what makes a conversation fork cheap: `agent`'s `forkHistory` now copies
  the transcript in batches of up to 256 messages / 3 MB instead of one store
  round trip per message, so a fork of a 3500-message conversation went from
  ~90 s to a couple of seconds. `agent_fork` also declares
  `x-harness.timeoutMs: 300000` (it is a bulk copy, not a 10 s control call).
- **`store-sqlite`'s per-put vector-index lookup uses the primary key.** The
  rowid lookup for the derived embedding index omitted `instance_id` from its
  WHERE clause and so was a full scan of the covering index on every write —
  ~20 ms per document on a 1.5 GB store (a 256-doc `put_many` took 5.5 s
  instead of 50 ms). It now matches `indexDoc`'s instance-scoped lookup.
- **`session_branch` — rewind a conversation to a completed turn** (issue #67).
  From a source conversation and a turn boundary, create a NEW root
  conversation whose history is the replay-valid prefix up to that turn: a
  copy of already-persisted records, no model call, no token spend. It is the
  conversation half of turn recovery (the workspace half is #39), and it
  completes the "rewind" pair with the existing forks: `from` is a 1-based
  completed-turn ordinal or a message id that ends a completed turn, omitted
  for the newest one; a boundary inside the in-flight or unbalanced turn is
  refused with code `branch-boundary-invalid` (never clamped), and a source
  with no completed turn fails closed (`no-completed-turn`). The cut is the
  fork cut — one implementation, `sdk/niffler/forkcut`, now shared with
  `agent_spawn {fork}` and `agent_fork`, so a branch and a fork can never
  disagree about where a history may be copied safely. The derived
  conversation is a first-class root (listed, resumable, turn-serving,
  branchable again), carries durable provenance in `sessionmeta.origin`
  (`reason: "branch"`) and `sessionmeta.branch` (both reported by
  `session_info` and in its `descendants` readback), and is born cold: its own
  frozen prompt and toolset resolve on the first call, while the source's
  `<sessionId>:tools` snapshot and compaction checkpoints are not copied.
  Refusals now carry their named code onto the wire envelope (a core tool's
  `code` is no longer flattened into `boom`), so clients can route on
  `branch-boundary-invalid` instead of parsing prose. Tested in
  `tests/t_branch.nim`.
- **Hooks can now steer a call, not just observe one** (issue #146). The
  `hooks` component gained a `preToolUse` policy file (`NIF_HOOKS_POLICY`)
  whose declarative entries `deny`, `ask` or `allow` a tool call **before it
  runs**, closing the gap the observe-only design deliberately left: until now
  the only declarative interventions were the frozen `x-harness.approval`
  flag and the user watching, so an operator could not say *"never run `rm
  -rf` here"* or *"ask before editing `vendor/`"*. Core's dispatch gate asks
  the component once per dispatch, before the human approval gate, and folds
  the verdicts `deny > ask > allow`. Execution stays in the component (plain
  process, payload on stdin, the existing hook contract); core imports no
  component code and never runs a hook. `deny` returns
  `[E_HOOK_DENIED] <reason>`, marked as a *policy* denial rather than an
  approval decline, and the target component never sees the call; `ask` reuses
  the existing approval transport (directed request, broadcast fallback,
  timeout, deny-when-no-human-is-reachable) with the hook's reason attached, so
  a hook ask never becomes a second prompt; `allow` grants nothing — a tool
  declaring `x-harness.approval: "always"` still asks, and
  `NIF_AUTO_APPROVE=1` skips the prompt but not a `deny`. A `strict` hook that
  times out, exits non-zero or emits a malformed verdict fails **closed**; the
  same hook without `strict` fails **open** with the warning on the audit
  event. Hook effects are append-only history (`ev.hook.execution`) and never
  a `reset:*` prefix rebuild. With no policy configured the preflight tool is
  not registered at all, so the gate finds nothing and the dispatch path is
  byte-for-byte the old one — no probe, no timeout. Two boundaries are stated
  rather than implied: `catalog` is exempt (it is read-only introspection and
  a session runner bootstraps its tool catalog through it — gating it would
  turn a policy failure into a brick), and a policy is a property of a running
  component, so a killed `hooks` component returns dispatch to today's
  behavior exactly like a missing `memory` component; the agent cannot do that
  to itself, because `spawn`/`kill`/`remove`/`conversation_delete` traverse
  the same gate and already require a human.


### Added

- **Memory's write side is no longer left entirely to the model's
  initiative.** Recall was automatic; `memory_remember` is only ever called if
  the model thinks to call it, so everything downstream — search, injected
  facts, not repeating an investigation — was bounded by a discipline nothing
  enforced. A checkpoint is the one moment the harness knows something was
  learned, so a bounded review prompt is now queued after a compaction or trim
  and appended as **ordinary history** (a `role: user` message with a
  `memoryReview` marker), never a prefix change. The memory component renders
  it, so the deployment owns the wording and can suppress it, and the prompt
  asks for judgement rather than a summary: it names the four tests a fact must
  pass (verified, durable, non-obvious, actionable), tells the model to search
  before writing a near-duplicate and to correct by reusing a subject rather
  than contradict — and says that saving nothing is a normal answer, because a
  review that always writes is how memory fills with noise. The trigger is
  **derived from the projection** (newest checkpoint/omission node versus newest
  review marker) rather than held in the runner, so it survives a runner that
  was killed and a memory component that was down: both were measured failures
  of the first, in-memory design. It is dispatched over `svc.memory.call` for
  the same reason — a session runner's catalog does not contain every component
  tool.

- **A conversation can now search every conversation on the harness, and can
  list them.** `context_recall {mode: "search", scope: "all"}` used to be
  refused for a session call as a "disclosure decision". The boundary was
  incoherent: `session_info` already reads *any* conversation's header by id
  with no ownership check, and a conversation's title is the first line of its
  first user message, so the disclosure the guard prevented already happened
  through a different tool, more coarsely. Audit replaces the refusal — a
  cross-conversation result names the conversations it read
  (`conversations: [id, …]`), so a hit can be cited rather than inferred — and
  the default stays this conversation, so nothing changes unless asked. The
  refusal that remains is about **provenance**, not privacy: a session call may
  not name another conversation as its own, which would mislabel where the text
  came from. New alongside it is `conversation_list`: discovery, because search
  can find text but could not say which conversations existed, and
  `session_info` needs an id you already hold. A human could always enumerate
  (`cli call list`, the tty shell's `sessions`); this is that view for the
  model — newest first, paged by id cursor (ids embed creation time, so
  "older than this id" stays stable while a concurrent conversation is being
  written, where an offset would shift) and honest about a store page-cap
  truncation.

- **`withExclusive` and `niffler/httpx` — the two remaining pump seams.** The
  Nim SDK gained `withExclusive`, a critical-section wrapper for check-then-act
  state over shared module state: while it runs, a wait still pumps taps but
  serves no queued call re-entrantly. `locks` wraps `lock_acquire` and
  `lock_release` in it — a nested acquire between the conflict check and the
  lease-table update could otherwise grant the same path twice.
  `sdk/niffler/httpx` is a small pumped HTTP client that runs one `curl`
  request through `runArgv`'s pumped wait loop instead of `std/httpclient`;
  `plugins`, `skills`, `observe`, `jev` and `von` now use it. Both store
  engines' read tools (`get`, `list`, `search`, `instance_list`) and
  `mcp_servers`/`mcp_search` are registered concurrent reads, and `repomap`
  yields between files and directories so a large workspace pass does not hold
  its component. `tests/t_sdk_pump` pins both seams (a `tick()`-waiting
  handler serves a queued call; a `withExclusive` section does not) against a
  real component, and `docs/MANUAL.md` and `AGENTS.md` document the rules.

- **Compaction packs an oversized covered span into per-call chunks.** The
  auxiliary summarization request had no per-call ceiling — only the runner's
  total input budget (`target * maxLlmCalls`) — so a span larger than the model
  window went out as one request, the provider refused it, and compaction could
  never commit. Core now passes the model window as
  `budget.maxInputTokensPerCall`, and the compactor
  (`components/compaction/pack.nim`) prices the covered rows and packs them
  into sequential chunks that fit, cutting only at whole-message/tool-group
  boundaries, replacing a group too large to send with an explicit omission
  marker, and merging each chunk into the partial checkpoint the previous call
  produced. `maxLlmCalls`/`maxTotalInputTokens`/`maxTotalOutputTokens` still
  bound the attempt; exhaustion is a decline, never recursion.

### Changed

- **Pipewrap is marked as decided against (issue #21).** `docs/FEATURES.md`
  records that a generic stdio/NDJSON transport for plain scripts will not be
  built — components are the supported extension path — and that the one
  supported envelope-only script is `examples/dialog/dialog.sh`.

- **The website now covers the whole 0.7.0 surface.** The release line links
  the release notes and the paired niffler-tui 0.11.1, and the feature copy
  names the file-tool half of the conversation sandbox, live mid-turn controls
  with catalog-priced cost and `/limit {costUsd: N}`, best-effort dispatch
  intents with `x-harness.replay`, durable settlement acknowledgements, and
  per-conversation skill-load memory — in English, Simplified Chinese and
  Traditional Chinese. The measured benchmark rows stay labelled 0.6.0,
  because that is the version they were captured on.

- **`models_list` can return a provider's full live catalog.** The page cap
  was 500, sized for the models.dev baseline, but an `x-models-source` plugin
  can publish well over 1,000 ids (the Opper integration reports roughly
  1,500 chat models). A picker that asks for `limit: 500` and holds no cursor
  silently lost every id sorted past the 500th. The cap is now 5000; the
  reply is still bounded by `maxResultBytes`, which trims and reports
  `truncated: true` when the page cannot fit the bus payload. The tool's
  input schema maximum and `docs/MANUAL.md` are updated to match, and a unit
  test pins both the raised ceiling and a 650-row page.

- **The stores serve reads concurrently.** `store-sqlite` and `store-tidb`
  registered every tool on the serial lane and pinned their pools to a single
  connection, so a slow search (FTS plus 1000-row pages) or a large list held
  the lane and blocked every other session's `get`/`list`/`put`. Both engines
  now mark `get`, `list`, `search` and `instance_list` as Go `ToolConcurrent`
  and open a 16-connection pool; writes stay serialized by the SDK, so two
  write transactions never contend for the SQLite write lock or a TiDB
  transaction session. `docs/MANUAL.md` reflects the change.

- **Pumping now serves subscription events, and short in-handler pauses
  pump.** `tick`, `runCmd`'s wait hook and `requestEnvelope` now serve
  `comp.on` subscription event handlers alongside raw taps and queued calls,
  so events such as `ev.workspace.opened` (lsp warmup, memory birth recall,
  repomap auto-map) and memory's post-compaction recall no longer wait out
  another conversation's long handler. `ev.sys.drain` stays on the main loop,
  a `withExclusive` section defers events like calls, and `maxReentrantDepth`
  now counts tap, event and call frames alike. The Nim SDK gained
  `sleepPumping(ms)`, which ticks in ~25 ms slices for short bounded pauses
  inside a handler, used by `processes.killEntry`, `lsp.dispose` and the lsp
  hover settle; the lsp workspace census and `von`'s drain wait also tick
  while working. `docs/MANUAL.md` and `AGENTS.md` document the rules.

### Fixed

- **A root grant requested by a model now needs a human's approval.**
  `session {roots: {add/remove: …}}` widens a conversation's write fence, but
  only subagents were refused it, so a root conversation's own model could
  grant itself a new root with no prompt. The change is now routed by caller:
  a registered interactive client (`client: true` — the TUI's `/roots add`,
  `cli run`) applies it directly, while any other caller (the model, a tool, a
  bare `cli call`) is asked on the existing approval transport with
  `tool: "roots"` and the proposed `roots: {add, remove, current}`, applying
  on `ok: true` and failing closed with
  `{"error": "root change not approved", "code": "approval-denied"}`
  otherwise. Validation still runs first; the conversation's blanket
  `approvals: auto` does not open the gate, though a human's explicit
  "always" for `roots` on that conversation is honored. New
  `isInteractiveClient` check in `core/catalog.nim`; `tests/t_roots_gate.nim`
  covers approve, deny, silence, client-direct, invalid-first, removal and
  auto-mode.

- **Compaction of a span containing an image no longer fails with
  `key not in object`.** `summarizableMessage` deleted the storage-only
  `attachText` field unconditionally, but core's `snapshotForm` has already
  dropped it from snapshot rows, so Nim's `JsonNode.delete` raised KeyError
  and every attempt on an image-carrying span answered
  `Nothing compacted: compactor call failed: key not in object`, stalling the
  compaction ladder. `attachments` and `attachText` are now deleted only when
  present; the image row is summarized as an elided-text marker.

- **Context-overflow recovery now learns from a refusal that names no
  count.** A provider answering only `{"error":"Context limit exceeded"}`
  left the calibration offset at 0, so the reply-budget clamp could compute a
  value at or above the requested cap, count it as progress, and resend a
  byte-identical request. The refusal is now treated as a measurement: the
  prompt must be at least `ceiling - requestedReply`, raising calibration
  before the ladder re-measures, and a clamp that does not actually lower the
  reply budget no longer counts as a reduction (the prompt itself must be
  reduced). The under-count rule still applies when the refusal carries no
  ceiling at all.

- **Context-overflow recovery no longer strands the turn after one retry.**
  The recovery path in `core/conversation.nim` was a single shot: an estimator
  that under-counts the provider tokenizer could clamp the reply budget, retry
  an essentially identical prompt, and end terminal with history still in
  hand. A logical request now gets two attempts: a repeat refusal with no
  provider count raises the calibration offset by the measured under-count so
  every rung and the clamp price the candidate in a fitting scale, and the
  reply-budget clamp keeps a margin below the ceiling (`window/128 + 512`)
  instead of landing exactly on it; a third refusal is terminal, never a loop.
  In `components/compaction/main.nim`, `summary-output-truncated` now retries
  once with a doubled output cap (bounded by the runner total-output budget)
  and low reasoning effort before declining, instead of sending a
  reasoning-heavy truncated summary straight to lossy trim.

- **Cross-session head-of-line blocking in Nim components.** One process
  serves a component's `svc.<name>.call` queue group on a single thread, so a
  handler waiting on its child shell, an HTTP call or a bus request held every
  other session's call to that component (measured: an `echo` waited 2.86 s
  behind a `sleep 3` in `bash`). The SDK now pumps while a handler waits:
  `procutil.runCmd`'s wait loop calls an installed `onWait` hook (`pumpTaps` +
  `pumpCallsReentrant`, bounded by `maxReentrantDepth` = 8), `tick(comp)`
  exposes the same pass to hand-rolled wait loops, `request`/`requestEnvelope`
  poll the reply inbox with a positive budget instead of calling blocking
  `natsConnection_Request`, and the dispatcher saves and restores
  `c.sessionContext` around every dispatch. Wait loops in `agent_wait`,
  `processes`, `lsp`, `fabric`, `compaction` and `fetch` call `tick`, and
  `pumpTaps` polls tap subscriptions at 1 ms instead of 25 ms per binding so
  a tap-owning component no longer pays ~100 ms per `comp.request`.

- **Re-entrancy safety for handler state.** Because re-entrant handlers stack
  on one thread rather than running in parallel, module-level state is now
  saved/restored or scoped: `grep`'s call gate and `edit`'s outline budget are
  saved around each call, `bash`, `builder`, `agent` and `fabric` check the
  cancel stash for the running session before draining the subscription,
  `expert` publishes its frame before refreshing knowledge, merges the refresh
  instead of clobbering nested events, and defers judgment until the refresh
  lands, and `lsp` stashes replies addressed to a nested request in
  `pendingReplies` instead of dropping them. `compaction`'s `auxiliaryChat`
  and `fabric`'s guest wait loops also tick while waiting, so a long summary
  or guest run no longer queues other sessions behind it.

- **A settled agent job can no longer be observed without its completion
  verdict.** The completion tap and `resolveStale` now write the adjudication
  (`check`, `checkCounts`, `falseCompletions`) in the same terminal job-record
  write instead of merging it in a later `emitNotice` write, which became
  observable once handlers pump while waiting (`tests/t_evidence`);
  `emitNotice`'s merge remains the fallback.

- **`docs/MANUAL.zh.md` now lists `embed` among `models_list`'s arguments**,
  matching the English manual and the tool schema.

- **A retiring session runner drains queued calls before departing.** Idle
  retirement now waits a short grace (at most 0.5 s), flushes the connection
  and serves any calls queued on its subscription before unsubscribing and
  publishing `reg.depart`; a call served during the grace resets the idle
  clock. This closes the window where a call published against a still-listed
  runner was discarded by unsubscribe and reported as "session runner exited
  before replying; turn outcome unknown". `routeSessionCall` now pumps the
  catalog and re-checks runner liveness before publishing, spawning a
  replacement if the runner departed in the meantime.

- **A malformed session call envelope gets a `bad-envelope` reply instead of
  crashing the runner.** Envelope decoding now happens inside error handling
  and salvages the call id leniently so the caller receives a correlating
  `bad-envelope` error rather than the runner process dying and leaving the
  call to time out.

- **A 503 on a session forward re-routes to a fresh runner instead of failing
  the call.** When a runner unsubscribes as it idle-retires and its
  `reg.depart` has not yet reached core's catalog, the forward publish gets a
  NATS no-responders error. Because a 503 means nothing ran the call, core now
  drops the stale registration (only when its pid still matches the one the
  forward was routed to), destroys the inbox, and re-routes the envelope once
  through `routeSession`; a second 503 still reports
  `session-runner-exited`. The re-route is deferred until after the forward
  scan so re-entrant routing cannot mutate the list mid-iteration.
  `tests/t_core_requests` pins the re-route, the stale-registration drop, and
  the absence of a dead-runner error for the caller.
- **A root grant the model asks for now needs a human's yes.** `session
  {roots: {add, remove}}` widens the conversation's write fence, so a call
  from anyone other than a registered interactive client (`client: true`, as
  made by the TUI's `/roots add` and `cli run`) is routed to the approval
  transport with `tool: "roots"`; denied, unanswered or unreachable answers
  `{"error": "root change not approved", "code": "approval-denied"}` and the
  previous set stays. Validation runs before anyone is asked, a human's
  explicit "always" for `roots` is honored, and blanket `approvals: auto` does
  not open the gate. `core/catalog.nim`'s `isInteractiveClient` is the one
  definition; covered by `tests/t_roots_gate.nim`.
- **Compaction now handles image-carrying spans and spans larger than the model
  window.** The shipped component deletes storage-only snapshot fields
  conditionally instead of raising `key not in object`, and the runner passes
  the model window as `budget.maxInputTokensPerCall` so the compactor
  consolidates an oversized span in sequential chunks at whole-message /
  tool-group boundaries (with an explicit omission marker for a group too
  large to send), merging each into the previous partial checkpoint.
  Overflow recovery also calibrates from a count-less refusal: the offset is
  raised before the ladder re-measures by `ceiling - requestedReply` when the
  refusal names a ceiling, and a clamp that does not lower the reply budget no
  longer counts as progress. Covered by `tests/t_compaction_pack.nim` and
  `tests/t_compaction_heavy.nim`.

## [0.7.0] — 2026-12-11

Niffler 0.7.0 makes autonomous work easier to trust and easier to steer. A
subagent's completion claim is checked against the host's durable receipts, a
conversation can carry a durable objective that compaction cites instead of
paraphrasing, and a crash in the middle of a tool call leaves evidence of what
may already have happened. The conversation's sandbox policy now reaches the
file tools as well as the shell.

Alongside that, live conversation controls work while a turn is running,
every model response can be priced from the catalog with an optional
per-turn spend ceiling, and a settlement notice is retired only after its
transcript append commits.

### Changed

- **Conversation controls no longer need a stopped turn.** Model, provider,
  thinking effort, approvals, limits, roots and the title used to answer
  `busy` mid-turn, so switching model or granting a root meant stopping the
  work. Core now serves exactly those calls from the runner's mid-turn pump
  (one implementation, `applyLiveControls`, shared with the normal path and
  written against the conversation header), reporting
  `appliesTo: "next-turn"` because a running turn keeps the settings it
  started with; a granted root applies from the next tool call, which the
  write fence already recomputes per dispatch. Real turns, `invoke`,
  `compact`, `export`, `cwd`, `isolation` and `sandbox` still refuse with
  `busy`. The live controls are now re-read from the store at the end of a
  turn, so a control applied while the turn was running cannot be undone by
  the turn's writeback. See docs/research/CONTROL-MIDTURN.md.

### Fixed

- **A settlement notice can no longer be lost by a publish the runner never
  folded.** The `agent` component marked a notice delivered when it published
  to the parent's steer channel, and the pull drain marked it delivered when it
  *read* it — both before the transcript append. A runner that died, or a turn
  cut off between publish and append, left the notice retired and absent from
  history. Both lanes now only read the durable record and carry its
  `noticeId`; the runner folds each settlement at most once (deduplicated
  against the projection and canonical history) and sends
  `agent_notices {ack}` only after the append committed, so `ackedAt` is the
  delivery truth. `agent_notices` is a pure read (`peek` is a compatibility
  no-op). Contracts: `tests/t_agentnotice.nim` (section 4b pins the exact
  published-but-unfolded state) and `tests/t_agentwake.nim` (the mid-turn lane
  acks only after its append).

### Added

- `make doctor-build` checks build prerequisites without compiling anything.
  `make doctor-runtime` checks shipped, installed-plugin and persisted spawn
  executables, names missing files and suggests repairs. A stopped or foreign
  harness leaves registry health unknown rather than reporting it healthy.
- **Per-turn cost accounting and a soft spend budget** (issue #82). Every model
  in the resolved catalog already carried `cost.input`/`cost.output`/
  `cost.cache_read` and nothing read them, so a user watching a long autonomous
  run could see rounds and tokens but not whether a turn cost $0.02 or $2 — and
  had no way to stop a runaway loop on spend. Each response is now costed
  against the price of **the model that actually answered** (a provider fallback
  is costed as what ran), with cache reads billed at `cache_read` rather than
  `input` (a cached prompt token is a different product, and billing it as input
  overstates a cache-friendly harness by the whole point of prompt caching). The
  turn's cost rides the **same frame as the token counters it derives from**,
  and the cumulative total persists in the conversation header as exact
  micro-dollars — a float ledger drifts over a long conversation and then
  disagrees with the per-turn frames. An unpriced model reports `usd: null`
  plus a reason and a **sticky** unpriced flag on the conversation, never
  `$0.00`, which would be indistinguishable from a genuinely free model; the
  total is then unknown rather than wrong. `session_info` exposes it to `cli`,
  the SPA and `niffler-tui`, and `/limit {costUsd: N}` adds a per-turn soft
  budget beside rounds/tokens/seconds using the existing approval transport.
  Cost is append-only history plus header runtime state — never a contributor to
  the frozen request prefix.

- **A subagent's completion claim is now checked against what the host actually
  observed** (issue #151). A child settled with prose and nothing verified it:
  "ran the suite, all green" or "wrote docs/WIRE.md" was believed whether or not
  the harness ever saw that command or that write. Two halves close that. Core
  now records a durable **receipt** per settled write-effect or command call
  (kind `toolreceipt`) holding only what a reviewer needs — the tool, its
  normalized path or the command's leading token, the outcome — never the raw
  arguments; unlike the `toolintent` window marker it is KEPT, because it
  answers "did this child really run that?" after the transcript has been
  summarized away. The `agent` component then judges the claim against those
  receipts before the parent sees it, and the order is the contract: adjudicated
  verdict first, then the child's prose. Verdicts are `corroborated` /
  `contradicted` / `unverified`, and `false_completions` counts the claims a
  receipt refuted.
  Three rules, each because the opposite would be worse than saying nothing: a
  verdict **downgrades and never raises a status** (so a stranded turn is
  impossible on the settlement path); uncovered means **unverified, never
  verified**; and a child **cannot corroborate itself** — a path its own frozen
  tool surface could not have written makes a claim unverified *by
  construction*, because "contradicted" would be an accusation the host cannot
  make. A receipt class that is EMPTY cannot refute anything either (the write
  is best-effort), which is why absence reports "cannot be checked". A
  prose-only or advisory child settles byte-for-byte as before.

- **A durable objective record, so compaction cites the goal instead of
  paraphrasing it** (issue #52). A checkpoint is a model's summary of history;
  summarize a summary three times and each pass is faithful to the previous
  summary rather than to the original request, so the objective drifts — and
  nothing could detect it, because there was no authoritative copy. The `goal`
  component now owns one record per conversation (`kind: goal`,
  `<convId>:current` plus an append-only revision history) holding the
  objective in the user's words, its constraints, its acceptance criteria and
  its status. The record is **declared, never inferred**: the model proposes it
  through `goal_set`/`goal_update`, a human corrects it — and a model may NOT
  overwrite a record a human corrected, which is the rule that makes a
  correction survive. Compare-and-set applies to every writer.
  It enters a conversation as **appended history** (a `role: user` message with
  a revision/digest marker), never as a change to the frozen prefix, so a goal
  revision costs no prompt-cache rebuild. After a compaction or trim the record
  is re-stated **verbatim**, and the compactor is handed the objective to copy
  into the checkpoint's own field — so a summary can report progress against the
  goal without ever restating it. Also useful without compaction: `trimTurns`
  drops whole user requests today. Optional by design — a missing `goal`
  component costs the mechanism, never a turn.

- **A conversation's sandbox policy now governs the file tools, not just
  `bash`** (issue #91 item 3). `read`, `edit`, `write`, `replace_across`,
  `undo_last_edit`, `grep` and `files` declare `x-harness.sandbox`, so dispatch
  hands them the same snapshot the shell guard gets, and each decides at the one
  place where it opens or creates a file (`sdk/niffler/fsgate.nim`): a path must
  resolve inside the policy's read roots to be read and its write roots to be
  written (the two are never conflated), `denyPatterns` hide an exact basename
  anywhere inside them, an unreadable policy refuses everything rather than
  falling open, and a policy that is off — or a direct bus call with no
  conversation — behaves exactly as before. `grep`/`files` additionally refuse a
  search root outside the roots and filter returned lines, since a traversal can
  reach files no argument names. Refusals read `[E_SANDBOX] …` and name the
  policy, so the model reports a decision instead of retrying variants.
- **A policy's read-only roots reach the shell guard.** `session {sandbox:
  {addRead: [...]}}` used to make a guarded `bash` call REFUSE (the launcher had
  no read-only vocabulary), so an approval meant to widen reads disabled the
  tool. The launcher now takes `--ro-allow`, a read bind that never becomes a
  writable one; a read-only root overlapping a writable root still refuses,
  because the writable bind would shadow it.
- **The sandbox readback names which halves enforce it.** `session` status keeps
  `enforced: false` for the conversation as a whole and adds
  `seams: {filesystem, shell}`, so a reader is not left concluding that reads are
  unconfined when they are not. Other readers (`git`, `lsp`, `repomap`, MCP
  servers, the builder) keep their existing reach until each declares the
  extension; this is the tools' own reach, not a kernel boundary.
- **A tool call is now durably recorded as ATTEMPTED** (issue #143), which makes
  a crashed turn's transcript truthful instead of merely valid. The runner
  writes one `toolintent` record per dispatched call immediately before the
  request is published and deletes it when the result lands, so a conversation
  resumed after a runner died mid-dispatch can distinguish the two cases it
  previously had to blur: the call ran and only its result was lost, or it never
  started. The load-time tool-pair repair reads those records and says so (`THIS
  CALL WAS DISPATCHED and may already have taken effect`) instead of warning
  generically — and stays honest in the other direction: an absent record means
  *no evidence survived*, because that write is best-effort and a store that
  refused it must never fail a working turn, so absence is reported as "most
  likely never started", never as proof. `context_status` reports surviving
  records as `dispatchIntents`.
- **`x-harness.replay` declares whether a call may be issued twice.** `"safe"`
  is the only value that means anything (absent, unknown, or an unregistered
  tool is `never`). It answers a question `effect` and `derivable` deliberately
  do not: *after a crash, may the model re-issue this call?* The synthesized
  result for a lost call reports that tool's own answer, so a lost `read` is
  described as harmless to repeat while a lost `edit` or `plugin_install` is
  not. `read`, `grep`, `files` and core's read-only tools declare it; every
  mutation is left undeclared, which is the pessimistic default.
- **`skill_load` and `skill_resource` remember what a conversation already
  loaded.** Delivery is recorded as one store document per (conversation,
  delivered text) — kind `skill-load`, id `<session>:<skill name>` for a body
  and `<session>:<skill name>:<resource path>` for a resource, holding the
  delivered text's digest — and a repeat with byte-identical content answers
  `{alreadyLoaded: true, text: "[already loaded] …"}` with the metadata
  (resources list, skill fields, path) instead of a second copy of the text.
  Both tools therefore carry `x-harness.sessionId`; `force: true` re-delivers
  anyway, for a conversation whose copy a compaction step has since elided.
  The comparison is of content, not of name, so a skill or resource edited or
  re-installed since is served fresh; a store failure reads as "never
  delivered" and never fails the call. `skill_list` and `skill_resources`
  report that same fact up front as `loaded: true` per entry (one store list
  per catalogue, 300 ms budget, unmarked when the store cannot answer), so the
  model can skip a load it would only be refused anyway. This is the same
  `edit-seen` shape (per-conversation document, digest, safe-failure direction)
  applied to the progressive-disclosure pulls, and the records are swept by
  `conversation_delete` with the rest of the conversation.

### Changed

- **The manual and WIRE now record the `doctor` tool's declared 240 s transport
  budget.** The self-test fan-out is sequential with a per-component timeout, so
  a quick pass can legitimately exceed the 10 s control-plane norm and a deep
  pass (where `lsp` boots every configured language server) runs for minutes.
  `doctor` declares `x-harness.timeoutMs: 240000`, published as
  `toolTimeouts.doctor`, so a client awaiting the call directly waits for the
  pass instead of applying the control-plane norm and reporting a false
  `context deadline exceeded`.
- **The manual and the bundled `niffler-harness` skill now point at the
  installed plugin clone, not a development checkout.** `var/plugins/<pkg>@<ref>`
  is a real git clone and the source its `var/bin/` binary was built from, so it
  is what to read when reasoning about a plugin's behaviour; `docs/MANUAL.md`
  and the skill now say so and give the two checks that settle drift against a
  dev clone (`git log -1` in the installed clone, `git log --oneline
  origin/main..HEAD` in the dev clone). The skill also records that
  `"interactive": true` packages are built but never spawned, so a source change
  takes effect only after a reinstall and a human restart.
- **The website's architecture diagram and stock inventory now match the
  shipped component set.** The diagram and front-page inventory still depicted
  the pre-`goal` set and omitted `memory`; both are now drawn and listed, and
  the totals are corrected to 29 stock components and 32 component processes
  (34 including `nats` and `core`), matching `manifest.yaml`. The stock-boot
  ratio and the en/zh/zh-TW copy now read "+25 above minimal".
- **The required Nim version is now 2.4.2**, the toolchain this release's gate
  and CI exercised (2.2.12 was the last required). A contributor on 2.2.x now
  gets a `nimble` error instead of a toolchain that builds but is no longer what
  the gate runs. The install path matches: `make install-nim`,
  `scripts/check-nim-toolchain.sh`, the bench container image and the eval VM
  script all install and accept 2.4.2, so `make setup` no longer fetches a
  compiler the project then rejects.
- **The website's benchmark comparison shows the measured 0.6.0 row.** Two
  full31 first-party DeepSeek V4 Flash lanes (low effort, one round, `jobs 1`)
  both passed 31/31 and average to 14.4 s per task, 6.8 turns, $0.0037 per task
  and a 91% cache hit rate, replacing the 0.4.0 figures; the other harnesses'
  rows remain the Oct 2026 campaign and the caption now says so. Reports:
  `bench/reports/full31-direct-low-niffler-0.6.0{,-run2}-report.*`.
- **The website's Synthetic-lane table now carries a re-measured 0.6.0 row.**
  The Niffler row in the second (Synthetic `syn-deepseek-v41`) gateway table was
  still the 0.4.0 measurement from 29 Oct 2026. It is now a 0.6.0 run of the same
  lane: 31/31 at 27.1 s per task, 6.8 turns, 8.0 tool calls and $0.0145 per task
  (83% cache hit), replacing 29.5 s and $0.0134. Six cells (t26–t31) invalidated
  mid-run by a DNS outage (`lookup api.synthetic.new: no such host`) were re-run
  on a healthy network before the set was merged, and the caption now says this
  row alone was re-measured while the other rows remain the Oct campaign.
  Report: `bench/reports/full31-syn-ds41-niffler-0.6.0-report.*`.
- **The website's front page is shorter and its claims corrected.** Feature
  cards are one- or two-sentence claims, benchmark methodology and caveats moved
  into expandable sections, the install badge now reads Nim 2.4.2+, and the
  gateway table is labelled the Synthetic lane (`syn-deepseek-v41`) with its
  0.4.0 row attributed to the 29 Oct 2026 run. The hero screenshot now shows a
  0.6-era session (1600 px, palettized, same URL). All copy is synced across
  en/zh/zh-TW.

### Fixed

- Switching between debug and optimized builds no longer wipes installed
  plugin binaries. `make clean` preserves them too. Bootstrap builds once
  before installing the TUI and wrappers, and `make setup` leaves optional
  Node installation to `make install-node` or bootstrap’s opt-in prompt.
- **Bootstrap's TUI install now waits for plugin readiness and asks before
  trusting a fresh clone.** On a new checkout the harness boot that installs the
  TUI plugin refuses to start until the checkout is trusted, so bootstrap asks
  (`[y/N]`) instead of failing mid-install; it skips the prompt when `NIF_TRUST`
  is already set, and without a terminal it refuses and names the override.
  `scripts/install.sh` waits for the plugin catalog with `cli wait plugins 1`
  rather than a bare `catalog` call, passes `NIF_ROOT` to every CLI call so each
  addresses the intended home, and stops if the boot process exited; its failure
  hints now point at `make stop` and an untrusted home.
- Worktree and subagent forks retain completed turns after an interrupted
  tool call instead of silently stopping at the old turn. Peer fork receipts
  report skipped records; the original transcript is unchanged.
- **The bench rig can start a fresh harness again.** A never-run
  `niffler-root` has no store and no logs, so the boot trust gate correctly
  started only the bootstrap set and every cell died at readiness with
  `catalog components unavailable`. The adapter now sets `NIF_TRUST=always` on
  the env that spawns core, for the disposable root it creates and deletes.
  The measured 0.6.0 full31 lanes are committed under `bench/reports/`.
- **`t_autostart`'s bus-stop check no longer times the machine.** Core's own
  teardown is ~0.65 s, but nats-server's shutdown drain stretches from ~0.2 s
  idle to ~6 s under load, so a 5 s bound failed a core that had stopped
  correctly. The bound is now 15 s and still fails if the bus never stops.
- **`doctor` declares the transport budget its self-test fan-out needs.** The
  fan-out is sequential (core serves one call at a time) with a 10 s
  per-component cap (120 s with `deep`), so a quick pass can exceed the 10 s
  control-plane norm a client applies when it awaits the call directly.
  Doctor declared no `x-harness.timeoutMs`, so `/doctor` reported
  "core.doctor: context deadline exceeded" while core was still collecting
  self tests. It now declares 240 s, published as `toolTimeouts.doctor`; the
  per-component bounds are unchanged.
- **A cancelled turn no longer hides the rest of a transcript from forks.**
  A turn whose calls were all cancelled ends without the closing
  assistant-without-tool_calls record, so the block it opened never closes and
  the next turn hit a boundary reset that pointed at a user record the scan had
  already passed — skipping that turn's opening user message and every record
  after it. One such turn made the remainder of a conversation unforkable
  (`agent_fork` refused with "nothing to fork", and `/worktree add --fork`
  abandoned the tree it had created). At a turn boundary with no call
  outstanding the scan now resumes at the last user record seen since the
  block opened, keeping every earlier block's span; with a call still
  outstanding the reset is unchanged.

### Removed

- **The plugins component's five slash commands** (`/plugins`,
  `/plugins-search`, `/plugins-install`, `/plugins-update`,
  `/plugins-remove`). They pre-dated an interactive surface: each handed a
  command line to one tool, so search, pick, confirm, update and remove were
  the human's to type. niffler-tui's built-in `/plugin` picker does all of it
  over the same tools, and keeping both did not shadow the duplicate — a UI
  command shadows a registered one only on an IDENTICAL name (docs/WIRE.md),
  so `/plugins` and `/plugin` were listed side by side. The five TOOLS stay
  registered (`plugin_installed`, `plugin_search`, `plugin_install`,
  `plugin_update`, `plugin_remove`): the picker calls them, `cli install`
  drives them directly, and `invoke` reaches them from any other UI. Reverting
  is one block in `components/plugins/main.nim`; `t_plugins` now pins both
  halves — the commands gone, the tools present.

- **`/skills`'s declaration**, for the same reason: niffler-tui hosts it as a
  built-in, and a declaration of an identical name is shadowed silently
  (docs/WIRE.md). `/skills-install` and `/skills-remove` stay — they add a
  command line with a required argument and Tab completion that no built-in
  provides. `/doctor`'s declaration goes too; its client-facing facts are on
  the tool (`x-harness.timeoutMs`, the description).

The rule this settles is now pinned rather than remembered. **A client's
built-in may name a tool of a component Niffler ships (or `core`, or nothing),
never an external plugin's** — a plugin is installed and removed by a human, so
its surface must come and go with it, which is what declaring it achieves and
what a compiled-in handler defeats. `niffler-tui`'s `tui/builtin_owner_test.go`
enforces it (verified by injecting a `/synthetic-probe` builtin bound to
`synthetic.synthetic_chat`, which it rejects). The remaining gap — interactive
surfaces (pickers, forms, tables) cannot be declared at all, because the
command model is "command line → text result" — is specified but not shipped:
[docs/research/UI-DECLARATION.md](docs/research/UI-DECLARATION.md) proposes a
pure-data `x-harness.ui` hint so a plugin like `synthetic` can declare its own
UI instead of a client hardcoding it.

## [0.6.0] — 2026-11-24

A conversation became harder to waste and harder to wedge. A denied approval
no longer burns the turn that produced it, a conversation whose workspace
`directory` was deleted repairs itself instead of becoming unreachable, a
turn that stops making progress ends `stuck` instead of spending the round
budget, a tool call to a component that dies fails in ~2 s instead of stalling,
and a lost tool result reports an unknown outcome rather than inviting a retry
of a write that may already have landed.

Beside that, two more knobs moved out of the environment and into declared
settings: core now owns a `core` domain (the knobs core itself enforces) and
`heartbeat` owns its own, both keeping the `NIF_*` spellings as the migration
fallback. Memory's own settings finally speak the config owner protocol, so a
`config_patch memory` is no longer accepted and ignored.

- Memory gains opt-in provider-backed semantic search/query recall, revision-checked
  derived vectors and text fallback. SQLite filters instance and literal idPrefix
  before exact cosine top-k. Subagent remember/forget writes now refuse.
- Optional `make install-embed` installs llama.cpp plus SHA256-pinned nomic Q4
  weights without Ollama; `embed-up`/`embed-down` control a supervised launcher.
  Provider registration and memory configuration remain explicit.

### Release overview

This development cycle adds a complete sibling-worktree workflow: create and
isolate checkouts, fork peer conversations, review and merge their changes, and
retire trees with ownership and safety checks. Client tool controls now use the
runner's dispatch gate, including approvals and write arbitration. Workspace
and grant inheritance also apply to subagents; worktree discovery stays outside
frozen prompt prefixes.

Reliability work protects transcript and header writes, distinguishes provider
lookup failures from definitive misses, and prevents foreign-root components
from sharing a harness's bus. These protections are cooperative boundaries, not
OS-level sandboxing; see [Worktrees](docs/MANUAL.md#worktrees) and
[Bus ownership](docs/research/BUS-OWNERSHIP.md).

- **Close the bus recovery bypass and admit stores before serving.** Go and
  Nim full re-attachment now check every candidate's root before subscribing
  and never guess port 4222. Both shipped store engines request core admission
  before taking calls; a second store PID is refused and disconnects, even from
  the same root. Core records bounded timestamp/PID/root identity evidence for
  arrivals, departures and refusals in rotating `core.log`, without using the
  store. Upgrade/restart core and stores together: older cores cannot acknowledge
  admission, and old components cannot be fenced by registration rejection.
  Private-bus regressions cover recovery and rejection without call subscriptions.

- **A component can no longer answer another harness's calls.** Symptom: with
  several `niffler-tui` windows open, a conversation's pinned provider suddenly
  "cannot be resolved", `/fav` listed nothing, and sessions failed on their own
  transcripts — intermittently, and it read as data loss. The database was
  intact every time: a component of a DIFFERENT root (a test root, a second
  clone, a dev checkout) had attached to the same bus, and because a component's
  call subject is a queue group named after the component, it answered a slice
  of that harness's `svc.store.call` calls from another database. Two leaks fed
  it — a component's connect path ended in a hardcoded
  `nats://127.0.0.1:4222`, and the catalog trusted any `reg.publish`. Now a
  component never invents a bus (the chain ends in an explicit failure), refuses
  to stay on a bus whose core answers for a different root (`enforceBusRoot`,
  before the subscribe — measured on a live harness: a foreign-root store merely
  connected made `/fav` reads come back empty on 20 of 40 calls; with the guard,
  0 of 40), and core refuses a registration whose announced root is not its own.
  Interactive clients (which answer no tool subject) and root-less legacy
  registrations stay accepted, the latter logged once. Details:
  docs/research/BUS-OWNERSHIP.md.

- **A `claudecode` bench lane measured, twice, across a Claude Code upgrade.**
  The full31 suite on Synthetic DeepSeek V4.1 Flash (`/anthropic` gateway, low
  effort, `jobs 1`) is 31/31 in round 1 with no invalid or leaked cells on both
  Claude Code 2.1.286 and 2.1.318, so the suite is saturated for this model
  through this harness and the numbers measure shape: **14.1 LLM messages per
  task at ~0.5 tool calls each**, against Droid's 1.9 messages at ~4.4 — the
  busiest caller in the set, and the most expensive lane on both cost bases
  ($0.0231/task on Synthetic's catalog, $0.2208/run at first-party list
  prices). The upgrade itself is a **prefix** saving, not a capability or speed
  one: the first call's prompt fell 10 855 → 9 222 tokens (a deterministic
  55-token spread across all 31 tasks) and per-task cost fell 15%
  ($0.0271 → $0.0231) at identical wall clock (33.7 s), because Synthetic's
  Anthropic endpoint bills every prompt token as a cache write at the prompt
  rate, so cost tracks prefix size × calls. The newer build ships two *more*
  tools (`Monitor`, `ToolSearch`) in a prefix 15% smaller. Reports in
  `bench/reports/full31-syn-ds41-claudecode-{2318,j1}-report.*` and
  `full31-syn-ds41-claudecode-analysis.md`.

### Added

- **Core now owns a declared `core` settings domain.** `config` routes an owner
  request to `svc.<owner>.call` and core answers `svc.core.call`, so
  `owner: "core"` was always possible — nobody had wired the owner tool, and the
  consequence was three undocumented variables (`NIF_ATTACH_BUDGET`,
  `NIF_EMPTY_REPLY_RETRIES`, `NIF_STUB_DERIVABLE`) that an operator could only
  discover by reading core's source. `config_patch core` now sets `attachBudget`,
  `emptyReplyRetries` and `stubDerivable` with schema validation,
  compare-and-set revisions and `next turn` application timing; the env spellings
  stay as the migration fallback, so an existing deployment is unchanged.
  Contract: `tests/t_core_config.nim`.
- **The optional `heartbeat` component owns a declared `heartbeat` config
  domain** (`enabled`, `tickMs`, `maxPerDay`) like its siblings, instead of
  enforcing three env-only variables. `NIF_HEARTBEAT*` stays as the migration
  fallback. Disabling keeps every record intact: it is a pause, not a delete.
- **A command run inside a turn knows its own provenance.** `bash` exports
  `NIF_SESSION_ID`, `NIF_MODEL`, `NIF_PROVIDER` and `NIF_REASONING_LEVEL` from
  the runner's resolved turn identity, so a script can report what drove it or
  call back into the harness without a model-authored session id. Values the
  turn did not resolve are absent rather than empty, and a direct
  `cli call bash ...` gets none — it is not inside a turn.
- **The TypeScript SDK re-attaches after a bus outage, closing the last SDK
  gap.** A connection unhealthy past `NIF_RECONNECT_GRACE_S` makes it
  re-resolve the bus (so a harness restarted on a new port is found), redial,
  rebuild every subscription and re-publish `reg.publish` without a process
  restart; `onReattached` is the hook for components that defer their own
  announce. Previously a TS component stayed alive and deaf, invisible to the
  catalog, until it was killed by hand.
- **A looping turn now ends `stuck` instead of burning the round budget.**
  Core tracks dispatch fingerprints — tool, canonicalized arguments and a
  **digest of the result** — and when `NIF_STUCK_REPEATS` (default 4)
  identical dispatches occur it steers once, then ends the turn `stuck`,
  naming the call and the repeat count. The result digest is what makes it
  safe: a poll whose answer changes, or a re-read of a changed file, is
  progress however repetitive the call looks, and a dispatch that died is not
  a repeat. `budget-exhausted` remains for genuine spend caps.- **A foreign harness home no longer runs checkout code unasked.** Cloning a
  repo and opening it with any UI used to autostart that manifest's components
  and restore its persisted spawn records before any tool call — the same
  execution `plugin_install` and `mcp_add` already gate. Boot now consults
  `NIF_TRUST` (`always`/`never`/`ask`) and the recorded `var/home-trust`
  marker; an untrusted home still starts, and is fully inspectable, but only
  the core-owned bootstrap set (`store`, `bash`, `builder`, `llm`,
  `systemprompt`) runs and the boot log names each skipped component. A home
  that has already run keeps working, so upgrading never disables an existing
  installation. This is a first-open boundary, not a sandbox: `make build`
  still compiles the checkout, and a prebuilt binary is trusted once started.

- **Long-term memory, scoped per repository** (`components/memory`, optional):
  durable facts a conversation chooses to keep, so a later conversation in the
  same repo does not rediscover them. The scope key is the repository's
  **primary** checkout, so every `git worktree` of it shares one memory instead
  of starting blank. One live fact per **subject** — re-remembering updates it
  and keeps the prior text as a revision — with `forget` archiving rather than
  destroying, and staleness as a ranking signal rather than a delete. Facts
  reach the model through a new append-only `svc.session.<id>.memory` lane (the
  shape the repo map and LSP diagnostics already use), so automatic recall never
  touches the frozen prompt prefix; it fires at a conversation's first turn and
  again after a compaction or trim. Seven on-demand tools
  (`memory_remember`/`search`/`get`/`list`/`forget`/`recall`/`scopes`); retrieval
  is local token-prefix ranking (`ranker: "text"`) because scoped vector search
  needs one store-contract change. Write policy is fail-closed: `forget` and any
  `global` write are approval-gated, credential-shaped text is refused, and
  subagents may not write. Design and reasoning: `docs/research/MEMORY.md`;
  contract test `tests/t_memory.nim`.
- **Experimental conversation sandbox foundation.** A revisioned policy record
  and private dispatch context exist, and a policy-enabled foreground Linux
  `bash` launch now masks the policy's denied files (`.env` by default) while
  running under strict bubblewrap reach. This is still not whole-conversation
  confinement: filesystem and network-capable tools are not uniformly governed,
  read-only roots refuse until the launcher can express them, and macOS
  (Seatbelt) is unimplemented. See
  [SANDBOX-NEXT-SLICE.md](docs/research/SANDBOX-NEXT-SLICE.md) for the remaining
  acceptance gates.
- **A background job can now say whether it will wake you.** The processes
  component already pushes a completion to its owning conversation and requests
  a bounded wake; nothing told a human whether that would happen for the job
  they were about to walk away from. Three readbacks now answer it, and no
  client re-derives the rule: `catalog {op: list}` carries `maxWakes`,
  the session status readback carries `wake: {max, used}`, and `process_list`
  rows carry their owning `session` plus `notifies`. `niffler-tui` renders the
  answer beside its background badge (`bg 2 · wake 1/3`, and
  `completion waits for your next message` once the budget is spent or wakes
  are disabled) and marks every `/processes` row as notifying this
  conversation, another one, or nobody. The wake rule moved to
  `core/notices.nim` so the enforcing loop and the published readout share one
  copy. WIRE.md's contradictory "the process-exited lane has no waker" paragraph
  is corrected: it does request a wake, and the durable notice remains the
  fallback when the wake is declined or fails.
- Git worktree creation, listing, removal and pruning use a durable ownership
  ledger; explicit commit, merge preview and merge tools complete the workflow.
  Peer forks carry origin provenance and durable merge notices. Opt-in worktree
  isolation narrows writes while retaining reads and explicit human grants.
- Client tool controls run through the session dispatch gate, and new worktrees
  are discovered on subsequent dispatches. Subagents inherit the caller's
  workspace and grants.
- Store full-text search indexes tool-call arguments on SQLite and TiDB.
  `scripts/provider-triage.sh` also captures store identity and binding for diagnosis.
- `git_worktree_list {status: true}` reports each tree's cleanliness
  (`clean`, `changed`, `untracked`) and its divergence from the primary's
  current branch (`ahead`/`behind`, the compared ref named once as `compare`),
  measured by running git in that tree. Opt-in because it costs two extra git
  calls per tree; the default listing stays metadata-only.
- **Worktree provenance, a peer fork, and durable merge notices.** Hidden
  client tool `agent_fork {source, cwd, fork?}` copies completed history at the
  same balanced cut as a supervised fork, without a parent/job edge or a turn,
  and reports `checkpointCopied: false` because compaction checkpoints are not
  copied. Peer and supervised forks record immutable `sessionmeta.origin`
  provenance; `session_info` reports `origin` forward and a deduplicated
  `descendants` list backward, while `children` keeps its supervision-only
  meaning. A successful `git_merge` leaves the caller's origin a durable
  `worktreemerge` inbox, read through hidden `git_merge_notices {session,
  ack?}`, pushed to a busy origin and pulled on an idle origin's next turn,
  and deduplicated against canonical history; a notification failure is a
  warning on the already-successful merge, never a reason to replay it.
- **A live worktree acceptance run.** `scripts/worktree-acceptance.sh` drives
  the workflow against a live harness the way a client does — seeded
  conversation, add, repin, isolate, fence both directions, commit, preview,
  merge — and refuses to run against a core older than the source (exit 3).
  `docs/WORKTREES-ACCEPTANCE.md` documents the scripted run, the six-step human
  run for the client surface, and what each failure means.
- **The DeepSWE bench lanes use one persistent offline container per live
  cell.** `NIF_BASH_CONTAINER_MAP` maps a prepared workspace root to its
  container, so matching commands run via `docker exec` as the host UID/GID
  instead of a fresh `docker run --rm` per call: `/tmp`, caches and background
  services survive between commands, and host-side edit and git ownership are
  preserved. A matched root with no container entry refuses (exit 125). Both
  Niffler and Pi use the same exec transport.

### Changed

- **The Chinese manuals (`docs/MANUAL.zh.md`, `docs/MANUAL.zh-TW.md`) are back
  in step with the 0.5.0 English manual.** Both gained the shell guard and read
  mask section with its TOC entry, all ten previously missing environment rows
  (the six sandbox variables plus `NIF_BASH_SANDBOX_MAP`, `NIF_BASH_NET`,
  `NIF_INSTANCE_ID` and `NIF_LOCK_TTL_MS`), `session {roots: …}`, and the
  current Fleet contract (`fleet_task_continue`, `mode: "delegate"`, admission
  states, the inbox, `fleet_instances`, `fleet_notices`, `fleet_update`). Two
  structural defects were fixed on the way: 18 translated headings are English
  again so internal `#anchor` links resolve in every language (heading counts
  now 114/114/114, no broken anchors), and zh-TW's duplicate Simplified
  "Embeddings" section and five Simplified lines in the GitHub-token section
  are Traditional again.
- **The worktree documentation now describes shipped behavior.** The tutorial's
  Part 2 is rewritten as the primary workflow, with Part 1 reframed as the
  manual fallback; the MANUAL gains a Worktrees section covering the verb table
  and approval classes, the isolation fence, origin as provenance rather than
  authority, the merge notice's commit/outbox gap, and the client surface.
  `docs/FEATURES.md`, `docs/PLAN.md` and `docs/research/WORKTREES.md` record
  all eight slices shipped, and the `zh`/`zh-TW` manuals are refreshed.
- **The website now describes the 0.5.0 surface.** The feature section gained a
  Fleet card covering goal delegation to an Incus container, Lima VM or SSH
  host in `delegate` mode under the operator's ceiling; trust and safety gained
  the opt-in Linux shell guard with read masks; per-conversation controls now
  mention human-granted extra roots; and ecosystem gained the discoverable
  per-component settings surface. All of it is localized in `en`, `zh` and
  `zh-TW`.
- **The website's bench section names the full harness set.** It now lists Pi,
  Opencode, DeepSeek Harness, CodeWhale, Droid and Claude Code in `en`, `zh` and
  `zh-TW`, instead of only three.
- **The READMEs no longer claim `make test` runs the bench adapter suite.**
  `make test` is documented as the complete code gate (bus-contract suite plus
  Go unit tests), with `make test-bench` as the separate, opt-in Node bench
  adapter suite that skips when Node is absent. The bench comparison list in
  `README.md`, `README.zh.md`, `README.zh-TW.md` and `bench/README.md` now
  names DeepSeek Harness and Droid.

### Fixed

- **A denied approval no longer costs a turn.** When `bash` (or any gated tool)
  needed approval and the prompt went unanswered, the model retried — and each
  retry waited out another full approval timeout (300 s) before failing the same
  way. Measured on four audit subagents: every one burned its entire tool-call
  budget on repeat denials and returned no findings, and the reported outcome
  (`budget-exhausted`) named the wrong cause. The gate now memoizes a denial for
  the rest of the turn, so a repeat refuses in milliseconds with an explicit
  "already denied in this turn" message; the memo clears at every turn start and
  before a client `invoke`, which is still asked. A denial deliberately does NOT
  end the turn — it stays an ordinary tool error. Proven end to end by
  `tests/t_approval_breaker.nim`: six denials complete in 1.9 s (measured) where six
  timeouts cost 30 minutes.
- **`agent_wait`, `agent_status`, `agent_stop`, `agent_notices` and
  `agent_list` no longer take a write lease on the workspace.** None of them
  writes a filesystem path, but a tool that declares no `x-harness.writes` is
  treated as an opaque writer and claims the conversation workspace root. A
  parent that waited on its own children therefore leased the very tree their
  `bash` needed, and the children failed with `[E_WRITE_BUSY] … is being modified
  by conversation <the parent>` — a self-inflicted deadlock that looked like tool
  trouble. All five now declare `writes: {"none": true}`.
- **A conversation whose workspace directory was deleted is recoverable.** A
  merged branch's worktree removed with `git_worktree {op: rm}` (or `/worktree
  rm`) left the conversation permanently wedged: every call answered `session
  turn: cwd is not a directory: …`, and the control calls that would have
  repointed it — `/workspace`, even `/worktree` — failed the same way, so there
  was no way out from inside the session. The stored `cwd` is now re-resolved
  against an existing-directory requirement before anything else happens, and a
  dead workspace falls back to the harness root, recorded as **unchosen**
  (`cwdPinned: false`, so it is repinnable again), announcing `ev.workspace.opened`
  and appending a `workspace-lost` notice to the transcript so the model reads why
  its earlier paths stopped resolving (history only — the frozen prefix is
  untouched, so no cache rebuild). Worktree `isolation` is reset to `shared` at
  the same time, because a fence that confines writes to a deleted tree is the
  same stale fact as the dead path. An explicit `cwd` from a dead workspace is
  accepted whatever the turn count says, while an explicit path that simply does
  not exist is still refused, and `session_info` reports
  `workspace {root, missing: true, fallback}`. Covered by `tests/t_core.nim` and
  `tests/t_roots.nim`.
- **A component that dies mid-call fails its call in ~2 s instead of stalling
  the turn.** The dispatch wait loop now compares the live pid set against the
  one it could have reached, and answers `[component-exited]` naming the
  component, saying the conversation is intact and that a retry works once it
  re-registers. Only a reap counts: a slow-but-registered component keeps its
  full cap, a replica group with a survivor is never failed, and a process that
  died and was **restarted** counts as dead for that call — a new process never
  received the old request.
- **A spawned nats-server is supervised.** If the bus core owns dies, core
  respawns it on the same client port and rewrites `var/nats-url`,
  `var/nats-monitor-url` and `var/nats-pid`, so children re-attach instead of
  staying deaf; three failed attempts end core with a legible non-zero exit.
  An attached or remote bus is never touched, and shutdown never resurrects
  one on purpose.

- A tool result lost with its runner no longer tells the model to "re-run it".
  The dispatch may already have taken effect, so the synthesized result now
  reports an unknown outcome and asks for verification, preferring a re-read
  over re-running a write.

- A failed transcript append stops the turn. The runner reloads committed
  history before accepting another turn rather than skipping the missing write.

- Core refuses to execute tool batches cut off by the model’s output cap and
  lets the model reissue the intended calls once.

- Core timestamps its lifecycle logs and checks `var/logs` at boot and hourly
  for oversized files, retaining one rotated generation. `NIF_LOG_ROTATE_MB`
  controls the per-file threshold; this is not a continuous hard size limit.
- Explicitly selecting the already-default workspace now pins that choice, so a
  later resume cannot silently move it; the existing post-turn immutability
  rule still applies.
- `jev` persists stale or failed shadow jobs with unknown candidates as JSON
  null rather than crashing and entering a supervisor restart loop.
- SQLite refuses an unbound database containing instance-owned rows when it
  cannot establish the owner, rather than serving a misleading empty view.
  Provider lookup now distinguishes a definitive not-found from a registry or
  store failure; busy store reads get a retry rather than a false verdict.
- Cancelling a running turn works again, and a stale idle steer cancellation
  cannot abort the next turn. Worktree isolation preserves explicit human grants;
  opaque write claims follow the actual target tree.
- `read` select tolerates per-target errors and reports scan and output limits
  instead of letting one unreadable file or a large tree hide other matches.
- A multi-part message whose text part is empty is spelled safely on the wire
  instead of reaching a strict OpenAI-compatible provider as `{"type":"text"}`.
  Only empty text parts are rewritten; non-empty text and image parts pass
  through unchanged, an image-only message does not gain a text part, and
  stored history is not mutated.
- **`make setup` installs bubblewrap, and `make doctor` reports the real
  sandbox backend.** A fresh Linux clone got no confinement backend at all —
  `install-native-deps` never asked for `bubblewrap` — so the first conversation
  with a sandbox policy simply refused to run `bash`, with nothing in the
  prerequisite report explaining why. `doctor` now probes the backend the way
  the launcher does (a forbidden operation, not "does the binary exist") and
  prints `bwrap` / `landlock` / `UNAVAILABLE`, pointing at
  `make install-sandbox-profile` when AppArmor is blocking user namespaces on
  Ubuntu 23.10+. macOS reports `n/a` rather than suggesting a brew package for a
  Linux-namespace tool.
- **A strict launch refuses a writes-only backend instead of degrading.**
  Landlock confines writes and leaves reads open, so accepting it for a
  conversation that asked to hide the host meant the one case where read
  confinement matters ran with the host fully readable — visible only in a
  status field. `NIF_SANDBOX_ALLOW_DEGRADED=1` still permits that degradation
  for a *compat* launch, which never promised reads.
- Worktree peer forks inherit the source conversation's provider/model pins
  instead of starting with an empty selection. The pair is snapshotted at birth
  and survives resume; later changes in either conversation remain independent.
  Provider response/echo names are not substituted for selected model IDs.
- Stale stop controls no longer deny `/worktree` and other client tool
  approvals after a cancelled turn. Client tool approvals carry the conversation
  identity, preserving per-conversation grants; live-turn cancellation and
  explicit human denials remain enforced.
- New independent peer forks (including `/worktree add` forks) use `conv-…`
  identifiers instead of the supervised subagent's `agent-…` prefix. Existing
  conversations are not renamed.
- Isolated worktree merge/close calls can lease their own primary checkout via
  the declarative `writes.primary` flag, without widening bash/edit or root
  grants. Peer forks can retire the exact origin-created tree recorded in their
  durable lineage; foreign ownership, dirty-tree and unmerged-work guards remain.
- Canonical transcript writes are create-only: a stale continuation refuses
  rather than overwriting an existing message. Full-kind reads reject malformed
  pages and stalled cursors instead of accepting a partial transcript.
- Conversation header updates use strict reads and compare-and-set retries,
  preserving creation time, title and unrelated metadata across read failures
  and concurrent updates. Header creation is also create-only.
- **Write-path fields declared through `x-harness.writes.paths` are resolved
  against the conversation workspace.** Both string and array forms (including
  `git_commit`'s `paths`) now reach the component resolved, so an isolated
  conversation is no longer refused `E_WRITE_OUTSIDE` for a file inside its own
  tree — the documented `/worktree` merge flow would otherwise have broken for
  every user.
- **An isolated opaque writer outside its tree refuses instead of falling back
  to the primary claim.** `roots: true` narrows to the conversation's own tree
  and answers `E_WRITE_OUTSIDE`; an isolated bash with a cwd inside its tree
  still works.
- **Worktree isolation keeps the human's grants.** Isolation now drops only
  automatically discovered roots, not `/roots add` grants, with the
  conversation's own tree first; `session_info.workspace.writable` uses the same
  rule as the write fence.
- **Sandbox authority checks and the benchmark sandbox map compare resolved
  real paths, not spellings.** A workspace reached through a symlink that
  resolves outside an approved write root is refused, and the map matches an
  entry and a `cwd` that name the same directory differently (a symlinked or
  `/./`-laden spelling used to fail every command with exit 125). A path whose
  tail does not exist yet is compared through its deepest existing ancestor
  instead of raising an unhandled OS error.
- **A catalog registration with no live process is no longer treated as a ready
  runner.** A component killed without `reg.depart` leaves its registration
  behind; core now drops a pid the kernel reports dead, announces the departure
  to peers, and probes liveness at every `ensureRunner` site, so the next
  session call spawns a replacement instead of publishing turns into a subject
  with no subscriber and hanging with no error. A registration naming no pid
  counts as unknown, never dead.

## [0.5.0] — 2026-10-29

Fleet grew from "run a task on another machine" into a real distributed
surface — containers and SSH hosts with Lima replacing Multipass, durable
admission with receipts, an inbox the human can read, and goal-oriented
delegation under an operator-set ceiling. Beside it, every component gained one
discoverable configuration surface, the store learned which instance owns which
document (and how to answer a vector query), and the context manager learned to
elide what a later write superseded rather than compressing everything
indiscriminately.

Underneath: an opt-in Linux shell guard with an honest attestation mechanism
plus an always-available read mask, cooperative write arbitration that cannot
deadlock on its own table size, embeddings end to end, image-carrying tool
results in all three SDKs, and a tool diet (`replace_across`, `read` select
mode, in-turn variable pipelines) that replaces three shell idioms. The synced
client release is **niffler-tui 0.10.0**.

**Compatibility:** Multipass provisioning is gone (re-provision as Lima; SSH
and Incus are unchanged); `store-sqlite` is now cgo and needs
`CGO_ENABLED=1 -tags sqlite_fts5`; config declarations must state `application`
timing; `CLAUDE.md` is no longer auto-loaded (`NIF_SKILLS_BUNDLED_DIR` removed,
foreign-agent/XDG skill directories no longer scanned); a shared TiDB dataset
must set `NIF_INSTANCE_ID` and moves pre-scoping rows only through the
approval-gated `store_claim`. The full list, with the reasoning, is in
[RELEASE-NOTES-v0.5.0.md](RELEASE-NOTES-v0.5.0.md).

- **A provider refusal no longer leaves the human holding the ladder.** When a
  request came back `context-overflow` although admission considered it
  acceptable — the provider reserves the requested completion budget, and its
  real ceiling can be below the window its catalog declares — recovery used to
  conclude "the candidate could not be reduced below the window" and end the
  turn terminally while every message that produced the refusal was still in
  the projection, and a free retry was still available. The advice it printed
  was to run `/compact`: a manual step the harness can take itself. Recovery
  now acts on the refusal's own numbers and in order of what each step costs
  the conversation: it adopts the window the refusal names when that is lower
  than the one held (`window:refusal`, otherwise every later request is
  measured against a limit the provider does not use); it calibrates the
  offset from the prompt count the provider reports (`calib:refusal`); when the
  prompt fits and only the requested completion budget overshot it asks for a
  shorter reply and keeps every message (`reserve:clamped`, via `chat
  {maxTokens}`, which can only lower the provider default); and otherwise it
  runs the ordinary ladder (derivable stub → compaction → trim) against the
  named ceiling and retries the same logical request once
  (`runOverflowFallback`). The terminal error now means what it says — the
  prompt itself is over what the provider accepts even after prune, compaction
  and trim — and names switching to a larger-context model as the remedy.
  Contract fixture: `t_ctxcompact`, "an unexplained refusal does not end the
  turn terminally" (a declared 8000-token window over a real ceiling, with a
  counted completion budget).

- **A client can tell a live turn from a control call by the frame's `turnId`,
  and the wire doc now says so.** `/compact` publishes `context` frames (its
  refusals, and the commit's own `reset:compact`), while the idle lanes publish
  `map` and `diagnostics` — all on the same `ev.session.<id>.>` subjects a
  turn's frames use, all with no turn behind them. A client that treated "an
  activity kind arrived" as "the conversation is mid-turn" latched itself busy
  with no `done` frame coming to clear it; niffler-tui did exactly that and
  needed `/restart` to recover. docs/WIRE.md "Session events" now states the
  rule: a non-empty `turnId` is the frame's own evidence of a running turn, an
  empty/absent one marks a control call or idle lane, and the read-only status
  readback (still answered `busy` mid-turn by `pumpBusyCall`) is the
  confirmation. The one in-turn frame that was missing its `turnId`
  (`drainNotices`' fleet-settled `notice`) now carries it like every other
  frame a turn publishes.
- **A `droid` bench lane, and the `full31` three-way run.** `bench/adapters/droid.mjs`
  drives Factory's Droid CLI per round (`-o stream-json`, `-f` prompt file,
  `-s` session continuation, `--skip-permissions-unsafe`) with the BYOK model
  passed as a per-combo runtime `--settings` file so nothing is written to
  `~/.factory`; usage comes from the final `completion` frame
  (`input_tokens` exclusive of `cache_read_input_tokens`, plus
  `thinking_tokens`), verified against a controlled 2-call round. The
  `full31-syn-ds41-droid` run compared droid / niffler / pi on Synthetic
  DeepSeek V4.1 Flash: **93/93 cells pass, no leaks, every cell in round 1**,
  so the suite is saturated for this model class and the numbers measure
  shape, not capability. Droid's frozen prompt is ~60.4k tokens against
  Niffler's ~3.05k (20× smaller), which it buys back with ~4.4 tool calls per
  assistant message versus 1.2 — round trips 1.9 vs 6.5, uncached input 3.4k
  vs 7.0k, wall clock 30 s vs 29 s: the small prefix and the batching cancel
  out almost exactly on this suite. The one behavioural gap worth acting on:
  droid reads (4.6 `read`/cell, 1.5 `bash`), niffler shells (4.2 `bash`,
  2.0 `read`) with `pwd` 26 / `cd` 20 / `cat` 19 heads — the model routes
  around the direct tools it is told to prefer. Reports in
  `bench/reports/full31-syn-ds41-droid-*`, rationale in
  `docs/research/STEAL-WAVE-2.md`.

- **`scripts/kill-run.sh` no longer kills the whole login session.** Its scan
  for a bench run's processes had lost its scope: the link pattern was
  `-lname "**"` instead of the run directory, and `**` matches every
  `/proc/<pid>/cwd` on the host. The script therefore SIGKILLed every process
  of the invoking user — including `gnome-shell`, `gnome-session-binary` and
  the session bus — which presents as being thrown back to the greeter with
  every application gone and nothing in the journal (no crash, no core, no
  stop job). Because `kill-run.test.mjs` is part of `make test-bench` (and
  `make test`), the ordinary gate could trigger it: both desktop sessions lost
  on 2026-10-29 (12:39 and 13:32) began at the second a `make test-bench` tool
  call was issued. The scan is
  scoped again (`-lname "$target"` and `-lname "$target/*"`), `--list` prints
  the match set without killing anything, an `inside_run` guard re-checks each
  pid's `cwd`/`exe` before it is signalled, and a new contract test asserts the
  match set is exactly the run's own processes — a sibling run and an unrelated
  process in the repository root must not appear. **`make test` no longer
  depends on `test-bench`** (`test: test-server`): a gate that runs with the
  invoking user's session authority must not include host-scoped process
  surgery, however well-tested. Bench coverage stays reachable by name
  (`make test-bench`, and CI runs it as its own step), which is where the new
  scope test runs too.

- **Trusted goal delegation replaces per-assignment profile negotiation.**
  `fleet_task_submit` gains `mode: "delegate"`: a registered `instance` (name or
  32-hex identity, XOR the legacy private `profile` receipt) plus a goal, and
  the worker decides its own steps with its normal capabilities. The worker's
  operator makes one decision per machine —
  `fleet_delegation_set {enabled, tools, roots, maxRounds?, maxCalls?,
  maxTokens?}`, stored as `delegation/settings` and readable with
  `fleet_delegation_get` — which is off when absent and refused **before any
  turn runs**. Omitted tools and budgets take that worker ceiling (a 0 round
  ceiling means the runner's ordinary turn default); a named value may only
  narrow, and a wider one refuses with `task-policy-widened` rather than
  clamping. Control-plane tools and `confinement: "sandbox"` are refused. The
  setting trusts reachability of the private bus/SSH route, not a per-requester
  credential (the envelope's `caller` is self-declared), and a delegated goal
  with `bash` has that machine's ordinary shell authority — including its
  GitHub credentials. `delegationPolicyVersion: 1` is advertised so a requester
  refuses an older peer instead of downgrading to `ask`; every stored
  `taskProfile` and `mode: "unattended"` job keeps its recorded policy verbatim.
  `fleet_task_continue {jobId, requestId, content, close?}` then appends an
  activation to a **settled** delegated goal in the SAME worker conversation,
  with its own admission key. Only the instruction may change: naming `cwd`,
  the machine, tools or any budget refuses, because authority was frozen when
  the goal was admitted. `close: true` closes the goal after a successful turn
  only. Reconciliation now reads the peer's transcript, activity and admission
  by the remote session rather than the job id (a continuation's job id differs
  from its parent's session), and an explicit peer refusal is kept as the job's
  `diagnostic` instead of being discarded as an unknown.

- `fleet_task_result {jobId, offset?, limit?}` now serves the full final prose
  report from the local job cache, not just a bounded summary: `report`,
  `nextOffset`, `hasMore`, `reportBytes` and `reportComplete` beside `summary`.
  Offsets are UTF-8 byte boundaries and `limit` is 4..32768 bytes (default
  8192); reads never contact the peer. A job that cached only a summary (an
  older job) returns `reportComplete: false` with an explicit detail, and a
  capped or ambiguous transcript scan never claims a complete report. Status,
  notices and the inbox still carry only the bounded summary.

- The `llm` component no longer leaves a request over the provider's limit. Its
  output clamp (`fitOutput`) priced the prompt with chars/4, which under-counts
  code-dense history by ~14% — 729,345 provider tokens against a 641k estimate
  on a live 5,246-message conversation with a 1,048,576-token window — so it
  believed it had 88k more headroom than it did, kept the full 393,216-token
  completion budget in place, and the provider refused prompt+completion
  (1,122,561 > 1,048,576). The clamp now measures the prompt through an
  **observed ratio** as well: per provider+model, the ratio between the
  `prompt_tokens` a provider reports and `llm`'s own estimate of the same
  request, applied to the next request's headroom. It converges within one
  round trip, needs no configuration, never shrinks an estimate below chars/4,
  and is sanity-bounded so one mismeasured response cannot poison it.
  Regression: `TestFitOutputUsesObservedProviderRatio`.

- Context recovery now trusts the refusal's own count instead of re-confirming
  the estimate that let the request out. A provider refusal names exactly what
  it counted ("… 1122561 tokens (729345 in the messages, 393216 in the
  completion)"); recovery parses the prompt figure
  (`retry.promptTokensFromOverflow`) and raises the calibration offset before
  the ladder measures anything, reporting `calib:refusal`. Previously it
  re-measured with the same under-reporting proxy, concluded the candidate
  already fit, and declined to resend — ending the turn with
  `context-recovery-required … the candidate could not be reduced below the
  window` while ~200k tokens of droppable history sat in the projection. The
  offset is only ever raised by a refusal. Regressions: `t_retry_unit`'s
  `promptTokensFromOverflow` cases and `t_ctxcompact`'s `refusalCalibrates`
  block, which reproduces the production error against the old behaviour.

- The runner sends a compactor the bounds validation enforces
  (`budget.maxListItems`/`maxFiles`/`maxFieldChars`), and the shipped
  `compaction` component restates them in the summarization instruction as hard
  limits with a merge-and-prioritize rule. A summarizer that was never told the
  cap answered with what the covered span implied — over 32 completed-work items
  on a 5,000-message span — and every escalation was rejected as an *invalid*
  candidate (`checkpoint field "completedWork" must be a bounded list`), so
  `/compact` and the pressure rung both failed on the longest conversations.
  Validation remains the authority; a component that ignores the field fails as
  it did before.

- A component rebuilt in place can spawn children again. `make build` replaces
  the binary while a long-lived component runs; Linux then resolves
  `/proc/self/exe` to `<path> (deleted)`, and `getAppFilename()` returned that
  name verbatim, so every re-exec failed with ENOENT naming a path that never
  existed — silently, because the supervisor's child still looked healthy while
  its subprocesses never started. `fleet` stopped reconciling entirely (jobs sat
  `queued` with `checkedAt: 0`, which reads exactly like an unreachable peer);
  `jev`'s judge subprocess and `git`'s self-recursion guard were affected too
  (the deleted name never matched, so the guard was dead after a rebuild). New
  `selfBinaryPath()` returns `/proc/self/exe` when the on-disk name is stale; it
  deliberately does not strip the suffix, because that name now holds the
  replacement or nothing. Regression: `t_selfbinary`.

- Configuration properties can now be marked `x-config.humanOnly`: readable and
  reportable by a model, but writable only from a human's own conversation or
  from a direct (sessionless) tool call. Approval alone was not enough for a
  field whose meaning is "a human decided this" — the gate prompt reaches
  whoever delegated the task, so one agent's yes could consent on another's
  behalf. The caller is classified from what core owns (the injected
  `__session.session` and its `sessionmeta.parent` lineage record); a subagent
  is refused with `code: "human-only"`, and an unreadable lineage record fails
  closed. An unrestricted `config_reset` is checked against every writable
  property so it cannot clear a gate the narrow check protects. Ordinary
  properties stay editable by a subagent.

- `config_get` reports per-property application timing as `timings` (properties
  whose timing differs from the domain's) and `humanOnly` as a name list, and
  `config_patch` returns `applies` naming when each changed property takes
  effect — so a caller is told "this lands next turn" instead of reading a new
  value back and assuming the behaviour is already live.

- A `.env` is now read only from the harness root — `<root>/.env`, where the
  root is an explicit `NIF_ROOT` or a binary-derived directory that really
  looks like a clone. Previously all three SDKs also honoured a `.env` in the
  current working directory, which is not a trust boundary: the harness is
  routinely launched from inside the repositories it works on, so a committed
  `.env` there could set `NIF_AUTO_APPROVE=1` (approval bypass) or a
  `NIF_NATS_URL` pointing at a bus it controls. Containment alone is not the
  rule either — a conversation workspace or plugin checkout lives inside the
  root, and its `.env` is refused the same way. A refused file is reported on
  stderr instead of being skipped silently, and with no trusted root at all no
  `.env` is loaded (the environment is then the only source). Regressions in
  Nim (`tests/t_dotenv.nim`), Go (`sdk/go/dotenv_test.go`) and TypeScript
  (`sdk/ts/test/dotenv.test.js`), each verified to fail against the old
  behaviour.

- A configuration declaration must now state its `application` timing
  (`immediate` | `next turn` | `next conversation` | `component restart`);
  `config` refuses one that omits it, and both owner helpers take the value as
  a typed argument. There is no silent "immediate" default — that default let
  an owner promise more than it delivered.
- The repository now includes a two-minute animated explainer at
  `website/movie/`, published at `/movie/` by the existing Pages workflow
  (which deploys all of `website/`). Ten scenes, self-contained and offline —
  GSAP is vendored, there is no build step, and the whole film is ~200 KB. The
  narration is data in `narration.js`, shared by the captions and the voice-over;
  the player defaults to `?voice=auto`, using the rendered clips when present
  and falling back to captions when they are not. The published copy commits
  its rendered narration (ten 24 kHz WAV clips, 4.9 MB, plus the duration
  manifest and SRT) so the deployed film plays with sound without a build step.
  The film is not linked from the site index.

- The explainer is usable on a phone. The stage is a fixed 1600x900 box scaled
  by `transform`; centreing was left to the parent grid, which only works while
  the scaled box still fits — on a phone the box overflows, so the start overlay
  (including Play) sat off-screen and the film looked like it had not loaded.
  Portrait now gets a tall logical stage sized from the screen's own aspect plus
  a portrait stylesheet (single-column scenes, a larger caption band, real tap
  targets); landscape and desktop are unchanged.

- The explainer's asset URLs carry a content hash. GitHub Pages answers every
  file with `cache-control: max-age=600`, so after a deploy a phone kept running
  the previous `movie.js` against the new stylesheet — a stale-JS/fresh-CSS mix
  that looks like a broken deploy. `tools/stamp-assets.mjs` rewrites the stamps
  and `--check` fails when one is stale.

- The film's reusable voice-over pipeline lives beside it:
  `tools/render-voiceover.mjs` renders one clip per cue with Piper (the
  default), Kokoro, Coqui XTTS v2 voice cloning, OpenAI, espeak or macOS `say`;
  measures each clip's duration in-process (MP3 frame walk, WAV header — no
  ffprobe); writes the duration manifest and SRT; and re-times each scene from
  the measurement, so re-recording one line shifts only that scene.
  `tools/fetch-piper.sh` and `tools/fetch-kokoro.sh` install local engines
  outside the repository, `tools/play.sh` serves the folder on an OS-assigned
  port and opens it with sound, and `PIPELINE.md` documents the pipeline and
  its invariants for reuse.

- A running turn can be stopped from another process: `session {sessionId,
  stop: true}` publishes the same `__cancel` control a UI sends on the runner's
  steer subject, so a remotely stopped turn behaves exactly like a locally
  stopped one — the flag is raised between rounds, an in-flight tool finishes
  first, and bash kills its command group. The reply reports `stopped:
  "requested"`, never "stopped": publishing to a steer subject succeeds whether
  or not a turn is running, so the caller confirms the outcome from the record.
  Requires a `sessionId` and refuses without one.

- Fleet can cancel active remote work: `fleet_task_cancel` still settles a
  queued task locally without dispatching it, but a dispatched task is now
  stopped on its pinned peer through the new `session {stop: true}` op — the
  same cooperative `__cancel` control a local UI emits, so an in-flight tool
  finishes and the turn ends after it. The reply reports the peer's own
  `peerStatus` (`cancelRequested` plus that status) rather than a bare
  "cancelled"; a job with no peer answer stays uncancelled and says so, and a
  finished task refuses (`not-active`). The human scope reaches this tool too:
  `human: true` may cancel any job this harness submitted. See docs/WIRE.md
  "Session stop".

- A conversation can no longer be wedged by a lost tool result. Message writes
  are best-effort, so a store outage (or a runner killed mid-batch) can leave an
  assistant `tool_calls` entry with no `tool` answer — and strict providers
  re-validate that pairing on every request, so the transcript was permanently
  unusable: the same 400, forever (observed on a 2.6k-message conversation).
  The runner now repairs the PROJECTION once per load: an unanswered call gets
  an honest "[no result was recorded … re-run it]" result, a tool message
  answering no pending call is dropped from the request. Canonical history is
  never rewritten (the store keeps its gap, recall stays honest) and the rule
  is a pure function of that history, so the repaired prefix is byte-stable
  across turns, resumes and forks (prompt cache intact). The repair is recorded
  durably in a new `toolpairrepair` document per conversation — including writes
  that failed *during* a turn, with the id they consumed — and `context_status`
  reports it as `toolPairRepair`. Writes that lose a message are no longer
  silent: the turn records the loss where the next load and a human can see it.

- Fleet has a human inbox: `fleet_task_inbox {peer?, state?, after?, limit?}`
  lists every task this harness submitted as a local, paged read over the
  `fleetjob` kind, so a settled job's verdict (status, bounded summary,
  activation and artifact descriptor) is answerable while the peer is
  unreachable, rebuilt or gone. Detail stays a separate on-demand pull, and
  seen/unread state is client-local: reading the list acknowledges nothing.
  `fleet_task_status`/`fleet_task_result` gained `human: true` for the same
  reason — the owner check separates conversations, and a person at a keyboard
  is not one — which widens *who* may read, not *what* is returned. A real
  transition into `settled` publishes `ev.fleet.settled` (fire-and-forget;
  re-reads never re-emit) so a connected client can alert instead of polling,
  while the job record remains the durable truth. See docs/FLEET-INBOX.md.

- Fleet lifecycle gained its two missing halves: `fleet_vm_start` powers a
  verified Lima VM or Incus container back on (same durable identity guard as
  stop, then waits for the Niffler service to verify), and `fleet_remove`
  forgets a registry entry without touching the peer — it keeps running, keeps
  its receipt file and is never contacted. An ambiguous name refuses,
  `expectRevision` guards a re-provisioned identity, and no tool deletes a
  guest.

- `cli call` honours a tool's declared `x-harness.timeoutMs` instead of a flat
  30 s: core's catalog `components` reply now carries `toolTimeouts` in the same
  round trip, and an explicit `--timeout` still wins. A client timeout says so
  plainly and notes that NATS request/reply cannot cancel work already
  dispatched, so "timed out" is not "failed".
- Agent delegation (`NIF_AGENT_MAX_DEPTH`, `NIF_AGENT_WAKES`) stays in the
  environment: their authoritative enforcement is in core (the dispatch gate and
  the session runner), so a component-level settings domain would change a
  mirror and not the rule.
- Hooks were evaluated for the config surface and are **deliberately excluded**,
  not deferred: a hook command is `sh -c`, and a `config_patch`-writable shell
  command would hand a model arbitrary execution behind an approval prompt that
  describes it far less legibly than the command itself. Same reasoning that
  keeps `NIF_AUTO_APPROVE` in the environment.
- `observe` publishes its capture budgets as the `observe.capture` domain
  (`ring`, `ringBytes`, `entryBytes`, `probeBytes`, `maxProbes`,
  `captureBytes`), so retention can be tuned at runtime.
- Settings changes now propagate by EVENT: `config` publishes
  `ev.config.updated` after every applied change and snapshot owners reload
  from that handler. Polling the store from the idle seam was the earlier
  design and it starved the pump — that seam runs on the main thread, and a
  blocking store read or declaration stalled every other message the component
  owed whenever the store or config component was absent (a supported
  deployment). Declaration is now one short best-effort attempt per tick.
- Reasoning effort gained `none`, `minimal` and `xhigh` (alongside `""`, `low`,
  `medium`, `high`, `max`). `none` is the point: with `reasoning_effort` absent
  a model picks its own default, so "don't think" was previously unreachable;
  `none` and `minimal` are now distinct from empty, which still means the
  provider default. The declared ladder is treated as a preference rather than
  a constraint — measured against Synthetic's own `/models` metadata, one
  alias declares none/low/medium/high yet rejects `max`, while others accept
  values they never declare — so when a provider rejects the *value*, `llm`
  logs `status=effort-rejected` and retries once without the field instead of
  failing the turn. Anything that is not a value rejection propagates
  unchanged.

- A base install no longer needs Node to run the bus-contract gate.
  `make test-server` stopped depending on `test-bench` (the benchmark adapter
  tests), so a stock harness install no longer aborts with
  `node: command not found` before running a single test; `make test` still
  covers both, and CI runs `make test-bench` as its own step. Without Node,
  `make test-bench` skips with a clear message instead of exit 127, and
  `make doctor` reports Node as optional. The suite itself was already pure
  Nim/Go.

- `scripts/server.sh persist <root>` no longer invents a verdict when it cannot
  reach the systemd user manager. `incus shell` (or `su` without a logind
  session) leaves `XDG_RUNTIME_DIR`/`DBUS_SESSION_BUS_ADDRESS` unset, so every
  `systemctl --user` query returned empty and a healthy instance was reported
  as "NOT persistent yet" with instructions to reinstall it. It now probes the
  manager first and reports UNKNOWN (exit 2), naming the two variables that
  fix the shell, and reserves the failure verdict for states it actually
  observed.

- The store can answer "which documents are close to this vector?": `search`
  gained a vector mode (`{kind: "embedding", model, vector, limit?}` →
  `{items: [{id, rev, value, distance}], hasMore, ranked: true, vector: true}`),
  ordered by cosine distance. Embeddings are ordinary documents of kind
  `embedding` (`{model, dimensions, vector, source?, sourceId?}`), so the
  document contract is unchanged — a producer (chunker → `llm.embed` →
  `store.put`) needs no new kind of write. Three correctness rules are pinned
  by tests rather than assumed: `model` and `kind` filter *inside* the search
  (vec0 partition keys), so `k` neighbours come back instead of a
  post-filtered shortfall; `dimensions` must equal `len(vector)` or the write
  is refused `bad-embedding`, because a stored-but-unindexed vector is
  unfindable with no error to explain it; and vectors of different widths live
  in separate indexes (a wrong-width query returned an empty page silently in
  the prototype, which is why the width is structural). The index is derived
  state — `vec0` tables maintained in the write transaction and re-derived
  from `docs` at startup on disagreement, exactly like `docs_fts`. Only the
  sqlite engine implements it; tidb answers `code: "unsupported"` rather than
  running a text search and calling it success.

- `store-sqlite` switched drivers: `modernc.org/sqlite` → `mattn/go-sqlite3`
  with `sqlite-vec` compiled in (`v0.1.7-alpha.2`). The pure-Go driver had no
  extension-loading support at all, so vector search was unreachable by any
  route. The prerequisite is one C compiler — which building Nim already
  requires, and which `make install-native-deps` already installs: mattn
  vendors the SQLite amalgamation and the bindings vendor `sqlite-vec.c`, so
  there is no `libsqlite3-dev`, no runtime `.so`, and no extension loading.
  Measured: 66 s cold build, 0.1–3 s warm, and the existing DSN, migrations
  and `var/store.db` open unchanged (verified against this checkout's 123 MB
  / 17k-document store).

  Two build flags are now load-bearing and live on the target (and in
  `make gotest`): `CGO_ENABLED=1` and `-tags sqlite_fts5` — mattn ships FTS5
  off by default, and the `docs_fts` search index (migration 00002) is built
  on it. `store-sqlite` logs `sqlite-vec <version>` at boot, so a build that
  lost the extension fails loudly instead of silently losing the capability.

  No wire contract changed: `put/get/list/search/del` are untouched, and a
  vector is already storable today (documents are opaque JSON). What this
  unlocked was the query surface — a `vec0` index behind a vector search tool —
  which landed in a follow-up change.

- A conversation's workspace is no longer frozen at the harness root by a
  control call. `session` used to persist `cwd: <entry.workspace>` on the fresh
  path, so a status readback or a model pin created the header with the
  harness-root **default** recorded as if it were a decision — after which the
  workspace was immutable, and reopening that conversation from another
  checkout ran it in the wrong tree with `/workspace` refused. Now only a
  CHOSEN workspace is persisted (an explicit `cwd` from a client or a
  `/workspace` repin, recorded as `cwdPinned`), and a conversation whose
  workspace was never chosen stays repinnable even after turns have run — the
  way out that did not exist. The repin rule lives in one place
  (`core/conversation.nim:repinWorkspace`) and now also applies when the
  conversation is being loaded in the runner for the first time, which is the
  ordinary shape for "I just opened an old conversation": before this, an
  explicit `cwd` on that path was silently ignored. "Pristine" is asked of the
  store rather than of the runner's message list, so a resume cannot look
  pristine, and the `session` status readback reports `cwdPinned` for clients.
  `niffler-tui` shows a never-chosen workspace as such in `/workspace` instead
  of letting the user discover the refusal.

- The store engine's tools declared no `x-harness.writes`, so the dispatch gate
  treated them as **opaque writers** and took a lease on the whole conversation
  workspace for every call. Two consequences, both reported from live use: a
  `store.list` READ was refused by the very conversation that issued it
  (`[E_WRITE_BUSY] <workspace> is being modified by conversation <itself>`, its
  own `bash` holding a root claim), and every document write serialized all
  conversations sharing a checkout. `get`/`list`/`search` now declare
  `effect: "read"` and `put`/`del`/`selftest` declare `writes: {none: true}` —
  the store serializes its own writers, so a filesystem lease was redundant as
  well as misdirected. Both engines (sqlite, tidb) are fixed, and
  `tests/t_locks.nim` now asserts that no `store` tool computes a workspace
  claim.

- A conversation's provider pin can no longer be silently rerouted. Two
  cooperating fixes for the same failure: a registry lookup that failed
  transiently (the `provider` component restarting, the store busy, a
  `--minimal` boot) used to be reported — and, worse, handled — as
  `unknown provider "synthetic" (have: default)`. `llm` now distinguishes
  *the registry did not answer* from *this harness has no such nickname*
  (`classifyProviderReply`), retries the lookup once, and answers a **named**
  provider only by that name: the store record, then the environment table's
  entry of the same name. Core, in turn, no longer swallows a failed turn
  resolution: a pinned conversation whose provider cannot be resolved now ends
  its turn with `cannot resolve this conversation's pinned provider … refusing
  the turn rather than running it against a different provider` instead of
  sending its model to whatever provider was active — which is how one UI's
  provider switch, or a momentary blip, moved every ongoing conversation onto
  another backend. An unpinned conversation still falls back to the active
  provider and `NIF_OPENAI_*` exactly as before, so `--minimal` keeps working.
  `tests/t_provider_pin.nim` pins both halves end to end.

- Embeddings have a producer: a provider record can now name a second,
  optional model in `embedModel` (plus `embedBaseUrl` when vectors are served
  elsewhere), and the hidden `llm` tool `embed` calls `{base}/embeddings`
  with it, returning one vector per input. One `model` field cannot express
  "chat on A, embeddings on B", which is the normal gateway case. The model is
  never guessed — a provider without `embedModel` fails naming
  `provider_add {embedModel: …}` instead of sending a chat model id to
  `/embeddings`, and the `anthropic`/`openai-codex` lanes are refused with the
  Ollama-shim fix named. The capability is visible without a call through
  `llm_resolve.embedModel`, `provider_list`/`provider_get` and
  `NIF_OPENAI_EMBED_MODEL`/`NIF_OPENAI_EMBED_BASE_URL` for the environment
  default.

- `models` gained the matching metadata seam, `x-embed-source`: a plugin
  declares the embed models a provider serves (dimensions, context window) and
  the catalog exposes them in a **separate embedding view** — never in the
  chat catalog, where an embedding model would be a 400 waiting to happen.
  models.dev cannot discover embed models (its `modalities.output` is
  `["text"]` even for `text-embedding-3-large`), so this is the only place
  most of them exist. `models_list`/`models_get`/`models_resolve` read the
  view and mark entries `embedding: true`; `models_list {embed: true|false}`
  filters on it, `models_providers` reports each provider's configured
  `embedModel`, and `models_sources` reports `embedModels`. A departed source
  drops its patch and its models in one step, like a chat source. The
  configured-model half of that was inert on arrival: the catalog is projected
  from the models.dev baseline file and never read provider records, so a
  record's `embedModel` reached neither the embedding view nor
  `models_providers.embedModel` — accepted by `provider_update`, echoed by
  `provider_list`, and reported downstream as `model not found: <id>`. Fixed by
  overlaying every provider record's configured model onto the baseline before
  the projection, which also gives a provider the baseline has never heard of
  (a local llama-server) a listable document;
  `tests/t_embed_chain.nim` drives the real tools end to end instead of
  supplying the field to a fixture. A third defect sat on the same path, one
  component further out: `llm` decided a provider was usable by testing whether
  its credential was non-empty, so a **keyless loopback provider was reported
  as `unknown provider`** — refuting, at the routing boundary, the keyless-local
  registration the provider component had just been taught to accept. The key
  field is `omitempty` and an empty key is legitimate for a local llama-server,
  so `provider_get` now states `hasKey` (the provider component's own
  `hasCredential` verdict) and `llm` trusts it rather than re-deriving the
  loopback rule in a second place. `tests/t_embed_chain.nim` covers the whole
  chain — stored record, catalog view, `models_providers`, and routing — and
  `docs/research/LOCAL-EMBEDDINGS.md` §8 measures the local install it enables
  (llama.cpp + Q4_K_M GGUF = 107 MB, no daemon, 768 dims, verified end to end).

- The resident user service now uses `Restart=always`. `Restart=on-failure`
  left a persistent instance stopped after a clean exit or SIGTERM (treated as
  a clean termination by systemd). Crashes and OOM kills were already covered
  by `on-failure`; the change also covers clean exits. An explicit
  `server.sh stop` still sticks. `tests/t_server.nim` pins the policy, and the
  manual names the three independent requirements for a reachable resident
  instance (guest autostart, linger, enabled unit) plus the explicit unit
  refresh a `server.sh` change requires.

- `scripts/server.sh persist <root>` is that readiness report: it checks the
  installed unit against the checkout that should own it, enable/active state,
  the restart policy and linger, names the fix for each failure, and exits
  non-zero while anything is unproven. Host boot policy is reported as what it
  is, never claimed as verified from inside the guest.

- `scripts/server.sh refresh <root>` is how a changed unit contract reaches an
  existing instance. `install` refuses a unit it did not just render (that is
  what stops a foreign service being inherited), which previously stranded every
  already-provisioned guest the moment `render()` changed — the only way forward
  was to hand-delete the unit. `refresh` proves the file is ours, stops the old
  process, rewrites and re-enables, and never starts; `fleet_update` uses it in
  place of `install`.

- `fleet_install` launches Incus containers with `boot.autostart=true` and
  repairs an adopted container to the same policy. A container that never starts
  runs no systemd, so the user unit and linger behind it were meaningless after a
  host reboot: the instance vanished while its `var/nats-url` kept advertising a
  dead bus. Lima has no per-VM equivalent (macOS `limactl autostart`, a host unit
  on Linux), so that is reported, not faked. The bundled `niffler-harness` skill
  gained the matching procedure, so an agent asked to make a remote instance
  "always running" does it correctly instead of guessing.

- Fleet transport waits now service NATS protocol traffic without running other
  handlers re-entrantly. Long installs could finish and save a verified receipt
  after the bus had disconnected the idle-looking component, losing the reply.
  Install/update/lifecycle and delegation-worker transports share the fix; a
  fast-heartbeat bus regression includes an unserviced negative control.
- `lsp` publishes its warm-start budgets as the `lsp.warm` domain (`warmMax`,
  `warmCheap`, `warmTotal`), so the number of pre-started language servers can
  be tuned at runtime — including to 0 on a small machine. Its server registry
  stays `lsp_registry` (already data, already approval-gated) rather than being
  duplicated.
- `models` publishes its catalog refresh policy as the `models.refresh` domain
  (`offline`, `cacheTtlSeconds`, `refreshIntervalSeconds`), so an operator can
  take the catalog offline or change its freshness without editing files. New
  Go owner helper `sdk/go/configowner.go` mirrors the Nim one, so owners in
  either SDK follow the same protocol. `NIF_MODELS_*` keeps working as the
  migration path.
- `logfile` publishes its retention and scan limits as the `logfile.retention`
  domain (`maxBytes`, `keep`, `maxFiles`, `scanBytes`, `directoryEntries`).
  Values are read from a snapshot refreshed on the idle seam, so the rotation
  code needs no component handle and a change lands within one tick.
  `NIF_LOGFILE_*` keeps working as the migration path. The captured subject set
  stays a boot-time variable: it is a subscription, not a value.
- `fetch` publishes its network settings as the `fetch.network` domain
  (`allowPrivate`, `extractor`), so the private-destination opt-in can be
  granted and revoked through `config` without a restart. `NIF_FETCH_ALLOW_PRIVATE`
  and `NIF_TRAFILATURA` keep working as the migration path.
- `repomap` publishes its publication gates as the `repomap.gates` configuration
  domain (`autoAppend`, `minCensus`, `minBytes`, `minSymbols`, `minFiles`), so
  they can be read and changed through the `config` surface without a restart.
  The `NIF_REPOMAP_*` variables keep working as the migration path, with a
  stored value winning over the environment. New wire-free owner helper
  `sdk/niffler/configowner.nim`.

- New optional `config` component: the one discoverable configuration surface.
  Components declare a domain (JSON Schema subset + per-property metadata) and
  keep owning their own store document; `config_list`/`config_get` discover
  values, defaults, revisions and schemas (secrets redacted), while
  `config_patch`/`config_reset` validate and forward to the OWNER's tool under
  approval. Nothing is written on an owner's behalf, no value enters a prompt
  prefix, and an unenforceable declaration is refused rather than ignored.

- Fleet verified routes live in the store (kind `fleetinstance`, keyed by stable
  instance identity) with `fleet_instances` and `fleet_instance_import`; install
  and update record them after live identity verification. The registry grants
  no authority — actions still verify identity and take an explicit profile.

- Store engines add an `instances` metadata table and hidden validated
  registration/listing tools, preserving first-seen timestamps on refresh.
  Core checkpoints its persistent identity at boot; failures warn and do not
  block startup. This is registry infrastructure only: document isolation and fleet registry
  migration are not yet active. Staged document ownership migrations preserve
  legacy rows. Store processes now bind their owner once at open; SQLite adopts
  its own pre-scoping rows exactly once and refuses a different identity, while
  a shared TiDB dataset never adopts them implicitly. Pre-scoping rows are moved
  by an explicit, approval-gated `store_claim` (dry run by default, refuses
  collisions, bounded batches).

- Skill discovery now resolves workspace `.agents/skills`, user
  `~/.agents/skills`, then bundled skills. Project install/removal uses the
  conversation workspace; foreign-agent/XDG directories are no longer scanned.
  Removed `NIF_SKILLS_BUNDLED_DIR`; compiled fallback tests use a build fixture.

- Instruction discovery now uses AGENTS files only, at conversation birth and
  during lazy subdirectory reads. `CLAUDE.md`/`CLAUDE.MD` are no longer loaded
  automatically; existing persisted system prompts remain unchanged.

- Replace supported Multipass transport with native Lima provisioning/relay; preserve SSH and Incus. Old Multipass profiles explicitly require new verified Lima receipts. Digest-pinned Ubuntu images, no host mounts or credential forwarding; real Lima smoke pending authorization.


### Added

- **Reasoning effort accepts `none`, `minimal` and `xhigh`, and degrades
  instead of failing.** The ladder was guessed separately in core's session
  enum, the TUI's shift-tab cycle and the web UI, and `none` was missing — so
  "don't think" was unreachable, while an absent field silently meant "provider
  default". The two are now distinct: an empty value still asks for the
  provider's default, `none` asks for no reasoning at all. Provider-declared
  ladders proved untrustworthy in both directions (one alias rejects `max` with
  400, others accept values they never declare), so a rejected effort *value*
  is logged as `status=effort-rejected` and retried once without the field;
  anything that is not a value rejection propagates unchanged.

- **`make install-tools` installs the GitHub CLI, and the manual documents the
  token it needs.** `gh` gets its own toolkit entry (the binary alone does
  nothing) and `make doctor` checks it. The new manual section explains that
  SSH authenticating git does not authenticate `gh`'s REST calls, where a token
  belongs (`~/.config/gh/hosts.yml`, 0600, outside any checkout — not the
  harness root's `.env`), and that a fine-grained PAT cannot write to another
  user's personal repository, where a classic `repo` token or a GitHub App is
  required. It also records that a branch-pinned plugin install stays on the
  branch: `plugin_update` deliberately does not move it to a release, so
  adopting one means `plugin_remove` + `plugin_install {version}`.

- **`make install-tools` gains trafilatura, so `fetch` gets better HTML.**
  The `fetch` component already shells out to the trafilatura CLI for HTML
  extraction and falls back to its built-in extractor when it is missing, so
  the result is better but never required. It is not distributed as a package,
  so the toolkit entry installs it as an isolated Python CLI, preferring `uv`,
  then `pipx`, then `pip --user`. The prompt is `[Y/n]` on a terminal only and
  never appears in a non-interactive run unless `WITH_TRAFILATURA=1` asks for
  it, so a build is never blocked on a question nobody can answer.

- **Async post-edit diagnostics got a real budget.** The LSP component's
  edit-triggered check waited 8s for a server's `publishDiagnostics` push —
  routinely too short for a cold or loaded language server, so the check was
  spent and discarded. It now waits 20s. Editing is unaffected (submission is
  still an immediate queue ack; `t_edit_lsp_slow` pins that), and a direct
  `lsp diagnostics` query still has its own 60s budget.

- Unattended Fleet coding tasks (F2, experimental, `docs/WIRE.md` "Task
  policy"): a task can run ordinary coding tools without approval prompts,
  inside authority that the worker operator's `taskprofile` and an exact
  per-task human grant define together. The intersection is resolved on the
  worker **before any tool runs**, persisted in the conversation header and
  stated in the admission receipt; a caller can only narrow the operator's
  ceiling, and asking for more is refused with the reason instead of silently
  clamped. Unattended authority stays off until a profile exists, and a refusal
  is explicit — no task starts in `ask` mode waiting for a human who is not
  attached, and `NIF_AUTO_APPROVE` is never set on the peer. Control-plane tools
  are never granted in any mode, on either side of the wire, matched on
  callable names (`build`, not just `builder`) and family prefixes; the worker
  also audits its **own** catalog, so a tool it does not serve — or one carrying
  `hidden`/`runner`/`sessionContext`/`noSpawn` — refuses by schema rather than
  by name. The honest limit is reported, not hidden: the notice says `unconfined
  worker`, and a profile claiming sandboxed confinement is refused because this
  harness enforces none for delegated work yet. New operator tools:
  `task_profile_set`/`task_profile_list`/`task_profile_remove`.

  Task authority is scoped to the activation it was admitted under, and that is
  enforced three ways: a different `task` grant on an existing task conversation
  refuses (`task-policy-immutable`); a content-only turn, image turn or wake
  refuses (`task-policy-continuation-required`) even after the operator deletes
  the profile, so a stored policy is never standing permission to run more work;
  and an exact admission retry returns the existing receipt without executing or
  reauthorizing anything. The requester hashes the approved authority into the
  job before dispatch and the worker recomputes it, refusing a grant that
  changed in between (`task-policy-grant-mismatch`). The shared contracts moved
  to `sdk/niffler/{admission,taskpolicy,canonicaljson}.nim` so a component can
  enforce the same wire contract without importing core.

  A coding task now returns the **change**, not a description of it
  (`sdk/niffler/codingartifact.nim`, `docs/WIRE.md` "Coding task artifact"):
  the receipt carries the base revision captured at admission, the commit the
  task produced, whether that commit is built on the approved base, the
  diffstat, dirty/untracked state, and the verification commands that ran with
  their exit status — surfaced in the requester's notice as a structured
  `artifact` plus a one-line summary. A task that commits nothing says
  `no commit`; one that rewrote its base says `NOT built on the approved base`;
  a failing test command is surfaced either way. The notice carries a **link to
  the commit** (derived from the checkout's `origin`; no link at all when there
  is nothing browseable) and only a file count — a diff pasted into a terminal
  is noise, a URL is something a reviewer can open. It never claims the change
  is correct — that stays a human review — but the report is now checkable
  against something real.

  Read-only tasks remain the default (`mode` is opt-in), and this is still an
  experimental slice — see the blocker list in `docs/FLEET.md`. Not yet
  implemented: push authority (a task can commit, but a profile cannot yet say
  where it may push), scoped artifact retrieval (the receipt names the commit;
  fetching its bytes is F4), workspace isolation, a runtime deadline, fresh-grant
  continuation, in-flight revocation, and a human UI for profiles or grants.

- Durable Fleet task admission (F1, `docs/WIRE.md` "Durable task admission"):
  a delegated turn now carries a requester-chosen idempotency key, and the
  worker records it with the normalized birth settings and their SHA-256
  digest *before* appending the message or calling a provider. An exact retry
  returns the existing acceptance or terminal receipt and runs nothing; the
  same key with different work is refused; a record left `running` refuses
  instead of guessing. The terminal receipt is bound to the activation
  (turnId, outcome, usage, reply digest) and states whether the transcript was
  durably committed — a turn whose writes failed stays unknown. Peers advertise
  `admissionPolicyVersion` and are refused before dispatch without it, so
  `fleet` can reconcile a lost reply instead of replaying work. New read-only
  surfaces: hidden `admission_get {session,key}` on the worker and
  `fleet_task_receipt {jobId}` on the requester; neither starts or resumes
  anything. Session refusals keep their own code (`admission-conflict`,
  `-busy`, `-unconfirmed`, `-invalid`, `-unsupported`) instead of a generic
  runner error. Opt-in per call: ordinary turns are unchanged.

- Image capability gating: `llm_resolve` reports whether the resolved model
  can be SENT image parts (`vision`/`visionSource`, from the catalog's
  `modalities.input`), echoed in the turn status frame. A text-only model gets
  every image elided to the honest text marker instead of a request its
  provider would reject — a rejection costs the whole conversation, not the
  turn. Unknown capability is never read as "no images"; the rule is also
  re-applied at the start of a turn, since a resumed conversation materialized
  its images before any capability was known. The test-only mock enforces
  text-only for real, so a passing turn is proof no image part was sent.

- Tool-produced images (`docs/WIRE.md` "Tool results"): a tool result may carry
  an `images` array beside `text`, so a component can return something the
  model *sees* rather than reads. Core owns the bound — byte-sniffed MIME
  allowlist, 4 images and 4 MB per result, storage as attachment documents
  under the tool message, and the same newest-first budget and projection rule
  a dropped image uses. A malformed or oversized array never fails a turn: the
  refusal is appended to the tool's own text, and an over-limit file is
  reported rather than silently downscaled. `edit`'s `read` answers an image
  path with the image plus a caption (file, format, size, dimensions) instead
  of the `E_NOT_TEXT … looks binary` refusal — no new tool, so nothing is added
  to a conversation's frozen toolset. Images are append-only history, so the
  frozen prefix is untouched; a resumed conversation rebuilds the same
  projection, and eliding a result drops its refs with its text.

- Fleet task delegation (experimental, read-only): `fleet_task_submit`
  delegates one bounded investigation to a conversation on a pinned peer,
  with an explicit read-only tool allowlist and round/call/token budgets;
  `fleet_task_status`/`fleet_task_result` read the durable local pointer and a
  cached bounded report, and `fleet_task_cancel` cancels a queued task locally
  or asks the peer to stop dispatched work (see above).
  An unknown transport outcome is never replayed, and unreachable is never
  reported as failed or successful. Completion is pushed, not polled: a
  `fleet-settled` notice is appended to the requester's history (deduplicated
  against canonical history across runner restarts) and wakes an idle
  requester within the existing wake budget. Store `put` gained
  `expectRev: -1` (create-only) so a job record cannot be claimed twice. The
  slice deliberately permits no shell, orchestration, store tools or
  inherited auto approvals; the remote report is the worker's claim, not a
  factual success verdict.

- Native unprivileged Incus Fleet containers and optional SSH management hosts
  for Incus/Multipass, route-bound private receipts, ordinary-user guest execution,
  explicit guest linger and temporary installer sudo cleanup. Updates now stop/start
  the scoped service so the verified revision is actually running. Update
  verification handles abbreviated catalog hashes and independently checks the
  full checkout SHA, including no-op detection.
- Read-only `context_status` core tool reports one conversation's stored
  context health without mutating it: window, last-persisted usage, the shared
  warn/trim thresholds and output reserve, the lossy-trim watermark
  (`trimThrough`) with structured loss attribution and a canonical recall ref,
  the installed projection's coverage, and retained compaction-input metadata
  (presence is not a retryability verdict). During a session turn an omitted
  `sessionId` inspects the current conversation. Threshold arithmetic is shared
  with admission so the reported lines are the numbers admission acts on.


- Human completion reconciliation: hidden read-only `activity_list` pages the
  latest durable completion per conversation; `ev.activity` pushes confirmed
  receipts with per-session sequences. Human unread state stays client-local,
  separate from agent notice acknowledgements; reconnect cursors are session
  IDs, not unsafe cross-runner timestamp watermarks. Persistence/crash gaps
  remain explicitly unknown, never fabricated success.

- Resident-instance identity, scoped Linux user-service lifecycle, birth-time
  agent/persona definitions with compatible toolset naming, opt-in heartbeat,
  and durable background-process completion delivery.
- `make setup` now installs **ripgrep** (via the new filtered
  `make install-tools-rg`, which runs just that entry of the CLI-toolkit
  table). The `grep`/`files` tools stay optional-grade — they report exit 127
  with an install hint without it — but the bus-contract suite's grep,
  readscope and parallel tests shell out to `rg`, so a green `make test` must
  not depend on an optional extra. `make doctor` lists it as a checked tool.
- Our own `nats-server` (components/nats, built into `var/bin`) is now the
  ONLY bus anywhere: the test helpers, `tests/cli.nim` and `t_observe`'s
  mini-root all resolve it from `var/bin` and fail loudly if it is missing,
  instead of falling back to a `nats-server` on `PATH`. CI no longer
  `go install`s an external one. External-binary fallbacks meant the suite
  could silently test a bus no user runs — and failed with a confusing
  "did not publish a client port" wherever `PATH` had none.
- `NIF_APPROVALS_DEFAULT` — the instance's DEFAULT gate mode for conversations
  nobody has decided about, so a resident or remote harness can work
  unattended. It is a FALLBACK, not a bypass: an explicit `/approvals ask`
  still gates that one conversation and clearing returns to the default, which
  makes it the right knob where `NIF_AUTO_APPROVE=1` is unsatisfiable (it is
  consulted first and swallows the override). `scripts/server.sh` renders it
  as `auto` for the persistent user service, keeping `NIF_AUTO_APPROVE=0`. An
  explicit `ask` and "never decided" are now stored distinctly in the
  conversation header (`approvals`).
- `NIF_APPROVALS_DEFAULT` now also decides a **direct, context-free** core
  call — no conversation at all, as when `plugins` calls `core.spawn` for a
  `plugin_install`. Core's own gate has no session, caller or gate mode to
  consult there, so the instance default is the only authority left; without
  it a detached resident instance refused its own `core.spawn` ("spawn needs a
  human but no interactive client is attached") and could never install a
  plugin — it could not extend itself, which is the architecture's own
  validation criterion. A conversation's mode still wins wherever one exists,
  so `/approvals ask` stays authoritative for agent-initiated work.
- Optional Nim `fleet` provisioning component with approval-gated SSH/Multipass
  install/adopt and lifecycle tools, pinned private receipts and native transport
  contracts. Replaces the interim Python helper and Python tests. Multipass TUI
  connections use native `cli relay`; no Python interpreter is needed for Fleet.
  Matching TUI code ships separately; cross-instance delegation remains planned.
- `fleet_update` and ref resolution for `fleet_install.revision`: an install or
  adopt rerun still never updates, while update is its own approval-gated action
  that verifies identity first, refuses unrelated or locally-modified checkouts,
  rebuilds in place with `make build` (never `bootstrap.sh`), restarts the service
  and advances the receipt's pinned revision only after the updated instance
  verifies. A `main`/`v0.4.0` style ref resolves to a pinned commit before any
  remote write, so the receipt still proves exactly what is installed.
- **`replace_across` and `read` select mode turn two `bash` idioms into
  structured calls.** From Pi's bash corpus (124 sessions, 373 commands), the
  two shapes a model shells out for are `sed -i 's/A/B/g' f*.go` with a leftover
  check, and grep-then-cat to locate and fetch a region. `replace_across` is a
  literal `s///g` over a file set (`paths` and/or `glob`, `**/*.go` recursive,
  at most 12 files): rules apply in order like a sed pipeline, `word: true`
  keeps a change inside a `\b` span, and it counts every match before writing
  anything — so a zero total refuses with `E_NO_MATCH` instead of sed's silent
  "success" on a typo, while zero-match files pass and are named in the reply.
  Per-file counts, per-file undo entries, per-file observe state and a diff
  preview of the first change come back with it; the counting phase is the dry
  run, so there is no dry-run round trip. `read` accepts
  `select: [{glob|path, pattern, word?, context?, max?}]` — locate and fetch in
  one call, with line-based grep semantics, verbatim hit regions (±context,
  merged when close) ready to paste into `old_string`, and no line numbers.
  Omitting `pattern` lists the matched paths (`find`/`ls`), and per-file rows
  keep zero-hit files. Mixed content and select items are refused as a shape
  error.
- **In-turn tool pipelines: `save_as` captures a field, `resolve_vars`
  substitutes `$name`.** A batched call can now feed a later one without a
  round trip through the model. `save_as: "name"` (default field `text`) or
  `save_as: {name, from: "items.0.content"}` captures a response field, and an
  explicit `resolve_vars: true` substitutes `$name` in that call's arguments.
  Calls without the directives are never scanned, so `$HOME`, sed expressions,
  shell syntax and source code stay byte-for-byte literal. Pipeline calls leave
  the parallel wave and run on the serial spine in message order; the runner
  resolves a private dispatch copy, so raw tool-call arguments stay in history
  for strict providers while approvals see real values. Captured values live in
  the conversation header (never the prompt or the frozen prefix), persist at
  capture time, and replace the tool result with a small receipt so an
  intermediate payload does not flood the model's context. Failures are loud:
  `E_NO_VAR`, `E_VAR_TYPE`, `E_VAR_RACE`, `E_VAR_FULL` and
  `E_NO_VAR_SUPPORT`. `read`, `edit`, `replace_across` and `write` declare both
  directives in their schemas, so a model can discover them.
- **The human can grant extra conversation roots.** Write arbitration fences
  every claim to the conversation's workspace set, and that set only ever came
  from git discovery: a legitimate write to a sibling checkout refused with
  `E_WRITE_OUTSIDE` had no remedy, because `addWorkspaceRoot` and
  `removeWorkspaceRoot` existed but nothing called them.
  `session {roots: {add: [...], remove: [...]}}` is that control
  (content-less, like the other conversation controls), so Niffler can propose
  a path and only the human's call grants it. The grant feeds
  `workspaceRootsFor`, the one helper the write fence, the private
  `__workspace` context and every path-taking tool already consult, so `write`
  cannot be allowed while its lock is still refused. Grants persist to their
  own store document (kind `grantedroot`) rather than the best-effort
  conversation header — a store failure refuses the grant instead of activating
  a policy that would not survive a restart. Relative paths, nonexistent
  directories, `/` and the primary workspace are refused; removing something
  never granted is a no-op, so the control stays usable. The path cache key
  includes the granted roots, so a grant or revocation takes effect on the next
  call, and a turn already in flight keeps the set it started with.
- **`NIF_INSTANCE_ID` names the instance that owns documents.** The store binds
  its owner once at startup and never takes it from a tool argument:
  `NIF_INSTANCE_ID` if set, else `$NIF_ROOT/var/instance-id`; with neither it
  serves the legacy owner `''`, which is single-instance/test only. Required
  for every instance on a shared TiDB cluster and recommended where the root is
  not persistent; never copy it between instances.

### Fixed

- **The TiDB store engine can boot again.** Migration 3 used `ALTER TABLE
  docs DROP PRIMARY KEY, ADD PRIMARY KEY(...)`, which TiDB v5.0 and later
  refuse for a clustered index (Error 8200), so `store-tidb` failed in
  `openStore` on every start and could never run its suite. The migration is
  now an idempotent table rebuild — add `instance_id`, copy, one atomic
  `RENAME TABLE` — that also converges on a database left half-applied by the
  old file and preserves any owners already recorded instead of resetting them.
  Running the live suite against a real TiDB surfaced three test defects, now
  fixed: a nil-JSON iteration over the engine's explicit "unsupported" vector
  refusal, a sqlite-only ranked-paging shape asserted on an unranked engine,
  and a binding test that asserted the opposite of instance isolation.

- **The lock and config write tools are not offered to models.** `lock_acquire`
  and `lock_release` declared `effect: write` but not `hidden`, so their
  schemas sat in every conversation's frozen toolset — and a model could take
  a lease over another conversation's paths with any `sessionId`, denying its
  writes. Both are hidden now, and `lock_status`, `config_patch` and
  `config_reset` are `onDemand` rather than prefixed. A conversation frozen
  before a tool became hidden still advertises it; that call now reports the
  harness-machinery refusal instead of blaming a session allowlist.

- **`make build` works on a cold Go module cache again.** The sqlite-vec header
  lookup ran `go list -m -f={{.Dir}}` before anything had fetched
  `mattn/go-sqlite3`; for a module that `go.mod` names but nobody has
  downloaded, that prints an empty `Dir` and still exits 0, so the build died
  with `store-sqlite: cannot locate mattn/go-sqlite3` a moment before the
  compile that would have fetched it. A fresh CI runner restores no module
  cache (there is no `go.sum` at the repo root), so every run since `901b6e3`
  failed in `make build` before a test ran — the bus-contract gate was dark and
  PR CI carried no signal. The target now runs
  `go mod download github.com/mattn/go-sqlite3` before the lookup; verified
  with an empty `GOMODCACHE`, and `make build`, `make test-store` and
  `make gotest` pass warm.

- **A stopped write releases its workspace claim.** Stopping a long-running
  write ended the turn but left its lease live for the transport timeout plus
  60s (ten minutes at minimum), so the conversation could not retry its own
  file and every other conversation was locked out of a write that had already
  stopped. Cancellation now releases the claim once the callee's terminal reply
  proves the writer stopped; a transport timeout still retains it, because the
  callee may still be running with nobody waiting. `lock_acquire` also
  supersedes a stale claim that belongs to the calling conversation — never a
  foreign one — before the conflict check, covering abandoned waits and
  runners that died between dispatch and release. Only the caller's own
  overlapping claims are superseded; a disjoint claim stays guarded.

- **`scripts/server.sh persist` reports UNKNOWN instead of inventing a
  verdict.** A user-manager query needs the session bus; from `incus shell` or
  `su` without a logind session, every `systemctl --user` call fails and the
  empty answers were read as disabled/inactive — so a healthy persistent
  instance was reported as "NOT persistent yet" with instructions to reinstall
  it. `persist` now probes the manager first and returns UNKNOWN (exit 2)
  naming `XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS`, reserving the
  failure verdict for what it actually observed.

- **The default store builds without a system SQLite header.** The cgo +
  sqlite-vec switch made `sqlite-vec.h` include `sqlite3.h`, while
  mattn/go-sqlite3 ships the amalgamation as `sqlite3-binding.h` — so a fresh
  clone without libsqlite3-dev could not build `store-sqlite` at all, despite
  the target claiming a C compiler was the only prerequisite. The build now
  points cgo at mattn's own vendored header (resolved through `go list -m`, so
  it follows go.mod), keeping the extension and the linked SQLite at the same
  version instead of compiling against the system's; `make gotest` uses the
  same shim.

- **An admitted Fleet task's workspace cannot be repinned.** A task now records
  its directory as a pinned decision (`cwdPinned`) together with its policy.
  Previously a bare `cwd` control call with no content or grant reached the
  repin path and could move an admitted task's workspace away from the
  directory a human approved — worst when that workspace was the harness root,
  which the older heuristic read as never chosen. A control call is now
  refused with `immutable`; a task that needs another directory is a new task.

- Fleet verifies that the Incus storage pool actually enforces the requested
  root-disk limit before creating a container. Incus records `root,size=` on
  every backend, but only `btrfs`, `zfs` and `lvm` enforce it — and `dir` only
  where the filesystem is mounted with project quotas (`prjquota`/`pquota`). A
  `dir` pool on plain ext4 handed the guest the whole host filesystem while the
  receipt claimed a bounded disk; install now refuses before launch and names
  the fix. The manual and harness skill also record the bridge-scoped
  `iptables` FORWARD exception a Docker host needs for bridged Incus egress
  (Docker's legacy `FORWARD DROP` shadows Incus's nftables rules).

- The Go component SDK honours `NIF_NATS_DIAL_TIMEOUT` (seconds, default 15)
  for the initial NATS handshake and reattach. `nats.go`'s 2-second default
  failed a relayed bus (`ssh … incus exec … cli relay`, SSH port-forward),
  which needs roughly 3 seconds or more before the INFO line arrives, so those
  clients reported an unreachable harness while direct local connections were
  fine.

- Empty tool results no longer wedge strict OpenAI-compatible providers with
  a malformed text part. The LLM adapter sends an explicit empty-message marker
  on both streaming and non-streaming requests, including replayed history,
  without rewriting stored messages.

- A transient compaction failure no longer costs history silently. The fallback
  ladder replays a failed replaceable compactor **once** (announced as
  `compact:retry`) when its outcome kept the verified snapshot — a dispatch
  error or timeout, i.e. a failure that says nothing about the history. A
  decline, an invalid candidate or an absent component stays a verdict and is
  never retried. Measured case: one component error before any LLM call made the
  ladder trim 1402 messages while an intact, replayable snapshot sat in the
  store; replayed by hand it produced a valid candidate in 42s.
- The stub rung gains a second, opt-in tier: results whose producing tool
  declares `x-harness.derivable` may be elided too, but only at the trim line
  (where the next rung would delete whole turns) and only where the component
  opted in. `derivable` is deliberately a declaration, not an inference from
  `effect: read` — `effect` answers "is this safe to schedule concurrently?",
  `derivable` answers "may the model lose this body and get it back?", and the
  two disagree where it matters (`bash` is a write effect whose output is
  re-runnable; a read-effect tool may return something no second call
  reproduces). Opted in so far: `read`, `grep`, `files`, `repo_map`, `lsp`,
  `bash`. Measured on the incident's conversation the two tiers plus prune cover
  the ~230k-token reduction it needed (~145k + ~52k + ~128k) while every write
  result stays.
- Tool results superseded by a later write are elided before anything is
  summarized or trimmed (tier-1 stub, part of the lossless prune rung). A read
  whose declared file a later `edit`/`write`/`replace_across` changed is not
  just reclaimable but **stale** — the model may reason from a version that no
  longer exists — and one `context_recall` away. It needs no configuration: the
  rules come from `x-harness.effect` (re-obtainable), `workspace.pathFields`
  (the paths a read named) and `writes.paths` (what a call changed). Write
  results, undetermined calls and the last few messages are never touched.
  Measured on the incident's conversation this alone is 104 results / ~52k
  tokens of the ~230k needed, costing no user turns; eliding tool results
  wholesale would have covered ~265k and kept 746 more messages than the floor
  trim did (that is tier 2, not yet implemented).
- A lossy trim now cuts **proportionally**. The rung used to jump straight to
  its structural floor (keep only the newest user request) in one indivisible
  step, so whichever turn happened to be the boundary decided the cut — one step
  between "trim a little" and "discard almost everything". On the live case the
  projection was ~698k tokens against a 458,752 target: the floor dropped 1408
  messages and kept 525 at 279,202 tokens, landing 179,550 tokens below the line
  it had to reach, while the measured cut drops through seq 708 and keeps 1271
  messages at 458,196 tokens — **746 more messages retained** (+142%). `reset:trim`
  now carries `proportional: true` for such a cut; the boundary is snapped to a
  user turn so tool-call pairs stay whole, and a cut that would save under 5% of
  the budget is skipped rather than paying a prompt-cache rebuild for nothing.
- Lossy trims are attributed. The omission notice names the failed compaction
  route and carries a `context_recall` pointer to the first dropped canonical
  id; `compactFailures`/`compactReason` persist in the conversation header
  beside `trimThrough`, so a restart rebuilds the same notice instead of a
  range-honest one with no explanation. A later commit clears the pair, and
  `compactFailures == 0` renders exactly the previous notice.

- `make clean` now deletes only binaries and compiler caches, never the store,
  benchmark results, logs, plugins or agent-built sources. Added an isolated
  cleanup regression contract. Grouped Make help by purpose, with explicit
  `stop`, `stop-all`, `build-release` and `test-go` names; old names still work.

- LSP server disposal now reaps the child after SIGKILL before closing its
  handles. Unreaped server PIDs stayed visible to grandchild client-PID
  watchdogs, leaking nimsuggest processes after timeouts and LRU eviction.
  Linux regression coverage checks eviction while LSP remains alive and
  shutdown of all remaining servers on an isolated test bus.

### Changed

- **`make test-server` no longer requires Node.** It pulled in `test-bench` for
  the benchmark-adapter tests, so a stock harness install without Node aborted
  the whole bus-contract gate with `node: command not found` before running a
  single contract test. The Nim/Go suite is the contract gate and no longer
  depends on it; `make test` still covers both, CI runs `test-bench` as its own
  step, and `make test-bench` now skips with a clear message instead of exiting
  127. `make doctor` calls Node optional and says what it is for.

- **The website lays out cleanly on phones.** The nav splits into links and
  actions that wrap or scroll instead of overflowing; the hero install command
  gains a copy button beside a primary Install button; the wide benchmark
  tables and the architecture diagram scroll inside their own frames (with a
  scroll hint on small screens) rather than pushing the whole page sideways;
  and `prefers-reduced-motion` turns off the new smooth scrolling.
- **The ranked `search` lane indexes message reasoning too.** The FTS lane
  indexed `value.content` only, while the recall component's grep fallback
  matches the whole message JSON — so "what did I consider and reject" was
  findable on one lane and not the other. `value.reasoning` is now indexed
  beside content under the same 16KB per-document cap; `docs/WIRE.md`'s
  store contract is updated to match.
- **The test suite defaults to half the cores.** A pool job is not one
  process — each boots its own core/store/llm children and several tests
  compile a fixture with `nim c` — so one job per core oversubscribed the
  box, showing up as load-dependent failures (drain races in `t_processes`,
  fixture compiles timing out) rather than as useful speed. The full suite
  ran green at `jobs=7`; `CORES` overrides the machine reading and
  `TEST_JOBS` the pool depth.
- Clean async LSP verdicts persist separately and remain visible to clients
  without adding model-history tokens; late clean checks deliver while idle.
  Failures and actionable diagnostics still append to history.
- `steer_sent` events distinguish history folding from model dispatch.

- Slimmed the base prompt and all eight direct tool descriptions without
  removing capabilities. Optional pipelines keep literal `$` by default;
  file selection and exact-edit routing are explicit, and models are asked
  to omit default arguments rather than duplicate `path` and `reads`.
- Capability discovery omits tool-less components and retains routing hints
  under pressure, reducing hint density before paging within 6000 bytes.
  `after` continues `nextAfter`; `limit` is now advertised and failed keyword
  searches explain their word-AND matching.
- File/search result text uses workspace-relative filenames; bulk replacement
  lists are bounded without dropping structured counts. Undo discovery and
  background-process controls are taught at the result, not repeated in the
  frozen schema. Empty non-waiting polls get one waiting hint per process.

### Fixed

- **A provider is no longer refused its own model.** The guard that stops a
  model pinned without its provider (a UI pinning a model and letting it ride to
  the harness default) asked `models_list` for the model's owners with
  `query` + `limit: 50` — a *substring* search over id/name/family/description.
  A model id that several providers share is buried under near-misses (the live
  catalog has 245 entries mentioning `deepseek-flash`, with
  `deepseek/deepseek-flash` sorting 56th), so the page clipped the resolved
  provider's own entry and the guard refused **every pin-less conversation's
  first turn** with `model "deepseek-flash" is served by provider 302ai, but
  this call resolved provider "deepseek"`. Ownership now comes from
  `models_resolve` (exact id, no page), and the provider's own configured model
  is exempt — it is what a pin-less conversation resolves to and what core then
  sends as an explicit override, so the guard never fired for the shape it was
  written to protect anyway. A model only *another* provider serves is still
  refused, with `make test-llm-modelpin` pinning both directions.
- **`niffler-tui` boots the harness on macOS.** The installed wrapper detached
  core with `setsid(1)`, which is util-linux only, so on macOS the boot failed
  instantly (`setsid: command not found`, buried in `var/logs/core.log`) and
  the wrapper gave up after 30 s with "harness did not answer". The wrapper now
  falls back to ignoring the terminal's `INT`/`HUP` before `exec` — POSIX keeps
  an ignored disposition across `exec`, so core still outlives the terminal it
  was started from, with no extra dependency. Existing installs pick it up with
  `make install`.

- **The one-line installer ships release binaries.** `scripts/bootstrap.sh`
  now runs `make release` for its build step instead of `make build`, so a
  fresh install runs the optimized (`-d:release`) binaries rather than the
  debug build a developer clone wants; `make build` still swaps debug back.
- **A subagent no longer inherits the provider's model echo.** A fresh
  subagent with no explicit model pin inherited the parent conversation
  header's `model` field — which is the provider's *echo* of what served
  (DeepSeek reports `deepseek-flash` for a request for `deepseek-v4-flash`),
  not the requested id. Pinning that echo manufactured a cross-catalog
  mismatch on the child's first turn (the echo names a model some other
  provider owns) while the parent kept working, and a DeepSWE cell burned
  three rounds recovering by passing the model explicitly. A child now
  inherits only an explicit `modelOverride` with its provider pin, and
  otherwise resolves from the same defaults the parent's turns use. Covered
  by `tests/t_agent.nim` and an echo-stamping scenario in `components/ctxtest`.
- **Past turns' reasoning no longer counts toward context pressure or rides
  the wire.** Providers discard prior-turn reasoning on replay — measured on
  the DeepSeek lane: identical `prompt_tokens` with a 62-token reasoning
  block replayed; Anthropic strips prior turns' thinking server-side and
  needs only the live turn's blocks for tool loops — but the meter counted
  it, so the 90% whole-turn trim fired ahead of the provider's real window. A
  thinking-heavy conversation carried ~129k phantom tokens of pressure in
  this repo's own transcript. `pruneContext` now replaces every assistant
  message's reasoning but the last with a one-line stub naming the canonical
  recall ref (re-derived from position on every projection rebuild, so no
  records are kept; idempotent; canonical docs untouched, so recall still
  reads the original thinking), and the llm component's `sanitizeMessages`
  strips prior-turn reasoning at the request boundary so the stub never
  reaches the network. Covered by `tests/t_ctxcompact.nim` and
  `components/llm/main_test.go`.
- **`plugin_install`/`plugin_update` repair a stale install record instead of
  refusing.** A record whose checkout (`var/plugins/<pkg>@<ref>`) is gone —
  e.g. that directory was wiped by hand while `var/store.db` survived — made
  `make install` fail with `already installed: niffler-tui` even though no
  binary existed, and the suggested `plugin_update` was just as stuck
  (`package directory missing`). `plugin_install` now detects a vanished
  checkout (matching records by their recorded repo, since the key is the
  manifest name), stops the recorded components, drops the dead record and
  installs fresh; `plugin_update` on such a record reinstalls from scratch at
  its recorded ref. `plugin_update` on a live checkout with a missing binary
  already repaired via its rebuild path; the install dance now falls back to
  it when `plugin_install` refuses.
- **Edit undo and seen-state are store documents now** (kinds `edit-undo` /
  `edit-seen`, ids `<session>:<path>`), not one shared
  `$XDG_CONFIG_HOME/niffler-edit/undo.json` rewritten in full on every
  mutation. That file was machine-global (two conversations editing one file
  shared a single undo entry) and unbounded — measured at 51 MB, it made a
  27-file bulk replacement rewrite ~2.8 GB and hold the edit component's pump
  for 53 s, with another session's reads stalled behind it (full31 t13/t14:
  218 s of a run's wall time in six calls). Undo is now scoped to the
  conversation that owns it and is swept with it by `conversation_delete`; a
  caller with no conversation (cli scripting) shares one standalone scope,
  exactly as before. The bench adapter passes `XDG_CONFIG_HOME` to the
  harness it spawns, so a run no longer shares the developer's config.
- **A mutation no longer waits for the language server.** The edit tool's
  diagnostics push is a request/reply, and the lsp component answers it from
  the same single-threaded pump that runs the *previous* asynchronous check —
  so a cold or busy server made the ack, not the check, the bottleneck: 39s
  on one full31 task, and because the edit component's pump is serialized too,
  one waiting edit stalled every other session's mutation behind it. The ack
  budget is now 250ms (the request is already published, so the verdict still
  arrives on the conversation's `.diag` lane) and the slow path no longer
  makes a second `lsp_servers` lookup that would re-block on the same queue.
  `E_LSP_UNCONFIGURED` (no registry entry for the file type) is now distinct
  from `E_LSP_UNAVAILABLE` (a configured server that is missing or broken), so
  "nobody's business" stays silent while a real failure still gets a line.
  Covered by `tests/t_edit_lsp_slow.nim` against a deliberately busy lsp.
- Bare-string tool results reach the model unescaped. Opt-in read captures
  separate raw source from paging/instruction notices, bypass outline and
  unchanged shortcuts, and refuse unavailable/oversized regions; capture
  receipts report the actual encoded value size.
- The Niffler benchmark waits for all eight direct tools and the prompt
  component before freezing a session, eliminating startup-dependent toolsets.
  Shape telemetry covers pipelines, selectors, argument verbosity and result
  sizes; `make test-bench` joins the full gate.

### Benchmarks

- **The DeepSWE lane now runs the agent in its task's prepared environment.**
  `NIF_BASH_SANDBOX_MAP` makes every `bash` call run as
  `docker run --rm --network none` of the task image with only the workspace
  bind-mounted (`NIF_BASH_NET=off` is the netns variant), so the agent has the
  image's dependencies and can validate — the upstream container's semantics —
  while held-out material and the live network stay unreachable. `bench/run.mjs
  --agent-env <file>` merges `KEY=VALUE` lines into a run's environment. On the
  `clack` smoke task this moved f2p 73/82 → 82/82 and cut bash calls 54 → 8.
- **A fresh full31 sweep updates the website's benchmark table.** Pi upgraded
  0.99.2 → 1.1.0, Opencode 1.18.35 joins as a row, and Niffler's row is now
  the average of two fresh runs (15.4s / $0.0039 per task, 89% cache hit).
  Rows stay sorted by cost per task, and the footnote records the
  one-cell-at-a-time (jobs=1) methodology and the two-run average.
- The opencode bench lane now reports turn and tool-call shape (one
  `step_finish` per LLM step, one `tool_use` event per invocation), filling in
  Turns/Tool-calls columns that were zeros. `bench/config.json`'s opencode
  model follows DeepSeek's registry rename of `deepseek-v4-flash` to canonical
  `deepseek-flash`, whose old alias opencode 1.18.35's refreshed metadata
  rejects.
- The DeepSWE pilot records a follow-up run on a release build of `main` @
  `1daa3cc` — 5/10 versus the original pilot's 3/10 on the same ten tasks (yjs,
  the hardest cell at 244 rounds / 56 min / 33M tokens, and tomlkit newly
  pass). Failure shapes moved from 600–700 s drownings to 100–144-round
  grinds, and prompt-cache reads held at 97% over the long horizon.
- Full31 tool-diet run on `fdf2ae0`: 31/31 pass, all eight tools frozen for
  every task; first prompts −23.6% and total tokens −5.3% on the comparable
  t03–t31 subset. Model rounds increased, so this establishes prefix/result
  savings, not improved routing. The t13 bulk result shrank 5,586→741 chars.
  Recorded in `bench/reports/full31-tool-diet-low-report.csv`. First-party
  DeepSeek low, one round/task, jobs=2; full-31 tokens 1,351,705→1,308,532,
  model rounds 173→188. The matched subset excludes the baseline's two
  startup-raced four-tool sessions. Single-run totals are noisy; no routing
  or wall-time improvement is claimed.
- The Maki bench lane now records `firstPromptTokens` — the first request's
  total prompt, summed across DeepSeek's `input_tokens`, `cache_read` and
  `cache_creation` usage fields (a warm implicit-cache prefix is reported even
  on a first request, so `input_tokens` alone under-reports). The bench README
  documents the hand-probe trap this exposed: Maki's folder-trust walks up to
  the enclosing git root and adds its AGENTS.md chain (~8.4k tokens from
  inside this repo), which is how its footprint was once over-measured at
  ≈15.9k instead of the true ≈7.4k.
- The website's benchmark tables now carry the 0.4.0 run's numbers — Niffler
  13.5s and $0.0040 per task, eight direct tools at ≈2.1k — re-sort the
  footprint table by base prompt + tools, and correct Maki's footprint to
  ≈7.4k with its tool count fixed at 19. Each table highlights its compared
  column.
- **The model-call timing seams share one flag.** The llm component's
  `chat timing pre/setup/post/total` line, the dispatching process's
  `dispatch <tool> wait=` line, and the runner's `session: llm call dur=`
  all gate on `NIF_LOG_LEVEL=debug` — the
  log level `niffler --log=debug` distributes to every component's
  environment at boot — not on per-seam env vars, so `NIF_LOG_LEVEL=debug`
  in front of `bench/run.mjs` collects every line. `bench/README.md` writes
  down the per-call budget they established: the harness's own cost per model
  call is ~48ms (43 handler + 5 bus), while the ~450ms that looked like
  harness overhead is provider-side setup — neither the token fan-out,
  contention, nor the runner's bookkeeping (6ms).

### Added

- **Cooperative write arbitration** — the `locks` peer owns an in-memory,
  write-through lease index (one durable store document per claim). Session
  dispatch takes path claims for file tools and subtree claims for opaque
  writers; wildcard paths conservatively claim their literal base directory.
  Overlapping calls refuse with `E_WRITE_BUSY` naming the holder; disjoint
  paths remain independent. Read-effect tools and session-context orchestration
  take no outer claim, so Fabric/agent nested calls acquire individually.
  Acquisition follows approval. Session leases outlive the transport timeout
  by 60 seconds (minimum 10 minutes); terminal replies release them, while an
  unacknowledged timeout/cancel retains them until expiry. Failed startup loads
  are retryable and fail closed; failed durable releases retain the claim.
  Tests cover store outages, restart recovery, nested Fabric writes, glob
  scope and a real running writer outliving a short configured TTL. This is
  local cooperative coordination, not filesystem fencing: direct bus calls,
  detached jobs, native guest I/O and other harness instances are outside it.
  Run `make test-locks` / `make test-arbitration`; the recovery fault test is
  included in `make test-server`. Design: [WRITE-ARBITRATION.md](docs/research/WRITE-ARBITRATION.md).

- **`niffler --log=<level>`** — one flag (`debug`, `info`, `warn`, `error`)
  sets `NIF_LOG_LEVEL` for core and every component it spawns (children
  inherit core's environment). `--log=debug` turns on the per-call timing
  lines — the `llm` component's `chat timing pre/setup/post/total`, core's
  `dispatch <tool> wait=` and the runner's `session: llm call dur=`. The
  `llm` line lands in `var/logs/llm.jsonl`; dispatch and session timing
  lines go to the dispatching process's `.log` and
  `var/logs/session-<id>.log`, respectively. This replaces the
  ad-hoc `NIF_LLM_TIMING`/`NIF_TURN_TIMING` switches.
- **Cooperative write arbitration** — the `locks` peer owns an in-memory,
  write-through lease index (one durable store document per claim). Session
  dispatch takes path claims for file tools and subtree claims for opaque
  writers; wildcard paths conservatively claim their literal base directory.
  Overlapping calls refuse with `E_WRITE_BUSY` naming the holder; disjoint
  paths remain independent. Read-effect tools and session-context orchestration
  take no outer claim, so Fabric/agent nested calls acquire individually.
  Acquisition follows approval. Session leases outlive the transport timeout
  by 60 seconds (minimum 10 minutes); terminal replies release them, while an
  unacknowledged timeout/cancel retains them until expiry. Failed startup loads
  are retryable and fail closed; failed durable releases retain the claim.
  Tests cover store outages, restart recovery, nested Fabric writes, glob
  scope and a real running writer outliving a short configured TTL. This is
  local cooperative coordination, not filesystem fencing: direct bus calls,
  detached jobs, native guest I/O and other harness instances are outside it.
  Run `make test-locks` / `make test-arbitration`; the recovery fault test is
  included in `make test-server`. Design: [WRITE-ARBITRATION.md](docs/research/WRITE-ARBITRATION.md).

- **`make install-tools`** — the agent CLI toolkit for `bash`: jq, yq,
  ripgrep, fd, fzf, bat, tree, htop, wget, zip, unzip and sqlite3 in one
  idempotent, per-tool non-fatal target (apt/brew; Debian's fdfind/batcat
  get plain-name symlinks in `~/.local/bin`).
- **The one-line installer offers the optional extras** — after the five
  steps, `bootstrap.sh` asks one by one about `make install-lsp`, `make
  install-tools` and `make install-jev`, each `[y/N]` (Enter skips; no-tty
  runs just name the targets), so a fresh install can get language servers
  and the CLI toolkit without knowing the make surface.
- **bench: the OpenHands and Maki lanes, each with a `full31` record.**
  OpenHands (Agent Canvas v1.24) is driven through its
  `openhands-agent-server` over the documented REST API on the product's
  default toolset (usage from `stats.usage_to_metrics`); Maki
  (tontinton/maki, Rust) over its Claude-Code-compatible `--print
  --output-format stream-json` mode with `--resume` for feedback rounds
  (`bench/reports/full31-openhands-low*`, `full31-maki-low*`).

### Changed

- **The website's benchmark section is two tables, not five cards.** A
  `full31` table (pass rate, wall time, tokens and cost per task, cache hit)
  sorted by cost, and a direct-tools / fixed-prompt-size table, over an
  explicit scope statement that this measures normal work rather than
  capability; the Niffler row is accented. The install copy is corrected too:
  Node.js/npm are optional and the installer asks, and the one-line command
  offers the stable release or `main`.

### Removed

- **`make install-nats`** — nats-server has been built from source by
  `make build` (`components/nats`) since 0.4.0 and the target only said so.
- **`make install-jq`** — folded into `make install-tools`.

### Fixed

- **`niffler-tui` no longer prints a spurious read error on first start.** With
  no `var/nats-url` yet, the wrapper's discovery read leaked bash's own `No
  such file or directory` diagnostic — redirections run left to right, so the
  failing `<` reported before the `2>/dev/null` took effect. The suppression is
  now ordered first; behavior (an empty url falls through to probe/boot) is
  unchanged.
- **bench: OpenHands cells no longer share a conversation.** The adapter keyed
  conversations on the bench session id, which is `null` on round 1 and shared
  across concurrent cells, so with `jobs=2` one cell continued another's
  conversation; the committed `full31-openhands-low` record was regenerated
  with conversations keyed per task repo.
- **`make install-lsp` installs npm servers without `npm install -g`** —
  apt- and snap-shipped Node put the global prefix under `/usr(/local)`,
  where that write dies EACCES without sudo, so fresh boxes got `FAIL …
  npm install failed` for every npm server. They now install into
  `~/.local/share/niffler-lsp/npm` with symlinks in the bin dir, npm's own
  last error line is surfaced when an install fails, and
  `pyright-langserver` — the binary the `lsp` registry actually launches —
  is linked and checked instead of the `pyright` CLI.
- **`make install-lsp` probes what it installs** — its bin dir is now on
  its own PATH, so `ensure_java` sees the JDK the script installed even in
  non-login shells (snap/Ubuntu default PATHs lack `~/.local/bin`); it
  used to re-download the JDK and fail there.
- **`make install-jev` bootstraps uv when missing** — its old hint said
  `pip install uv` on boxes that have no pip at all (fresh Ubuntu ships
  bare python3). It now runs uv's HOME-local standalone installer (no
  sudo) and only falls back to naming the manual commands when that fails.

## [0.4.0] — 2026-10-05

Niffler 0.4.0 replaces the BitBarrel store with SQLite by default (or TiDB),
adds a source-building one-line installer and a native headless turn driver,
and publishes the redesigned, localized website at niffler.flatout.works.
The harness remains a collection of replaceable processes, with compact
prompts, progressive tool discovery and durable conversation history.

**Compatibility:** BitBarrel roots are refused rather than silently replaced
with an empty database. Keep a 0.3.x checkout for existing BitBarrel history;
there is no automatic migration in this release.

### Fixed

- The headless CLI now uses the same pure-Nim regex engine as observe,
  logfile and processes. Its readiness probe no longer fails at startup
  trying to load the removed PCRE library.

- Corrected the installer test to select `main` explicitly before a release;
  its previous default selected v0.3.0 and fetched that version's BitBarrel
  dependencies. natsnim has no dependency on BitBarrel. Pin its source to
  `e8973a3280d635329f52787970e952de7db4972a` (v0.1.0), and remove the
  mistakenly restored LZ4/libclang requirements.

### Added

- **A one-line bootstrap installer (`scripts/bootstrap.sh`).**
  `curl -fsSL .../scripts/bootstrap.sh | bash` finds or creates the clone —
  adopting the checkout you run it in, or asking before creating `~/niffler`
  (a path argument or `NIF_INSTALL_DIR` sets the location) — installs every
  missing prerequisite (git/make/curl via apt, Go from go.dev's current
  stable), then runs the Makefile front door: `make setup`, `make build`,
  `make install-tui`, and seeds `.env` if it is absent. It asks whether to
  install the latest stable release (the default; the newest `v*` tag is
  resolved from GitHub at run time) or the latest development from `main`,
  with `NIF_REF=stable|main|vX.Y.Z` for automation; an existing checkout keeps
  its ref, and a tag checkout is reported as pinned rather than silently
  updated. Consent-first and idempotent: it prints the plan and pauses before
  touching anything, reads its prompts from `/dev/tty` (stdin is the script
  stream under `curl | bash`), and `--dry-run` changes nothing.
  `scripts/test-bootstrap.sh` runs a scenario matrix against a pristine Ubuntu
  image via docker/podman — a full one-line install with asserts, `--dry-run`,
  `--help`, the consent pauses, and a re-run with prerequisites already
  present.

- **bench: frontier and OAuth model lanes for the DeepSWE pilot.**
  `gpt-6-sol` (ChatGPT OAuth — the private bench harness is seeded with the
  main store's `openai-codex` provider record, and `keys.mjs` now resolves
  `NIF_OPENAI_API_KEY` so a lane that needs no key of its own can still name a
  resolvable `apiKeyEnv`), plus `glm-5.3` (`hf:zai-org/GLM-5.3`) and `kimi-k3`
  (`hf:moonshotai/Kimi-K3`) on Synthetic at high effort — Synthetic lists
  `low|high|max` for both, so there is no medium. The niffler adapter's cost
  table prices both lanes from Synthetic's published catalog (and the OAuth
  lane at zero, subscription).

- **`cli run` — a native headless turn driver (#124).** The cli can now own a
  turn end to end without being a UI: it attaches to the harness serving its
  runtime home (refusing a bus whose core serves a different root) or starts an
  isolated one for `--root` and retires it on exit, streams the conversation's
  `ev.session.<id>.*` frames as NDJSON on stdout with diagnostics on stderr,
  accepts prompt/session/cwd/provider/model/thinking (and `--session` to
  continue a persisted conversation), answers the approval gate itself —
  granting exactly the registrations its own command line declared
  (`mcp_add`/`mcp_edit` and the `spawn`/`kill` of their `mcp-<name>` bridges,
  never `remove`) inside the MCP bootstrap window and denying everywhere else
  (fail-fast `approval denied`, so a gated tool does not stall a headless
  turn), with every decision visible as an `approval` line (`verdict:
  grant|deny`) — cancels a live turn on SIGINT/SIGTERM through the documented `__cancel`
  control with a bounded settle grace, exports the complete canonical
  transcript through the store's cursor paging, and finishes with one
  authoritative result line (reply, `turnId`, `outcome`, per-turn `usage` from
  #123) plus documented exit codes. Declarative MCP bootstrap
  (`--mcp`/`--mcp-file`) registers the requested bridges before the first
  frozen tool snapshot and re-applies the declaration on `--session` resume,
  with `${NAME}` credential indirection — the store keeps the placeholder, the
  bridge resolves the value, and only credential NAMES are ever printed. Each
  `mcp` output line carries `durationMs` and prints progress notes while a
  registration runs, so a slow first-run `npx`/`uvx` download or a loaded host
  is diagnosable from the NDJSON instead of looking like a hang, and a declared
  server that cannot be made ready is a startup failure (exit 3) — never a
  silently degraded turn. Contract: docs/MANUAL.md "Headless turns"; test:
  `tests/t_cli_run.nim`.

- **Per-turn usage and a terminal outcome on the session result (#123).** A
  session turn now answers with `turnId`, `outcome` and a `usage` object
  accounting for that activation alone — prompt/completion/total plus the
  provider-reported cache-read, cache-write and reasoning splits when the
  provider sends them — so a headless driver no longer sums status events and
  re-reads canonical history to bill a turn, and a resumed turn never
  re-charges an earlier execution of the same conversation. The SAME object
  rides the turn's single terminal `ev.session.<id>.turn {phase: "done"}`
  frame, so a client whose request reply was lost reconciles by `turnId` from
  the event stream; the legacy `done` frame deliberately stays reply/error-only
  so nothing double counts. `outcome` distinguishes success, cancellation, hard
  budgets, human limits, errors and the aborted path; partial turns report the
  usage they spent, a counter the provider never reported is absent rather than
  a fabricated zero, and descendants are excluded explicitly. The `llm`
  component now forwards `completion_tokens_details.reasoning_tokens` and the
  Anthropic cache-creation count as `prompt_tokens_details.cache_write_tokens`.
  Contract: docs/WIRE.md "Turn usage"; test: `tests/t_session_usage.nim`.

- **A component can declare its own when-to-use sentence (`x-harness.hint`).**
  `discover` shows a tool's declared hint instead of the first sentence of its
  description, and it is the routing line a component contributes to the
  registry. It exists for tools whose choice is between shapes — fabric:
  one-shot batch vs long-lived guest; agent: spawn vs run vs continue — prose
  no single tool's doc comment carries. Documented in docs/WIRE.md.

- **`search` ranks, narrows and snippets — and transcript recall builds on it
  (issue #51).** The store's `search` op gains `idPrefix` (narrow to one
  conversation's messages; LIKE metacharacters escaped, never widened),
  `rank: true` (relevance ordering, paged by `offset`/`nextOffset` — the order
  is recomputed per call, so a concurrent write can shift items between pages,
  documented) and `snippet: true` (a one-line window per hit with the matched
  span marked), and every reply carries `ranked: true|false` so a caller always
  knows which ordering it holds. The sqlite engine ranks with FTS5's bm25 (ties
  broken by id) and marks snippets with `snippet()`; tidb has no index and
  answers `rank: true` with `ranked: false` in id order, `offset` still paging
  the match set. `context_recall mode: "search"` now runs on that index — the
  old substring grep stays as a fallback lane only when the store cannot search
  — and gains `scope: "session"|"all"`, where a cross-conversation search is a
  disclosure decision: a leased session call is refused `scope: "all"` and only
  a direct bus caller may widen it. Contract: docs/WIRE.md store `search`,
  docs/MANUAL.md; tests `t_store`, `t_recall`.

- **`docs/FEATURES.md` — a one-file capability inventory.** An exhaustive but
  coarse index of what Niffler ships, grouped by area, naming capabilities and
  where each is documented without repeating reference detail; MANUAL.md links
  it as an index rather than a reference, and README.md links it alongside
  Architecture and Open work.

### Changed

- **The website is the new design, published at `niffler.flatout.works`.** The
  pages workflow publishes `website/` (the former `website-alternative`), the
  previous site moved to `website-old/` for reference, and the READMEs point
  their website link at the new custom domain. The promoted page carries the
  EN / 简体中文 / 繁體中文 translations, a five-harness comparison captured
  from live first requests (Pi, Niffler, Claude Code, DSH, OpenCode), the
  component diagram plus a byte-accurate wire envelope, and an install section
  with the one-line bootstrap and corrected (Node-optional) requirements.

- **Node.js is an optional dependency, not a build requirement.** Niffler core
  is Nim + Go: `make install-node` no longer hard-fails `make setup` on a
  snap-less Linux or dies when `node` is missing — it warns and continues
  ("optional; needed only for TS components, npx skills and npm MCP servers"),
  and the same for a `<20` node. `bootstrap.sh` asks before installing Node
  (default no; `NIF_WITH_NODE=1` installs without asking, and a no-tty run
  skips it with a note). Go stays required — the shipped Go components build
  from source.

- **The bash `dialog` demo left the shipped build, and its toolchain left
  `make setup`.** The SDK-free `dialog.sh` prototype moved to `examples/dialog/`
  with its own README; it had kept a build rule, a `var/bin` slot and the nats
  CLI / jq / zenity installers alive for one non-autostarted demo (including
  zenity's ~96 MB GTK stack). The `install-natscli` and `install-zenity`
  targets are gone, `doctor`'s optional section is jq plus a pointer to the
  example, and the `make install-jq` target stays — jq is a general CLI tool
  agents use constantly, not demo plumbing.

- **The native dependency list tracks what the build actually needs.** libpcre
  is gone for good: `observe`, `logfile` and `processes` moved off Nim's
  `std/re` (a dynlib binding to PCRE, uninstallable on some distributions) to
  the pure-Nim `regex` package, so nothing links PCRE and those components no
  longer crash-loop at boot when it is absent. liblz4 and libclang stay — they
  come back through natsnim's dependency tree (`bitbarrel → lz4wrapper →
  futhark`, whose `opir` generator links libclang and whose `lz4wrapper` links
  liblz4 into core at runtime) — so `install-native-deps` installs
  `liblz4-dev` and `libclang-dev` (macOS: `brew install lz4`; clang comes with
  the CLT) and `doctor` probes both alongside `cc`.

- **The Wails desktop UI is no longer an official part of the harness.** Its
  code has been behind `niffler-tui` for a while and nobody is maintaining it, so
  it is now presented for what it is: an experimental side project in its own
  repository ([gokr/niffler-ui](https://github.com/gokr/niffler-ui)), neither
  built, installed nor tested from this repo. `make install-ui` (and the Wails /
  WebKitGTK prerequisites it dragged into `make setup` and `make doctor`) are
  gone, `make install` no longer links a `niffler-ui` binary, `make dev` — the
  stub that pointed at its SPA dev server — is gone, `scripts/install-ui.sh` is
  deleted, and the website no longer shows the app (screenshot, component-table
  row, quickstart step, `svelte` badge, "what's new" card) with the client
  surface instead named after `niffler-tui`. The plugin lifecycle that installs
  a client as a package stays — `niffler-tui` uses it, and `cli install
  gokr/niffler-ui` can still fetch the experimental UI if you want to poke at
  it. Docs (READMEs, MANUAL in all three languages, WIRE's client-identity note)
  now say this once, where it is useful, instead of advertising it.

- **`make test-server` builds the fixture components once instead of per
  sandbox.** Every pooled run started a dozen concurrent `nim c` invocations —
  one per session sandbox, each with a cold cache, plus `t_nested`'s second
  fixture and `t_compaction`'s mock-llm and contract fixtures. Under load those
  compiles died without emitting a byte of compiler output, so the failure read
  as "component failed to compile" and made CI red for every PR at jobs=4
  (issue #108). The fixtures now build once into `var/bin` (`FIXTURE_BINS`) and
  `tests/helpers.nim` copies the binary into each sandbox. The per-sandbox
  compile stays as a fallback for a hand-invoked single test, but it captures
  its output and reports the exit status, so a real compile error is
  diagnosable instead of guessed at.

- **The README documents the full command surface and the keyboard
  shortcuts.** It covered only part of the `make` surface, no slash commands
  and no key combinations; it now has a `Commands` table (every user-facing
  make target, the chat commands with a pointer to the live `/help`, and the
  admin shell's own verbs) and a `Keyboard shortcuts` table (the composer's
  send/newline/history/completion keys, the global Ctrl+T/E/G display cycles,
  the approval prompt and the terminal shell's line editor). README.zh.md and
  README.zh-TW.md carry the same content with English headings so the anchors
  keep working.

- **`discover` with no query returns a component registry, not a tool dump.**
  The empty-query answer listed every tool of every component by name — 9 KB on
  a loaded harness (201 tools), 40 KB before that shape when it carried
  descriptions, and a 65-tool MCP server is unreadable either way. It is now
  one line per component: name, version, direct/on-demand tool counts, and up
  to three when-to-use sentences (a declared `x-harness.hint` first, else the
  first sentence of the tool's doc comment) plus a count of the rest; over a
  6000-byte budget the answer is rebuilt as name+counts, so a pathological
  component set cannot turn discovery into tens of kilobytes. `discover
  {component}` also takes `query` and `limit` (previously `query` was honoured
  only on the global path). `tests/t_discover.nim` asserts the registry
  contract, and the expert component — which iterated the old `onDemand` array
  and threw, surfacing as a bare timeout on `expert_follow` — now asks for the
  component view per component that has on-demand tools.

- **The base prompt delegates the tool roster to `discover` and drops general
  contributor advice.** The enumeration of on-demand tools (git, lsp, repo_map,
  processes, store, fabric, agent, mcp, fetch, plugins, skills, builder) with
  its parenthetical hints is gone — that routing signal is what the registry
  now serves on demand — instead of being re-sent in every request prefix. The
  scratch-test licence, the pre-finish ritual and "a compiling edit or blocked
  check is not evidence" are gone too: the transcript review showed them buying
  turns (a throwaway `TestScratchBoundaries` in t06, three consecutive suite
  runs). Kept: batching, the workspace statement, file-tool discipline, the
  change-scope line, the `/tmp` clause and verify-once-per-change-set. 2668 →
  1793 chars (~350 tokens off every request prefix). On the ten
  highest-delta bench tasks with this prompt niffler went 9.7 → 7.7 turns and
  117.4k → 68.9k tokens (bench/README.md "Fairness notes / caveats"). Prompt
  changes affect only new conversations.

- **`llm` refuses a model the resolved provider does not serve.** A model can
  be pinned without its provider — a UI picker row carrying a model id from
  another provider's catalog — and the id then rides to whatever provider the
  environment defaults to, which DeepSeek answers with a raw 400 naming its own
  models. `resolveRuntimeConfig` now checks an explicitly requested model
  against the models catalog and fails naming the model, its real provider(s),
  the resolved provider and its catalog. Deliberately narrow: only a positive
  catalog answer refuses, so an unknown or self-hosted model, a missing models
  component (`--minimal`) and a provider without a catalog id pass through, and
  an implicit (provider-default) model is never checked.

- **bench: every harness now receives byte-identical task text.** `fillPrompt`
  substituted the absolute repo path for pi/opencode/codewhale/claudecode and
  "your current working directory" for niffler/dsh, so the lanes never got the
  same task and anything measured was partly the prompt. All lanes now get the
  relative form (a harness run with `cwd` = the repo already states the working
  directory in its own prompt). pi, which read its repo path out of the task
  text, degraded once that was visible (t06: 5 → 13 turns, 43.4k → 169.9k
  tokens); the measured effect is recorded in the fairness notes
  (`bench/README.md`) with the low/high report pair under `bench/reports/`.

- **`discover`'s registry answer leads with the exit, and `fabric` states its
  usage threshold positively.** The registry `next` line taught the drill-down
  ("`discover {component: X}` lists its tools, `{tools: [name]}` returns one
  schema") and only then added the exit; over three passes that read as an
  invitation — component views went 21 → 31 while invokes fell 16 → 4 — so the
  line now names only the exit ("if a direct tool already fits, use it and
  work; discovery is for when you cannot tell which tool does the job") and
  points at no way to browse further. `fabric`'s description drops its NOT-list
  ("NOT for a single shell one-liner, one direct tool call, or per-step
  judgment") for a positive bar ("reach for it when the work is multi-step and
  mechanical and one command cannot express it"), so the model gets a threshold
  to clear rather than a yes/no it can answer by browsing. On the six
  discovery-prone tasks over three passes, component views 31 → 24, shopping
  cells 11 → 8, invokes 3 → 10; turns and tokens on that slice are dominated by
  one task that swings 7–14 turns between passes, so they say nothing about
  cost (`bench/reports/full31-disc3-*`, `1e90b14`).

- **`--minimal` boots `systemprompt` too (four components).** Without the
  component every conversation degraded to core's baked-in fallback prompt,
  losing the real constitution and the AGENTS.md project-context chain, so the
  minimal profile now starts `store`, `bash`, `llm` and `systemprompt`;
  `compaction` deliberately stays out — the runner's deterministic prune/trim
  ladder needs no component. `t_core` pins the exact supervised set, and
  AGENTS.md, the `--help` text, README and the manual all name the
  four-component profile.

- **A long first message earns independent-review guidance.** A conversation's
  first user message now travels with the systemprompt request — on the fresh
  path only, since a resume reads the stored prompt verbatim and "first message"
  would then be the wrong message — and the component inserts a review
  instruction mid-prompt, spliced at the "Working on Niffler itself:" anchor,
  when that message is at least 1200 characters (`NIF_REVIEW_HINT_MIN_CHARS`
  overrides; ≤ 0 disables, which drives the A/B arms). The instruction is plain
  prose (no XML wrapper): it names the review as the check to use when nothing
  else can validate the change — no build, test or linter that exercises it —
  and asks the final message to report what the review caught or state
  `no review: <reason>`, so a skipped review is visible instead of silent. The
  mid-prompt position is the arm that converted three of four spec-heavy DeepSWE
  tasks (the appended form was largely ignored by a stronger model);
  `tests/t_systemprompt` pins both gate directions, the position, and that the
  gated prompt is the plain one plus the insertion.

- **The `todo-markdown` skill covers long requirement lists.** Two spec-heavy
  cells failed by dropping one clause while implementing everything around it,
  and the trajectories showed no todo file touched at all. The skill now treats
  a list of rules (an API spec, a clause-heavy brief) as its own case —
  enumerate clauses before coding, give interactions their own items, check the
  diff rather than memory at the end, and keep the list out of a graded or
  handed-off diff — and its frontmatter description names the case so
  `skill_list` surfaces it. The base-prompt sentence that pointed at the skill
  by name in the same window was measured to have no effect and removed again.

- **The build checks its Nim dependencies before it compiles, and the installer
  gives the isolated harness boot a real window.** `make check-nim-deps` (wired
  into `components`) verifies `yaml`, `htmlparser`, `checksums`, `regex` and
  `natsnim` are in the nimble store first, so a fresh clone — or a pull that
  adds a dependency — fails with `nimble packages missing: … — run 'make
  install-nim-deps'` instead of Nim's bare `cannot open file: <pkg>` mid-build.
  `make install`'s plugin install boots nats + core + every component and waited
  only 60s; it now waits `NIF_BOOT_TIMEOUT_S` (default 300s) with a heartbeat
  naming the phase, and on timeout prints the tail of `core.log` plus the prime
  suspects (the OOM killer on a small VM; a stale harness holding the store
  lock). The "not on PATH" warning now says the login shell adds `~/.local/bin`
  once it exists instead of reading as a hard failure.

- **bench: the DSH lane now drives DSH's out-of-the-box surface.** It defaulted
  to `sdk-minimal`, a bash-only composition that is not what DSH ships, which
  made DSH look slower and costlier than the product on the heavy tasks;
  `dsh.profile`/`DSH_PROFILE` now selects `sdk` — the out-of-the-box `dsh-base`
  tool surface (fs read/edit/write, bash, fs-search, skills, web, subagent)
  over SDK JSON-RPC, the faithful programmatic equivalent of the interactive
  defaults. `full31-direct-dsh-ootb-low` replaces the earlier record (DSH 35s →
  17.9s average at the same 31/31 pass rate); the lean profile stays one env
  var away.

### Removed

- **The Nim/bitbarrel store engine and the migration tool are gone.** `store`
  has been serving from Go + SQLite for a while (source-independent default,
  atomic doc+rev writes, FTS5-backed `search`), so the last Nim component of the
  store retired with its dependency: `components/store/main.nim` and
  `gokr/bitbarrel` left `niffler.nimble`, and `tools/store_migrate.nim`
  (`niffler-store-migrate`, plus `tools/bench_stores.nim`, whose only job was
  comparing the two engines) is deleted. `NIF_STORE_BACKEND` now takes `sqlite`
  (default) or `tidb`, and anything else still refuses to boot. A harness whose
  history is in `var/barrel-db` is refused at boot with a plain error instead of
  the migrate instructions — nothing is touched, and a 0.3.x checkout still
  moves the data (`niffler-store-migrate --root <root>`). The store contract
  tests are unchanged: `make test-store` runs them against the default engine,
  `make test-store-tidb` against TiDB (`make test-store-sqlite` is gone — it had
  become an alias for the default).

### Fixed

- **`bootstrap.sh` re-runs died on a machine that needed `sudo`.** `set -u`
  tripped on an unset `SUDO` left over from the previous run's scope. `SUDO` is
  now defined once at the top level, and the clean-Ubuntu suite gains a re-run
  scenario.

- **Repomap failed to build on a pristine Ubuntu (and on macOS).** tree-sitter's
  `unicode/utf8.h` includes the vendored ICU header `unicode/umachine.h`
  against its own `lib/src` directory, but only `csrc/` was on the include
  path, so the include fell through to system ICU headers — present on dev
  machines (masking the bug), absent on a pristine install (`No such file or
  directory: unicode/umachine.h` during `make build`), and macOS ships
  no system ICU headers at all. The vendored `lib/src` include directory is now
  added.

- **A conversation that pruned a tool result and later trimmed could refuse
  to resume** (`context-recovery-required: projection prune ref cannot be
  reproduced: <id>`). A projection commit records the prunes it applied, and
  §6.3 trim is a separate, later write — so `trimThrough` could sit past a
  prune ref, meaning the trim had already dropped that message from the
  projection. The reload honored the watermark when rebuilding the projection
  but then still demanded that every recorded prune ref be found and
  byte-verified, so an unreachable ref ended the conversation. The reload now
  replays only the prunes whose refs survive the watermark; a ref that is
  still retained but whose recorded bounds no longer match the stored body
  stays fatal (real drift is still caught). Regression covered by
  `t_ctxcompact`'s `pruneThenTrim` block, in both directions.

- **`fetch` connects to the address the SSRF guard checked (DNS pinning).** The
  guard resolved the hostname, vetted every address and then handed the URL to
  std/httpclient, which resolved the name a second time when it connected — a
  zero-TTL record could answer public to the guard and `169.254.169.254` to the
  transport a microsecond later (classic rebinding), so the check filtered
  nothing against a hostile name. `validateFetchUrl` now returns the vetted
  address and the transport connects to exactly that address with one `curl
  --resolve <host>:<port>:<ip>` per hop; `--resolve` pins only the peer, so
  Host, TLS SNI and CA verification still use the hostname, `--noproxy '*'`
  keeps a proxy from resolving the destination, and `--proto` restricts the
  wire to http(s). `curl` is therefore a runtime dependency (part of `make
  setup`), and a missing curl is reported instead of silently skipping the
  guard. Alongside: `timeout` now bounds the whole transfer rather than each
  read, `HEAD` uses `--head` instead of `-X HEAD`, URL fragments are stripped
  and hostname/port shapes rejected up front, and an over-`maxSize` response is
  still refused.

- **`processes` re-measures the spool after truncating it.** `readNew` kept the
  size it measured before calling `truncateSpool`, so the first drain after the
  cap was hit sliced the freshly truncated file against the old (larger) size
  and reported a `new_bytes` count for bytes that no longer exist. It now
  re-measures and reads only what is actually there.

- **`make doctor` and `make install-nim-deps` still checked for `bitbarrel`.**
  The KV engine left `niffler.nimble` in 0.4.0, but both loops still listed it,
  so `install-nim-deps` failed its verification on every CI run ("nimble:
  package 'bitbarrel' did not install") and `make doctor` reported a missing
  package nobody needs. Removed from both loops.

- **`llm` resolution failures were silent.** The error reached the session but
  nothing reached `var/logs`, which made a reported `unknown provider
  "synthetic" (have: default)` undiagnosable after the fact. The requested and
  resolved names are now logged.

- **An SSE-framed error body reached the caller raw.** Some gateways answer a
  failed request with a stream frame (`data: {"error": …}`) even though nothing
  is streaming; the client library then failed to parse it ("invalid character
  'd' looking for beginning of value") and the provider's own refusal never
  reached the caller. `normalizeSSEErrorBody` now unwraps the body to the first
  `data:` line's JSON payload (a non-JSON frame is left as raw evidence), and
  `annotateRetryAfter` appends the parsed `retry-after-ms` hint to either shape
  — previously the hint was spliced only into well-formed JSON envelopes, so a
  429 on a streaming request carried no hint and the retry policy guessed. The
  `llm_resolve` reply also carries a `warning` when a pinned provider/model pair
  resolves to the fallback window instead of a catalog match.

- **A provider stream cut mid-frame is a transient retry, not a lost turn.**
  Two DeepSWE cells died at ~908 s — a ~15-minute cap on the direct DeepSeek API
  — with "bad stream chunk: unexpected end of JSON input", each after fifteen
  minutes of real work, and both counted as agent failures. The truncated frame
  is now classified the way `interruptErr` already classifies an early finish,
  carrying the "stream error" marker core's retry policy treats as transient, so
  the request is re-issued instead of the turn being discarded; SSE
  keepalive/comment lines (empty or ":"-prefixed) are skipped rather than parsed
  as frames.


## [0.3.0] — 2026-09-29

Images in a turn, server-side search over the store, and components that
survive a bus outage. A dropped screenshot now reaches the model on every
provider protocol, with the pixels stored apart from the message so a
`list` page can never outgrow the bus. The store answers `search`, so a
session browser filters conversations where they live instead of
downloading the whole kind. Both SDKs re-attach after an outage longer than
the NATS client's own reconnect budget — re-resolving the bus, rebuilding
every subscription and re-announcing, instead of staying alive but deaf.

Underneath: compaction became honest (every refusal reaches the wire, and a
conversation that had trimmed can compact again), provider and model are
pinned together, the Go SDK's dispatch no longer lets a background call
stall hot reads, and the bus-contract suite runs in a bounded pool (~15 min
sequential → ~2 min) with CI actually running the server gate. The desktop
UI left this repository for its own plugin (`gokr/niffler-ui`), and
`niffler-tui` ships alongside these SDK changes.

### Added

- **Advisory discovery (`jev`) and the supervised Von launcher (`von`) — an
  opt-in spike (docs/research/JEV-SPIKE.md).** `jev` is a thin, on-demand
  advisor: `jev_recommend {task, query, kind: "tools"|"skills"}` fetches a
  fresh shortlist from `core.discover`/`skill_list` and asks a local System
  One backend which entry fits, ranked by an uncalibrated `noul`+`choice`
  pair; `jev_suggest` takes a caller-supplied candidate list and `jev_decide`
  asks raw typed questions. The three tools are read-effect and advisory
  only — they grant no permission, load no schemas and invoke nothing, and a
  missing backend is a normal failure result, never fatal. Per-turn shadow
  observations (no candidates persisted into any conversation; store kind
  `jevshadow`, status `done`/`error`/`no-candidates`/`pending`/`stale`) are on
  by default (`NIF_JEV_SHADOW=0` disables) — an absent backend writes **no**
  record: one `ev.log.jev` warning, then silent 60 s cooldowns until it
  answers. `von` is a launcher component that is deliberately **not** in the
  manifest: enabling it is a persisted `core.spawn` record (`make von-up`,
  `core.remove`/`make von-down` disables), so the supervisor manages it like
  any component. It starts `var/jev-venv/bin/von` as a kernel-cleaned child
  (`setpriv --pdeathsig`), adopts a Von already serving at the endpoint,
  reports `starting`/`serving`/`absent`/`failed` through `von_status`, and
  re-checks for the venv on the idle seam — no crash loop when Von is not
  installed. `make install-jev` provisions the venv (idempotent, ~5.4 GB
  including CUDA wheels; never part of `make setup`). `docs/research/
  JEV-SPIKE.md` documents the experiment and explicitly does **not** claim
  validated ranking accuracy. `components/fabric/examples/advisory-ranking.
  nim` is the recommended integration shape (advisor → verify with
  `discover` → lexical fallback, all inside one fabric program).

- **The store answers `search`: server-side full-text search over stored
  documents — sessions without the download (issues #77, #51).** `search
  {kind, query, limit?, after?}` returns exactly `list`'s shape and ordering
  (`{items, hasMore, nextAfter?}`, ascending id, same exclusive cursor, limit
  default 100 / cap 1000), so a client filters conversations on the store
  instead of paging the whole `conversation` kind and filtering locally.
  Indexed fields are documented per kind: `conversation` = id + title,
  `message` = id + the strings under `content` (capped at 16KB), any other
  kind = id only. Matching is contract across engines: the query and the
  indexed text tokenize into runs of letters/digits (everything else is a
  separator), and every query word must be a case-insensitive **prefix** of
  some indexed word (AND) — no escaping to define, `OR` is just a word, a
  punctuation-only query is `bad-request`, no match is `ok` with an empty
  page. Engines differ only in mechanism: `store-sqlite` (default) keeps an
  FTS5 index (`docs_fts`) whose rowids are `docs`' — put/del maintain it in
  the same transaction and startup rebuilds it from `docs` whenever the two
  disagree (derived state, safe to drop) — while `store` (barrel) and
  `store-tidb` scan the kind in id order with the same matcher. `t_store`
  pins the contract against every engine (matches, no-match, kind
  isolation, special characters, cursor paging, a 1050-result set past the
  1000 cap, restart); `store-sqlite`/`store-tidb` gain unit tests for
  tokenization, per-kind fields, index maintenance and the rebuild
  self-heal. Docs: WIRE store contract, MANUAL store engines + transcript
  reading.

### Added

- **A pinned provider/model pair with no catalog match now warns instead of
  silently accepting the fallback window.** When the pair resolves with
  `contextSource: "fallback"` (no catalog entry for the model), the status
  frame carries a `warning` naming the pair and the window it got — the drift
  that once made a healthy transcript measure 262% of a 128k fallback and trim
  itself (`t_provider`). The `warn:threshold` context event also carries
  `trimAt` (the effective rung in tokens), so a client can render core's own
  "will compact/trim at N%" wording, and the terminal client renders every
  context reason — including compaction refusals — instead of only trim counts.

- **Dropped images now reach the model (multimodal turns).** A UI can send
  `attachments` on a session call — `{type:"image", name?, mimeType,
  data(base64), width?, height?}` — and core validates every claim (base64,
  magic bytes against the MIME allowlist, 4 MB/image, 4.5 MB/turn, max 8),
  runs a turn when images are present even with no caption, and materializes
  them into the provider request as the OpenAI multimodal content array.
  Anthropic gets the base64 `source` blocks its API requires and Codex the
  Responses API's `input_image` items, so images work on all three protocols;
  `fitOutput` bills an image by pixel area instead of by its base64 length, so
  an attached screenshot no longer collapses a turn's output budget to the
  floor. Pixels are stored apart from the message — a pixel-free
  `attachment` metadata doc plus an `attachmentdata` doc per image — because
  a `list` page carrying two or three screenshots exceeds the bus payload
  ceiling that already truncated a resume once, and the metadata kind is what
  enumeration reads; the message keeps refs, the projection keeps the newest
  images within
  `NIF_ATTACH_BUDGET` (older ones degrade to an honest text marker), and the
  rule is a pure function of the refs so a restart rebuilds the same request.
  `conversation_delete` sweeps the pixels with the conversation.

### Changed

- **repomap auto-append is on by default, still behind the admission gates.**
  `NIF_REPOMAP_AUTOAPPEND` flipped from opt-in to on: a workspace open injects
  the repo map without an env nudge, while the census floor (50 covered files)
  and the content gate (800 B / 25 symbols / 5 files) still withhold micro
  repos and stubs — full30-shaped workspaces pay nothing, as the gate
  verification predicted (30/30 withheld). `NIF_REPOMAP_AUTOAPPEND=0` opts out
  and the on-demand `repo_map` tool is unaffected either way. WIRE, MANUAL and
  the REPOMAP research docs still described the old opt-in default and were
  reworded (`c2fe1ca`).
- **The desktop UI moved to its own repository and installs through the plugin
  lifecycle.** The `ui/` sources are gone from this checkout; the UI is now the
  interactive plugin `gokr/niffler-ui`, and `make all` / `make build` build
  core + components only. The `ui`, `ui-install`, `ui-uninstall` and `test-ui`
  targets are removed. `make install-ui` boots an isolated auto-approved
  harness and installs `gokr/niffler-ui` through the plugin manager (`cli
  install`), which clones the UI repo at its latest release tag, builds it
  against this harness (an untracked `go.work` keeps the SDK local), publishes
  `var/bin/niffler-ui`, and lets the user start it — it is never spawned as a
  service. The frontend's unit tests and typecheck moved to that repository
  too, so `make test` is the bus-contract suite alone again and `make dev`
  points at the UI checkout.
- **`/doctor` reports selftest coverage instead of silently omitting
  non-implementers.** WIRE.md promised that components without a selftest are
  reported as not implementing one, but core left them out of the fan-out.
  The report now carries `selftestMissing` and one `selftest (not
  implementing)` markdown row — coverage information, never a failed check.
  Both Go store engines (`store-sqlite`, `store-tidb`) also registered the
  hidden selftest (connect + put/get/rev/list/del roundtrip on a throwaway
  doc), which had made "all engines register identical tools" false depending
  on `NIF_STORE_BACKEND`. `t_core` covers the fan-out, the two never-
  overlapping lists, the probe total and the markdown row (no test covered
  /doctor at all before).

- **The bus-contract suite runs in a bounded pool: ~15 min sequential →
  ~2m42s with the pool on the dev box.** The ~60 test binaries each own a
  private NATS server and a temporary `NIF_ROOT`, so they already overlap
  safely; `scripts/run-tests.sh` now runs them with `TEST_JOBS` workers
  (default one per core, overridable per run; the script itself honors
  `NIF_TEST_JOBS`), captures each test's output to `var/test-logs/<name>.log`,
  prints one `ok <time> <name> — <NAME> TEST PASSED` line per test, dumps a
  failing test's tail immediately and keeps going — one run shows every
  failure — then summarizes with the slowest tests. The suite's output
  contract changes from live-streamed `OK:` lines to that summary plus
  per-test logs: `TEST_JOBS=1` restores sequential behavior and
  `NIF_TEST_VERBOSE=1` interleaves each test's captured output after its
  line (`2ecec27`).

### Removed

- **The desktop UI sources are gone from this repository (`ui/`).** The app is
  the interactive plugin `gokr/niffler-ui`, built and installed through the
  plugin lifecycle (`make install-ui`), and this checkout no longer carries a
  second, stale copy of its frontend, Wails bindings, icons and manifest — the
  split left the copy behind, so a reader (or an agent) could still find and
  edit a branch of the UI that nothing builds. `make build`/`make test` never
  included it; the `.gitignore` entries, the CI workflow comment and the
  manual's path references now point at the plugin repository (the research
  notes under `docs/research/` keep their historical `ui/…` paths).

### Fixed

- **A component that outlived its bus's reconnect budget stayed alive but
  deaf (issue #3).** After an outage longer than the NATS client's own
  reconnect window (~2 min), the Nim and Go SDK components kept running but
  never received another message: subscriptions never delivered again, no
  `reg.depart` was sent, and the catalog kept advertising tools nothing could
  reach — recovery meant killing the process. Both SDKs now probe connection
  health (a `Flush` every 2 s) and, once the connection has been unhealthy for
  `NIF_RECONNECT_GRACE_S` (default 180 s, deliberately above the client's
  patience), **re-attach**: re-resolve the bus URL (`NIF_NATS_URL` →
  `$NIF_ROOT/var/nats-url` → the well-known port, so a core restarted on a new
  port is found), redial with backoff, rebuild every subscription
  (call/event/tap) and re-publish `reg.publish` — no process restart. A
  deferred-announce component (`mcp-bridge`) registers `onReattached` /
  `OnReattached` to re-publish its possibly-drifted contract; ordinary
  components need no hook. `t_reconnect` and `TestReattachAfterOutage` kill the
  bus under a live component, restart it on a different port and assert a
  second `reg.publish` plus working calls. The TypeScript SDK does not
  re-attach yet.

- **`niffler-store-migrate` could exceed the bus payload ceiling on
  attachment pixels, and an invalid cursor could truncate a migration
  silently.** Every kind was paged at the full 1000-item `list` cap, but an
  `attachmentdata` document can hold 4 MB of base64 pixels — a page of them
  blows past the bus's 8 MiB `max_payload`, so that kind now pages one
  document at a time (source reads and target verification alike) while every
  other kind keeps the 1000-item page. A reply that claims `hasMore` with a
  missing or repeating `nextAfter` now aborts with `invalid list cursor on
  kind <kind>` instead of treating the page as the end of the kind.

- **A restart resurrected history a later trim had dropped.** The durable trim
  watermark (`conversation.trimThrough`) was honored only by the plain resume
  path: a conversation that committed a checkpoint and *then* trimmed kept
  `context_projection.retained` — the commit-time tail — and the projection
  resume read it verbatim, so every retained message the trim had dropped came
  back into the provider request while the meter restored post-trim usage.
  The exact failure the watermark exists to prevent, one restart away (and the
  common shape: compact, keep working, trim, restart). The projection resume
  now drops every retained ref at or below `trimThrough` (canonical history
  keeps them for `context_recall`) and re-inserts the same omission node the
  live trim wrote, so a restart is indistinguishable from a trim in flight —
  including the case where the trim reached past every retained ref.
  `t_compaction` grew the compact → trim → restart fixture that fails without
  the fix (asserting via `/export` that the dropped ids are absent from the
  assembled request and the pointer is present).

- **A conversation that trimmed before it ever compacted could never compact
  again — silently.** `trimTurns` puts the omission notice at projection index
  1 and `permittedCuts` offered the preferred cut from there, so the durable
  `covered.from` was the notice id, the commit guard refused it, and no event
  was emitted: the ladder trimmed generation after generation while nothing on
  the wire explained why compaction never committed. The offered cut set is now
  reconciled with the commit guard — a notice-starting span resolves its
  `covered.from` to the first canonical entry the checkpoint actually absorbs,
  a span with no canonical coverage is never offered — and **every** refusal
  exit of `attemptCompaction` emits an `ev.session.<id>.context` event
  (`compact:unavailable|failed|declined|invalid|stale` with a human-readable
  `detail`). `t_compaction` drives trim-first → compaction → restart end to
  end.

- **A background management call could stall a component's whole call
  stream.** The Go SDK ran every tool on the NATS subscription callback: a
  serialized `llm_models_source` (called by the models component's periodic
  refresh) waited on the writer barrier behind a streaming `chat`, and because
  nats.go invokes one subscription's callbacks serially, that blocked callback
  also stopped delivery of `llm_resolve` and every new chat for the length of
  the turn. Observed live: `llm_resolve` unanswered for 25 s while a chat
  streamed, then 2.7 ms the instant the refresh finished. Dispatch is now a
  per-component delivery loop: callbacks only enqueue, serialized handlers
  start only when no concurrent handler is running (the writer lock is
  acquired, never parked), and a waiting serialized call does not block later
  concurrent calls. `llm_models_source`, the provider component's read tools
  (`provider_list`/`provider_status`/`provider_active`/`provider_get`/
  `provider_models`) and the models component's read tools are registered
  `ToolConcurrent` so a slow network probe or a streaming chat can never delay
  a hot read; OAuth token refresh is serialized under its own lock. The SDK
  regression test pins that a queued serialized call does not stall an
  unrelated concurrent call.
- **Provider and model are now pinned together.** A conversation could store
  a `modelOverride` with no `providerOverride`; the model then resolved against
  whatever the harness-global active provider happened to be on each chat
  call, so another UI's provider switch silently sent the model to a provider
  that might not serve it while the conversation still displayed the old
  provider. A model-only session call now resolves the provider it belongs to
  and persists both fields in one header write; a legacy half-pin is healed on
  the runner's first load by pinning the provider the model currently resolves
  under; fresh subagents inherit the parent's provider pin alongside the
  model; the `session` schema documents `provider`; and an explicit provider
  override that fails is a loud error instead of a silent fall-through to the
  global default. `WIRE.md` states the invariant.
- **A failed runtime resolution no longer masquerades as current state in the
  TUI.** `llm_resolve` timing out kept the last-known-good provider/model in
  the header with no indication they were stale. The header now marks the
  selection (`!`) and retries the resolution once; a success clears the mark.
- **A round with an empty repo-map lane no longer discards queued edit
  diagnostics.** `drainMap` ended with `ct.diagStream.queue.setLen(0)`, so any
  round whose map lane was empty (gated, late, or default-off) wiped the
  diagnostics the edit tool had queued asynchronously — the fresh full30 run
  received zero diagnostic messages across 20 edits while
  gopls/pyright/nimtortoise/tsserver were all reported warm. Map and
  diagnostics lanes now drain independently (`drainMapQueue` /
  `drainDiagnosticsQueue`, each consuming only its own lane), and
  `t_context_drains` pins the ordering (`21b6c3b`).
- **The edit tool is never silent about diagnostics for a registry-known
  language.** The automatic diagnostics push after an edit returned empty in
  almost every path: the queued acknowledgement from the lsp component was
  discarded, so an accepted check looked exactly like no check at all, and the
  one loud path keyed off `E_LSP_SCOPE`, an error lsp stopped raising for
  sibling checkouts when it began indexing out-of-workspace files under their
  own root — "checked and clean" and "nothing happened" were
  indistinguishable. Silence is now reserved for files no `lsp_servers`
  registry entry claims (a .md file is nobody's language-server business) and
  for edits with no conversation to report back to; everything else names the
  `.diag` lane as the component words it, or says the check did not run and
  why. The verdict itself stays asynchronous on purpose: waiting for it made
  every edit pay for cold servers (`ea49f1f`).
- **`plugin_update` repairs stale artifacts on a no-op update.** A
  branch-pinned package was rebuilt only when `git pull` moved HEAD, so an old
  install record (no built commit recorded) or a manually deleted `var/bin`
  artifact stayed broken until a real release landed. The checkout commit is
  recorded at install, tracked source edits and missing binaries/runtimes
  count as changes, and the rebuild happens in place — keeping the old
  components running if the rebuild fails (`cf7ff2f`).
- **`core.spawn` answered `ok` for a component whose registration the catalog
  refused.** The supervisor started the process and the call returned
  immediately, so a component whose tool name clashed with an existing one (the
  classic first-component mistake — the namespace is flat and globally unique)
  looked spawned: the model saw `ok`, the component stayed alive and online, and
  nothing in the tool result said the registration had been rejected — core's
  stdout carried the reason, which no caller reads. A spawn of a duplicate tool
  name also left a supervised process behind, so the corrected re-spawn hit
  `component already supervised: <name>` on top of it. `spawn` now waits for the
  registration to be accepted (`NIF_SPAWN_WAIT_MS`, default 5000 ms, clamped
  250–120000) and fails the call when it is refused or never arrives: the result
  carries the catalog's refusal text (recorded by the catalog, not parsed from
  stdout — `catalog.lastRejection`) or the timeout, plus a bounded tail of
  `var/logs/<name>.log` as `logTail`, and the attempt is rolled back — replicas
  stopped, catalog entry dropped, nothing persisted — so the name is free for an
  immediate corrected re-spawn. A spawn whose component registered but whose
  store record could not be written (store down) now fails with `registered:
  true` and says the shape will not survive a restart, instead of a warning on
  core's stdout while the caller saw `ok`. `t_core` pins the refusal path
  (duplicate tool name), the rollback (no supervised leftovers, the name
  reusable) and the successful path's reported `tools`. `cli install` keeps its `INSTALL FAILED`
  marker for a whole-install refusal and now names the reason plugin_install
  returned (the refused component and core's text), `t_plugins` pins that.
- **`session`'s model argument updated nothing.** The model-arg block
  persisted the header's own stale value back — the argument was never
  assigned to the entry — so a model-only session call left the previous
  override in place and the turn resolved the global default. A dead
  `hasModel` declaration was removed with it.
- **`session`'s schema now publishes the arguments the handler already
  honoured**: `discovery`, `tools`, `maxRounds`, `maxCalls` and `maxTokens`
  (UIs had to send them schemaless), and the thinking error text names `max`
  among the valid efforts.
- **`store_migrate` no longer exits 0 while dropping kinds.** Its probe list
  was stale both ways — it asserted kinds that never existed
  (`config`/`expert`/`hooks`/`skill`) and missed five real ones (`spill`,
  `contextreceipt`, `agentnotice`, `approval`, `mcp`) — and verification
  compared against that list, so a migration that dropped kinds still reported
  success. The probe list is now a verified kind census, verification compares
  the kinds the migration actually carried, and `--force` is honoured (the
  target is moved aside as `<name>.<timestamp>.aside`). Verified end-to-end:
  six kinds seeded barrel→sqlite, all found, written and verified.
- **`store`'s barrel engine answers bad-request for a `put` without
  kind/id/value**, like the Go engines already did — previously `$` on a nil
  `JsonNode` produced a SIGSEGV that the supervisor masked as a component
  restart.
- **A restarted conversation keeps a durable pointer to its trimmed span.**
  The `trimThrough` reload path re-inserts the omission notice, so compaction
  state survives a restart.
- **`recall` `{mode: "search"}` refuses an explicit session that is not the
  leased caller's own conversation.** Direct bus callers keep unrestricted
  access; `t_recall` asserts both paths.
- **A tolerated dotted tool name dispatches as its resolved bare name.**
  `invokeTool` used to dispatch the dotted spelling as its literal tool name.
  Timeout precedence is documented: the tool cap applies to unbounded callers;
  a deadline-bounded caller keeps its own.
- **A hooks event matching two specs fires once.** A 256-entry
  (envelope id, command) dedup ring replaces the previous double fire.
- **`cli`: `--timeout 5` (space form) consumes the next token**, and `wait`'s
  positional seconds argument is guarded instead of dying on an uncaught
  `ValueError`.
- **builder's `defines` is a real array.** The SDK publishes the array schema
  and decodes `argStrSeq` (the macro had no bracket-expression branch, and `$`
  on one was invalid); the Nim branch passes its 300s budget to `runCmd`; and
  the build tool registers an `x-harness` sessionId with a `cancel.builder`
  side-channel (bash's pattern), so a cancelled turn no longer leaves the
  compile running. The SDK's tool wrapper also publishes `__session.session`
  as `comp.sessionContext` for block-form handlers.
- **The compaction tool's transport cap is core's 600000 clamp ceiling**, so
  `NIF_COMPACTION_TIMEOUT_MS` configurations between 121s and 600s are no
  longer cut off by the tool's own smaller cap.
- **console renders non-envelope boot traffic**, and result/error lines echo
  a shortened envelope id and attribute themselves through an id→tool map,
  instead of appearing as unattributed bare payloads.
- **Headless dialog results are honest**: `dialog_ask` answers `no-display`
  distinctly from `timeout`, and `dialog_show` reports `shown` from the
  backend's real exit status (`|| true` removed) and echoes the normalized
  kind.
- **Opt-in selftests registered in `grep`, `logfile`, `observe` and `hooks`**
  as WIRE.md describes: quick wiring checks, plus deep checks — a real bounded
  rg probe, a record through the real sink, a record through the real dedup
  ring, and the temp-file stdin pipe. `niffler`'s boot restore also says what
  it skips (a manifest-declared stored component) instead of continuing
  silently.
- **tests: hermetic LLM credentials, and the notice hold pinned where it is
  read.** Two environment-dependent failures hid behind "passes in CI":
  `startComponent` scrubbed nothing, so a developer shell carrying
  `NIF_OPENAI_*` into every sandbox made `t_provider`'s lifecycle checks (which
  assert the environment fallback is absent) fail locally while CI passed —
  the scrub runs before `extra`, so `compaction_live_smoke`'s deliberate
  credentials still win. And six agent suites set `NIF_AGENT_NOTICE_HOLD=0` on
  the agent component, but `noticeHoldEnabled()` is read by the runner, which
  inherits core's env — so the hold stayed on, and on a fast machine a settling
  job folded as one more step mid-turn, drifting the stub LLM's scripted stage
  counter. The hold is now pinned on core in `t_agentcont`, `t_agentdepth`,
  `t_agentfork`, `t_agent`, `t_agentnotice` and `t_agentp3`.

### Added

- **bench: a DeepSeek Harness (dsh) lane**, so Niffler can be paired against
  DeepSeek's first-party harness on the same tasks and model.
  `bench/adapters/dsh.mjs` drives DSH's `sdk-minimal` JSON-RPC profile — one
  process per task workspace, `initialize` selecting `deepseek-official`,
  model `deepseek-v4-flash` and native effort `low`, the session retained
  across feedback rounds — with an isolated `DSH_HOME` and first-party
  `DEEPSEEK_API_KEY` (never LLM Gateway); usage and tool-call counts come from
  SDK `session.event` notifications and raw JSONL sessions stay under the
  cell's `dsh-home/sessions` for audit. The lane is opt-in
  (`--harness niffler,dsh`), not part of `--harness all`, requires a built
  DeepSeek Harness CLI (`DSH_BIN`/`DEEPSEEK_HARNESS_BIN`), and ships with a
  mock fixture and adapter tests; an SDK startup/turn error is an error cell,
  not a zero-token score. The Niffler harness root also excludes
  `AGENTS.local.md` from the injected context, alongside `AGENTS.md`. A first
  full30 paired report at low effort is included
  (`bench/reports/full30-direct-dsh-rc3-low-report.md`) (`11a9257`,
  `ec94e3f`, `17fac99`).
- **docs: JEV research note** (`docs/research/JEV.md`) — a map of the Jev
  decision-model control layer (TypeSafe's parallel question primitives
  `noul`/`choice`/`score` and the OpenJEV reimplementation) and how each piece
  would map onto Niffler. Explicitly a decision aid, not a plan.
- **docs(zh): both manual banners state the sync status precisely.** The
  Chinese manuals still reflect the pre-audit manual (9 audit-era sections
  missing, every body stale); the vague "may lag" banner now names exactly
  what is missing, states that the English source is authoritative, and says a
  full re-translation is a dedicated pass (tracked as issue #74).
- **AGENTS.md names the real prompt-cache fields.** The paragraph referenced
  `cacheHitTokens`/`cacheHitRatio`, which exist nowhere; it now names the
  nested `cache {prompt, read, hitRate}` and the header's
  `cachePrompt`/`cacheRead`/`cacheHitRate`.
- **A conversation's runner answers while it waits for a human approval.**
  `askHuman`'s wait loop used to pump nothing: a session call that arrived
  while a turn sat at an approval prompt went unanswered — not even the
  instant "busy" refusal a tool dispatch gives — until the approval timed
  out (300s default), which read as a hang and left the caller's deadline to
  expire. The approval wait now pumps the same idle surfaces a dispatch wait
  does (core's `svc.core.call`, a runner's busy/cancel/steer/advice/nested
  surfaces), a `__cancel` control aborts the wait as a denial so a stop lands
  promptly, and nested approval questions (reachable through those pumps) are
  denied immediately instead of opening a second blocking wait inside the
  first — the human can answer one modal at a time.
- **Turn cancellation also aborts a concurrent tool-call wave.** The
  single-call dispatch had the cancel-abort path (publish `cancel.<component>`,
  short grace for a partial reply, `TurnCancelled`); a wave of parallel tool
  calls ran out its timeouts instead. The wave loop now marks the remaining
  calls cancelled and returns, so the round boundary ends the turn as
  cancelled instead of waiting on dead work.
- **Stale interactive clients are swept from the catalog.** External clients
  (TUIs) have no supervisor to match their pid, so a hard-exited TUI — a
  `/restart` successor, a killed terminal — left its `tui-<hex>` entry
  registered forever. The system catalog now checks client pids for liveness
  every 30s and drops the dead ones, which also keeps `clientCount` (and the
  autostarted core's shutdown) honest.

- **Plugins now build real language projects through `builder.build_package`.**
  Manifest v2 packages declare their own `package.json`/lockfile,
  `go.mod`/`go.sum`, or Nimble files and provide a bounded argv recipe plus
  an artifact runner (`executable` or `node`). `plugins` remains responsible
  for clone/update/install/remove and lifecycle records; `builder` copies the
  clone into an isolated workspace, injects only the platform SDK paths,
  executes the recipe, validates the declared artifact, and publishes it
  atomically. Recipes may combine toolchains, so a Wails desktop plugin can
  run `npm ci` followed by `wails build` and publish an interactive executable.
  Nim, Go, and TypeScript use the same seam, while manifest v1
  source components remain compatible. Updates build the replacement before
  stopping the old component.

### Fixed

- **CI: the test workflow had been failing before any test ran.** Every run on
  `main` (doc-only commits included) died at "Native and Nim dependencies", with
  `make test: skipped`, and the log's last lines were
  `Error: Build failed for the package: futhark` / `collect2: error: ld returned
  1 exit status` on a link line ending `-lclang`. `futhark` is a transitive Nim
  dependency (bitbarrel → lz4wrapper → futhark) whose build tool `opir` links
  libclang, and `install-native-deps` installed everything *but* `libclang-dev`;
  Debian/Ubuntu also keep `libclang.so` under `/usr/lib/llvm-<N>/lib`, off the
  linker's default search path, and nimble builds futhark in its own directory
  where this repo's `config.nims` does not reach. It stayed invisible locally
  because any machine with futhark already built never relinks it. Fixes:
  `install-native-deps` now installs `libclang-dev`; `install-nim-deps`
  exposes the library directory to the linker for the install
  (`LIBRARY_PATH=/usr/lib/llvm-<N>/lib`); and `make doctor` probes the
  *library*, not just the `clang` binary — `clang: OK` was true on the failing
  runner while the build died. Reproduced and verified locally: without the
  path, the exact `cannot find -lclang`; with it, `opir` links.
- **CI runs the server gate, because the UI half cannot run in a bare
  checkout.** `make test` also runs `test-ui`, whose typecheck needs
  `ui/frontend/wailsjs/**` — Wails-generated bindings (gitignored, produced by
  `wails build`) that a fresh clone has nowhere to get from; the run stopped
  there with `Cannot find module '../wailsjs/go/main/Bridge'`. The workflow now
  runs `make test-server` (the 60-test bus-contract suite) and documents why the
  UI half is a local check until CI generates the bindings. The frontend's
  dependency-free unit tests are outside the workflow too.

- **manual `/compact`: the context gauge reflects the compaction immediately.**
  A commit zeroes the measured prompt size on purpose — the new projection has
  not been through a provider yet — and the gauge reads `usedTokens` from a
  status frame, so after `/compact` it kept showing the pre-compaction number
  until some later turn happened to measure the smaller prompt. (The automatic
  path never showed this: the compaction happens inside a turn, and the very
  next request re-measures.) The manual path now publishes a status frame with
  the local estimate — `usedTokens`, the window, `reason: "reset:compact"`,
  `generation`, and `estimated: true` so nothing pretends it was measured — and
  the next request's measured usage replaces it. A *declined* compaction
  publishes nothing, so the gauge can never show a size for a compaction that
  did not happen. The UI notes it (`context compacted — the size shown is an
  estimate until the next request re-measures it`), localized in all three
  languages. `t_compaction` asserts the frame, its fields, and the decline's
  silence; the MANUAL documents the frame under `/compact` (EN + both zh).

- **A stop during LLM retry backoff waited out the whole delay.** The
  transient-failure backoff was a plain `sleep`, so a `__cancel` queued
  unread for up to the maximum backoff. The wait is now sliced and pumped, so
  the cancel flag is raised within a quarter second and the retried dispatch
  aborts itself.

- **lsp: scope is a bound, not an equality — work outside the workspace is no
  longer refused.** `hLsp` refused any path outside the conversation workspace
  (`E_LSP_SCOPE`), which an agent hits constantly: sibling checkouts, git
  worktrees, a second repo. Worse, the edit tool's diagnostics push swallowed
  that refusal as "no server configured for this extension" — a whole session of
  edits in a sibling clone (`~/git/niffler` from a conversation whose workspace
  is `~/git/nifflerprod`) produced zero diagnostics and zero signal. A file
  inside the workspace keeps the workspace root (warm servers reused); a file
  outside it is indexed under its own marker-derived root
  (`deriveRootUnbounded` — a worktree roots at its own top, where `.git` is a
  *file*), and the reply names it in `workspaceRoot`. `E_LSP_SCOPE` survives for
  the two cases that matter: a `..` component, and a marker walk that reaches
  `/` or `$HOME`. The edit tool now also reports the out-of-scope refusal when
  it does happen, instead of going silent.
- **config.nims declares the local SDK path.** The Makefile and nimble tasks
  pass `--path:sdk`, but `config.nims` is what everything *else* reads — a bare
  `nim check components/x/main.nim` and every language server driving
  nimsuggest. Without it `import niffler/sdk` failed and the fallout was ~100
  phantom "undeclared identifier" errors: querying
  `components/recall/main.nim` in-workspace returned 110 diagnostics / 103
  errors, all cascading from `cannot open file: niffler/sdk`. Attached to an
  edit, that is worse than no diagnostics — the model would chase errors that
  do not exist. `nim check` with no flags is now clean.
- **core: an empty provider reply no longer ends a turn as if it were an
  answer.** A round that returns HTTP 200 with no content *and* no tool calls
  was accepted as the final reply, so the turn ended with `""` and the caller
  saw a silent no-op — in the Multilingual-10 bench one cell (vuejs/core-11739)
  burned 29 minutes that way and surfaced only as `candidate patch is empty`,
  indistinguishable from a bad patch. Two shapes now diverge by
  `finish_reason`: `length` (the provider cut the reply at the output cap
  before any content — a thinking model can spend the whole budget on
  reasoning) ends the turn with an explicit error; anything else is re-asked up
  to `NIF_EMPTY_REPLY_RETRIES` (default 2) times *invisibly* — nothing is
  appended, so the frozen prefix and its cache are untouched, and the model is
  never told (a provider hiccup is not its mistake). Exhausting the retries
  ends the turn as `turnError` and persists a `role: error` record with
  `error: "empty-reply"`, so drivers and the bench see an infrastructure
  outcome instead of a capability failure.
- **bash: the 60s ceiling is gone.** The tool's schema pinned
  `x-harness.timeoutMs` to 60_000 while every other tool gets the harness's
  120_000 — so a slow build was killed by *core* (which discards the output
  captured so far) and no `timeoutMs` above 60s could take effect. The call
  wait is now 600_000, the command budget defaults to 120_000 and is capped at
  570_000, i.e. the component's own timer always fires first and reports
  `exit 124` *with the output so far*; both messages name the two real options
  (`timeoutMs`, `run_in_background`). The description also stops implying that
  `cd`-ing to the workspace is the way to work there: the shell already starts
  in it.
- **recall: `context_recall` is on-demand, not hidden.** It was registered
  with `x-harness.hidden: true` while every prune/trim notice tells the model
  to call it with the ref verbatim — and a hidden tool is invisible to exactly
  that caller (`discover` never lists it, `invoke` refuses it: "tool is not
  available through invoke"). Dropped history was reachable only by reading
  the store directly. It is now `onDemand` + `sessionId` (the runner injects
  the conversation), which keeps the two properties that matter — out of the
  frozen direct set, behind an explicit discover+invoke — and makes the
  notices' advice actionable. Covered by a new `tests/t_recall.nim`, which
  asserts the registered flags (this shipped broken because the component had
  no test at all).
- **bench: a cell can no longer fetch the upstream fix unnoticed.** The first
  rerun on the new stack had carbon-3005 (PHP) flip fail→pass by fetching
  `https://github.com/briannesbitt/Carbon/pull/3005.diff` — a SWE-bench
  instance is derived from a merged upstream PR, so its gold patch is public
  (it also crawled the maintainer's issue pages). The prompt's
  knowledge-isolation rule was collateral damage of the previous change: the
  old "do not fetch anything from the network" covered it, and its replacement
  only forbade hunting for the hidden tests. The task prompt now says it
  directly — the issue text is the only specification; do not look up the
  upstream project, its issues, pull requests or patches — while keeping the
  compile/existing-tests permission the earlier edit was actually after (and
  dropping the now-duplicated wording from step 3). Prompt rules are not
  enforcement, so the pipeline records it too: `transcriptShape` collects every
  external URL a cell reaches (fetch invokes, and `curl`/`wget`/`git clone`
  bash commands; loopback ignored) as `leaked`/`leakUrls` in `result.json`,
  `run.mjs` warns per cell, and `report.md` marks the row `⚠LEAK` with a
  per-combo count and a CSV column. Limit, stated so nobody over-trusts it: it
  sees tool-level web access, not a compiler downloading modules.
- **ctx: the admission reserve is the model's declared output cap, and the
  llm adapter clamps the completion at dispatch — the provider-side overflow
  both layers had to agree on.** Providers count the requested `max_tokens`
  against the window at admission, but core held back a fixed 16K while the
  catalog declared DeepSeek's output as 384K: a 736,803-token prompt plus
  the 384,000-token completion overflowed the provider's 1,048,576 limit
  while the prompt alone fit the harness's 1M window — and overflow recovery
  re-admitted the candidate against the same wrong target, so the retry was
  byte-identical and refused again. Core now carries the resolved
  `limit.output` (`llm_resolve` already returned it): `outputReserve(p)`
  uses it, the admission target becomes `window − declared output` (floored
  at half the window), and the 75% warning tracks that effective line;
  `NIF_CTX_RESERVE` still overrides and 16K remains the unknown-model
  default. `llm`'s `fitOutput` independently clamps the requested output to
  the headroom the serialized prompt leaves (messages plus frozen tool
  schemas), so neither layer's estimate can push a fitting prompt over the
  provider limit (`448a6e9`; `t_ctx_accounting`, `components/llm/main_test.go`).
- **retry: failure budgets are split by kind, and a timed-out tool keeps its
  partial output.** A hinted 429 is safe to wait out indefinitely, but a
  stream timeout may already have billed output and a refused local connect
  is cheap: `RetryPolicy` gains `maxStreamRetries`/`maxConnectRetries`/
  `retryAfterCapMs` (defaults 2/2/1h, tunable per budget with
  `NIF_LLM_MAX_STREAM_RETRIES`, `NIF_LLM_MAX_CONNECT_RETRIES`,
  `NIF_LLM_RETRY_AFTER_CAP_MS`) and `RetryKind` classifies each failure. The
  partial tool output a timeout produced is preserved in the error record
  instead of discarded (`060b5d1`, `9bbe3e8`; `t_retry_unit`).
- **core: session calls are forwarded asynchronously, so one slow turn no
  longer blocks another conversation's call.** A session call used to block
  core's `svc.core.call` pump for the whole turn; concurrent requests (a
  second UI saving its model) were stashed in `ct.pending` until the first
  turn ended and timed out behind it. Each call now routes on a private
  inbox and completes from the pump's idle slot — different runners make
  progress concurrently while a runner still serializes its own
  conversation (`17ed5b3`; regression in `t_core`).
- **agent: queued turn events are applied before the busy cache is read.**
  The SDK drains the call binding before the `ev.session.turn` tap, so a
  tool call arriving just as a child turn finished could read the child as
  still busy — `agent_ask` queued an answer that was already available, and
  a steer could be published into a subscription that no longer existed and
  silently lost. The taps are now pumped (bounded) before `liveTurns` is
  read, the pattern `requestChildTurn` already used (`5f40e71`).
- **web UI: a conversation's model pin is dropped when the provider moves.**
  The pin was chosen under one provider, so a switch that moves the backend
  clears it and the newly active provider's default applies — the pinned id
  may not exist there. Re-selecting the already active provider keeps the
  pin. Mirrors the TUI behavior (`0f98251`).
- **plugins: refless installs update from their clone's branch, and a
  branch-pinned install is never repointed at a release tag.**
  `plugin_update` refused with "no tracked branch ref to pull" for
  `file://` installs made without an explicit ref; it now reads the
  checked-out branch from the clone and records it. Separately, a package
  installed at a branch (the user asked to track main) was removed and
  reinstalled at the newest tag on first update whenever main was ahead —
  a silent downgrade; the tag move now requires the recorded ref to
  actually name a tag (`2488938`, `28fcb07`).
- **install-lsp: the summary counts only servers this run actually
  installed.** `ok()` bumped the "newly installed" counter on the
  already-present branches too, so a fully provisioned host re-reported
  "11 newly installed" while having installed nothing. `ok` now means
  verified and `new` means installed now, and the line also reports the
  available count the listing finds (`727212c`).

- **lsp: a configured-but-unrunnable server both reported "ok" and wasted a
  warm slot.** `install-lsp.sh` only checked for a JRE on the branch where
  `jdtls` was *missing*, so a present jdtls wrapper with no `java` on `PATH`
  installed cleanly and then died on every query (`FileNotFoundError:
  'java'`) — and because warmup pre-starts a workspace's most prevalent
  languages, the dead server also held one of the two warm slots for the whole
  conversation. Java now gets a runtime: `install-lsp.sh` verifies JDK 17+
  whenever jdtls is used and installs a user-local JDK 21 under
  `~/.local/share/niffler-lsp/jdk` (sudo-free, like the server downloads).
  The version probe was itself part of the bug: grepping the first number out
  of `java -version` reads the *shell's* error line ("line 206: java: command
  not found" → 206 ≥ 17), so a missing runtime parsed as a modern JRE; it now
  matches a real `version "NN"` field.
- **lsp: servers can declare the runtime they need (`requires`), so a missing
  one is reported instead of spawned.** jdtls declares `java`, csharp-ls
  declares `dotnet`. `warmup` lists them in `skipped` ("jdtls (needs
  'java')") and a query fails fast with `E_LSP_UNAVAILABLE` — no process is
  started that can only die, and no warm slot is spent on it.
- **edit/git: the read tools declare the effect they have, so fabric stops
  serializing read-only batches.** `read` and `git_status`/`git_diff`/
  `git_log`/`git_show`/`git_blame` were registered `parallel: true` with no
  `x-harness.effect`, and the default is `write` — the batch host ran them one
  at a time, leaving the concurrency cap idle for the whole tool. The only
  write `read` can make is a correction to the per-file seen-state it owns
  (losing one is a hint loss, never a correctness loss); `review_receipt`,
  which stores receipts, deliberately stays a write.
- **edit: the `write` description builds its cap from the knob that controls
  it.** It hardcoded "Cap 900KB" while `NIF_WRITE_MAX_BYTES` overrides the real
  limit, so a lowered cap produced a tool whose own description lied.
- **lsp: `NIF_LSP_BIN_DIRS` entries are tilde-expanded.** The list was split
  on `PathSep` and used verbatim, so the `~/...` form the MANUAL documents
  never matched a server. A leading `~` now means the user's home.
- **lsp: `..` is refused in the argument as given.** `resolvePath` joins with
  `/` and Nim *normalizes*, so `../hidden.nx` reached the scope check already
  rewritten to `<root>/hidden.nx` and the call answered `E_NOT_FOUND` — a path
  the caller was never allowed to name reported as absent. The refusal now
  runs on the raw argument first; absolute paths outside the workspace stay
  allowed (scope is a bound, not an equality).
- **web UI: deleting a conversation goes through core's
  `conversation_delete`.** The SPA trimmed raw `store` records by hand: it
  could not stop a live runner (which resurrects what it writes) and left the
  `sessionmeta` lineage and durable `agentjob` rows behind. One approval-gated
  core call does what core's own control does.
- **Makefile: a multi-file component rebuilds when its sibling sources
  change.** `var/bin/lsp` listed only `components/lsp/main.nim`, so editing
  `roots.nim` rebuilt nothing and `make test-lsp` silently ran the previous
  binary (found while gating the tilde fix). `NIM_SRCS`/`GO_SRCS` are
  wildcards — a hand-written list rots the same way — `_test.*` is filtered out
  (only the test target compiles it), and `var/bin/test_t_lsp` depends on the
  component sources it imports.
- **tests: `t_recall` now reads `reg.publish` for what it is, and passes.**
  The announcement carries the registration object itself, not an envelope, so
  the test's `payload`-based drain captured nothing and the three assertions it
  exists for — `context_recall` is registered, `onDemand`, and `sessionId`, the
  ones that keep the trim/prune notices' advice actionable — never ran. It also
  waited on a subscription opened *after* the spawns (announcements are
  fire-and-forget: recall announces while store is still opening its database),
  and the resulting nil reached a `check` detail, where `$` on a nil JsonNode
  dereferences — so the run ended in SIGSEGV rather than a report. Both
  announcements are read off the pre-spawn subscription now, parsed as JSON,
  with guarded details. (`t_recall` never passed; `make test-recall` is green.)

### Added

- **Workspace set: a conversation knows the trees that belong to its project.**
  `core/workspace.nim` answers the question every path-scoping component was
  answering on its own: primary workspace, plus its linked git worktrees
  (`git worktree list --porcelain`) and sibling checkouts of the same
  `remote.origin.url` — including a sibling cloned from a local path, whose
  origin *is* that path. Mostly best-effort: no repo, no git, a weird remote →
  just the primary. Injected for tools that declare the workspace policy as
  core-owned private context `__workspace = {root, roots}`, cached on the
  nested state (a ref, so it survives `CoreTools`' by-value copies) and
  **never** rendered into the frozen prompt or a tool schema — worktree
  awareness is data for dispatch and components, so a worktree appearing
  mid-conversation widens what components accept without invalidating a
  conversation's cache. First consumer: `lsp`, which indexes a file inside a
  declared root as that tree (its own server instance) instead of deriving a
  root or refusing. Tested hermetically against real repositories
  (`tests/t_workspaces.nim`).

- **edit→lsp diagnostics are asynchronous (`svc.session.<id>.diag`).** An edit
  no longer waits for a language server: it asks the `lsp` component with
  `{async: true, session, first, last}` (fire-and-forget, acknowledged
  `pending`) and the check runs in the component's idle seam — a cold
  rust-analyzer/jdtls legitimately needs minutes. The rendered result is
  published on the conversation's `.diag` subject when the server answers (or a
  one-line note when it cannot), and the runner drains it (`pumpDiag`) and
  appends it as append-only history, exactly like the repo-map `.map` lane:
  never the frozen prefix, newest text per path wins so five edits to one file
  cost one message. The Multilingual-10 run paid **39 blocking 25s waits (~16
  minutes) that all answered "server busy or still indexing"** — repeated cost
  for no information, because "ready" meant the process had started, not that
  it had indexed. Range scoping moved into the lsp component with it
  (structured, off the parsed diagnostics instead of re-parsed text), and
  `components/edit/diagformat.nim` plus its unit test are gone with the inline
  renderer.
- **`context_recall {mode: "search"}` — grep the conversation's whole history.**
  A ref answers "give me *that* document"; nothing answered "which messages
  mentioned X?" once a trim had dropped them from the projection (a trim names
  only an id range). The new mode scans the canonical `message` documents,
  including trimmed/compacted-away ones, and returns bounded one-line hits
  (`{id, role, seq, snippet}`, default 20, `role` filter, case-insensitive and
  matching the whole record so a hit inside tool-call arguments is found) whose
  `id` is then a valid `canonical` ref for `mode: "full"` — hit list first,
  bodies only for what matters, since pulling a dropped span back wholesale
  would re-inflate the window that was just trimmed.

- **The manual in Chinese.** `docs/MANUAL.zh.md` and `docs/MANUAL.zh-TW.md`
  are complete translations of `docs/MANUAL.md` (identical section headings,
  links and table shape; the translation banner says AI-autotranslated). The
  READMEs link them, and they link back to English/Simplified/Traditional, so
  the whole manual is now reachable in all three languages.
- **Manual `/compact` reports the real refusal and keeps its model identity.**
  A live 67%-full conversation had hundreds of legal cuts, but the auxiliary
  summary hit the old 2048-token output cap (`finish_reason: length`). Core
  collapsed that invalid/truncated candidate into “compactor declined or no
  permitted cut,” falsely blaming cut eligibility. The shipped compactor now
  recognizes length truncation as the stable `summary-output-truncated`
  decline, manual controls return structured failure detail, and the default
  summary cap is 4096. Auxiliary summaries also inherit the parent
  conversation's resolved provider/model instead of following a mutable global
  provider switch.
- **Manual compaction: `/compact`.** Runs the conversation's replaceable
  compactor on demand — a verified checkpoint replaces older history, with
  no LLM turn and no user message — instead of waiting for the automatic
  pressure ladder. The core control is a content-less session call
  (`{sessionId, compact: true}`, trigger `"manual"`) answering
  `{compacted, beforeTokens, afterTokens, generation}` or an explicit
  decline (no compactor configured / compactor declined / no permitted
  cut); a decline never silently falls back to lossy trim. The web UI
  exposes it as a builtin slash command; the TUI ships its own `/compact`
  in niffler-tui (`448a6e9`; `t_compaction`, `t_controls`).
- **agent: subagents v2 continues — the autonomous wake, delegation depth,
  keyed leases, durable mail and `agent_ask`.** Follow-ups to the
  settlement-notice entry above:
  - **Autonomous wake (`fc770e3`)** — a background child settling while its
    parent was idle left an `agentnotice` nobody read until the human
    spoke again. The agent component now publishes a fire-and-forget
    `session {wake: true}`; `ensureRunner` spawns the parent's runner on
    demand and the runner admits the wake only when `NIF_AGENT_WAKES`
    (default 3) consecutive wakes are unspent, pending notices exist, and
    wakes are enabled. The budget is derived from the stored wake-marked
    messages, so it survives runner restarts; the human's next message
    resets it. An admitted wake appends a notice-marked user message,
    drains the notices and runs one normal turn — the parent conversation
    moves on its own and the request prefix stays append-only. A declined
    wake persists nothing and the notice stays pending for the pull lane.
    A notice that lands during a live turn holds that turn open one more
    step so it cannot close over a child that just finished (a burst folds
    in one drain; `NIF_AGENT_NOTICE_HOLD=0` restores the previous timing),
    and niffler-tui renders folded notices and wake prompts as dim
    machinery rows instead of dropping the event.
  - **Delegation depth cap + keyed nested leases (`f1ef4c2`)** — recursion
    is bounded by a depth cap, and the nested-call proxy's leases are keyed
    so an outer program's tool lease survives an inner `agent_run`.
  - **`agent_ask` and durable parent mail (`34e8433`)** — `agent_ask
    {session, question}` returns a continuation's answer (idle child:
    directly, activation ledgered; mid-turn: queued as durable mail and
    delivered at the child's next turn top). `agent_steer` to an
    idle/retired child used to vanish into a subscription nobody drained;
    between turns it now queues on the same mail lane. Mode-sensitive task
    wording (fresh/fork/continuation) and the delegation-scope statement
    (approvals belong to the parent's human, budgets are fixed at start, a
    denial is a reported limitation, never retried) land in both tools'
    schemas, first turn only.
- **web UI: the SPA joins the UI lease registry.** The browser UI now
  registers with core's UI registry alongside the TUIs (one identity per
  tab, minted by the bridge and kept in `sessionStorage`), so mixed TUI/web
  setups coordinate instead of silently sharing a conversation. The header
  shows the registry's display number; opening a held conversation reports
  the holder by number and offers a fresh conversation instead; the ~20s
  lease renews every 5s, a claim lost while frozen moves the tab to a new
  conversation, `beforeunload` releases best-effort, and registry outages
  degrade to the legacy broadcast approval path (`794f062`;
  `uiRegistry.test.mjs`).
- **core: `/export`** — `session {sessionId, export: true}` returns the
  exact provider request the next turn would send (messages, tool schemas,
  model, provider, `reasoning_effort`) with no user message, LLM call or
  store write; built in lockstep with the `llmArgs` construction so the
  dump is faithful for reproducing a request (`87b14bf`).
- **read: a whole read of a large file returns the lsp outline.** A whole
  read (no explicit `offset`/`limit`) of a file above
  `NIF_READ_OUTLINE_LINES` (default 1000, 0 disables) asks the lsp
  component for `documentSymbol` and returns the outline — every symbol
  with kind, name and one-based position — plus window pointers (12 ranges
  per call) and the `offset=1` dump-anyway escape hatch. Language-agnostic
  (the registry is data; every failure falls back byte-identically to the
  normal content read), the outline delivers no bytes so the conversation's
  seen-state is preserved, and a per-call budget of 2 outlines bounds
  batch latency. Live: a 1277-line file costs 4.1KB instead of ~45KB of
  content (`0e3e070`).
- **plugins: the component registers a slash surface.** `/plugins`,
  `/plugins-search`, `/plugins-install`, `/plugins-update` and
  `/plugins-remove` are registered (namespaced by component name, bound to
  their tools), so UIs can list and manage packages through the normal
  approval path instead of hand-calling the tools (`111b971`).
- **systemprompt: deterministic prompt slots (`prompt_hint`).** Components
  and plugins can register prompt fragments into named slots
  (`efficient_tools`, `after_instructions`, …) through a hidden
  `prompt_hint` tool; contributions sort by source/key and a repeated
  key replaces its own contribution, so the same registrations always
  compose the same prompt. Registration affects only prompts composed
  afterwards — frozen conversations are never rewritten (`a506618`;
  `t_systemprompt`).

- **lsp: Ruby and PHP language servers** — `solargraph` (`.rb`, `.rake`,
  `.ru`, `.gemspec`) and `intelephense` (`.php`, `.phtml`) are now built-in
  registry entries, and `install-lsp.sh` installs them (intelephense via npm,
  which needs no PHP runtime on the host; solargraph via a user-local gem, and
  when Ruby itself is absent the failure names the install, like the .NET
  path).
- **lsp: warmup picks by cost class instead of raw extension count.** A
  workspace's languages are censused as before, but *cheap* servers (those
  that index nothing — bash-language-server) no longer compete with the
  language the task is written in for the heavy-server budget: heavy picks are
  capped by `NIF_LSP_WARM_MAX` (2), cheap ones by `NIF_LSP_WARM_CHEAP` (1,
  and only from 2+ matching files), and `NIF_LSP_WARM_TOTAL` (4) ceilings
  pre-started processes per workspace. Before this, a repo full of `.sh` files
  routinely spent one of the two slots on bash-language-server.
- **bench: cell checkouts no longer rewrite the task repos' symlinks.**
  `prepareRepo` used Node's `cpSync(..., {recursive: true})`, whose default
  resolves symlink *targets*: terraform's ten relative links (testdata
  roundtrip states, the plugin-protocol `.proto` files) landed in the cell as
  absolute paths, and since the cell's `base` commit holds the originals,
  `git diff base` recorded every one of them as a change the agent never made.
  That is patch noise at best and a spurious `invalid` verdict (tests passed,
  protected files touched) whenever such a link sits under a test path; it hit
  8 cells across the Multilingual runs (terraform 10 hunks, jekyll 8, plus
  axum/php-cs-fixer/jq). `verbatimSymlinks: true` keeps the original links.
- **bench: three tooling bugs that each silently invalidated or killed a run.**
  The SWE-bench importer wrote a hardcoded column list, dropping
  `eval_script`/`eval_type`/`image`/`log_parser` — and `verify.mjs` routes on
  `eval_script` to pick the 5.x harness venv, so imported SWE-bench Multilingual
  cards graded under the classic 4.x path instead. `--pull-images` invoked
  swebench's `prepare_images`, a *builder*: pointed at Multilingual rows it
  built base/env images from Dockerfiles (base images are not published) and
  died on a dead `mvnd` download for the Java rows. It now pulls the card's
  `image` ref — exactly what `run_evaluation` does at grading time — and falls
  back to the builder only for cards without one (SWE-bench Verified). The
  niffler adapter also inherited `NIF_AUTOSTART=1` from the caller, so driving
  the bench from inside a Niffler session made the private harness treat itself
  as UI-autostarted and exit after the 60s boot grace, stranding the run's
  `cli call session` children on a dead bus; the adapter now pins it off.
- **bench: the private bus was capped at the NATS default 1 MiB payload.**
  Core warns about this at boot and it bites exactly where it hurts — a long
  SWE transcript whose tool output exceeds 1 MiB cannot be published and the
  turn dies. The adapter now spawns its `nats-server` with
  `--max_payload 8388608`, matching what core spawns for its own bus.
- **DeepSeek turns can no longer be silently length-capped or silently
  interrupted.** DeepSeek's Chat Completions reference documents only
  `max_tokens`; the llm adapter sent `max_completion_tokens`, which is ignored
  there, so the server default applied — 8K non-thinking, 64K thinking, 128K at
  effort `max` — and a long agent turn ended truncated at
  `finish_reason: "length"`. The adapter now picks the field the provider
  honors (`lengthCap`), turns an interrupted generation (`aborted`,
  `insufficient_system_resource` — delivered as HTTP 200, so they used to read
  as successful turns) into a transient `stream error` the retry policy acts on,
  logs truncation, and carries `finish_reason` on the result; the Anthropic
  (`max_tokens`) and Codex (`response.incomplete`) lanes normalize into the same
  vocabulary. `core/retry.nim` no longer classifies every "insufficient" as
  billing: a *resource* interruption is retryable, while "insufficient
  balance/funds/credit/quota" stays permanent. Survey, verified facts and the
  remaining backlog live in `docs/research/DEEPSEEK.md`.
- **web UI: persisted error and system records no longer render as user
  speech.** `Chat.svelte`'s history loader mapped every role that is not
  `tool` or `assistant` to `user`, so a turn failure stored as role `error`
  (round/token budget, limit, abort) reappeared as a user bubble on reload,
  and runner notices (a trim without summary) looked like something the human
  typed. Error records use the transcript's error block; system/meta records
  use the meta block.

### Changed

- **edit: the read batching nudge is gone.** The hint taught the
  windows-era shape; under the canonical reads shape the full30 run showed
  0/17 post-nudge conversions while every batch was spontaneous pre-nudge,
  and the tool description already teaches batching. The bench's
  transcript-shape metrics now count canonical read arrays with more than
  one item (the run's batches had been invisible: recorded 0, re-scored
  readSingle=74 / readBatch=4) (`2e2d3dc`).

- **Prompts: change-scope discipline, and the SWE task prompt no longer
  forbids running tests.** Three graded cells (terraform-35543 twice, fmt-1683)
  lost on the same thing: a fix for the issue at hand that altered behavior on
  a neighbouring path, or that left one of the paths producing that behavior
  untouched. Two places now say so. The base prompt gains one clause — "Keep
  changes scoped: leave behavior you were not asked to change exactly as it
  was, and cover every path that produces the behavior you do change —
  regressions hide on shared code paths" (+187 bytes, ~47 tokens; pinned by
  `tests/t_systemprompt.nim`) — and the generated SWE task prompt states the
  same rule as step 2 instead of asking for "the minimal correct fix", which
  was the wrong lever: terraform's failing patch was a third the size of the
  gold one (+108/−11 across 4 files vs 377 lines across 8).
  The task prompt also stops forbidding test runs, because that rule was
  unenforceable prose — the agent's own `go build` fetched Terraform's
  dependencies mid-turn (module zips stamped inside the cell's window) — and
  the graded tests are hidden regardless. It now says why they are hidden (do
  not try to find, recreate or guess them; never modify tests), permits
  compiling or exercising a small repro, and keeps the rule that is actually
  checkable: no added or vendored dependencies. Self-testing stays
  machine-dependent until deps are provisioned per task; the task prompt's
  instruction block grows 701 → 1005 chars (~76 tokens).
- **Session round guard default raised from 50 to 1000.** The hard
  `NIF_MAX_TURN_ROUNDS` runaway guard remains configurable and separate from
  the soft `/limit` controls.
- **Docs lead with the terminal client, and the Makefile grows `install-ui` /
  `install-tui`.** The README quick start now builds components only and
  installs the `niffler-tui` plugin (`make install-tui` = `make install
  WITH_TUI=1`); the desktop UI is documented as optional (`make install-ui`,
  alias of the existing `ui-install`, builds the Wails UI and adds the
  launcher entry + icon).

### Added

- **bench: pricing for the direct DeepSeek endpoint** (`deepseek-v4-flash` →
  `api.deepseek.com/v1`), where provider rates are the first-party list rates,
  so reports carry cost columns instead of blanks.
- **bench: repomap append-gate evidence — the Multi10 low A/B rerun and the
  full30 gate verification.** The first low A/B was invalid twice over (lane B
  DNS-dead, lanes on different trees); rerun on a matched tree with
  `NIF_REPOMAP_AUTOAPPEND` as the only knob (publish counts verified ON 10 /
  OFF 0): **ON 10/10 vs OFF 9/10 at 0.46× the tokens per cell** (166k vs
  362k) — the high-thinking probe's sign inverted. The swing again lives in
  jq and redis; the other eight cells are near-flat in both regimes. The
  full30 gate verification then ran all 30 tasks with append forced on and
  gates live: **30/30 workspaces withheld** ("workspace below census floor"),
  0 published — the ungated-ON lane's +41% prompt tax (34.5k vs 24.1k tokens)
  is gone by construction. The default was opt-in at the time of the report;
  it has since flipped (see the Changed entry above). Reports:
  `bench/reports/repomap-ab-multi10-low.md`,
  `bench/reports/repomap-gates-full30.md` (`3f9f3e1`, `6bd1247`).

- **repomap append admission gates.** The workspace-open auto-append (now on
  by default; `NIF_REPOMAP_AUTOAPPEND=0` opts out) admits a map only when it is
  worth injecting (docs/research/REPOMAP-GATES.md): a **size floor** —
  workspaces under `NIF_REPOMAP_MIN_CENSUS` (default 50) covered source
  files are never mapped, decided from the census before any tag parsing —
  and a **content gate** — a rendered map below `NIF_REPOMAP_MIN_BYTES`
  (800), `NIF_REPOMAP_MIN_SYMBOLS` (25) or `NIF_REPOMAP_MIN_FILES` (5) is a
  stub and is withheld. Withheld maps log `repo map withheld ... (reason)`,
  so bench artifacts show which gate fired. The `repo_map` tool path is
  never gated: a small map is a fine answer to an explicit question, just
  not worth injecting unasked. Thresholds are calibrated from the bench
  stores' published maps (stub class 4-9 symbols / 1-4 files / <3.1KB;
  healthy 59-119 symbols / 19-48 files / 3.5-4.6KB) and all four are
  env-overridable.

- **docs/research: FAST-APPLY survey.** `docs/research/FAST-APPLY.md` surveys
  the "fast apply" edit families across the harness shelf — whole-result
  generation, deterministic cascades, merge providers, repair tiers — with
  per-harness positions cited from their checkouts (Claude Code cited from its
  compiled binary; no source exists). It ends where Niffler's edit 0.3.0 sits
  and names the three supported steals: candidate-line ambiguity errors, a
  repair tier behind the existing hook seam, and an opt-in fastapply plugin
  component for merge providers — never core. Also records that cited code
  lives in the sibling clone shelf `~/git/harnesses/` with its own
  pinned-commit index (`6832e76`, `0e094ee`).

- **repomap: c/cpp/rust/ruby tiers — complete language coverage.** The
  Multi10 A/B exposed the gap: jq/redis/tokio/rubocop all fell outside the
  .nim/.go/.py/.ts/.js tiers and got tiny or empty maps. Vendored
  tree-sitter-c v0.23.4, -cpp v0.23.4, -rust v0.23.2 and -ruby v0.23.1 (MIT;
  NOTICE.md updated); census, grammar map, query map, dispatch and the
  Makefile rebuild list grew `.c/.h` → c, `.cpp/.hpp/.cc/.hh/.cxx/.hxx` →
  cpp, `.rs`, `.rb`. Aider's c/cpp queries are definitions-only (aider
  backfills refs with pygments at runtime) and the graph needs refs, so
  call-expression ref patterns were appended (rust/ruby already carried
  refs). Verified on the real Multi10 repos — rubocop 1149 tok, redis 911
  (real C now), jq 1070, fmt 1036, tokio 920, all full-strength; fixture
  coverage for the four tiers (54 checks green, was 45) (`aba88b8`).

- **Background processes report their exit to the conversation that owns them,
  and the SDK grows the seam that makes it possible.** A `run_in_background`
  child (or a direct `process_start`) that finishes now publishes an exit
  notice — `kind: "process-exited"` on the same `svc.session.<id>.steer` lane
  subagent settlement notices use — which the runner folds in as append-only
  history (`[background process p3 (dev-server) exited(code 0)] ran 412s,
  8123 bytes of output — read it with process_poll …`). It is a pointer: the
  output stays in the spool, the command text never travels.

  Why it was needed: nothing reaped a child except a tool call, so an exit was
  invisible until someone happened to poll — a build or watcher that finished
  while the model was busy went unnoticed. The reap is now periodic, via a new
  SDK seam `onIdle(intervalMs, handler)` invoked from the pump loop between
  passes (main thread, serialized, one handler per component); `processes` uses
  it, which also stops `process_list` from reporting a finished child as
  `running` until asked. `process_list` entries carry `started_at` for
  client-side age displays. Design + the pointer discipline: docs/WIRE.md
  "Settlement notices", docs/MANUAL.md "Background processes".


- **Conversation controls: `/approvals`, `/limit` and the keep-going question.**
  Two controls now belong to the human, per conversation, set through the
  `session` call (the SPA exposes them as slash commands; any bus client can
  call `session` directly) and persisted in the conversation header so a
  resumed runner re-applies them:
  - **`approvals`** (`""`/`"ask"`/`"auto"`) — this conversation's gate mode.
    `auto` grants every `x-harness.approval` tool without asking any client,
    loudly (`core: approval auto-granted for <tool>`); the default gates as
    before. Chosen by the human, never by the model.
  - **`limits`** (`rounds`/`tokens`/`seconds`) — SOFT turn budgets. Reaching
    one no longer ends the turn: core asks "keep going?" over the existing
    approval transport (`tool: "turn-limit"`, `purpose: "continue"`,
    `args: {dimension, detail}`), and a yes extends that limit by one step.
    A no, no answer or no reachable human ends the turn with a distinct
    `limit-<dimension>` error record naming the limit and the command that
    raises it. The seconds limit is checked before every tool dispatch, not
    just at round boundaries. Job-scoped budgets (`maxRounds`/`maxCalls`/
    `maxTokens`, what `agent` freezes into a subagent) and
    `NIF_MAX_TURN_ROUNDS` stay HARD and never ask — a subagent cannot
    negotiate its own budget. `NIF_AUTO_CONTINUE=1` answers yes with no human.
  A session call with only a `sessionId` is the read-only status readback
  (it echoes `approvals` and `limits`). Contract, routing and the fail-closed
  rules: docs/WIRE.md "Conversation controls"; user-facing chapter:
  docs/MANUAL.md.
- **A mid-turn session call is refused with `busy`, not left hanging.** The
  session runner is single-threaded and a turn never nests, so a session call
  arriving mid-turn was simply unanswered until the turn ended — any client
  with a deadline gave up first and reported a generic "context deadline
  exceeded" (this is why `/export` looked broken during a long turn: it waits
  10s). The runner's own call subject is now pumped from dispatch's idle slots
  and answered at once with `{code: "busy"}` and "the conversation is
  mid-turn — retry when the turn finishes", the same contract `agent_run`
  uses for a mid-turn child (tests/t_controls.nim).

- **prompt+skills: Niffler can explain itself (`c262a87`).** Asking about
  Niffler — features, operating, configuring, extending, debugging — now
  routes through the bundled skills instead of guesswork: `baseprompt`
  gains a trigger to `skill_list` (query `"niffler"`) + `skill_load` the
  matching `niffler-*` skill before answering, and `niffler-harness` gains
  a docs map (`docs/MANUAL.md`, `docs/WIRE.md`, `docs/ARCHITECTURE.md`,
  `docs/research/`, repo-root `AGENTS.md`/`CHANGELOG.md`) so one skill
  owns the doc routing. Out-of-root workspaces learn the harness root via
  the per-conversation `<workspace>` tail — the frozen head stays
  path-free, and two conversations on one machine share the same root, so
  provider prompt-cache prefixes still line up — so reading
  `<root>/docs/MANUAL.md` needs no discovery round-trip. The skills
  component bakes the bundled SKILL.md files into the binary as a
  last-resort discovery source when no bundled tree is reachable (disk
  always wins by name; baked entries report source `bundled`, dir
  `(baked)` and no resources), so binary-only sandboxes keep the
  self-knowledge set; `NIF_SKILLS_BUNDLED_DIR` relocates the bundled tree,
  and pointing it at a path that does not exist is the explicit way to
  force the fallback. `skill_list`'s docstring now names the
  bundled/baked sources and the Niffler routing, and `docs/MANUAL.md`
  gained the baked row, the env var and the `<workspace>` tail. Tests:
  `t_skills` (bundled skills discoverable/loadable with a disk tree *and*
  from the compiled-in copies alone — bundled dir unreachable — incl.
  `skill_audit`'s baked-only rows and unaffected project/home/config
  discovery), `t_systemprompt` (workspace tail carries the root; in-root
  prompt stays path-free).
- **agent: subagents-v2 — settlement notices, the child roster,
  continuation and fork.** Four steps landed from the
  `docs/research/SUBAGENTS-PLAN.md` runbook, closing the gaps the DSH
  comparison named:
  - **Settlement notices (P0.1, `2911074`)** — a finished background child
    now reaches the parent conversation without polling. The agent
    component records a durable `agentnotice` record first
    (`{parent, jobId, child, status, summary?, replyBytes, fullReplyIn}`,
    id `<parent>:<zero-padded seq>`) and delivers it second; the notice is
    a POINTER to the reply the agentjob record already holds, never the
    reply, so a model told "your subagent finished" also learns that
    `agent_status` returns the byte-identical full text (`fullReplyIn`).
    Delivery is two-lane by parent state: mid-turn it rides
    `svc.session.<parent>.steer` as a structurally marked user message
    (never a bare "Steer: "); otherwise it pends and the parent's next
    turn drains it at the top alongside steer and advisories — the model
    never has to poll. `agent_notices {session?, peek?}` is the manual
    drain. Best-effort throughout: an unreachable store costs a notice,
    never a turn.
  - **`agent_list` (P0.2, `fbea052`)** — the derived child roster:
    `agent_list {scope?: "children"|"descendants"}` joins
    `sessionmeta.parent` with agentjob records and one catalog read for
    residency; nothing new is persisted. `status` (running | idle |
    ready — storage only, never terminal) and `lastStatus` (how the last
    activation ended) are deliberately separate questions.
  - **Continuation (P1.3, `a54129d`)** — `agent_run`/`agent_spawn` accept
    `session` to give an existing child another turn instead of minting a
    fresh one per delegation. Authorization is the durable lineage
    relation (`sessionmeta.parent == caller`) and every failure refuses
    explicitly, fail-closed; a mid-turn child REFUSES `agent_run`
    (`code: "busy"`) but queues under `agent_spawn`. Frozen controls
    belong to the child — a continuation sends content only, so the
    cached prefix survives — and `close: true` retires the child after
    its turn.
  - **Fork (P1.4, `f3338f5`)** — `fork: true | {"lastK": n} |
    {"maxChars": n}` seeds a fresh child with the CALLER's completed
    turns, so the model has read the discussion instead of being told
    about it. The copy is a contiguous-from-0 replay-valid prefix
    (two-pass cut: provider-validity walk, then turn blocks) — never a
    dangling `tool_call_id` — and a selection that drops everything fails
    closed. Fork + `session` is refused: a fork is a birth, not a
    continuation.
  - Children also inherit the parent's effective model unless an explicit
    `model` override is given, instead of silently falling back to the
    provider default (`ac14d02`). Tests: `tests/t_agentnotice.nim`,
    `t_agentcont.nim`, `t_agentfork.nim`; WIRE.md gains the notice
    record, continuation and fork contracts; MANUAL.md documents the new
    tools.

- **lsp: `documentSymbol` and `workspaceSymbol` — the file outline and
  repo-wide symbol search as the sixth and seventh operations.**
  `documentSymbol` (`62e5374`) returns every symbol in a file with kind,
  name and one-based position (anchored at the name token), depth-indented
  for nesting; hierarchical `DocumentSymbol[]` is primary, the deprecated
  flat `SymbolInformation[]` form is handled too. `workspaceSymbol`
  (`a5a2dca`) sends a fuzzy `query` to the server's own in-RAM workspace
  index and renders the flat result cross-file, one-based,
  workspace-relative — no indexing code of ours; the first call after
  warmup may need a retry while the index builds. Both are
  capability-gated like every other op, capped at `MAX_LOCATIONS` with a
  pointer for the tail, and still one tool: new enum values, never new
  registrations. Live-verified on nimtortoise and pyright;
  `tests/fixtures/lsp_server.py` and `t_lsp` cover both forms.

- **lsp: nimtortoise is the Nim default; jdtls and csharp-ls join the
  defaults; `make install-lsp` is per-language.** The default registry now
  maps .nim/.nims to nimtortoise (nimlangserver additionally never
  publishes diagnostics for loose files; nimtortoise answered
  clean/hover/broken in the live sweep and nimlangserver stays selectable
  by name), adds jdtls (.java) and csharp-ls (.cs) — an absent binary
  stays a clear `E_LSP_UNAVAILABLE` (`3ad367c`). `scripts/install-lsp.sh`
  is reworked: Go, Nim and TS are mandatory (Niffler is built from those),
  every other language is a y/n prompt with default yes, `--all` (`make
  install-lsp ALL=1`) installs unattended for CI, and runtimes a server
  needs (JDK 17+, .NET SDK 8+, cargo) are named in the failure message,
  never auto-installed. jdtls resolves the newest build via
  snapshots/latest.txt and tsserver.path is pinned to the classic TS5
  install (`e285a05`); csharp-ls is pinned per .NET SDK major and dotnet
  errors are surfaced instead of swallowed (`7f8c28d`).

- **core: `/doctor` self-test fan-out — components check themselves, the
  report renders as Markdown and can be interpreted.** The doctor was a
  read-only core-side probe; now every component that registers the
  standard hidden `selftest` tool is asked to check itself and its
  per-check results land in the report (`8ab8c78`). Input
  `{deep, default false}` — quick stays cheap (no spawns, < ~10s), deep
  runs live end-to-end probes and may take minutes; a timeout is a failed
  check, not a crash; components without a selftest are reported as not
  implementing it, never as broken. The standard selftest name is exempt
  from the global tool-uniqueness refusal (it exists on every implementing
  component by design and is addressed per subject). The lsp selftest is
  the flagship: quick = registry loads + every configured server's binary
  resolves; deep = boots each server against throwaway fixtures. The
  report also carries a rendered Markdown table in `text` (what `/doctor`
  displays), and `ask: true` adds a `userMessage` per the WIRE.md
  convention so the client submits an interpretation request as a user
  turn — core stays a read-only health provider (`109a544`).

- **compaction: contract-v1 conformance runner (`make test-conformance`).**
  `tests/t_compaction_conformance.nim` runs any implementation against the
  compaction contract — `--bin:`/`--tool:` point it at a third-party
  component, the suite default proves the shipped one (`f5bd958`). The
  runner now rejects candidates claiming more auxiliary LLM calls than
  `maxLlmCalls` grants (provenance is the enforceable boundary; the
  fixture gains `NIF_FIXTURE_LLM_CALLS` to simulate an over-budget
  component), and negative cases are closed in `t_compaction`: a
  concurrent projection writer wins the optimistic commit (foreign record
  untouched, trim rung still completes the turn), and a real steer
  published during compaction folds after settlement, stays outside the
  cut, and reaches the post-compaction provider request.

- **docs/research: subagent and harness studies.** `SUBAGENTS.md` — the
  `agent` component vs DSH's subagent subsystem, tool by tool;
  `SUBAGENTS-PLAN.md` — the phased P0–P4 runbook the subagents-v2 work
  above follows; `OPENHANDS.md` — the Agent Canvas steal list;
  `MAKI-STEAL.md` — the Maki investigation (`7b9202b`, `69b87c0`,
  `30b1699`).

- **make down-here** — the scoped variant of `make down`: stops only this
  checkout's harness, components and spawned bus, pinning every kill by
  process tree + NIF_ROOT env + executable path (`scripts/down-here.sh`,
  with `--dry-run`). The global `down` stays for the stray-everything case;
  `down-here` leaves bench worktrees, other clones and their private buses
  alone.

- **background processes (`processes` component + bash `run_in_background`).**
  bash is synchronous by design; servers, watchers and test loops need a
  different contract: start once, poll incremental output, kill explicitly.
  `process_start` spawns the command detached (own process group, stdin from
  /dev/null, stdout/stderr appended to spool files under `var/processes/`)
  and returns an id immediately; `process_poll` drains output appended since
  the last poll (never re-injects old bytes; `waitMs` blocks for new output
  or exit, `filter` regex over the new lines, `tail` re-reads the raw
  ~64 KB tail); `process_kill` stops the whole group; `process_list` shows
  the registry. Spool files are the drain buffer — the child writes
  append-mode, the component reads from per-stream cursors, so the OS
  absorbs bursts (`NIF_PROCESSES_SPOOL_CAP` truncates an oversized spool to
  its tail, `NIF_PROCESSES_POLL_CHUNK` splits bursts). Crash-safe: children
  are process-group leaders, so a SIGKILLed component leaves them running —
  `registry.json` (pid + /proc starttime, defeating pid reuse) drives a boot
  sweep that kills orphans from a previous life before serving. Caps: 32
  concurrent processes, 50 finished entries kept. All four tools are
  onDemand; `process_start`/`process_kill` approval-gated, polls read-effect.
  bash's `run_in_background` flag is a thin producer: it forwards to
  `process_start` and returns the id (no timeout applies); without the
  component it answers `[E_BACKGROUND]` and suggests the synchronous path
  (`tests/t_processes.nim`).

- **store: SQLite becomes the default engine — boot guard,
  `niffler-store-migrate`, list cursor, full-kind paging.** The default of
  `NIF_STORE_BACKEND` flips from `barrel` to `sqlite` (atomic doc+rev write,
  range-readable list). Switching does not move data: core now refuses to
  boot over an un-migrated `var/barrel-db` with conversation history and
  prints the migration instructions instead of opening an empty
  `var/store.db` and looking like every conversation vanished.
  `niffler-store-migrate` (`var/bin`) moves a root between engines offline —
  it starts its own private NATS + store processes, reads every document
  over the bus contract (any engine pair works, including TiDB), replays
  into the fresh target and verifies per-kind counts; `--scan`/`--all`
  cover sibling clones and bench trees, `--dry-run` works with `--all`.
  Verified on a real 43 MB barrel (4309 documents). `list` gained an
  `after`/`hasMore`/`nextAfter` cursor contract across all three engines,
  and core's full-kind reads page through it (`storeListAll`) because a
  single capped list silently truncated long transcripts on resume.

- **context compaction — long turns survive their own context
  (`compaction` component, `context_recall`, durable projections).** Every
  provider request is now admitted against the model window first; when
  pressure hits, a deterministic ladder runs instead of failing: lossless
  prune of oversized tool results (originals stay recallable), then a
  summarization compaction attempt, then whole-turn trim, and only then an
  explicit `context-recovery-required` error — never a silent over-window
  request. Provider `context-overflow` errors are classified by code
  (`context-overflow: …; window <N> tokens`) and get exactly one
  receipt-backed recovery attempt. Compaction is replaceable: the runner
  owns budgets, cut boundaries, strict candidate validation, checkpoint
  rendering (`checkpoint-v1`) and the optimistic `context_projection`
  commit/reload, while a contract-v1 component (default:
  `compaction_propose`, override `NIF_COMPACTION_TOOL`) only chooses cuts
  and drafts the checkpoint via bounded auxiliary `llm.chat` calls
  (`cancelId`/`emitTokens`/`purpose` keep them out of the live turn's
  token stream and cancel path). Canonical messages stay immutable and
  append-only — prunes become executable refs, oversized bash captures are
  promoted to durable spill documents, and the hidden `context_recall`
  tool resolves canonical, spill and checkpoint refs. A restart reloads
  the committed checkpoint plus the retained tail or fails loudly;
  `tests/compaction_contract/fixture.nim` proves a second compactor
  implementation meets the same contract. Knobs:
  `NIF_COMPACTION_TOOL` (empty disables summarization but keeps the
  deterministic guard), `NIF_COMPACTION_TIMEOUT_MS`,
  `NIF_COMPACTION_MAX_LLM_CALLS`, `NIF_COMPACTION_MAX_SUMMARY_TOKENS`
  (docs/research/COMPACTION.md; `tests/t_compaction.nim`,
  `tests/t_ctxcompact.nim`).

- **make install-lsp + lsp warmup.** `make install-lsp` (`scripts/install-lsp.sh`)
  idempotently installs the language servers behind the lsp component's
  built-in defaults (gopls, pyright, typescript-language-server + tsserver,
  rust-analyzer, clangd, nimlangserver, bash-language-server); failures are
  non-fatal per language (the lsp tool skips it with `E_LSP_UNAVAILABLE`).
  The lsp component gained a `warmup` operation: a bounded extension census
  of a workspace (stops at 5000 files or 2 s) that pre-starts servers for
  its most prevalent languages — core fires it automatically on
  `ev.workspace.opened` so the first real query does not pay server startup.
  `readFrame` now honors the caller's full operation deadline instead of
  giving up after the first silent 250 ms pump slice (servers that run a
  lint subprocess or index a big module legitimately stay silent longer), and
  `E_LSP_TIMEOUT`/protocol errors append the server's last stderr line so
  the message names the actual failure. bash-language-server joins the
  built-in defaults.

- **nats bus safety.** A PATH `nats-server` fallback (hand-compiled dev
  runs) now gets the same 8 MiB payload cap as the bundled build via a
  generated config file — the official binary rejects `--max_payload` as a
  flag but honors it from `-c`; without it a stock 1 MiB bus makes oversized
  publishes time out instead of failing loudly, indistinguishable from a
  component hang. Core also reads `natsConnection_GetMaxPayload` at boot and
  warns when an attached foreign bus caps below the harness's 8 MiB, and
  `reclaimOwnNats` verifies `/proc/<pid>/comm` is nats-server before
  signalling a recorded pid (a recycled pid after a crash is no longer
  signalled; un-verifiable falls back to the safe yield-and-isolate path).

- **bench: SWE-bench Multilingual pilot (10 tasks, 7 languages) — Go
  (caddy, gin), Rust (tokio, nushell), C (redis, jq), C++ (fmt), JS
  (axios), TS (docusaurus), Ruby (rubocop); real OSS repos, real
  issue→PR diffs.** The dataset embeds eval specs (`eval_script`/`image`/
  `log_parser`), which the pinned swebench 4.1.0 cannot evaluate — setup.sh
  now builds a second venv (`.venv-multi`, swebench 5.0.2) and verify.mjs
  routes datasets carrying embedded specs there automatically (dropping the
  5.x-removed `--cache_level`/`--clean` flags), while classic Verified rows
  stay on 4.1.0. Both paths validated: SymPy cell re-graded resolved under
  4.1.0; Multilingual gold-patch run (jq-2235) resolved under 5.0.2.
  import.mjs gained `--dataset`; tasks live in `var/bench/swe/tasks-multi/`
  via `prepare.mjs --input var/bench/swe/tasks-multi.jsonl`. First run —
  `swe-multi10-dsv41-high` (DSV4.1 Flash, `--thinking high`, niffler/pi/
  claudecode lanes, official 5.x grading): **6/10 / 6/10 / 6/10 official**
  (pi 5/10 self-reported; its gin patch resolved despite the agent's own
  fail verdict). Perfect cross-lane agreement on 9 tasks; caddy-6115,
  fmt-1683, jq-2235, tokio-4384 unsolved by every lane. pi burned the
  60-min turn budget on tokio (empty patch, 268k output tokens) — the
  high-thinking profile is costly through pi's OpenAI dialect.

- **bench: full30 re-run on the optimized stack (niffler-only, GLM low,
  baseline protocol) — 30/30, avg 48s / 20.5k prompt tokens / 5.3 turns
  vs baseline 63s / 38.9k / 7.3 turns: prompt volume −47%, time −24%,
  turns −27% at an unchanged pass rate; run cost $0.046 at GLM catalog
  pricing. The gain is the accumulated tool work — change preview (zero
  post-edit re-reads), grep slash-glob fix, result caps — plus the review
  rubric, now all on one commit. Report:
  `bench/reports/full30-synlarge-low-niffler-report.md`.

- **lsp: language-server seam — one tool, registry is data.** A `lsp` tool
  (diagnostics without a test run, goToDefinition, findReferences,
  goToImplementation, hover) over any configured stdio language server, per
  the dsh/Octo analysis in `docs/OCTOFRIEND-STEAL.md`: transient
  didOpen→request→didClose per query, one instance per (server, workspace)
  with poisoned-state teardown, one-based-model → zero-based-UTF-16-wire at
  the boundary, findReferences always includes the declaration, capability
  checks, result caps, structured `[E_LSP_*]` errors, workspace confinement.
  The registry is data (`$XDG_CONFIG_HOME/niffler-lsp/servers.json`, defaults
  for gopls/nimlangserver/tsserver/pyright/rust-analyzer/clangd/bash-LSP):
  adding a language is a config entry or an approval-gated `lsp_registry add`
  the agent makes itself — never code (AGENTS.md invariant:
  language-agnostic core). Tools are onDemand (discover/invoke); the
  baseprompt names lsp among the discoverable capabilities. Read-only
  `lsp_servers` lists the merged registry with provenance for pickers.
  Fixture-tested (24 checks: position conversion, includeDeclaration,
  capability refusal, diagnostics settle, instance reuse, live
  registry add→query→remove; `48b31a4`, `c6d3c93`, `3a4f933`). niffler-tui
  gains `/lsp` — server browser, add/edit form (built-ins open as overrides),
  two-stage delete — approval-gated saves, full i18n (`44a5a82`, `747c848`).
  Manual chapter: docs/MANUAL.md "Language servers (`lsp`)" (`85a9836`).

- **bench: DeepSeek V4.1 Flash on Synthetic (`syn-deepseek-v41`).** Synthetic
  serves `hf:deepseek-ai/DeepSeek-V4.1-Flash` on both the OpenAI-compatible
  and Anthropic-compatible endpoints (the latter returns real thinking
  blocks); `reasoning_effort` accepted. Niffler/pi/claudecode lanes wired to
  SYNTHETIC_API_KEY. Cost uses Synthetic's published model catalog (0.8/1.2/
  0.16 per M, writes at the prompt rate — see the pricing correction below;
  the earlier 0.15/0.6/0.003 figures were borrowed LLM-Gateway rates, i.e.
  DeepSeek's off-peak list, and undercounted ~5-50x depending on cache mix).
  First run — Sym10, one-shot, `--thinking high`, official Docker grading:
  **niffler 10/10** (first perfect
  pilot score; 13091 solved, previously unsolved by every GLM lane; 13031 in
  392s vs 851-1122s) vs **claudecode 8/10** (11618, 13091). Catalog-priced:
  niffler $0.81 run, claudecode $1.37. Report:
  `bench/reports/swe-sympy10-dsv41-high-report.md` (regenerated with dual
  cost bases).

- **bench: cost tables corrected to Synthetic's published catalog; pi
  fallback-pricing bug fixed.** Synthetic publishes per-model pricing on its
  own `/openai/v1/models` endpoint (prompt/completion/input_cache_reads/
  input_cache_writes). The `hf:deepseek-ai/DeepSeek-V4.1-Flash` entries in
  the niffler and claudecode adapters used borrowed LLM-Gateway rates
  (0.15/0.6/0.003) instead of the catalog's 0.8/1.2/0.16/0 (cache writes are
  $0 — so the claudecode lane's write treatment is correct as-is). pi was
  worse: the generated models.json lacked the hf: entry entirely, so pi
  discovered the model and priced it with fallback rates (observed
  0.15/0.50/0.04, reasoning unbilled) — setupPiConfig now injects the entry
  with catalog cost. Corrected totals at catalog rates: Multi10
  (niffler/claudecode/pi) $0.74/$0.41/$1.57 per run (was $0.10/$0.04/$0.49);
  Sym10 dsv41 niffler $0.81, claudecode $1.15 (was $0.10/$0.08). The GLM
  `syn:large:text` entry already matched the catalog (0.15/0.5/0.04/0).

- **systemprompt: review rubric + skill-loading nudge — +3 lines net.** The
  verify paragraph now requires tracing the failing input through the changed
  code, checking the diff for removed setup and for overrides/callers a
  changed convention affects, and reporting what was run vs. only expected
  (a compiling edit or blocked check is not evidence). Skill guidance points
  at the real flow (discover → skill_list → skill_load) for complex/unfamiliar
  tasks. First measurement — Sym10 rerun (`swe-sympy10-niffler-v2`, niffler
  syn-large one-shot, official Docker grading, same protocol as the cc-vs-
  niffler baseline): **8/10 resolved vs 6/10 baseline** — the three diagnosed
  failure modes (11618 wrong-fix, 12419 representation, 12481 deleted setup)
  all resolved; 12489 flipped the other way (sampling noise candidate), 13091
  still unresolved by either harness. Report:
  `bench/reports/swe-sympy10-niffler-v2-report.md`.

- **edit: successful edits now return a compact change preview** with removed
  and added lines, surrounding context, and explicit truncation for large
  changes. This is tool-result history only; frozen prompts and schemas are
  unchanged. Regression coverage checks replacement, deletion, multiple edits,
  and line-bounded output.

- **grep: slash-globs now resolve against ``path``, not the process cwd.**
  rg matches a glob like `dir/file.py` against the walked path relative to
  rg's own cwd, so passing a search root made slash-globs silently miss
  (seen in Sym10: a correct call returned `[no matches]` and the model
  burned a turn falling back to bash). `runCmd`/`runArgv` gained an
  optional `workingDir` (chdir in the forked child); grep/files chdir into
  the search root and pass it absolutely, so globs are root-relative while
  result paths stay absolute. Regression tests cover grep and files.

- **bench: Claude Code harness (`claudecode`) — the framework now compares
  Niffler against Anthropic's CLI agent too.** `bench/adapters/claudecode.mjs`
  drives `claude -p` headless (stream-json, `--dangerously-skip-permissions`,
  pinned `--session-id` on round 1 / `--resume` on feedback rounds, isolated
  `CLAUDE_CONFIG_DIR` per combo so the developer's `~/.claude` is never
  touched). On Synthetic the harness goes through the Anthropic-compatible
  `api.synthetic.new/anthropic` endpoint with `syn:large:text` (GLM-5.3-Flash
  fp8) — the OpenAI-compatible base niffler/pi use does not serve
  `/v1/messages`. Usage is normalized from the result event (verified against
  a controlled two-call run: `input = Σ(prompt − cached_read)`, cache
  read/write summed; per-call stream events zero the cache fields on this
  gateway), cost priced from the same table as the niffler adapter, thinking
  profile mapped to `MAX_THINKING_TOKENS` budgets, and shape (turns + tool
  mix) parsed from the assistant stream events. Wired into `bench/config.json`
  (`syn-large.claudecode` + thinking profiles), `bench/run.mjs` (registry,
  dispatch, preflight, config guard) and documented in `bench/README.md`,
  including the cache-visibility asymmetry vs the OpenAI lanes. First run —
  `full30`, syn-large (GLM-5.3-Flash), default low thinking, both lanes
  fresh on the same commit: **claudecode 30/30 vs niffler 30/30**, avg 61 s
  / 42.9k tokens vs 63 s / 38.9k tokens (niffler leaner per turn at 7.3 vs
  9.7 avg turns; Claude Code steadier on the loop-heavy cells — t06 62k vs
  340k, t20 53k vs 234k tokens). Report committed as
  `bench/reports/full30-claudecode-vs-niffler-report.md`. Same pairing on the
  **Sym10 SWE-bench Verified pilot** (10 SymPy instances, one-shot, official
  4.1 Docker grading, fresh setup.sh/import/prepare): **claudecode 8/10 vs
  niffler 6/10** — they split the misses (11618/12419/12481 only claudecode,
  12489 only niffler; 13091 unresolved by both). Both resolved 13031, the
  run's long-horizon outlier (niffler 5.9M tok / 74 turns, claudecode 1.6M /
  129). Report: `bench/reports/swe-sympy10-cc-vs-niffler-report.md`.

- **store: sqlite is the default engine, list is a page, and migration is a
  tool.** Three linked changes required by `docs/research/COMPACTION.md`
  (§2/§6.4). First the list cursor contract (`after`/`hasMore`/`nextAfter`)
  across all three engines, with `nextAfter` taken from the last returned
  *key* so a page whose documents are all tombstoned still advances
  (`7047947`, `tests/t_store_paging.nim`). Then every full-kind read goes
  through `storeListAll`, which pages to exhaustion — before it, the capped
  1000-item list silently truncated long-conversation resumes (and the
  truncated `lastSeqNo` made the next persist overwrite later history), left
  every later message behind on delete, undercounted `session_info`, and let
  job settlement read a mid-conversation message as the last one (`39b63a0`,
  `tests/t_resume_long.nim`). With those in place, sqlite becomes the
  default engine: compaction's context projection needs an atomic doc+rev
  write (barrel's put is a two-key sequence) and a range-readable list.
  Unset `NIF_STORE_BACKEND` is a default, not a demand — when store-sqlite
  is absent core warns loudly and uses the manifest's engine; an explicit
  request never degrades silently. Switching the default does not move data,
  so two safety nets ship with it (`c5bac07`): a boot guard that refuses to
  start sqlite over an existing `var/barrel-db` (exit 1, printing the exact
  migration command, the `--scan` hint, and the `NIF_STORE_BACKEND=barrel`
  escape hatch), and `niffler-store-migrate` (new binary), which migrates by
  plain bus replay — its own private NATS server and store processes, a
  kind-agnostic copy, per-kind count verification, `--root`/`--scan`/`--all`/
  `--dry-run`. Verified end to end against a copy of the live 42MB
  production barrel (4309 documents; the harness booted on the migrated
  store and restored its spawned components from the migrated records).
  Docs updated: `docs/MANUAL.md` (engine table, migration + troubleshooting),
  `docs/WIRE.md` ("Store contract"), `AGENTS.md`, `docs/research/STORE_V2.md`
  (`26fe134`).

- **processes: long-running commands with an owner** — servers, watchers and
  test loops no longer have to fit bash's synchronous contract. The new
  processes component spawns commands detached (own process group, stdin
  from /dev/null, stdout/stderr appended to spool files under
  `var/processes/`) and owns the child for its whole life:
  `process_start {command, label?}` returns an id immediately
  (approval-gated, like the bash call that produces it); `process_poll`
  drains only what was appended since the last poll (`waitMs` to block for
  new output or exit, `filter` to project matching lines with the cursor
  advancing past all of it, `tail` to re-read the bounded ~64KB raw tail
  without moving the cursor); `process_kill` terminates the whole group
  (SIGTERM → SIGKILL); `process_list` shows state. Spool files are the drain
  buffer — the child never blocks on a full pipe, there is no reader thread,
  and a spool over the 32MB cap (`NIF_PROCESSES_SPOOL_CAP`) truncates to its
  tail on the next poll with the cursor adjusted. Children survive a
  SIGKilled component by design, so a registry (pid + /proc starttime to
  defeat pid reuse) drives a boot sweep that kills orphans from a previous
  life before serving. bash grows `run_in_background` as a thin producer
  (forwards to `process_start`, returns the id with poll/kill guidance);
  baseprompt gains the processes clause. `tests/t_processes.nim`, 35 checks
  (`e347037`).

- **lsp: workspace warmup + `make install-lsp`.** Core now publishes
  `ev.workspace.opened` at conversation bootstrap (any directory, fires on
  resume too when instances are cold again); lsp responds with a bounded
  extension census (hidden/junk dirs skipped, 5k files / 2s budget), matches
  the top-2 languages against the registry and pre-starts their servers so
  the first real query does not pay cold-start mid-turn, announcing
  `ev.lsp.warm {workspace, warmed, skipped}` and exposing the same path as
  lsp op `warmup` (`644d91f`). `make install-lsp` (`scripts/install-lsp.sh`)
  idempotently installs the registry defaults — gopls, pyright,
  typescript-language-server plus the TS5 tsserver bridge (TS7 dropped
  tsserver; installed out of the way in `~/.local/ts5`), rust-analyzer,
  clangd, nimlangserver and bash-language-server — arch-aware standalone
  downloads, fallback-bin-dir aware, per-language failures non-fatal, with a
  summary at the end (`0302317`, `4917b0f`, `697d4df`).

- **edit: language-server diagnostics ride the change preview.** After a
  successful edit, edit requests diagnostics from the lsp component over the
  bus and appends errors/warnings scoped to the changed range (±3 lines,
  capped at 8, else a one-line pointer that names the lsp tool for
  "elsewhere in this file" cases) to the preview. The push happens where the
  signal already flows, because named-but-onDemand lsp tools never activated
  on their own (zero discover calls across 58 Multi10 cells). Every lsp
  failure mode is silent or a one-line note — a missing, slow or crashed
  language server never fails or stalls an edit that already succeeded.
  Formatting is pure and unit-tested (`tests/t_edit_diag.nim`) (`d64f437`,
  `5f22fb2`).

- **bench: Multi10 v2 official re-run + autopsy** — niffler 4/8 attempted,
  claudecode 7/10, pi 3/8 (four no-start cells were Synthetic 429s). jq and
  tokio were eval-environment bugs (a dirty-tree artifact breaks the
  container build; the getrandom manifest parse fails), not harness
  failures; caddy was a convergent wrong fix (all lanes set `Secure:true`,
  the hidden test pins `Secure:false` for non-secure requests); fmt is a
  minimalism lesson (all lanes fixed the new test while the upstream-style
  fill/numeric handling regressed `PrintfTest.ZeroFlag`). Full
  token/cache/time/tools tables; first graded run with the lsp tool
  invoked. Report: `bench/reports/swe-multi10-v2-autopsy.md` (`1f228a4`).

- **docs/research: harness survey sweep.** New under `docs/research/`:
  `COMPACTION.md` — replaceable-compaction proposal (a peer component
  proposes, the runner validates, applies and persists), with
  sqlite-as-default as its stated prerequisite (`8e2248a`); `AIDER.md` —
  ranked steals from Aider, grounded in source paths (the tree-sitter repo
  map with personalized PageRank as an onDemand, cache-safe tool result; the
  typed edit-parse/lint/test reflection loop budgeted by maxRounds/maxCalls;
  the weak/editor model split) (`22c285e`); `PI-VS-NIFFLER.md` +
  `PI-NEXT.md` — an honest map of what pi has that Niffler does not (session
  tree, compaction, hooks with teeth, image reads) with evidence tables, and
  the follow-up ranking: overflow classification + recover-and-retry and
  image payloads are the real gaps, with the cache section later expanded to
  the write path after correcting the dsh cache-retention claim
  (`0cd100c`, `1329b7e`, `e86176c`, `b3e7dd0`); `REMOTE.md` — prior art for
  running full harnesses on remote VMs (OpenHands Agent Server is the only
  real runtime+fleet precedent) and the two-path conclusion — first-class
  Chetter support vs a custom fleet — moved from `docs/REMOTE-NIFFLER.md`
  (`bcad0ee`, `65eedab`); `CONTEXT-REVIEW.md` — prompt-context audit
  (`b71540b`). The processes design settled in `docs/OCTOFRIEND-STEAL.md`
  before the component shipped (`adff562`, `f673b7e`), and the DSH steals
  implementation plan merged docs-only (`412347c`).

### Changed

- **docs: guides reconciled with shipped features.** README (en/zh/zh-TW)
  trimmed by roughly 1,500 lines to describe what actually ships, and
  `docs/PLAN.md`, `docs/SETTINGS.md`, `docs/MANUAL.md`, the bench container
  docs and most `docs/research/` notes updated to match (`77fbb94`).

- **repomap: scoring hot-spot fix.** The rank-distribution loop was
  O(nodes × edges) — 71s of pure iteration on rubocop (1551 files / ~200k
  edges), which made a warm rebuild look like a broken cache (extraction was
  cached all along). One pass over the edges with precomputed out-totals:
  71s → 6.3s, end-to-end warm rebuild 64s → 10s, output byte-identical
  (`aba88b8`).

- **SDK: bounded initial-connect retry.** Nim SDK components now retry an
  initial NATS connection for up to 60 seconds while the bus binds, honoring
  shutdown, then fail into the supervisor's normal backoff. This removes
  expected boot/restart races from component crash logs without changing the
  successful first-connect path (`e761055`).

- **context: provider-scale accounting and bounded overflow recovery.** Context
  admission now measures in the provider's token scale, durable trim records
  its watermark for restart-safe replay, and normalized provider overflow
  errors receive one receipt-backed recovery attempt before becoming terminal
  (`228251e`).

- **settings groundwork.** `.env.example` now points at the complete settings
  inventory and `docs/SETTINGS.md` records the proposed store-backed settings
  surface. The general `/settings` command remains unimplemented; the separate
  `/approvals` and `/limit` conversation controls are shipped (`7a988ba`).

- **toolchain: Nim 2.2.10 → 2.2.12.** The repo now develops against the
  current stable channel; the floor moves with it (`niffler.nimble`,
  `scripts/check-nim-toolchain.sh`) and every pin follows — CI install
  + cache key, `make install-nim`, README (Linux/macOS prerequisites),
  the bench container's `NIM_VERSION`, and the website's fabric blurb.
  Validated with a clean full rebuild (`var/bin` + nimcache cleared):
  all 26 Nim binaries and 9 Go builds land, no new warnings.

- **plugins: `plugin_installed` derives the checkout commit at read time.**
  Store records carry no commit field, so the listing now runs
  `git rev-parse HEAD` in each checkout and injects the result — truthful
  provenance for `/status` and other clients with no store migration or
  reinstall; `t_plugins` asserts the reported SHA matches the fixture
  repo's HEAD (`08e8f93`).

- **baseprompt: placement triggers and scoping.** One sentence ties
  `lsp goToDefinition` to the failure moment — an edit to a symbol belongs
  at its definition, and when grep only shows uses, the tool confirms the
  home (tokio-4384: the edit landed in the wrong file after 23 bash
  calls) (`0e3b3dd`). The processes entry is compressed to its siblings'
  density, fabric and the skill sentence tightened, and the harness-root
  home line is scoped to building Niffler itself — bench agents working in
  foreign repos were reading harness-development guidance as their own
  (`84888e9`).

- **edit: per-line read cap 200KB → 2KB** (Claude Code parity) — one
  minified-line read could previously flood the history with ~50k tokens
  (`d64f437`).

### Fixed

- **agent: live turn state is refreshed before it is read** (`9d1b584`).
  `busyChild`, the steer lane and the roster's status column read
  `liveTurns`, which is fed by the `ev.session.turn` tap — and a tap is only
  drained while a handler waits, so a handler entered right after a child's
  turn returned still saw that child as mid-turn: `agent_ask` on a
  just-finished child queued the question as mail instead of asking it (the
  reply came back with the child's NEXT turn, or never), and a steer to a
  child that had just gone idle was silently dropped (the runner's steer
  subscription goes away with the turn). One non-blocking tap poll now
  precedes each live-state read, processed once for the whole roster listing.

- **edit: both lsp timeout forms now yield the retry pointer** (`aba88b8`).
  The post-edit diagnostics pull classified only the component's own
  `E_LSP_TIMEOUT` envelope as "server busy"; the SDK transport timeout on a
  slow diagnostics settle (gopls on a big Go repo) fell into the silent "no
  server" branch — which is why gin/caddy (gopls ready and healthy) showed no
  diagnostics while fast settlers (clangd/tsserver) did. Gopls install and
  config were never the problem.

- **core: settlement notices join compaction's context ledger.** Merging
  the compaction work brought the context identity ledger rule — every
  context append goes through `ctxAppend`, or the ledger and the
  projection drift apart. `drainNotices` predated that rule and bypassed
  it: notice messages were persisted and projected but invisible to the
  ledger. Notices are now ledger nodes like steer and advisories, and
  compaction may compact them away like any appended history (`4f70949`).

- **lsp: answer server-initiated requests, declare real client
  capabilities, save-echo after didOpen.** Servers gate features on what
  the client declares: an empty capability blob made
  typescript-language-server skip its entire diagnostic push, and it
  publishes no diagnostics until its `workspace/configuration` request is
  answered — the client now declares only what the component honors
  (didSave, publishDiagnostics, hover/definition/implementation/
  references, workspace configuration/folders) and replies to
  server→client requests (configuration gets per-item empty settings
  objects, everything else the legal null "not supported") so
  gate-keeping servers are never left waiting. didOpen is also followed
  by a save echo, because the nimsuggest-family servers push diagnostics
  on save only (`5bae58b`).

- **core: four review-found defects, each with a regression test**
  (`0e4f5fd`): supervisor restart backoff never engaged (startChild reset
  the counter on every launch, so a fast-crashing child relaunched every
  ~500ms forever instead of backing off to 8s); the parallel wave path
  (`x-harness.parallel`) never applied the frozen session tool allowlist, so
  an allowlisted subagent could run unlisted parallel-marked tools; the
  per-turn maxCalls cutoff ran while building the call batch, leaving
  unpaired tool_calls in the transcript that strict providers reject on
  resume (the cutoff now runs during execution and pairs every unexecuted
  call with an error result); and core's idle pump, mid-turn pump and the
  session runner silently dropped non-call envelopes despite docs/WIRE.md
  promising a bad-envelope reply (all three now answer, preserving the
  decodable id). Hardened along the way: catalog registration refuses a
  non-array "tools" and duplicate tool names before mutating state, and runs
  onChange before publishing `ev.catalog.updated` as documented;
  schema_validation accepts a JSON null for plain "required" (required means
  present, not non-null), enforces maxItems/maxProperties/maxLength of 0,
  and counts string bounds in Unicode characters rather than bytes.

- **components: seven review fixes** (`8f86434`): processes never enforced
  the per-poll chunk cap (rfind searched to end-of-string, so one poll could
  return an entire multi-hundred-KB burst); agent background jobs never
  terminalized on a runner-level error envelope, leaving
  agent_status/agent_wait blocked forever on a job stuck "running"; bash ran
  a compound command's later `;`/`||` clauses from the harness root when
  `cd <cwd>` failed — the wrong directory with no visible error; builder
  generated an unquoted `replace niffler.dev/sdk => ...` in go.mod (breaking
  every Go build in a harness root containing a space) and advertised a Go
  example that did not compile; fetch spill files could collide within the
  same second and overwrite a path already handed to the model (now
  createTempFile); console registered with a doubly-wrapped envelope, so
  core never saw its name/pid/tools and it never entered the catalog; and
  grep's `files` returned rg's unsorted walk order despite the documented
  "sorted, one path per line" contract.

- **bus: three safety fixes, all verified against a live nats-server**
  (`c2ef6ee`): the PATH-fallback spawn now raises max_payload to 8MiB via
  config file (the official nats-server rejects `--max_payload` as a flag —
  without this a hand-compiled dev run silently got a 1MiB bus and every
  oversized reply timed out, indistinguishable from a component hang), with
  a one-time core warning; core reads `natsConnection_GetMaxPayload` at boot
  and warns loudly when an attached foreign bus (NIF_NATS_URL) caps below
  what the harness needs instead of failing mid-conversation; and
  `reclaimOwnNats` verifies `/proc/<pid>/comm` is nats-server before
  signalling the pid from `var/nats-pid` — after a crash the kernel may
  recycle that pid onto an unrelated process, and this was the one place the
  harness signalled something it did not spawn this run.

- **lsp: readFrame honors the operation budget, not the first 250ms pump
  slice** — both the quiet and non-quiet paths gave up after a single empty
  pump slice, so a reported "60000ms" budget actually waited ~250ms and
  every bash-language-server query (shellcheck pushes diagnostics 300–500ms+
  after didOpen) failed with a fake timeout; both paths now keep pumping
  (stderr still drains every slice) until the caller's real deadline, and a
  dead server is still caught instantly (`d3562cc`). The readFrame and
  diagnostics timeout messages also append the server's last stderr line, so
  a "still indexing" complaint carries evidence (`1dbd4f2`).

- **store-migrate: `--dry-run --all` really migrated** — the `--all` loop
  hardcoded dryRun=false (all seven niffler bench roots got written that
  way); the flag now passes through and per-root verdicts read PLAN on a dry
  run. Also fixes an inverted source-engine guard: a root holding both
  stores died with the "no store data" message while the truly-empty case
  slipped through to a confusing engineFor failure (`4faec8a`).

## [0.2.0] — 2026-09-11

### Added

- **bus: natsnim is the default NATS client — `natswrapper` and `libnats`
  are gone** — the bus now runs on
  [gokr/natsnim](https://github.com/gokr/natsnim), a pure-Nim translation of
  `nats-io/nats.go`: the built binaries link libc alone, and `libnats-dev`,
  `cnats`, futhark and `opir` have left the prerequisites entirely
  (`make doctor` no longer checks them; `make install-native-deps` no longer
  installs them). The migration ran behind a `-d:nifflerNimNats` flag with
  the shim aliasing the new module to the old name — call sites
  byte-identical, both clients testable from the same source — and the full
  server suite passed with **each** client on the same commit before the
  guards collapsed to `import natsnim`. Wiring it into a real harness caught
  two client bugs the unit suites had missed (a 1 ms `NextMsg` that never
  read the socket; missing no-responders, so probing an absent component
  burned its whole timeout), and a subsequent review pass hardened the
  transport: absolute deadlines on every operation (a stalled peer can no
  longer hold a 20 ms request for 5 s), explicit handle ownership (destroyed
  messages no longer leak ~1.1 KiB each), bounded parser and queue memory,
  publish write-through with an opt-in batch API (`deferFlush`/`flushOutbound`
  /the `batch` template), and `TCP_NODELAY` (a 20-request loopback probe
  went from 829 ms to 3.5 ms). Head-to-head against `nats.go`
  (`natsnim/bench/compare`): connect and small request/reply at parity or
  faster; fan-out at publisher parity with the batch API (~1.5–1.7M msgs/s
  into a Go subscriber vs ~1.6M for Go itself) and ~1.3–1.5× behind through
  the pure-Nim subscriber (owned payload copies — a safety choice).
  `niffler.nimble` requires the client by URL; `config.nims` resolves it
  from the pkgs2 scan and honors `NATSNIM_SRC` for a local checkout while
  iterating on the client. The full story lives in
  `docs/research/NATSNIM.md`.

- **fabric: compiled-Nim executor (native guests), content-addressed cache,
  structured guest SDK** — the embedded Nim VM (nimeval) is gone:
  `fabric-exec` now writes the guest and compiles it with `nim c` into a
  private process (private HOME/TMPDIR, fresh nimcache), maps `guest.nim`
  line numbers back onto the author's lines in compile diagnostics, then
  execs in place. Approval still precedes compilation, and the trust class
  is now stated explicitly: approved native code may import any std module
  (bash-class trust, not a sandbox), so the banned-token/import lint is
  removed. The executor setsid()s and kills the whole process group
  (compiler, linker, guest, descendants) on timeout/cancel; RLIMIT_CPU/
  FSIZE/AS/NOFILE bound runaway; fd 3 is the protocol pipe and guest stdout
  is redirected to stderr so ordinary echo cannot inject frames. Guests get
  a structured SDK (`import fabricguest`): `call(tool, JsonNode) →
  JsonNode`, `toolCall`/`batch(openArray[FabricCall]) → seq[FabricOutcome]`
  (auto-chunked, ordered, per-item errors preserved, inputs validated
  before any mutation), `finish(JsonNode)` terminal with exactly-once
  semantics, `inputs()`/`stringArg`, `logg`/`log`; the legacy
  `callTool`/`batch(string)`/`finish(string)` forms remain as the compatible
  path. Identical programs reuse a cached binary keyed by the compiled unit
  (guest source with prelude + generated driver + guest SDK sources +
  compiler identity + build flags) under `var/fabric-cache`, LRU-evicted at
  boot and per run — a warm replay reports `compileMs: 0` and
  `cacheHit: true` on the new `ev.fabric.phase` event (results also carry
  `compileMs`, additively). A new on-demand `fabric_help` tool serves the
  bundled `REFERENCE.md` and the worked-example index from component-local
  assets, so models stop hunting the harness root for them (t30-high burned
  ~7 calls locating the files); the `fabric` description points at it.
  Optional `strings`/`tools` arguments accept an explicit JSON null as
  absent (a wrong type still fails, naming the kind it saw).
  `REFERENCE.md` is rewritten for the compiled structured style — skeleton
  with the full import preamble, `call()`/`finish(%*{...})` as the
  preferred API, tool-result envelopes, the corrected trust class, and an
  error table anchored to real native diagnostics — and the five examples
  are migrated to it (retry-loop probes `exit_code` instead of substring-
  matching serialized text). Setup is lighter: the compiler sources
  (nimeval/vm/dist-checksums) are no longer needed, so any Nim ≥ 2.2.10
  distribution works (`scripts/check-nim-toolchain.sh` updated;
  `fabricguest.nimble`, VM-only, dropped). Coverage: `tests/t_fabric_native.py`
  (compilation, structured JSON round-trips, a 33-call auto-chunked batch,
  cache hit and distinct-key behavior, legacy API, compile failure before
  any tool dispatch, missing-finish) plus process-group reaping and
  non-terminating-program stages, both wired into `make test-fabric`; the
  migration plan and phase status live in
  `components/fabric/docs/COMPILED_PLAN.md`.

- **fabric: mid-run cancellation** — stopping the session turn that launched
  a fabric program (or `agent_stop` on the job whose child runs it) now ends
  the guest within seconds instead of letting fabric-exec run out its whole
  deadline. Fabric subscribes `cancel.>` and polls it while the guest runs —
  the wildcard matters, because a stop landing while a nested bridge call is
  in flight is published on that call's component subject
  (`cancel.bash`/...), and the guest must still end. On cancel the executor
  is terminated, in-flight bridge calls are abandoned (inbox subscriptions
  destroyed, queued calls never dispatched), and the run reports
  `status: "cancelled"` (`ev.fabric.done`, tool result carries
  `cancelled: true`) — distinct from success and from failure/timeout.
  Cancels for other sessions are stashed so a queued run is skipped, not
  started, and a queued run is untouched by another run's cancellation.
  `agent_run` polls `cancel.agent` while it waits for its child, so a
  stopped parent turn cancels the child turn (publishCancel) instead of
  letting it burn its budget for a caller that is gone — this is what tears
  down nested `agent_run` children of a cancelled fabric program.
  `tests/t_fabric_cancel.nim` covers the busy-loop stop (cancelled outcome,
  no orphaned fabric-exec), a queued second run completing unaffected, and a
  guest blocked inside a nested bash call whose process tree is killed.

- **docs/research: DeepSeek Harness (dsh) study + the DSH steal proposal** —
  `docs/research/DEEPSEEK-HARNESS.md` surveys DeepSeek's open-source agent
  harness (~170k LOC TypeScript, everything-is-a-plugin on the Cordis DI
  framework, profiles/bundles/patch files, Landlock sandbox launcher) with
  file:line citations — the event-sourced conversation surface with
  provable deletions, the guarded tool pipeline, subagents. Companion
  `docs/research/DSH-STEAL.md` distills four candidate steals made
  Niffler-native (continuable subagents via activation epochs, forked
  children seeded from the parent's history, typed tool declarations
  delivered on demand as a tool result rather than prompt weight, and a
  `team` component with named teammates and a durable mailbox), each checked
  against the existing wire/topology/prompt-cache invariants. Explicitly a
  proposal; nothing here is implemented.

- **Bench: `deepseek-v4.1-flash` model + full30 reports** — the model is
  wired through DevPass / LLM Gateway on both lanes (niffler: baseUrl +
  model + `LLMGATEWAY_API_KEY`; pi: an llmgateway provider with
  `reasoning: true` and a `thinkingLevelMap` so `--thinking` reaches a real
  `reasoning_effort`; catalog ctx 1,050,000 / max out 393,216, runs pass
  `NIF_OPENAI_CONTEXT=1050000` since no catalog entry exists for the id).
  Reports: syn-large low — niffler 30/30 (56s, 26.8k tok avg) and pi 3/3 on
  the t28–t30 fan-out tier, all 1-round
  (`full30-syn-large-low-report.md`); deepseek-v4.1-flash low — both lanes
  30/30 (niffler 24s vs pi 16s avg) and high — both lanes 30/30, where
  niffler pays 3.4× pi's tokens and 2.8× the wall clock
  (`full30-deepseek-v4.1-flash-{low,high}-report.md`); and a niffler-only
  high rerun on the compiled-fabric build, 30/30 under the hardened t30
  verifier, with an explicit variance caveat — single-run deltas against the
  pre-fabric run are not attributable to the fabric change (cells with no
  fabric in their path moved as much as fabric cells in both directions)
  (`full30-deepseek-v4.1-flash-high-postfabric-report.md`).

- **Merged `read` + `read_many`; `grep` is now direct** — one `read` tool
  takes the canonical `reads` array (1..12 files/ranges in one call, each
  item `{path, offset?, limit?}`, per-item errors, identical items deduped,
  512KB aggregate cap) with the single-file `path` sugar; the separate
  `read_many` tool is gone, so the direct toolset loses a schema and the
  batch shape is visible at read time. The
  grep component's `grep` tool is promoted from on-demand to the default
  direct set (ripgrep search without a discover+invoke round trip); `files`
  stays on-demand. `grep`'s output byte cap drops 100KB → 32KB: broad
  patterns were doubling conversation context (an A/B cell fell 6.10M →
  4.74M tokens, peak context 158k → 135k). Baseprompt guidance now says
  "batch known-relevant reads (grep hits, imports)" instead of conditioning
  batching on the task naming files.

- **Web UI `/info` and `session_info` completion tokens** — core's
  `session_info` now reports `completionTokens` (the sum of
  `completion_tokens` over assistant messages with usage) alongside the
  message role counts, and the desktop UI gains an `/info [id]` slash
  command rendering that state (conversation id, title, model/provider,
  thinking effort, created time, workspace, message counts by role,
  context used/limit, input split cached/uncached, output). Builtin
  slash commands that duplicate richer UI flows are marked as aliases
  and hidden from `/help`, command descriptions move into locale
  strings (`slash.*` keys, en/zh/zh-TW), and `/info` rendering has its
  own localized strings.

- **Bench: fan-out tier t28–t30, suite renamed full30** — three tasks
  built so the mechanical work genuinely varies per item or the
  intermediates are oversized — the two shapes where a single `sed`
  fails and model-driven per-file edits burn a turn per file:
  t28-docbackfill (Go: 27 files across 3 packages each need their exact
  package doc comment inserted, replaced (drifted variants) or left
  untouched — three states per file, pinned by a behavior test),
  t29-logrollup (Python: 36 log files (~450KB) roll up into a
  byte-exact `summary.json` with canonical key order), and t30-ifacedrift
  (Node: 24 modules migrate to a new library API where each module's
  own `// profile:`/`// width:` header directives determine the correct
  arguments; the verifier carries an independent reference
  implementation). All red at base, verified green with a reference
  solution; task fixtures are deterministic and committed (t29's input
  logs included) so fresh checkouts run them. Bench-validated with
  syn-large: low tier solves all three with scripted bash (22–71s,
  3–7.5k tokens); high tier passes all three and reaches for fabric on
  t28 (recovering from three precise guest compile errors via
  `firstError` diagnostics) and t30 (one program driving all 24 edits
  plus verification in a single call, after reading
  `components/fabric/docs/REFERENCE.md`). The launcher and READMEs
  track the full27 → full30 rename; `REFERENCE.md` also gains a
  tool-result-envelopes section (the exact bash/edit/grep/read JSON
  shapes guests probe) and corrects the raising rule — a bash nonzero
  exit is a normal result (check `exit_code`), only tool-level failures
  raise.

- **Bench: trimmed-prefix reports (low + high)** — post-diet full27
  numbers on syn-large, niffler-only, against the pre-diet runs and pi
  on the identical protocol. Low: 27/27 round-1 (pi 27/27 with one
  2-round cell), avg 56s vs pi 74.5s, uncached input 3.1k vs pi 3.2k,
  cost parity ($0.0016 vs $0.0015/cell), first prompt 1690 vs 2482
  (`bench/reports/full27-syn-large-low-trimmed-report.md`). High:
  27/27 round-1, avg 264s vs 281s pre-diet — wall time is model
  reasoning, not footprint — uncached input −40% (10.5k → 6.4k), cost
  −5% (`bench/reports/full27-syn-large-high-trimmed-report.md`).

- **`make ram`: per-stack memory report (`scripts/niffler-ram.sh`)** — sums
  RSS/PSS over every process whose executable lives in a checkout's
  `var/bin` (harness, nats-server, all components, session runners,
  tui/cli/console) plus the desktop UI, grouped per stack: dev clone,
  nifflerprod, and each bench private harness (cwd under
  `var/bench/results/<run>/`) separately. Membership is by executable
  path, not a PPID walk (the tui parents an autostarted harness and a
  bench run's private bus belongs to the bench driver), and PSS is
  preferred over RSS so stacks sharing one `var/bin` don't double-count
  file-backed pages. Wired as `make ram`; `docs/MANUAL.md` "Common tasks"
  documents usage and the PSS-vs-RSS reading.

- **Bench: Synthetic `syn:large:text` model, suite renamed full27** —
  `config.json` gains a `syn-large` model (Synthetic's GLM-5.3-Flash:
  512k context, 64k output, efforts low/high/max, $0.15/M in / $0.50/M
  out / $0.04/M cache-read) wired for the niffler and pi lanes. The pi
  adapter gets a `synthetic` provider in its isolated models.json with
  `reasoning: true` + `thinkingLevelMap` — required so `--thinking
  low|high` reaches the API as a real `reasoning_effort` (the
  interactive `~/.pi` extension ships `reasoning: false`, which flattens
  both to the default); the niffler adapter carries `syn:large:text`
  transcript pricing, and the missing-key check is now generic (derived
  from config `apiKeyEnvs`, with a `.env` fallback so `SYNTHETIC_API_KEY`
  resolves). The high-effort timeout lesson scales `high` (x2, `max`
  x3) in both `run.mjs` and `launch.mjs`, and the custom suite is
  renamed full27 (t01–t27). First full27 run on it:
  `bench/reports/full27-syn-large-low-report.md` (thinking=low, both
  lanes 27/27, cache behavior clean on both).

- **Named tool profiles and sticky `invoke`** — a new on-demand core tool
  `profile` (ops `list`/`get`/`save`/`delete`, store kind `profile`) manages
  persistent selector lists applied on top of the fundamental direct set:
  `component` (every non-hidden tool of that component), `component.tool`
  (one exact tool) and `-name` (exclude, may trim the base or an earlier
  add). `session.profile` selects a profile when a conversation is first
  created; selectors resolve against the live catalog exactly once and the
  resolved set is persisted with the conversation's frozen snapshot — the
  profile is never consulted again, so resume stays byte-stable.
  Unresolvable selectors are skipped and reported as `missing` (unknown and
  hidden indistinguishable, same name-free rule as `invoke`, so a profile
  cannot probe for hidden tools), output is name-sorted, and `list`/`get`
  report `toolCount`/`estTokens` for pickers and budget checks. The
  complementary path for existing conversations is `invoke {sticky: true}`:
  after a successful call the target's normalized schema is appended to the
  persisted direct set — hidden tools never promote, a session tool
  allowlist defers it, and `NIF_MAX_DIRECT_TOKENS` (default 4000) caps the
  whole direct set — emitting a `reset:tools` status event when the direct
  set actually grows. Explicit discovery stays append-only in history with
  no automatic promotion. The web client gains `/components
  [all|direct|discovered|undiscovered]` filters (also in the Components
  panel, with text search), an explicit `/discover COMPONENT` /
  `/discover tool=NAME` command, and `/profile NAME` (or `/profile default`
  to clear) to set the client default used by `/new`.

- **External MCP servers as bus components (`mcp`, `mcp-bridge`)** — the
  `mcp` manager owns a store-backed server registry (kind `mcp`) with
  approval-gated CRUD (`mcp_add`/`mcp_edit`/`mcp_remove`), every add/edit
  validated through one real connect via `mcp-bridge --probe`, and spawns
  one supervised mcp-bridge process per server. Bridges (official Go SDK;
  stdio / streamable HTTP / SSE) announce the server's tools as ordinary
  catalog tools (`mcp_<server>_<tool>`, on-demand by default) reachable
  through `discover` + `invoke`. MCP sessions are lazy (connect on first
  call, idle timeout) and server-pushed tool-contract drift persists the
  fresh listing and restarts the bridge so discovery stays truthful.
  `${ENV}` references in headers, env, args and url are resolved at spawn
  time, so tokens stay out of the store. Prompts and resources: each
  server prompt registers a hidden `mcp_<server>_prompt` tool plus an
  `mcp-<server>-<prompt>` slash command (prompt submits render as user
  messages), and `mcp_<server>_resources` lists/reads resources (64KB
  text cap, base64 blobs); prompt cache changes ride the same drift
  flow. `mcp_search` queries the official MCP Registry
  (`NIF_MCP_REGISTRY_URL` override) and suggests an `mcp_add` config for
  npm/PyPI-packaged entries. Hardening: strict config parsing
  (`DisallowUnknownFields`, validated URL/env/header/timeout bounds),
  name + namespace collision checks, env allowlist for stdio servers,
  same-origin-only header injection with cross-origin redirect refusal,
  serialized call gate with mid-flight cancellation (`cancel.<server>`
  aborts in-flight MCP calls), >64KiB results spilled to
  `var/mcp-results`, capped probe buffers with secret redaction, and a
  stdio guard subprocess (lifeline pipe, process-group
  SIGTERM/SIGKILL, `PDEATHSIG`) so MCP servers never outlive the
  harness. Supporting changes: `core.spawn` accepts persisted args
  (restored on boot, preserved across supervisor restarts); the Go SDK
  gains `DeferAnnounce`/`Announce`, extracted `Wait`, exported
  `DieWithParent`, and a contract frozen after `Announce` (late
  registration panics; post-ready calls fail not-ready). `tests/t_mcp.nim`
  drives a dependency-free fixture server (prompts, resources,
  cancellation, killed-guard orphan regressions) plus a mock registry,
  and `make gotest` runs the mcp modules under `-race`. `docs/MANUAL.md`
  has a full "External MCP servers" section.

- **Web UI: MCP server manager panel** — `McpManager.svelte` (slide-over
  mirroring ProviderManager): self-loading server list with
  live/disabled badges, per-secret-key counts, two-click remove and
  refresh, plus an add/edit form covering transport (stdio/http/sse),
  args/env/headers (line format) and exposure/effect/approval/
  concurrency/timeout. Talks straight to the mcp component's tools
  (120s saves — validation runs one real connect); header MCP button and
  en/zh/zh-TW strings; shared `mcpForm` model, warnings/lastError/idle
  display, and 4 UI tests.

- **Bench mid-tier tasks t18–t27** — t01–t17 saturated (frontier models
  clear them in ~20s/cell) while SWE-bench cells burn hours, so ten new
  tasks target 2–10 min/cell with difficulty from spec fidelity and edge
  cases instead of volume: LRU+TTL with injected clock (go), token
  bucket refill math (py), LCS-aligned JSON patch (node), varint/zigzag
  wire codec (go), vixie cron next-run (py), interval merge + min-rooms
  (go), deterministic Levenshtein edit script (node), race-tested FNV
  shard map (go), mini log-query language (py), ustar reader (nim). Each
  ships tests + `test.sh` in the base commit, red at base, verified
  green with a reference solution. Supporting bench fixes: the launcher
  accepts task names (`t22-cronnext` style) alongside indexes;
  `run.mjs` chmods the prepared `test.sh` to 0755 (the plain copy lost
  the exec bit, costing every cell a wasted exit-126 round) and the
  committed task sources now carry the bit too; `run.mjs` aborts when a
  task has no runnable verifier. First mid-tier calibration in
  `bench/midtier-analysis.md` (niffler vs pi, glm-5.3-flash low: 20/20
  pass, niffler avg 164s vs pi 103s, 84 LLM calls of which 61 are
  <60-token tool-selection turns) with the README table updated.

- **Prior-art analysis of Reasonix** (`docs/research/REASONIX.md`) —
  research note on the DeepSeek-Reasonix codebase (Go, single binary):
  transport-agnostic controller, MCP client, plugin/sidecar extension,
  permission postures, and a ranked list of the ten highest-leverage
  candidates for Niffler. Explicitly not a plan.

- **Store engines: SQLite and TiDB behind `NIF_STORE_BACKEND`** — the store
  bus contract is now an interchangeable engine choice with one component
  identity: every engine registers as `store` v0.1.0 with identical
  put/get/list/del tools and result shapes, and core resolves the manifest
  entry's binary from `NIF_STORE_BACKEND` (`barrel` default, `sqlite`,
  `tidb`; unknown values refuse boot). `components/store-sqlite` is pure-Go
  modernc.org/sqlite (goose embedded migrations, WAL, flock single-writer,
  one-statement upsert/CAS) and `components/store-tidb` speaks the MySQL
  protocol (DSN from `NIF_STORE_TIDB_DSN`, pessimistic upsert transactions,
  `utf8mb4_bin` for byte-exact ids). `tests/t_store.nim` takes a
  `NIF_STORE_BIN` override so one bus-contract suite runs against any
  engine (`make test-store` / `test-store-sqlite` / `test-store-tidb`), and
  `tools/bench_stores.nim` benchmarks engines at the bus level.

- **`make install` / `make uninstall`** — installs `niffler`-prefixed
  symlinks to the built binaries plus a `niffler-tui` wrapper (which
  performs the opt-in plugin dance before launching the TUI) and generates
  a starter `.env` (`scripts/install.sh`); README quickstart now points at
  it, with clone-equals-instance isolation noted.

- **Bundled skill `niffler-harness`** — operational guide to the running
  harness itself: lifecycle (`make run` / `--minimal` / `--recover` /
  `make down`, autostart rules), session runners, the store (engines,
  reading a conversation out via `cli`), self-extension end-to-end with the
  `x-harness.*` schema extensions, bus debugging (`console`, `cli`,
  `observe`, `logfile`, prompt-cache discipline), plugins/skills discovery,
  config and a recovery cheatsheet. Complements `niffler-tools` (which
  tool) and `niffler-fabric` (program construction). `niffler-tools` gains
  an execution-contexts section (main session vs `agent_run` vs fabric
  guest), a per-conversation toolset reminder, and the model-catalog-
  as-authority pointer. The expert advisory peer embeds it in the judge
  prefix — `SkillAllowlist` now carries all three bundled skills
  (`niffler-tools`, `niffler-fabric`, `niffler-harness`) and `t_expert`
  asserts the full set loads.

- **NATS server as a first-class Go component** — `components/nats`
  rebuilds the official nats-server (v2.14.6, in-process server library,
  CLI-compatible) into `var/bin/nats-server`; core prefers that binary over
  a PATH install, so `make build` alone satisfies the bus dependency and
  pure-desktop use needs no `go install` of nats-server. `make setup` drops
  `install-nats`; tests and the bench prefer the built component too.

- **Bench: full17 task set, thinking profiles, CodeWhale lane** — the
  comparison bench grows to 17 tasks tagged by kind (general / fabric /
  expert / selfextend; six seeded-bug repairs, a racy worker pool under
  `-race`, INI/async/log-summary CLI tasks, batch rename, TODO sweep,
  JSON API fetch, build-a-checker self-extension). A 4th adapter drives
  CodeWhale headless (`exec --auto`, per-run CODEWHALE_HOME with a
  provider table rewritten per combo — union, not first-boot freeze);
  SWE-bench Verified runs as its own subset. A `thinking` config section
  maps one CLI flag across harnesses — niffler forwards
  `reasoning_effort`, pi needs `thinkingLevelMap` to send a real "max",
  opencode uses `--variant`, codewhale writes its config — so `--thinking
  low|max` multiplies the matrix cleanly.

- **Expert: tool-selection mission, judgment audit** — the expert's job
  is now keeping the working session on the correct Niffler tool. Its
  prefix snapshots the observed session's frozen direct exposure and
  allowlist via `core.prompt_preview` (an allowlisted session is never
  told about tools it cannot call), is backed by two bundled skills
  (`niffler-tools`, `niffler-fabric`) loaded from the skills component
  behind a reviewed allowlist, and demands steers that name component +
  exact tool + argument shape (or a fabric sketch). Every parsed judgment
  lands in `ev.log.expert` (silence reasons included), in-flight tool
  calls read as "RUNNING", and session runners now serve `prompt_preview`
  / `doctor` (they share `svc.core.call`, so the expert's probes used to
  land on a runner and fail 5/17 follows).

- **fabric: curated program writes + bench self-review** — the store's
  `put` is reachable from sessions (onDemand, sessionId-injected,
  kind-scoped: sessions may write only `fabricprog`; harness-managed
  kinds are rejected), so the documented curation flow works from a
  conversation. `bench-selfreview` v2 distills a whole run (136 cells)
  with an embedded python walker into ~11 calls and reports per-kind
  aggregates, invalid/missing cells and bash file-inspection/prompt-mass
  drift flags.

- **`make release`** — `make build` stays debug (fast, runtime checks
  on); `make release` rebuilds `var/bin` with `-d:release` for benching
  and production. The mode is stamped in `var/bin/.mode` and a flip
  wipes the binaries, so nothing stale survives the switch.

- **CI: PR gate** — `pull_request` to main runs the full bus-contract
  suite on GitHub Actions (hermetic: private NATS + temp NIF_ROOT per
  test, stub LLM, no API keys), 45-minute job timeout, doc-only PRs
  skip via paths-ignore.

- **LLM per-request timing telemetry** — one INFO stderr line per chat
  request: time to first token, total duration, prompt/completion
  tokens, effective tok/s, reasoning effort and reasoning length,
  aborted status on stream errors. The supervisor captures it into
  `var/logs/llm.log` so bench runs can separate provider routing from
  request shape.

- **UI: human-first slash results, thinking effort "max"** — slash
  command results render the payload itself (crafted `summary` verbatim,
  now `text` first after the tool-result change, pretty JSON as
  fallback), and the per-conversation effort selector cycles
  auto/low/medium/high/max end to end (session tool → llm
  `reasoning_effort`).

- **SDK: `jsonx` nil-safe JsonNode helpers** — `jkind`/`isStr`/`isObj`/
  `isArr`/`listOf`/`jdump` cover the nil-unsafe half of std/json (pure
  std/json, unit-tested in `t_jsonx`); born from a SIGSEGV on a missing
  text field.

- **CodeWhale borrows — quick-win batch** (docs/research/CODEWHALE.md):
  techniques adopted from the CodeWhale coding agent (Rust, gemini-cli
  fork). New `hooks` component: operator shell commands on selected bus
  events (`ev.session.turn`, `ev.log.>`), payload as JSON on stdin,
  observe-only (no approval steering — that stays core's gate),
  env-configured, off by default, worked examples in
  `components/hooks/README.md` (`tests/t_hooks.nim`). New core tools:
  `prompt_preview` (composed-request provenance: prompt source/bytes,
  project context files, frozen direct vs discovered tools — read-only,
  never sends) and `doctor` (one-shot machine-readable health report:
  store/llm/provider/systemprompt/catalog, read-only probes). `git` gains
  `review_receipt` — local diff-fingerprint write/check pair under
  `var/review-receipts/` for pre-push review handoff, never calls a model.
  `skills` gains `skill_audit` — unmerged on-disk inventory making skill
  shadowing visible. Cache economics surfaced: `ev.session.status` carries
  `cacheHitTokens`/`cacheHitRatio` (frozen-prefix hit rate),
  `ev.session.context` names its reason (`reset:trim`, `warn:threshold`),
  the web UI shows `⚡ NN% cached` per message and a trim-resets-cache note;
  the niffler-tui plugin shows a `⚡ NN% cached` status-line chip
  (niffler-tui `feat/cache-stats`). `sdk/dotenv` hardened: 1 MiB cap,
  symlinks/hardlinks refused, no variable expansion. AGENTS.md documents
  the prompt-cache contributor rule (frozen prefix vs append-only history).

- **bash: oversized output spills to a temp file, paged with `read`** — the
  transcript keeps a 12KB cap: when a command's output exceeds it, the full
  capture (bounded at 2MB) is written to `var/toolout/<session>/<id>.out`
  and the transcript keeps head + tail with a marker carrying
  `result.spill {path, bytes, lines}`. The model pages the rest with the
  existing `read` tool (offset/limit), so no new tool and no prompt weight;
  spill files are swept after an hour, and paged slices arrive as ordinary
  new tool results, so the frozen prompt prefix stays cache-valid.

- **LLM auto-retry (B3)** — the session runner classifies chat failures and
  retries transient ones (429/5xx/overloaded/timeout/connection drop) with
  exponential backoff + jitter, `NIF_LLM_MAX_RETRIES` (default 2, 0 disables);
  auth/quota/bad-request fail fast. Every retry announces
  `ev.session.retry {attempt, maxRetries, delayMs, error}`. Policy lives in
  `core/retry.nim`; unit-tested, plus an end-to-end scenario (two mocked 503s
  then success) in the parallel test suite.

- **Usage-accurate context accounting (A2) + cache reporting (A3)** — the
  context guard trims at min(90% of window, window − 16K output reserve;
  `NIF_CTX_RESERVE`) instead of a bare ratio, and the pre-usage chars/4
  estimate now counts reasoning, tool-call arguments and per-message
  overhead. Per-conversation prompt-cache counters (from the provider's
  `cached_tokens`) surface as `cache {prompt, read, hitRate}` on session
  status events, in the conversation header and in `session_info` —
  making cache hostility measurable before compaction lands.

- **Parallel tool waves and process replicas** — session runners fan out
  explicitly `x-harness.parallel` calls over distinct NATS reply inboxes and
  commit results in model order. Stateless logical components can now set
  `replicas: N` (1–16) in `manifest.yaml` or `core.spawn`; the supervisor,
  catalog, persisted shape, status, and group lifecycle are replica-aware.
  Four `grep` replicas ship by default, and the timing contract proves two
  one-second same-component calls finish in about one second without adding
  threads or `{.gcsafe.}` handlers to the default Nim SDK pump. The Go SDK
  gained bounded `ToolConcurrent` goroutine dispatch with serialized-handler
  barriers and graceful waiting; the audited `llm.chat`, `llm_resolve`, and
  `llm-openai.chat` handlers now overlap across independent sessions.

- **Live model ids from the provider's own /models endpoint** — two
  complementary surfaces over models.dev (metadata authority: limits,
  pricing) with the provider itself as id authority:
  - `provider` component: new `provider_models` tool probes
    `{base}/models` — by stored `nickname`, or explicit `baseUrl`+`apiKey`
    for the connect form before the credential is saved. Disk-cached
    5 min per endpoint under `var/models-served/`; a failing probe serves
    the last-known-good cache; OAuth credentials are honored.
  - `llm` component: registers an `x-models-source` plugin (priority 150)
    whose JSON Merge Patch adds the ids each provider was observed serving.
    Probes run in the background after chats (10-minute TTL, never blocking
    or failing a chat); the models component merges the patch on its normal
    refresh cycle so every bus client sees served ids.

- **Subagent budgets: per-job token and tool-call caps** —
  `agent_run`/`agent_spawn` accept `maxCalls` (total tool dispatches per
  child turn, 1-500 — every dispatch attempt counts, success or error) and
  `maxTokens` (cumulative provider-reported tokens across the child's LLM
  rounds, checked before each new round). Both freeze into the child
  conversation header like `maxRounds` and end the turn as
  budget-exhausted instead of spending more.

- **Real command cancellation for bash** — a cancelled turn now kills the
  running command's whole process tree: the runner publishes
  `cancel.<component>` when it abandons an in-flight dispatch, and the bash
  component kills the command's process group promptly (exit 130). Commands
  run as the leader of their own process group (fork + setpgid + execvp), so
  the tool's own timeout now reaches descendants too instead of orphaning
  them (`sleep 100 &` no longer survives). Components opt in by subscribing
  their cancel subject and matching the injected session id.
- **SWE-bench Verified pilot run end-to-end** — 10 sympy instances, one-shot,
  official swebench 4.1.0 Docker grading, both bench models × pi/opencode/
  niffler: deepseek 9/9/6, glm 8/7/5 (resolved counts). Niffler resolves
  fewer tasks at 2.3–2.9× less total tokens per task. Protocol changes the
  pilot forced: recipe-style task prompts (flash agents previously burned
  turns on env archaeology and produced empty diffs), transport-level round
  retries (2×, never for auth/balance), process-group SIGKILL + stdio EOF on
  runner timeouts (an orphaned opencode child held the pipe and delayed
  `close` by ~20 h), and hidden gold/test-patch cards moved to
  `~/.cache/niffler-swe/cards`. Curated report:
  `bench/reports/swe-sympy10-pilot-report.md`.

- **fabric reliability pass + typed mode + named library** — the
  programmable-tool substrate hardened end-to-end (Phase 1.5–4):
  persistent bounded frame buffering (coalesced frames no longer
  starve the selector a round-trip late), scoped nested leases (an
  outer program's tool lease survives an inner `agent_run`), private
  session context stripped before targets, approvals and events, one
  monotonic absolute deadline for the whole run (`min(target tool
  timeout, remaining program time)` per nested call), complete bounded
  JSON-schema validation at admission, and hard caps on source,
  `strings` payload, frames, logs, results, artifacts and OS limits.
  `fabric` gained a **typed mode** (`tools: [...]`): the selected tool
  schemas are fingerprinted and pinned for the run (a
  `catalog-changed` error replaces silent drift against a replaced
  component), `fabricmeta` generates input-typed Nim wrappers
  (`tools.grep(...)` with compile-checked arguments), and a tool's
  scalar `outputSchema` types the wrapper's return value. Approvals
  show a manifest — source digest, viewable source
  (`var/approval-sources/<digest>.nim`), selected tools and budgets —
  with digest-keyed auto-approval: the same program runs freely again,
  any different program asks again. Repeatable programs live in a
  **named library** (`fabric {name}`, store kind `fabricprog`).
- **Bounded batch calls + effect declarations** — `batch(...)` runs up
  to 16 independent calls with 4 on the bus at once (host-backed, no
  guest async), returns per-item outcomes in input order under one
  deadline, and a failing item lands in its slot without aborting the
  rest. Tools declare `x-harness.effect` (`"read"` | `"write"`,
  default write): batch reads fill the concurrency cap together while
  writes run exclusively, so concurrent mutations are prevented by
  construction (per-target write overlap remains the deferred delta).
- **Durable background agent jobs** — `agent_spawn` starts a subagent
  and returns `{jobId, sessionId}` immediately; `agent_status` is a
  non-blocking durable lookup, `agent_wait` blocks until a terminal
  state, `agent_steer` injects a message into the live turn, and
  `agent_stop` cancels for real (llm.cancel side-channel plus a
  `__cancel` control message on the steer channel, honored at round
  tops; terminal records read `stopped`). Jobs are store-backed, so
  terminal state survives restarts and a late wait can't miss it,
  announced as `ev.agent.started`/`done`. Stale records reconcile
  lazily against the live catalog and the child transcript (missed
  completions synthesize from the transcript, dead runners record
  `interrupted`); lost stops re-arm once. Spawn accepts a `budgetMs`
  job budget (enforced lazily on observation with agent_stop
  semantics) and passes the subagent's reasoning effort through.
- **Agent lifecycle semantics** — fail-closed lineage (a lineage-store
  failure closes spawning instead of orphaning children), the original
  interactive caller propagates to child approvals, child LLM failures
  report as failures rather than successful text replies, and idle
  child runners retire on their own (`NIF_RUNNER_IDLE_S`).
- **Correlated fabric lifecycle events + UI activity strip** —
  `ev.fabric.started` / `call.started` / `call.done` / `done` on the
  bus, correlated by `runId` with bounded metadata; `started` fires
  only after admission and `done` carries real call counts, budget
  usage and component/result-byte sizes. The console renders the trace
  live, and the desktop UI surfaces fabric runs and background jobs as
  a compact activity strip without leaving the chat. Oversized-result
  artifacts (`var/fabric-artifacts/`) get retention sweeps at boot and
  per run.
- **systemprompt component** — the conversation constitution as a
  replaceable component: session runners ask `svc.systemprompt.call`
  once per conversation for the real system prompt (product prompt +
  the repo's AGENTS.md/CLAUDE.md chain); absent, slow or broken, core
  falls back to its minimal baked-in prompt. Replace the component to
  replace the constitution.
- **Bundled skill scope** — the repo's `skills/` tree ships with
  Niffler as a bundled scope in `skill_list`/`skill_load`, discovered
  even when NIF_ROOT differs from the repo, shadowable by
  project/home scopes and never removable via `skill_remove`.
- **`session_info` tool** — conversation self-introspection for the
  LLM: id, title, model selection, thinking effort, context window and
  token usage, plus message counts by role. Without a sessionId it
  answers about the current conversation (a session runner injects its
  own id); any other conversation id inspects that conversation.
- **`dialog` component — a component in pure bash** — the wire
  contract is the component: `components/dialog/dialog.sh` speaks
  envelopes with only the nats CLI and jq (no SDK, no compile step —
  `make build` copies it to `var/bin/dialog`). `dialog_show` pops an
  info/warning/error dialog on the user's desktop (zenity →
  notify-send → log fallback), `dialog_ask` asks a yes/no question and
  returns the answer (`yes`/`no`/`timeout`). Ships with `make build`
  but is not autostarted — spawn on demand via `core.spawn`
  (approval-gated). Prerequisites added to `make setup`/`make doctor`:
  natscli, jq, zenity.

- **Bench `niffler-expert` variant** — paired measurement of plain Niffler
  vs expert-assisted Niffler: the runner arms `expert_follow` on the exact
  task session before its first turn (setup excluded from time-to-green),
  records judgment/steer/acceptance/stale-drop counters plus judge tokens
  per result, and folds judge usage into the run totals. Judgments run on a
  separate cheap flash provider — `config.json → expertJudge`, default
  Synthetic `syn:small:text` (GLM-4.7-Flash), wired through
  `NIF_LLM_PROVIDERS` so the shared llm component reaches a second provider
  without touching the worker's. Raw run output moved from `bench/results/`
  to `var/bench/results/` (disposable runtime state; `make clean` wipes it,
  the committed record is `bench/reports/`); after `patch.diff` capture the
  runner strips each nested `.git` by default (`--keep-repos` opts back in),
  and workspace scanning ignores `**/var/**`, so completed tasks stay out of
  editor Source Control. `report.mjs` also gained a working `--latest`.

- **Harder benchmark task `t06-stackvm`** — a cross-file Go stack VM and
  assembler with missing opcodes plus seeded operand-order, jump,
  underflow, label-resolution and comment bugs. The base suite fails in
  milliseconds and a separately applied reference solution proves green;
  its end-to-end labeled loop exercises the runner's feedback rounds when
  an agent fixes only part of the contract.

- **Bench harness comparison framework** — `bench/run.mjs` orchestrates
  niffler/pi/opencode × model combos (deepseek-v4-flash, glm-5.3-flash):
  per combo it copies the pristine task repo, loops [agent turn →
  `test.sh` verify → feed failure back] and records time-to-green,
  provider-reported token usage and diff stats, with a protected-file
  guard marking test tampering invalid. The pi adapter isolates
  `PI_CODING_AGENT_DIR` (+ JSON mode, session JSONL usage), opencode runs
  `--format json --pure` (step_finish tokens), niffler gets a private
  NATS + isolated `NIF_ROOT` per model (blocking session calls,
  transcript usage). Five tasks (go/python/nim/node) are red at base and
  verified green with reference impls. SWE-bench Verified importer
  (`bench/swe/import.mjs`) downloads all 500 Verified task cards via the
  HF datasets-server API (no pip/parquet needed), and a task-level
  `verify` script gives the runner hidden-test mode: `test_patch` is
  applied only at verification time, so the agent never sees the tests.
- **SWE-bench Verified pilot** — the official evaluation path is wired
  into the bench runner end-to-end and proved on `sympy__sympy-11618`
  (no-op patch unresolved, dataset gold patch resolved; 3.92 GB official
  image, ~9 min first pull + evaluation, ~25 s cached):
  `bench/swe/setup.sh` bootstraps a Python 3.12 uv venv under
  `var/bench/swe/.venv` with the `swebench` harness pinned to 4.1.0 (the
  classic release with repo/version test specs and prebuilt
  `sweb.eval.*` images; 5.x cannot evaluate Verified's classic rows);
  `import.mjs` pulls task cards from the HF datasets-server API
  (`--repos`/`--limit` for subsets, gold patch + environment metadata
  included but kept outside generated agent repos); `prepare.mjs` turns
  cards into a `run.mjs` task root — per-task checkouts at exactly
  `base_commit` with no future refs (one shared git mirror, hidden
  gold/`test_patch` never exposed), official images pre-pulled;
  `verify.mjs` grades a candidate patch with the official Docker harness,
  applying `test_patch` only inside the disposable evaluator container.
  `run.mjs` gained `--task-root` for generated/custom task roots, a
  hidden-verifier feedback message, and `git add -N` so untracked files
  count in diff stats and the submitted patch. First pilot: 10 SymPy
  cards × niffler/pi/opencode, one-shot submissions (`--rounds 1`).

- **Expert advisory peer (`expert`)** — one expert follows one working
  session: a bounded current-turn observation built from `ev.session.*`
  events, a stateless LLM judgment over a cache-stable knowledge prefix
  (policy + non-hidden catalog hints, versioned), and fail-closed delivery
  through the new turn-bound `svc.session.<id>.advise` request/reply —
  accepted only while that exact turn is live, folded as a marked user
  message and announced on `ev.session.advice`. Core now emits
  `ev.session.turn` and correlates every session event with a `turnId`;
  `ev.session.toolcall` gained `callId`, start/done phases and a stable
  `errorCode`. Silent by default, approval-gated follow, best-effort
  scheduling (the working session never waits); `tests/t_expert.nim`
  proves the loop with a scripted mock llm. Cache economics are
  measurable from day one: the `llm` adapter forwards
  `prompt_tokens_details.cached_tokens`, core passes usage through, and
  `expert_status` accumulates judgment prompt/cached/completion tokens.

- **SDK result-convention helpers** — `okResult(extra)` / `errResult(msg, code, extra)`
  build the canonical `{ok, error}` tool-result shape (mirrored as
  `OK`/`Err`/`ErrCode` in the Go SDK and `okResult`/`errResult` in the TS SDK),
  and `comp.requestOk(...)` turns an `ok:false` reply into an exception so
  callers stop hand-rolling ok-flag chains. Components migrated off the
  hand-rolled `%*{"ok": false, "error": ...}` literals.
- **SDK session-subject + path helpers** — `sanitizeSessionId`,
  `sessionCallSubject`/`sessionSteerSubject`/`sessionToolSubject`,
  `resolveNatsUrl`, `rootDir`/`rootVarDir` (Nim: pure `sdk/subjects.nim`,
  shared by core like the envelope; Go `wire.go`, TS `wire.ts`). The
  sanitize-once rule now has a single implementation per language — previously
  copied in core, agent and fabric.
- **`comp.onDrain(handler)`** (Nim/Go/TS) — register cleanup callbacks for
  `ev.sys.drain` without hand-wiring an event subscription (store closes its
  barrel-db with it).
- **Subscription OAuth logins (ChatGPT Plus/Pro, Claude Pro/Max)** — the
  same PKCE flows Pi and opencode use: `provider_oauth_start` returns the
  authorization URL (browser login via fixed localhost callback ports, or
  OpenAI's device-code flow for headless machines; manual
  code/redirect-URL paste as fallback), `provider_oauth_complete` polls and
  exchanges the code, and the provider component owns refresh — tokens
  rotate transparently on read within 5 minutes of expiry and refresh
  tokens never leave the component. Providers gain `authType`, `protocol`
  and `expiresAt` fields; exports carry live refresh tokens.
- **Wire-protocol routing in `llm`** — providers now declare a `protocol`:
  `openai-chat` (default, unchanged), `openai-codex` (ChatGPT's Codex
  Responses endpoint with OAuth headers, message translation to the
  Responses API, SSE event mapping) or `anthropic` (Messages endpoint with
  Claude Code identity headers and tool_use/tool_result block
  translation). All three share the existing chat result shape, so core
  and UIs are unchanged.
- **Provider Manager OAuth UI** — subscription sign-in buttons (OpenAI
  browser/device, Anthropic browser) with live pending state, device-code
  display, manual-code fallback and OAuth badges on stored providers;
  an API-protocol selector for API-key providers; protocol-aware model
  defaults (`gpt-5.4`, `claude-sonnet-4-6`) and catalog ids.

- **UI: conversation controls at TUI parity** — slash commands (built-ins
  `/provider /model /effort /connect /status /new /session /think /tools
  /locale /help` plus the declarative plugin registry) with tab completion
  and did-you-mean hints, thinking and tool-card display modes
  (ctrl+T / ctrl+E), a colored context gauge (same 75%/90% thresholds as
  core), mid-turn steer, and a two-stage stop (arm, then force-cancel via
  `llm.cancel.<sessionId>`).
- **Per-conversation thinking effort** — `session {thinking}` accepts
  low/medium/high (empty clears, thinking-only calls run no inference),
  persists it in the conversation header and forwards it to the LLM as
  `reasoning_effort` (omitted for providers without support). The TUI
  cycles it with ctrl+g.
- **Session titles** — `session {title}` renames a conversation
  (rune-safe 48-char cap; title-only calls are valid); fresh
  conversations auto-title from the first user message's first line, so
  session lists are descriptive instead of `conv-<epoch>`.
- **Declarative slash-command registry** — components declare a `slash`
  section in reg.publish (`{name, description, tool, params[]}` with
  per-param completion sources); core validates it, exposes it in
  catalog snapshots and checkpoints the merged table to the store
  (kind `slash`) before `ev.catalog.updated`, so UIs read store-first
  and follow live. Both SDKs gain the registration API.
- **fabric component** — programmable tool calling via an embedded Nim
  VM (docs/research/FABRIC.md): the model writes a Nim program, a per-program
  executor (nimeval, RLIMIT-capped, no bus access) runs it, and every
  nested tool call re-enters the session proxy (approval, lease,
  budgets, audit). maxCalls budget, output cap with artifact fallback,
  compile errors surfaced as diagnostics, `ev.fabric.log` activity
  events, and worked examples the LLM reads as its documentation.
- **agent component** — subagent sessions via delegated child runners:
  `agent_run` prepares a child session runner (`session_prepare`),
  drives it mid-turn and returns its reply; a depth guard denies nested
  agents; the child transcript is inspectable via the returned
  sessionId. Hybrid fabric programs can call `agent_run` mid-program.
- **Nested-call proxy + session leases** — `svc.session.<id>.tool` is
  pumped from dispatch's idle slot so nested calls (fabric programs,
  subagents) re-enter the one dispatch gate (approval, required-args
  validation, per-tool timeout); `x-harness.sessionContext` injects
  `{session, lease}` and stale leases or hidden/chat/invoke targets are
  denied fail-closed.
- **edit component** — the file-tools component: `read` (plain, pageable,
  verbatim content for old_string), `write` (atomic whole-file, merged
  from the former write component) and `edit`/`undo_last_edit` with a
  guarded fallback cascade for near-miss old_strings (trailing
  whitespace, indentation drift, unicode punctuation folding, block
  anchors with Levenshtein similarity, double-escaped text),
  `replace_all`, and lenient input shapes — ambiguity always stays a
  hard error, fuzziness only rescues not-found.
- **git component** — read-only repo inspection: `git_status`/
  `git_diff`/`git_log`/`git_show`/`git_blame` over fixed argv (never a
  shell), paths scoped to the harness root, ~40KB caps with narrowing
  hints; mutations stay in bash.
- **UI locales** — typed en/zh/zh-TW catalogs (missing keys fail
  typecheck), auto-detected from `navigator.language` and cycled via a
  header button; bilingual website and zh/zh-TW docs.
- **Network mirror knobs** — `NIF_GIT_MIRROR` rewrites the plugins clone
  host (CNB/Gitee mirrors), `NIF_NPM_REGISTRY` overrides the registry
  for TS-component builds (docs/MANUAL.md).
- **Component manifest defines** — `niffler.json` entries may list
  `defines: ["ssl", ...]`, appended as `-d:NAME` (identifier-whitelisted,
  so defines can never inject flags or shell) by builder and plugins.

- **Minimal boot profile** — `./var/bin/niffler --minimal` starts only the
  `store`, `bash`, and `llm` manifest services, using `NIF_OPENAI_*` directly
  without the `provider` or `models` components. Core/NATS and on-demand
  session runners still operate normally. Persisted agent-added components
  stay stopped without their records being deleted, and a later normal boot
  restores them. `--minimal` composes with `--recover`; covered by the core
  bus-contract test.
- **Progressive tool discovery** (docs/MANUAL.md, "Progressive tool discovery") — the catalog stays
  complete, but each conversation freezes a small immutable *direct*
  toolset into its LLM prompt (13 shipped tools: core `discover`/`invoke`,
  bash, store get/list, grep/files, write, hashline read/replace/
  undo_last_replace, skill_list/skill_load). Everything else is on demand
  (`x-harness.onDemand`) or hidden (`x-harness.hidden`): `discover`
  returns deterministic hints and full schemas as ordinary tool results
  (append-only, so provider prompt caches stay valid), and `invoke` calls
  any live non-hidden tool through the normal approval/timeout path —
  including components registered after the conversation started.
  `catalog {op: list}` and `ev.catalog.updated` are now the direct
  projection; `{op: snapshot}`/`{op: components}` remain complete.
  Exposure state persists per conversation (`<sessionId>:tools` store
  document) and drives the UI Live Components panel (direct/seen/demand/
  internal). Covered by `tests/t_discover.nim`.
- **Directed approval routing** — approval requests now route to the
  component that is driving the turn instead of a global broadcast: call
  envelopes carry a self-declared `caller` (all four SDKs), and when a
  session turn raises an approval the request goes to that component's
  private subject `svc.approval.<caller>.request`. The driver acks it
  (`{id, ack: true}` — a human is being asked) and later answers
  `{id, ok}`; a missing ack within ~1.5s rebroadcasts on
  `ev.approval.request {fallback: true}` to any interactive client, and
  direct (non-session) calls broadcast immediately. Core publishes
  `ev.approval.resolved {id, ok}` when a verdict lands so every client
  dismisses stale modals. The web UI acks + answers on its private
  subject, and `observe`'s known-event list covers the new subjects; a Go
  SDK test pins the envelope `caller` round-trip (legacy caller-less
  envelopes still parse with an empty caller).
- **Developer source-counting helper** — `scripts/cloc-niffler.sh` runs `cloc`
  over the maintained Nim, Go, TypeScript, Svelte, and web sources while
  excluding generated/build/runtime paths.
- **UI-owned harness lifecycle** — `scripts/niffler.sh` (and `make
  up/down/status`) are gone; the binaries own start/stop. Any interactive
  client (the desktop UI, interactive plugins) calls the SDK's
  `ensureHarness`: probe `NIF_NATS_URL` → `var/nats-url` → 127.0.0.1:4222
  for a live core, else spawn `var/bin/niffler` detached with
  `NIF_AUTOSTART=1`. Interactive frontends register `"client": true`; an
  autostarted core exits when the last one departs
  (`NIF_AUTOSTART_IDLE_S`, default 10s) or when none arrives within boot
  grace (`NIF_AUTOSTART_BOOT_S`, default 60s). A manually started
  `./var/bin/niffler` (terminal admin shell) never self-terminates.
  `niffler-ui`'s repo root is baked via ldflags at `make ui` time, so the
  installed desktop icon is the whole system; `make recover` stops any
  running harness inline. Covered by `tests/t_autostart.nim`.
- **models component** — a Go component serving the models.dev provider/
  model catalog over the bus (docs/MANUAL.md, "Model catalog"): embedded offline seed,
  validated atomic cache with last-known-good fallback, strict model
  resolution, searchable capabilities/limits/pricing, and deterministic
  `x-models-source` plugin patches (RFC 7396 JSON Merge Patch) discovered
  automatically from other registered components; refreshes publish
  `ev.models.updated`. `llm` resolves each model's context window through
  the catalog (per-provider override → `NIF_OPENAI_CONTEXT` → catalog →
  built-in fallback), so core's context guard uses real provider metadata.
- **provider component** — a Go component turning the LLM backend
  configuration into store records (kind `provider`, docs/MANUAL.md
  "Provider registry"): `provider_add`/`list`/`switch`/`active`/`remove`/
  `export`/`import`, with the first added provider becoming active, keys
  never leaked by `provider_list`, active-fallback on removal, and
  `ev.provider.switch {nickname, previous, at}` notifications on every
  switch. `llm` now resolves its default backend from the active stored
  provider on each chat call — `provider_switch` live-updates the LLM
  backend with no restart — falling back to `NIF_OPENAI_*` and
  `NIF_LLM_PROVIDERS` when the component is absent or nothing is active.
  Secret-handling tools (`add`/`import`/`export`) are approval-gated.
- **Interactive provider/model/context control** — provider adds now return
  redacted summaries; hidden `provider_status`, `provider_active`,
  `provider_get`, and secret-preserving `provider_update` support safe
  clients, with `ev.provider.changed` invalidations. Hidden `llm_resolve`
  reports the effective provider/model/context and provenance without
  credentials, resolves stored nicknames for explicit provider pinning,
  and chat results identify the provider that answered. Session calls
  accept and persist a conversation model override (including model-only
  configuration calls with no inference), resolve its context before the
  guard, pin both provider and model across tool rounds, and publish
  `ev.session.status`; conversation headers retain provider/model/context
  and total-token occupancy for resumed context meters.
- **Multi-file Go plugins** — component manifest entries can list additional
  same-package `.go` `sources`; plugin installation validates confined,
  non-symlink paths and the builder compiles the files together. This keeps
  substantial interactive components modular without bypassing the normal
  source-build/install path.
- **grep + write components** — ripgrep-backed code search (`grep`:
  `path:line:match` results with .gitignore/hidden/binary handling,
  globs, context, case folding, exact truncation markers; `files`: sorted
  repo listing) with the pattern passed as argv, so no shell quoting is
  needed, plus an approval-gated atomic whole-file `write` (temp file +
  rename, permission preservation, symlink-following, parent-dir
  creation, content cap under the NATS payload limit). Both ship as
  autostart components with bus-contract tests.
- **fetch component** — bounded HTTP(S) retrieval over the bus with custom
  methods, headers and request bodies; redirects, timeout and response-size
  limits; and oversized post-processing results spilled under `var/fetch`.
  HTML extraction prefers an installed Trafilatura CLI, passing it the
  already-downloaded response with a 30-second bound, then falls back to a
  pure-Nim `htmlparser` walk when Trafilatura is absent, fails, times out or
  returns no content. `NIF_TRAFILATURA` overrides detection or disables it.
- **isolated concurrent tests** — every bus-contract test owns a
  NATS-assigned loopback port and writable temporary `NIF_ROOT`; core tests
  snapshot only their required binaries, agent-built Nim components use a
  local cache, and a cross-process lock (`scripts/with-build-lock.sh`)
  serializes repository build writers while letting test runs overlap. One
  lock is held around a whole build generation (`make build`), `make clean`
  takes it too, the builder writes binaries via temp+rename, core tracks its
  spawned bus by PID file, and `make test` runs the Go unit tests. Separate
  agents can now run component targets alongside each other and a live harness.
- **Session runners — one conversation = one process** — the system
  harness spawns a `var/bin/session <id>` runner per conversation
  (present in the catalog as `session-<id>`, 0 tools), serving
  `svc.session.<id>.call` and emitting `ev.session.*`; runners resume the
  conversation from the store on first use, so they are ephemeral and
  disposable — killing one loses only that conversation's in-flight turn.
  Core tools (spawn/kill/remove/catalog) go back over the bus to
  `svc.core.call`; a new `catalog {op: snapshot}` lets late joiners seed
  their view (reg.publish is fire-once). The tty is no longer a chat REPL —
  turns never nest.
- **tty: admin shell** — the stdin/stdout REPL is now an admin status
  shell (`core/tty.nim`), not a conversation UI: `help`, `status`,
  `catalog`, `tools`, `sessions`, `exit`, with arrow-key history and tab
  completion. The LLM chat lives in the web UI and the `niffler-tui`
  plugin; scripting goes through the `cli` component.
- **observe component** — bounded live inspection of the raw NATS bus:
  subject discovery, token-correct listen probes, request/reply traces,
  recent structured logs, safe capture exports, and server monitoring.
  Arbitrary event publishing and service requests are approval-gated.
- **logfile component + SDK logging** — all SDKs publish thresholded
  `ev.log.<component>` events; logfile persists them as rotating JSONL with
  bounded newest-first search, lossless whole-bus JSON capture, retention,
  and write-health reporting. Raw SDK taps now dispatch exactly once per
  NATS subscription.
- **UI: provider/model controls** — the desktop header now shows the
  active provider, conversation model, and live context occupancy. A
  provider switcher popover (stored providers + environment fallback),
  a searchable model picker backed by `models_list`, a provider
  management drawer (add/edit/remove with credential-safe forms), and
  a context meter (`used / window`, color-graded at 75/90%) compose the
  header. State is owned by `App.svelte` and refreshed by
  `ev.provider.changed`, `ev.models.updated`, and `ev.session.status`.
- **UI: components panel** — the sidebar now lists the live bus
  components and their tools (name, version, pid, registration time,
  language/source where known), fed by `ev.catalog.updated`.
- **UI: tool-run view** — `ToolRun.svelte` replaces the tool-call card:
  a dedicated view per tool call with the run's arguments, result and
  error rendering.
- **UI: app theme** — light/dark theming (`theme.ts`): a `dark` class on
  `<html>` with a localStorage override of the OS default, applied inline
  before first paint (no flash of the wrong theme).
- **UI: chrome** — window menu, About dialog showing the build commit
  hash, and a Linux desktop entry with app icons (launcher + icon files).
- **Approval requests carry the session** — `ev.approval.request` payloads
  now include `sessionId` ("" for direct harness calls), enabling
  per-conversation auto-approve decisions in the UI.
- **plugins component** — the ecosystem front door as a bus service:
  `plugin_search` (GitHub `topic:niffler-component` discovery, no
  registry), `plugin_install`/`plugin_update`/`plugin_remove`,
  `plugin_installed`. Packages are git repos with a `niffler.json`
  manifest; installs always compile from source via the builder
  (the harness already ships the toolchain), then `core.spawn` each
  service component (approval-gated). Components marked
  `"interactive": true` are built into `var/bin` but left for the user to
  start in a terminal. Install records live in the store
  (kind `plugin`) and survive restarts. `file://` repo URLs install
  from local git repos — hermetic installs, mirrors.
- **console component** — passive bus viewer: subscribes to everything
  and renders every envelope readably (calls with tool+args, results,
  errors, events, approvals). Run it in a second terminal to follow the
  harness live; better than `nats sub '>'`.
- **cli component** — drive the harness from a terminal or a script:
  `catalog` / `wait <comp>` / `call <tool> '<json>'` / `install <repo>[@<ref>]`,
  each exiting 0 on success. Its catalog seeds from a new core
  `catalog {op: components}` view, so it works against an
  already-running harness. This is the preferred way to CI a plugin
  repo (gokr/niffler-weather's workflow uses it).
- **Streaming LLM adapter** — `components/llm` (Go): OpenAI-compatible
  chat with live token streaming (`ev.llm.token {sessionId, content,
  reasoning}` deltas, incl. deepseek-reasoner's `reasoning_content`),
  streamed tool-call aggregation, per-call cancellation
  (`llm.cancel.<sessionId>`). Core forwards deltas for the active turn
  as `ev.session.token`; the UI appends them to the live assistant
  bubble; the final assistant event always carries complete content
  (heals any last-frame race). `components/llm-openai` stays as the
  minimal non-streaming example adapter (swap via manifest.yaml).
- **hashline-edit component** — hash-anchored file editing (Nim port of
  pi-hashline-edit-pro): `read` / `replace` / `undo_last_replace` on
  stable 3-char line anchors, so edits land on the lines the model
  actually saw; persistent per-file anchor store; stale-range
  protection.
- **Bus-contract test suite** — `tests/helpers.nim` + one `t_*.nim` per
  non-LLM component (bash, store, builder, console, plugins, skills, fetch,
  models, provider, observe, logfile, hashline-edit, grep, write, core, cli,
  autostart),
  each booting the real binaries over its own throwaway NATS and driving
  them with envelopes (the envelope is the artifact — one harness tests
  Nim and Go components alike). `make test` runs the suite;
  `make test-<comp>` runs one. Network opt-ins:
  `NIF_TEST_INSTALL=1` (real install + tool validation),
  `NIF_TEST_NETWORK=1` (plugin_search).
- **TypeScript/Node.js component SDK** — `sdk/ts` (npm package
  `niffler-sdk`), a 1:1 mirror of the Go SDK: same surface
  (`newComponent`/`tool`/`on`/`emit`/`request`/`run`), async handlers
  serialized through a promise chain (the Nim single-thread model).
  The builder compiles `lang: "ts"` components: generated package.json
  (wires the SDK via a `file:` dependency) + tsconfig, `npm install`,
  `tsc`, and a `#!/usr/bin/env node` wrapper binary under `var/bin`.
  Verified live end-to-end: builder → spawn → call from Node.js.
- **HTTPS in all Nim builds** — `-d:ssl` is now set repo-wide
  (`config.nims`), so every component (and builder-built tool) can use
  std/httpclient against https endpoints. Prerequisite: `libssl-dev`
  (Ubuntu), Xcode CLT (macOS) — added to `make setup`.
- **Approval gate** — tools carrying `x-harness.approval: "always"`
  (`bash`, `builder.build`, `core.spawn`/`kill`/`remove`) require a human
  before executing: a y/N prompt in the terminal harness, or a caller-directed
  web UI approval (`svc.approval.<name>.request`, with
  `ev.approval.request` broadcast fallback and `ev.approval.resolved` cleanup).
  Calls with no human reachable are denied, never silently approved;
  unanswered UI requests time out after 5 minutes. `NIF_AUTO_APPROVE=1`
  bypasses the gate for headless automation.
- **Recover mode** — `./var/bin/niffler --recover` (front door:
  `make recover`): rebuilds the shipped binaries from source (`make build`,
  falling back to `nimble all`), wipes the store's component records so
  spawned components are not restored, and boots normally. Conversations
  and messages survive; only the component shape resets.
- **Context-window guard** — core tracks the model-reported
  `usage.prompt_tokens` vs the window size (persisted with assistant
  messages, restored on resume) and acts trivially: warns once at 75%,
  trims whole turns from the front at 90% (system prompt kept, never
  below 2 turns, note inserted). The store keeps the full history;
  trimming is in-memory per session. `ev.session.context` events
  surface it in the UI.
- **Context window is config, not a database** — `llm` reports the
  window with every chat response: `NIF_OPENAI_CONTEXT` env override, a
  tiny built-in table for the default model family (DeepSeek: 1M), else a
  conservative 128K. The only window that matters is the configured
  model's, and it rides in `context` on each chat response.
- **docs/MANUAL.md** — operating manual: layout of a running system, all
  environment variables and `.env` rules, bus subjects, approvals,
  lifecycle, recovery, store, troubleshooting. Linked from README.
- **Self-knowledge in the system prompt** — the agent is now told its home
  directory (the git repo), where components/SDK/docs/manifest live, that
  `var/` is disposable build output, and that `--recover` rebuilds it.
- **Configurable chat completion timeout** — `NIF_LLM_TIMEOUT_MS` raises
  `llm`'s chat ceiling (default 5 min) for slow reasoning models; a single
  GLM thinking=max completion can legitimately exceed it. Bench harnesses
  inherit it to the private bus.
- **DeepSWE benchmark port, niffler-bench container, interactive launcher
  (bench/)** — `bench/deepswe/` ports Datacurve's deep-swe: 113 original
  long-horizon tasks across TS/Python/Go/Rust/JS, imported with
  `import.mjs`, prepared into task-root layout with `prepare.mjs`, and
  graded by Datacurve's own verifier inside Docker (`verify.mjs`);
  verified end-to-end on `etree-xml-diff-patch` (trivial patch unresolved,
  gold patch resolved). `bench/container/` builds the niffler-bench job
  image + compose (builds Niffler at `NIFFLER_REF` per run) so lanes run
  on a remote host. `bench/launch.mjs` is a guided front-end for `run.mjs`
  (target/harness/model/thinking/benchmark prompts, flag-equivalent,
  `--dry-run`). `bench/README.md` documents all three.

### Changed

- **edit: canonical reads shape** — reads adopt union semantics with no
  exclusivity errors: overlap between explicit windows, line ranges and the
  seen-state is a feature rather than a conflict, the speculative
  read-batching nudge is dropped, and the bench counts canonical-reads
  batches (`088826f`, `2e2d3dc`).

- **read: window batches; frozen-prefix trim** — `read`'s batch mode is now
  `windows` (items `{path, offset?, limit?}`, 1..12), replacing the
  string-only `paths` form (shipped unreleased, no users): per-item ranges
  let the grep-hit → read-each-window loop batch in one call instead of one
  read per turn, and `x-harness.workspace` gained
  `pathObjectArrayFields` so relative paths inside array objects resolve
  against the conversation workspace. The frozen prefix is trimmed before it
  reaches the model (`08bb603`).

- **`make test` split into `test-server` and `test-ui`** — `make test` is the
  full gate and runs both, frontend first so a TypeScript break fails fast;
  `test-server` is the bus-contract suite alone and `test-ui` the frontend
  alone. Server-side work no longer needs the node toolchain, and frontend
  work no longer needs a bus: the frontend lib tests import the TypeScript
  sources directly (node type stripping, no dependencies, no NATS), while
  the typecheck needs `ui/frontend/node_modules` and fails with a hint to
  run `make ui` when it is missing (node 20+ checked the same way
  install-node does). AGENTS.md and docs/MANUAL.md document both targets.

- **Web UI: one registry for slash-command dispatch, help and completion** —
  `slash.ts` declares what exists (names, params, built-in synonyms as
  `aliasOf`, subcommands); `slashDispatch.ts` declares what happens, keyed
  by those names; and `tests/slash.test.mjs` fails when the two sets diverge
  in either direction — the drift that hid `/provider strip` behind a string
  comparison and left the dispatch switch with no test coverage at all.
  `/provider`'s environment/env/strip subcommands are declared, so `/help`
  renders them from the registry and Tab completes them next to
  `provider_list`'s nicknames; `/discover` declares its
  `<component>|tool=NAME` argument shape; `commandUsage()` renders `/help`
  usage lines from the declarations (moved out of Chat.svelte so it is
  testable). The registry no longer imports the transport (`SendFn` is
  injected), so it loads on plain node, and Chat.svelte keeps only an
  adapter from component state to SlashContext.

- **fabric: banned-import lint catches bracket imports, actionable
  compile failures, run-tested examples, LLM reference doc** — the
  token lint missed `import std/[os, strutils, sequtils]` (bench t13:
  the VM compile then failed on stdlib internals, the agent saw
  "closed its output before a complete response" and retried the
  identical guest twice before falling back to bash). Lint now scans
  `import`/`from` lines and matches each module against a banned-module
  set (os, osproc, net, asyncnet, asyncdispatch, nativesockets,
  selectors, posix, httpclient, asyncfile) — bracket lists, aliases and
  from-imports included — skipping lines inside triple-quoted strings
  (bench-selfreview's embedded Python walker tripped the line scan);
  the rejection names the module and the sanctioned pattern
  (`callTool("bash", ...)`). Guest compile failures surface `firstError`
  (the actionable compiler line) plus an explicit hint when std/os is
  the culprit — this enforces the documented contract that guests must
  not touch the filesystem, processes or network directly, instead of
  leaning on a stdlib accident (direct FS access in a guest would
  bypass the per-call approval gate). The five examples
  (fanout, pipeline, retry-loop, hybrid, bench-selfreview) — which had
  never been executed by the test suite — are fixed (missing `std/json`
  imports rendered as misleading type-mismatch errors) and now run in
  `t_fabric` as scripted stub turns with real fixtures asserting their
  finish values. New `components/fabric/docs/REFERENCE.md`: a dense LLM
  reference (verified import preamble, tool args, guest API, result
  flow with artifacts, common-errors table, patterns index); component
  headers and the tool description point at it instead of the human
  research doc. The baseprompt gloss and fabric's description also
  raise the bar for reaching fabric at all — "mechanical fan-out beyond
  one command": a single shell one-liner (bulk rename, a sed across
  files) stays in bash (bench t13 burned ~30k tokens on a fabric
  detour for one `sed` line; with the fixes the rerun solved in 16s
  via direct bash).

- **Session: per-turn round budget default 20 → 50** — `NIF_MAX_TURN_ROUNDS`
  and the subagent `maxRounds` range (`agent_run`/`agent_spawn`) both
  move to 50: the old default clipped long agentic turns (bench lanes
  already ran at 100 for exactly that reason), and the cap exists to
  bound runaway cost, not to shape normal work. `docs/MANUAL.md`
  documents both.

- **edit/read: unchanged full re-reads return a marker, edits guard
  against stale context** — reads and writes track a per-(session, file)
  digest of raw bytes, so an unchanged FULL re-read returns a compact
  `[unchanged] path: N bytes, digest` confirmation instead of re-dumping
  content the conversation already holds. `force=true` (or an
  offset/limit window) opts back out, and sub-512-byte files always
  re-dump (the marker would cost nearly as much as the bytes). `edit`
  now refuses with `E_STALE` when a file's bytes changed since the
  conversation last saw them — `old_string` could otherwise match text
  the model has never seen. Digests are keyed by session, so parallel
  conversations never share state, and cli/scripted calls without a
  session behave exactly as before. File-tool descriptions were slimmed
  to point-of-use semantics (batching and authoring-routing rules live
  in the baseprompt once). Covered end-to-end in `tests/t_edit.nim`.

- **Frozen prompt prefix diet: 2479 → ~1540 tokens (-38%)** —
  `formatToolsForLlm` promotes the tool description to
  `function.description` and strips it from `parameters` (it previously
  serialized twice — 25% of the frozen toolset's wire size), drops the
  per-tool batching suffix (the baseprompt owns that rule), and moves
  `files` out of the frozen set to on-demand like `grep` (the baseprompt
  names survey surfaces by component, so tool names are learned at
  discover-time). Component descriptions for bash/edit/read/read_many
  are deduplicated against the constitution, and the baseprompt is
  tighter throughout (one merged call-discipline sentence, a
  discovery-forward ladder naming components, a compact workspace block
  carrying the reach-outside rule). Measured on a live harness: frozen
  prefix 9424 → 5854 chars. As with earlier prompt passes, changes
  affect only new conversations' frozen prefixes.

- **Prompt economy pass, driven by the bench prefix comparison** —
  measured against pi's mid-tier prefix, niffler spent ~900 extra tokens
  per request on tool schemas, so the system prompt dropped from 464 to
  304 words (same rules, tightened wording; the systemprompt-provenance
  note moved to a component doc comment and the contradicting `Run pwd`
  line was dropped), the `discover` description from 309 to 208 chars,
  and the `bash` description from 343 to 62 chars — the exit-124/130/126
  explanations now live in the result text where they fire (including
  the 126 interpreter hint) and spill paging is self-describing at
  spill time. Baseprompt guidance now prefers one full write when
  authoring, one `read_many` when the files are known, and one suite
  run per change set, explains fresh-shell cwd semantics and ranged
  reads, allows practical dependency installation, and asks for
  completion checks over requested behaviors, boundaries, failure paths
  and compatibility with verification gaps disclosed. Changes affect
  new conversations' frozen prefixes only.

- **The expert follows several sessions concurrently** — component state
  moved from one global observation frame to a per-session table keyed by
  session id (frame, knowledge prefix, judgment budget, model/provider
  overrides, per-follow metrics), so two followed sessions no longer
  overwrite each other's target and `expert_status` answers per-session.
  `expert_follow {session_id, model?, provider?}` adds a follow,
  `expert_unfollow`/`expert_status` take an optional `session_id`
  (aggregate without), and `expert_reload` rebuilds every followed
  session's prefix. The judge lane stays global by design: one judgment in
  flight, shared cooldown, per-session latest-state coalescing; stale
  outcomes are dropped, never delivered.

- **Bus max payload raised to 8MiB** — `llm` `chat` requests carry the whole
  conversation, and the official 1MiB NATS `max_payload` capped usable
  context at ~250k tokens (surfacing as `Maximum Payload Exceeded` around
  206k visible tokens). The bundled `components/nats` build gains a
  `--max_payload` flag (a Niffler extension — upstream accepts it only via
  config file) and core spawns it with 8MiB (test buses likewise); a PATH
  `nats-server` keeps the 1MiB default. A publish over the cap now reports
  the size against the bus's `max_payload`.

- **`cli catalog` prints the serving harness** — a `# harness: <root> @
  <gitHash>` line above the component list. The cli has no attach-time
  identity check (it trusts the discovery file by design), so the catalog's
  root + gitHash makes a wrong-bus mixup visible instead of silent; older
  cores answer without the fields and the line is simply omitted.

- **The git clone is the instance identity — bus attach rules follow it**
  (`NIF_NATS_URL` in the process env stays attach-only for tests/bench; a
  URL from the clone's `.env` — or the well-known 4222 default — is the
  clone's home bus: claimed when free, attached to only when the answering
  core serves this root, and yielded loudly (isolated random bus) to a
  foreign core or a bare nats-server; a recorded leftover (`var/nats-pid`)
  is reclaimed). `NIF_NATS_SPAWN=1` now means "never 4222": always an
  isolated core-owned random-port bus. The catalog (list/components/
  snapshot) carries root + gitHash, core prints both at startup,
  `ensureHarness` (Nim and Go) only attaches to a core serving its own
  root, and clients resolve `var/nats-url` from their binary's clone rather
  than the cwd. Nothing survives its harness either way: PR_SET_PDEATHSIG
  in both SDKs and the nats-server component, and the supervisor wraps
  every child with `setpriv --pdeathsig TERM`. The 4222 yield warning now
  names an unidentified (older?) harness when no owner record is present.

- **Core routes calls only to accepted service instances** — components no
  longer share a public NATS queue group per tool: core keeps an
  accepted-PID → private call subject route table and round-robins
  replicas over it (the `replicas` manifest option now spawns service
  replicas behind that router, not queue-group members), so a rejected or
  departed process can never receive a call. While a session waits on a
  service reply, core forwards other service requests on a 1 ms poll
  instead of 100 ms, so dependent calls from the awaited session stay
  responsive.

- **`make setup` dependency installation rebuilt** — new
  `install-native-deps` (build tools, clang/libclang, NATS C + LZ4, PCRE;
  Homebrew vs apt per platform) and `install-nim-deps` (`nimble install
  --depsOnly`) targets, with setup running the install targets serially so
  package-manager writes and Nimble builds never race under `make -j`.
  Nim installs via choosenim pinned to 2.2.10, Node must be 20+ for the
  UI toolchain (snap channel 22 on Linux, explicit error otherwise), and
  macOS uses Xcode's own libclang instead of installing a redundant LLVM.
  `make doctor` checks clang, `opir`, NATS C/LZ4/PCRE and the Nimble
  packages it can now actually verify.

- **Bash discipline in the constitution** — two explicit rules after the
  SWE-bench tool-use audit (~15% of bash calls were redundant navigation:
  `cd` into the repo the tool already runs in, `pwd` re-verification,
  phantom `cd /workspace`) and heavy `cat`/`sed -n` viewing: the bash
  tool's cwd IS the current workspace (no cd/pwd), and file
  viewing/searching goes through read/read_many/files/grep, never bash.

- **First-request prefix diet** — the first assistant prompt drops to a
  path-free baseprompt and an 8-tool direct set (read-only tools stay
  discoverable); bench-validated on both lanes with zero task losses.

- **Two-part tool results** — text for the LLM, structure for the bus.
  Text-oriented tools (bash, git_*, grep, files, edit, write,
  undo_last_edit, read_many) return a JSON object whose string `text`
  field is the LLM-facing rendering — session runners put `text`
  verbatim into the tool message, so transcripts stay lean (`(exit N)`
  status line + output; `### path` blocks for read_many) — while every
  other field (`exit_code`, `cancelled`, `spill`, `edits_applied`,
  `items`, ...) stays machine-readable for fabric programs, tests, UIs
  and plugins; string-parse coupling to prose is gone. Convention
  documented in docs/WIRE.md ("Tool results"); UI slash rendering shows
  `text` first. Bench full17-flat2: −10% tokens deepseek, −34% glm vs
  5aa8c97.

- **Prompt diet** — lean baseprompt + tool descriptions, pure JSON Schema
  to the LLM: the baseprompt shrinks 1320 → ~460 tokens (the
  component-authoring tutorial moves to `builder.info`'s result, where a
  self-extension task discovers it; the ladder/ecosystem guidance
  compresses to one-liners), descriptions are trimmed across the 13
  direct tools (bash 206→90, edit 199→75, write 159→70, ...), and
  `formatToolsForLlm` strips `x-harness.*` from the parameters object —
  the LLM gets a pure JSON Schema; the catalog keeps the full schema for
  gates and validation. Bench-verified: firstPrompt 5154→3543 tokens,
  cache reads −35% (GLM 6/6 pass).

- **Batched tool calls invited** — the baseprompt tells models to batch
  independent calls (read-only calls always batch safely), `llm` sends
  `parallel_tool_calls: true` explicitly on both streaming and one-shot
  paths so gateway defaults don't vary, and read-effect tool descriptions
  get a batch hint. Measured on both bench lanes the invitation is
  harmless (calls per round stayed ~1); it stays as the prompt-side
  counterpart of the host-backed `batch` tool.

- **Typed store client in the SDK** — `sdk/niffler` gains a typed store
  client and config helpers (mirrored in the Go SDK); agent, fabric,
  plugins, logfile and observe drop their local store/config boilerplate
  and every core call site moves onto typed get/putRev/list/del with
  preserved conflict/not-found semantics. Two deliberate behavior fixes
  rode along: session resume lists with the store's full 1000-record cap
  (was silently truncating at 100) and `dispatchSubjectCall` raises on
  timeout. Plus the store v2 (rev 2) plan as a forward-looking doc.

- **`expert` judgment economics tuned from bench evidence** — the initial
  pass raised `EvalCooldownMs` 2000 → 8000 and pinned policy to harness usage,
  but the six-task matrix still spent 32–40 judgments per model lane and
  emitted 14 mostly generic "read/run tests" steers. The scheduler now waits
  for an actual tool-call start (completion enriches the same evidence; this
  preserves time to advise while the tool runs) or ≥80% context pressure,
  caps each turn at two judgments, and stops after accepted advice; validation requires
  a non-empty live `tools` array whose exact names appear in backticks in the
  message. Task-strategy examples are explicitly always-silent.
  `expert_follow` also gained a `provider` override (`NIF_LLM_PROVIDERS`
  nickname or stored provider) so judgments can run on a cheap flash model
  off the worker's bill; `expert_status` reports it. A focused DeepSeek
  confirmation run (report `expert-grounded-bfbb81b`) then verified the
  retune on t01/t04/t06: 3/3 pass in one round with exactly two judgments
  per task and 6/6 silence, zero steers — direct expert usage fell from
  75,081 tokens (17 judgments on the same tasks in the earlier matrix) to
  17,657, a 76.5% reduction, while preserving the correct silence
  behavior.

- **`tool` macro accepts an x-harness argument** — `comp.tool(%*{"approval":
  "always", "timeoutMs": 60000}): proc ...` replaces the ~45
  `comp.tools[^1].schema["x-harness"] = ...` post-registration pokes; the
  low-level `comp.tool(name, schema, handler, xharness)` form gained the same
  optional parameter.
- **`sdk/procutil.nim`** — one implementation of the process-with-timeout
  runner (`runCmd`, `runArgv`) with the temp-file capture that avoids osproc
  pipe deadlocks and the peekExitCode poll-kill (osproc's `waitForExit(timeout)`
  SIGKILLs and returns 137 itself), plus output capping (`capBytes`,
  `capLines`, `tailBytes` with UTF-8 boundary snapping). bash, grep, git,
  builder, plugins and skills now share it; skills' local `tail` copy had
  silently lost the UTF-8 snap.
- **edit absorbs read + write; hashline-edit moved to a plugin** — the
  whole file surface lives in one component; the write component is gone
  (t_edit covers the merged tools) and hashline anchors ship as the
  niffler-hashline plugin (install via plugins; `replace`/
  `undo_last_replace` stay onDemand for large block moves).
- **System prompt leads with the capability ladder** — an explicit
  discover+invoke → plugin install → skills → bash ordering, so models
  stop hand-rolling curl for missing capabilities and reach for the
  ecosystem first.
- **Bus discovery prefers the canonical port** — when core spawns its own
  `nats-server` it now tries `127.0.0.1:4222` first (the port local clients
  default to) and falls back to a random loopback port only when 4222 is
  taken — a failed bind makes nats-server exit immediately, which retries
  with `-p -1`. `cli`/`console` resolve the bus as `NIF_NATS_URL` →
  `var/nats-url` → 4222, with a clear connect error instead of a silent hang.
- **Session turns run in per-session runner processes** — the session
  service moved out of the system process into `var/bin/session <id>`
  (see Added); the system harness only ensures a runner per conversation
  and forwards `session` tool calls to `svc.session.<id>.call` (clients
  keep calling `svc.core.call`).
- **Core entry point renamed** — `core/core.nim` → `core/niffler.nim`
  (matches the binary name).
- **All environment variables now carry the `NIF_` prefix**:
  `NATS_URL` → `NIF_NATS_URL`, `OPENAI_API_KEY` → `NIF_OPENAI_API_KEY`,
  `OPENAI_BASE_URL` → `NIF_OPENAI_BASE_URL`, `OPENAI_MODEL` →
  `NIF_OPENAI_MODEL`. (`NIF_ROOT` and `NIF_AUTO_APPROVE` already did.)
  Update `.env`, shell env and any scripts accordingly.
- **Restart policy is honored** — `manifest.yaml`'s `restart:` key and the
  store's `policy` field now actually control the supervisor
  (`never` vs `on-failure`); unknown values fall back to `on-failure`.
- **UI shows build commit** — the SPA embeds the git commit hash it was
  built from (`__BUILD_COMMIT__`, injected by `vite.config.js`).
- **UI assistant bubbles** — one live bubble per turn, updated in place
  as assistant events arrive; live token deltas stream into it.

### Fixed

- **core: `__session` is injected on the parallel wave path** — parallel-safe
  tools (`read` is `parallel: true`) go through `dispatchToolCalls`, which
  resolved the workspace but never injected the live session id the way
  `dispatchToolCall` does for `x-harness.sessionId` tools. Read's seen-state
  was therefore inert in real turns: no `[unchanged]` stubs, no `E_STALE`
  correction, no batching hint (the direct SWE run showed 0 stubs and 0
  hints across 96 reads). The wave path now injects it exactly like the
  serial one (`1e86d9c`).

- **edit: a read that observes different bytes persists the digest
  correction** — re-reads previously updated only in-memory seen-state, so
  a stale persisted digest survived restarts and other processes and
  refused edits that re-reads could not clear (4 `E_STALE` errors on one
  bench cell, 0 after the fix). The bench niffler adapter also boots a
  private `XDG_CONFIG_HOME` under the harness root (`var/edit-config`,
  wiped per boot) so undo/seen state never leaks across runs that reuse
  session ids against re-prepared repos — the root cause of that wedge.
  Regression checks in `tests/t_edit.nim`.

- **plugins: untracked `go.work` so a manual `make` in a clone builds** —
  Go plugin clones carry the sibling-checkout SDK replace
  (`niffler.dev/sdk => ../niffler/sdk/go`), so a bare `make` in
  `var/plugins/<pkg>@<ref>/` failed. Install/update now write an untracked
  `go.work` redirecting the replace to this harness's `sdk/go` — `go.mod`
  stays pristine so the next `git pull --ff-only` in `plugin_update` still
  works; repos with their own committed `go.work` are left alone, and only
  the modules the manifest actually builds enter the use list.
  `plugin_update` also skips the GitHub release lookup for `file://` repos
  (offline-safe, no 30s API hang). `t_plugins` covers the no-releases branch
  path end to end: install at main, push a commit, update pulls in place and
  rebuilds, a second update is a no-op, and a manual `make` in the clone
  builds.

- **Bench: t30 verifier pinned to the base module set; private nats stderr
  logged** — the t30 verifier discovered modules from the mutable directory
  and read each module's profile/width from its own (editable) header, so
  deleting a module, adding one, or rewriting a header could shrink the
  checked surface — or let an empty directory pass vacuously. All 24
  filenames and their base profile/width values are now pinned; headers must
  still declare those values, so the directive is part of the contract
  rather than the agent's input (deleting a module and flipping a header
  both fail; pristine fails, the reference solution passes). And when a
  per-combo nats-server dies mid-run everything cascades
  (connection-closed publishes, PDEATHSIG teardown) with the cause pure
  guesswork — its stderr is now persisted to `<runRoot>/nats.log` with an
  exit line carrying code/signal.

- **discover: word-AND matching, compact empty-query directory** — query
  matching required the whole query as a verbatim substring, so a
  keyword phrase like "mechanical fan-out" (bench t13) matched nothing,
  and the fallback `discover {query: ""}` serialized the entire bus
  directory with 200-char teasers — 19KB into the conversation, twice.
  Matching now splits on whitespace and requires every word to appear
  in the component name or tool name/description (single-word behavior
  unchanged), and an empty query returns tool names only (19KB → 3.4KB
  measured); `component` and `tools` calls still return full
  hints/schemas. discover's description states the semantics, and the
  baseprompt Files paragraph restores the compact survey hint (bash
  cat/ls usage had risen 31% → 44% after it was dropped).

- **plugins: `plugin_update` pulls branch-tracked packages in place** —
  a package with no GitHub releases (tracking a branch like main)
  errored on `plugin_update`, forcing a manual `plugin_remove` +
  `plugin_install` round-trip to pick up new commits. `plugin_update`
  now falls back to an in-place `git pull --ff-only` of the existing
  clone, rebuilding components only when the pull actually moved HEAD
  (a no-op pull is reported without touching any component); tag-pinned
  packages keep the existing remove/reinstall behavior.

- **macOS builds: Linux-only Pdeathsig identifiers behind build tags** —
  `unix.Prctl`/`unix.PR_SET_PDEATHSIG` (sdk/go, components/nats) and
  `syscall.SysProcAttr.Pdeathsig` (mcp-bridge) were guarded only by a
  runtime GOOS check, which cannot stop Go from compiling those
  Linux-only identifiers for other targets — breaking every darwin
  build (make failed on the first Go component, since every Go
  component imports the SDK). Each is split into a `//go:build linux`
  file with the real implementation and a `//go:build !linux`
  no-op/degraded counterpart, mirroring the Nim SDK's existing
  `when defined(linux)` guard; Linux behavior is unchanged. The
  nats-server Makefile rule wildcards its `.go` files so the new
  build-tagged files are tracked as build inputs.

- **llm: syn-large context window; bench LLM timeout above the thinking
  ceiling** — `syn:large:text` resolved to the 128k conservative
  fallback (the models.dev catalog has no Synthetic entry, so the
  lookup falls through) while the model serves 524288 — the
  full27-syn-large runs executed with context 128000; `knownContext`
  now carries `syn:large:text` and `zai-org/glm-5.3-flash` at 524288.
  The niffler bench adapter now sets `NIF_LLM_TIMEOUT_MS` from the turn
  budget + 120s margin: at the 300s default a 19m41s high-effort
  thinking call died at the timeout and the bench retry re-did the
  entire turn (274s of redone work, +900s wall).

- **mcp-bridge boot crash-loop and eternal contract drift** — two field
  failures fed each other. The manifest listed `mcp-bridge` with an
  invented `autostart: false` key core silently ignores: core spawns
  every listed entry at boot, and a bare bridge (no `--server`) fails
  `validateName` and crash-loops under `restart: on-failure` (4344
  exit-2 deaths in ~70 minutes on one harness); the entry is gone — the
  Makefile builds the binary and the manager spawns bridges per server.
  Meanwhile `acceptContract` compared the stored contract against a
  fresh listing byte-for-byte: stored records omit empty tool/prompt
  lists (`omitempty` → nil) while `listContract` returns non-nil empty
  slices, so every server without prompts "drifted" on every boot,
  fail-closing the bridge into retiring forever. Both sides are now
  normalized; real drift still persists and restarts exactly as before.

- **Resume could clobber a transcript** — a failed store `list` during
  session resume was swallowed and read as an EMPTY conversation, so the
  next persist restarted ids at `000001` and overwrote the transcript
  (observed once as a whole conversation destroyed after a store reply
  outgrew the bus max payload and the list reply never arrived). The
  failure now propagates, and `seqNo` continues after the highest stored
  id (error-role records own ids the loaded list excludes).

- **Silent `(exit 2)` on heredoc commands** — the bash tool's subshell wrap
  `( cmd ) > capture 2>&1` glued the redirection onto a command-final
  heredoc delimiter when the command lacked a trailing newline: the heredoc
  swallowed the redirection, bash exited 2 before any output could be
  captured, and the model saw a bare exit code with zero explanation (then
  retried the identical broken command — observed five times in bench
  transcripts). The wrapper now puts the closing paren on its own line for
  heredoc commands, and a missing capture file yields an explicit
  "failed to parse or start" note instead of silence.
- **`discover` with `tools` but no `component` now searches every
  component** instead of erroring — callers know the tool name, not its
  owner; results carry the owning `component` per entry plus a `notFound`
  list. The fabric errors now teach the expected shape ("needs
  arguments.code or arguments.name") and "closed its output" points at
  guest crash/compile failures and the diagnostics field. `read_many`
  raised to 12 files with the actual count in the rejection.
- **Bench metadata: expert cells recorded `thinking: null`** —
  `thinkingFor("niffler-expert")` had no profile key (the sessions ran at
  the correct profile via the niffler adapter; only the recorded metadata
  was null). Profile lookup now falls back to the base harness, and the
  bench adapter retries the cli spawn once on transient ENOENT (a
  concurrent rebuild unlinks binaries mid-run).

- **Bench orchestration: scoped key checks, round-budget guard, run.json
  lane merge** — `resolveKeys` demanded `LLMGATEWAY_API_KEY` even for
  deepseek-only runs (now optional unless a selected model needs it, and
  the check is scoped to the run's models); the round loop could burn the
  whole task budget on adapter-internal retries and still re-enter the
  provider (a task-budget-reached round is surfaced budget-only, diff
  still verified); and relaunching a lane into an existing run id
  overwrote `run.json` metadata (now merged: combo union, earliest
  `startedAt`). `bench/config.json` gains medium/high thinking profiles.

- **Registration success is reported only from core's accepted catalog** —
  `cli`'s `wait` and `install` (and `plugin_install`'s post-spawn checks)
  used to treat raw `reg.*` announcements as proof that a component came
  up, so a rejected announcement or an existing same-name component could
  report success. Verification now polls the authoritative
  `catalog {op: components}` snapshot, a failed read clears both indexes
  instead of leaving stale entries available as proof, and confirmation is
  limited to the authoritative name lookup. `console`'s hand-rolled
  registration also published an invalid envelope shape and now speaks the
  real one.

- **cli no longer leaks an orphan catalog request** — when NATS's
  `NextMsg` timeout fired a hair early, `waitForRegistration` could run
  one more loop iteration with a ~1 ms bound and publish a second catalog
  request it never waited for; the next caller's request/reply pairing
  latched onto the fossil and timed out. Each request is now bounded by
  the remaining wait (t_cli_catalog went from 5/6 parallel failures to
  10/10 passes).

- **Per-entrypoint nim caches** — Nim's default cache collided on every
  `main.nim`, and scoping one cache per checkout still broke `make -j`,
  which compiles several entrypoints concurrently ("hidden symbol ...
  isn't defined"). The cache is now keyed by the project path relative to
  `config.nims` under `var/nimcache/`, so parallel builds cannot overwrite
  each other's objects while repeat builds stay incremental.

- **The runtime builder finds the SDK toolchain on macOS** — the builder
  invokes Nim outside the Makefile environment, so Futhark's libclang had
  no SDK headers; `config.nims` now supplies `SDKROOT` (and the Homebrew
  include/lib paths) for direct Nim builds, including agent-built
  components. PCRE is linked via the dev package when present instead of
  dlopen by bare filename, so machines with only `libpcre.so.3` build
  again.

- **Test helpers: `startComponent(logFile=...)` passes args through** —
  the logFile branch exec'd only the binary, dropping arguments (the cli
  printed usage and quit 2); args are now appended to the exec'd command.

- **Round-budget exhaustion ends the turn loudly** — a turn hitting
  `NIF_MAX_TURN_ROUNDS` used to fall off the round loop with no done
  event, no persisted message and an empty reply: from the outside
  indistinguishable from a hang (the "runner wedges" during the fabric
  authoring session). It now mirrors the token/call budget endings:
  turnError set, error item persisted (the model sees the cutoff on
  resume), done event emitted.

- **CLOEXEC sweep before every spawn** — the supervisor's /bin/sh spawn
  pipes were never close-on-exec, so every child inherited all earlier
  children's parent-side pipe ends (fabric sat at 67 stale fds; children
  even carried fds from the launching terminal). `cloexecInheritedFds()`
  runs in supervisor startChild, fabric's runExecutor and procutil
  runCmd — fabric 72→7 fds, flat across runs; the executor sandbox is
  now hermetic (RLIMIT_NOFILE=64 no longer tripped on inherited pipes).

- **Parallel waves resolve paths against the conversation workspace** —
  the `x-harness.parallel` fan-out skipped applyWorkspace, so parallel
  safe tools (read, read_many, files, grep, git_*) resolved relative
  paths against the harness root instead of the session workspace (bench
  transcripts caught DS t06-stackvm reading the 29KB Niffler README
  instead of the task repo — ~15k wasted tokens).

- **supervisor: a retired session runner could brick its conversation** —
  the rpNever retirement reap deleted `children[i]` instead of the
  recorded index, leaving a stale process-nil entry that `ensureRunner`
  read as "spawning" forever; the next turn then failed with
  "session runner for <id> did not come up", while unrelated supervised
  children (store, bash) silently dropped out of the supervisor. The reap
  now removes the retired child's own entry, and the runner idle clock
  stamps at turn end so a long turn is not counted as idle.

- **llm: Anthropic cache reads surfaced in the usage breakdown** — the
  Anthropic adapter normalized `cache_read_input_tokens` into
  `prompt_tokens` but never set the OpenAI-style
  `usage.prompt_tokens_details.cached_tokens`, so Claude sessions
  carried no cached-input breakdown downstream (conversation status
  events, expert token accounting, bench, clients). Reads now map to
  `cached_tokens`; cache-creation input is excluded (a write, not a
  hit).

- **persistMsg conflict resolution preserves the stored copy** — the typed
  `storePutRev` helper persisted the caller's raw value, so a
  rev-conflict retry dropped `conversationId`/`createdAt`/`telemetry`;
  it now persists the stored copy with the updated fields merged.

- **Benchmark token accounting and Pi/GLM wiring** — Niffler now reads
  OpenAI-compatible `prompt_tokens_details.cached_tokens` and normalizes
  counters to the same disjoint shape as Pi/OpenCode (`total = uncached input
  + cache read/write + output`) instead of hiding cache hits or double-counting
  them; reports show total tokens explicitly. Pi's GLM-5.3-Flash lane now sets
  `thinking: low` because the gateway rejects Pi's default `off`; the invalid
  six-task lane was rerun and replaced with a documented 6/6 correction.

- **systemprompt: context files deduped by file identity, not path** — a
  symlink farm (the bench harness re-exposes the repo root inside its runtime
  dir) made the same AGENTS.md reachable twice in one ancestor walk, so every
  bench conversation carried its standing instructions twice. Dedup via
  `getFileInfo` id; identical content from different paths now counts once.

- **Codex reasoning summaries no longer run together** — the
  Responses API streams reasoning summaries as one delta per step
  title with no separator, so consecutive headings glued into one
  run-on blob in the transcript; llm tracks the summary index and
  inserts newlines between items (fallback break for backends that
  keep the index constant).

- **Tool-call reasoning survives the round trip** — core persisted the
  provider-neutral `reasoning` field, but the OpenAI wire expects
  `reasoning_content`, so thinking models (deepseek-reasoner) 400'd the
  next request ("The `reasoning_content` in the thinking mode must be
  passed back"). The llm adapter now maps stored `reasoning` back to
  `reasoning_content` on replay, and a tool-calling round is persisted
  as one assistant message (content + reasoning + tool_calls) *before*
  its tool results, instead of a contentless call entry persisted after
  them.
- **Long answers are no longer cut off by the provider's server-side
  cap** — neither adapter set a max-token budget, so the provider's
  default cap (often 4K–16K) stopped long answers mid-stream with
  `finish_reason=length` and the turn ended, making the TUI appear to
  stop until nudged. llm now resolves the model's `limit.output` from
  the models catalog (generous 32K fallback) and sends it as
  `max_completion_tokens` on every call (surfaced via `llm_resolve`);
  llm-openai sends `max_tokens=32768`.
- **Vendor-prefixed model ids no longer break gateways** — gateways
  like devpass route on the canonical id and reject ids like
  `alibaba/glm-5.2`; providers gain a `stripPrefix` option (set in
  `provider_add`/`provider_update`) that sends the bare model id.
- **Truncated tool-call arguments repaired on replay** — a session
  poisoned by a truncated stream 400-bricked every later turn on strict
  backends; core neutralizes garbled assistant tool_calls in the
  persisted history and the llm adapter completes/repairs arguments
  before sending.
- **Console survives bus loss** — `natsSubscription_NextMsg` fails
  instantly once the connection is closed (nats.c abandons its
  reconnect budget after ~2min of unreachable server), and the follow
  loop treated every error as continue — a console left open across a
  harness restart spun at 100% CPU. Idle timeouts are the normal path;
  any other error closes and retries every 2s, re-reading bus discovery
  so the console follows a harness restarting on a new port.
- **Session status keeps its own fields** — `resolveTurnConfig`'s return
  was assigned over the status literal, dropping sessionId,
  thinkingEffort and the token counters from the reply and
  `ev.session.status` (the ctrl+g effort selector never saw its
  selection echoed); invoke's unknown/hidden error message stays
  identical and name-free (existence-oracle leak).
- **Client flag survives catalog reseeding** — a fresh core's snapshot
  reseed lost `reg.client`, so child session runners computed zero
  interactive clients and their fallback approval routing denied every
  request; the snapshot op carries `reg.client` through.
- **Clashing tool registrations refused entirely** — a reg.publish whose
  tools collide with another component's used to have the colliding tool
  silently dropped, leaving a component that shows installed but does
  nothing; the whole registration is now refused. `invoke` also accepts
  `component.tool` spellings (the namespace stays flat).
- **zai/glm 'reasoning' stream field captured** — go-openai only parses
  `reasoning_content`, so every thinking delta from glm-family gateways
  streaming `reasoning` was silently dropped: no reasoning reached
  `ev.session.token` and ctrl+t had nothing to toggle. The stream loop
  reads both field names (regression-tested via a fake SSE server).
- **UTF-8-safe truncation + rune-aware tty backspace** — byte-window
  truncation now snaps to UTF-8 boundaries so CJK runes are never split
  into invalid UTF-8 (which would poison JSON envelopes downstream), and
  the tty admin shell's backspace deletes a whole character.
- **Supervisor surfaces child death cause; no silent backoff drop** —
  child stdout/stderr go to `var/logs/<name>.log` (an unread pipe
  swallowed crash messages) and pump() reports exit code + log tail when
  a child dies; a child dying twice in a row was nil'ed during its
  backoff window and never restarted again. `make down` stops stray
  harnesses, components and nats-server.
- **nimble task parser fixes** — backticks/hyphens in task names and
  descriptions broke `nimble install -d` for every plugin CI that
  bootstraps Niffler's dependencies (natswrapper/bitbarrel were never
  installed).
- **plugin_search relaxes zero-hit queries** — GitHub repo search ANDs
  space-separated words, so natural-language queries returned zero hits
  even when a matching package existed; the search now retries by
  dropping the last word, then sweeps single words, reporting every
  attempt and the winning query.
- **Complete Makefile component build** — `make build` now includes the shipped
  `skills` and `fetch` binaries, matching `niffler.nimble`, the manifest, and
  their bus-contract test targets.
- **Approval prompts go to the driving UI** — when an interactive client
  (web UI) is attached, approval requests route to its dialog even if
  core's own stdin happens to be a tty (core spawned from a terminal while
  the user interacts through the UI). The terminal y/N prompt is used only
  when core is on a terminal AND no UI is attached.
- **Core↔component re-entry deadlock** — a component calling back into
  core during a session turn (`plugin_install` → `core.spawn`) used to
  deadlock: core waited for the install's reply while the install waited
  for core's spawn answer. Dispatch now sends tool calls as poll-loop
  requests on a private inbox and serves `svc.core.call` (and the live
  token stream) in the idle slots; concurrent session requests are
  stashed and drained when the turn ends.
- **Timeout contract (`exit_code: 124`)** — Nim's
  `waitForExit(timeoutMs)` SIGKILLs the child itself on timeout and
  returns 137, never -1, so the bash/builder/plugins timeout branches
  never fired (bash reported 137 with no marker). Components now poll
  `peekExitCode` and own the kill; the documented 124 + `[timed out]`
  marker actually holds.
- **plugins stale-HTTP hang** — a single `HttpClient` reused across
  GitHub API calls could hang forever on a connection the server had
  closed (e.g. after a 404). One fresh client per call.
- **cli missed registrations** — the cli's catalog only saw
  `reg.publish` after connect; it now seeds from core's
  `catalog {op: components}` at startup and re-syncs on every wait miss.
- **UI duplicate reply bubbles** — one assistant event per LLM round
  pushed a new bubble once the pending one was resolved; the turn's
  assistant bubble is now tracked by index and updated in place.
- **Reserved component name `core`** — the catalog now rejects any
  `reg.publish`/`reg.depart` naming `"core"`. Previously a bus citizen
  could spoof core's registration (or delete core's seeded catalog entry
  with a `reg.depart`), hiding or replacing the control plane's tools.

## [0.1.0] — 2026-08-18

First cut of the minimal, self-extending agent harness: core speaks exactly
one protocol (JSON envelopes over NATS); everything else is a separate
process component.

### Added

- **Wire spec** (`docs/WIRE.md`) and envelope codec (`sdk/envelope.nim`,
  pure `std/json`) — versioned, boring, portable.
- **Nim SDK** (`sdk/niffler`) and **Go SDK** (`sdk/go`) — mirror 1:1;
  typed tool definitions with doc-comment schemas (Nim macro), request /
  emit / on, drain-on-signal, no threads (Nim) / mutex-serialized (Go).
- **Core** — bus bootstrap (reuse/spawn nats-server, `var/nats-url`
  discovery), supervisor (spawn, crash detection, backoff restarts, drain
  ordering, SIGTERM→SIGKILL escalation), catalog (registration, global
  tool-name uniqueness, hidden-tool filtering, schema normalization),
  dispatch (per-tool timeouts from `x-harness.timeoutMs`), conversation
  loop with the LLM toolset rebuilt from the live catalog per request.
- **Components** — `bash` (exec), `builder` (compiles agent-written Nim/Go
  sources), `store` (document store over the bus: put/get/list/del,
  rev-based optimistic concurrency, embedded BitBarrel), `llm-openai`
  (OpenAI-compatible chat adapter, `deepseek-chat` by default,
  DeepSeek-friendly flat tool_calls).
- **Self-extension end-to-end** — write → `builder.build` → `core.spawn`
  → tool appears in the LLM's toolset; `core.kill` (temporary) and
  `core.remove` (permanent) lifecycle.
- **Persistence of shape** — spawned components recorded in the store and
  restored on boot; conversations and messages persisted; `store` is
  single-writer on `var/barrel-db`.
- **Session service** — `svc.core.call` `session` turns + `ev.session.*`
  events; service mode (no tty) for UIs.
- **Wails v2 + Svelte 5 desktop UI** — a NATS client, not a Wails client:
  sessions from the store (create/delete/rename/auto-title), live chat
  with tool-call cards and markdown, conversation resume, model / token /
  context metadata, connection banner.
- **Makefile front door** — incremental builds per binary, `up`/`down`/
  `status`/`run`/`test`/`dev`/`clean`, `setup`/`doctor` per platform.
- **Smoke test** (`tests/smoke.nim`) — the one end-to-end test: spawns its
  own bus, exercises bash + store over the wire.
- **Docs** — MANUAL (operating guide), ARCHITECTURE (why core is core),
  WIRE (protocol), AGENTS (working guidelines), README.
