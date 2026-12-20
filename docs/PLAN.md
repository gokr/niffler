# Plan — next work and feature status

This is the active plan, not an inventory of every idea. Shipped behavior lives
in [MANUAL.md](MANUAL.md), protocol in [WIRE.md](WIRE.md), and unscheduled ideas
in the [research backlog](research/BACKLOG.md). Design notes are history unless
explicitly identified as the current target below.

## Configuration framework

`feat/settings` merged to `main` on 2026-10-22. Shipped: component-owned,
schema-described settings; the `config_list`/`config_get`/`config_patch`/
`config_reset` peer with `humanOnly` and per-property application timing; and
instance-scoped storage on SQLite and TiDB. Fleet instance records have a
store-backed registry, but importing existing records and migrating lifecycle
callers remain open. Track the remaining slices in
[CONFIG-TODO.md](research/CONFIG-TODO.md); [CONFIG.md](research/CONFIG.md)
records the design. Shared-scope settings remain a proposal, not shipped
behavior.

## Baseline

Reconciled against the `fix-prs` tree at `5d56d0d` (2026-11-17, after
`v0.5.0`) — **which is not `main`**. `main` is `a019a7a`, and it lacks two
verified commits this tree carries: `b360171` (workspace-loss recovery) and
`5d56d0d` (memory's config-owner wiring), while carrying 12 commits this tree
lacks. Everything below is therefore accurate for the `fix-prs` tree and must be
re-read after those two land (or are dropped): the memory items marked
"implemented" depend on `5d56d0d`, and the workspace-recovery item depends on
`b360171`. This is source and recorded-test status, not a fresh runtime
certification or evidence that a remote worker has been updated. Active worktree
branches are independent and are not counted as merged until they land on main.

## Current priorities

Installer follow-up: `make doctor-build` checks prerequisites and
`make doctor-runtime` reports missing shipped, plugin and spawn executables
without starting a harness. Build staging and focused-test rule consolidation
remain open; see [INSTALL-SIMPLIFICATION.md](INSTALL-SIMPLIFICATION.md).

1. **Finalize Fleet in its own worktree:** verify the current worker and client
   versions, then, with operator authorization, exercise a real delegated goal,
   paged report, continuation and live remote cancellation. Fix the actual
   blockers found and prioritize actionable blocked/approval notices. See
   [Fleet simplification](FLEET-SIMPLIFICATION.md) and Pillar 1 below.
2. **Validate memory in real use — the slice is merged.** The semantic-retrieval
   and visible-activity slices landed on `main` (`d4f99c9`, `5d56d0d`), so this
   is *dogfooding an implemented feature*, not waiting on a branch:
   cross-conversation and cross-worktree recall, correction, stale facts, scope,
   safety and visibility. Record evidence before choosing further retrieval
   features. Scoped semantic retrieval exists (opt-in, SQLite only, text
   fallback everywhere else); what is missing is calibration and real-use
   evidence, not the code. See [MEMORY.md](research/MEMORY.md) and
   [MEMORY-MILESTONE.md](MEMORY-MILESTONE.md).
3. **Filesystem enforcement landed; what remains is network permission and
   Seatbelt.** Persisted human-controlled policy (fail-closed), uniform dispatch
   propagation, strict Linux `bash` reach and — since issue #91 item 3 — the
   in-process file tools acting on the same policy have landed (see "Pillar 3"
   below), together with read-only launcher roots. The remaining boundary work
   is network permission as its own policy and Seatbelt on real Mac hardware.
   Worktree allocation and writer liveness remain separate gaps. Scope the
   release from verified results, not the week estimates in an older schedule.
4. **The pre-tool steering gate landed (issue #146).** The `hooks` component
   now carries a policy file whose `preToolUse` hooks `deny`, `ask` or `allow`
   a dispatch; core's gate asks once per dispatch, folds `deny > ask > allow`
   and keeps the human approval gate last, with strict hooks failing closed
   and non-strict hooks failing open. Remaining hook work is explicit and
   unscheduled: argument-rewriting verdicts (they change the canonical args
   digest, so they need their own design) and the non-`preToolUse` lifecycle
   events (`postTool`, `userPromptSubmit`, `sessionStart`, `sessionEnd`,
   `stop`), which the observe-only taps still cover.

## Cross-session head-of-line blocking (component concurrency)

One Nim process serves a component's `svc.<name>.call` queue group on a single
thread, so a handler that waits held every other session's call to that
component. Measured before the fix: an `echo` sat 2.86 s behind a `sleep 3` in
`bash`. Shipped (branch `fix/nim-pump`):

- **The Nim SDK pumps while a handler waits.** `procutil.runCmd`'s wait loop
  calls a process-global `onWait` hook that `run()` installs (`pumpTaps` +
  `pumpCallsReentrant`, bounded by `maxReentrantDepth` = 8); `tick(comp)` is
  the same pass for hand-rolled wait loops; `request`/`requestEnvelope` poll
  the reply inbox (20 ms budget — `NextMsg(0)` does not read the socket) and
  pump instead of calling `natsConnection_Request`; the dispatcher saves and
  restores `c.sessionContext` around every dispatch. Components with their own
  wait loops call `tick`: `agent_wait`, `processes`, `lsp`, `fabric`,
  `compaction`, `fetch`.
- **`withExclusive`** wraps a check-then-act sequence over shared state: a
  nested handler then serves no queued call (`locks` acquire/release — a nested
  acquire between the conflict check and the table update would grant the same
  path twice). `tests/t_sdk_pump` pins both seams.
- **`niffler/httpx`** replaces `std/httpclient` in handlers (one `curl` request
  through `runArgv`'s pumped wait loop): `plugins`, `skills`, `observe`, `jev`,
  `von`. `repomap` ticks between files and directories.
- **The store serves reads concurrently**: both engines register `get`, `list`,
  `search` and `instance_list` as Go `ToolConcurrent` and open a real
  connection pool (writes stay on the serial lane, so two write transactions
  never contend). `mcp_servers`/`mcp_search` do the same.
- **Re-entrancy is stacking, not parallelism**, so module-level single-slot
  globals save/restore (`grep`'s call gate, `edit`'s outline budget, `skills`'
  active workspace), the cancel stash is checked per session first (bash,
  builder, agent, fabric), `expert` defers judgment while a knowledge refresh
  is on the stack, and `lsp` stashes replies addressed to a nested request
  instead of dropping them.
- **`tick` serves subscription events too** (`comp.on`): `ev.workspace.opened`
  (lsp warmup, memory birth recall, repomap auto-map) and memory's
  post-compaction recall no longer wait out another conversation's handler.
  `ev.sys.drain` stays on the main loop (shutdown barrier); a `withExclusive`
  section defers events like calls; `handlerDepth` counts tap, event and call
  frames alike so the depth cap is real. `sleepPumping(ms)` replaces a short
  grace `sleep` inside a handler (processes kill grace, lsp dispose/hover
  settle, von drain); lsp's workspace census and repomap's tag pass tick
  between units of work.

Open: the `fleet` serial lane stays deliberate (install/update are serialized;
reads share the transport but are short), per-component replica counts other
than `grep`'s, and whether a background `spawn`-installed component should
announce `x-harness.parallel` where its handler is genuinely concurrent. The
pump rules are convention plus `tests/t_sdk_pump`/`t_bash`, not enforced by a
build check: a new component that calls `sleep()` or `std/httpclient` directly
reintroduces head-of-line blocking.

## Bus ownership hardening

The Nov 12 investigation found recovery bypassed the initial bus-root check.
Go and Nim full re-attachment now validate every candidate and never invent a
well-known-port bus. Both store engines require pre-subscription core admission;
the catalog refuses a second store PID, including same-root/legacy replicas,
while allowing the existing PID to re-announce. Rejected stores disconnect
without acquiring call subscriptions. Timestamped, bounded PID/root identity
lines for admissions, registrations and departures persist in rotating core.log
without depending on the store. See [BUS-OWNERSHIP.md](research/BUS-OWNERSHIP.md)
and [WIRE.md](WIRE.md#subjects) for deployment and compatibility limits. A rebuild
is not deployment: restart core and store together, retiring old binaries.
Validation: `make build`, targeted catalog/reconnect/store contracts, Go SDK
race tests, and `make test-server` (115 contracts plus Go tests/vet) passed
2026-11-12. The production process was not restarted during this change.

## Transcript safety

Canonical message appends are create-only, and full-kind reads refuse malformed
pages or stalled cursors rather than silently resuming from partial history.
Header merges use strict reads and compare-and-set retries; header creation is
create-only. Regression coverage includes stale continuation collisions, header
read failures and concurrent title updates. The existing durable tool-pair repair
ledger is also checked across a real runner restart, without rewriting history
or changing its byte-stable synthetic results.

## Isolated worktree lifecycle

`writes.primary` admits only the linked conversation's checkout-derived primary
as an explicit per-call target; merge/close take real leases without changing
root grants or the bash/edit fence. Peer close checks durable origin metadata
for the exact tree, preserving unrelated-owner, dirty and unmerged guards.
The git contract covers the isolated client-control path and primary contention.
Client-control approvals now ignore stale turn stops and retain conversation
identity; the controls contract covers post-cancel approval, denial and stops
arriving during a non-turn approval. Peer forks now snapshot the source's
explicit provider/model selection at birth (not serving/echo names), through
normal runner controls. The agent-fork contract covers persisted/live pins,
resume and independent later source/peer changes; moves keep the same session.

**Workspace loss is no longer a dead end.** Worktree retirement used to be able
to wedge a live conversation: the header kept the removed path, re-resolution
required it to exist, and workspace immutability refused the control call that
would have repointed it — the reported shape was every call answering `cwd is
not a directory`, `/workspace` and `/worktree` included. Every session call now
settles the loss first: fall back to the harness root, record it as UNCHOSEN so
it stays repinnable, announce `ev.workspace.opened`, append one
`workspace-lost` notice to the transcript (history only — no prefix rebuild),
accept an explicit `cwd` from a dead workspace whatever the turn count, reset
worktree `isolation` to `shared` (its fence confined writes to the deleted
tree), and report `workspace {missing: true, fallback}` through `session_info`.
An explicit path that merely does not exist is still refused. Contracts:
`tests/t_core.nim` (control-call and full-turn recovery, both branches of
`handleSessionCall`) and `tests/t_roots.nim` (a removed worktree resets
isolation and stays repinnable).

## Larger features

| Feature | Implemented on main | Still open |
|---|---|---|
| Write arbitration | Durable `locks` peer; session dispatch claims; path-bound and opaque writers; harness-state claims for plugins; explicit no-claim declarations; nested Fabric calls; worktree ownership and lifecycle; restart/outage/TTL contracts | Automatic worktree allocation by policy; fencing or confirmed termination for writers that outlive leases; evidence-based completion adjudication is a separate feature |
| Sandboxing | Opt-in synchronous Linux bwrap shell guard at two reaches (`compat`: host readable; `strict`: workspace + approved roots); launch-time checks, environment clearing, network isolation, configured masks; fail-closed per-conversation policy (revisioned, human-only, inherited at birth) propagated through every dispatch path; policy-driven foreground `bash` enforces deny patterns, write roots and read-only roots (`--ro-allow`) under strict reach; the in-process file tools (`read`, `edit`, `write`, `replace_across`, `undo_last_edit`, `grep`, `files`) enforce the same policy through `sdk/niffler/fsgate.nim` (canonical-path roots, read/write split, deny basenames, fail-closed on an unreadable policy) | Other readers (`git`, `lsp`, `repomap`, MCP servers, builder) keep their existing reach until they declare `x-harness.sandbox`; network permission as its own policy; conditional grants; revocation reaching live children; guarded background execution; Seatbelt and real Mac validation; migration off the global masks |
| Fleet | SSH/Incus/Lima provisioning and lifecycle; pinned receipts; named trusted-worker delegation, paged reports, continuation, durable notices and inbox; queued and active cancellation paths | Real-worker delegated-goal and remote-cancel acceptance; blocked/approval interaction; optional artifact retrieval, retention and authentication; see [FLEET-SIMPLIFICATION.md](FLEET-SIMPLIFICATION.md) |
| Long-term memory | Optional repo-scoped fact component, revision history, bounded append-only recall (birth, post-compaction and one task-entry query recall), worktree-shared scope, visible activity records, declared settings domain, text ranking plus opt-in SQLite semantic retrieval with revision-checked derived vectors, local nomic installer/launcher, and contract/live tests | Independent real-use validation of recall quality, correction, safety and visibility; threshold calibration against a chosen embedder; TiDB vector retrieval; client renderer release |
| Vision path | Tool results may carry `images` (`docs/WIRE.md` "Tool results"): core validates them against the byte-sniffed allowlist, stores them as attachment docs under the tool message, and materializes them through the same budget/projection rule as a dropped image; `read` answers an image path with the image plus a caption; elision drops refs with text so a superseded screenshot leaves the projection | Re-encoding an oversized capture (reported today, never silently downscaled — needs an image codec in a component plus a bound on its output); provider-specific degradation beyond the honest elision marker; TUI-side rendering of tool images |

### Write arbitration: usable foundation, not a sandbox

Phases 1 and the main phase-2 declarations are implemented, including `plugins`
claiming `$NIF_ROOT/var` paths rather than the unrelated project workspace, and
`mcp` declaring no filesystem claim for store-only mutations. Crash/restart,
store-outage, nested-call and running-writer TTL cases already have contracts;
they are not all future phase-3 work.

The guarantee is cooperative coordination at session dispatch, not OS fencing.
Direct bus calls, autonomous jobs, native guest I/O and other instances remain
outside it. A claim records declared reach, not proof that bytes changed.
Worktree ownership and liveness are now implemented: trees are recorded with
their owning conversation, and the workspace set rebuilds when the checkout graph
changes, so a tree created mid-conversation is inside the fence on the next
dispatch ([WORKTREES.md](research/WORKTREES.md)). The remaining gap is the one
this pillar names — automatic *allocation* (a conversation does not yet get a
tree by policy, only by asking) — plus fencing for writers that outlive leases.
See [WRITE-ARBITRATION.md](research/WRITE-ARBITRATION.md).

### Sandboxing: guard, policy, strict bash and filesystem tools shipped; network and Seatbelt unfinished

The implementation is on `main`, not an unmerged branch. There are two entry
points and they are not the same authority: the operator env guard
(`NIF_BASH_SANDBOX=on`, default `compat` reach — writes confined, host still
readable except masks) and a per-conversation policy
(`session {sandbox}`, human-only, always `strict` reach — the host root is not
mounted, and read-only roots reach the launcher as explicit read binds).
Do not describe the first as read confinement, and do not describe either as
whole-conversation confinement: `read`, `edit`, `write`, `replace_across`,
`undo_last_edit`, `grep` and `files` now honor the same policy at the single
point where each opens a file (`sdk/niffler/fsgate.nim`), but every other
component — `git`, `lsp`, `repomap`, MCP servers, the builder — keeps its
existing reach until it declares `x-harness.sandbox`. That reach is
the tools' own, not a kernel boundary: canonical-path-then-open, and a same-user
process outside the harness is not governed at all.
Guarded background commands refuse; Seatbelt is not implemented. Availability is
not enforcement attestation: a readback that says `configured` is not `applied`,
and `seams` names which halves act on the policy.

Use [SANDBOX-BASH-STATUS.md](research/SANDBOX-BASH-STATUS.md) for current
experimental behavior and [SANDBOX-CONVERSATION-POLICY.md](research/SANDBOX-CONVERSATION-POLICY.md)
for the agreed target. The older PLAN/IMPLEMENTATION/ROUTE notes are historical
context, not competing delivery checklists. The snapshot model alone does not
persist or enforce a conversation sandbox. Do not call an approved unconfined
builder, MCP server or native Fabric guest sandboxed.

### Fleet: finish the remote-task workflow

The current delivery direction is [FLEET-SIMPLIFICATION.md](FLEET-SIMPLIFICATION.md);
[FLEET.md](FLEET.md) retains the older ladder as history. Provisioning over SSH,
Incus and Lima, stable identity, private receipts, TUI switching, and bounded
read-only remote tasks with durable parent notices are implemented. Local Lima
bootstrap and SSH-hosted Incus provisioning have live evidence; the original
long-bootstrap lost-reply mechanism has a tested heartbeat-pump fix.

**Direction update (shipped):** [Fleet simplification](FLEET-SIMPLIFICATION.md)
supersedes this section's old task-profile/artifact ladder, and slices 1–3 have
landed on `main`. Delegation is now goal-oriented: name a registered worker, give
it a goal, read a paged prose report.

- **Slice 1 (report-first results)** — shipped. `fleet_task_result` pages a
  locally cached prose report (`report`, `offset`, `nextOffset`, `hasMore`,
  `reportBytes`, `reportComplete`); notices stay short; a legacy summary-only job
  answers `reportComplete:false`. The TUI reader is released.
- **Slice 2 (named worker, pinned route)** — shipped. `fleet_task_submit
  {instance}` takes a registry name or 32-hex identity (XOR the legacy `profile`)
  and pins the verified receipt into the job, so a registry edit cannot retarget
  an existing job or its retry.
- **Slice 2b (trusted-worker admission)** — shipped. Trust is ONE worker-side
  setting (`delegation/settings` via `fleet_delegation_set`/`_get`,
  approval-gated and on the control-plane deny list), off when absent and refused
  **before any turn runs**. `delegationPolicyVersion: 1` is advertised so a
  requester refuses an older peer instead of silently downgrading to `ask`.
  Tools and budgets are optional; an explicit value may only narrow. Every stored
  `taskProfile` job keeps its recorded policy verbatim.
- **Slice 3 (follow-up)** — shipped for the continuation half.
  `fleet_task_continue` appends an activation to a settled delegated goal on the
  SAME worker conversation, with a fresh admission key per activation and
  instruction-only changes; the parent's report is never overwritten. The
  active-cancellation half was UNREACHABLE until `stop` was served by the busy
  pump (it was refused with `busy` mid-turn); it now needs only a live exercise
  against a real peer
  (queued-vs-dispatched cancel semantics themselves are implemented and tested).
- **Slice 4 (Fleet-only acceptance)** — **not yet recorded**. At the last
  documented check the registered `worker` was pinned to a revision without
  `delegationPolicyVersion`, so delegated goals correctly refused before dispatch.
  Recheck the actual worker and client versions; updating the worker and enabling
  trust are deliberate operator acts requiring approval, not something a merge
  can self-certify. An older peer's refusal and `ask` compatibility are covered
  on the requester side. A live run may expose additional code or deployment
  blockers; do not assume either in advance.

Honest boundaries that did not change: the envelope `caller` is self-declared, so
unattended trust means trusted bus/SSH access, not per-requester authentication;
a worker with `bash` and its own credentials can push and open PRs, and no
sandbox is claimed; a worker's report is a claim, not verified fact. PR #24 is
assigned independently and was not dispatched here.

The older F2 artifact-first ladder is historical, not a second acceptance gate.
Durable admission, idempotent retries and activation-bound receipts are
implemented and covered by contracts; goal delegation still needs real-worker
acceptance. A patch or commit can be useful evidence, but is not a required
result of every goal. Automatic checkout isolation, runtime deadlines and
in-flight revocation are not implied by the shipped trusted-worker mode.

The human inbox has landed: `fleet_task_inbox` is a paged, read-only view over
the `fleetjob` kind, so a settled job is answerable from your own machine
without the peer being reachable, and `ev.fleet.settled` lets a connected client
alert instead of polling (docs/FLEET-INBOX.md records the experience). The TUI
listing, toast, client-local seen markers and drill-down are implemented. Still
open there: artifact retrieval for a settled activation.

Still open: a live exercise of remote cancellation (F3) — the queued/dispatched
semantics and their tests exist, and the mid-turn stop path is now fixed and
covered in-process (`t_controls` block 9), but no real peer has been stopped and
observed;
scoped artifact retrieval and patch/commit return (F2/F4), now OPTIONAL evidence
rather than an exit condition; sequenced blocked/completion notices (F3/F4); a
human UI for the delegation setting and task profiles. Read-only tasks remain the
default, and unattended coding is never enabled by requesting it — it needs the
worker operator's `fleet_delegation_set` (or a named `taskProfile`). Human seen
state stays separate from agent notice acknowledgement. A compatible published
revision and real-provider acceptance remain separate gates for slice 4; their
current deployment status must be checked. The completed Linux Lima smoke does
not certify macOS/VZ.

Unattended work on a resident instance has both halves of the approval story
shipped: `NIF_APPROVALS_DEFAULT=auto` (rendered by `scripts/server.sh`) gives
conversations nobody has decided about auto approval, per conversation and
overrideable by an explicit `/approvals ask`, and it ALSO decides a direct,
context-free core call — the `core.spawn` inside `plugin_install`, a
`cli`-driven `spawn` — where no conversation exists to be consulted, so a
detached instance can install a plugin and extend itself. What remains for
"background approval routing" is interaction, not reachability: raising a
QUESTION on an instance nobody is watching, and routing it to a human who
arrives later. Two reachability gaps accompany that: the broadcast fallback
pre-denies on `clientCount() == 0` before asking, and `reapDeadClients` judges
a registered client by local pid liveness, so a relayed/tunnelled client is
never visible to that check (its directed `svc.approval.<caller>.request`
routing still works).

## Benchmark evidence: tool routing is the measured gap

The `droid` lane is on `main` (`bench/adapters/droid.mjs`), so the benchmark can
now be run against a third harness besides niffler and pi. The
`full31-syn-ds41-droid` run (31 tasks × 3 lanes, Synthetic DeepSeek V4.1 Flash)
is recorded in `bench/reports/full31-syn-ds41-droid-{report.md,report.csv,analysis.md}`:
**93/93 cells pass, no leaks, every cell in round 1**. That saturation is itself
the result — `full31` and the mid-tier are exhausted for this model class, so
any future capability claim needs a suite with headroom (`deepswe/` or the
SWE-bench slice), not another `full31` number.

What `full31` can still measure is shape, and it says the frozen-prefix
discipline is working but not yet paying off: droid's first prompt is ~60.4k
tokens against ~3.05k here (20× smaller), it buys that back with ~4.4 tool calls
per assistant message against 1.2, and round trips (1.9 vs 6.5), uncached input
(3.4k vs 7.0k) and wall clock (30 s vs 29 s) land within noise. Do not quote a
cost ordering without its basis: on Synthetic's catalog niffler is 20% cheaper
than droid, on first-party list prices it is ~18% more expensive, because
droid's prefix is cached and ours is sent fresh.

**Open quest — make the model use the direct tools it is given.** Per cell
droid reads (`read` 4.6, `bash` 1.5) while niffler shells (`bash` 4.2,
`read` 2.0), and across the 31 niffler cells the bash heads were `pwd` 26,
`cd` 20, `cat` 19, `ls` 6, `find` 3. So ~2.4 of our 4.2 bash calls per cell are
navigation and reading the direct tools should have absorbed, and ~1.5 are
spent establishing where we already are — despite the base prompt saying both
"Batch independent calls in one reply" and "Use bash for execution/computation,
not `cat`/`sed` file I/O". The tools and the words both exist and the model
routes around them; that is a prompt/description lever, not a core change.
In order: (1) make the read-vs-shell preference impossible to miss — a "not" in
a 12-word sentence is not carrying it; name `cat`/`ls`/`pwd` beside the tool
description; (2) ask for larger batches with a concrete shape ("three files →
one message"); (3) check whether `pwd` feels necessary because the workspace
line is ambiguous about the repo being the cwd. Verification is the same run,
not a spot check: re-run these 31 cells and compare bash-head counts per cell
and turns per cell. Pass rate cannot move — it is already 31/31 — so shape
(`bashCalls`, `turns`, `firstPromptTokens`) is the acceptance signal, and the
prefix must stay byte-stable.

## 0.6.0 — authority boundaries that hold

Planning target, not a release claim: Niffler grants reach in a workspace, a
shell, a remote task and a running turn. The longer-term goal is to make each
boundary explicit and testable. The release scope and version must be decided
from what is actually verified; trusted-worker delegation today does not itself
provide automatic worktree isolation or a complete shell sandbox.

Ordering rule for everything below: **a boundary is not shipped until a test
proves the refusal, and the refusal text says which layer refused.**
Availability is never enforcement; a skipped Mac test is not a pass.

### P0. Mid-turn stop — implemented; remote acceptance remains

`pumpBusyCall` (`core/dispatch.nim`) now serves `session {stop: true}` before
its ordinary `busy` refusal. It publishes the cancel control without re-entering
`handleSessionCall`; the reply says `stopped: "requested"`, not that execution
has stopped. `tests/t_controls.nim` block 9 waits for a real bash dispatch,
requests stop through `svc.core.call`, checks the immediate reply, then observes
the running turn end as cancelled.

This closes the local hotfix, not Fleet acceptance. Still open: run
`fleet_task_cancel` against a dispatched turn on a real peer and observe the
durable settlement at the requester (pillar 1, F2). No fresh runtime test is
claimed by this source-status reconciliation.

### Reliability prerequisite — diagnose and settle session request timeouts

Reported TUI symptom: `session turn: request svc.core.call: nats: timeout`.
Current client source waits 31 minutes in `sessionRequest`; the Go SDK wraps a
NATS request timeout with that exact subject. It means no terminal reply arrived,
not proof that the turn stopped or that a particular component failed.

Core now bounds each forward with a monotonic 30-minute deadline and fails
promptly when its runner exits. Tests cover expiry without a 30-minute sleep,
runner loss and separate-conversation concurrency. Neither missing reply
implies cancellation; reconcile the live/stored turn before retrying. Client-side
reconciliation after a lost reply and bus recovery remain separate work.

### Pillar 1 — Fleet: from "works" to "trusted"

Slices 1–3 are merged; what remains is acceptance plus the edges that make a
remote task feel broken. Direction: [FLEET-SIMPLIFICATION.md](FLEET-SIMPLIFICATION.md);
[FLEET.md](FLEET.md) preserves the older plan and [FLEET-INBOX.md](FLEET-INBOX.md)
describes the inbox.

| # | Slice | Gate |
|---|---|---|
| F1 | **Slice 4 acceptance**: verify the worker, publish/update if needed, have its operator enable trust, and run an approved real delegated goal | a real worker returns a complete paged report and durable settlement; continue the same conversation and verify the follow-up. A commit link is useful if the chosen task produces one, not a universal requirement |
| F2 | **Live remote cancel** (F3) — queued and dispatched, using P0 | a dispatched turn on a peer stops and settles; the requester reads settlement, not a guess |
| F3 | **Optional artifact retrieval from a settled activation** — see FLEET-INBOX.md | when prioritized, `/tasks <jobId>` can show available commit and diffstat evidence while the peer is offline; not a prerequisite for report-first acceptance |
| F4 | **Blocked / approval-needed notices, and approval routing to a human who is not attached** | a task that stalls on a question raises a `blocked` notice, and a human arriving later can answer it. Two known gaps to fix here: the broadcast fallback pre-denies on `clientCount() == 0`, and `reapDeadClients` judges a relayed client by local pid liveness |
| F5 | **Receipt retention policy** and reconcile beyond one 1000-item page | stated retention (no unbounded growth, no early loss); reconnect proven past a single page |
| F6 | **Authenticated bus for non-loopback Fleet** (`NIF_NAME`, key-gated flags) | a harness on a non-loopback bus refuses an unauthenticated peer. The envelope's `caller` is self-declared today |
| F7 | **macOS/VZ validation of Lima** | one macOS guest provisioned and one task run, recorded; the Linux/KVM smoke does not certify it |

F1 and F2 are the immediate acceptance gates; F4 addresses stalled work after
that. Prioritize F3 based on actual user need rather than reinstating an
artifact-first milestone. F5–F7 are separate follow-ups; non-loopback exposure
must not be treated as safe before an appropriate authenticated boundary exists.

### Pillar 2 — Worktrees: the substrate both other pillars need

The authoritative plan is [WORKTREES.md](research/WORKTREES.md) (basis
`v0.5.0`), plus [WORKTREES-TUTORIAL.md](WORKTREES-TUTORIAL.md) for the
workflows in operator language. Prior art:
[CODEWHALE.md](research/CODEWHALE.md) D1, [OPENHANDS.md](research/OPENHANDS.md)
§3.15. This section records only what 0.6.0 requires of it and why it is not
optional.

**All eight slices are implemented.** Shared checkout parsing (`sdk/checkout`),
live graph invalidation, checkout-aware write claims, recorded sibling worktrees,
merge/commit verbs, `isolation: "worktree"` with the workspace readback, peer
`agent_fork` with immutable `origin` provenance and append-before-ack merge
notices, the client's `/worktree` commands, and this documentation pass.
Path-stripe arbitration is unchanged: these features do not impose a
worktree-wide mutex.

What remains open from this pillar is stated rather than implied: automatic
worktree *allocation* by policy (a conversation still asks for a tree rather than
being given one), fencing or confirmed termination for writers that outlive their
leases, and the single known delivery gap where a merge commits but a crash
before the notice write leaves the origin untold.

**The shape, adopted from WORKTREES.md:** a worktree is a first-class recorded
object created at `<repo>.wt/<name>` — a sibling of the repo, so it sits outside
the primary's opaque write claim and needs no ignore rule — locked with a reason
naming the conversation, recorded as a `worktree` store doc, and reachable
immediately because core recomputes the workspace set when git says the checkout
graph changed. The conversation stays pinned to its tree; merging is an ordinary
claimed write into the primary, not a move. `isolation: "worktree"` makes the
tree a FENCE rather than a convenience.

Status and follow-ups relevant to the other pillars (the items below mix shipped
behavior, verification and proposed work; labels distinguish them):

1. **Shipped — claims follow the resolved checkout (WORKTREES.md slice 2 + §4.4).** An
   opaque writer's claim is the workspace-set root that CONTAINS its resolved
   `cwd`, never a path-prefix guess and never blindly the primary — that is the
   cross-root arbitration hole, now addressed. Two consequences worth
   stating because they are *not* new rules: with sibling worktrees the primary's
   claim and a worktree's writes are disjoint by construction, and **`locks`'
   "disjoint stays parallel" striping is unchanged** — two conversations in ONE
   tree still proceed on different files. `isolation: "worktree"` is therefore a
   per-conversation FENCE (writes outside the tree refuse), not a mutex around the
   tree. WORKTREES.md §10 records why the stricter reading ("a second writer in
   the same worktree is refused") was rejected: it would reverse a shipped design
   rule and invalidate two `t_locks.nim` assertions without a decision record.
2. **Open — sandbox executable roots (pillar 3 item 4).** The bwrap reachable set and
   the policy's writable roots are computed from the same resolved checkout, so
   "the only writable root is my worktree" becomes expressible at all.
3. **Proposed — Fleet lanes.** Explore `isolation: worktree|shared` for
   `fleet_task_submit`/`agent_spawn`, with explicit authorization for shared
   access. A new worktree starts from its selected base and does not automatically
   contain uncommitted changes from another checkout; committed changes visible
   from that base remain visible. This is not yet a Fleet isolation guarantee.
4. **Verification — per-worktree state.** `edit` undo/seen store, repomap census, LSP roots,
   AGENTS discovery, readscope masks and the private `__workspace` context must
   key on the worktree, not the repo — mostly true by construction (`edit` keys
   undo/seen by `session:absolute-path`, `lsp` per root, `repomap` per path), so
   this is a verification pass rather than a change. The real gap is **census
   cost**: a worktree is a second full tree, so `lsp`/`repomap` may warm and map
   the same files twice; `__workspace.primary` is the fact that lets them decide.
5. **Shipped, with a follow-up — move-or-fork (WORKTREES.md §5.1).**
   `/worktree add <name>` from an exploratory conversation moves it when that is
   safe (pristine or unpinned, and a clean tree — `repinWorkspace` already allows
   it, at no prompt-cache cost) and forks it into a linked conversation when it
   is not (a chosen workspace, or uncommitted edits). The human says "work in a
   worktree" and is told which happened; nobody has to reason about workspace
   immutability. This is the difference between worktrees being available and
   being usable. The fork's copy semantics are `forkHistory`'s as shipped
   (messages verbatim, `usage`/`summary`/`error` dropped, configuration the
   child's own) with one gap to close: a compaction checkpoint is not carried,
   so either copy it forward as the projection seed or say so in the output.
6. **Shipped, with a delivery gap — origin notices (WORKTREES.md §5.3b).** `/worktree close`
   returns the client to the conversation that forked you there, and the merge
   settles a durable notice into that conversation's lane (`drainNotices` already
   folds `agent_notices`/`process_notices`/`fleet_notices`), so the parent learns
   the commit id without polling. Without this, `/session` works but the parent
   has no record that a fork ever existed — the work is done and the conversation
   that started it reads as if you stopped mid-thought.

**Gate.** Two conversations, same file, two worktrees: zero cross-talk, both
claims granted. A third writer in one worktree is allowed on a DIFFERENT file
("disjoint stays parallel") and refused on the same one. A tree created
mid-conversation is admitted on the NEXT dispatch without a restart. Resume
reuses the tree. Masks and sandbox policy still apply inside it. `/worktree add`
from an unpinned conversation moves it; from a pinned one, or with a dirty tree,
it forks and says so.

This supersedes the earlier "keep write arbitration in maintenance mode"
position: worktrees are no longer a nice-to-have, because the sandbox needs one
unambiguous writable root and Fleet needs parallel lanes.

### Pillar 3 — Sandbox: make "sandboxed" a defensible word

The target is the agreed contract in
[SANDBOX-CONVERSATION-POLICY.md](research/SANDBOX-CONVERSATION-POLICY.md),
slices 1–3, plus the hardening bundle from [STEAL-WAVE-2](research/STEAL-WAVE-2.md)
#7. Current behavior is [SANDBOX-BASH-STATUS.md](research/SANDBOX-BASH-STATUS.md);
the backend argument is [SANDBOX-MATRIX.md](research/SANDBOX-MATRIX.md) §5.

**Milestone reached: fail-closed policy + guarded Linux bash (items 1, 2, 4).**
A conversation's policy persists with compare-and-set revisions and refuses to
read as "off" when the store or the record is unreadable; children inherit at
birth or refuse to start; dispatch injects the same snapshot on serial,
parallel, `invoke` and nested paths; and a policy-enabled foreground `bash`
launch on Linux runs under strict bubblewrap reach with the policy's denied
files masked, read-only roots bound read-only, and unsupported deny patterns
refusing rather than silently running wider. Since issue #91 item 3 the
in-process file tools enforce the same policy. `make test` covers it
(`t_sandbox_conversation`, `t_sandbox_propagation`, `t_sandbox_strict`,
`t_bash_guard`, `t_fsgate_unit`, `t_sandbox_fstools`, plus
`t_transcript_safety` for outage paths).

What this milestone does **not** claim: the rest of the component surface
(`git`, `lsp`, `repomap`, MCP servers, the builder), network permission,
Seatbelt, or a unified roots authority — sandbox roots and the write fence
remain separate records, so a sandbox-approved root can still be refused by the
fence. Readbacks keep saying `enforced: false` for the whole conversation and
name the enforcing halves in `seams`; do not call a conversation sandboxed.
Next engineering task is network permission, then Seatbelt.

Numbered work below is unchanged, with delivery state marked:

1. **Persist the policy — done, fail-closed.** Revisioned `sandboxpolicy`
   document, `session {sandbox}` control, birth inheritance, and status
   readback. Absent means the documented off default; an unreadable record, an
   unreachable store, or a failed child write refuses instead of degrading to
   off. Still open: an operator default for new conversations (needs an owner
   seam core reads) and revocation reaching live children.
2. **Propagate uniformly — done for the dispatch paths that exist.** One
   decision through serial, parallel, `invoke` and nested dispatch, stamped
   `enforced: false` at the source; a caller-supplied `__sandbox` is deleted,
   and a direct bus call has no conversation and therefore no policy.
3. **Filesystem enforcement** for the approved group (`read`, `grep`, `files`,
   `write`, `edit`, `replace_across`, `undo`) — including cached results, diff
   previews, undo data and lazy instructions, and the parent chain of new files
   rather than a lexical prefix.
4. **Kill the readable host root in bwrap — done for foreground Linux bash.**
   A policy launch binds only reviewed runtime, the workspace and the policy's
   WRITE roots; the host root is not mounted, so an unapproved `$HOME` file
   reports "No such file or directory" where the compat reach read it. Denied
   basenames (`.env` by default) become exact-path masks; a glob or path pattern
   refuses. Honest limits: the mask walk happens before the launch (a denied file
   created after it, or one hard-linked elsewhere, is not covered), denies are
   exact basenames, guarded background commands still refuse, and strict refuses
   a writes-only Landlock backend rather than degrading.
5. **Seatbelt** — generate `.sbpl` profiles, spawn via `sandbox-exec`, same policy
   vocabulary. Unusable on a machine ⇒ honest `degraded`, never a false `applied`.
   Needs real Mac hardware (human authorization).
6. **Hardening bundle**, one matrix row each: masks matched on the RESOLVED path
   (symlink alias); deny writes to `.git/hooks|config|attributes` (a sandboxed
   command must not install a hook that later runs outside); read-only + network
   namespace mode for fetch-style reads; bwrap setup failure says WHY; guarded
   background commands gain a lifecycle.
7. **Locks ↔ sandbox co-design.** The sandbox's writable roots and the lock's
   claim roots are the same data. A denial must say which one refused. A
   sandboxed background process holding a claim past the turn is the "fencing /
   confirmed termination" gap and needs an answer here, not later.
8. **Fleet ↔ sandbox.** A guest (Incus/Lima) is the outer boundary, the
   conversation policy the inner one; the verdict names the layer. Then
   `confinement: "sandbox"` stops being a refusal and becomes the recommended
   mode for delegated work.
9. **Gate.** Off/on/off, two simultaneous conversations, child inheritance and
   revocation, traversal/cache/undo/diff paths, new-file parents, one matrix row
   per hardening item, and a recorded Mac run.

### Pillar 4 — Mid-turn is a first-class state

**Status: proposed work, not implemented controls or a shipped queue.** Core's
busy pump serves `stop` (P0 above) and otherwise refuses session calls with
`busy`; the broader answer-now class below is a target, not current behavior.
`context_status` is an existing separate read surface, not proof that session
readbacks already work mid-turn. The client has multiple local busy refusals;
typed text steers and ESC cancels. No `sessionqueue` implementation exists yet.
Classify every session op once, in one table, and implement each class explicitly:

| Class | Ops | Mid-turn behavior |
|---|---|---|
| Answer now | bare status readback, `export`, `approvals` read, `stop` | target: snapshot replies in the busy pump, never re-entering `handleSessionCall`. Only `stop` is served there today; it needs no session-state snapshot |
| Queue, apply at the boundary | `compact`, `model`, `thinking`, `approvals` set, `limits`, `title`, `cwd` repin, `roots`, `profile`/`toolset` (next render) | accepted, persisted, applied when the turn settles, with a visible notice |
| Refuse precisely | a second `content` turn | stays refused in 0.6.0. **Decided:** queueing turns is deferred to 0.6.1 — the controls are safe and clearly right, a second turn changes what typing mid-turn means |

`roots` is special and is not a boundary case: per the sandbox contract, human
policy updates apply BETWEEN TOOL CALLS, never retroactively to a running
command. That is a finer seam than the queue's and is named as such.

**The proposed queue.** To be built store-backed in core (`sessionqueue` records, monotonic sequence),
not client-side: a client queue dies with the TUI process and a resume would
show nothing.

- Opt-in per call (`session {queue: true}`), set by clients. Automation
  (`agent`, `fabric` nested calls) must never queue — it needs the instant
  refusal.
- Idempotent: each item carries a requester-chosen key, like Fleet's admission
  key, so a reconnecting client that retries cannot apply `/compact` twice.
- Ordering: steers fold into the running turn; queued items apply at settlement
  in store order.
- **`stop` ends the LLM turn and nothing else. (Decided.)** The queue is
  untouched and then DRAINS: queued controls apply once the stopped turn
  settles, in store order, exactly as they would after a turn that ended by
  itself. `/stop` is not a queue clear, and there is no "abandon everything"
  semantics to explain. The only thing a stop can affect is the turn's own
  in-flight tool, which finishes or is killed as it already does.
- This is also why the queue must be store-backed rather than client-side: the
  stop can be requested from another process (`session {stop: true}`), from a
  remote Fleet peer, or by ESC in a client that is about to exit — the items
  have to outlive whoever asked for the stop.

**Rendering — client, `niffler-tui`.**

- A queued item renders like the existing `Steer: ` line but dim, with the
  prefix `queued: `, so the human sees what is waiting without reading a list.
- When it is applied the same block changes color and its prefix becomes
  `applied: `. In-place update, keyed by the queue item's id — not by matching
  the text, which is how `Steer: ` blocks are found today (main.go:3044) and is
  fragile. No `dropped:` state exists, because a stop never drops a queued
  control.
- No editing of the queue. One command pops the last item: `/queue` lists what
  is pending and `/queue pop` removes the most recent (alias intent: the same
  "take the last thing back" gesture as `undo`). `queue pop` on an empty queue
  is a no-op with a note, never an error.
- The 18 local `m.busy` refusals collapse to one behavior: send it, let core
  classify it. `note.betweenTurns*` strings retire.
- Colour comes from the existing palette (`meta`/`thinking`), not a new theme
  field, so every theme keeps working.

**Two-stage stop.** Fixed in `niffler-tui` `524e339`: any key other than ESC now
disarms the "Stop? press esc again" prompt, because a human who armed it and
typed something else had already chosen otherwise; mouse events deliberately do
not disarm. The plan's remaining ask is the disarm on `stop` itself — already
covered by `cancelTurnCmd`, keep it pinned by test.

**Gate.** An op-table test that enumerates the whole session surface, so a newly
added op cannot silently default to `busy`. Then: a queued `/compact` applies
after the turn, once, with a notice; a duplicate retry applies zero extra times;
**a stop does not cancel the queue — the queued control still applies after the
stopped turn settles**; the `answerNow` class answers mid-turn without entering
`runTurn` (asserted by a counter, not by absence of an error).

### Shipped: the wake answer is visible

A background completion wakes its owning conversation (bounded by
`NIF_AGENT_WAKES`), and a human could not tell whether the job they were about
to walk away from would do so. `catalog {op: list}` now carries `maxWakes`, the
session status readback carries `wake: {max, used}`, and `process_list` rows
carry `session`/`notifies`; `niffler-tui` renders the answer beside its
background badge and on every `/processes` row. The rule lives once in
`core/notices.nim`, shared by the loop that enforces it and the reply that
publishes it. Contract: `tests/t_agentwake.nim` (readback agrees with
enforcement, in both directions) and `tests/t_processes.nim` (ownership on the
listing).

### Other larger areas, ranked

Cheap, measured, and independent — each rides along any week of the above.

| Area | Why it earns the slot | Effort |
|---|---|---|
| **Tool-routing shape quest** (already in this file's "Benchmark evidence") | 31/31 is saturated, so shape is the only signal: our bash heads are `pwd` 26, `cd` 20, `cat` 19 against `read` 2.0/cell, at 1.2 calls/message vs Droid's 4.4 | ~½ day + re-run |
| **Fabric background / durable / resumable runs** (STEAL-WAVE-2 #1) | the one item that changes what the AGENT can do: the synchronous 5-minute ceiling is why t28–t30 fall back to scripted bash. Composes with Fleet (long remote fan-outs) and worktrees (parallel lanes) | 3–5 days |
| **Spend cap across the session tree** (STEAL-WAVE-2 #4) | delegation is bounded by shape, not cost; also the prerequisite for ever doing goal loops | 2–3 days |
| **Turn queue for a second turn** (STEAL-WAVE-2 #5) | the product half of pillar 4. **Decided:** not in 0.6.0 — controls only there, turns in 0.6.1 | 1–2 days |
| **Instruction budget with visible truncation** (#3) | one monorepo `AGENTS.md` can silently evict every other instruction file, invisibly to the model | 1 day |
| **Compaction byte budget** (#11) + **persist learned ceilings** ("Recommended work order" below, item 3) | both are "learn it once" fixes on the most context-pressed request of a session | ~1½ days |
| **`ask_user` structured question** (#8) | "which of these three?" is unanswerable today; also the prerequisite for MCP elicitation and Fleet's blocked notices (F4) | 2 days |
| **Semantic refactor through LSP** (BACKLOG) | two real defects where a rename rewrote JSON keys and missed call sites | ~5 days |

Deferred on purpose, so this plan is not read as a wish list: goal/loop
autonomy (the OBJECTIVE RECORD shipped as issue #52; what stays deferred is
autonomous looping driven by it), memory retrieval beyond what shipped pending
real-use evidence,
workspace checkpoints and rewind (issue #39; the conversation half, issue #67,
shipped as `session_branch`), ACP endpoint, MCP per-conversation scoping, OS
keyring, team/mailbox. Memory's text recall, semantic retrieval, settings domain and
visibility records are implemented; its outstanding item is validation and
calibration, not code.

### Sequence

The current order is at the top of this document: Fleet acceptance and
memory validation in real use, then the remaining sandbox boundary work
informed by those results. Worktree creation, the stop hotfix and the sandbox
foundation (pillar 3 items 1–4) have landed; their remaining gaps are not
new implementation milestones. Extending filesystem enforcement to the
remaining readers and per-capability network permission are the next boundary
work. Pillar 4's
`answerNow` snapshot class can land independently; its durable control queue and
client rendering remain proposed. Client version and release scope are not
predetermined.

## Recommended work order (older ordering, kept for context)

1. **Complete remote task delegation.** Follow the current
   [Fleet simplification](FLEET-SIMPLIFICATION.md) direction, not the superseded
   artifact-first numbering in [FLEET.md](FLEET.md). The outcome is to assign a
   goal to another Niffler and get a useful report, not just remote management
   or badges.
2. **Finish the conversation-sandbox slice.** Items 1, 2, 3 and 4 are done
   (persist/resume with a human-only seam, uniform dispatch propagation, strict
   foreground Linux bash, and the in-process file tools with traversal,
   undo/diff and new-file-parent paths covered). What remains is network
   permission, conditional approvals, background lifecycle, extending the
   declaration to the other readers, and Seatbelt; each gets its own acceptance
   gate, and a skipped Mac test is not a pass.
3. **Expose context health and recovery.** Read-effect `context_status` now
   reports persisted window/usage, shared thresholds, `trimThrough`, structured
   loss attribution, projection coverage and retained snapshot metadata. Usage
   is not a live request measurement; snapshot presence is not retryability.
   An explicit bounded retry for failed snapshots remains to be designed. Recent
   proportional trim, compaction retry/loss attribution and both stub tiers are
   implemented: tier 1 elides results a later write superseded, tier 2 elides
   results whose producing tool declares them re-obtainable
   (`x-harness.derivable`, disabled with `NIF_STUB_DERIVABLE=0`).
   **Follow-up — make what a refusal teaches durable.** Recovery now adopts the
   window a provider's `context-overflow` refusal names and the reply budget it
   implies (`window:refusal`/`calib:refusal`/`reserve:clamped`,
   `runOverflowFallback`; docs/COMPACTION.md "A refusal the ladder did not
   predict"). None of it survives the process: `ctxSize` is rehydrated on resume
   from the last assistant message's `context` field rather than a header field,
   and `ctxOutput` is re-resolved from the catalog every turn, so the clamp is
   overwritten. A provider whose real ceiling sits below its catalog window
   therefore pays one extra refused round trip per fresh runner and per turn —
   automatic and correct, but not remembered. Persist both to the conversation
   header beside `trimThrough` (that plumbing already exists) and seed them on
   resume, so a learned ceiling is learned once. Not urgent: it costs a wasted
   request, never a stuck turn.

One item is small, fully measured and can be taken in parallel with any of the
above: the read-vs-shell routing quest in "Benchmark evidence" (prompt and tool
description plus one re-run; acceptance is shape, since pass rate is saturated).
Do not turn the evidence ledger, settings UI or research shelf into
prerequisites for the above slices.

The earlier "keep write arbitration in maintenance mode" position is
**withdrawn**: the 0.6.0 pillars need automatic worktrees (one unambiguous
writable root for the sandbox, parallel lanes for Fleet), so pillar 2 is that
work, done deliberately.

## Gates and documentation ownership

- Narrow component contracts first; `make build && make test-server` before
  merging runtime changes. SDK/bus changes also require `make test`; live
  conversation changes need a live harness check. No fresh test run is claimed
  by this documentation reconciliation.
- Privileged sandbox setup and real fleet provisioning need human authorization.
  Fake transport tests do not certify SSH, AppArmor or Seatbelt enforcement.
- README: introduction and quick start. Manual: operating behavior. WIRE: exact
  contract. FEATURES: coarse capability index. This plan: next work. Research:
  decisions and deferred ideas, not another current-status authority.
- Preserve old design links; mark superseded notes rather than deleting evidence.
  Refresh affected localized docs after English; client-only help belongs to the
  client repository. See [the documentation index](README.md).
