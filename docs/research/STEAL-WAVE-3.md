# Harness shelf scan — 2026-12-05

**Recommendation:** fix the notice delivery gap first. Then prototype background Fabric with durable results and cancellation before attempting program resume. Run the DeepSeek provider probe independently; don't change the frozen prefix to fix an unverified provider behavior.

This is an unscheduled research note, not a change to [PLAN.md](../PLAN.md). Window: Nov 21 11:03 to Dec 5 11:03 CET, 2026. First-parent commit subjects were scanned on the configured upstream branches, with patches, design notes, or tests read for the strongest candidates. Counts below are integration-history entries, including merges, not feature counts or release claims. Niffler source baseline: `b0de5d02`. No upstream harnesses were built or run.

## 1. DSH: acknowledge notices only after they are durable

DeepSeek Harness [#9145](https://github.com/deepseek-ai/deepseek-harness/pull/9145) (`da3ba0f245`) fixed a specific loss window: the inbox had removed a batch but the loop died or stopped before `step/start`. Unopened claims are returned in order, unless the user explicitly cleared the queue; a fork does not restore its parent's in-flight claim. This protects both user prompts and producer input (child results, reminders, goal rounds), without trying to replay a step that actually started.

**Niffler already had a smaller version of the same problem — now fixed.** In
[`drainNotices`](../../core/conversation.nim), the agent drain used to request
`peek: false` before `ctxAppend` persisted the notice, and the live push path
marked delivery in [`agent`](../../components/agent/main.nim) as soon as it
published to the runner. Both were "delivered" claims without evidence: a
turn cut off between the publish and the append lost the notice. Both lanes
now only READ the record and carry its durable `noticeId`; the runner folds
each settlement at most once (current projection + canonical history) and
sends `agent_notices {ack}` only after the append committed (`ackedAt`),
which is the same discipline the process outbox already used. Remaining
audit: parent mail rides the same kind and is now acked the same way, but
its producer (`agent_steer`/`agent_ask` queueing) should get its own loss
test. Keep the existing wake budget and append-only context; don't bring over
DSH's event store or turn queue to fix this.

**Gate (landed):** `tests/t_agentnotice.nim` section 4b writes the exact
pre-fix loss state (a record with `deliveredAt` and no ack), proves the next
turn folds it once and acks it, and section 3 proves reading never consumes;
`tests/t_agentwake.nim` pins that the mid-turn (steer) lane acks only after
its append.

**Later:** an opt-in durable queue for human follow-ups has independent evidence: Pi [#12708](https://github.com/earendil-works/pi/pull/12708) closes a two-prompt startup race; OpenCode `c8bf9d582` keeps queued prompts parked while restart resumes an old turn; Codex `50372d4b2` and `32370a6b9` keep client IDs through recovery and history. This does not justify removing Niffler's intentional `busy` from nested calls. Start with one owner, one stable submission ID, stop-current versus clear-pending, and no nested turns.

## 2. OpenCode: separate background settlement from execution resume

OpenCode [#68045](https://github.com/anomalyco/opencode/pull/68045) (`c46c0624b`) introduces durable tool phases; [#68172](https://github.com/anomalyco/opencode/pull/68172) (`ddc8d17e5`) resumes compatible suspended Code Mode snapshots with the same job ID. These are not blanket crash replay: planned handoff, compatible checkpoints, and unknown/lost work are distinct. Follow-ups clean up inner work on loss/cancel (`fac8dab7a`), fire the before hook only once across resume (`158101efe`), wait for child background work (`c8581e7c4`), and wake an idle session when resume fails (`b6dd1d3f3`). Pi Fabric's standalone daemon and SQLite WAL work (`d45e2ff7`, `d31f39fb` in **pi-fabric**, not Pi CLI) reinforces that detached execution needs a clear owner, not that Niffler needs another daemon architecture.

Niffler already records tool attempts and live `x-harness.replay` declarations (#143); an attempt is not a result or proof that replay is safe. [`fabric`](../../components/fabric/fabric.nim) still runs a foreground guest with a five-minute ceiling, and only `finish()` reaches the transcript. Start with an explicitly opted-in, read-only background run for one local use case. Give it a durable run ID, terminal result or explicit interrupted/unknown status, bounded progress, cancellation, and a settlement notice through the repaired delivery path. Use existing component ownership and dispatch checks; never make writes replayable from the `effect` flag alone. A later slice can journal admitted replay-safe calls and reuse settled results rather than rerunning the whole guest blindly.

**Gate:** one t29-style fan-out completes while the conversation is free; stop and restart cases yield one terminal record/notice, no leaked guest, no write replay, and no change to the request prefix. Do not copy VM snapshots, durable PTYs, or live worker handoffs without a measured need.

**Small parallel fixes:** OpenCode [#68053](https://github.com/anomalyco/opencode/pull/68053) stops resending a cut-off MCP call. Niffler's [`callTool`](../../components/mcp-bridge/operations.go) already sends once at the bridge level; test that contract through the actual SDK transport and distinguish not-dispatched from reply-lost/outcome-unknown. [#68086](https://github.com/anomalyco/opencode/pull/68086), Qwen `a5120fd88`, and Codex `902eb4c08` converge on compact deferred names. Niffler already has `discover`/`invoke`; test names-only routing and on-demand typed declarations for Fabric, not a new tool catalog. Compare tokens **and** successful tool selection against existing discovery hints.

## 3. Pi: verify provider behavior at the wire, ship useful notices in the client

Pi `f9570df6c` reports live Chat Completions probes: first-party DeepSeek Flash honored a later `system` message in history and kept the cached prefix; V4 Pro moved it to the leading system prompt. Pi uses the model's `system_prompt_update` capability. Niffler already appends runtime notices as user/tool history, so this is not a reason to start emitting late system messages. Add a request-shape fixture and a dated first-party Flash/Pro probe if we plan to use such messages. Keep the Synthetic gateway lane separate; it is not evidence about the first-party API. Pi's other small provider fixes (`e67240c1f` SSE retry, `32c7f6d7b` false overflow matches, `5531da4d6` Google thought signatures) are good inputs for narrow regression fixtures, not a blanket retry policy.

Pi CLI now shows transcript notices by default (`cba14324c`); its separate p4 client adds monotonic read marks and distinguishes failed, unread, working and idle (`af18c619b`). DSH `8b04316918` collapses a Code Mode call, its source, and subcalls into one row, preserving interruption/failure on the folded row. Maki `709c6369` shows live subagent activity inline and replaces it with the result. For **niffler-tui**, start with an obvious terminal settlement/error and an expandable program/agent row with stable identity. Consume existing session events and durable results; do not generate model-visible progress messages just to feed a UI. Test reconnect, live-to-settled replacement, and an error while the row is folded. Pi's extension usage receipt (`49e0b0065`) and CodeWhale `da4006847` support a later accounting slice after attribution is verified.

## What not to prioritize

- **DSH cold SQLite archives** (`9d2a72ff0f`) are real, but only for its SQLite provider. Upstream reports 58.5% smaller than hot SQLite on its corpus, with a 3.51s worst first cold open. Profile Niffler's DB, WAL and spills first; don't duplicate storage semantics across SQLite/TiDB on this evidence alone.
- **Repeat-call warnings:** DSH `3a0d5f0d0b` learned that a successful wait observes changing state; failed/denied waits do not break a repeat chain. Use that distinction if we build a guard. Niffler already pushes settlement, so don't promote polling as the normal flow.
- **MiMo-Code `a2ad358a`** is a useful compaction fixture: the candidate summary itself can overflow; it drops replay of the triggering input and uses an anchored fallback. Test Niffler's existing bounded overflow recovery before adding policy. Maki `4ed20ce9`/`64120c9e` suggest a more targeted benchmark of a bash-result hint for commands exactly replaceable by file tools; don't rewrite or silently substitute commands.
- **Goals, evidence, tool-attempt plumbing:** Niffler already landed durable goals (#252), host-evidence adjudication (#260), and attempt/replay declarations (#251). Harden the seams and test the gaps above rather than proposing them again.

## Shelf inventory

All 20 origins fetched; 16 working trees fast-forwarded, three had no change, and `OpenHands-python` was intentionally left at its historical checkout (its origin ref was refreshed). The active OpenHands copy was updated separately; its pre-existing `.opentrace/` directory was untouched. The October research pins in older notes still identify the code those notes read.

| Checkout | HEAD | Window entries | Signal from the first-pass scan |
|---|---|---:|---|
| aider | `5dc9490bb3` | 0 | No delta. |
| CodeWhale | `8df76dd3f0` | 972 | Durable journal append; per-role and per-model cache/cost reporting. |
| codex | `3ce8141ab3` | 725 | Stable client turn IDs; goal tools on demand; compact deferred namespaces. |
| deepseek-harness | `841f76d3c5` | 187 | Inbox recovery, repeat-wait exclusions, tool folds, cold SQLite. |
| DeepSeek-Reasonix | `e81658de81` | 0 | Advanced, but not within the window. |
| gemini-cli | `8ba1fdb293` | 13 | ACP `session/close` capability and implementation (`e98c23e`). |
| hermes-agent | `9e6a2a36d2` | 6152 | Guard bulk deletion of chats with live work; don't retry connected cron calls after timeout (`96ad27954e`, `be140eda91`). |
| kimi-cli | `9ab1286b8f` | 0 | No delta. |
| maki | `c840e4a8e0` | 193 | Live subagent cards, actionable validation and targeted shell hints. |
| MiMo-Code | `08a2313edb` | 16 | Summary-overflow fallback and less duplicate input replay. |
| octofriend | `49b0db6aec` | 7 | File-watcher create and edit fixes; no top-priority architectural borrow. |
| opencode | `5b2875caf8` | 962 | Durable tools/Code Mode, explicit settlement and handoff, no ambiguous MCP resend. |
| OpenHands | `4788dd6fe6` | 160 | Automation event-picker UX, shutdown restart suppression, accessible hook labels. |
| OpenHands-python | `1193de884f` | 0 | Historical copy; active upstream counted once above. |
| pi | `800bd82733` | 2090 | CLI queue/provider fixes; separate Durable/p4 work on worker lifecycle and session marks. |
| pi_agent_rust | `a396588b8e` | 303 | Restore saved planning restrictions and ownership during session recovery (`7e0ca897e`, `e9349f07c`). |
| pi-fabric | `f74922d4bc` | 57 | Shared daemon, durable SQLite, warm execution performance work. |
| pi-hashline-edit-pro | `aae35f5e7f` | 2 | Documents CJK identifier-isolation tradeoff; no broad new edit mechanism. |
| plandex | `e2d772072e` | 0 | No delta. |
| qwen-code | `8214ddb9b3` | 630 | Names-only deferred tools, cross-session search and read-only session inspection. |
