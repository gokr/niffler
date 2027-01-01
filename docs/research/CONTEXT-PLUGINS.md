# Long conversations: find the evidence, keep the working set small

Design record. Items 1–4 shipped: exchange lookup, warning-time stub savings,
bounded checkpoint history ([manual](../MANUAL.md#context-window)) and
model-assisted release hints (`context_release`, below). Of the discovery work
below, Proposals A (frozen prompt hints for goal/recall/repomap), B
(`niffler-tools` skill section) and C1–C2 (discover searches the hint and the
component name; approximate fallback when exact word-AND finds nothing) are
implemented; C3 (`x-harness.keywords` — the mechanism is in, no component
declares one yet) and Proposal D (description hygiene) remain open.

Baseline: Niffler `3c23c3c7`, billion-context
`5c8061b8b`, magic-context `3417173f1`. This replaces the first ranking.

## What the user should notice

Imagine asking, three compactions later, “Which test failed, what was the
exact command, and what fixed it?” The current summary may say only that
all tests now pass. Niffler should be able to open the original exchange,
quote the failure and distinguish it from the later successful run. It
should not have to repeat the test, remember every log in the prompt, or
turn a temporary failure into permanent repository memory.

Think of the stored transcript as the **notebook**, the model request as the
**desk**, and durable memory as the **repo handbook**. The first improvement
is a better way to look things up in the notebook. The second is a way to
see what's taking up the desk. Neither needs a new model.

## What is actually worth copying

These are context integrations, not simply MCP tool servers. They need a
place to change what goes to the model. Niffler already owns that place.

| Inspiration | Useful behavior | Niffler shortcut |
|---|---|---|
| billion-context | The agent can locate a piece of folded history and reopen it. The same rules decide what can be recommended and what can actually be folded. | Use existing message IDs and call IDs. Return a small excerpt as a tool result, not a rewrite of earlier messages. |
| magic-context | The agent can tell how much old material is removable. Older episodes can be shown at different levels of detail. | Measure savings with the runner's actual rules. Offer a title, an existing summary and original evidence on demand instead of generating four summaries. |

BC's working model writes summaries for ranges; it can later summarize
blocks of summaries. MC's separate historian works ahead, with rendering
changes deferred to selected requests. Neither implies free cache hits:
changing earlier bytes can lose cache reuse from there onward. BC's paper
reports a cache-read share for its workload, not a Niffler prediction.

## First: open the exchange (small, recall only)

**Observed on this conversation.** A session search for `unit-projection`
found an assistant tool call ending `:003805` via its arguments. Opening
the canonical ref returned `text: "", bytes: 0`. The earlier assistant
message `:003699` also returned zero bytes, while the tool output `:003700`
returned 2,558 bytes. Search indexes more than the `content` string that
`components/recall/main.nim` reads in `resolveRef`. This is a retrieval
problem, not evidence that the store lost the command.

Extend the existing on-demand `context_recall` with a proposed
`mode: "exchange"` taking one canonical hit. No change to `full` or `match`.

- Start with the injected session only. Fetch a small bounded neighborhood
  via the existing store API. Match calls to results by call ID within the
  group, never by assuming the next row is the result. For a multi-call
  anchor list choices; a result anchor selects just its own call.
- Return readable text plus structured refs: tool name, bounded argument
  excerpt, result excerpt and source IDs. Show a separate spill link only
  when available. Do not fetch a large capture automatically. Exclude
  reasoning and private harness fields; treat history as data, never actions.
- Cap both work and output (trial: 12 nearby records, 4 KiB total rendered
  excerpt). Mark partial results and offer paging. A missing pair is not a
  failed command. Follow-up discussion is evidence, not proof of causation.
- Test in `tests/t_recall.nim`: empty assistant content, parallel calls with
  reversed replies, interrupted group, absent spill, oversized arguments,
  foreign session and a hit outside the active prompt. Verify the model sees
  the excerpt, not just machine fields. No extra work on ordinary turns.

## Next: browse past summaries (medium, only if lookup needs it)

A live read of `#ck3` returned **superseded** at generation 4. The runner
replaces one `context_projection` with a revision-checked put. The original
messages remain searchable, but the old summary itself is not a permanent
bookmark. This matters when you remember the phase but not a search word.

Keep one active checkpoint. Before replacing it, optionally archive just the
**previous committed** summary, generation and coverage under a deterministic
session/generation key. Never archive an uncommitted candidate. A retry can
safely find the same copy; the active projection remains authoritative. If
archiving fails, continue context recovery and report gaps honestly. Never
promise backfill of missing generations. Bound retention and include archive
cleanup in conversation deletion before shipping.

Let recall list a page of generations, with a short preview from existing
fields, then open a selected summary. Label these **snapshots**, not disjoint
chapters: a checkpoint may absorb the preceding one or summarize the middle
of a long tool turn. Don't infer exact membership from two endpoints. For
exact evidence use exchange lookup. Test restart, conflicting commits,
deletion and superseded refs. No archive enters the prompt automatically.

## In parallel: show reclaimable space before adding controls

At an existing warning or reduction boundary, have the session runner price
candidate replacements without applying them. Share a pure selection and
rendering helper with `stubResults` and pruning, not a second heuristic in
the UI. Respect recent protection and tool declarations, subtract notice
cost and count overlapping savings only once. Report stale reads separately
from still-valid results that would be cheap to obtain again.

Example, not a measurement: “About 18k tokens could be freed: 5k outdated
reads, 13k repeatable results.” Add optional estimates to the context event;
if persisted for `context_status`, label the sample's age and generation.
A missing sample means unknown, not zero. No prompt reminder or polling.
Test predicted vs actual savings on the same projection, including no-ops.

Only if useful, offer an opt-in **done with these results** hint. Accept
only eligible result IDs, recheck at an existing reduction boundary and use
as a preference within the existing rung. No arbitrary deletes, no early
spending of valid reads, no dependency on the model responding. A warning
alone is not a reason to rewrite history. Never wait for hints to make a
request fit the current model.

## What would change the priorities

- Replay long sessions with known answers: command, error, correction and
  source IDs. Compare exact answers, tool calls, re-runs and bytes returned
  with plain search versus exchange lookup. Add snapshot browsing only if
  missing search terms still cause failures. Measure cache reads separately
  from total input and count auxiliary model calls too.
- Calibration is **not** refusal-only: `runTurn` updates `p.calib` from
  successful usage, resume seeds it and model changes reset it. Measure
  prediction error before maintaining provider tables. `components/compaction/pack.nim`
  already groups inputs into bounded calls; transport pages aren't LLM chunks.
- If pauses dominate, measure compaction latency before running a historian.
  Speculation adds wasted calls, cancellation and staleness checks (goal,
  model, retained tail and budget, not just the covered digest). Don't block
  the Nim idle hook or add a second writer to the session.
- Keep memory separate. Don't auto-share facts between forks based on a
  common first commit, or promote summaries to verified facts. No new proxy,
  database, embedding service or background agent is required for this plan.

## Sources

- `~/git/harnesses/billion-context`: `docs/architecture/kernel.md`,
  `docs/architecture/pipeline.md`, `docs/architecture/fastpaths.md`,
  `docs/technical-notes.md` (rejected-request token measurements, fork
  recovery), `paper/model-driven-incremental-hierarchical-compression-…md`
  (§3.2 blocks/tiers, §3.4 growth-gated nudge, §3.6 increments, §3.7
  model-driven), `kernel/src/{nudge-text,recommend,compress-tools}.ts`.
- `~/git/harnesses/magic-context`: `ARCHITECTURE.md` (transform pass, taxonomy,
  `m[0]`/`m[1]`), `STRUCTURE.md`, `docs/architecture/{historian,nudges,reclaim,
  calibration,memory-and-search,dreamer}.md`, `CONFIGURATION.md` (execute
  threshold, history budget), `README.md`.


## Item 4: model-assisted release hints (shipped)

Roadmap item 4 lets the model state what it no longer expects to need. The
runner stays the only authority over the projection. Implemented as designed,
with two amendments forced by the implementation: the model names results by
the `tool_call_id` it actually sees (`callIds`), not by canonical message ids,
and the stub body names the reason so the projection record must persist the
kind (`PruneRec.kind`, replayed byte-identically on resume).

**The observation.** The deterministic rungs know a read is stale (a later
write touched the path) and a result is repeatable (the tool declared
`x-harness.derivable`). They cannot know "I already extracted the lines I need
from this grep" — the model does, and telling the harness is the one piece of
context management the runner cannot derive.

**The tool.** One new on-demand tool on `recall`, beside `context_recall`:

```
context_release {refs: [ {source: "canonical", id: "conv-…:000090"}, … ]}
  → {"accepted": [...], "refused": [{id, reason}], "note": "preferences
     recorded; results are elided only when context is reduced"}
```

It never edits the projection and never changes the prefix: its own call and
reply are ordinary appended history. It needs **no new store kind** — the
hints are read back out of the projection's canonical tool calls when the
runner needs them, the same derive-from-history rule the goal block and the
memory-review prompt already follow. That makes hints survive a runner restart
and vanish naturally once compaction absorbs the messages that carried them.

Core keeps no tool name: the schema declares the mechanism, mirroring
`x-harness.derivable` / `x-harness.writes`:

```json
"x-harness": {"onDemand": true, "runner": true, "sessionId": true,
              "effect": "read", "releaseHints": {"field": "refs"}}
```

**What the runner does with one.** At the `trimAt` admission (where stale
stub and prune already run), it re-validates every referenced id. A result
qualifies only if it is a canonical `tool` message of this session, still in
the projection, outside the `stubProtectRecent` window, produced by a tool
whose schema is not write-effect, not already stubbed/pruned, and replacing it
strictly reduces bytes. Anything else is ignored with an event — never an
error, never a failed turn.

Eligibility lives in the existing selection iterator `stubCandidates`, as a
third case beside `stale` and `derivable`, and the replacement is the existing
`applyStub` — same one-line stub, same `context_recall` ref, same recovery and
pairing guarantees as tiers 1–2.

**Where it sits in the ladder.** Released results are given up *before* the
compactor runs and after the stale repair: the model already said they are not
needed, so spending a summarizer call on them would be waste. Announced by the
existing `reset:prune` event with a `released` count. Hints are deliberately
not applied at the warning line: saying "done with this" mid-task is a
hypothesis, and stripping content the moment it is said would let the model
rewrite its own working set. The threshold is where space is actually needed.
`reclaimable` grows a third bucket (`releasedTokens`, `releasedResults`) so the
warning sample shows what the model already marked surplus. A declared core
setting (`core.releaseHints` / `NIF_RELEASE_HINTS=0`) disables both the tool
and the tier, like `stubDerivable`.

**Tests.** Pure: protection window, write-effect exclusion, idempotence, the
`reclaimable` bucket, no mutation on the call itself. Contract: release →
`trimAt` → released results stubbed and `reset:prune` counted, canonical and
recall still resolve, refusals for recent/foreign/unknown/write ids, hint
survives a restart, a compaction that absorbs the hint messages errors
nothing, kill switch is a no-op. Cache: proof an ordinary turn carrying hints
rebuilds no prefix.

**Size.** One tool on `recall`, one schema flag, one case in `stubCandidates`,
one field in `reclaimable`, one setting, docs and the tests above. No new
component, store kind, background process or model call.

**The trade-off to measure.** It pays off only if the model uses it well. Over-
releasing costs a `context_recall`, not lost work — that is what makes the
design safe — but if `reclaimable` samples from real long sessions show almost
nothing releasable at warning time, the deterministic rungs suffice and the tier
should stay off.

## Four and the comparison

With item 4 in place Niffler reaches practical feature parity on the
model-helping-manage-context loop, while staying smaller. It would still trail
both projects on work that happens *before* the window is full, and on
multi-fidelity summaries.

| Capability | billion-context | magic-context | Niffler (items 1–4) |
|---|---|---|---|
| Model marks content as surplus | `compress` names ranges to fold | `ctx_reduce` marks tags; drops queued | `context_release` names tool-result ids; runner re-validates and applies at reduction |
| Recover originals | `decompress` range or to file | `ctx_expand` from raw source | `context_recall` full/match/search + `exchange` (call+result pairs) |
| Search old history | `search_context` | `ctx_search` (memory, history, commits, notes) | `context_recall` search (session or all) + `memory_search` |
| Browse compressed history | block map in `acp_status` | compartments with tiers | `context_recall` history: current + 8 prior checkpoint snapshots |
| Reclaimable-space awareness | nudge lists candidate ranges with sizes | `{U,T}` bands, sidebar | `reclaimable` on warning / `context_status` (+ released bucket) |
| Reversible by construction | block deactivated, restorable | every drop has `ctx_expand` | canonical history immutable; every rung leaves a resolving ref |
| Automated summarization | model-driven, in-turn, **3-tier blocks** | **background historian**, 4-tier importance-decayed compartments | one structured checkpoint, replaceable compactor, synchronous at pressure/manual, short snapshot history |
| Proactive nudging of the model | injected nudge with candidate list | `<system-reminder>` on tool output; auto-search hints | none — the frozen prompt hint + `discover` teach the lever |
| Background maintenance | none | **dreamer**: verify/curate/classify memories, hidden sessions, leases | none; `memory_review_prompt` asks the model to write facts after compaction |
| Token accounting | refusal split parsed, headroom armed | per-kind ratios (system/tools/prose) + family fallback | chars/4 + one calibrated offset learned from responses and refusals |
| Memory | out of kernel scope | categories, mutation log, dreamer curation | subject keys + revisions/audit trail, scopes, volatility staleness, fail-closed writes |
| Pressure posture | retry with capped completion | refuse a turn at provider-proven 95% with nothing folded | clamp reply budget, deterministic ladder, two bounded overflow attempts |
| Integration shape | HTTP proxy / host plugin, 4 wire protocols | in-host transform pass + Rust module | **is the harness**: one runner owns loop, tools, store |

**Where the gap closes.** Before item 4 Niffler had no model-initiated
reduction — every reduction was the runner's decision. The hint supplies the
one thing the harness cannot derive, and lands earlier in the ladder than
BC/MC usually apply reductions (stale stub → released stub → compaction →
derivable stub → trim), spending no model call and never rewriting history on
its own.

**Where Niffler still trails.**

1. **No proactively generated summaries** — BC folds increments continuously,
   MC's historian summarizes off the critical path; Niffler's compaction still
   runs synchronously at pressure (or `/compact`). Roadmap item 5.
2. **No multi-fidelity summaries** — BC tiers 1→2→3, MC's four paraphrase
   tiers with decay; Niffler has one checkpoint per generation, readable by
   generation but always at full detail.
3. **No model-facing pressure instrument** — BC nudges with candidate ranges,
   MC appends reminders to tool output. Niffler measures reclaimable space and
   surfaces it to status/events, not into the turn.
4. **No background memory curation** — no dreamer-equivalent verify/merge.
5. **Smaller accounting refinements** — per-kind calibration seeds; shared
   memory identity across clones/forks.

**Where Niffler is ahead.** Safety and auditability (canonical history never
changes; every rung leaves a resolving ref; the runner re-validates the model's
intent before acting). No extra moving parts (no proxy, wire adapters,
transform pass, historian/dreamer processes, new database or embedding service,
leases — the same components carry the feature). Generic classification from
tool declarations rather than hardcoded tool lists. Memory discipline (revision
history with audit trail, staleness ranked not deleted). A simpler summary
model (one structured checkpoint plus an authoritative objective record).

**Verdict.** Versus billion-context: the same core loop (model-guided marking,
reversible elision, search, status) with a safer, simpler implementation, plus
memory and multi-conversation tooling BC does not touch; BC stays ahead on
incremental tiered summarization and cache-tuning. Versus magic-context: covers
the agent-driven half and the observability half with better guarantees, but
remains the simpler system — no historian, dreamer, decay rendering, per-kind
calibration or model-facing nudges. Neither project's feature set is out of
reach; their operating model — continuous background maintenance and
multi-level summaries — is still intentionally left out. Whether to adopt any
of it is empirical: measure compaction latency and checkpoint drift in long
real conversations first. Item 5 (background compaction candidate) is the
smallest step in that direction.

## Making the existing components actually used

Item 4 is only useful if the model knows the levers exist. That raises a
separate question: which of the harness's existing context components does a
conversation actually reach for, and what in the prompt makes it do so?

**What the prompt currently says.** `components/systemprompt/baseprompt.txt`
is 22 lines and mentions none of goal, memory, recall, repomap or context
status. `systemprompt` renders three slots (`tool_usage`, `efficient_tools`,
`after_instructions`) that components fill through the hidden `prompt_hint`
tool — and exactly one component registers one: `memory` (one line in
`after_instructions`). `goal`, `recall` and `repomap` register nothing.
On-demand tools stay out of the frozen direct set, so without a hint they are
discovered only through `discover` (whose summaries come from tool
descriptions) or the `niffler-tools` skill — and that skill lists
`context_status` and the rest of "core operations" but does not mention `goal`,
`repomap`, `context_recall` or `memory_*` at all.

**Consequence for goal specifically.** `goal_set`/`goal_update`/`goal_status`
are on-demand tools with long descriptions; nothing in the system prompt or the
bundled skills names them. A conversation therefore only sets a goal if the
model happens to run `discover` over the `goal` component or a human drives it.
That is most likely why goal looks unused: it is not broken, it is
unadvertised. The mechanism it depends on — the runner appending the record to
history when its revision changes, and restating it verbatim after
compaction/trim — is in place and tested.

**The cheap fix: register the hints the memory component already registers.**
Per component, one frozen line in `after_instructions` (or a new `context`
slot), registered once via `prompt_hint`, the same way memory's line works and
for the same reason: it enters the frozen prompt template only, costs nothing
per turn, and never rewrites a live conversation's prefix.

| Component | One-line hint (sketch) |
|---|---|
| goal | "When the user states a multi-step objective or acceptance criteria, record it with `goal_set` so it survives compaction; `goal_status` re-reads the authoritative text." |
| recall | "Before re-running a command or re-reading a file that compaction may have dropped, use `context_recall` (search, exchange, history) to recover the original; every prune/stub notice names its ref." |
| memory | already present |
| repomap | "Call `repo_map` for a ranked map of the workspace before broad exploration; an auto-appended map, when present, is a snapshot from conversation start." |
| context_status | "At high context usage, `context_status` shows pressure and estimated reclaimable space." |

**A second, cheaper lever: the `niffler-tools` skill.** It is the map the model
is told to consult ("For Niffler questions, load the niffler-harness skill";
`niffler-tools` is its sibling). Adding a short "Context and durable state"
section naming goal, memory, recall, repomap and context_status — one line
each, the same shape as the existing "Durable state" and "Context economy"
sections — is a docs-only change that costs nothing in the prefix.

**What to be careful about.** Do not put volatile facts into the frozen
prefix: hints are static capability text, not state (the goal record, memory
recall block, repo map and context events all enter as appended history, which
is why they are legal under the prefix invariant). Do not let hints grow into a
second system prompt — each component gets one line. And do not add a hint for
a component that may be absent: `prompt_hint` registrations come from the
component itself, so a harness without `goal` simply has no goal line.

**Order.** (1) the docs-only `niffler-tools` skill update, (2) the per-component
frozen hints for goal and recall (and repomap), (3) measure whether goal is then
used — a simple check on `goal` store records across conversations. Item 4's
release tool would register its own hint in the same place when built.


## Discovery: how a component gets used at all

The item-4 loop only pays off if the model knows the lever exists. That is a
separate question from the context machinery: which of the harness's existing
components does a conversation actually reach for, and what in the prompt makes
it do so?

### What the audit found (measured on the live harness)

`discover` with no arguments returns 33 components; `discover {component}` shows
what each exposes. Three observations:

1. **On-demand is the norm, and nothing announces it.** Almost every capability
   tool is `onDemand` and therefore out of the frozen direct set. Only
   `edit` (read/edit/replace_across/write), `grep`, `bash` and a handful of core
   tools are direct. For the rest — `goal_*`, `memory_*`, `context_recall`,
   `context_release`, `repo_map`, `context_status`, `git_*`, `lsp`,
   `skill_load`, `plugin_search`, `agent_*`, `fabric`, `process_*`, `config_*`,
   `model_*`, `locks` — the model must know they exist to look them up.
2. **`discover`'s query is strict word-AND over name + description.** It matches
   when *every* query word appears, anywhere, in one tool's name or
   description. That is exact but brittle for natural-language questions
   ("recover old history" → 0 hits; "context management" → 0 hits), and it does
   not look at `x-harness.hint`, component names other than an exact match, or
   synonyms. It is improved by `x-harness.hint` for the registry line, but the
   *search* still ignores hints.
3. **Only one component registers a `prompt_hint`.** `components/systemprompt`
   renders three slots (`tool_usage`, `efficient_tools`, `after_instructions`)
   through the hidden `prompt_hint` tool — and `memory` is the only component
   that pushes one line into `after_instructions` (its durable-memory
   instruction). `goal`, `recall`, `repomap`, `config`, `locks`, `processes`
   and `context_status` register nothing. `baseprompt.txt` is 22 lines and
   names none of them. The `niffler-tools` skill — the map the model is told to
   consult — lists `context_status` under "core operations" but never mentions
   `goal_*`, `context_recall`, `context_release`, `repo_map` or `memory_*`.

**Consequence for `goal` specifically.** The component works (record, revision
history, runner append, compactor citation, tests) but nothing in a
conversation's prompt or skills says it exists. It is reachable only if the
model happens to run `discover` over that component. That is the most likely
reason it looks unused — not a defect in the machinery.

### Proposal A — per-component frozen one-line hints (shipped)

The mechanism already exists: `prompt_hint` registers a static fragment into a
named slot, rendered into the frozen prompt template for conversations started
after registration, never rewriting a live prefix. Add one line per component,
registered by the component itself from its idle seam (the pattern `memory`
uses, including the retry-safe optional-systemprompt handling).

| Component | Proposed line (one sentence, static capability text only) |
|---|---|
| goal | "When the user states a multi-step objective, a constraint, or acceptance criteria, record it with `goal_set`/`goal_update`; `goal_status` re-reads the authoritative text after compaction." |
| recall | "Before re-running a command or re-reading a file that compaction may have dropped, use `context_recall` (`search`, `exchange`, `history`) to recover the original; every prune/stub notice names its ref. `context_release` records results you no longer need." |
| repomap | "Call `repo_map` for a ranked map of the workspace before broad exploration; an auto-appended map is a snapshot from conversation start." |
| config | "Settings are declared domains: `config_list` / `config_get` / `config_patch`; never hand-edit provider or component config documents." |
| processes | "Long-running commands go through `process_start`; poll with `process_poll`, and `process_list` to see what is still running." |
| context_status | "At high context usage, `context_status` shows pressure and the last reclaimable-space estimate." |

Rules to keep: one sentence per component, static text only (no volatile state
— the goal record, memory recall block, repo map and context events already
enter as appended history, which is why they are legal under the frozen-prefix
invariant); never add a line for a component that may be absent, because the
component registers its own hint so an absent component simply has no line.

### Proposal B — a "Context and durable state" section in `niffler-tools` (shipped)

Docs-only, zero prefix cost, and the fastest to land: `skills/niffler-tools/SKILL.md`
already has "Durable state" and "Context economy" sections. Add a short section
naming, one line each: `goal_set`/`goal_status` (the durable objective),
`memory_search`/`memory_remember` (facts across conversations),
`context_recall` and `context_release` (recovered history and release hints),
`repo_map` (orientation), `context_status` (pressure and reclaimable space).
The skill is loaded on demand, so this costs nothing until the model asks for
Niffler tool guidance.

### Proposal C — make `discover` tolerate natural language (C1–C2 shipped, C3 mechanism only)

Three small changes inside `core/catalog.nim`, all keeping the search
deterministic:

1. **Search the hint as well as the description**, and include the component
   name in a tool's haystack (today a tool matches the component name only when
   the query exactly equals the component name). A declared `x-harness.hint` is
   already the routing sentence — it should be searchable, not just displayed.
2. **Two-tier matching instead of all-or-nothing.** Keep word-AND as the
   primary ranking; when it returns nothing, fall back to "any word matches",
   ranked by how many query words hit, and mark the reply `approximate: true`
   with the same corrective line. That reproduces the current behaviour for
   precise queries and turns the empty-result dead end into a ranked list.
3. **Optional `x-harness.keywords`: [..] on a tool.** A component can list the
   words a model is likely to search with (`history`, `recover`, `summary`),
   they join the haystack, and they are never shown. This is the same pattern
   as `derivable`/`releaseHints`: the component declares, the catalog matches,
   core names no tool.

A larger option, not proposed yet: an embedding-backed `discover` query (the
`local-embed` component exists). It would need a cached index over the catalog
and a stability rule for results, so it is a later step — the three changes
above are enough to make the on-demand surface reachable.

### Proposal D — tool-description hygiene

The audit shows the descriptions are mostly good "when to use" text, and the
gaps are concentrated in a few places:

- `goal_clear` describes the human decision well but a model reading only the
  list sees a `goal_*` tool it must never call casually; `goal_set`'s
  description should be the one the registry hints (it is).
- `context_status` and `context_recall` are long; their first sentence is the
  routing line — keep the routing sentence first (some do, `catalog`'s is
  "Inspect the component catalog (list = LLM toolset)", which is short but
  says nothing about *when*).
- For components with many tools (fleet, mcp servers, git), a declared
  `x-harness.hint` per tool is the routing signal; `git` already does this for
  its merge/worktree/commit family — the same treatment for `fleet_*` and the
  MCP bridge's generated descriptions would help.

### Order

1. Proposal A for goal, recall, repomap (three `prompt_hint` registrations).
2. Proposal B (skill section).
3. Proposal C (discover search: hint + component name, then the approximate
   fallback; `x-harness.keywords` last).
4. Then measure: does `goal` get used (count `goal` store records across
   conversations), and does `discover` with natural-language queries return
   useful hits?
