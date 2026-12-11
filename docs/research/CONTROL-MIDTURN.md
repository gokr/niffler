# Conversation controls during a turn — what is blocked, and what need not be

Status: **slices 1–2 implemented** (core + `tests/t_controls.nim`); slice 3 was
implemented in `niffler-tui` (retry + "applies to your next turn"). Motivated by
a live complaint: with a turn running, a human could not switch model, change
thinking effort, or grant an extra root; every one of those calls came back
`busy` and the only way forward was to stop the turn and repeat the request.

What actually shipped: `applyLiveControls` (one copy of the validation and
persistence rules, written against the conversation header), called by
`handleSessionCall` and, through a `CoreTools.liveControls` hook, by
`pumpBusyCall`; plus `reconcileLiveControls` at the end of a turn so the store
wins over the copy the turn started with.

Scope: the `session` tool's content-less **control** calls
(docs/WIRE.md "Conversation controls"). Not the turn itself, not the frozen
job-scoping arguments (`toolset`, `profile`, `maxRounds`, …), which are
birth-only by design and stay that way.

## The mechanism, precisely

Three facts, each verified in source, together produce the stall:

1. **One turn owns the runner's thread.** `handleSessionCall` →
   `runTurn` runs the whole loop (LLM round, tool dispatch, next round) inside
   one call frame on the single pump thread (`core/session.nim` main loop).
   Turns never nest within a conversation — that is a load-bearing invariant,
   not an accident.
2. **The refusal is served by a narrow pump.** Because the runner's own call
   subscription is unserviced mid-turn, clients would otherwise wait out their
   deadline and report a hang. `pumpBusyCall` (core/dispatch.nim) drains the
   runner's call subject from every dispatch idle slot and answers
   `code: "busy"` at once. Exactly one operation is excepted: `session
   {stop: true}`, which is served because it needs **no session state at all**
   — it publishes the `__cancel` control and returns.
3. **Control state is applied before the turn and read once.** A control call
   loads the `Session`, mutates it, persists the header (or the
   `grantedroot`/sandbox document), and *then* a turn reads those fields:
   `runTurn(…, entry.modelOverride, …, entry.thinkingEffort, entry.workspace,
   …)`.

So the block is not about *ordering* — a control never takes effect in a turn
that is already running anyway. It is about the runner having exactly one place
to service a call from, and choosing to answer `busy` there.

## What is actually unsafe, and what only looks unsafe

The pump's own docstring gives the reason read-only ops are refused too:
servicing them means **re-entering `handleSessionCall` on the same session
while `runTurn` holds its context** — the state the no-nesting rule protects.
That is a real hazard, and it is worth naming exactly:

- `Session` is an **object (value)**, stored in a `Table[string, Session]` and
  copied into `handleSessionCall`'s local `entry`. The turn ends with
  `sessions[sessionId] = entry`, writing that local copy back. A nested call
  that mutated the table's copy would be **silently undone** by the outer
  writeback.
- A live session does **not** re-read its header: on the next call
  `if sessions.hasKey(sessionId): entry = sessions[sessionId]`. So a change
  written only to the store would never reach the in-memory copy — the store
  and the runner would disagree until the runner restarted.

Both are consequences of the copy-and-writeback shape, not of the controls
themselves. They are also the reason a naive "just serve it in the pump" patch
would appear to work and then lose the change.

Given that, the controls split cleanly in two:

| Control | Needs | Effect of a mid-turn change | Safe? |
|---|---|---|---|
| `title` | header | immediate (display only) | yes |
| `model`, `provider` | header (+ `llm_resolve` pin, which the load path already heals) | next turn | yes |
| `thinking` | header | next turn | yes |
| `approvals` | header | next tool dispatch (the gate reads `approval.approvalMode` per call) | yes |
| `limits` | header | next turn (soft budgets are snapshotted at turn start) | yes |
| `roots` | `grantedroot` doc + header | **between tool calls, by design** | yes |
| `isolation` | header | changes a write-claim boundary | no — keep refused |
| `sandbox` | sandbox doc (CAS) | narrows confinement under a running shell | no — keep refused |
| `cwd` | header + `ev.workspace.opened` | a running turn holds its own workspace | no — keep refused |
| `compact`, `export`, `invoke`, `discovery` | the live message projection | **genuinely** needs the turn's context | no — keep refused |
| content / attachments / `wake` | the turn itself | that is the busy contract | no — unchanged |

Two of these deserve their own paragraph.

**`roots` is the strongest case, because the guarantee already exists.**
[MANUAL.md](../MANUAL.md) promises a grant is "applied between tool calls: a
turn already in flight keeps the set it started with", and that is literally how
it is implemented: the control writes the `grantedroot` document and clears
`ct.nested.rootsKey`, and every dispatch recomputes `workspaceRootsFor` from the
store when the key or the checkout graph moved. The running turn therefore
cannot be retroactively widened *even if* the control is served mid-turn — the
fence re-reads its input per dispatch. Serving it mid-turn is what the design
already anticipated; only the `busy` reply prevents it.

**`model`/`thinking` are safe precisely because they are snapshotted.** A
running turn cannot be affected (its request already carries the old values),
which is the same guarantee the frozen-prefix rule wants: switching models
mid-conversation is a provider-cache miss for the *next* request, never a
reason to rebuild anything. "Recorded now, effective next turn" is the honest
promise, and it is worth saying in the reply rather than implying the running
turn changed.

## The client half, which is worth fixing on its own

`niffler-tui` already knows about this refusal and works around it in exactly
one place: `setConversationApprovalsCmd` retries up to 20 × 100 ms on
`"the conversation is mid-turn"`. `setConversationModelCmd` and the thinking
effort control call once, with no retry, so they surface the failure. That
asymmetry is most of the perceived bug: a control change between turns is
usually applied on the second attempt, but the two the human touches most do
not try again.

A retry is still not a fix for a turn that runs for minutes. Both halves are
worth doing: the server for the six safe controls, the client so that the
remaining refusals (`isolation`, `sandbox`, `cwd`, compaction) wait rather than
fail.

## Proposed slices

**Slice 1 — reconcile, no behavior change (shipped).** Add
`refreshConversationControls(ct, entry, sessionId)`: re-read the control fields
(`providerOverride`, `modelOverride`, `thinkingEffort`, `approvalMode`,
`limits`, `isolationScope`, `sandboxState`) and `grantedRootsFor` from the
header/store at the end of a turn, before `sessions[sessionId] = entry`. This is
a latent correctness fix in its own right (the field docstring for
`grantedRoots` already says the store is authoritative, while the writeback
treats the copy as authoritative), and it is the precondition for slice 2:
without it, a change persisted by any other path is undone in memory.

**Slice 2 — serve the safe controls mid-turn (shipped).** One implementation, two callers
(the anti-mirror rule): extract the validation-and-persist blocks for `title`,
`provider`, `model`, `thinking`, `approvals`, `limits` and `roots` into
`applyLiveControls(ct, sessionId, args): JsonNode`, written against the
conversation **header** (plus the `grantedroot` document) rather than a
`Session`, so it needs no live turn context:

- `handleSessionCall` calls it and copies the readback into `entry` (replacing
  the inline blocks — one copy of the policy, not two);
- `pumpBusyCall` calls it through a `CoreTools` callback field, because
  `dispatch` cannot import `conversation` (see core/notices.nim for the same
  dependency rule and the precedent of moving a rule down to a leaf).

`pumpBusyCall` serves a call only when **every** argument is in the whitelist
and at least one is present; anything else keeps today's `busy` reply, which
also keeps a bare `session {sessionId}` status read refused (the existing
contract in docs/WIRE.md and `tests/t_controls.nim` §6).

**Slice 3 — client (shipped in niffler-tui).** `niffler-tui`: retry model/thinking/roots like approvals
already retries, and show "applies to your next turn" when the reply reports a
deferred application.

## Acceptance

- `tests/t_controls.nim`: a bare status read is still refused mid-turn; a
  control call with only whitelisted keys is answered at once, and the running
  turn's request is unchanged (its `ev.llm` request still carries the old
  model/thinking).
- `tests/t_roots.nim`: a grant issued **mid-turn** is persisted, reported by
  the status readback, and honored by the next dispatch inside the same turn —
  the "between tool calls" promise, tested from the one direction that was
  impossible before.
- `tests/t_agentwake.nim` / `t_controls` unchanged elsewhere: `isolation`,
  `sandbox`, `cwd`, `compact`, `export`, `invoke` must still answer `busy`.

## Deliberate non-goals

- **Letting a running turn adopt a new model or effort per round.** It is a
  different promise (and `resolveTurnConfig` is a bus call per round). If a
  long turn should be retunable *while it runs*, that is its own design, with
  its own cache-effect statement.
- **Turning `busy` into a durable queue.** That is the separate follow-up
  recorded in [STEAL-WAVE-3.md](STEAL-WAVE-3.md) §1 ("Later"), and it belongs
  to human *prompts*, not controls.
- **Serving `compact`/`export`/`invoke` mid-turn.** They read or mutate the live
  projection; the no-nesting rule is protecting exactly this.

## What implementation taught us

Three things the design did not anticipate, each now pinned by a test:

- **The session must be published before the turn runs.** A root grant is
  validated against the tree the conversation is actually in, and the header
  carries `cwd` only when the workspace was explicitly CHOSEN. The mid-turn pump
  therefore needs the live `Session`, not the header — so `handleSessionCall`
  now writes `sessions[sessionId] = entry` before `runTurn` (the end-of-turn
  write stays authoritative). Without this the pump saw no session and kept
  answering `busy`, while a header-derived workspace made a grant for an unborn
  conversation refuse with "that path is already the primary workspace".
- **`reconcileLiveControls` must re-read the store, not the header snapshot.**
  It runs after the turn, so it can heal the one pin the mid-turn path had to
  defer: a model selected while dispatch was denied gets its provider resolved
  there. Treating the writeback copy as authoritative (the old behaviour) would
  have undone every mid-turn change.
- **A control call is not a status call.** The eligibility test is "every
  argument is a live control, at least one present", which keeps a bare
  `session {sessionId}` refused mid-turn — it would reopen the live
  conversation's projection, which is exactly what the no-nesting rule protects.
