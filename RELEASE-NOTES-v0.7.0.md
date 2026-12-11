# Niffler 0.7.0 — release notes

**Release date:** 2026-12-11
**Range:** `v0.6.0` (2026-11-24) … this tag — 79 commits, 23 merges
**Size:** 91 files, +9,179 / −936; 22 `tests/t_*.nim` touched (9 new)
**Synced client:** niffler-tui **0.11.1**

## In one paragraph

Niffler 0.7.0 makes autonomous work easier to trust and easier to steer. A
subagent's completion claim is now checked against the host's own durable
receipts, and a conversation can carry a durable objective that compaction
cites rather than paraphrases. A crash in the middle of a tool call leaves
evidence of what may already have happened, and a declared `replay` property
says whether repeating a lost call is safe. The conversation's sandbox policy
now reaches the file tools as well as the shell. Alongside that, live
conversation controls work while a turn is running, every model response can
be priced from the catalog with an optional per-turn spend ceiling, and a
settlement notice is retired only after its transcript append commits.

## Highlights

- **Subagent claims are checked.** Core keeps a durable `toolreceipt` for every
  settled write-effect or command call; the `agent` component compares a
  child's completion claim with those receipts and reports
  `corroborated`/`contradicted`/`unverified` before the parent sees the prose.
  Verdicts can downgrade, never raise, a status; an uncovered claim is
  unverified, and a child cannot corroborate itself.
- **Goals survive compaction.** The optional `goal` component stores the
  objective in the user's words, constraints, acceptance criteria and status.
  It enters history as an append-only user message, is re-stated verbatim
  after compaction or trim, and a model may not overwrite a human correction.
- **A crashed turn is more truthful.** One `toolintent` record per dispatched
  call marks it as attempted before publication and is deleted when the result
  lands. Resume can distinguish "ran, result lost" from "most likely never
  started" — absence is reported as no evidence, never as proof. The new
  `x-harness.replay` declaration marks the few calls that are safe to issue
  twice; mutations default to `never`.
- **Sandbox policy reaches the file tools.** `read`, `edit`, `write`,
  `replace_across`, `undo_last_edit`, `grep` and `files` now enforce the same
  conversation policy the shell guard uses, with separate read/write roots,
  deny patterns and read-only roots. Status reports `seams: {filesystem,
  shell}` while keeping the honest whole-conversation `enforced: false`.
- **Live controls work mid-turn.** `title`, `provider`, `model`, `thinking`,
  `approvals`, `limits` and `roots` are served while a turn is running. The
  reply says `appliesTo: "next-turn"`; a granted root applies from the next
  tool call, because the write fence recomputes roots per dispatch. Turn-end
  reconciliation re-reads the header so a stale in-memory copy cannot undo a
  mid-turn change.
- **Cost is visible and bounded.** Every response is priced from the model
  catalog already carried by `llm_resolve`: cache reads use the cache-read
  price, the model that actually answered is priced, and rounding happens once
  per response in integer micro-dollars. A model with no price is `usd: null`
  with a reason, never `$0.00`; one unpriced response makes the conversation
  total honestly unknown. The turn's `cost` rides the token frame,
  `session_info` exposes the cumulative ledger, and `/limit {costUsd: N}` adds
  a per-turn soft spend ceiling using the existing approval transport.
- **Settlement notices are not consumed before they are durable.** Both the
  mid-turn and pull lanes now read a notice without retiring it; the runner
  sends `agent_notices {ack}` only after the transcript append commits, with
  canonical-history deduplication for an ack that failed.

## Conversation integrity

- `toolintent` records are best-effort and never fail a working turn; their
  absence is not treated as evidence. `context_status` reports surviving
  records as `dispatchIntents`.
- `x-harness.replay: "safe"` is the only value that means replayable; absent,
  unknown and unregistered tools are `never`. Core's read-only tools declare
  it; mutations do not.
- `skill_load` and `skill_resource` record a per-conversation digest of the
  delivered text. Byte-identical repeats answer `alreadyLoaded` with metadata
  instead of a second copy; edited or reinstalled content is served fresh, and
  `force: true` re-delivers after compaction. `skill_list` and
  `skill_resources` mark `loaded: true` up front.
- Worktree and subagent forks retain completed turns after an interrupted tool
  call instead of silently stopping at the old turn, and a cancelled turn no
  longer hides the rest of a transcript from forks.

## Safety boundaries

The file tools decide at the point where they open or create a file
(`sdk/niffler/fsgate.nim`): a path must resolve inside the policy's read roots
to be read and its write roots to be written, and `denyPatterns` hide an exact
basename anywhere inside them. An unreadable policy refuses everything rather
than falling open; a policy that is off, or a direct bus call with no
conversation, behaves as before. `grep` and `files` also refuse a search root
outside the roots and filter returned lines.

The shell launcher now accepts `--ro-allow`, so an approved read-only root no
longer makes a guarded `bash` call refuse. A read-only root overlapping a
writable root is still refused because the writable bind would shadow it.

This is still **tool-level cooperative enforcement, not an OS sandbox**. The
other readers (`git`, `lsp`, `repomap`, MCP servers and the builder) keep their
existing reach until each declares the extension; there is no network
permission yet, and macOS Seatbelt is unimplemented.

## Operations and installation

- `make doctor-build` checks build prerequisites without compiling;
  `make doctor-runtime` checks shipped, installed-plugin and persisted-spawn
  executables, names missing files and suggests repairs. A stopped or foreign
  harness leaves registry health unknown rather than healthy.
- `doctor` now declares its 240 s transport budget, published as
  `toolTimeouts.doctor`, so a client awaiting the self-test directly does not
  apply the 10 s control-plane norm and report a false timeout.
- Switching between debug and optimized builds, and `make clean`, preserve
  installed plugin binaries. Bootstrap builds once before installing the TUI
  and wrappers, and `make setup` leaves optional Node installation to
  `make install-node` or bootstrap's opt-in prompt.
- Bootstrap waits for plugin readiness and asks before trusting a fresh clone;
  without a terminal it refuses and names the `NIF_TRUST` override.
- The required Nim toolchain is **2.4.2** everywhere: `niffler.nimble`, the
  install script, the toolchain check, the bench image and the eval VM.
- The stock inventory is documented as 29 components and 32 component
  processes (34 including NATS and core).

## Client surface cleanup

The plugins component's five declarative slash commands are gone, replaced by
niffler-tui's `/plugin` picker; its tools stay registered and are still
available to `cli` and `invoke`. `/skills` and `/doctor` declarations were
removed for the same reason: the client already hosts those surfaces. The rule
is now pinned in `niffler-tui`: a client built-in may name a tool of a
component Niffler ships, `core`, or nothing — never an external plugin's.

## Upgrading

`make build` and a restart is the normal path. There is no store migration in
this release.

- **Upgrade to Nim 2.4.2.** `niffler.nimble` now requires it, and the install
  paths install the same version. A 2.2.x toolchain is no longer accepted.
- **Upgrade core and the session runner together**, as usual; the runner is
  the process that serves a conversation's turns.
- **If you used `/plugins*`, `/skills` or `/doctor` from a component command
  list**, use the TUI's built-in `/plugin`, `/skills` and `/doctor` surfaces
  or call the underlying tools with `invoke`. The plugin tools themselves are
  unchanged.

## Migration notes

- Live controls report `appliesTo: "next-turn"` when accepted during a running
  turn. This is a contract addition, not a change to turn semantics: the
  running turn keeps the model, thinking, approvals and limits it started
  with. A granted root is the deliberate exception and applies from the next
  tool call.
- `session_info` now carries a `cost` block with `usd`, `microUsd`, `unpriced`,
  the price provenance and (when unpriced) a reason. A consumer that renders
  `usd` must handle `null`: unpriced means "nobody knows what this cost",
  which is intentionally different from a free model.
- `x-harness.replay` is additive. Tools that declare nothing are treated as
  `never`.

## Known limitations

- The sandbox does not yet govern `git`, `lsp`, `repomap`, MCP servers or the
  builder, and there is no network permission. Linux is the enforced shell
  path; macOS Seatbelt is not implemented.
- Cost accounting prices what the catalog prices. An unpriced model leaves the
  per-turn `usd` null and makes the cumulative total unknown rather than
  fabricating a zero. Provider billing/invoice reconciliation is out of scope.
- Write arbitration and the file-tool policy are cooperative boundaries, not
  OS fencing.
- TiDB vector retrieval remains unsupported and falls back to text ranking.

## Thanks

To everyone who reported a false "all approvals allowed", a lost first turn,
a half-created worktree, a false `/doctor` timeout, or a subagent that claimed
more than the host ever saw — each of those became a regression test in this
cycle.

## Full changelog

See [`CHANGELOG.md`](CHANGELOG.md), section `[0.7.0]`.
