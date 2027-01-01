---
name: niffler-tools
description: When-to-use guidance for every Niffler core component and tool — which tool fits which job, what stays in bash, and how progressive discovery works. Load when unsure whether a dedicated Niffler tool exists for a task, before hand-rolling an integration in bash, or when choosing between read/files/grep, edit/write, agent_run/fabric, or the self-extension path. The expert advisory peer embeds this skill verbatim in its knowledge prefix.
---

# Niffler core tools — when to use what

Niffler is a self-extending harness. Many capabilities are NOT in the direct
toolset: they are **on-demand tools** reachable only via `discover` + `invoke`.
The stock direct set is `bash`, `read`, `edit`, `write`, `replace_across`,
`grep`, `discover`, `invoke`; `agent_run` is on demand.
The cardinal rule: **before hand-rolling a job in bash, ask whether a Niffler
component already does it** — `discover` (query, or `component` for one
component, or `tools` alone to look names up across every component) lists
live components and tools outside the fixed direct set;
`invoke` calls a discovered tool with its documented arguments. If a registry
page has `hasMore`, continue with `discover {after: "<nextAfter>"}`. Query
keywords all must match; use fewer words when nothing matches.

## File tools (direct)

- `read` — one file (`path`) OR up to 12 files/ranges in one call
  (`reads`: `{path, offset?, limit?}` items). Prefer one shape; both remain
  accepted with existing union/deduplication. Batch related reads; cut
  tool round trips when inspecting several files at once.
- `read` on an IMAGE — a PNG/JPEG/GIF/WebP/BMP path (recognized by its
  bytes, not its extension) comes back as the image itself plus a caption
  naming file, format, size and dimensions, so a screenshot, a rendered
  chart or a visual diff can actually be looked at instead of guessed
  from text. Use it after anything that produces an image (a browser test,
  a plot, `make` docs), and shrink a capture over ~3.5MB first rather than
  expecting a resize: an over-limit image is reported, never downscaled.
- `write` — atomic whole-file write (create or overwrite). Use for new files
  or full rewrites.
- `edit` — surgical change: unique `old_string` → `new_string` per edit,
  `replace_all` for repeated replacements, a guarded fallback cascade when
  the exact string is ambiguous. Use edit for small precise changes, write
  for whole files.
- `replace_across` — DIRECT identical literal replacements across the union
  of explicit `paths` and/or `glob`; rules run in order, every occurrence is
  replaced, no pre-read required. Use `edit` for contextual changes.
- `undo_last_edit` — approval-gated revert of the last edit mutation.
  ON-DEMAND: discover + invoke; the first mutation result points to it.

Never use `cat`, `sed -i` or `python -c` instead of read/edit/write for
ordinary file operations. A genuine scripted codemod or simple loop still
belongs in bash; identical literal substitutions belong in replace_across.

## Search

- `grep` — ripgrep-backed content search returning path:line:match,
  .gitignore-aware, no shell quoting needed. DIRECT: narrow with path/glob —
  broad patterns are capped.
- `files` — sorted file listing by path/glob. The listing tool.
  ON-DEMAND: discover + invoke. `files` lists, `grep` searches contents.
  Shell `grep -rn` is the anti-pattern: slower, respects nothing, floods
  the transcript.

## Git (read-only, on-demand)

- `git_status`, `git_diff`, `git_log`, `git_show`, `git_blame` — fixed-argv,
  approval-free reads. ON-DEMAND: discover + invoke.
- Mutations (commit, push, checkout…) deliberately stay in `bash`.
- `review_receipt` — fingerprint a diff for a pre-push review handoff.

Shell `git status` / `git diff` when the git component is one discover away
is the classic misuse.

## bash

Still right for: builds and test runs, pipelines, simple loops/codemods, git
mutations, and anything without a dedicated tool. Do not invent a nested-call
DSL for a shell-sized job. Wrong for: reading/searching files, git inspection,
web fetching, or repeating what a listed tool already does. Oversized output
spills to a file instead of the transcript. Start servers/watchers with
`run_in_background`; the result gives the exact discover, waiting poll and
stop calls. Follow those controls instead of tight empty polling.

## Web

- `fetch` — HTTP(S) retrieval with HTML→text extraction, size caps and file
  spill for large bodies. ON-DEMAND. Not curl.

## Context and durable state

- **The objective** — `goal_set` / `goal_update` record what the user asked
  for (with constraints and acceptance criteria) and it survives compaction
  verbatim; `goal_status` re-reads it. Use it when the task outlives the
  context window. A record a human wrote or corrected is theirs to change.
- **Facts across conversations** — `memory_search` before assuming you are the
  first to hit a build/dependency/flakiness problem; `memory_remember` when
  you learn something verified, durable, non-obvious and actionable.
- **Recovered history** — `context_recall` resolves a notice's ref
  (`full`/`match`), searches the whole transcript (`search`, `scope: "all"`
  included), opens a tool call with its result (`exchange`) and lists earlier
  checkpoints (`history`). `context_release` marks tool results you no longer
  need so the harness may elide them when the window fills.
- **Orientation** — `repo_map` gives a ranked map of the workspace; call it
  before broad exploration or after a refactor. An auto-appended map is a
  snapshot from conversation start.
- **Pressure** — `context_status` shows the window, thresholds, loss
  attribution and the last reclaimable-space estimate.

## Durable state

- `store` — `put/get/list/del` over the bus. Conversations, plugin records,
  the catalog and component state persist here; use it for your own durable
  state too (never for transient scratch).

## Self-extension (the core loop)

write source → `builder.build` (compiles agent-written Nim/Go/TS into
`var/bin`) → `core.spawn` (runs it; approval-gated) → `discover` → `invoke`.
`core.kill` stops a group temporarily, `core.remove` deletes its record.
ON-DEMAND: builder.*, core.spawn/kill/remove. Building a new integration
before checking the ecosystem is the classic mistake.

## Plugins (on-demand)

- `plugin_search` (topic search) → `plugin_install` (clone, build, spawn
  service components) → `plugin_update` / `plugin_remove`.
- Always search before building an integration by hand.

## Skills (on-demand)

- `skill_list` / `skill_load` — reviewed workflow guides (including this
  one, niffler-fabric and niffler-harness). Skills add strategy, not tools.
  Loading is remembered per conversation: a second `skill_load` of a skill
  you already have answers "[already loaded]" — follow the copy in your
  history instead of asking again (`force: true` re-reads it).

## Advisory ranking (on-demand, experimental)

- `jev_recommend {task, query, kind: "tools"|"skills"}` — a local decision
  model ranks discoverable tools/skills against a fuzzy task. Reach for it
  when lexical `discover`/`skill_list` is a weak match (you cannot name the
  capability), not as a first step over a name you already know.
- `jev_suggest` for a shortlist you assemble yourself; `jev_decide` for a raw
  typed question. All three are ADVISORY: they grant nothing, load no
  schemas, and invoke nothing — confirm the answer with `discover` +
  `invoke` or `skill_load` before acting.
- Candidates come from live discovery: use a narrow nonempty query; 1–24
  entries; an empty list or empty suggestion is a valid answer; oversized
  sets refuse rather than truncate. Never put secrets or file contents in
  `task`.
- Best home is a fabric program (advisor → verify → fallback, all inside the
  guest; see the niffler-fabric skill and `examples/advisory-ranking.nim`).
- A "backend unavailable" result is advisory, not fatal — fall back to
  ordinary discovery. The probability is uncalibrated spike data; recheck
  discovery after catalog changes. Backend: `make install-jev`, then
  `make von-up`; `von_status` reports starting|serving|absent|failed. Notes:
  `docs/research/JEV-SPIKE.md`.

## Context economy

- `agent_run` — exploratory subtask in a FRESH context (own loop, summary
  returned). ON-DEMAND tool. Give subagents per-job budgets: maxRounds,
  maxCalls, maxTokens.
- `fabric` — one Nim program orchestrates many tool calls; only `finish()`'s
  value enters the conversation. ON-DEMAND. See the niffler-fabric skill for
  program construction.
- Direct loop — right when each result changes the plan.
- Decision rule: simple mechanical loops/codemods → bash; one step or
  plan-changing results → direct loop; governed multi-tool fan-out / big
  intermediates / edit-then-verify / polling →
  fabric; exploratory with per-step judgment → agent_run; mechanical
  collection plus ONE judgment → a fabric program calling agent_run.
- Oversized outputs spill to files instead of the transcript.

## Execution contexts (who can call what)

The same harness exposes different toolsets to different callers — never
assume a tool you saw in one context exists in another:

- **Main conversation** — its frozen direct toolset plus everything
  on-demand via `discover` + `invoke`.
- **agent_run subagent** — a fresh context with its own loop; it cannot
  spawn further subagents (`x-harness.noSpawn`) and only sees the tools its
  dispatch grants. Steer it toward what IT can call, not what the main
  session has.
- **Fabric guest** — the bridge is the governed Niffler seam (the pinned typed
  allowlist in typed mode), but the guest is approved native code and standard
  library/OS imports are not a sandbox boundary.
- The frozen direct set is **per conversation**: `discover` (or the
  session's `prompt_preview`) is the authority on what THIS session can
  call right now.

## Core operations (on-demand)

- `catalog` (op list/schemas) — what is registered; `status` — live
  component processes; `doctor` — one-shot health probe; `prompt_preview` —
  a conversation's frozen direct tools and prompt provenance;
  `session_info` — a conversation's summary; `context_status` — a
  conversation's stored context health (window, usage, thresholds, loss);
  `conversation_delete` — remove a conversation.
- `models_list` / `models_sources` — the effective model catalog
  (models.dev + plugin patches + local override) is the authority on
  capabilities, limits, context windows and prices; never hardcode model
  recommendations.

## Observation (on-demand)

- `observe` — bounded live bus ring and explicit capture exports;
  `logfile` — rotating JSONL logs with bounded search. Use when debugging
  the harness itself, not the task.

## Anti-patterns (the steer-worthy list)

- shell `git status`/`git diff`/`grep -rn` when the dedicated tools are one
  discover away
- `jev_recommend` over a capability you can already name — that is a
  `discover` call, not a model request
- treating a jev suggestion as permission or as verified truth without a
  `discover`/`skill_load` confirmation
- building an integration before `plugin_search`
- `cat`/`sed` file edits; `curl` for web pages
- bulk exploration in the main transcript instead of agent_run/fabric
- naming a tool the current context cannot reach (subagent allowlist,
  fabric guest bridge) — check that context's actual exposure first
- re-running work a listed tool already did
