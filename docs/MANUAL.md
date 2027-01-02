# Niffler Manual

[English](MANUAL.md) · [简体中文](MANUAL.zh.md) · [繁體中文](MANUAL.zh-TW.md)

Everything you need to operate, configure and recover a Niffler harness, plus
reference chapters for the shipped components. Design rationale lives in
[research/REBOOT.md](research/REBOOT.md); the wire protocol is
[WIRE.md](WIRE.md); the core/component boundary is
[ARCHITECTURE.md](ARCHITECTURE.md); context compaction is
[COMPACTION.md](COMPACTION.md); open work is consolidated in
[PLAN.md](PLAN.md).

## Human completion activity

Interactive clients can subscribe to `ev.activity` and reconcile missed finishes
using hidden read-only `activity_list {after?,limit?}`. This is client plumbing,
not a model-visible tool. Page the entire latest-per-conversation snapshot on
every reconnect; the cursor is a session ID, never a completion timestamp.
Subscribe before listing and merge by per-session `seq` to suppress duplicates.
Several offline turns collapse into one unread conversation. Human read markers
are client-local, separate from agent notice acknowledgement; listing acknowledges
nothing. A killed turn or persistence failure may have no receipt, which means
unknown rather than success. See [WIRE.md](WIRE.md#human-completion-activity) for
outcomes, crash windows and the session-ID reuse restriction.

## Contents

- [Layout of a running system](#layout-of-a-running-system)
- [Store engines](#store-engines)
- [State and configuration](#state-and-configuration) · [Environment variables](#environment-variables) · [The `.env` file](#the-env-file)
- [The bus in one screen](#the-bus-in-one-screen) · [Approvals](#approvals)
- [Long-term memory](#long-term-memory)
- [Shell guard and read masks](#shell-guard-and-read-masks)
- [Context window](#context-window) · [Images (dropped and tool-produced)](#images-dropped-and-tool-produced) · [Self-extension and component lifecycle](#self-extension-and-component-lifecycle)
- [Component ecosystem (`plugins`)](#component-ecosystem-plugins) · [Skills](#skills)
- [Provider registry (`provider`)](#provider-registry-provider) · [Fetch](#fetch) · [`grep` in detail](#grep-in-detail)
- [External MCP servers (`mcp`)](#external-mcp-servers-mcp)
- [Language servers (`lsp`)](#language-servers-lsp) · [Repository inspection (`git`)](#repository-inspection-git) · [Worktrees](#worktrees) · [Background processes (`processes`)](#background-processes-processes)
- [Progressive tool discovery (`discover`/`invoke`)](#progressive-tool-discovery)
- [Model catalog (`models`)](#model-catalog-models)
- [System prompt (`systemprompt`)](#system-prompt-systemprompt)
- [Observation and logs (`observe`, `logfile`)](#observation-and-logs)
- [Hooks](#hooks)
- [Fabric and subagents](#fabric-and-subagents)
- [Expert advisory peer (`expert`)](#expert-advisory-peer-expert)
- [Advisory discovery (`jev`) and the Von launcher](#advisory-discovery-jev-and-the-von-launcher)
- [Recovery](#recovery) · [The store](#the-store) · [Testing](#testing)
- [Starting and stopping](#starting-and-stopping) · [Common tasks](#common-tasks) · [Troubleshooting](#troubleshooting)

A one-file index of every shipped capability (not a reference) is
[FEATURES.md](FEATURES.md).

## Layout of a running system

| Path | What it is |
|---|---|
| `core/` | the control plane: system harness (`niffler.nim`: bus bootstrap, supervisor, catalog, dispatch) + the session runner (`session.nim`) and the turn loop it drives (`conversation.nim` — the largest module — plus `compaction.nim`, `approval.nim`, `retry.nim`, `uireg.nim`, `tty.nim`) |
| `components/` | shipped component sources — one directory per component (Nim, Go and TypeScript); the inventory is the [Shipped components](#shipped-components) table below, which is the part that has to stay current. Two directories are not bus citizens: `components/nats` builds the `var/bin/nats-server` core spawns when a bus has to be started, and `components/ctxtest` is a fixture the nested-call tests (`t_fabric`, `t_agent`) compile for themselves |
| `sdk/` | Nim SDK (`sdk/niffler`) + `sdk/go` (Go) + `sdk/ts` (TypeScript/Node.js, npm package `niffler-sdk`); the envelope in `sdk/envelope.nim` is the artifact |
| `docs/` | this manual, the wire spec (`WIRE.md`), the settings design (`research/SETTINGS.md`), the core-boundary rationale (`ARCHITECTURE.md`), the fabric user guide (`FABRIC_GUIDE.md`), open work (`PLAN.md`) and `research/` (design history) |
| `manifest.yaml` | bootstrap manifest: which components core spawns, restart policy, and optional stateless `replicas` count; `--minimal` filters it to `store`, `bash`, `llm`, and `systemprompt` |
| `var/` | **runtime state and build output, gitignored** — contains durable store and benchmark data; never delete wholesale |
| `var/bin/` | built binaries (system core + session runner + components), plus everything `builder.build` compiles — agent-built components land here too, beside the system ones. Rebuilt by `make build` |
| `var/store.db` | the store's data file (SQLite is the only file-backed engine) — **single-writer**: exactly one `store` process may open it, and it locks `var/store.db.lock` (flock, kernel-released on crash). Core also refuses bus admission to a second `store` PID before it subscribes (cooperative, so upgrade and restart core and stores together; legacy binaries that never ask are not fenced). A pre-0.4.0 `var/barrel-db` is refused at boot, never overwritten |
| `var/nats-url` | bus address of the last spawned bus; the UI bridge reads it to find core |
| `var/nats-monitor-url` | HTTP monitoring endpoint when core spawned the bus; absent for reused/remote buses |
| `var/logs/`, `var/captures/` | rotating structured logs and explicit observe probe exports (see [Observation and logs](#observation-and-logs)) |
| `var/toolout/` | `bash` spill files (`<session>/<pid>-<epoch>-<counter>.out`) written when a command's output exceeds the inline cap — absolute paths that `read` can page through; swept after 1 h, so an old turn's path may be gone |
| `var/approval-sources/`, `var/mcp-results/`, `var/review-receipts/`, `var/fabric-cache/`, `var/plugins/` | approval prompt payloads, MCP bridge results, `review_receipt` fingerprints, compiled fabric programs and installed plugin clones — all disposable |
| `var/models/`, `var/processes/`, `var/repomap-tags/`, `var/fetch/` | component state: the models.dev catalog cache, background-process records, the repomap tag cache, spilled fetch bodies |
| `var/nats-pid` | pid of the bus core spawned (crash cleanup only — a live core stops its own bus on exit) |
| `var/build/` | source files of agent-built components (builder's scratch dir): one `<name>.nim` for Nim, a whole project directory for Go and TypeScript (`go.mod`, `package.json`/`tsconfig.json`, `node_modules/`, `dist/`). It is the **only** copy of an agent-built component's source — the persisted `component` record carries none, so `make clean` preserves this directory (but removes its compiled binaries) |
| `var/nimcache/`, `nimcache/` | compiler caches; `make clean` removes these caches and Make-owned binaries, not plugin binaries, preserving all other runtime state, benchmark results, logs, plugins and agent-built sources |

### Shipped components

| Component | Language | Manifest | What it does |
|---|---|---|---|
| `store` | Go | required | document store over the bus (`put/get/list/search/del`, rev-based concurrency), plus `put_many` — a batched, all-or-nothing `put` of one kind in a single transaction (hidden: core and components use it for bulk copies such as the fork transcript). All five model-facing tools are on-demand, and `del` is additionally hidden — core deletes records, the model cannot. Engines register under the same name with the same tools (`put`/`put_many`/`get`/`list`/`search`/`del`) and a hidden `selftest` in every engine (used by `/doctor`): `store-sqlite` (Go, SQLite + goose migrations, `var/store.db`) is the **default**; `store-tidb` remains selectable with `NIF_STORE_BACKEND=tidb` — the Nim/bitbarrel engine was removed in 0.4.0, see [Store engines](#store-engines) |
| `bash` | Nim | required | the classic tool: shell commands with timeout + output cap. Commands run as the leader of their own process group, so a timeout or a cancelled turn kills the whole tree (exit 124 / 130) — no orphaned children. Results carry `text` (an `(exit N)` status line — non-zero = failure; 124 = timeout, 130 = cancelled, 126 = cwd not enterable (the tool also uses 126 for found-but-not-executable), 127 = `bash` not on `PATH`, 128 + signal when the command killed itself (139 = SIGSEGV, 143 = SIGTERM) — followed by combined stdout/stderr; this is what the LLM transcript shows) plus machine fields `exit_code`, `cancelled`, and `spill {path, bytes, lines}` when oversized output spills to a file under `var/toolout/` (the absolute path is in `spill.path`; pageable with `read`, swept after 1 h). `run_in_background: true` hands a long-running command (server, watcher) to the `processes` component instead of blocking — see [Background processes](#background-processes-processes). `bash_sandbox_status` (on demand) reports the opt-in shell guard's configuration and the backend this host can enforce — see [Shell guard and read masks](#shell-guard-and-read-masks) |
| `repomap` | Nim | optional | ranked workspace map (docs/research/REPOMAP.md): the load-bearing files and their key definitions in ~1KB, built from a tree-sitter + native-Nim tags graph with personalized PageRank (the aider repomap port). `repo_map {workspace?, focus?, mentionedIdents?, budget?}` is onDemand and read-effect. Workspace-open auto-append (one append-only history entry on `ev.workspace.opened`) is **on by default but gated** (`docs/research/REPOMAP-GATES.md`): the workspace must have at least 50 covered files, and its rendered map must have at least 800 bytes, 25 symbols and 5 symbol-bearing files. A small/stub map is withheld and logged as `repo map withheld`; set `NIF_REPOMAP_AUTOAPPEND=0` to disable the append. The explicit `repo_map` tool is available regardless of these gates. Cache: `var/repomap-tags/` (mtime-keyed). Optional component — absent means no map, nothing else changes. Parameters, tag tiers and append payload: [`repomap` in detail](#repomap-in-detail) |
| `processes` | Nim | optional | long-running commands with an owner: `process_start` (detached, own process group, returns an id at once), `process_poll` (drains incremental output), `process_kill` (stops the group), `process_list` — see [Background processes](#background-processes-processes) |
| `builder` | Nim | required | compiles agent-written Nim/Go/TypeScript source with `build {lang, name, source, files?, defines?}`, and builds manifest-v2 plugin projects with `build_package {name, lang, sourceRoot, project, steps, artifact}` (approval-gated, on demand). Package projects keep their own dependency manifests and lockfiles; the builder stages them, expands only controlled SDK/output placeholders, executes bounded argv recipes, validates the declared `executable`/`node` artifact, and returns the published binary/runtime bundle. Recipes may combine toolchains (for example `npm ci` followed by `wails build`); recipes use a bounded argv tool set and cannot invoke a shell wrapper. `info` returns SDK paths, the global tool-naming rule, and both build flows |
| `llm` | Go | required | streaming chat adapter — four hidden tools, none of them in a conversation's direct set: `chat` (one inference, `ev.llm.token` deltas, cancellation; `runner`-exempt, timeout `NIF_LLM_TIMEOUT_MS`), `llm_resolve` (the credential-free resolution probe clients call), `llm_models_source` (the `x-models-source` v1 live-id source the `models` catalog calls) and `embed` (one embeddings call through the provider's `embedModel`) — protocols: OpenAI-compatible Chat Completions, OpenAI Codex (ChatGPT OAuth) Responses and Anthropic Messages; `llm-openai` in `components/llm-openai` is the minimal non-streaming example (it reads only `NIF_OPENAI_API_KEY`, `NIF_OPENAI_BASE_URL`, `NIF_OPENAI_MODEL` and `NIF_OPENAI_CONTEXT` — not `NIF_OPENAI_PROVIDER` — and always sends `max_tokens: 32768`, a hardcoded value with no knob); swap it in via `manifest.yaml` — comment `llm` out in the same edit, since `chat` is a globally unique tool name and a duplicate registration is refused; `make build` builds `var/bin/llm-openai` either way. Expect nothing beyond the chat contract: no `ev.llm.token` streaming, no cancel, no `finish_reason`, no `llm_resolve` (core degrades gracefully on the last one) and no `embed` |
| `models` | Go | optional | models.dev provider/model catalog, atomic cache, strict resolution, and plugin correction/discovery layers (see [Model catalog](#model-catalog-models)) |
| `provider` | Go | optional | store-backed LLM provider registry: `provider_add`/`list`/`switch`/`active`/`remove`/`export`/`import`, subscription OAuth login (`provider_oauth_start`/`complete`/`cancel`), `ev.provider.switch` notifications |
| `plugins` | Nim | optional | ecosystem front door: topic search + install/update/remove of packages |
| `config` | Nim | optional | the discoverable configuration surface: components declare a domain (JSON Schema subset + per-property metadata) and keep owning their own store record; `config_list`/`config_get` report values, defaults, revisions and schemas (secrets redacted), `config_patch`/`config_reset` validate and forward to the owner under approval. Nothing enters a prompt prefix — see [State and configuration](#state-and-configuration) |
| `skills` | Nim | optional | Agent Skills (SKILL.md): discovery, load, resource access, git-based install/remove |
| `fleet` | Nim | **not in the manifest** | Opt-in SSH/Lima provisioning and scoped lifecycle, approval-gated mutations, pinned private receipts; no Python runtime. See [SSH and Lima provisioning](#ssh-and-lima-provisioning) |
| `fetch` | Nim | optional | web content retrieval: http/https, HTML→text extraction, size caps with file spill |
| `locks` | Nim | optional | Cooperative write coordination for session-dispatched tools. File tools claim paths; wildcard paths claim their base directory; opaque writers claim a subtree. Read-effect tools and session-context orchestration take no outer claim: nested calls acquire individually. Conflicts return `E_WRITE_BUSY` naming the holder. Acquiring happens after approval; session leases last at least the transport timeout + 60 seconds (minimum 10 minutes). Terminal replies release; unknown timeout/cancel outcomes retain claims until expiry. Startup recovery is fail-closed and retryable; failed durable release retains the claim. The index is in memory, write-through to one store document per lease. Run one instance only (no replicas). Absent component means unarbitrated mode. Not an OS sandbox: direct bus calls, detached processes, native guest I/O and other harness instances are outside the guarantee. `lock_acquire`/`lock_release` are `hidden`: core's dispatch gate is their only caller and a model cannot invoke them — taking a lease is not a capability, it is what the gate does before a write. `lock_status` is on-demand, for diagnosing a refusal or an orphaned claim. See [WRITE-ARBITRATION.md](research/WRITE-ARBITRATION.md). |
| `edit` | Nim | optional | the file tools: `read` (an image path — png/jpeg/gif/webp/bmp, recognized by its bytes rather than its extension — returns the image itself for the model to look at instead of the `E_NOT_TEXT` binary refusal, with a caption naming file, format, byte size and dimensions; over `READ_IMAGE_MAX_BYTES` (3.5 MB) the file is *reported*, never silently downscaled, and `capture`/`save_as` calls skip the image path entirely, so a var-capable call cannot smuggle pixels into a variable; see [Images](#images-dropped-and-tool-produced)); `read` (canonical `reads` array — up to 12 files/ranges in one call (per item 2000 lines, 256 KB, 2 KB per line — a longer line becomes a `bash: sed -n …` notice; 512000 bytes aggregate per call, the remainder reported as a per-item error that does not fail the batch), pageable, single-file `path` sugar; a whole read of a >1000-line file with a language server for its type returns the lsp symbol outline instead — window with offset/limit, or `offset: 1` to read whole anyway, `NIF_READ_OUTLINE_LINES` tunes/disables — a whole re-read of a file ≥512 bytes that this conversation already read in full and that is byte-identical returns `[unchanged] <path>: N bytes, M lines, digest <sha1>` instead of the text; `force: true` (or any offset/limit window) forces the re-dump, and windowed reads and small files always re-dump; a *select* item ({glob|path, pattern?, word?, context?, max?}) locates-then-fetches in one call — with no pattern it lists the matched paths like find/ls, while a literal pattern returns verbatim hit regions ±context lines (grep semantics) ready to copy into `edit`'s `old_string`; `glob` accepts `f*.go` (one directory), `**/*.go` (recursive) and `dir/**` (everything below that directory, not the whole root); one unreadable target (a binary, a directory, an oversized file) is a per-item `error` row in `items[]` and a `[skipped: …]` line in the text, never a failed batch; a zero-hit file is reported in `items[]` but does not spend the 64-file answer cap (so a pattern over a wide glob still reaches the hits), a glob past the 512-file scan cap and a call past the byte budget (192 KB of rendered regions per call) each add an explicit `[read limit: …]` notice, and a regex-shaped `pattern` that finds nothing gets a literal-match hint — matching itself is always grep -F), `edit` (only ever changes *existing* text files — a missing path is `E_NOT_FOUND`, an empty file `E_EMPTY`, both pointing at `write` as the way to create content; takes an `edits[]` array of `{old_string, new_string, replace_all?}` pairs — there is no separate multi-edit tool — all matched against the *original* file, checked for overlap and no-change, then written in one atomic rename; the guarded fallback cascade is trailing whitespace → indentation drift → unicode punctuation → block anchors by Levenshtein similarity ≥ 0.65 → double-escaped text, and every tier must still match exactly once; a staleness gate sits *before* matching — when the conversation's last-observed digest of the file differs from disk (an external edit, or a `bash` mutation since the read/write), `edit` refuses with `E_STALE` instead of matching text the model has never seen: re-read and redo. Session-less callers (`cli`, other components) are not tracked and skip the gate), `replace_across` (sed-style literal s///g across a bounded file set in one call — `paths` and/or `glob` (`f*.go` in one directory, `**/*.go` recursively), rules applied in order like a sed pipeline with an optional `word` (\b) span, every occurrence per file and zero-match files passing like sed; a zero *total* match is refused with `E_NO_MATCH` so a mistyped needle cannot silently succeed, per-file counts come back, and each changed file gets its own undo entry that `undo_last_edit` reverts individually; bounded by a 512-file glob-accident circuit breaker and a 32 MB per-call undo pre-image budget (`E_TOO_LARGE`) — the counting pass writes nothing until every refusal has passed), `write` (atomic whole-file: creates parent directories, follows symlinks, preserves the target's permissions, caps the payload at `NIF_WRITE_MAX_BYTES` = 900000), `undo_last_edit` (single-level per file — the previous edit only, not a stack — persisted across restarts and keyed by absolute path, reverting content, BOM and line endings exactly; refused with `E_UNDO_STALE` when the file was modified or deleted after the edit, in which case the stale record is *discarded* (re-read and edit forward); the undo record is written before the file, so a store failure refuses the edit with `E_UNDO_UNAVAILABLE` rather than losing the ability to revert; approval-gated mutations); `read`, `edit`, `replace_across` and `write` additionally carry the session-variable pipeline controls (`save_as` captures a response field, `resolve_vars: true` substitutes `$name` in that call's arguments — every other `$` stays literal; see [WIRE.md](WIRE.md) `x-harness.variables`); anchored block moves live in the [niffler-hashline](https://github.com/gokr/niffler-hashline) plugin |
| `lsp` | Nim | optional | language-server seam: one `lsp` tool — `diagnostics` (compiler/lint errors without a test run), `documentSymbol` (file outline: every symbol with kind, name and one-based position), `workspaceSymbol` (repo-wide symbol search on the server's index — fuzzy `query`, cross-file results), `goToDefinition`, `findReferences`, `goToImplementation`, `hover`, `warmup` — plus `lsp_servers` (list the merged registry) and `lsp_registry` (`add`/`remove` an entry, approval-gated) — over any configured stdio language server (gopls, nimtortoise, typescript-language-server, pyright, rust-analyzer, clangd, bash-language-server, jdtls, intelephense, solargraph, csharp-ls by default). The registry is data (`$XDG_CONFIG_HOME/niffler-lsp/servers.json`): adding a language is a config entry or an `lsp_registry add` the agent can make itself — never code (AGENTS.md: language-agnostic core). On-demand tools |
| `git` | Nim | optional | repo inspection: `git_status`/`git_diff`/`git_log`/`git_show`/`git_blame` over fixed argv (approval-free), plus `review_receipt` — a local diff-fingerprint write/check pair under `var/review-receipts/` for pre-push review handoff (never calls a model; check fails when the diff changed since the receipt). With the declared `git.mutations` setting on (the default) it also registers the approval-gated worktree/merge/commit verbs (`git_worktree`, `git_worktree_list`, `git_merge_preview`, `git_merge`, `git_commit`) — see [Worktrees](#worktrees). On-demand tools — the worker reaches them via `discover` + `invoke`, keeping the direct toolset small |
| `agent` | Nim | optional | subagent sessions, nine tools: `agent_run`/`agent_spawn` (fresh or continued children, background jobs, durable settlement notices, adjudicated completion claims) plus `agent_status`/`agent_wait`/`agent_stop`/`agent_steer`/`agent_ask`/`agent_notices`/`agent_list` — see [Fabric and subagents](#fabric-and-subagents) |
| `expert` | Nim | optional | advisory peer: follows one or more sessions concurrently, LLM-judged, turn-bound steer; its knowledge prefix carries every bundled skill, every component's description and tool list, and the installable plugin catalog (see [Expert advisory peer](#expert-advisory-peer-expert)) |
| `jev` | Nim | optional | advisory discovery over a local decision model (docs/research/JEV-SPIKE.md): `jev_recommend {task, query, kind: "tools"|"skills"}` fetches a fresh shortlist via `core.discover`/`skill_list` and asks the configured System One backend which entry fits; `jev_suggest` takes a caller-supplied 1–24 candidate list, `jev_decide` asks raw typed (`noul`/`choice`/`score`) questions. All three are on-demand, read-effect and **advisory only** — they grant no permission, load no schemas/skills and invoke nothing; a backend outage is a fail-open result and the probability is uncalibrated. Local-only: `NIF_JEV_URL` must be a loopback `/v1/systemone` endpoint (no redirects). The backend (Von) is started by the `von` launcher or by hand — see [Advisory discovery (`jev`) and the Von launcher](#advisory-discovery-jev-and-the-von-launcher). Per-turn **shadow** observations are on by default (`NIF_JEV_SHADOW=0` opts out; `NIF_JEV_SHADOW_KIND`/`_SKILL_QUERY`/`_TOOL_QUERY` tune them) and land in store kind `jevshadow`, never in a conversation; an absent backend writes no record — one warning, then silent cooldowns |
| `von` | Nim | **not in the manifest** | supervised launcher for the Von decision runtime behind `jev`: built by `make build` (`var/bin/von`), enabled by a persisted `core.spawn` record (`make von-up`; `make von-down`/`core.remove` disables), never autostarted. Starts `var/jev-venv/bin/von` as a kernel-cleaned child (`setpriv --pdeathsig`), adopts a Von already serving at the endpoint, and reports `starting`/`serving`/`absent`/`failed` through `von_status`. Missing venv = one warning and an honest `absent` status, re-checked on the idle seam (so `make install-jev` later is picked up) — never a crash loop. Env: `NIF_VON_BIN`, `NIF_VON_ARGS`, `NIF_VON_MODEL`, `NIF_VON_DEVICE`, `NIF_VON_HOST`, `NIF_VON_PORT`, `NIF_VON_POLL_MS`, `NIF_VON_BACKOFF_MAX_S` |
| `fabric` | Nim | optional | programmable tool calling: the model writes a Nim program that orchestrates tools; only its `finish()` value enters the conversation (see [Fabric and subagents](#fabric-and-subagents)) |
| `grep` | Nim | optional (4 replicas) | ripgrep-backed search: `grep` (contents, path:line:match, direct, output capped) and `files` (sorted listing, on demand); .gitignore-aware, no shell quoting needed; stateless queue-group replicas overlap same-component searches — parameters, caps, exit codes and the effect classification are in [`grep` in detail](#grep-in-detail) |
| `systemprompt` | Nim | optional | the conversation constitution: session runners fetch the system prompt from `svc.systemprompt.call` once per conversation (see [System prompt (`systemprompt`)](#system-prompt-systemprompt)) |
| `compaction` | Nim | optional | default replaceable `compaction_propose` implementation: verifies runner-owned paged snapshots, chooses a permitted cut, and returns a structured checkpoint candidate; the runner alone validates and commits projections — the tool itself is `hidden` + `x-harness.runner: true` (read-effect, 120 s), so no model ever sees it and only a runner or another component calls it; with the component absent or killed, summarization is off and the deterministic rungs (prune, both stub tiers, proportional trim) still run — the ladder degrades, it does not stop |
| `goal` | Nim | optional | the durable objective record (issue #52): one record per conversation (`<convId>:current`, with an append-only `<convId>:rev<6-digit>` history) holding `{version, objective, constraints[], acceptance[], status (active/paused/done/abandoned), revision, updatedAt, updatedBy}` — the authoritative copy of what a conversation was ASKED to do, declared rather than inferred. The runner appends it to the conversation as history (never the frozen prefix), restates it verbatim after a compaction or trim, and passes its raw objective to the compactor so a checkpoint cites it word-for-word instead of paraphrasing it; an abandoned record renders an explicit CLEARED notice. On-demand `goal_set`/`goal_update` (model declarations), `goal_status` (read) and approval-gated `goal_clear` (abandon), plus a hidden runner-only `goal_context`; a supplied `baseRevision` is compare-and-set for every writer, and a model may not overwrite a record a human corrected. Absent component means no record and compaction falls back to its previous phrasing — no turn fails |
| `memory` | Nim | optional | durable fact memory, scoped per repository (see [Long-term memory](#long-term-memory)). Seven on-demand tools: `memory_remember` (one live fact per SUBJECT — re-remembering updates it and keeps the prior text as a revision), `memory_search` (local token-prefix ranking over the scope's records), `memory_get` (one record plus its revision trail), `memory_list`, `memory_forget` (archives a higher revision, never destroys; approval-gated), `memory_recall` (the bounded block) and `memory_scopes` (which scopes resolve here and where they live). Scope is keyed on the repository's PRIMARY root via `sdk/checkout.nim`, so a linked worktree shares its primary's memory rather than starting blank. Facts are appended to conversations through their own `svc.session.<id>.memory` lane — append-only history, never the frozen prefix — at a conversation's first turn and again after a compaction or trim. Every tool degrades to an empty result without a store; absent component means no memory and nothing else changes |
| `conversation_list` (core) | — | discovery for the model: this harness's conversations, newest first, with title, start time, model and workspace, so "what has been worked on here?" has an answer from inside a conversation (search finds text; it cannot say which conversations exist). Paged by id cursor (`after`/`nextAfter`) because ids embed creation time and stay stable while a concurrent conversation is written — an offset would shift under the caller. `limit` 1–200, `workspace` filters by stored cwd, and a store page-cap hit reports `truncated` rather than a short list that looks complete |
| `recall` | Nim | optional | on-demand `context_recall` resolver for canonical messages, full spill documents, and the current and recently archived checkpoints — plus `mode: search`, a ranked search over the conversation's whole canonical history (trimmed/compacted-away messages included) through the store's search index, with a substring-grep fallback when the store cannot search; `scope` defaults to `"session"`, while `scope: "all"` widens to every conversation and names the conversations its hits came from (`conversations: [id, …]`, first-seen order) — a session call still may not label another conversation's text as its own (provenance refusal) |
| `cli` | Nim | — | on-demand bus driver for scripts/CI (`catalog`/`wait`/`call`/`install`/`doctor-runtime`) and the headless turn driver (`run` — attach to a home or `--own` one, stream or `--quiet`, optional `--export` transcript) — a pure client that never publishes `reg.publish`, so it never appears in `catalog` and `cli wait cli` can never succeed |
| `console` | Nim | — | on-demand bus viewer (renders every envelope on stdout) |
| `observe` | Nim | optional | bounded live bus ring, listen/trace probes, safe capture export, and NATS monitoring (see [Observation and logs](#observation-and-logs)) — its twelve model-facing tools are on demand (plus the hidden `observe_config` owner tool) and none declares `x-harness.effect`, so the fabric batch host schedules even `observe_events`/`observe_logs` as writes |
| `logfile` | Nim | optional | rotating JSONL sink and bounded persisted-log search (see [Observation and logs](#observation-and-logs)) — both model-facing tools are on demand (plus the hidden `logfile_config` owner tool) and neither declares `x-harness.effect`, so the fabric batch host schedules even `logfile_search` as a write |
| `hooks` | Nim | off by default | runs operator shell commands when selected bus events fire (JSON on stdin, env-configured) and, with `NIF_HOOKS_POLICY`, a `preToolUse` steering policy (`deny`/`ask`/`allow`, enforced by core's dispatch gate; see [Hooks](#hooks)) |
| `mcp` | Go | optional | external MCP servers (Model Context Protocol): store-backed registry (`mcp_servers`/`mcp_search`/`mcp_add`/`mcp_edit`/`mcp_remove`/`mcp_refresh`), one supervised bridge per server (the child is the separate `mcp-bridge` binary — `var/bin/mcp-bridge`, built by `make build`, path overridable with `NIF_MCP_BRIDGE_BIN`; it has no manifest entry and is never started by hand); tools become ordinary catalog tools reachable through `discover` + `invoke` (see [External MCP servers](#external-mcp-servers-mcp)) |
| `nats-server` | Go | **not in the manifest** | the bus itself as a first-class component: a faithful rebuild of the official `nats-server` main (pinned in `components/nats/go.mod`), built by `make build` into `var/bin/nats-server` and the **only** bus Niffler ever uses — core and the test suite both resolve it from `var/bin`, and there is deliberately no fallback to a `nats-server` on `PATH` (a development clone that rode an external binary would be testing a bus no user runs). Deliberately *not* a bus component — core starts it before the bus exists, it registers no tools, and `core.spawn` cannot start it. Niffler adds one flag, `--max_payload <bytes>` (core passes 8388608), and on Linux it sets `PR_SET_PDEATHSIG` so no orphaned bus outlives its harness. There is nothing to install for it: `make doctor` reports `nats-server: OK (bundled, var/bin)` or says that `make build` builds it |

`components/` no longer holds a bash demo: the SDK-free `dialog` component
moved to `examples/dialog/dialog.sh`, with a README of its own, out of the
shipped build and out of `make setup` — the nats CLI and `zenity` installers
retired with it (`jq` stays as a general CLI tool). Run it by hand against a
live harness (`bash examples/dialog/dialog.sh`); it is not in `manifest.yaml`,
nothing builds it into `var/bin`, and `make doctor` only points at it.

`components/ctxtest/` is the exception to one directory per component = one
shipped component: it is the contract tests' own fixture — a stub `chat` LLM
plus the nested-call probes — which the tests compile themselves into binaries
registering as `ctxtest` and `ctxsink`. It is not in this table, not in
`manifest.yaml`, and never built by `make build`.

File-tool selectors resolve relative `glob` patterns against the conversation
workspace, including `read` select items and `replace_across`; absolute patterns
stay absolute. Standalone bus calls without a conversation resolve relative
patterns against `NIF_ROOT`. `replace_across` selects the deduplicated union of
`paths` and `glob`, not their intersection; the 512-selected-file limit is
unchanged. A glob alone matching no files returns `E_NO_MATCH` and explicitly
says nothing was modified. Successful bulk replacements report total
occurrences, changed/selected counts and a preview. Result text lists at most
24 changed files (and bounded unmatched/missing lists); structured `files`,
`unmatched` and `missing` remain complete. In file-tool result text, workspace
filenames are relative, external filenames stay absolute; machine-readable
paths are unchanged. `edit` still accepts legacy aliases server-side (canonical
string fields take precedence), but advertises only `old_string`/`new_string`;
exact-match, ambiguity and undo semantics are unchanged.

Prefer `read {path}` OR `read {reads: [{path, offset?, limit?}, ...]}` (up to
12 items). Supplying both remains accepted: the existing union/deduplication
behavior is unchanged. Select items retain their existing limits and must not
be mixed with content items. The first successful `edit` or `replace_across`
mutation per conversation during the edit component's lifetime appends an
`undo_last_edit` discovery hint; it is not repeated after every mutation.

### Bulk literal replacement (`replace_across`)

Use `replace_across` for identical literal substitutions across a known file
set, without pre-reading every file. Use `edit` for changes requiring unique
surrounding context, and a script in `bash` for computed, regex-based or
syntax-aware transformations.

```json
{
  "glob": "src/**/*.nim",
  "replace": [
    {"old": "relayBaseUrl", "new": "apiBaseUrl", "word": true},
    {"old": "old.example.org", "new": "api.example.org"}
  ],
  "min_matches": 1
}
```

**Selection and matching.** `paths` supplies explicit files; `glob` adds
files to that set (deduplicated union, not intersection). Relative selectors
resolve against the conversation workspace. Globs support `*`, `?` and
recursive `**/`, not a full shell pattern language. At most 512 files may be
selected. Each rule replaces every non-overlapping occurrence of its literal
`old` string; `new: ""` deletes it. Multiline strings work. `word: true`
requires boundaries on both sides, treating alphanumeric characters and
underscore as word characters; this is textual matching, not semantic symbol
renaming. Rules run in order: `A` → `B` followed by `B` → `C` also turns
original `A` occurrences into `C`. Without `resolve_vars: true`, `$` stays
literal, as do regex metacharacters, slashes and ampersands.

**Plan before writing.** The tool loads text files and computes replacement
counts and proposed contents before modifying anything. Unmatched files pass;
missing explicit files are reported. A total below `min_matches` (default 1)
refuses with `E_NO_MATCH` and leaves everything unchanged; set it to 0 only
when a no-op is intentional. The threshold is aggregate, not per rule or per
file. Changed files' undo pre-images must fit a 32 MiB per-call budget;
otherwise the plan is refused. Binary files are refused rather than rewritten.
All undo records must be persisted before the first write.

**Writes and recovery.** Each changed file is written atomically, preserving
its BOM and line-ending style. The batch is **not a multi-file transaction**:
an I/O error during writing can leave earlier files changed. Each successful
file has its own single-level, persisted undo entry; `undo_last_edit {path}`
restores previous bytes, but refuses stale undo if the file has since changed.
There is no automatic whole-batch rollback. Results report total occurrences,
per-file/per-rule counts, complete structured `files`, `unmatched` and
`missing` lists, and a bounded first-file diff preview. The current
implementation queues LSP diagnostics for the first changed file, not every
changed file; validate the complete change with appropriate tests.

**Why prefer it to a shell replacement?** It avoids shell/sed escaping and
GNU/BSD `sed -i` differences, refuses a mistyped needle instead of silently
succeeding on zero matches, preserves formatting, supplies undo and structured
counts, and bounds accidental broad edits. A shell script would need to
implement these safeguards explicitly. Both tools remain approval-gated and
participate in cooperative write arbitration: `replace_across` declares its
selected paths (glob claims cover the base directory before the wildcard),
whereas opaque `bash` takes a lease over the whole conversation workspace.
Neither is an OS-level fence against external writers. Literal replacements
are not a substitute for regex engines, parsers or build validation; selected
files are read into memory rather than streamed.

### File pipelines

File tools opt in to capture with `save_as: "name"` (default field `text`) or
`save_as: {name, from: "items.0.content"}`. Substitution requires
`resolve_vars: true`; otherwise `$` stays literal, including during capture.
Values persist in the conversation header across runner restarts. The tool
history receives a small receipt reporting the captured value's actual JSON
encoded size, not a second copy. Bare string results project as raw strings,
not JSON-quoted text; object results project their `text` when present.

For `read` capture only, core supplies private `__capture: true`, overriding
client-supplied intent. This bypasses unchanged/outline shortcuts, not size
limits. `__captureText` carries the raw source window separately from rendered
`text`, excluding paging and lazy-instruction notices. Omitted bytes or an
out-of-range offset make it null; batch/select top-level views are also null
because they are non-contiguous. Capturing these views fails with
`E_CAPTURE_UNAVAILABLE`; narrow the window or explicitly capture batch
`items.N.content` or select `items.N.contents.M` for one raw region. Unavailable
item/region fields also refuse rather than saving null. Raw select regions are
bounded at 64KB each and 512KB aggregate; oversized regions are unavailable.
Ordinary reads retain their presentation and unchanged behavior. This is opt-in file
plumbing, not a nested-call DSL; simple loops and codemods stay in bash.

### `bash` in detail

The bash row above is the summary; this is the contract the model works
against. `bash {command, timeoutMs?, cwd?, run_in_background?}` runs
`bash -c <command>` (`$PATH`-resolved, no override) as the leader of a fresh
process group, with stderr merged into stdout in arrival order, the child
inheriting the component's environment (`NIF_ROOT`, `.env`, everything core
exported) and stdin, and descriptors above stderr closed before the spawn. A
fresh shell per call means `cd` does not persist; `cwd` (the conversation
workspace) is realized as `cd -- <cwd> || exit $?`, so a missing workspace
directory fails the call instead of running somewhere else.
A call dispatched inside a live turn also gets session provenance exported over
that environment (`NIF_SESSION_ID`, `NIF_MODEL`, `NIF_PROVIDER`,
`NIF_REASONING_LEVEL`); see [Command provenance](#command-provenance).

Commands optionally run inside a sandbox (the SDK's `netScoped` wrapper,
`sdk/niffler/procutil.nim`). With `NIF_BASH_SANDBOX_MAP` set, every command —
`run_in_background` included — runs as a fresh `docker run --rm --network none`
of the image whose entry is the longest matching prefix of the command's `cwd`
(entries and `cwd` are compared on resolved real paths, so a symlinked spelling
still matches), with only that workspace root bind-mounted at the same path: the
image's toolchains, the workspace, and nothing else on the host, so held-out
material and other checkouts are unreachable by construction, and container
state beyond the workspace does not persist between calls.
`NIF_BASH_CONTAINER_MAP` names a **persistent** offline container per task root
instead: commands run there via `docker exec` as the host UID/GID, so `/tmp`,
caches and background services survive between calls, and a matched root with no
container entry refuses (exit 125). `NIF_BASH_NET=off` is the
lightweight variant — a host `unshare` netns (loopback only). A `cwd` with no
map entry, and the netns variant on a host that forbids unprivileged user
namespaces, fail the call loudly (exit 125) rather than run unsandboxed.

Two timeouts are distinct: `timeoutMs` bounds the command (default 120 s,
maximum 570 s), while `x-harness.timeoutMs` lets core wait 600 s for the reply.
The inner clock stays below the outer one, so a command timeout kills the
process group and returns exit 124 with captured output.

Output is bounded by two compile-time constants with **no env knob** — the
component reads no environment for its own output handling (besides
`NIF_ROOT` and the two sandbox variables above), so a bigger transcript budget
means rebuilding it: at most 2,000,000 bytes are captured and at most 12,000
bytes of transcript reach the model, keeping head and tail and replacing the
middle with
`[... truncated <omitted> of <total> bytes (capped at <max>) — <hint> ...]`,
where the hint tells the *model* to narrow the command or page the spill file
rather than the human to raise a setting. Bigger captures spill to
`var/toolout/` (absolute path in `spill.path`, swept after 1 h). When nothing
could be captured at all — unterminated heredoc, unbalanced quote — the
transcript carries
`[no output captured — the command failed to parse or start; check quoting and
heredoc termination]` instead of a bare exit code. Heredocs themselves are
supported: a command containing `<<` is wrapped so the redirection starts on
its own line.

Cancellation has the same shape as the row describes, with one addition: a
`cancel.bash` is honoured only within **30 s** of its timestamp, and a cancel
for a *different* session is stashed — the next queued request for that
session turns into a synthetic `(exit 130 — cancelled by request)`
**without running the command**. Exit codes are the tool's contract: 124
timeout, 130 cancelled, 126 cwd not enterable, 127 no `bash` on `PATH`,
128 + signal for a command that killed itself. `bash` declares no
`x-harness.effect`, so the fabric batch host classifies it as a **write** and
runs it exclusively, never inside the read concurrency cap.

### `repomap` in detail

The `repomap` row above is the summary. The `repo_map` tool is discover-only
— absent from a conversation's frozen direct set, reachable through
`discover` + `invoke` — carries `x-harness.effect: read` and needs no
approval. A qualifying workspace receives one map via append-only history
on open; smaller or stub workspaces get nothing unless the model asks.
`budget` is in tokens, 1024 by default and 4096 at most.

`focus` ranks the graph around the files the conversation is working on — and
omits their own definitions, since it already has them — while
`mentionedIdents` boosts files whose path or definitions match the symbols the
task names.

Tag coverage is two tiers: tree-sitter for Go, Python, TypeScript,
JavaScript, C, C++, Rust and Ruby (grammars vendored under
`components/repomap/csrc/`, per-language queries under
`components/repomap/queries/`), and a native Nim tagger for `.nim`/`.nims`,
because the Nim grammar's generated parser is 40 MB. An extension outside
those tiers contributes no symbols, so a map of an untaggable language is
empty rather than wrong.

The census that feeds the graph walks the workspace once, skipping hidden
directories, `docs/`, `var/`, `logs/`, `vendor/`, `node_modules/`, the build
outputs (`dist/`, `build/`, `target/`, `nimcache/`, …) and the other junk
directories, and stops after 5000 files or 5 s. A single build is capped at
90 s inside the tool's 120 s envelope. A docs-only or otherwise tiny
workspace therefore maps to nothing — the append path logs
`repo map withheld`, and the tool answers `No map: …`.

**What the append injects.** One user-role message per conversation: a
bracketed preamble naming the workspace and warning that it is a snapshot
taken when the conversation started, then the map. It goes into ordinary
append-only history — the runner folds it in before the conversation's next
LLM request, never into the frozen prefix — so a later compaction may trim it
away and `repo_map` re-creates it on demand. The component publishes the
finished map to `svc.session.<id>.map` (the runner's drain subject); the
append it then makes is visible to observers as `ev.session.<id>.map
{sessionId, workspace, bytes}`.

### `grep` in detail

The `grep` row above is the summary. Both tools run ripgrep as a fixed argv —
the pattern travels as an argument after `--`, never through a shell — so
quotes, backslashes and spaces need no escaping, which is the reliability win
over `bash grep`. `rg` resolves through `PATH`; when it is missing both tools
answer exit 127 with an install hint that points at `bash grep -rn`.
`.gitignore` and hidden/binary files are skipped by default, `hidden: true`
adds hidden files while `.gitignore` still applies, and a `glob` narrows
without un-hiding. `path` is workspace-relative at dispatch. Session result
text uses workspace-relative filenames without rewriting matched source text;
external filenames and standalone-call output remain absolute.

`grep {pattern, path?, glob?, context? (≤50), case_insensitive?, hidden?,
max_results? (default 200), timeoutMs? (default 30000)}` returns `path:line:match`
lines; `files {path?, glob?, hidden?, max_results? (default 500), timeoutMs?}`
returns sorted paths. `max_results` is capped at 10000 lines and the text at
32 KB (head and tail kept, with a marker saying how much was cut), and a line
longer than 300 columns is omitted as `[Omitted long matching line]` (rg's
`--max-columns 300`). `exit_code` is the contract: 0 match, 1 none (`[no
matches]`/`[no files]`), 2 bad regex, 124 timeout, 127 rg missing. `grep`
declares `parallel: true` and `files` does not, and neither declares
`x-harness.effect` — the fabric batch host schedules both as writes. Four
stateless manifest replicas serve them through one queue group.

### Minimal boot profile (`--minimal`)

The normal manifest is the full, self-extending harness. For the smallest
useful persistent runtime, start:

```bash
./var/bin/niffler --minimal
```

This filters the manifest boot set to exactly four service components:

- `store` — conversation/message persistence and component records
- `bash` — one general-purpose machine tool
- `llm` — OpenAI-compatible model access and streaming
- `systemprompt` — the conversation constitution (product prompt + project
  context chain); without it every conversation would degrade to core's
  baked-in minimal fallback prompt. `compaction` is deliberately not in the
  profile: the runner's deterministic prune/stub/trim rungs need no component.

Core and NATS still run, and the first conversation starts its normal ephemeral
`var/bin/session <id>` runner. `builder`, `plugins`, `skills`, `fetch`,
`models`, `provider`, the dedicated file tools, and observation/logging do not
start. Persisted components created through `core.spawn` are deliberately not
restored, but their store records are not deleted; a later normal boot restores
them. Minimal mode is only a boot profile, not a policy boundary — a caller can
still use `core.spawn` during the run.

Because neither `provider` nor `models` is present, normal conversation turns
resolve the backend directly from `NIF_OPENAI_API_KEY`,
`NIF_OPENAI_BASE_URL`, and `NIF_OPENAI_MODEL`. Set `NIF_OPENAI_CONTEXT` when
an exact context window matters; otherwise `llm` uses its small built-in model
table and then a 128K fallback — but that table still lists the discontinued `deepseek-chat`/`deepseek-reasoner` ids, so `NIF_OPENAI_CONTEXT` is the only correct answer on DeepSeek today.

```bash
NIF_OPENAI_API_KEY=sk-... \
NIF_OPENAI_BASE_URL=https://api.deepseek.com/v1 \
NIF_OPENAI_MODEL=deepseek-chat \
NIF_OPENAI_CONTEXT=1000000 \
./var/bin/niffler --minimal
```

An autostarted harness uses the normal profile. To run a client against the
minimal profile, start the command above first and then launch `niffler-tui`;
it attaches to the existing core. `--minimal --recover` is also
valid: recovery rebuilds and wipes spawned-component records first, then boots
the four-component profile. This is a runtime choice only; `make build` still
builds the full shipped set.

### Session runners

One conversation = one process (`var/bin/session <sessionId>`), spawned by
the system harness on demand. Clients keep calling `svc.core.call`
(tool `session`); the system ensures a runner per session id and forwards
the turn to `svc.session.<sessionId>.call`. That forward is asynchronous —
core's pump owns the inbox — so one long turn cannot block another
conversation's runner; readiness is the runner appearing in the catalog,
polled for up to 10 s after the spawn. The runner is a supervised
child (restart policy `never`), and that is literal: a runner that dies is not
restarted — the next session call re-ensures it from the store, and a corpse
is reaped mid-wait so the replacement is spawned immediately. It announces
itself as component
`session-<id>` with zero tools, seeds its catalog from
`catalog {op: snapshot}` at startup, writes the conversation header so the
session is visible before its first message, and emits the same
`ev.session.<id>.*` events as the classic in-core loop. Sessions are ephemeral: history lives
in the store, so a fresh runner resumes the conversation on the next call. A
runner with no session call for `NIF_RUNNER_IDLE_S` (default 600 s) retires
gracefully and is re-created on the next call; the idle clock is stamped when
a turn finishes, so a long turn counts as activity, not idleness. A retiring
runner drains before it departs: once the idle limit passes it keeps serving
for a short grace (at most 0.5 s), flushes and serves anything already queued
(a real call resets the idle clock), then unsubscribes and flushes the UNSUB
before publishing `reg.depart`. Core pumps the catalog and re-checks runner
liveness before forwarding, and a forward that still hits a just-retired
runner (NATS no responders) drops the stale registration and re-routes the
call once to a fresh runner rather than failing it. A malformed call envelope
is answered with a `bad-envelope` error (its top-level id salvaged when
possible) and the runner keeps serving. Killing a runner kills only that
conversation — the process is the unit of isolation. Turns never nest either
way. Beyond `.call` a runner serves five per-conversation subjects, each
carrying the same session id: `.steer`
(mid-turn steering), `.advise` (expert advice, answered from the idle slot),
`.map` (repo-map auto-append), `.diag` (asynchronous diagnostics pushed by
`edit`), `.memory` (bounded memory recall, appended as history) and `.tool`
(the nested session-call proxy used by fabric and subagents).

Deleting a conversation is one gated core tool, hidden from the LLM:
`conversation_delete` stops that conversation's runner first (a live turn
would otherwise resurrect records), then removes the header, the messages,
the frozen toolset, the subagent lineage and the job records.

The stdin/stdout tty (`make run`) is an **admin shell**, not a conversation
UI: it only inspects the harness itself — `help`, `status`, `catalog`,
`tools`, `sessions`, `exit` — with arrow-key history and tab completion
(see `core/tty.nim`). The LLM chat lives in the `niffler-tui` terminal client
and the web UI; scripting goes through the `cli` component.

### Clients and the UI registry

Every interactive frontend registers on the bus as a zero-tool component and
keeps a lease alive: core's hidden `ui` tool — `register`, `renew`,
`release`, `owner`, plus `claim`/`release_session` for per-conversation
ownership — tracks which window owns which conversation (the component named
`ui` is the desktop bridge, not this tool). A lease lasts 20 s, and expired
leases are swept lazily on each request — no timer thread exists. Display
numbers ("Niffler 1", "Niffler 2") are monotonic for the harness's lifetime.
This is
coordination, not authentication: it decides which window renders a
conversation and nothing more. After `/restart` the successor adopts its
predecessor's ui id from a handoff record (TTL 120 s, keyed by bus +
workspace), so the conversation and its "Niffler N" label survive.

### Store engines

The store's **bus contract is the artifact**: `put/put_many/get/list/search/del`,
`expectRev` optimistic concurrency, id-ordered lists (docs/WIRE.md).
Two engines implement it and register as component `store` with identical
tools — consumers never learn which engine is live. Selection is a boot-time
choice: `NIF_STORE_BACKEND=sqlite|tidb` (default `sqlite`); core resolves the
manifest entry's binary accordingly and refuses to boot on an unknown value. A
binary that was never built is only warned about (the store is `required`, so
core stops there) and is never silently swapped for another engine's
database.

**`search`** is the server-side filter (`{kind, query, idPrefix?, rank?,
snippet?, offset?, limit?, after?}` — find conversations by id/title or
messages by content without downloading the whole kind; niffler-tui's
`/session` uses it, and `context_recall mode: search` builds transcript
retrieval on it, issue #51). Semantics are contract in every engine:
per-kind indexed fields (conversation = id + title, message = id +
content and reasoning text, capped at 16KB per document in total, others = id
only), case-insensitive
**prefix** matching of every query word (AND), everything non-alphanumeric
inert so user input needs no escaping, `idPrefix` narrowing to one id
space (LIKE metacharacters escaped, never widened), and two documented
orderings: `list`'s id cursor by default, or relevance (`rank: true`,
`offset`/`nextOffset` paging) where an index exists — every reply carries
`ranked: true|false`, and `snippet: true` attaches a span-marked one-line
window per hit. Engines differ only in how they answer: **sqlite** keeps
an FTS5 index (`docs_fts`, rowids shared with `docs`, maintained in the
same transaction as the document and rebuilt from `docs` at startup
whenever the two disagree — derived state, safe to drop), ranking with
bm25 and marking snippets with `snippet()`, while **tidb** has no index
and scans the kind in id order with the same matcher (equivalent results,
O(documents of the kind) per call; `rank: true` is accepted and answered
`ranked: false`, `offset` still pages the match set).

**Vector search** is the same tool's second mode: `{kind: "embedding",
model, vector, limit?}` returns the nearest embeddings by **cosine
distance** (`{items: [{id, rev, value, distance}], hasMore, ranked: true,
vector: true}`), with `model` and `kind` applied *inside* the search so `k`
neighbours come back rather than a post-filtered shortfall. Embeddings are
ordinary documents (`{model, dimensions, vector, source?, sourceId?}`), so
the document contract is unchanged and a producer writes them like any
other doc: chunk → `llm.embed` → `store.put`. `dimensions` must equal
`len(vector)` or the write is refused with `bad-embedding` — a document
stored but not indexed is unfindable, with no error anywhere to explain it.
`model` is required on a query because two models are different embedding
spaces. Different widths live in separate indexes and are never compared.
The index is derived state (`vec0` tables, partitioned by kind and model,
one per width): maintained in the write transaction, rebuilt from `docs` at
startup on disagreement, safe to drop. Only the sqlite engine implements it
so far; tidb answers `code: "unsupported"` rather than running a text
search and calling it a success (docs/WIRE.md "Store contract").

**TiDB schema changes must avoid `DROP PRIMARY KEY`.** Since v5.0 every TiDB
table has a *clustered* index, and v8.5 refuses
`ALTER TABLE ... DROP PRIMARY KEY` with Error 8200 ("Unsupported drop primary
key when the table is using clustered index"). A migration that needs a
different primary key is a table rebuild: create the new shape, `INSERT ...
SELECT`, then one atomic `RENAME TABLE old TO scratch, new TO old`. Because TiDB
DDL is **not** transactional, write such a migration to converge on a
partially-applied state (`DROP TABLE IF EXISTS` the scratch, `ADD COLUMN IF NOT
EXISTS`), or a half-applied file leaves a schema goose cannot retry — which is
exactly how the tidb engine came to be unbootable while the sqlite suite stayed
green. The live engine suite only runs with a DSN:

```bash
docker run -d --rm -p 4000:4000 --name niffler-tidb pingcap/tidb:v8.5.0
NIF_STORE_TIDB_DSN='root@tcp(127.0.0.1:4000)/test' make test-store-tidb
```

A SQLite-only green build proves nothing about TiDB DDL.

- **sqlite** (default, `var/bin/store-sqlite`, Go): the same document
  contract on SQLite. Documents live verbatim as JSON TEXT; `put` is one
  atomic statement (doc + rev move together — the KV engine's two-key
  crash window is gone); schema via embedded goose migrations; cgo driver
  (`mattn/go-sqlite3` with `sqlite-vec` compiled in — the only prerequisite
  is a C compiler, which Nim already needs; the target builds with
  `CGO_ENABLED=1 -tags sqlite_fts5`, the tag being load-bearing because
  mattn ships FTS5 off and `docs_fts` needs it). `vec_version()` is logged at
  boot, so a build that lost the extension fails loudly instead of silently
  losing vector search. Data file `var/store.db` (WAL),
  introspectable with any SQLite tool (`sqlite3 var/store.db 'select kind,
  count(*) from docs group by kind'`), attachable read-only from DuckDB
  for offline analytics. Default since context compaction landed: the
  context projection needs the atomic write and a range-readable list
  (docs/research/COMPACTION.md §2). The SQLite pragmas are code-resident, not
  configurable (`_txlock=immediate`, WAL, `synchronous(NORMAL)`, a 10 s
  `busy_timeout`, one pooled connection), and the goose migration is applied
  automatically at startup.

- **tidb** (`var/bin/store-tidb`, Go): the same schema over the MySQL
  protocol (go-sql-driver) — a network-shared store any number of
  harnesses can serve from. `NIF_STORE_TIDB_DSN` points at the cluster
  (`root@tcp(host:4000)/niffler`; single-node docker:
  `docker run -p 4000:4000 pingcap/tidb`). `value` stays MEDIUMTEXT, not
  the native JSON type — binary JSON normalizes key order and number
  precision, breaking the verbatim-document contract. `search` scans the
  kind in id order with the shared matcher; TiDB has no usable full-text index
  for this contract.
  `kind`/`id` are utf8mb4_bin: byte-exact equality, byte-order list
  sorting and case-sensitive LIKE prefixes (contract parity with the
  other engines). No flock — the cluster is shared state by design; row
  locks (`SELECT … FOR UPDATE`, pessimistic transactions) arbitrate
  writers and the rev counter stays the optimistic-concurrency check.
  Works against plain MySQL 8 too. The DSN user needs the rights goose
  requires to create its version table and apply migrations; connect/read/
  write timeouts are hardcoded (5 s / 60 s / 30 s), and the engine holds a
  single pooled connection (one session, so a `FOR UPDATE` transaction's
  statements stay together) — N harnesses on one cluster hold N connections
  and share no pool.

Beyond root and engine selection the engines take no configuration: file
paths, lock paths, pragmas, timeouts and pool sizes are code-resident
(`NIF_ROOT` decides the root, `NIF_STORE_BACKEND` the engine,
`NIF_STORE_TIDB_DSN` the cluster).

The file-backed engine (`sqlite`) enforces single-writer the same way: one
process owns the file (flock; kernel-released on crash), everyone else speaks
envelopes. `tidb` has no file to lock — the cluster is shared state by
design, and row locks plus the rev counter arbitrate between harnesses.

On any one bus, core admits at most one `store` PID. Both shipped engines
request `reg.admit` before subscribing to `svc.store.call`, on first connect and
on re-attach; a second `store` — a stray test root, another clone, or a recovery
that landed on the wrong bus — is refused and closes its connection without
taking any store calls, even when its contract and root match. The existing PID
may re-announce after recovery, and the flock still protects the SQLite file.
Admission is a cooperative boundary, not authentication: retire old binaries
that never request it, and restart core and stores together. It holds
independently of the engine and of the root — a second data file does not buy
a second store (see [WIRE.md](WIRE.md) "Subjects").

`list` is a **page**, not a complete view: `limit` defaults to 100 and is
clamped to 1000, and the reply carries `hasMore` plus a `nextAfter` id cursor.
Pass `nextAfter` back as `after` to walk the rest — `after` is exclusive, and
`nextAfter` is absent when `hasMore` is false. The store keeps full histories,
so a long conversation does not fit in one call; core's own full-kind reads
(resume, `session_info`, `conversation_delete`) page automatically, and fail
closed on a partial read — `hasMore: true` with no advancing cursor is an
error, never end-of-data (`storeListAll`, core/dispatch.nim).

The store contract is one test run against every engine: `make test-store`
(the default engine), `make test-store-tidb`
(needs `NIF_STORE_TIDB_DSN`, otherwise it prints SKIP); `t_store_paging` pins
the `after`/`hasMore`/`nextAfter` cursor semantics that resume and migration
depend on.

### Barrel storage was removed (0.4.0)

The Nim/BitBarrel engine (`var/bin/store`, `var/barrel-db`) and the
`niffler-store-migrate` tool are gone. The store engines are **SQLite**
(default, `var/store.db`) and **TiDB**; switching engines still never moves
data, so a harness whose history is in `var/barrel-db` refuses to boot rather
than opening an empty `var/store.db` and looking like it lost every
conversation:

```
core: this harness has conversation history in var/barrel-db, but barrel
      storage was removed in 0.4.0 — the engines are SQLite (default) and
      TiDB now.
core: nothing was modified; var/barrel-db is untouched.
core: move that history with an older Niffler (0.3.x shipped
      niffler-store-migrate), or start this checkout on a fresh SQLite store.
```

To move the data, use a **0.3.x checkout**: `niffler-store-migrate --root
<root>` runs offline (its own private NATS server and store processes, source
data never edited), replays every document of the kinds it probes into a fresh
target and verifies per kind. A migrated root keeps `var/barrel-db` untouched
beside `var/store.db`; once you are satisfied with the result you can delete the
old file yourself.

## State and configuration

Niffler has no single config file. State is separated by lifetime: environment
for boot decisions, store documents and conversation headers for durable choices,
user/project files for editable configuration, and client-local display state.
`var/` mixes durable data with derived output: **never delete it wholesale**.
`make clean` removes only binaries and compiler caches, preserving the database,
instance identity, benchmark results, plugin trees and agent-built source.

`builder.build` keeps agent-built source under `var/build/` and binaries under
`var/bin/`; the persisted `component` record stores neither. After cleaning,
missing binaries are skipped at boot with a warning. Rebuild them with
`builder.build` + `core.spawn`, or drop obsolete records with `core.remove`.

| Where | What | Lifetime |
|---|---|---|
| **Environment / `.env`** | all `NIF_*` variables (table below): boot & bus, LLM connection, per-component tuning. `.env` (root, gitignored) holds secrets and local overrides; shell env wins; reference copy with defaults in `.env.example` | process lifetime — components read env once at boot, so a change needs `core.kill` + `core.spawn`. A variable *exported in the shell that started core* is inherited by every child and needs a harness restart instead |
| **The store** (kind table in [The store](#the-store)) | conversation headers, messages, the `provider` registry (credentials included), frozen per-conversation toolsets, the slash table, plugin/component install records, subagent job/lineage records, fabric programs, MCP server configs | durable — the harness's database |
| **Conversation header** (`conversation` kind) | per-conversation choice: provider, providerOverride, model, modelOverride, thinking, profile, title, budgets/token meters — set through the `session` call (`/model`, `/effort` in UIs) and echoed in turn results | per conversation |
| **Home / project files** | skills: workspace `.agents/skills` > `~/.agents/skills` > bundled `skills/` (compiled fallback); LSP registry `~/.config/niffler-lsp/servers.json` (`NIF_LSP_REGISTRY`) | durable, user-editable |
| **Edit undo + seen state** | Not a home file any more: one **store document per (conversation, file)** — kinds `edit-undo` (last pre-edit bytes, for `undo_last_edit`) and `edit-seen` (observed digest/size/lines, for unchanged-read stubs and the `E_STALE` gate), ids `<session>:<absolute path>`. The same shape carries the **skills load ledger** — kind `skill-load`, ids `<session>:<skill name>` — which is what makes `skill_load` idempotent per conversation. All three kinds are scoped to the conversation that owns them and deleted with it (`conversation_delete` sweeps them). `edit-undo`/`edit-seen` used to share `$XDG_CONFIG_HOME/niffler-edit/undo.json`, rewritten in full on every mutation — machine-global, unbounded, and the reason a 27-file bulk replacement once held the edit component's pump for 53 s. Deleting these documents loses only undo history, read stubs and load notices, never file content | durable, store-backed |
| **`var/`** (gitignored) | `bin/` built binaries, `logs/` bus JSONL and per-component JSONL (`.1`…`.N` rotations) plus child logs, `models/` catalog cache, `nats-url`/`nats-pid` bus claiming, `processes/` spools (`pN.out`/`pN.err` per start, wiped at boot; ids continue from the persisted counter instead of restarting at `p1`), `repomap-tags/` per-file tags cache (`{mtime, tags}` JSON keyed by the sha1 of the absolute path; empty results are never cached), `fetch/`, `captures/`, `store.db` (the SQLite engine's file — the only file-backed engine) plus its `.lock`, which exactly one `store` process may hold at a time | mixed durable state and regenerable output; never delete wholesale |
| **Browser localStorage** | display only: reasoning/tool-card detail levels, locale (`niffler-think`, `niffler-tools`) | per browser |
| **Repo files** | `manifest.yaml` (shipped component registry), `skills/` (bundled skills), build files (`config.nims`, `*.nimble`, `Makefile`) | versioned |

Precedence rules worth knowing: shell env beats `.env`; an active `provider`
beats `NIF_OPENAI_*`; a conversation's frozen toolset snapshot beats live
catalog (that is what makes resumes byte-stable); the skill trees shadow in
the order project > bundled > home > config. The `lsp` component
additionally treats build files (`go.mod`/`go.work`, `tsconfig.json`/
`package.json`, `*.nimble`/`config.nims`, `Cargo.toml`) as repo *markers* —
where to walk from, not configuration it parses, while `repomap` lists such
marker files as bare entries in its map; `skills` uses fixed directories
only.

The env-var half of this table is the candidate to move into the store as
global settings with a `/settings` command — the design (precedence
`conversation header > store settings > env > code default`, which keys move
in phase 1, which stay env forever) is `research/SETTINGS.md`.

## Environment variables

All components load the harness root's `.env` (never a working directory's —
see [The `.env` file](#the-env-file)) and inherit core's environment. `NIF_BIN_DIR`, `NIF_BUILD_LOCK`, `NIF_STORE_BIN`, `NIF_REPO_ROOT` and `NIF_LSP_BIN` are build- and script-only knobs (`NIF_NATS_CLI` is the exception — the bash demo `examples/dialog/dialog.sh` reads it as its last-resort nats CLI): they steer `make` and `scripts/` and are never consulted by a shipped component — the test-only `ctxtest` fixture reads `NIF_REPO_ROOT` to load the fabric examples — so they are not part of the runtime table below. `NIF_LSP_BIN` still has a row there: it is the `make install-lsp` target directory, whose default (`~/.local/bin`) the `lsp` component also searches. The full set:

| Variable | Meaning | Default |
|---|---|---|
| `NIF_ROOT` | the harness root (repo). Core derives it from its binary location if unset, and sets it for all children. Components use it to find the SDK, `var/`, `.env`. Every component runs with **cwd = NIF_ROOT**, so the agent's `bash pwd` is always the home — regardless of where you launched the harness | `<binary location>/../..` |
| `NIF_BASH_SANDBOX_MAP` | `<absolute-dir>=<image>` lines (longest matching prefix of the command's `cwd` wins; entries and `cwd` are compared on resolved real paths, so a symlinked spelling still matches) that make the `bash` tool run every command — foreground and `run_in_background` alike — as `docker run --rm --network none` with only that workspace root bind-mounted at the same path (the image's toolchains and caches, the workspace, and nothing else). Written by hosted-benchmark lanes (the DeepSWE port); a `cwd` that matches no entry fails the call loudly (exit 125) rather than running unsandboxed. Takes precedence over `NIF_BASH_NET` | unset |
| `NIF_BASH_CONTAINER_MAP` | `<absolute-dir>=<container>` lines that, with `NIF_BASH_SANDBOX_MAP`, run matching commands in a **persistent** offline container instead of a fresh `docker run --rm` per command: `docker exec --user <host-uid>:<host-gid>` with `HOME=/root` and the matched workspace as the working directory, so `/tmp`, caches, background services and host-side edit/git ownership survive between calls. A matched sandbox root with no container entry refuses (exit 125) rather than falling back to the host. Written by hosted-benchmark lanes; ignored without `NIF_BASH_SANDBOX_MAP` | unset |
| `NIF_SANDBOX_STRICT` | `1` makes an operator-env guard (`NIF_BASH_SANDBOX=on`) launch with **strict** reach — the host root is not mounted, so reads reach only the workspace, approved roots and a reviewed runtime set — instead of the default `compat` (writes confined, host readable). A conversation whose own sandbox policy is enabled always asks for strict. A strict launch **refuses** rather than degrading to Landlock (writes-only, reads unconfined); `NIF_SANDBOX_ALLOW_DEGRADED=1` still permits that degradation for a compat launch only. `make doctor` reports which backend a host can actually provide | unset (compat) |
| `NIF_BASH_SANDBOX` | `on` runs every **foreground** `bash` command through the `niffler-sandbox` launcher (see [Shell guard and read masks](#shell-guard-and-read-masks)): workspace writable at its own path, the rest of the host bind-mounted read-only, private `/tmp`, fresh `/proc`, no network and no bus. `off` (the default) is unguarded. Any other value refuses. The workspace comes from the runner's session context, else `NIF_BASH_SANDBOX_ROOT`; a guarded `run_in_background` call is refused rather than run unguarded, and the guard cannot be combined with `NIF_BASH_SANDBOX_MAP` | `off` |
| `NIF_BASH_SANDBOX_ROOT` | workspace path for a guarded command that has **no** session context (a bare `cli` call). A conversation turn supplies the workspace itself, so this is only for direct bus calls | unset |
| `NIF_BASH_SANDBOX_MASKS` | operator-owned exact paths, one per line (absolute, or relative to the workspace), hidden from reads **and** writes: `read`, `grep`/`files`, `repomap` and skill resources refuse them, symlink and hard-link aliases are refused, and the shell guard binds `/dev/null` over each so a guarded command cannot read them either. Active whether or not the shell guard is on. A mask is a mask, not a confidentiality boundary: it removes what would have been returned, and cannot hide the same bytes behind an undeclared path or a copy taken before it was configured. A configured but missing path refuses rather than dropping the protection | unset |
| `NIF_SANDBOX_BACKEND` | `landlock` forces the Landlock backend instead of preferring bubblewrap. Landlock confines **writes only** — reads stay unconfined — so it is the degraded option, and the probe says so in its detail line | auto (prefer `bwrap`) |
| `NIF_SANDBOX_ALLOW_DEGRADED` | `1` accepts the writes-only Landlock backend when bubblewrap is unusable (typical on Ubuntu 23.10+, where AppArmor refuses unprivileged user namespaces). Without it, a host that cannot enforce the full promise runs nothing and says why — there is no silent fallback | unset |
| `NIF_BWRAP` | path to the `bubblewrap` binary, overriding the `PATH` lookup (tests and non-standard installs) | `PATH` |
| `NIF_BASH_NET` | `off` runs `bash` commands in a host `unshare` network namespace (loopback up, no routes) — the lightweight variant, used only when `NIF_BASH_SANDBOX_MAP` is unset; needs unprivileged user namespaces (Ubuntu's AppArmor refuses them without root). Off Linux, or with no `unshare`, the call fails (exit 125) | unset |
| `NIF_NATS_URL` | bus address. In the **environment** (tests, bench, scripts): attach-only — core uses exactly that bus. Declared in **`.env`** (or the well-known `nats://127.0.0.1:4222`): the clone's **home bus** — claimed when free, attached to only when the answering core serves this root (identity via the catalog's `root` field), yielded loudly to a foreign core or bare nats-server (isolated random bus instead; a recorded leftover `var/nats-pid` is reclaimed first), and written to `var/nats-url` | auto |
| `NIF_NATS_SPAWN` | `1` forces an isolated core-owned bus on a random port — never 4222, never attaches (dev clones and tests). With an explicit `NIF_NATS_URL` the URL wins | unset |
| `NIF_AUTOSTART` | set by an SDK's `ensureHarness` when a UI had to spawn core: that core exits when the last interactive client departs (see Starting and stopping) | unset |
| `NIF_AUTOSTART_IDLE_S` | seconds after the last interactive departure before an autostarted core exits | `10` |
| `NIF_AUTOSTART_BOOT_S` | seconds an autostarted core waits for its first interactive client before giving up | `60` |
| `NIF_ENSURE_ATTACH` | `0` makes `ensureHarness` skip attaching and always spawn a core (tests) | `1` |
| `NIF_INSTANCE_ID` | stable document-owner identity for this instance (32 lowercase hex). Unset → `$NIF_ROOT/var/instance-id`; with neither the store serves the legacy owner `''` (single-instance/test only, never for several harnesses on one dataset). Required for every instance on a shared TiDB cluster and recommended where the root is not persistent; never copy it between instances. The store resolves it once at startup — it is never a tool argument | unset (identity file) |
| `NIF_STORE_BACKEND` | store engine selected at boot: `sqlite` (default → `var/bin/store-sqlite`) or `tidb` (→ `var/bin/store-tidb`); anything else refuses to boot. All engines register as component `store` with identical tools — see [Store engines](#store-engines). An un-migrated barrel (history in `var/barrel-db`, no `var/store.db` yet) makes core refuse to boot rather than open an empty database over it. A missing engine binary (`var/bin/store-sqlite` absent) warns and skips the store like any other missing component binary — there is no barrel fallback | `sqlite` |
| `NIF_STORE_TIDB_DSN` | TiDB/MySQL DSN for the `tidb` store engine, e.g. `root@tcp(127.0.0.1:4000)/niffler` (docker single-node: `docker run -p 4000:4000 pingcap/tidb`). Required for that engine — no local default; the component refuses to boot without it. Sessions are forced to UTC unless the DSN sets `time_zone`. The account needs rights for goose's DDL migrations, applied at every boot (a fresh database, then each new migration as it ships); the connect/read/write timeouts (5 s/60 s/30 s) and the single pooled connection are code-resident, not env-tunable | unset |
| `NIF_GIT_MIRROR` | host prefix replacing `https://github.com` when the `plugins` component clones packages (e.g. `https://cnb.cool` or a Gitee mirror) — API/search endpoints stay on GitHub | unset |
| `NIF_NPM_REGISTRY` | npm registry for `builder` ts-component installs (e.g. `https://registry.npmmirror.com`) | npm default |
| `NIF_OPENAI_API_KEY` | API key for the LLM adapter (`llm`). Required for any conversation turn; with no key at all the adapter refuses before any HTTP request (`provider "default": no API key (set NIF_OPENAI_API_KEY or NIF_LLM_PROVIDERS apiKey)`), which is a different symptom from a key that exists but is rejected (HTTP 401/403) | — |
| `NIF_OPENAI_BASE_URL` | OpenAI-compatible endpoint | `https://api.openai.com/v1` |
| `NIF_OPENAI_MODEL` | model name | `deepseek-chat` |
| `NIF_OPENAI_PROVIDER` | models catalog provider id for the default LLM connection; common endpoints are inferred when unset | inferred |
| `NIF_OPENAI_CONTEXT` | explicit context window (tokens) the llm reports to core's context guard. Resolution order: stored provider `context` → this → `models` catalog → `llm`'s built-in table (`deepseek-chat`/`deepseek-reasoner` 1M, `syn:large:text` 524288, `zai-org/glm-5.3-flash` 524288 — code-resident, so a new model needs a source change) → 128000 (the `llm-openai` swap-in example resolves only `NIF_OPENAI_CONTEXT` → a two-entry `deepseek-chat`/`deepseek-reasoner` table → `128000`, and re-reads the variable on every call) | `models` catalog, then the built-in table, then `128000` |
| `NIF_AGENT_MODEL_WEAK` / `NIF_AGENT_MODEL_MEDIUM` / `NIF_AGENT_MODEL_STRONG` | exact model ids used by a fresh subagent when `modelTier` is requested; a child tier is clamped to the parent's configured tier | unset |
| `NIF_AGENT_DEFAULT_TIER` | tier ceiling used when the parent's exact model is not present in the configured ladder (`weak`, `medium`, or `strong`) | `strong` |
| `NIF_AGENT_WAKES` | consecutive autonomous wake turns a conversation may run after a background subagent settles while it is idle (docs/WIRE.md "Autonomous wake"); the human's next message resets the budget, `0` disables waking (the notice then waits for the next turn's pull drain) | `3` |
| `NIF_AGENT_NOTICE_HOLD` | `0` lets a turn close even when a settlement notice arrived during its final step (the notice waits for the next turn's drain); by default the turn is held open one extra step so it cannot close over a child that just finished (docs/WIRE.md "Busy-parent inbox") | `1` |
| `NIF_LLM_PROVIDERS` | JSON object of named providers `{nickname: {baseUrl, apiKey, model, context, catalog, protocol?, authType?, accountId?, stripPrefix?}}` the `chat` tool's `provider` arg resolves. `protocol` is `openai-chat` (default), `anthropic` or `openai-codex`; `authType` defaults to `api_key`; `stripPrefix` rewrites a namespaced id (`alibaba/glm-5.2` → `glm-5.2`) for gateways that route on the canonical id; `accountId` is the ChatGPT account id the Codex lane's headers carry, derived from the OAuth token when the record does not hold one (with neither, the call fails with `OpenAI Codex OAuth token has no ChatGPT account id; sign in again`). Malformed JSON and a missing `apiKey` each fail the call explicitly. The provider registry (`provider` component) supersedes the default when active | `{}` |
| `NIF_MODELS_URL` | models.dev-compatible catalog base or JSON endpoint | `https://models.dev/api.json` |
| `NIF_MODELS_PATH` | pinned local baseline catalog: while set, this file *is* the baseline — the component never downloads `NIF_MODELS_URL` (not even with `models_refresh {force: true}`) and picks up changes to the file on the next refresh. Plugin sources and `NIF_MODELS_OVERRIDE` still apply | unset |
| `NIF_MODELS_OVERRIDE` | local JSON Merge Patch applied after every plugin source | unset |
| `NIF_MODELS_OFFLINE` | `1` stops the component downloading models.dev; the cached/seed baseline and every plugin source are still used and source tools are still called. Combine with `NIF_MODELS_REFRESH_INTERVAL=0` for a fully static catalog | unset |
| `NIF_MODELS_CACHE_DIR` | catalog and source-patch cache | `$NIF_ROOT/var/models` |
| `NIF_MODELS_CACHE_TTL` | minimum age before refetching the baseline; `0` disables the cache window, so every refresh refetches it | `5m` |
| `NIF_MODELS_REFRESH_INTERVAL` | background refresh interval; `0` disables | `1h` |
| `NIF_FETCH_DIR` | large fetch results and temporary extraction files | `$NIF_ROOT/var/fetch` |
| `NIF_FETCH_ALLOW_PRIVATE` | `1` (also `true`/`yes`) allows the `fetch` tool to contact loopback/private/link-local destinations; use only for trusted local development services | unset (blocked) |
| `NIF_MCP_DIRECT_THRESHOLD` | number of cached tools a configured `expose: direct` MCP server may publish directly; larger servers are deferred to progressive discovery | `10` |
| `NIF_MCP_BRIDGE_BIN` | explicit path of the mcp-bridge binary | `<root>/var/bin/mcp-bridge` |
| `NIF_PROCESSES_SPOOL_CAP` | `processes` spool size before a background process's output file is truncated to its tail on the next poll — the kept tail is `min(2 MiB, cap div 2)`. **Superseded by the `processes.limits` domain** (a stored value wins; this is the migration path and the bench seam). A stored value at or below zero falls back rather than emptying a spool | `33554432` |
| `NIF_PROCESSES_POLL_CHUNK` | maximum new bytes one `process_poll` returns per stream (kept below the spool cap so a burst is always split; clamped to 1 KiB-1 MiB). **Superseded by `processes.limits`** the same way | `65536` |
| `NIF_LSP_REGISTRY` | absolute path of the language-server user registry (`servers.json`) | `$XDG_CONFIG_HOME/niffler-lsp/servers.json` |
| `NIF_LSP_WARM_MAX` | heavy (index-holding) language servers pre-started per workspace on `ev.workspace.opened` | `2` |
| `NIF_LSP_WARM_CHEAP` | cheap (non-indexing) servers pre-started, from their own budget — they never displace a heavy pick | `1` |
| `NIF_LSP_WARM_TOTAL` | ceiling on processes pre-started per workspace | `4` |
| `NIF_LSP_BIN` | install directory used by `make install-lsp` (server wrappers and the user-local JDK); also resolved as a default fallback bin dir | `~/.local/bin` |
| `NIF_LSP_BIN_DIRS` | extra directories searched for server binaries beyond PATH (colon-separated; a leading `~` means your home directory) | — |
| `NIF_TRAFILATURA` | Trafilatura executable path/name; `off` disables external extraction | auto-detect `trafilatura` on `PATH` |
| `NIF_LOG_LEVEL` | SDK structured-log publication threshold (`debug`, `info`, `warn`, `error`). Core's `--log=<level>` flag sets it for core and every component it spawns | `info` |
| `NIF_RECONNECT_GRACE_S` | seconds an SDK component tolerates an unreachable bus before it **re-attaches**: re-resolve the URL (`NIF_NATS_URL` → `$NIF_ROOT/var/nats-url`, so a core restarted on a new port is found; components never fall back to a guessed well-known port), validate that the answering core serves this root before subscribing, redial (with exponential backoff in Nim), rebuild every subscription and re-publish `reg.publish`; a refused candidate is retried on the next discovery pass instead of joined. Deliberately above the NATS client's own reconnect budget (~2 min), so a shorter outage never triggers it; a value that is not a positive number leaves the default. All three SDKs implement it; TypeScript measures health with a periodic `flush()` and re-resolves the same way | `180` |
| `NIF_STUCK_REPEATS` | consecutive identical dispatches (same tool, same arguments, same result) that end a turn as `stuck`; `0` disables detection. A repeating call whose result CHANGES is progress and never trips it, and a dispatch that died with `component-exited`/`session-runner-exited` breaks the run rather than counting | `4` |
| `NIF_NATS_DIAL_TIMEOUT` | seconds allowed for a Go SDK component's initial NATS handshake (and reattach). A relayed bus reached through `ssh … incus exec … cli relay` pays process spawn plus a fresh TCP connect before INFO arrives, which nats.go's 2 s default cannot meet; values 1–600 are honoured, anything else leaves the default | `15` |
| `NIF_LLM_MAX_RETRIES` | additional attempts for transient LLM failures (429/5xx/overloaded/connection drop) with exponential backoff; each retry announces `ev.session.<id>.retry`. Auth/quota/bad-request errors always fail fast | `2` |
| `NIF_LLM_MAX_STREAM_RETRIES` | additional attempts when a streamed response drops mid-flight — budgeted separately from the general case because a dropped stream may already have billed output | `2` |
| `NIF_LLM_MAX_CONNECT_RETRIES` | additional attempts for connect/dial failures | `2` |
| `NIF_LLM_RETRY_AFTER_CAP_MS` | upper bound honored from a server `retry-after` hint: `llm` wraps the HTTP client, parses `Retry-After` (seconds or an HTTP date) and appends `; retry-after-ms: <n>` to the provider's error so core can honor the wait without every adapter depending on the same client library; a hinted wait longer than this cap is clamped, and an invalid or absent header leaves the error untouched | `3600000` |
| `NIF_LLM_TIMEOUT_MS` | ceiling for one `llm` `chat` completion; slow reasoning models (e.g. GLM thinking=max via llmgateway) can exceed the default on a single response | `300000` |
| `NIF_CTX_RESERVE` | output tokens held back by context admission; defaults to the model's resolved catalog output cap, `16384` when unknown; `0` disables the reserve | catalog output cap |
| `NIF_COMPACTION_TOOL` | contract-v1 candidate tool selected by the runner; empty disables summarization but not prune/trim/error admission | `compaction_propose` |
| `NIF_COMPACTION_TIMEOUT_MS` | whole candidate-call deadline, clamped to 5000–600000 ms; the runner passes it as the dispatch bound (`budget.timeoutMs`) and the candidate tool's own `x-harness.timeoutMs` is the same 600000 ceiling, so a configuration up to the clamp is what the runner actually waits for (a value above the clamp still only extends the component's auxiliary-call deadline — the runner gives up first and the snapshot waits for the 600 s sweep) | `90000` |
| `NIF_COMPACTION_MAX_LLM_CALLS` | auxiliary summarization call budget granted to one attempt, clamped to 1–16; a candidate reporting more calls than granted is rejected as invalid, and the granted count scales the request's `maxTotalInputTokens`/`maxTotalOutputTokens`. The shipped `compaction` component makes one auxiliary call per chunk of a covered span too large for one request (each chunk fits the model window, `budget.maxInputTokensPerCall`, and is merged into the partial checkpoint the previous call produced), retries once with a doubled output cap and `reasoning_effort: "low"` when a summary is cut off at the cap, and reports the actual `llmCalls` count — the budget is for a summarizer that iterates | `4` |
| `NIF_COMPACTION_MAX_SUMMARY_TOKENS` | per-call checkpoint output cap, clamped to 128–32768 and floored at 128 by the shipped component | `4096` |
| `NIF_OBSERVE_RING` | messages retained in observe's global ring; accepted range 1–10000, outside it the component exits non-zero | `2000` |
| `NIF_OBSERVE_RING_BYTES` | approximate wire bytes retained in the global ring; accepted range 65536–104857600 | `16777216` |
| `NIF_OBSERVE_ENTRY_BYTES` | maximum retained bytes per observed message; accepted range 1024–1048576, and a larger message is kept as a base64 preview of three quarters of the cap | `65536` |
| `NIF_OBSERVE_MAX_PROBES` | active + stopped probes retained at once; accepted range 1–256, and at the bound the next `observe_listen`/`observe_trace` fails with `probe limit reached` | `32` |
| `NIF_OBSERVE_PROBE_BYTES` | retained bytes per probe; accepted range 65536–16777216, entries are evicted oldest-first and a single entry above the cap is counted in `dropped` | `2097152` |
| `NIF_OBSERVE_CAPTURE_DIR` | confined directory for `observe_dump` | `$NIF_ROOT/var/captures` |
| `NIF_OBSERVE_CAPTURE_BYTES` | aggregate generated-capture quota; oldest files are pruned. Accepted range 65536–1073741824, and when even pruning cannot fit a dump the tool fails with `capture directory quota is exhausted` | `67108864` |
| `NIF_OBSERVE_MONITOR_URL` | explicit nats-server HTTP endpoint for an external/reused bus | core discovery file |
| `NIF_LOGFILE_DIR` | JSONL output directory — an absolute path is used as-is, a relative one resolves against the harness root | `$NIF_ROOT/var/logs` |
| `NIF_LOGFILE_SUBJECTS` | comma-separated NATS patterns to persist, validated at boot: a malformed or over-512-byte pattern, more than 64 unique patterns, or an empty list makes the component exit non-zero | `ev.log.>` |
| `NIF_LOGFILE_MAX_BYTES` | active bytes per JSONL file before rotation; accepted range 256–104857600, outside it the component exits non-zero | `10485760` |
| `NIF_LOGFILE_KEEP` | retained rotated generations (`0` disables); accepted range 0–100, and generations above the value are deleted at every boot | `5` |
| `NIF_LOGFILE_MAX_FILES` | component-specific files before fallback to `bus.jsonl`; accepted range 1–1024, and JSONL files already present at boot count toward it | `64` |
| `NIF_LOGFILE_SCAN_BYTES` | maximum bytes examined by one `logfile_search`, accepted range 1024–104857600 and shared across all files of that search | `16777216` |
| `NIF_LOGFILE_DIRECTORY_ENTRIES` | maximum candidate JSONL paths enumerated per query; accepted range 100–100000, applies to `logfile_paths` too, and the truncation is reported as `directoryTruncated` | `10000` |
| `NIF_AUTO_APPROVE` | `1` → the approval gate (below) is bypassed, and every `/limit` keep-going question is answered with yes (it implies `NIF_AUTO_CONTINUE`). For headless automation only; never set it in a session you care about | unset |
| `NIF_AUTO_CONTINUE` | `1` → a turn that reaches one of the conversation's soft limits (`/limit`) keeps going without asking (`NIF_AUTO_APPROVE=1` implies it). For headless automation only | unset |
| `NIF_APPROVALS_DEFAULT` | `auto` → conversations nobody has decided about **start in auto approval** (as if `/approvals auto` had been set): gated tools are granted loudly, per conversation. This is the resident/remote alternative to `NIF_AUTO_APPROVE` — it is a FALLBACK, so an explicit `/approvals ask` still gates that one conversation, and clearing (`/approvals` with an empty argument) returns it to the default. Any other value (or unset) means the ordinary per-call gate. It also covers a **direct, context-free** core call — one with no conversation at all, such as `core.spawn` issued by a component (`plugin_install` installing a package): core's own gate has no session or caller to consult there, so the instance default is the only authority left, and without it a detached instance could never install a plugin. Nuance worth knowing: the conversation header is the record of a human's decision, so an unreadable header (store outage) counts as undecided and the default applies — on an `auto` instance a store outage therefore opens the gate rather than stalling it | unset (`auto` in `server.sh`'s user service) |
| `NIF_LOCK_TTL_MS` | write-lease lifetime for the `locks` component (docs/research/WRITE-ARBITRATION.md). A lease is released when its call finishes; the TTL is the backstop for a runner that dies mid-call, after which the path is claimable again | `600000` |
| `NIF_MAX_TURN_ROUNDS` | hard LLM-round ceiling per turn; an explicit per-session `maxRounds` may narrow it | `1000` |
| `NIF_MAX_DIRECT_TOKENS` | estimated-token cap on a conversation's direct toolset for `invoke {sticky: true}` promotion; a promotion that would exceed it is deferred and reported in the tool result | `4000` |
| `NIF_REVIEW_HINT_MIN_CHARS` | character length of a fresh conversation's first user message at or above which the `systemprompt` component inserts its independent-review instruction mid-prompt; `0` or a negative value disables the guidance | `1200` |
| `NIF_PROFILE` | default named tool profile for new conversations, used when the `session` call carries no `profile` argument | unset |
| `NIF_AGENT_MAX_DEPTH` | caps how deep `agent_spawn` delegation may nest (core enforces at dispatch; the agent component mirrors it). `0` forbids delegation; spawn tools stay visible at the cap | `1` |
| `NIF_HOOKS_EVENTS` | comma-separated bus subjects the hooks component watches, with NATS wildcards (`*` one token, a trailing `>` the rest). Read at boot — a config change is `core.kill` + `core.spawn` | `ev.session.*.turn` |
| `NIF_HOOKS_<SUBJECT>` | the shell command run for one watched subject (dots and wildcards become `_`, with `*.` and `>.` collapsing: `ev.session.*.turn` → `NIF_HOOKS_EV_SESSION_TURN`, `ev.log.>` → `NIF_HOOKS_EV_LOG__`); event payload piped to stdin as JSON | unset |
| `NIF_HOOKS_TIMEOUT_MS` | per-hook timeout, clamped to 100–60000 ms; a timeout kills the hook and logs exit 124 | `10000` |
| `NIF_ADVISORY_TIMEOUT_MS` | bound on the pre-approval advisory read (`x-harness.advisory`, `core/dispatch.nim`): a gated call asks the component's hidden advisory tool for findings about THIS call before the human prompt; absent tool, timeout or malformed reply is silence, never a refusal. Clamped 200..10000 | `3000` |
| `NIF_MCP_REGISTRY_URL` | base URL of the external-MCP server catalog (air-gapped/proxied setups) | `registry.modelcontextprotocol.io` |
| `NIF_MCP_PROBE_TIMEOUT_MS` | **superseded by the `mcp.limits` domain** (`probeTimeoutMs`; the stored value wins and is passed to the bridge explicitly, since the bridge is a separate process). Timeout for one real-connect probe in `mcp_add`/`mcp_edit` (the bridge's own `--probe` mode reads it too, so a hand-run probe honours it): when set (positive) it wins over both the 30 s default and the server's own `timeoutMs` | `30000` |
| `NIF_MCP_NPM_REGISTRY` | base URL for the mcp component's advisory npm package lookup (`npx` specs; default `https://registry.npmjs.org`); a test or proxy registry points here | unset |
| `NIF_MCP_PYPI_REGISTRY` | the same for PyPI (`uvx` specs; default `https://pypi.org`, which answers `/pypi/<name>/json`) | unset |
| `NIF_READ_OUTLINE_LINES` | whole-read line threshold above which read returns a language-server symbol outline instead of the raw window; `0` disables the outline | `1000` |
| `NIF_REPOMAP_AUTOAPPEND` | Workspace-open repo-map auto-append is on by default, still subject to the census/content admission gates (`docs/research/REPOMAP-GATES.md`). `0` opts out; `1` explicitly opts in. The `repo_map` onDemand tool is unaffected | `1` |
| `NIF_REPOMAP_MIN_CENSUS` | census-file floor for the append: a workspace with fewer covered source files is never mapped (docs/research/REPOMAP-GATES.md). The gates are append-only — `repo_map` is never gated, a small map is a fine answer to an explicit question | `50` |
| `NIF_REPOMAP_MIN_BYTES` | append content gate: a rendered map below this many bytes is a stub and is withheld. The gates are append-only — `repo_map` is never gated | `800` |
| `NIF_REPOMAP_MIN_SYMBOLS` | append content gate: rendered symbol-row minimum. The gates are append-only — `repo_map` is never gated | `25` |
| `NIF_REPOMAP_MIN_FILES` | append content gate: symbol-bearing file minimum. The gates are append-only — `repo_map` is never gated | `5` |
| `NIF_RUNNER_IDLE_S` | a session runner with no session call for this long retires after a short drain grace (at most 0.5 s); the next call spawns a fresh one (subagent children re-ensure on demand) | `600` |
| `NIF_JEV_URL` | loopback HTTP endpoint implementing the System One contract that `jev` asks. Must be `http`, host `127.0.0.1`/`localhost`/`[::1]`, exact path `/v1/systemone`, no credentials/query/anchor and no redirects — decision inputs carry private repo context, so remote endpoints are refused | `http://127.0.0.1:8000/v1/systemone` |
| `NIF_JEV_BACKEND` / `NIF_JEV_MODEL` | backend label echoed in results, and the model id sent to that backend | `von` / `von-1.1` |
| `NIF_JEV_SHADOW` | per-turn shadow observations: at every turn start `jev` queues up to two independent judgments (installed skills; discoverable on-demand tools via a lexical query from the task) and records them in store kind `jevshadow` — never surfacing anything to the model. `0`/`false`/`no`/`off` disables. An absent backend writes no record: one `ev.log.jev` warning, then silent cooldowns | `1` |
| `NIF_JEV_SHADOW_KIND` / `NIF_JEV_SHADOW_SKILL_QUERY` / `NIF_JEV_SHADOW_TOOL_QUERY` | which shadow sets to observe (`tools`, `skills`, `both`) and explicit lexical queries overriding the task-derived default | `both` / — / — |
| `NIF_VON_BIN` | path of the Von binary the `von` launcher starts (missing binary = one warning + `absent` status, re-checked on the idle seam) | `<root>/var/jev-venv/bin/von` |
| `NIF_VON_ARGS` | full argv for the child, whitespace-split; overrides the built-in `serve --model … --host … --port …` | `serve --model $NIF_VON_MODEL --host $NIF_VON_HOST --port $NIF_VON_PORT` |
| `NIF_VON_MODEL` / `NIF_VON_DEVICE` / `NIF_VON_HOST` / `NIF_VON_PORT` | the serve arguments the launcher builds when `NIF_VON_ARGS` is unset | `von-1.1` / `cpu` / `127.0.0.1` / `8000` |
| `NIF_VON_POLL_MS` / `NIF_VON_BACKOFF_MAX_S` | launcher idle interval, and the cap for its restart backoff after the child exits | `1000` / `60` |
| `NIF_WRITE_MAX_BYTES` | cap for the `write` tool's whole-file payload | `900000` |
| `NIF_OAUTH_CALLBACK_HOST` | host for the local OAuth callback listener (ports stay fixed at 1455/53692) | `127.0.0.1` |
| `NIF_LOG_MAX_MB` | core's child-log retention cap in `var/logs` (MB) | `200` |
| `NIF_LOG_RETENTION_DAYS` | days core retains child logs before sweeping | `7` |
| `NIF_LOG_ROTATE_MB` | per-file rotation threshold for `var/logs`, checked at boot and hourly; oversized files rotate to `<name>.log.1` (one generation kept), so this is not a hard instantaneous cap | `5` |
| `NIF_SPAWN_WAIT_MS` | how long `core.spawn` waits for the new component to register in the catalog before failing the call (clamped 250–120000); the wait ends early when the catalog records a refusal, so the knob only bounds a silent component | `5000` |
| `NIF_TRUST` | whether this harness home may run code the checkout carries: `always` trusts it, `never` refuses, `ask` prompts on a tty (and refuses otherwise). Unset consults `var/home-trust` (a human's recorded answer), then treats a home that has already run (`var/store.db` + `var/logs`) as trusted so an upgrade cannot disable it, and otherwise asks on a tty (untrusted when nobody can be asked). An untrusted home still boots and is inspectable; only NON-bootstrap manifest autostart components and persisted spawn records are skipped, and the boot log names each one | unset |

**Build and script knobs** — read by the scripts around the harness, never by
components: `NIF_BIN_DIR` (bin directory `scripts/install.sh` links the PATH
entries into), `NIF_BUILD_LOCK` (lock file `scripts/with-build-lock.sh` flocks —
exclusive for builds, shared for test runs), `NIF_NATS_CLI` (the nats CLI
`examples/dialog/dialog.sh` drives — the one entry here a component does
read: it is consulted only when `nats` is neither on `PATH` nor in
`$HOME/go/bin`), `NIF_CONF_KEEP`, plus the test helpers `NIF_STORE_BIN` and
`NIF_REPO_ROOT`. `NIF_LSP_BIN` and `NIF_LSP_BIN_DIRS` are runtime variables and
stay in the table above. The lock only covers `make`: `builder.build` runs
outside it, so a runtime component build can race `make build` — and `make clean`
deletes `var/bin` (but preserves `var/build` sources) under it. Stop the harness while an agent is
building a component.

Every Niffler variable carries the `NIF_` prefix, so the harness never
collides with tools that use the bare conventions (`NATS_URL`,
`OPENAI_API_KEY`).

### The `.env` file

`.env` (repo root, gitignored) holds local secrets/config:

```bash
NIF_OPENAI_API_KEY=sk-...
NIF_OPENAI_BASE_URL=https://api.deepseek.com/v1
NIF_OPENAI_MODEL=deepseek-chat
```

Loading rules (same in the Nim, Go and TypeScript SDKs): existing shell
environment **always wins** over `.env`, and the only file read is the
harness root's own — `<root>/.env`, where the root is `NIF_ROOT` when an
operator set it, else the clone containing the binary.

**A working directory is not a trust boundary.** The harness is routinely
launched from inside the repositories it works on, so a `.env` in the cwd — or
in a conversation workspace or plugin checkout, which both also live *inside*
the harness root — must never be honoured: a committed file there would hand
that repository `NIF_AUTO_APPROVE=1` (approval bypass) or a `NIF_NATS_URL`
pointing at a bus it controls. Earlier releases did read the cwd's `.env`;
this rule removes exactly that. A refused file is reported on stderr
(`dotenv: IGNORING .env — only <root>/.env is trusted: …`) rather than skipped
silently, so a genuine misconfiguration stays diagnosable, and with no trusted
root at all (a binary outside a clone layout, no `NIF_ROOT`) no `.env` is
loaded and the environment is the only source.

So `NIF_OPENAI_API_KEY=other ./var/bin/niffler` overrides the file, and
`unset NIF_OPENAI_API_KEY` before starting if you want the file value.
`.env` must be a plain regular file: a symlinked or hardlinked copy is
refused, the file is capped at 1 MiB, and values are never `$VAR`-expanded.

`.env.example` in the repo root is the reference copy — every variable
commented out, its default as the commented value — but it is not exhaustive
in either direction (a few entries of the table above are missing from it,
and it carries test/tooling variables the harness does not read in normal
operation); the table is authoritative.

## The bus in one screen

Core speaks exactly one protocol: JSON envelopes over NATS (details in
[WIRE.md](WIRE.md)). Subjects — the backbone you meet while operating, not
the complete inventory (every component also publishes its own event
families: `ev.log.<component>` from the SDKs, `ev.lsp.warm`, `ev.agent.*`,
`ev.fabric.*`):

```
reg.admit              optional pre-subscription admission request (raw registration
                       JSON); core replies {ok, name, pid, reason} — a refused store
                       never subscribes to its call subject
reg.publish            component announces itself: {name, version, pid, tools:[{name, schema}]}
reg.depart             graceful shutdown announcement
svc.<component>.call   queue-grouped tool call request/reply
svc.session.<id>.steer   fire-and-forget mid-turn message injection ({content})
svc.session.<id>.advise  turn-bound advisory request/reply (the expert peer):
                         accepted only while the named turnId is live
svc.session.<id>.map     repomap → runner: the workspace map to append once
ev.workspace.opened    core → components: {workspace, conversationId} — a
                       conversation's workspace, for pre-warm and the repo-map append
ev.session.<id>.turn        {sessionId, turnId, phase: start|done, content?, error?,
                            outcome?, usage?}
                       #   per-conversation event namespace: a client watching
                       #   one conversation subscribes ev.session.<id>.>, an
                       #   observer subscribes ev.session.> for everything
                       #   (ev.session.*.token for every token stream)
                       #   the single phase:done frame is the terminal one:
                       #   it carries the same outcome + per-turn usage object
                       #   the session result returns (see "Turn accounting")
ev.session.<id>.assistant   {sessionId, turnId?, content, provider?, model?, context?, usage?}
ev.session.<id>.status      {sessionId, turnId?, provider?, model?, context?, usedTokens?}
ev.session.<id>.token       {sessionId, turnId?, content, reasoning}  (live token deltas)
ev.session.<id>.toolcall    {sessionId, turnId?, callId?, phase: start|done, tool, args, result|error, durationMs?}
ev.session.<id>.advice      {sessionId, turnId?, source, content, reason} an advisory was
                             folded in (`reason` is the judge's one-line justification)
ev.session.<id>.notice      {sessionId, turnId?, kind?, content?, jobId?, child?,
                             status?} runtime machinery was folded in (subagent
                             settlement, background process exit, autonomous wake);
                             `content` is the rendered text UIs show
ev.session.<id>.done        {sessionId, turnId, reply} | {sessionId, turnId, error}
                            # legacy end-of-turn frame: reply/error only, no
                            # accounting (the terminal `turn` frame has it)
ev.session.<id>.context     {sessionId, turnId?, promptTokens, usedTokens, context, warning?|trimmed?}
ev.catalog.updated     direct (prompt-facing) tool projection after any
                       registration change; `catalog {op: snapshot}` still
                       returns everything incl. hidden/on-demand schemas
ev.models.updated      effective provider/model/source counts after refresh
ev.provider.switch     provider component → bus: {nickname, previous, source, at}
ev.provider.changed    redacted provider registry invalidation event
ev.llm.token           llm adapter → core: {sessionId, content, reasoning} deltas
ev.sys.drain           core → components: stop taking calls, finish, exit
ev.log.<component>     structured SDK logs: {component, level, msg, ctx?, at}
ev.lsp.warm            lsp → bus when a workspace warmup settles: {workspace, warmed, skipped}
ev.agent.started|done|notice  agent: a background job started, a job became
                       terminal, a settlement was folded into the turn
ev.fabric.started|phase|log|call.started|call.done|done
                       one fabric program's lifecycle, correlated by `runId`
llm.cancel.<sessionId> abort an in-flight streaming call (see Streaming below)
svc.approval.<name>.request  directed approval to the component driving the
                           turn (derived from the call envelope's `caller`);
                           driver acks {id, ack: true}, then answers {id, ok}
ev.approval.request    core → UI: {id, tool, args, caller?, fallback?} —
                       human gate, broadcast (see Approvals below)
ev.approval.reply      UI → core: {id, ack?} | {id, ok}
ev.approval.resolved   core → UIs: {id, ok} — gate verdict; dismiss stale modals
cancel.<component>     cancellation side-channel: a runner publishes it when a
                       turn cancel lands while a dispatch is in flight; bash
                       kills the command's process group (see WIRE.md)
```

**Turn accounting.** A session turn answers with `turnId`, `outcome` and a
`usage` object for THAT turn — the successful provider responses of this
activation only, so a resumed turn never re-charges an earlier one. The same
object rides the turn's terminal `ev.session.<id>.turn {phase: "done"}` frame,
so a driver that lost the request reply reconciles by `turnId` from the event
stream alone (the legacy `done` frame deliberately carries no accounting, so
nothing double counts). `usageReported`, `providerResponses` and `toolCalls`
describe partial turns honestly, a counter the provider never reported is
absent rather than a fabricated zero, and descendants are excluded explicitly
(`descendantsExcluded`) — a subagent's tokens belong to the child conversation.
Full field list and the outcome vocabulary: WIRE.md, "Turn usage".

**Streaming.** The `llm` component streams tokens while generating:
`ev.llm.token` deltas (content + reasoning) → core forwards them for the
active turn as `ev.session.<id>.token` → the UI appends them to the live
assistant bubble. A delta frame is published only for a call that carries a
non-empty `sessionId` **and** leaves `emitTokens` on — auxiliary callers
stream internally for cancellation but keep their partial output out of the
conversation (compaction passes `emitTokens: false`; the expert judge's call is
not even streamed, so nothing is emitted either way) — and one frame is emitted
per stream chunk that has content or reasoning. The `purpose` argument those
callers send is telemetry only (provider, model, effort, ttft and tok/s are
logged with it) and never changes provider behavior. The final
`ev.session.<id>.assistant` event always carries
the complete content, so a missed last frame heals itself. Abort an
in-flight call by publishing to `llm.cancel.<sessionId>` — or, when the caller
passed a `cancelId`, to `llm.cancel.<cancelId>`: the subscription is armed
only for a streamed call (`stream: true`, which core always sets) and uses
`cancelId` with the session id as its default. Auxiliary callers depend on
that separation — compaction cancels
`llm.cancel.compaction.<sessionId>.<attemptId>` — so a user's turn stop can
neither kill nor be killed by a summarization call.

History is replayed to the provider almost verbatim, and that is why the
adapter touches it on the way out: it strips `reasoning` from every assistant
message but the trailing live turn (providers discard replayed reasoning
anyway — measured on the DeepSeek lane; Anthropic strips prior turns'
thinking server-side — so carrying it is dead wire bytes), then repairs
`tool_calls`: an assistant `tool_calls` payload left unterminated
by a dropped stream (or a buggy writer) has its strings and containers closed,
and an unsalvageable payload becomes `{}` — a strict backend rejects the whole
request otherwise. The strip and repair read text only and never execute
anything.

`nats sub '>'` attached to the bus shows the harness thinking in real time.
Or better: **the console component** (`./var/bin/console`, not in the
manifest — start it yourself in a second terminal) subscribes to
everything and renders the wire traffic readably: calls with subject + tool +
args, results, errors, events, approvals. Two limits are worth knowing: a
bare `reg.publish`/`reg.depart` payload prints as an empty-bodied
`event <subject>` line (use `observe_subjects` or `catalog` to see which
component came up), and every SDK result prints with an empty tool name —
correlate it with the call line above. It is how you follow a live install
or a stuck-tool call:

When the bus dies, console goes quiet for the nats client's reconnect budget
(tens of seconds to ~4 minutes), then prints its `console: bus connection
lost` line and retries every 2 s, re-reading `var/nats-url` each time — a
harness that restarts on a new random port is picked up automatically.

```bash
./var/bin/console    # in a separate terminal while the harness runs
```

It has no options: it renders every envelope on the bus, one line per message,
with call args and errors truncated to 300 characters, results and event
payloads to 500 and assistant text to 2000 — colors only on a tty. For a
bounded, filterable, persistent view use `observe`/`logfile`.

**The cli component** (`./var/bin/cli`) drives the same bus from a
script or pipeline — non-interactive, CI-friendly (exit 0 on success, 1 on
failure, 2 on a usage error or bad JSON);
it is the scripting face, the tty admin shell is the interactive one:

```bash
./var/bin/cli catalog                        # components + their tools
./var/bin/cli wait <component> [secs]        # wait for registration
./var/bin/cli call <tool> '<json args>'      # dispatch, print the result
./var/bin/cli install <repo>[@<ref>]         # plugin_install + verify
./var/bin/cli doctor-runtime                 # check registered plugin/spawn binaries
```

An installed plugin lives in `var/plugins/<pkg>@<ref>` as a real git
clone, and that clone — not a development checkout elsewhere — is the
source its `var/bin/` binary was built from. Read it when you need the
code behind a plugin's behaviour; compare `git log -1` in the clone
against a dev checkout before trusting either, since they drift apart
between `plugin_update` runs. `"interactive": true` packages
(niffler-tui) are built but not spawned, so a source change only takes
effect after a reinstall and a human restart.

`catalog` prints a leading `# harness: <root> @ <gitHash>` line naming which
clone's core answered, then one `component: tool, tool` line per component
(unordered); it exits 1 when core does not answer or the catalog is empty.
`cli install` clones, builds via the builder, spawns every component and
waits for each service name to appear in core's accepted catalog; interactive
components are verified by their build. `wait <component> [secs]` polls core's
accepted catalog (default 60 s; `0` performs a single read). CLI catalog and tool
lookup also use core's
authoritative directory, never raw registration broadcasts. A plugin repo's CI
proves a package by running the harness itself through this one command. `file://` repo URLs
install from local git repos (hermetic tests, mirrors). `call` first waits up to
60 s for core to accept the tool, then waits for the reply within the tool's
declared `x-harness.timeoutMs` (published by core's catalog `components` reply
as `toolTimeouts`), falling back to 30 s when the tool declares none. An explicit
`--timeout=<secs>` always wins and is the operator's own cap
(`cli --timeout=600 call build …`). A client timeout does not cancel work already
dispatched; the cli says so, naming the tool's budget, so verify the target's
state before retrying. Name-based verification
does not distinguish an existing accepted component from a newly started
process with the same name. `doctor-runtime` checks the installed plugin and
persisted spawn binaries recorded on this checkout's live harness: exit 0 means
every recorded file exists and is executable, 1 names a missing one (a plugin
binary points at `plugin_update`), and 2 means the registry could not be read or
the running harness belongs to another checkout. It only reads the registry — it
never starts, builds or repairs anything.

It is a plain bus client: `cli call` dispatches straight to
`svc.<component>.call` (only the catalog read goes through core), so its calls
bypass the approval gate, the workspace and session injection, and the
hidden/on-demand filter — `cli call del …` and `cli call chat …` work. Treat it as an operator tool: give it the trust you
give the shell you started the harness from.

### Headless turns (`cli run`)

A reusable driver for anything that wants to own a turn without being a UI:
an orchestrator, a CI job, another agent's backend. It speaks the ordinary
session contract (docs/WIRE.md), owns or attaches to exactly one harness, and
reports everything as **NDJSON on stdout** with diagnostics on stderr:

```bash
cli run 'summarize the failing test'                    # attach, stream, exit
cli run --session conv-abc123 'now fix it'              # continue a conversation
cli run --root /srv/niffler-home --own 'first turn'     # own an isolated home
cli run --quiet --export=/tmp/t.jsonl 'audit'           # no events, plus transcript
```

- **It never attaches by accident.** With no `--bus`/`NIF_NATS_URL` it reads
  the discovery file of its own runtime home (`--root`, else the clone the
  binary lives in) and attaches only if the answering core serves *that* root;
  if none does it starts one (`var/bin/niffler`, `NIF_AUTOSTART=1`) and
  registers as that harness's interactive client — which is also what keeps it
  alive — so the stack retires by itself when the driver leaves. An explicit
  `--bus` attaches to whatever is there (the serving root is reported).
- **Inputs**: the prompt (positional or `--prompt`), `--session` to continue a
  persisted conversation, `--cwd`, `--provider`, `--model`, `--thinking`,
  `--approvals ask|auto` (the conversation's gate mode; the instance default
  when unset — `NIF_APPROVALS_DEFAULT`, i.e. `ask`), and the driver answers
  approval requests on the turn's behalf (see below).
- **Output lines**, in order: `start` (conversation, bus, home, owned,
  caller), `event` (every `ev.session.<id>.*` frame of the turn), `approval`
  (a gated tool was offered to the driver), `mcp` (declared server bootstrap),
  `result`, and `export` when asked — plus a lone `error` line when a
  startup/protocol failure ends the run. The `result` line carries the
  authoritative per-turn accounting — `turnId`, `outcome`, `usage`
  (docs/WIRE.md "Turn usage") — so a driver never sums events to bill a turn.
- **The gate.** A headless driver cannot ask a human, so it acknowledges each
  approval request and answers it: inside the MCP bootstrap window it grants
  exactly what its own command line declared (`mcp_add`/`mcp_edit` and the
  `spawn`/`kill` of their `mcp-<name>` bridges — never `remove`), and
  everywhere else it **denies**, so a gated tool fails fast with
  `approval denied` (the harness's own fail-closed rule) instead of stalling
  the turn. Every decision is a visible `approval` line (`verdict:
  grant|deny`). `NIF_AUTO_APPROVE=1` or `--approvals auto` keeps the gate from
  asking at all.
- **MCP bootstrap.** `--mcp <json>` (repeatable) or `--mcp-file <path>` (a JSON
  array of declarations, or `{"servers": [...]}`) registers MCP servers
  **before the first turn** — each declaration is passed to
  `mcp_add`/`mcp_edit` as-is, so a `--session` resume re-applies it (an
  existing server is refreshed) and the bridge's tools are in the snapshot the
  first turn freezes. `--mcp-timeout <secs>` bounds each server's registration
  (default 120 s), readiness rides the `mcp` output lines — which carry
  `durationMs` for the whole registration, so a first-run `npx` download or a
  loaded host is visible instead of looking like a hang — and a server that
  cannot come up is a startup failure (exit 3) — never a silently degraded
  turn. Secrets are `${NAME}` env references: the store keeps the placeholder,
  the bridge resolves the value at connect time, and the driver prints
  credential NAMES only — a value never reaches stdout, stderr or the store.
- **Cancellation.** SIGINT/SIGTERM publishes the documented `__cancel`
  control on the conversation's steer channel and waits up to
  `--cancel-grace` (default 30 s) for the turn to settle and persist; a result
  still comes out (`outcome: cancelled`). A cancel that arrives before the
  turn started is a no-op, exactly as on the wire.
- **Transcript export.** `--export[=<path>]` writes the COMPLETE canonical
  transcript (store paging, not the trimmed provider projection; default
  `<root>/var/exports/<sessionId>.jsonl`), one record per stored message.
- **Exit codes.** `0` a successful turn, `1` a turn that did not succeed
  (cancelled, budget/limit exhausted, error — read `outcome` on the result
  line), `2` a usage error, `3` startup/protocol failure (no harness, no
  answer, a declared MCP server that could not be made ready, export
  impossible). `cli run --help` prints the full surface.

## Approvals

Tools whose schema carries `x-harness.approval: "always"` — currently
`bash`, `build` (the `builder` component), core's `spawn`, `kill` and
`remove`, `edit`, `write`, `undo_last_edit`, `fabric`, `agent_run`,
`agent_spawn`, `agent_ask`, `expert_follow`, `lsp_registry`, `mcp_add`,
`mcp_edit`, `mcp_remove`, `mcp_refresh`, `plugin_install`, `plugin_update`,
`plugin_remove`, `process_start`, `process_kill`, `skill_install`,
`skill_remove`, `provider_add`, `provider_update`, `provider_export`,
`provider_import`, `provider_use_environment`, `observe_send`,
`observe_request`, `observe_dump`, `observe_monitor` — are gated on a human
before they execute; every tool of an MCP-bridge server configured
`approval: always` is gated the same way, and hidden entries such as
`provider_update`/`provider_use_environment` still gate when called directly,
so the list is not closed (core's unregistered `conversation_delete` surface
included):

- **Terminal harness** (`make run`): a `[approval]` prompt with the tool
  name and arguments; answer `y`/`n` (falls back to the tty prompt only
  when core is on a terminal and no UI is attached).
- **Web UI / interactive component**: a request is routed to the specific
  component that is driving the session — core derives it from the call
  envelope's self-declared `caller` and publishes to that component's
  private subject `svc.approval.<name>.request`. The driver acks it
  (`{id, ack: true}`) to confirm a human is being asked, shows a modal with
  the tool name and arguments, and answers `{id, ok}`.
- **Driver gone / not interactive**: if the driver does not ack within 1.5 s
  (`ackTimeoutSecs`), the request is rebroadcast on `ev.approval.request` with
  `fallback: true` so any interactive client can step in; with no interactive
  client registered the rebroadcast is skipped and the call is denied at once. Direct
  (non-session) calls broadcast immediately.
- **Neither** (service mode with no UI attached): the call is **denied**
  with a clear error — the caller sees `approval denied for tool '<name>'`
  (core's own tools: `approval denied for <name>`) as a normal tool error, the
  turn continues and nothing is retried silently — never a silent approval.
- When a verdict lands, core publishes `ev.approval.resolved {id, ok}` so
  every client dismisses any stale modal.
- A tool approval that no client answers times out after 5 minutes
  (`timeoutMs`, 300 s) and is denied (the log says `timed out after Ns —
  denying`); a `/limit` keep-going question has its own shorter window (120 s).
- A denied gated tool is remembered for the rest of the turn: a repeat refuses
  immediately with `approval denied for tool '<name>' (already denied in this
  turn — ask the human, or continue without it)` instead of waiting out another
  approval timeout. The memo clears at every turn start and before a client
  `invoke` (a fresh human interaction is still asked).
- `NIF_AUTO_APPROVE=1` bypasses the gate (headless automation).
- `NIF_APPROVALS_DEFAULT=auto` is the milder alternative for a resident
  instance nobody watches: it sets the gate mode of conversations nobody has
  decided about, per conversation and loudly, instead of bypassing the gate
  process-wide. An explicit `/approvals ask` still wins, so the human can
  re-gate the one conversation they are looking at. Prefer it over
  `NIF_AUTO_APPROVE` on an instance you also attach to interactively —
  `NIF_AUTO_APPROVE` is consulted first and swallows that override.
- A **direct, context-free** call — no conversation at all, as when a
  component calls `core.spawn` on its own behalf (`plugin_install` installing
  a package) — has no session, caller or gate mode to consult, so
  `NIF_APPROVALS_DEFAULT=auto` decides that too. Without it a detached
  instance refuses its own `core.spawn` (`spawn needs a human but no
  interactive client is attached`) and can never install a plugin: it cannot
  extend itself, which is the whole point of the harness.
- Core's own destructive tools are named `spawn`, `kill`, `remove` and
  `conversation_delete`; they are gated by name inside `handleCoreTool`, not
  through a schema, so `x-harness.approval` appears on component tools only.
- The gate lives in core's dispatcher, so it protects core-mediated
  callers only: the model, and anything that comes through `svc.core.call`.
  A caller that reaches a component directly runs an `approval: "always"`
  tool unasked — the `plugins` install path calls `svc.builder.call`
  itself (its own `plugin_install` call is what carries the approval), and
  `./var/bin/cli`, `dialog` or a test publishing to `svc.<component>.call`
  never enters that gate. Treat such a caller as the trust level of the
  shell that started the harness.

A program-shaped call (`fabric`, or `agent_run`/`agent_spawn` with `code`) is
approved by *content*, not by tool name: core hashes the source plus the
selected `tools` and `maxCalls` into a digest, writes the full source to
`var/approval-sources/<digest>.nim` (mode 0600) and shows that path in the
prompt, so the approver reads everything instead of a truncated excerpt
(`tests/t_approval_manifest.nim`).

### Conversation controls: `/approvals`, `/limit` and `/compact`

Three controls belong to you (the human), never to the model, and apply to one
conversation. All are set through the session call (the web UI exposes them
as `/approvals`, `/limit` and `/compact`; any bus client can call `session`
directly). The `approvals` and `limits` settings are persisted with the
conversation, so a resumed conversation keeps them; `/compact` is an action,
not a setting.

- **`/approvals auto`** — this conversation stops asking: every
gated tool is granted, and core says so loudly in its log
(`core: approval auto-granted for <tool> (this conversation is in approval
mode: auto)`), because a silent grant is exactly what the gate exists to
prevent. The setting is persisted in the conversation header (`approvals`), so
a resumed conversation in a session runner logs the same line. `/approvals ask`
restores the normal gate — and is persisted as `ask`, distinctly from an
empty argument, which *clears* the setting back to the instance default
(`NIF_APPROVALS_DEFAULT`, i.e. the ordinary gate unless the instance opted
into auto). That distinction is what lets a human temporarily re-gate a
single conversation on an instance whose default is auto. Use it for a conversation you have
decided to trust end to end; the per-tool "don't ask again" record is still
available for narrower trust. A client's auto-approve action writes a durable
record (store kind `approval`, id `<sessionId>:<key>` — clients write it, not
core); for program-shaped calls the key is `<tool>:<digest>`, so a blanket
"always approve fabric" never covers newly written source. When such a record
matches, the gate never flashes a dialog.
- **`/limit rounds=N tokens=N seconds=N costUsd=N`** — soft budgets for a
turn: LLM rounds, cumulative tokens, wall-clock seconds, and spend in dollars.
`costUsd` is a float (for example `0.50`) compared against the turn's
catalog-priced spend; a model with no catalog price can never trip it because
there is no number to compare. Seconds is checked before every tool dispatch
(one `bash` call can outlast a whole round); rounds, tokens and spend are
checked before the next LLM round. When one is reached the turn does not die:
core asks you **"keep going?"** through the same approval channel (the UI
shows a Continue/Stop prompt naming the limit), and a *yes* extends that limit
by one more step (a cost extension adds another budget's worth). A *no*, no
answer, or no reachable client ends the turn with a distinct
`limit-<dimension>` record that names the limit and the command that raises
it. `/limit clear` removes all four.
- **`/compact`** — run the compactor *now* instead of waiting for the
automatic pressure ladder: core asks the configured compaction component for
a checkpoint over a permitted cut, installs it atomically, and emits the
usual `ev.session.<id>.context {reason: "reset:compact"}`. No LLM turn runs and no
user message is appended. The commit zeroes the measured prompt size (this
projection has not been through a provider yet), so the manual path also
publishes a status frame — `usedTokens` is the local estimate, `estimated:
true`, plus the window — or the context gauge would keep showing the
pre-compaction number until the next turn measured it. The next request's
measured usage replaces the estimate. The auxiliary summary inherits the conversation's
resolved provider/model; it does not silently follow a later global-provider
switch. A summary cut off at the output cap (`finish_reason: "length"`) is
retried once with a doubled cap (unless that would exceed the runner's
`maxTotalOutputTokens` budget) and `reasoning_effort: "low"`; only a second
truncation declines with `summary-output-truncated`. The reply reports `compacted: true` with `beforeTokens`, `afterTokens`
and `generation`, or `compacted: false` with the precise decline/failure
reason (for example `no permitted cut exists yet`, `input-budget-exceeded`,
`summary-output-truncated`, an invalid candidate detail, or an unavailable
compactor). A summary cut off at the output cap is retried once with a
doubled cap (bounded by the runner's total-output budget) and low reasoning
effort before the attempt declines `summary-output-truncated`. A decline
never silently falls back to lossy trim.

The distinction that matters: these limits are *yours*, so they negotiate;
the job-scoped budgets (`maxRounds`/`maxCalls`/`maxTokens`, which the `agent`
component freezes into a subagent's conversation, and `NIF_MAX_TURN_ROUNDS`)
stay hard — a subagent must not be able to talk its way into more budget.
`NIF_AUTO_CONTINUE=1` answers every keep-going question with yes (headless
automation, same spirit as `NIF_AUTO_APPROVE=1`).

A session call that needs the running turn (`content`, `invoke`, `compact`,
`export`, `cwd` and the like) and arrives while a turn is running is refused
immediately with `busy` ("the conversation is mid-turn — retry when the turn
finishes") rather than waiting: turns never nest, and a client that waits
instead just expires its own timeout (this is what made `/export` look broken
during a long turn). A control-only call carrying live controls is the
exception: `title`, `provider`, `model`, `thinking`, `approvals`, `limits` and
`roots` are served mid-turn and report `appliesTo: "next-turn"` (see
[WIRE.md](WIRE.md#controls-while-a-turn-is-running)).

## Long-term memory

A conversation forgets everything when its runner exits. The store keeps the
transcript, but nothing turns "we learned on Tuesday that `make build` needs
`-j1` on this box" into something the *next* conversation in this repo already
knows. The optional `memory` component is that layer; the design and its
reasoning are in [research/MEMORY.md](research/MEMORY.md).

### Scope: per repository, shared by its worktrees

The scope key is the **primary checkout's** path, resolved through
`sdk/checkout.nim` — the same classification the write fence uses. That is the
one decision worth understanding:

| Scope | Key | Read by |
|---|---|---|
| `repo` (default) | `<primaryRoot>` of the checkout | every conversation in that repository, **including every `git worktree` of it** |
| `dir` | the workspace path | conversations in that non-git directory |
| `global` | `"global"` | any conversation, read **last** |
| `conversation` | the conversation id | that conversation only |

A worktree is a different path but the same repository, so keying on the
workspace path would give each `/worktree add` an amnesiac clone of the repo it
was cut from — backwards, since a worktree is where you go to *apply* what the
repository already taught you. `memory_scopes` reports the resolved key, which
is how you confirm the sharing is in effect.

**Strictest scope wins**: a `repo` fact shadows a `global` fact with the same
subject. Reading *another* repository's memory is refused, not filtered.

### One live fact per subject

`memory_remember` writes a record keyed by a dotted **subject**
(`build.jobs`, `deps.package_manager`). Remembering the same subject again
**updates** it — revision 2 — and the prior text is kept as a `memory-rev`
document. So "we use npm" and "we use pnpm" cannot coexist and leave the model
holding both, and a correction stays debuggable afterwards. `memory_forget`
archives a higher revision instead of destroying the record.

`volatility` (`stable`/`slow`/`fast`) plus `verifiedAt` make staleness a
**ranking** signal, never a delete: an expired fact comes back marked
`stale: true` with its age, so the model re-verifies rather than trusting or
losing it.

### How memory reaches the model

Three mechanisms, each on a different seam:

- **Teaching** — one static line into the frozen prompt (`prompt_hint`),
  registered once. It never changes, so it is legal under the prefix
  invariant.
- **Recall** — a bounded block appended to history, capped by
  `recallFacts`/`recallChars`. It rides its own `svc.session.<id>.memory` lane
  (the same shape the repo map and LSP diagnostics use), so it is **append-only
  history, never a prefix edit**. It is published at a conversation's first
  turn and again after a compaction or trim — the moment the historical facts
  it summarized away are worth restoring — and not on every turn, because a
  fixed per-turn tax buys a benefit concentrated at two moments.
- **Write-back review** — a checkpoint is the one moment the harness knows
  something was learned, so after a compaction or trim core queues a bounded
  review prompt (`memory_review_prompt`, rendered by the component and
  `hidden`) as ordinary `role: user` history carrying a `memoryReview`
  marker — append-only, never a prefix edit. It asks for judgement, not a
  summary: which facts pass verified/durable/non-obvious/actionable, search
  before writing a near-duplicate, and prefer *no write* to noise. One per
  loss, at most one per 10 minutes; a missing or broken memory component
  costs the nudge, never the turn, and a conversation that never compacts is
  never prompted.

`memory.autoRecall` (`birth` | `compaction` | `both` | `off`) and the two
budgets are a declared config domain (`config_patch memory`).

### Write policy

| Op | Gate |
|---|---|
| new subject, no secret-shaped text | none — a memory that prompts on every write is one the model stops using |
| `memory_forget` | `x-harness.approval: "always"` |
| writing `scope: "global"` | `x-harness.approval: "always"` (blast radius is every repo) |
| credential-shaped text (`sk-…`, `ghp_…`, `AKIA…`, `-----BEGIN`, a key-ish word beside a long secret-alphabet run) | refused with `code: "secret"` — memory is durable store state recalled into every conversation in the scope, so it must not hold secrets; record *where* the secret lives instead |

Subagents fail closed: a session with `sessionmeta.parent` may not write.

### Retrieval, honestly labelled

Set `memory.embedProvider` to an embedding-capable provider nickname to enable
semantic `memory_search` and query-focused `memory_recall`. Empty (the default)
uses text ranking. An embedding failure falls back to text; search reports the
ranker and a warning. Automatic birth/post-compaction recall still supplies
bounded standing facts, not a semantic query against the latest turn.

Semantic retrieval lazily derives revision-tagged embedding documents from
curated facts, uses `search_document:` / `search_query:` prefixes, and validates
hits against the current source revision so forgotten or corrected text cannot
be recalled from an old vector. SQLite applies instance and arbitrary literal
`idPrefix` filters before its exact cosine-distance top-k. This is an exact scan
of filtered candidates, not an approximate index-speed claim. TiDB vector
retrieval remains unsupported.

For local nomic without Ollama:

```bash
make install-embed    # optional llama.cpp CPU runner + Q4 GGUF (~107 MB)
make embed-up        # persisted supervised local-embed launcher; live harness
```

Register a keyless loopback provider with `baseUrl` set to
`http://127.0.0.1:18100/v1` and `embedModel: "local-nomic-q4"`, then set
`memory.embedProvider` to that nickname through config. `make embed-down` removes
the launcher record. Installation does not start a service or change providers.
The foreground equivalent is `bash scripts/embed-server.sh`; the runtime binds
loopback and uses a 2048-token context/batch. Do not infer an 8192-token window
from the original model card. A Linux CPU smoke run with llama.cpp b12345 and
nomic Q4 returned 768-dimensional vectors and ranked a dependency query closer
to the package-manager fact than to unrelated text. This is a smoke check, not
a retrieval-quality benchmark or macOS certification; the deterministic fixture
validates plumbing, not nomic accuracy.

Memory searches *memory*. For what was said earlier in a conversation —
including text a trim removed — use
[`context_recall`](#context-window) instead.

## Shell guard and read masks

Three different things in this harness are called isolation. They do not borrow
each other's authority, and the manual keeps them apart deliberately:

| layer | state | what it actually is |
|---|---|---|
| **conversation boundary** | always on | one runner process per conversation, turns never nest, a write fence over the workspace set ([write arbitration](research/WRITE-ARBITRATION.md)). Keeps two conversations of *the same user* from interleaving writes. Says nothing about untrusted code |
| **command containment** | **opt-in, Linux, partial** | the shell guard below: a mount/network/capability view for one `bash` command |
| **machine isolation** | shipped, for fleet | an Incus container or Lima VM per remote instance — a separate kernel and userland, which is why trusted-worker delegation is meaningful |

### The shell guard (off by default)

`make setup` installs `bubblewrap` on Linux (never on macOS — it is a Linux
namespace tool, and the macOS answer is Seatbelt, which is not implemented).
`make doctor` probes the backend with a forbidden operation and reports
`bwrap` / `landlock` / `UNAVAILABLE`, so "the sandbox is available" is never
assumed from the binary merely existing; on Ubuntu 23.10+ it also points at
`make install-sandbox-profile` when AppArmor is blocking user namespaces.

With `NIF_BASH_SANDBOX=on`, every foreground `bash` command is exec'd through the
launcher (`var/bin/niffler-sandbox`, built by `make build`) instead of directly.
The launcher asks the kernel for one of two backends:

- **bubblewrap** — the full promise: the workspace is bind-mounted writable at
  its own absolute path, the rest of the host read-only, `/tmp` a private tmpfs,
  a fresh `/proc`, a minimal `/dev`, capabilities dropped, the environment
  cleared to `PATH`/`HOME`/`TMPDIR`/`LANG`, and — this is the one that matters for
  an agent harness — `--unshare-net`, so the command has no network and no route
  to the bus.
- **Landlock** — writes confined, **reads unconfined**. Degraded, and only chosen
  on purpose: `NIF_SANDBOX_BACKEND=landlock` forces it, or
  `NIF_SANDBOX_ALLOW_DEGRADED=1` accepts it when bubblewrap is unusable (normal
  on Ubuntu 23.10+, where AppArmor refuses unprivileged user namespaces).

With neither available, a guarded command **refuses**. There is no silent
fallback, because a guard that quietly stops guarding is worse than no guard.
The probe runs a real invocation *inside* the namespace rather than only
checking that the binary exists — on Ubuntu 23.10+ AppArmor refuses the user
namespace, so `bwrap` on `PATH` says nothing about whether it works — and the
launcher writes per-launch status the tool can report. Availability is not
attestation of enforcement for any particular launch.

What it is not: a workspace-only filesystem view or a chroot. Under `compat`
arbitrary host **reads** remain possible except for paths you mask, and the
command runs as you with your session's authority inside that view. A guarded
`run_in_background` call is refused rather than run unguarded (process
containment on the background path is not implemented), and the guard cannot be
combined with the benchmark container map (`NIF_BASH_SANDBOX_MAP`). Seatbelt
(macOS) is **not implemented**.

### Conversation sandbox policy (`session {sandbox}`)

Separately from the operator env guard, a HUMAN can enable a per-conversation
policy (`session {sandbox: {enabled, addRead, addWrite, remove, expectRev}}`); a
subagent inherits it at birth and can never widen or disable it. When it is
enabled, TWO seams act on it:

- **the shell guard** — any foreground `bash` call is launched through the
  launcher with strict reach, the policy's write roots writable, its read-only
  roots bound read-only (`--ro-allow`), and its deny basenames masked.
- **the in-process file tools** — `read`, `edit`, `write`, `replace_across`,
  `undo_last_edit`, `grep` and `files` declare `x-harness.sandbox` and decide
  every open and create through one shared gate (`sdk/niffler/fsgate.nim`): a
  path must resolve inside the read roots to be read and the write roots to be
  written, an exact deny basename is hidden anywhere inside them, and an
  unreadable policy refuses everything rather than falling open. `grep`/`files`
  also refuse a search root outside the roots and filter returned lines, since a
  traversal can reach files no argument names. A refusal arrives as a normal tool
  error beginning `[E_SANDBOX]` that names the policy, so it is reported rather
  than retried.

Everything else keeps its existing reach: `git`, `lsp`, `repomap`, MCP servers
and the builder are not yet governed by the policy, and no kernel boundary is
claimed — this is the tools' own reach, checked on resolved paths before the
open, so it is a boundary against mistakes and ordinary probing rather than a
race-proof one. `session` status therefore still reports `enforced: false` for
the conversation as a whole and names the enforcing halves in
`seams {filesystem, shell}`.

`bash_sandbox_status` (on demand, read-effect) reports whether the guard is
configured, which backend the host can actually enforce and why, and repeats the
honest limits above. Run it before trusting a guarded command.

### Read masks (`NIF_BASH_SANDBOX_MASKS`)

A separate feature with a misleadingly similar name, active whether or not the
shell guard is on. Operator-owned exact paths, one per line, hidden from reads
**and** writes: `read`, `grep`/`files`, `repomap` and skill resources refuse
them, symlink and hard-link aliases are refused, the sweep tools do not list
them, and the shell guard binds `/dev/null` over each so a guarded command
cannot read them either. A configured but missing path refuses rather than
dropping the protection.

It is a **mask, not a confidentiality boundary** — its own header says so. It
removes what would have been returned; it cannot hide the same bytes behind an
undeclared path, nor a copy taken before the mask was configured.

Current status, including the reproducible evidence behind each limit, is
[SANDBOX-BASH-STATUS.md](research/SANDBOX-BASH-STATUS.md); the agreed target for
conversation-level policy is
[SANDBOX-CONVERSATION-POLICY.md](research/SANDBOX-CONVERSATION-POLICY.md).

## Images (dropped and tool-produced)

A conversation can carry images on two paths, and they meet in the same code:

- **A human drops one.** `svc.session.<id>.call` takes `attachments` beside
  `content` — the TUI's drag-and-drop (see [WIRE.md](WIRE.md) "Attachments"
  for the exact validation, size caps and storage split).
- **A tool returns one.** A tool result may carry an `images` array beside
  `text`, which is the only channel by which a component can hand the model
  something it *sees* rather than reads (see [WIRE.md](WIRE.md) "Tool
  results"). The shipped producer is `read`: a path that is an image comes
  back as the image plus a caption instead of `E_NOT_TEXT … looks binary`,
  so a screenshot or a rendered chart is one `read` away during visual
  debugging. No new tool and no new argument are involved — `read` is already
  in every conversation's direct toolset, so nothing is added to the frozen
  prompt prefix.

Core, not the component, owns everything after that: images are validated
against the byte-sniffed MIME allowlist (a component's claim is a hint, the
bytes decide), capped (4 per tool result, 4 MB each, 4.5 MB per message),
stored as `attachment`/`attachmentdata` documents addressed under the message
that carries them, and materialized into the provider request by the one
shared projection rule — newest-first within the `core.attachBudget` setting
(`NIF_ATTACH_BUDGET` is the migration fallback), older
images replaced by a text marker naming the file. A malformed or oversized
`images` array never fails a turn: the refusal is appended to the tool's own
text (`[images from this result were not attached: …]`) so the model learns
why, and an over-limit file read is *reported* rather than silently resized —
silent downscaling would be a wrong answer to "what does this look like".

Two consequences worth knowing when reading a transcript:

- Images are **append-only history**. The frozen prefix is the system prompt
  plus the direct tool schemas, so pixels entering mid-conversation never
  invalidate a conversation's cached prefix.
- A **resumed** conversation rebuilds exactly the projection the previous turn
  sent, because the rule is a pure function of the stored refs. Eliding a
  result (the staleness/derivable stub rungs) drops its refs with its text, so
  a superseded screenshot leaves the projection instead of being
  re-materialized from stale refs.

A **text-only model** is handled for you, not left to fail: `llm_resolve`
reports the model's capability (`vision`, resolved from the catalog's
`modalities.input` — visible in the turn's status frame and in `session_info`),
and when the model positively cannot take image parts every image is elided to
the honest text marker instead of being materialized. That is deliberate: a
provider rejects the whole conversation, not just the turn, so sending one
image to a model that cannot render it would break every later turn in that
conversation. Unknown capability is never treated as "no" — an unknown model
keeps its images.

**Writing a component that returns images.** Any component may: put a caption
in `text` and add an `images` array to the result object. All three SDKs ship
the constructors — `resultImage`/`withImages` (Nim `sdk/niffler/sdk.nim`,
TypeScript `sdk/ts/src/wire.ts`) and `ResultImage`/`WithImages` (Go
`sdk/go/wire.go`) — so the wire shape lives in one place per language instead
of being hand-rolled per component. Remember what core does NOT do: no
re-encoding, so a capture that would exceed the caps is a component's problem
to shrink (or to avoid, by returning the path and letting the model `read`
it — which is exactly what `edit`'s own `read` does).

## Context window

The model behind this section — canonical history vs the provider projection,
the pressure ladder, recall, and how it compares with other harnesses — is
[COMPACTION.md](COMPACTION.md).

Core watches how much of the model's context window a conversation uses
and its guard acts *trivially* — no token math beyond what the model
reports, and no summarization of its own (the optional compactor is a
separate replaceable component — [COMPACTION.md](COMPACTION.md)):

- The effective window is resolved by hidden `llm_resolve {model?}` before
  each turn, so a newly selected model's limit reaches the context guard
  before inference. Per-provider `context` and `NIF_OPENAI_CONTEXT` override
  the models catalog; a small built-in table and conservative 128K remain as
  fallback if `models` is removed. The result includes secret-free provider,
  model, catalog, context and output provenance plus the provider's `protocol`,
  `authType` and `hasKey` for interactive clients; it still needs a resolvable
  provider, so with no stored and no environment credential it fails instead of
  reporting a window. When the window came from the fallback rather than a
  catalog match, the result also carries a `warning` naming the provider/model
  pair and the window it got instead — the usual cause is a pin that drifted.
  See [Model catalog](#model-catalog-models).

- The **output** window is resolved alongside the context window and comes
  back as `output`/`outputSource`: the catalog's `model.limit.output`, else a
  deliberate 32768 default — without an explicit cap the provider applies its
  own server-side cap and truncates long answers mid-stream. A per-call
  `maxTokens` only ever lowers the resolved value (the expert judge's tiny
  verdicts), and the Codex lane ignores it entirely.
- The model's **image capability** comes back on the same frame as
  `vision`/`visionSource`, resolved from the catalog's `modalities.input` (see
  [Images](#images-dropped-and-tool-produced) for what core does with it).
  Both fields are absent when nothing determined it, and absence is never read
  as "text-only".

- **Controls work while a turn is running.** Model, provider, thinking
  effort, approvals, limits, roots and the title are applied immediately even
  mid-turn and report `appliesTo: "next-turn"` — the running turn keeps the
  settings it started with, so you no longer have to stop a turn to switch
  model or grant a root. A granted root is the one that can take effect inside
  the running turn, from its next tool call. `cwd`, `isolation`, `sandbox`,
  compaction and a new prompt still wait for the turn to finish, and a bare
  status read is still refused mid-turn (docs/WIRE.md "Controls while a turn is
  running").

- `session {roots: {add?: [path], remove?: [path]}}` is how the **human**
  widens a conversation's workspace set — the fix for `[E_WRITE_OUTSIDE] … is
  outside this conversation's workspace` when the work belongs in a sibling
  checkout. A content-less control call, like the other conversation controls,
  applied **between tool calls**: a turn already in flight keeps the set it
  started with. Entries must be absolute, existing directories; the filesystem
  root is refused, as is the primary workspace (already in the set), and the
  set is capped at eight roots including the primary. The whole list is
  validated and persisted before it takes effect, and a persistence failure
  refuses the change rather than leaving a live grant that would not survive a
  restart. Grants widen what the conversation may touch — the write fence, and
  the trees components are told about through `x-harness.workspace` (so `lsp`
  indexes the sibling checkout instead of refusing it) — and are reported back
  as `grantedRoots` on the status readback. They grant nothing else: approval
  mode, budgets and provider pins are separate controls, and a granted root is
  not an isolation boundary.

  **A grant that does not come from the human's own client must be approved.**
  The human's TUI (`/roots add`) is a registered interactive client
  (`client: true`) and calls carry that client as the envelope caller, so its
  grant applies directly — that is the documented shape. So does `cli run`
  (which registers as a client for the length of its run). A call from anyone
  else — the model, through a shell or a tool, including a bare `cli call` —
  has no interactive caller, and is a **policy change** and goes to the same approval
  transport a tool gate uses: the request names the tool `roots` and carries
  the paths under `roots.add` / `roots.remove` (plus the set that would
  result), and the human answers in the ordinary approval popup. Approved → the
  grant is applied and persisted; denied, unanswered or unreachable →
  `{"error": "root change not approved", "code": "approval-denied"}` and the
  previous set stays. An invalid request (relative, missing, `/`, the primary
  workspace) is refused by validation **before** any human is asked. A human
  who marks the prompt "always" records it for that conversation like any other
  approval, which a later root change honors; the conversation's blanket
  `/approvals auto` does **not** widen the fence.

- `session {sessionId, content?, provider?, model?, thinking?, title?, cwd?, profile?, discovery?, tools?, maxRounds?, maxCalls?, maxTokens?, roots?, stop?, invoke?}` accepts a
  conversation-scoped provider and model override. `provider` names a stored
  provider nickname (empty clears it back to the harness-global default); a
  model-only call resolves and pins the provider it belongs to in the same
  header write, so provider and model always travel together — a model can
  never later be sent to a provider that does not serve it because another UI
  switched the global default. An explicit `provider` that cannot be resolved
  is an error naming it, never a silent fall-through (see WIRE.md
  "Provider/model pins are one selection"). A model-only call persists and
  resolves the selection without inference; presence with an empty value
  clears it.
  `toolset` names a stored selector list resolved into the direct toolset on
  the conversation's first call only (`NIF_TOOLSET` supplies the default).
  An unknown toolset fails the call; resumes retain their frozen snapshot.
  Legacy `profile`, `NIF_PROFILE` and store kind `profile` remain compatible.
  `persona` selects prompt text; `agent` selects a technical definition (see
  [Agent definitions](#agent-definitions)), with explicit arguments winning.
  `thinking` is the reasoning effort, one of `""`, `none`, `minimal`, `low`,
  `medium`, `high`, `xhigh`, `max`; `""` is the provider default (UIs show it
  as "auto") and is the only value that clears an earlier choice; `none` asks
  for no reasoning at all and is distinct from the provider default. It is
  forwarded to the provider as `reasoning_effort` — and only when non-empty,
  so a provider that does not support the field never sees one; the `llm`
  adapter maps the value onto each protocol's own form (Codex
  `reasoning {effort, summary}`, Anthropic `thinking` plus
  `output_config.effort`) — and carried on the conversation header. Which
  levels a model accepts varies; when a provider rejects the *value*, `llm`
  logs `status=effort-rejected` and retries once without the field rather
  than failing the turn.
  `discovery {…}` is an explicit client discovery: it runs `discover`,
  records the schemas in the durable discovery summary and appends them as
  a user message — no LLM turn, no promotion into the direct toolset.
  `stop: true` cancels a running turn from another process by publishing the
  same `__cancel` control a UI sends; it reports `stopped: "requested"`, never
  that the turn ended (see WIRE.md "Session stop").
  Core stores the choice in the conversation header and pins the resolved
  model across all tool rounds in a turn.
- The per-session controls freeze on the first call and persist in the
  header: `tools` (a tool allowlist the child may dispatch; at most 32 names
  are honoured, and the accepted arguments are not declared in the `session`
  tool schema), `maxRounds`
  (LLM rounds per turn, 1–`NIF_MAX_TURN_ROUNDS`, narrowing the hard ceiling),
  `maxCalls` (total tool dispatches per turn, 1-500 — every dispatch
  attempt counts, success or error), and `maxTokens` (cumulative
  provider-reported tokens per turn, checked before each new round).
  Budget exhaustion ends the turn as a budget-exhausted error — subagent
  drivers (`agent_run`/`agent_spawn`) surface it as a failure, never a
  text reply.
- `cwd` pins the conversation's **workspace**: an existing directory
  (relative paths resolve against `NIF_ROOT`), persisted in the header so
  resumed runners resolve context and paths identically. A workspace is
  **chosen** only by an explicit request — a client's launch directory, a
  `/workspace` repin — and the header records that decision (`cwdPinned`); a
  control call (a status readback, a model pin) that merely creates the header
  does not write one. A workspace that was never chosen — the header still
  names the harness-root default and carries no pin — stays repinnable even
  after turns have run, which is the way out of a conversation anchored at the
  wrong tree by that fallback. An explicit request for the path already in
  force is still a choice: it persists the pin, so the default becomes chosen
  like any other workspace. Once a workspace IS chosen it is immutable after
  the first turn, because a resume must resolve context and paths exactly as
  the original turn did — with one exception: a workspace whose directory has
  been DELETED (a merged branch's worktree removed while the conversation kept
  going) is recoverable. Core notices at the next session call that the stored
  path is not a directory, falls back to the harness root, records the fallback
  as **unchosen** (`cwdPinned: false`, so it is repinnable again), appends a
  `workspace-lost` notice to the transcript so the model reads why its earlier
  paths no longer resolve, and publishes `ev.workspace.opened` for the new tree.
  `session_info` reports such a workspace as `workspace {root, missing: true,
  fallback}`, and an empty `cwd` on a dead workspace means "land on the harness
  root". Worktree `isolation` is cleared to `shared` in the same step: it
  confines writes to a tree that no longer exists. Immutability protects a
  resume's identical context; it cannot protect a tree that is gone, and the
  alternative is a conversation nobody can work in or repair. An explicit `cwd`
  naming a directory that does not exist is still refused — a removed tree is
  recoverable, a typo is not a workspace. The one echo that is accepted is the
  dead path itself: a client started in the removed tree resends its launch
  directory on every fresh turn, so that request lands on the fallback rather
  than re-creating the dead end. While the conversation is still
  pristine (no turn anywhere — asked of the store, not of the runner's memory)
  an explicit `cwd` also re-resolves the constitution: nothing has reached a
  provider, so there is no cached prompt prefix to invalidate. An empty `cwd`
  is not a choice — it is refused rather than read as the harness root, so omit
  the key to leave the workspace alone (the one exception is the dead workspace
  above, where it IS the recovery request).
  The `session` status readback reports `cwd` and `cwdPinned`, so a client can
  say which case applies before hitting the refusal. Session runners rewrite
  path-shaped tool arguments at dispatch: bash runs with `cwd` set to the
  workspace, edit/grep/read resolve relative paths there, and git tools scope
  at the workspace repo. The system prompt component appends a workspace notice
  when it differs from the root, and always names the harness root (never the
  workspace path) — so moving a never-chosen workspace costs no prompt-cache
  rebuild. The default workspace is `NIF_ROOT` itself.
- After every chat call core records prompt tokens and uses
  `usage.total_tokens` (or prompt + completion fallback) as the best current
  occupancy. Provider, model, context, occupancy and the override are also
  mirrored into the conversation header, so meters survive restarts without
  loading the entire transcript.
- Core emits `ev.session.<id>.status` with the resolved provider/model/context and
  current `usedTokens`; clients render `usedTokens / context` directly.
  When the provider reports cached input (`prompt_tokens_details.cached_tokens`),
  the status event also carries the conversation's cumulative cache split as
  `cache {prompt, read, hitRate}` (summed prompt and cached tokens, ratio in
  percent); the conversation header keeps the same numbers as `cachePrompt`,
  `cacheRead` and `cacheHitRate`. With the frozen prompt prefix most prompt
  tokens should be cached after the first request, so a low ratio is a signal
  worth noticing (the web UI shows `⚡ <cached>/<prompt> cached` per message and
  the cumulative split in `/info`; the TUI shows a `cache NN%` chip in its
  header and the same split in `/status`).
- Persisted messages carry audit metadata that never reaches the LLM:
  `createdAt` on every message, `turnId` everywhere, and `startedAt` /
  `durationMs` on assistant, tool and error records (an `error` record is
  persisted when the LLM call itself fails, and replay skips error roles).
- Admission runs before **every** provider request, including each tool-loop
  round. Before reported usage exists, it prices the whole request (messages
  plus frozen tool schemas) with a conservative chars/4 estimate. The
  reserved headroom is the model's declared output cap from the catalog
  (`limit.output`, e.g. DeepSeek's 384000) — the provider counts the
  requested `max_tokens` against its window at admission, so a fixed 16K
  reserve once let a 736,803-token prompt overflow a 1,048,576 provider limit
  the prompt alone fit. `NIF_CTX_RESERVE` overrides the derived reserve. Core
  warns once at 75% of the way to the effective line
  (`ev.session.<id>.context {reason: "warn:threshold"}`); at it — never later
  than 90% of the window — core executes a bounded ladder: deterministic
  prune (tool results and past-turn reasoning) + the stale-read stub →
  configured compactor (one replay if it fails without a verdict) →
  derivable-result stub (`core.stubDerivable`, or `NIF_STUB_DERIVABLE=0`,
  disables it) → proportional oldest-complete-turn trim → explicit
  `context-recovery-required`. A refusal
  admission did not foresee (a provider whose real ceiling is below its
  catalog window, or one that counts the completion budget) runs the same
  ladder against the numbers the refusal itself supplied, and asks for a
  shorter reply when only the completion budget overshot — the harness never
  answers such a refusal with "run `/compact`", because reducing is its own
  job (docs/COMPACTION.md, "A refusal the ladder did not predict"). Only the compactor needs a component
  or a model; every other rung is deterministic and cannot fail, which is what
  guarantees the ladder always terminates. On the wire the `llm` component
  additionally clamps the requested output to the headroom the serialized
  prompt (messages plus tool schemas) leaves, so estimation drift in either
  layer cannot push a fitting prompt over the provider's limit. It never
  knowingly sends an over-window request. That clamp measures the prompt
  through an **observed ratio** as well as chars/4: `llm` keeps, per
  provider+model, the ratio between the `prompt_tokens` a provider reports and
  its own estimate of the same request, and prices the NEXT request's headroom
  in that scale. chars/4 alone under-counted code-dense history by ~14%
  (729,345 provider tokens against a 641k estimate), which left the full
  393,216-token completion budget in place and made the provider refuse
  prompt+completion; the ratio converges within one round trip and needs no
  configuration.
- A refusal corrects the calibration **before** recovery measures anything.
  The provider names its own count ("… 1122561 tokens (729345 in the
  messages, 393216 in the completion)"); recovery parses the prompt figure and
  raises the offset to match, so the ladder's prune/compact/trim rungs see the
  provider's scale rather than re-confirming the under-reporting estimate.
  Without it, recovery concluded the candidate already fit and declined to
  resend it — reporting `context-recovery-required … could not be reduced
  below the window` while hundreds of thousands of droppable tokens sat in the
  projection. The same block also adopts a window the refusal names when it is
  lower than the one held (`window:refusal`): the provider states the limit it
  actually enforces, and continuing to measure against a catalog number it does
  not use would refuse every request that looked like it fit. The offset is
  only ever raised by a refusal, and
  `ev.session.<id>.context {reason: "calib:refusal"}` reports both counts. A
  repeat refusal carrying no provider count proves the measure under-counts
  too, so the offset is raised before the ladder re-measures:
  `max(localCount div 7, 1)` when the refusal names no ceiling either, and the
  hard remainder `ceiling - requestedReply` when it does — the provider refused
  prompt + that reply against its ceiling, so the prompt alone is at least the
  remainder. A reply-budget clamp that does not actually lower the budget is
  not a reduction; the prompt has to come down instead. That `calib:refusal`
  event carries no `providerTokens`.
- The trigger measures in the **provider's scale, not the estimate's**: every
  successful response re-measures a calibration offset (reported
  `prompt_tokens` minus the local estimate of the same request) and
  admission, warnings and trim price candidates as estimate + offset. The
  raw chars/4 proxy can lag a denser tokenizer by tens of thousands of
  tokens — observed on a 524K-window conversation where the "90%" line
  silently fired at ~99% and a request the core called 86% was refused at
  400. The offset is model-scoped (cleared on model change, re-learned from
  the next response), seeded on resume from stored usage, clamped to
  `[0, window]`, and never persisted — it re-measures on the first response.
- The shipped `compaction_propose` is replaceable: set
  `NIF_COMPACTION_TOOL=<tool>` to select another contract-v1 implementation,
  or set it to empty to disable summarization while keeping the deterministic
  guard. The value is a **tool name**, not a component name: the runner resolves
  it in the catalog and dispatches to whichever component registered it, so a
  replacement can live in any component. An empty or unregistered value skips
  the rung in the automatic ladder and makes `/compact` answer `compacted:
  false` with `reason: "no compaction component available
  (NIF_COMPACTION_TOOL=<value>)"`. `NIF_COMPACTION_TIMEOUT_MS`, `NIF_COMPACTION_MAX_LLM_CALLS`, and
  `NIF_COMPACTION_MAX_SUMMARY_TOKENS` bound each attempt. The seam is a
  versioned contract: a candidate tool is called with `{version: 1, sessionId,
  attemptId, trigger, snapshot: {ref, generation, canonicalHigh, digest},
  budget: {…}}` — plus an optional `goal: {text, authoritative: true,
  revision}` when the conversation's objective governs — and answers either
  `{version: 1, status: "declined", attemptId,
  reason}` with one of the three stable reasons (`no-useful-cut`,
  `input-budget-exceeded`, `indivisible`), or `{version: 1, status:
  "candidate", attemptId, baseGeneration, snapshotDigest, cutBefore, covered,
  checkpoint, provenance: {model, llmCalls}}`, where `checkpoint` carries
  exactly `objective`, `constraints`, `decisions`, `completedWork`,
  `currentBlocker`, `nextSteps` and optional `files`. Anything else is rejected
  as invalid and falls through to trim — as is a `provenance.llmCalls` above the
  granted `NIF_COMPACTION_MAX_LLM_CALLS`, and a component that finds the
  request's `attemptId`, `digest` or `generation` disagreeing with the snapshot
  it reads refuses the call with `stale-snapshot`. The runner writes a
  temporary paged `compaction_input` snapshot, validates the candidate's
  generation/digest/cut/schema/size, re-hashes the covered nodes against the
  snapshot, and measures strict reduction itself (the rendered checkpoint's
  estimated tokens must be below the covered span's), then commits one
  `context_projection` document with optimistic `expectRev`. Snapshot pages are
  512000 bytes, so one huge message cannot oversize a bus message; the
  checkpoint is bounded (objective and list items ≤ 4000 characters, ≤ 32 items
  per list, ≤ 64 files, ≤ 65536 bytes encoded) and is rendered by the
  runner-owned `checkpoint-v1` template, so a checkpoint stored by one compactor
  reloads identically under another. The component
  never writes conversation or projection records.
- A successful projection emits `reason: "reset:compact"`; model-free pruning
  emits `reset:prune`; lossy fallback emits `reset:trim`. `reset:tools` remains
  reserved for an actual sticky tool-schema promotion. The prune rung also
  elides whole tool results whose declared file a LATER write changed: a stale
  read is out of date as well as rechargeable, so it is removed before any
  model is asked to summarize anything. It needs no configuration — the rules
  come from each tool's own `x-harness` declarations (`effect: read`,
  `workspace.pathFields`, `writes.paths`) — and never touches a write tool's
  result, calls with no declared path, or the last few messages. These are the only
  intentional prompt-prefix rebuilds and make cache misses attributable. The
  compaction rung reports **every** non-reset exit, never silently:
  `compact:unavailable` (no compactor configured or registered),
  `compact:failed` (dispatch error/timeout, an unreadable previous projection,
  a live context/node ledger mismatch, or a failed projection commit),
  `compact:declined` (with `detail`
  = the stable decline reason, or the runner's `no permitted cut exists yet` /
  `no committable cut exists yet`), `compact:invalid` (schema, bounds,
  claimed-call-budget, strict-reduction or boundary-resolution failure) and
  `compact:stale` (the previous projection was missing or stale, the covered
  span changed under the attempt, or the projection generation moved before
  commit). Every one of them carries a human-readable `detail`; none of them
  rebuilds the prompt prefix. The successful `reset:compact` event carries
  `generation`, `covered`, `beforeTokens` and `afterTokens`. The threshold
  warning (`warn:threshold`) carries `trimAt` — the effective rung in tokens —
  so a UI can name the same percentage core prints instead of inventing one.
- A lossy trim removes the **measured smallest** whole-turn prefix that fits,
  not its structural floor: `reset:trim` carries `proportional: true` for such a
  cut. One indivisible step from the trim line to "keep only the newest user
  request" made whichever turn sat at the boundary decide the outcome — one step
  between "trim a little" and "discard almost everything". On the live case the
  projection was ~698k tokens against a 458,752 target: the floor kept 525
  messages at 279,202 tokens (179,550 below the line it had to reach) while the
  measured cut keeps 1271 at 458,196 tokens — 746 more messages retained. A
  boundary that would save under 5% of the budget is skipped instead (the
  prompt-cache rebuild would not pay for itself), and the cut always lands on a
  user-turn boundary so `tool_call_id` pairs stay whole.
- The rung also reports `compact:retry` when it replays a failed compactor. A
  `casFailed` outcome that kept its verified snapshot (a dispatch error or
  timeout — a failure that says nothing about the history) is replayed **once**
  before the lossy rung; a decline, an invalid answer or an absent component is
  a verdict about the history and is never retried. The commit the replay
  produces is an ordinary `reset:compact`.
- A lossy trim is attributed, not just announced. The omission notice names the
  failed compaction route (`", N compaction attempts failed first
  (compact:failed: …) — a compacted checkpoint would have kept more of this
  span"`) and carries a `context_recall` pointer to the first dropped canonical
  id, so the one notice that loses the most history is also the one that says
  why and how to get it back. The count and the last reason travel in the
  conversation header (`compactFailures`, `compactReason`) alongside
  `trimThrough`, so a restart rebuilds the same notice instead of a
  range-honest placeholder with no explanation; a later commit clears both.
- A boundary is only offered to the compactor when it resolves to canonical
  history. A covered span that starts at an omission notice (the projection a
  lossy trim leaves behind) resolves its `covered.from` to the first canonical
  entry the checkpoint actually absorbs; a span with no canonical coverage at
  all is never offered. A conversation that trimmed before it ever compacted
  can therefore still commit a checkpoint — it previously could not, and the
  refusal was silent, so the ladder trimmed generation after generation.
- Canonical `message` documents are immutable and append-only. Prune and
  compaction change only the provider projection; a restarted runner validates
  and reloads the durable checkpoint plus retained canonical tail, while
  `context_recall` resolves canonical, spill and checkpoint refs. A checkpoint
  ref returns the structured summary and generation, not paged text. Missing
  snapshots fail explicitly; the current summary is never substituted. Its
  `mode: search` greps the conversation's whole canonical `message` history —
  every message, including the span a trim or compaction dropped, where no notice
  names individual refs (search reads `message` documents only; spill bodies and
  checkpoints are never searched, their refs resolve them). Missing or
  corrupt projection refs fail explicitly instead of silently replaying an
  oversized span.
- Use `context_recall {mode: "exchange", ref: {source: "canonical", id: "…"}}`
  on a search hit to see a command and its result together. It looks up to 12
  adjacent messages in this session, matching by call ID. Choose `callId` for
  parallel calls. Excerpts are bounded; follow result or spill refs for more.
  A missing partner is not a failed command.
- `context_recall {mode: "history"}` lists the current checkpoint and up to
  eight preceding generations, newest first (`offset` starts at 1, `limit`
  controls page size). Open a returned ref with `mode: "full"`. These are
  overlapping snapshots, not separate chapters. Archiving is best effort;
  old or missing snapshots show `available: false`. Neither mode rewrites history.
- `context_release {callIds?, refs?, reason?}` records the model's own
  preference for results it no longer expects to need. It changes nothing on
  its own: the runner re-validates each id (a canonical tool result of this
  conversation, outside the recent window, from a non-write tool) and elides
  qualified ones only at the next reduction, announced as `reset:prune` with a
  `released` count. The elided body names the reason, keeps its
  `context_recall` ref, and the canonical original is untouched. Disable the
  tier with the declared `core.releaseHints` setting (`NIF_RELEASE_HINTS=0`).
- At the context warning, `context_status.reclaimable` records the estimated
  net tokens saved by stubbing outdated and repeatable results, not all possible
  reductions. Check `sampledAt` and `generation`: this is a pre-reduction sample,
  not live usage. Absent means unknown. No extra model call is made.
- `context_recall {ref?, mode?, callId?, query?, session?, role?, scope?, offset?, limit?}` is
  the resolver behind those notices: `ref` is one `{source, id}` object or an
  array of them (`source` is `canonical`, `spill` or `checkpoint`), `mode: full`
  (the default) pages one document with `offset`/`limit` under a 256 KB
  per-document ceiling, `mode: match` greps one document's lines — bounded
  by `limit` lines only, with no byte ceiling, so a query matching one
  enormous single-line result returns that line whole — and
  `mode: search` greps the conversation for messages mentioning `query`
  (`role` filters them; `scope` defaults to `"session"` and `"all"` searches
  every conversation, naming the ones the hits came from; `session` picks the
  conversation to search — a session-leased call may name only ITS OWN
  conversation, so naming another is a provenance refusal, while direct bus
  callers may name any) and returns bounded one-line hits whose `id`
  can then be read back as a `canonical`
  ref. Defaults: 2000 lines, 50 matches, 20 hits; the tool is on demand and
  read-effect, and it is `runner`-exempt so subagents can always reach it.
- A provider-reported `context-overflow` gets up to two receipt-backed
  recovery attempts per logical request. The same prune → compactor → trim
  order is re-measured; a third overflow is terminal, never an unbounded
  retry loop. The first attempt adopts the window and prompt count a refusal
  names and clamps the reply budget with a margin below the ceiling
  (`window/128 + 512`). A repeat refusal that carries no provider count
  proves the local estimate under-counts: the second attempt raises the
  calibration offset by that under-count and re-measures every rung in the
  provider's scale instead of resending a near-identical prompt. When
  capacity is unknown and the refusal carries no parseable window, each
  attempt reduces blind (lossless prune, then trim to the newest request)
  and the retry only goes out if the candidate actually shrank — an
  irreducible candidate ends terminal instead of resending what was
  refused. The adapter normalizes provider overflow wordings (including
  the bare `"Context limit exceeded"` body some hosts return) to the
  stable `context-overflow` prefix; the runner's classifier carries the
  raw phrasings as a fallback.
- A lossy trim is **durable**: it records the canonical seqNo it cut
  through in the conversation header (`trimThrough`) and **every** resume
  path honors it — the plain one and the projection one — so a restart
  rebuilds the trimmed projection instead of re-inflating the full
  pre-trim context while the meter restores post-trim usage. That covers a
  trim that lands *after* a checkpoint was committed: a projection's
  `retained` list is only the commit-time tail, so the resume drops every
  retained ref at or below the watermark (canonical history keeps them for
  `context_recall`) and re-inserts the omission notice in its place.
  Dropped turns remain in canonical history for `context_recall`, and the
  omission notice is DURABLE: a resumed runner rebuilds the trimmed
  projection and re-inserts the notice (range-honest — it names the
  canonical span below the first kept seq, not the live run's exact
  `coveredFrom`/`coveredTo` pair), so a restart keeps a visible pointer to
  what the projection dropped. `mode: search` is the way back into trimmed
  history — the notice carries no recall ref, because a whole-turn drop
  covers many messages.

- The prune step is byte-exact and model-free: a tool result over 8192 bytes is
  rewritten as its first 4096 bytes, an `[tool result middle pruned: N bytes
  omitted — recall the original with context_recall {"ref": {"source": "spill",
  "id": "<convId>:<seq>"}}]` marker, and its last 1024 bytes — never twice,
  and never when the result would not shrink. The same step tombstones past
  turns' reasoning: every assistant message but the last has its `reasoning`
  replaced by a one-line `[thinking omitted — …]` stub naming its canonical
  recall ref (`context_recall` still reaches the original), since providers
  discard prior-turn reasoning on replay while the meter counted it; the last
  assistant turn keeps its reasoning for a tool-loop continuation. The
  marker's `source` is `spill`
  exactly when the result was spill-backed and the promoted document
  re-verified, else `canonical`, and its `id` is the canonical seqNo the notice
  quotes, so it can be passed straight back to `context_recall`. Those three
  numbers are constants, not configuration. `context_recall` itself is on
  demand, not hidden: `discover` lists it, `invoke` accepts it and a bare name
  still dispatches, but a conversation frozen with a `tools` allowlist refuses
  it like any tool outside that list — the one case where a prune or spill
  notice's instruction cannot be followed.
- Read-only `context_status` answers "how close am I, and what was lost?" for
  one conversation: window, last-persisted usage, the shared warn/trim lines
  and output reserve, the lossy-trim watermark with structured loss
  attribution, projection coverage and retained compaction-input metadata. It
  never compacts, retries or writes history, so it is safe mid-turn; usage is
  the last persisted sample, not a live request measurement. See "Core tools"
  for the full field set.

## Self-extension and component lifecycle

The agent adds capabilities at runtime, mid-conversation:

1. writes a component source (Nim: `import niffler/sdk`, typed tool
   pattern; Go: `import sdk "niffler.dev/sdk"`; TypeScript: the `sdk/ts`
   package — see the system prompt). A TypeScript build needs `node` and `npm`
   on PATH (a missing one refuses with `node and npm are required on PATH for
   ts components`), generates `package.json`/`tsconfig.json` around a `file:`
   dependency on `<root>/sdk/ts`, and its `var/bin/<name>` is a node wrapper
   that `require`s `var/build/<name>/dist/main.js` by absolute path — copying
   that "binary" elsewhere, or deleting `var/build/`, breaks the component with
   no error message explaining why
2. `build {lang, name, source, files?, defines?}` (the `builder` component)
   compiles it into `var/bin/` (`files` adds further Go sources, `defines`
   passes compiler defines). Check its result instead of assuming the binary
   exists: `{ok, lang, name, binary, log}` on success, `{ok: false, lang,
   error}` on failure, where `error` is the compiler's own output tail (2000
   bytes). No exit code is reported, so a build killed at its internal budget
   (Nim, Go and `npm install` 300 s, `tsc` 120 s) reads exactly like a
   compile error with whatever output it had produced
3. `spawn {name, binary, replicas?}` (core) starts it; it registers itself;
   new conversations expose its tools directly (when not on demand), existing
   ones reach them via `discover` + `invoke` (see [Progressive tool discovery](#progressive-tool-discovery)).
   `spawn` reports ok only once that registration landed in the catalog: a
   refused registration (the catalog's reason) or a silent component past
   `NIF_SPAWN_WAIT_MS` fails the call with the reason and a bounded tail of
   the child's log, and rolls the attempt back — replicas stopped, nothing
   persisted — so the name is free for an immediate corrected re-spawn. A
   component that registered but whose store record could not be written
   (store down) also fails, with `registered: true`: it runs now and is gone
   after the next boot, which is not a plain success
4. `kill {name}` stops every replica temporarily (restored on next boot);
   `remove {name}` stops the group and deletes its persisted record. A runner
   is killed the same way (`kill {name: "session-<id>"}`) but comes back on
   the next session call, not on the next boot. A rebuild does not reach a
   running process — the old binary keeps executing — so picking up new code
   is `kill` then `spawn`; before that, `spawn` answers `component already
   supervised: <name>`

A fabric program that stabilizes takes the same route: `fabricprog` is the
scratchpad, `builder.build` + `core.spawn` is graduation (see
[FABRIC_GUIDE.md](FABRIC_GUIDE.md)).

`replicas` is optional (1–16, default 1) and is persisted. Use it only for
stateless or externally coordinated components: all replicas share the same
`svc.<name>.call` NATS queue group, so concurrent requests distribute one per
process. Never replicate single-writer `store`, or a component such as `edit`
whose mutation/undo state is process-local. The default Nim SDK pump remains
serial — one thread, one handler at a time. **A blocking Nim handler must
pump**: while it waits on a child shell (`runCmd`/`runArgv`), a cross-component
request (`request`/`requestEnvelope`) or any other wait, it is the only thing
that can serve the next queued call, so without pumping every other session's
call to that component sits in the NATS queue for the whole wait (measured: an
`echo` waited 2.86 s behind a `sleep 3` in `bash` — pure head-of-line blocking,
not a lock: the write gate refuses with `E_WRITE_BUSY` rather than waiting).
The SDK wires this in: `runCmd`'s wait loop calls a `procutil.onWait` hook that
serves queued calls re-entrantly (`tick`/`pumpCallsReentrant`, bounded by
`maxReentrantDepth` = 8), `request`/`requestEnvelope` poll the inbox and pump
instead of calling `natsConnection_Request`, and a hand-rolled wait loop calls
`tick(comp)` per slice (`components/processes`). Re-entrancy stacks handlers on
one thread, not parallel goroutines: module-level single-slot globals that a
wrapper publishes for its handler must save/restore, and the SDK saves/restores
`c.sessionContext` around every dispatch. A **check-then-act sequence over
shared state** (decide from a table, then persist the decision through a bus
call, which pumps) runs inside `withExclusive`: a nested handler then serves no
queued call until the section ends — `locks`' `lock_acquire`/`lock_release`
are the worked example, since a nested acquire between its conflict check and
its table update would grant the same path twice. HTTP handlers use
`sdk/niffler/httpx` (one request through `curl`, which `runArgv`'s wait loop
pumps) instead of `std/httpclient`, which blocks the thread and holds the
pump; `plugins`, `skills`, `observe`, `jev` and `von` do. `tests/t_sdk_pump`
pins both seams against a real component. `tick` (and `runCmd`'s `onWait`)
serves the observation surfaces too: raw taps always, subscription event
handlers (`comp.on`) unless a `withExclusive` section is on the stack, and
never `ev.sys.drain` (the shutdown barrier stays on the main loop). For a
short bounded pause inside a handler, `c.sleepPumping(ms)` ticks in ~25 ms
slices instead of holding the pump for a plain `sleep`. Its initial NATS
connection retries
for up to 60 seconds while the bus is binding, then fails into the supervisor's
normal backoff; shutdown interrupts that wait. A component may explicitly own native concurrency when replicas do not
fit: prefer `std/threads` + `std/locks` for long-lived/shared-state Nim workers,
use `taskpools` for isolated jobs, and never use `asyncdispatch`. In Go,
ordinary `Tool` handlers remain exclusive; an audited handler can use
`ToolConcurrent` (bounded to 16 in flight by default, configurable through
`ConcurrentLimit`). Concurrent handlers must synchronize shared state and must
not synchronously call a serialized tool on their own component. Both store
engines (`store-sqlite`, `store-tidb`) register their reads (`get`, `list`,
`search`, `instance_list`) as `ToolConcurrent` and open a real connection pool,
so a slow query cannot hold every other session's lookups; writes stay on the
serial lane, so two write transactions never contend. Dispatch is
scheduled by a per-component delivery loop: a NATS callback only enqueues, so
a long handler (a streaming chat) can never stall delivery of unrelated
calls, and a serialized handler starts only when no concurrent handler is
running rather than parking a writer lock that would block the readers behind
it too. This server-side choice is independent of the runner-facing
`x-harness.parallel`
hint: a tool that declares `parallel: true` may be dispatched
concurrently with other parallel-marked tools in the same assistant
message (`grep` and `read` do; `files`, though read-only, does not, so
an `invoke`d `files` serializes).

**Restart policy**: every supervised child carries one — `never` or
`on-failure` (the default; a restarted child is tried after 1 s, doubling per
consecutive crash, capped at 8 s). The manifest sets it per component
(`manifest.yaml`), `spawn` always uses `on-failure`, and session runners are
always `never`.

**Persistence of shape**: spawned components are recorded in the store
(kind `component`) and restored on normal boot. A stored record whose name is
also declared in `manifest.yaml` is skipped on restore — the shipped definition
wins, silently — so replacing a shipped component means editing the manifest; a
`kill` + `spawn` under the same name holds only for the current boot. `--minimal` leaves those
records untouched but does not restore them. `core` itself, the bus, the
catalog and the supervisor are not removable — that asymmetry is the
architecture (ARCHITECTURE.md).

## Component ecosystem (`plugins`)

The `plugins` component is the ecosystem front door — community component
packages are plain GitHub repos with a `niffler.json` manifest at the root
(one repo = one package = N components). Manifest v1 keeps the compact
`{name, components: [{name, lang, main, sources?, env?, defines?, interactive?}]}`
form. Manifest v2 uses `{manifestVersion: 2, components: [{name, lang,
project, build: {steps: [[argv...]], artifact: {path, runner}}}]}`: the
package owns `package.json`/lockfiles, `go.mod`/`go.sum`, or Nimble files;
Niffler only supplies the SDK placeholders and builder seam. `lang` is
metadata for the Nim, Go, or TypeScript SDK; recipes may combine external
package tools (for example a Go/Wails client uses npm and wails). The builder
rejects unsupported commands and shell-wrapper steps, while project/artifact
paths must stay inside the clone, and
a manifest that declares no components is rejected. Repos tagged with the GitHub
topic `niffler-component` are discoverable without any registry:

| Tool | What it does |
|---|---|
| `plugin_search {query?}` | GitHub topic search; returns repo, description, stars, plus the winning `query` and per-attempt diagnostics — GitHub ANDs the words, so a zero-hit query is retried with fewer of them |
| `plugin_installed` | the packages installed on this harness |
| `plugin_install {repo, version?}` | clone `var/plugins/<pkg>@<ref>/`, build each component via the builder (`build` for v1, `build_package` for v2), then `spawn` each service component (approved). Installing a package whose record and checkout are both live is an error, not a re-install — use `plugin_update`, or `plugin_remove` first; a record whose checkout is gone (var/plugins wiped by hand, store kept) is stale and is repaired by a fresh install; the clone is shallow (`--depth 1`) and v1 Go packages carry an untracked `go.work` for manual builds |
| `plugin_update {package}` | to the latest release tag: remove, reinstall at the new ref; a package with no releases (tracking a branch) is pulled in place (`git pull --ff-only` of the existing clone) and rebuilt when the pull moves HEAD or the installed artifacts are stale/missing; a record whose checkout is gone is reinstalled from scratch at its recorded ref. A **branch** pin never graduates to a release here, deliberately — a branch install tracks its branch, and `main` is routinely ahead of the newest release, so repointing it at a tag would silently downgrade it. To adopt a release from a branch install: `plugin_remove`, then `plugin_install {repo, version: "vX.Y.Z"}` (install refuses while a record exists) |
| `plugin_remove {package}` | `core.remove` every supervised component, delete the clone, drop the record |

- Install/update/remove all carry `x-harness.approval: "always"` — they
  run third-party code, and every individual spawn/remove is approved
  again by core. Never run them with `NIF_AUTO_APPROVE=1` unless you trust
  the publisher.
- The default ref is the latest release tag, else the default branch.
  `version` pins a tag or branch explicitly.
- Components always build from source via the `builder` — the same path
  agent-written components take. Running Niffler already provides the
  toolchain (Nim/Go and the NATS SDK), so no NATS C library is required; every
  platform compiles with its own toolchain. A Go entry may declare
  `"sources": ["component/helper.go", ...]`; these must be non-symlink `.go`
  files **in the same directory as `main`** (the plugins manifest reader refuses
  a path in a subdirectory, and only the basename reaches the builder), at most
  64 files and 2 MB in total, and the builder compiles them with `main` as one
  package. A `sources` key on a Nim or TS entry is refused when the manifest is
  read.
- Manifest-v2 packages declare dependencies in their own ecosystem files:
  TypeScript uses `package.json`/`package-lock.json`, Go uses `go.mod`/`go.sum`,
  and Nim uses `.nimble`/lockfiles. The recipe runs from the declared project
  directory, so `npm ci`/`npm run build`, `go mod download`/`go build`,
  `nimble install`/`nim c`, or `npm ci` followed by `wails build` all use the
  package's normal dependency semantics. A Wails desktop client is a Go
  component with an `executable` artifact and may be marked `interactive`.
  `${NIF_SDK_ROOT}`, `${NIF_SDK_GO}`, `${NIF_SDK_TS}`, `${NIF_PROJECT}` and
  `${NIF_OUTPUT}` are the only builder substitutions. Steps are argv arrays,
  not shell strings, and the builder rejects traversal, symlinked inputs,
  oversized projects, unsafe runners, and undeclared artifacts.
- A component manifest entry with `"interactive": true` is built into
  `var/bin` but is not passed to `core.spawn`. It is a terminal client (for
  example a TUI) that the user starts manually, so it is not supervised or
  restarted on boot. Stop any running client manually before removing or
  updating its package.
- A manifest entry may carry `defines` (an array of `-d:`-style prepends) and
  `env` (an array of `NAME=value` strings). Both are passed through — `defines`
  to the builder (Nim only: a Go or TS build accepts and silently ignores
  them), `env` to the spawn — so a package can carry its own configuration
  without editing the manifest.
- Install records live in the store (kind `plugin`, id = package name);
  they are wiped by `--recover` like all component records — a fresh boot
  re-clones from the recorded repo/ref on reinstall.
- The GitHub API is used unauthenticated (60 req/h/IP).
- Publishing: add the `niffler-component` topic and tag releases
  (`v1.0.0`). The release workflow in the
  [`gokr/niffler-weather`](https://github.com/gokr/niffler-weather) sample
  dogfoods: it boots a harness and installs the package through
  `plugin_install`, so every tag proves the package installs cleanly.
- A package can extend or correct model metadata by registering a hidden tool
  with `x-models-source: {version: 1, priority: ...}`. The `models` component
  discovers it automatically and applies its JSON Merge Patch while that
  component is present. See [Source plugins](#source-plugins).
- Three reference shapes exist in-tree: the `gokr/niffler-weather` package
  (Nim), the MCP bridge (a spawned Go component), and
  `examples/dialog/dialog.sh` — a whole bash component with no SDK at all.

## Skills

The `skills` component gives the agent reusable workflow guidance — the open
[Agent Skills](https://agentskills.io) format (SKILL.md files with YAML
frontmatter), the same convention Claude Code, opencode and Cursor use.
The keys Niffler reads are `name`, `description`, `version`, `license`,
`tags` and `allowed-tools` (lists for the last two); `allowed-tools` is
metadata the model reads, never an enforced restriction. Read/load is
read-only over the bus, and the only writes are the approval-gated
`skill_install`/`skill_remove` pair in the two managed directories; no tool
adds skills to the prompt — loading is progressive disclosure through the
tool result.

All eight tools are **on-demand** (`x-harness.onDemand`): none sits in a
conversation's frozen direct toolset, so the first reach for one is a
`discover` + `invoke` hop (see [Progressive tool
discovery](#progressive-tool-discovery)). Loading a skill appends its text
to history — nothing here rewrites the frozen prompt prefix, so a
`skill_load` costs a cache read, not a cache miss.

A conversation that already holds a skill gets a **notice, not a second
copy**. `skill_load` and `skill_resource` (the two progressive-disclosure
pulls) are idempotent per conversation: each delivery is recorded as a
`skill-load` store document (`<session>:<skill name>`, or
`<session>:<skill name>:<resource path>` one level down, holding the
delivered text's digest — swept with the conversation by
`conversation_delete`), and a repeat with byte-identical content answers
`alreadyLoaded: true` with a short `[already loaded] …` text instead of
re-dumping it. That is the cheaper answer for the cache (a one-line tool
result instead of a full body) and the better instruction for the model
(follow the copy in hand rather than re-reading a guide). The comparison is
of *content*, not of name, so a skill or resource that changed on disk after
it was loaded is served fresh; `force: true` re-delivers unconditionally, for
a conversation whose copy a compaction step has since elided. Store failures
read as "never delivered" and never fail the call — the worst case is the
duplicate this replaces. `skill_list` and `skill_resources` mark each entry
`loaded: true` when the conversation already holds exactly that text, so the
model can see what is safe to skip before asking; `skill_audit` and
`skill_search` are untouched (an audit is about the disk, a search about the
network). The catalogue's marking read runs under a 300 ms budget and simply
leaves entries unmarked when the store cannot answer — advisory information
is never worth stalling a listing for.

Skills resolve by name in this order:

| Source | Directories |
|---|---|
| project | `<conversation workspace>/.agents/skills` (direct bus calls without workspace context use `$NIF_ROOT`) |
| home | `~/.agents/skills` |
| bundled | `<repo>/skills`, then `$NIF_ROOT/skills` for relocated deployments; never removable |

First match wins; every call scans afresh. The workspace arrives as private
per-call context and never changes a frozen prompt. `skill_audit` shows
shadowed and invalid copies. Foreign-agent home/project directories and XDG
opencode trees are no longer scanned; explicitly copy/import their skill trees
into a supported directory. The old Niffler `~/.niffler/skills` directory is
also an explicit migration source, not a discovery root; existing files are
not moved or overwritten automatically. `NIF_SKILLS_BUNDLED_DIR` is removed.
The walk does not follow symlinked directories or SKILL.md files; copy real
skill trees rather than linking them.

Bundled skills (`todo-markdown` — keep todo state in a repo TODO.md,
not in tool state; `niffler-tools` — which tool fits which job;
`niffler-fabric` — constructing fabric programs; `niffler-harness` —
operating the running harness itself) make Niffler useful out of the box;
shadow one by dropping a same-named skill into a project or home directory.

When **no** bundled tree is reachable — a deployment shipping `var/bin`
without the repo checkout, where neither `<repo>/skills` nor
`$NIF_ROOT/skills` exists — discovery falls back to the bundled SKILL.md
files **compiled into the binary**. Those entries report source `bundled`
and dir `(baked)`; they carry no resources (`skill_resources` is empty —
none of the bundled skills ship any) and are never removable. Disk always
wins by name, so a checkout is unaffected by the fallback.

| Tool | What it does |
|---|---|
| `skill_list {query?, source?}` | available skills (name, description, version, license, tags, allowedTools, source, dir — `license`/`allowedTools` are inert metadata; `loaded` is true when this conversation already holds that exact body); filter by substring or source; compiled-in fallback entries report dir `(baked)` |
| `skill_search {query, owner?}` | online search of the skills.sh registry (the `npx skills find` backend): name, repo source, install count, slug and url (at most 20 hits per call; a query under 2 characters is refused before any network call, and a failed call returns the HTTP error text); the `source`+`name` pair feeds `skill_install` directly |
| `skill_load {name, force?}` | the skill's markdown body (frontmatter comes back as fields) + its resource list into the conversation (the load mechanism); a body over 200 000 bytes is truncated with `truncated: true`. **Loading is idempotent per conversation**: asking again for a skill whose body this conversation was already served returns `{alreadyLoaded: true, text: "[already loaded] …"}` — the resources list, no second copy of the body (its digest, not just its name, is what is compared, so a skill edited or re-installed since is delivered fresh); `force: true` re-delivers it anyway, for when a compaction step has elided the body |
| `skill_resources {name}` | the skill's `references/`, `scripts/`, `assets/` files, one level deep — a file in `references/sub/x.md`, or a symlinked file, is neither listed nor readable; `loaded` marks the ones this conversation already read |
| `skill_resource {name, path, force?}` | read one resource on demand; like `skill_load`, a resource this conversation already read answers `{alreadyLoaded: true, text: "[already loaded] …"}` instead of a second copy (digest-compared, `force: true` re-reads) |
| `skill_audit` | read-only, unmerged inventory of every SKILL.md on disk — plus names served only by the compiled-in fallback (dir `(baked)`): marks the active winner per name and every shadowed/invalid copy (invalid = unreadable SKILL.md, unparseable frontmatter, or no name even after falling back to the directory name — a SKILL.md that omits `name:` is accepted under its directory's name; discoveries merge in `skill_list`, so shadowing is only visible here) |
| `skill_install {repo, skill?, global?}` | clone a git repo, copy the chosen SKILL.md tree into `~/.agents/skills` (default) or `<conversation workspace>/.agents/skills` |
| `skill_remove {name}` | delete a skill from a Niffler-managed directory only |

**Advisory content inspection** (`sdk/niffler/skillcheck.nim`). A skill body
is machine-written text, so `skill_load`, `skill_resource` and `skill_install`
run a bounded linear scan over it and report what they saw as a `warnings`
array (`{kind, detail, line}`) plus one leading line in the result's `text`
projection — which is both the first thing the model reads and the head a
client's tool card shows. `skill_install` additionally reports the findings
**before** the approval gate through `x-harness.advisory` (`skill_advisories`,
computed from a throwaway clone), so the human sees them in the approval
prompt itself — see "Pre-approval advisories" above. Four classes: `invisible-unicode` (zero-width, bidi
overrides, tag characters, variation selectors, stray C0 controls — the stego
channel), `shell-bootstrap` (a fetched payload piped into `sh`/`bash`/`python`
etc., or `eval $(curl …)`), `credential-path` (`~/.ssh`, `~/.aws`, …) and
`hook-config` (mentions of `.claude/settings.json`/`.cursorrules`, which
Niffler never reads). **Nothing is blocked and `ok` stays true**: the scan is
pattern evidence, not a verdict — a legitimate installer's SKILL.md documents
`curl | bash`, so the finding names the line and leaves the judgement to the
reader. Clean text carries no `warnings` field at all. `skill_install` also
reports the `commit` it cloned (the depth-1 clone used to leave no record of
what was installed). `skill_list` and `skill_audit` carry the same `warnings`
array per entry when there is something to say.

- `skill_search` is a read-only HTTP call to `https://skills.sh/api/search`
  (unauthenticated); it is not gated on approval. It returns at most 20
  hits per call, and `owner` narrows the same query — it is not a separate
  namespace. Install is: search →
  `skill_install {repo, skill}` → approval dialog → done.

- Existing skills in foreign-agent directories require explicit copying into
  workspace `.agents/skills` or user `~/.agents/skills`. `skill_install`
  imports from a repository without Node, via plain git. It copies SKILL.md
  trees without running code and accepts `owner/name`, GitHub URLs and local
  `file://` repositories.
- Repos holding several skills (e.g. `vercel-labs/agent-skills`) require the
  `skill` parameter; `skill_install` lists the candidates when it is missing.
  The parameter matches a skill's name or its directory basename.
- `skill_install` needs `git` on `PATH`: it clones `--depth 1` into
  `$NIF_ROOT/var/skills-tmp/<name>` (removed again afterwards) from
  `https://github.com/` — older releases can only be reached through a
  mirror by pointing `repo` at one — and copies the whole skill directory,
  resources included. It refuses a name whose destination already exists
  (`skill_remove` first); the result reports `source: home|project`.
- `skill_remove` refuses anything outside `~/.agents/skills` and
  `<conversation workspace>/.agents/skills` — skills other agents installed into shared
  dirs are removed with their own tooling.
- Install and remove carry `x-harness.approval: "always"` (they write outside
  `var/`).

## Provider registry (`provider`)

Configured LLM backends are store records, not a config file. The
`provider` component keeps them under kind `provider` (id = nickname, plus
the `active` marker doc) and exposes them to the agent and to `llm`:

None of these is in a conversation's frozen direct set: `provider_add`,
`provider_remove`, `provider_list`, `provider_switch`, `provider_models`,
`provider_export` and `provider_import` are `x-harness.onDemand` (reachable
through `discover` + `invoke`), while `provider_update`, `provider_status`,
`provider_active`, `provider_get`, `provider_use_environment` and the three
OAuth tools are `x-harness.hidden` (clients only — `invoke` refuses them).

| Tool | What it does |
|---|---|
| `provider_add {nickname, apiKey, protocol?, baseUrl?, model?, catalog?, context?, plugin?, stripPrefix?, active?}` | add or overwrite an API-key provider (upsert by nickname; `protocol`: `openai-chat` default or `anthropic`); the first provider — API-key or OAuth — becomes active automatically unless `active: false`; `stripPrefix` sends a namespaced model id without its `vendor/` prefix for gateways that route on the canonical id (e.g. `glm-5.2` for `alibaba/glm-5.2`); response is redacted |
| `provider_update {nickname, apiKey?, protocol?, baseUrl?, model?, catalog?, context?, plugin?, stripPrefix?}` | hidden client API for partial updates; omitted API key is preserved |
| `provider_oauth_start {protocol, method?, nickname?, model?, active?}` | hidden, start a subscription login: `protocol` `openai-codex` (ChatGPT Plus/Pro) or `anthropic` (Claude Pro/Max); `method` `browser` (local callback) or `device` (headless, OpenAI only). Returns `{flowId, url, userCode?, callbackAvailable, expiresAt}` |
| `provider_oauth_complete {flowId, code?}` | hidden, poll/finish a login; returns `{pending, retryAfterMs?}` until the callback (or pasted `code`) lands, then stores the provider and reports it redacted |
| `provider_oauth_cancel {flowId}` | hidden, cancel a pending login and close its callback listener |
| `provider_list` | all stored providers (redacted — no keys/tokens), which one is active; each entry carries `authType` (`api_key`/`oauth`), `protocol` and `expiresAt` |
| `provider_status` | hidden, redacted effective provider including environment fallback and `hasKey` |
| `provider_active` | hidden internal read of the effective provider's full config, credential included |
| `provider_get {nickname}` | hidden internal full-config read used to pin an explicit stored provider across a turn |
| `provider_models {nickname?\|baseUrl?, apiKey?, refresh?}` | model ids the provider's `/models` endpoint currently serves — a stored provider by nickname, or an explicit endpoint+key (the connect form, before the credential is saved); the two shapes are alternatives (`nickname` wins if both are given) and one of them is required. Disk-cached 5 min per endpoint (stale cache served when the probe fails); errors are returned to the caller so clients can fall back to the catalog |
| `provider_switch {nickname}` | make another stored provider active; the next chat call (and `llm_resolve`) uses it immediately, with no restart |
| `provider_use_environment` | hidden client API that clears the stored marker and returns to `NIF_OPENAI_*` |
| `provider_remove {nickname}` | delete a provider; if it was active, the alphabetically first remaining provider takes over, else the `NIF_OPENAI_*` fallback resumes |
| `provider_export` / `provider_import` | JSON backup/migration round-trip, credentials included; import merges, validates records and can restore the active marker |

Exposure flags, so the per-row prose need not be parsed: the `provider_oauth_*`,
`provider_status`, `provider_active`, `provider_get` and
`provider_use_environment` rows are **hidden** client API (a UI or an operator
calls them; the model never sees them), while `provider_add`, `provider_update`,
`provider_list`, `provider_switch`, `provider_export` and `provider_import` are
**on-demand** — the model reaches them through `discover` + `invoke`. The four
credential-moving tools carry `x-harness.approval: "always"` (below), and
`provider_models` runs under a 20 s timeout.

Omitted fields take protocol defaults: `openai-codex` infers the ChatGPT backend
URL and `anthropic` the Anthropic one (under `openai-chat` a `deepseek` or
`openai` nickname implies its own base URL), the model defaults to
`deepseek-chat` (`openai-chat`), `gpt-5.4` (`openai-codex`) or
`claude-sonnet-4-6` (`anthropic`), and the two OAuth protocols infer their
models.dev catalog id (`openai`/`anthropic`).

#### Embeddings

A provider may also carry an embedding model, in two optional fields that are
deliberately separate from `model`: one chat model cannot express "chat on A,
embeddings on B", which is the normal case for a gateway (Synthetic serves
`syn:small:text` for chat and `hf:nomic-ai/nomic-embed-text-v1.5` for vectors).
`embedModel` names it and `embedBaseUrl` points embeddings at a different base
URL when the backend serves them elsewhere. Both ride through `provider_list`
(the redacted summary), `provider_get`, `provider_export`/`provider_import`
and `llm_resolve` (`embedModel`), so a client can show and edit them without
an admin round-trip.

The hidden `llm.embed` tool consumes them: it resolves the provider exactly as
`chat` does (active provider, or an explicit `provider` arg), takes the model
from `model` → `embedModel`, the base URL from `embedBaseUrl` → `baseUrl`, and
posts `{model, input, dimensions?}` to `{base}/embeddings`. A result is
`{ok, provider, model, dimensions, embeddings: [[float…]…], usage?}` with the
vectors aligned to the inputs by `index`, not by response order. Runners ingest
tool text, so this result is text-shaped: it is meant for ranking a candidate
set the caller already holds, or for a caller that persists vectors itself
(semantic `context_recall` additionally needs a store kind, a chunker and an
incremental update path — a separate work item).

Two limits, stated rather than papered over:

- **OpenAI-compatible only.** Ollama works through its OpenAI shim
  (`embedBaseUrl: http://localhost:11434/v1`); its native `/api/embed` is a
  different request and response shape and is out of scope. `anthropic` and
  `openai-codex` providers are refused with that fix named, instead of sending
  a request the endpoint cannot answer.
- **No guessed model.** A provider with no `embedModel` fails with
  `provider "x" has no embedding model — set it with provider_add {embedModel: "…"}`;
  a chat model id sent to `/embeddings` is a 400, so naming the fix is the only
  useful answer.

### Wire protocols

Each provider carries a `protocol` that `llm` routes on:

- `openai-chat` — the OpenAI-compatible Chat Completions endpoint (default;
  DeepSeek, OpenRouter, local vLLM, …).
- `openai-codex` — ChatGPT's Codex Responses endpoint
  (`https://chatgpt.com/backend-api/codex/responses`) with ChatGPT OAuth
  headers (`chatgpt-account-id`, `OpenAI-Beta: responses=experimental`);
  messages are translated to the Responses API input format and the SSE event
  stream (text/reasoning deltas, function calls) is mapped back to the
  shared result shape.
- `anthropic` — the Anthropic Messages endpoint; OAuth logins send Claude
  Code identity headers and betas, system prompts lead with the Claude Code
  preamble, and tool calls/results are translated to `tool_use`/`tool_result`
  blocks (consecutive tool results merge into one user message); its usage is
  normalized for core's counters — `prompt_tokens` is input + cache reads +
  cache writes, while only cache **reads** count as cached tokens (cache
  writes are billed at write rates). Across all three protocols a `usage`
  object accompanies the result only when the provider reported non-zero
  tokens.

An API-key provider may use `openai-chat` or `anthropic` only: `openai-codex`
requires a ChatGPT subscription login (`provider_oauth_start`), and
`provider_add` refuses the combination.

### Output caps and `finish_reason`

Output caps are spelled per protocol, and a mis-spelled cap fails silently.
Niffler's default spelling is `max_completion_tokens`; DeepSeek honors only
`max_tokens`, so a cap sent the default way is ignored and the server's own
default (8K/64K/128K, by model) applies — send `max_tokens` for DeepSeek
endpoints. The Anthropic lane always receives the resolved window as
`max_tokens`; the Codex lane is told no cap at all. How a stream ended is
reported in `finish_reason`: `length` means the output cap cut the reply short
(`llm` logs a truncation warning), `tool_calls` means the model stopped to call
tools, and Anthropic's `max_tokens` stop maps onto `length` (its `tool_use` stop
maps onto `tool_calls`); Codex's `max_output_tokens` finish and its
`response.incomplete` event map onto `length` as well, while an unrecognized
reason passes through unchanged for the log. Two OpenAI-compatible error
finishes, `aborted` and `insufficient_system_resource`, arrive with HTTP 200 and
are surfaced as a retryable stream error, not as a reply. An adapter that never
reports `finish_reason` loses both signals — no truncation warning, and an empty
completion cut at the cap retried as an ordinary empty reply instead of ending
the turn with `the provider cut the reply at the output cap before any
content`; the `llm-openai` example returns none.

When `length` accompanies tool calls, core dispatches none of the batch. It
records a failure for every call and gives the model one chance to reissue
the calls in smaller batches. A second truncated batch ends the turn with an
error.

### Subscription OAuth (ChatGPT Plus/Pro, Claude Pro/Max)

The `provider` component implements the same PKCE login flows Pi and opencode
use (fixed localhost callback ports, manual redirect/code fallback, and the
OpenAI device-code flow for headless machines). A started flow expires after
15 minutes; `provider_oauth_start` returns its `expiresAt` (epoch ms), so an
abandoned login can never be completed later:

1. `provider_oauth_start` returns the authorization URL; interactive clients
   open it in the system browser. OpenAI alternatively offers `device` login
   (a short code entered at `auth.openai.com/codex/device`).
2. `provider_oauth_complete` polls until authorization completes, then
   exchanges the code and stores the provider — `authType: "oauth"` with the
   access token, refresh token, expiry and (for ChatGPT) the account id
   extracted from the JWT.
3. Every credential read (`provider_active`, `provider_get`, status
   resolution) refreshes the token transparently when it is within 5 minutes
   of expiry and persists the rotated credential. The `llm` component never
   sees a refresh token.

Environment knobs: `NIF_OAUTH_CALLBACK_HOST` (default `127.0.0.1`) moves the
local callback listener (ports stay fixed at 1455/53692 like the reference
clients). Exports contain live refresh tokens — treat `provider_export`
output as a secret.

The fallback backend presents itself as nickname `default` (`source:
environment`), with `NIF_OPENAI_BASE_URL` defaulting to
`https://api.openai.com/v1` and `NIF_OPENAI_MODEL` to `deepseek-chat`;
`provider_use_environment` clears the active marker, it does not delete stored
providers.

Interactive clients expose the same moves as slash commands: `/provider
<nickname>` (alias `/providers`) switches the global backend, `/provider
environment` (alias `/provider env`) comes back here, and `/provider strip
[off]` toggles vendor-prefix stripping on the active provider; the UI's provider
manager wraps the same tools (`provider_add`/`provider_update`/`provider_remove`
and the OAuth start/complete/cancel flow) behind the approval prompt.

- `provider_add`/`provider_update`/`provider_import`/`provider_export` carry
  `x-harness.approval: "always"` — they move credentials or mutate connection
  settings. Interactive clients call the hidden update/status tools directly
  after an explicit user action and must never render/log credential payloads.
- `llm` resolves its default backend from the active stored provider on
  every chat call, so `provider_switch` takes effect immediately. When the
  `provider` component is absent or nothing is active, `llm` falls back to
  `NIF_OPENAI_*` and the `NIF_LLM_PROVIDERS` table as before. An explicit
  `provider` arg to `chat` or `llm_resolve` resolves a stored nickname first,
  then `NIF_LLM_PROVIDERS`, so a session can pin a non-active stored provider
  across its turn without switching the global default.
- A stored provider's explicit `context` (tokens) wins over the models
  catalog; its `catalog` id names the models.dev provider for the context
  lookup, and `plugin` is informational metadata naming the component that owns
  this provider's extra tools — `provider` neither starts nor validates it, so
  the named component must be spawned separately and can only react on
  `ev.provider.switch`. On every switch the component publishes
  `ev.provider.switch {nickname, previous, source, at}` so such plugins can
  enable or hide their tools. Every registry mutation also publishes the
  secret-free `ev.provider.changed {op, nickname, active, source, at}` — `op` is
  one of `add`, `update`, `switch`, `remove`, `import`, `login` or `refresh` —
  for interactive clients to invalidate their provider/model views.
- The `active` marker is a plain store doc (`{nickname, updatedAt}`) — written
  with `expectRev` 0 — and a dangling or empty marker is deleted automatically
  on the next read, so `provider_remove`/`provider_use_environment` need no
  manual repair; `store` tools remain there for manual surgery if you want it.
- A switch changes the harness-global default, not a pinned conversation:
  provider and model are pinned together in the conversation header (see the
  `session` call above), so a pinned conversation keeps resolving under its
  own provider and a switch can never send its model to a provider that does
  not serve it. A conversation without a pin follows the global default. When
  a pinned pair nevertheless has no catalog match, resolution falls back to
  the conservative default window and the status frame carries a `warning`
  naming the pair and the window it got instead — the drift that once let a
  healthy transcript measure 262% of a 128k fallback and trim itself.

### Pinned providers never reroute

A conversation's `provider` pin is resolved once per turn (`llm_resolve`) and
then travels with every chat call of that turn, so the model id and the backend
it belongs to cannot drift apart. Two rules make that hold when resolution
itself fails:

- A **named** provider is only ever answered by that name — its store record,
  then the environment table's entry of the same name (`default` from
  `NIF_OPENAI_*`, or a `NIF_LLM_PROVIDERS` entry). If neither can answer, `llm`
  says which one failed: *the provider registry did not answer* (a bus/registry
  failure, worth a retry) versus *unknown provider “x”* with the configured
  nicknames listed (a wrong pin, worth fixing). The registry lookup retries
  once before giving up, so a store busy writing a transcript does not fail a
  turn. An **empty** pin is not a name: the active provider, then
  `NIF_OPENAI_*`, serves it as before — which keeps `--minimal` boots (no
  `provider` component) working.
- Core **refuses** a pinned turn it cannot resolve instead of running it
  without a provider: the turn ends with `cannot resolve this conversation's
  pinned provider “x” … refusing the turn rather than running it against a
  different provider`. Before this rule the failure was swallowed, the chat call
  went out with the conversation's model and no provider, so `llm` fell back to
  the harness-global active provider — one UI's provider switch, or a momentary
  registry blip, then moved every ongoing conversation onto another backend,
  where the model id it still carried was refused on every turn. Clearing the
  pin (`session {provider: "", model: ""}`) or repairing the provider record is
  the way out; `provider_list` shows what this harness actually has, and the
  TUI already clears an unresolvable pin when it loads a conversation.

## Hooks

The `hooks` component (off by default — an autostart flag, not a build one:
`make build` compiles the binary like every component, so enabling it is
`NIF_HOOKS_*` plus `spawn {name: "hooks", binary: "<root>/var/bin/hooks"}`)
runs operator shell commands when selected bus events fire — the observe half of CodeWhale's hooks
(docs/research/CODEWHALE.md); the steering half is the `preToolUse` policy file described under [Steering: pre-tool policy](#steering-pre-tool-policy-nif_hooks_policy). An observe hook is a plain process: the event **payload** is piped to the command's
stdin as pretty JSON — the envelope is stripped, and a message that is not
an envelope passes through as raw bytes, so the hook reads the payload's
fields at the top level (`jq -r .msg`, never `jq -r .payload.msg`) —
written to a temp file (`getTempDir()/niffler-hook-<pid>-<n>.json`, default
permissions: treat it like a capture directory) and `cat` into the hook,
never interpolated into the command line — failures and timeouts (default
10s, max 60s) are logged and never fatal, and a payload is capped at 256 KB
with a truncation marker appended. The observer half never steers:
approval decisions live in core's dispatch gate, and the `preToolUse` policy
is a separate surface (below). It registers no model-facing tools — the
interface is the environment and the bus, plus the hidden `hooks_preflight`
oracle core's gate asks when a policy is configured — and with no matching
`NIF_HOOKS_<SUBJECT>` set it logs `watching nothing, staying up` and keeps
running.

Configuration is env-based, read at boot (a `.env` change applies to the
respawned component; a variable exported in core's shell needs a harness
restart):

```bash
NIF_HOOKS_EVENTS="ev.session.*.turn,ev.log.error"   # subjects to watch
NIF_HOOKS_EV_SESSION_TURN='notify-send Niffler "turn finished"'
NIF_HOOKS_EV_LOG_ERROR='jq -r .payload.msg | mail -s Niffler you@example.com'
NIF_HOOKS_TIMEOUT_MS=10000
```

Wildcards follow NATS: `*` matches exactly one subject token and a trailing
`>` matches the rest, so `ev.session.*.turn` fires for every conversation's
finished turn and `ev.log.>` for every log event (the session id rides the
subject and the payload). Overlapping specs are safe: a message that
satisfies two of them still runs the first matching command **once** — the
component dedupes per delivered message (a 256-entry ring keyed by envelope
id and command), so the list need not be disjoint.

Subject → env name: dots and wildcards become `_`, uppercased, with `*.`
and `>.` collapsing so the canonical names survive
(`ev.session.*.turn` → `NIF_HOOKS_EV_SESSION_TURN`); a wildcard that ends
the spec contributes its own underscore, so `ev.log.>` and `ev.log.*` are
both `NIF_HOOKS_EV_LOG__`. Worked examples —
desktop notification, sound alert, email, webhook, error tail — live in
`components/hooks/README.md`. The events worth
watching are `ev.session.<id>.turn` (turn boundaries), `ev.session.<id>.done`
(carries `reply`), `ev.session.<id>.status` (per LLM round),
`ev.session.<id>.context` (warn/trim/reset) and `ev.log.<component>`; their
payload fields are listed under [The bus in one screen](#the-bus-in-one-screen). Matching is first-match-wins over the
comma-separated list, and a subject whose `NIF_HOOKS_<SUBJECT>` is unset at
boot is ignored — the component logs `watching …` only for the hooks it will
run.

A **failing** hook's combined output is echoed to the component's stderr
and lands in `var/logs/hooks.log` (the supervisor redirects child output
there); a hook that exits 0 has its output discarded. Neither path writes
into logfile's JSONL, which persists bus traffic only.

`make test-hooks` (`tests/t_hooks.nim`) is the smoke test: it boots the
component with `NIF_HOOKS_EV_SESSION_TURN`, publishes an
`ev.session.<id>.turn` and checks that the decoded payload reached the hook's
stdin.

### Steering: pre-tool policy (`NIF_HOOKS_POLICY`)

The observer is half the component. The other half is a **policy file** whose
`preToolUse` hooks can `deny`, `ask` or `allow` a tool call *before* it runs.
Point `NIF_HOOKS_POLICY` at a JSON file and core's dispatch gate asks the
hooks component once per dispatch, before the ordinary approval gate:

```json
{
  "hooks": [
    {"id": "no-rm-rf", "event": "preToolUse",
     "match": {"tool": "bash", "command": "*rm -rf*"},
     "action": "deny", "reason": "rm -rf is not allowed in this workspace"},
    {"id": "ask-vendor-writes", "event": "preToolUse",
     "match": {"tool": "edit", "paths": ["vendor/*"]},
     "action": "ask", "reason": "editing vendored code needs a human"},
    {"id": "format-on-write", "event": "preToolUse",
     "match": {"tool": "write", "paths": ["*.nim"]},
     "command": "scripts/policy-format-check", "timeoutMs": 2000,
     "strict": false}
  ]
}
```

**What a hook can and cannot do**

- `deny` stops the call before it reaches the component (no approval prompt is
  shown) and the model sees `[E_HOOK_DENIED]` with the hook's reason — marked
  as a *policy* denial, so it is distinguishable from a human declining.
- `ask` goes through the **existing** approval transport: a directed request
  to the interactive client driving the turn, the broadcast fallback, the
  normal timeout, and deny-when-no-human-is-reachable. The hook's `reason`
  rides the request so the human sees why the gate fired.
- `allow` is the ordinary path. It is **not** a grant: a tool whose schema
  declares `x-harness.approval: "always"` still asks, and
  `NIF_AUTO_APPROVE=1` skips the prompt but never a hook `deny`.
- The fold across hooks is `deny > ask > allow` and order-independent. Hooks
  run before the human gate because they are cheap and deterministic: a veto
  never reaches a human.

**Fail-open by default, fail-closed when you say so.** A `strict: true` hook
that times out, exits non-zero, or prints something that is not
`{"verdict":"deny|ask|allow"}` **denies** with a reason. The same hook
without `strict` warns and allows (the warning is on the audit event, not in
the prompt). The whole preflight runs inside a bounded budget —
`NIF_HOOKS_GATE_TIMEOUT_MS` (default 2000, clamped 200..10000) — so a hanging
hook cannot extend a turn beyond it.

### Pre-approval advisories (`x-harness.advisory`)

The advisory content read (skills/MCP, see "Advisory content inspection"
above) is most useful at the moment a human decides, which is the approval
prompt — a warning shown only in the transcript arrives after the verdict it
was meant to inform. A gated tool therefore names a hidden advisory tool on
its own component (`x-harness.advisory: "skill_advisories"` /
`"mcp_advisories"`); when core is about to put that call to a human it asks
the tool (once, bounded by `NIF_ADVISORY_TIMEOUT_MS`, default 3000) and rides
the reply's findings on the approval request as `advisories: [{kind, detail,
line}]`. The prompt then shows them **before** the arguments — niffler-tui's
modal renders a capped `! advisory: <kind> — <detail>` block (5 rows, with the
overflow named) styled in the theme's warning accent, and the tty prompt
prints the same lines. The hook `ask` reason rides the same mechanism as
`hookReason`, so a human sees both. A hook `ask` (a hook verdict that routes
the call into that same approval transport) is itself the human prompt for
the call, so it carries the advisory findings too alongside `hookReason` —
a policy-gated install shows the same findings as an ordinary approval.

Three properties, stated rather than implied: the read is **best-effort**
(absent tool, unreachable component, timeout or malformed reply is silence,
never a refusal); it is **skipped** when the call will not reach a human
(auto-approved conversation, task policy, `NIF_AUTO_APPROVE`), so it costs
nothing on the unattended path; and it is **context only** — it can never
grant or refuse, the verdict is still the human's. For `skill_install` the
findings are computed from a throwaway clone of the repo about to be
installed; for `mcp_add`/`mcp_edit` only the package lookup can exist before
the probe (the probed descriptions are reported on the result, where the
server has answered).

**Matching.** `tool` and `command` are globs (`*`, `?`); `paths` matches any
declared write path; `args` matches named string argument fields; `effect`
narrows to `read`/`write`. A hook that does not match is not executed at all
— a policy file must never spawn a shell for every tool call the harness
makes.

Every dispatch path asks the gate: the ordinary serial call, a parallel wave
(one preflight per item before the wave fires), a core tool (`spawn`, `kill`,
`conversation_delete`, …) and a client `invoke`. So a denied wave item's
target never receives it while its sibling and the serial call after it still
run, and a policy can deny the very core calls that would remove it. The one
exemption is `catalog`, for the bootstrap reason below.

Two honest limits. First, a hook command must **not call back into the
harness** (a `niffler-cli` invocation, say): that dispatch is a new call, so
the gate runs the same policy again and the hooks nest until the gate budget
expires. Hooks are the operator's own shell code, so the fix is to keep them
local (check a path, grep a file, ask a local service). Second, a policy is a
property of a *running* component, like every optional capability: if the
`hooks` component is killed, the policy is gone and dispatch returns to
today's behavior, exactly as a missing `memory` component costs recall. That
is not a hole the model can use — `spawn`, `kill`, `remove` and
`conversation_delete` go through this same gate and already need a human, so a
policy can deny the very calls that would remove it (the test suite pins
that). An operator with a shell can always edit the file; the gate protects
against the agent's choices, not the operator's.

Core's own `catalog` tool is exempt from the gate. It is read-only
introspection, and it is also how a session runner bootstraps its tool
catalog — gating it would turn a policy failure into "every tool is
unavailable", which is a brick, not a refusal. The tools the catalog leads to
remain gated.

**Nothing configured costs nothing.** With `NIF_HOOKS_POLICY` unset the
`hooks_preflight` tool is not even registered, so the dispatch gate finds
nothing in the catalog and returns without a bus call.

Every evaluated hook emits an append-only `ev.hook.execution` event
`{hookId, event, tool, component, sessionId, turnId, callId, matched,
verdict, reason, ok, ranProcess, strict, durationMs, ts}`, so a UI or
observer can render what a hook did and why. It is history, never the frozen
prefix.

`make test-hookpolicy-unit` (`tests/t_hookpolicy_unit.nim`) pins the pure
policy contract — matching, parsing, the fold, static outcomes. `make
test-hooks-veto` (`tests/t_hooks_veto.nim`) is the end-to-end suite: deny,
the approval-transport ask, allow-still-prompts, `NIF_AUTO_APPROVE`, strict
fail-closed vs non-strict fail-open, the fold, and the frozen prefix
unchanged by a denial.

## Fetch

The `fetch` component is the web access tool (a port of the old niffler
`fetch` tool). One on-demand tool — the model reaches it through `discover`
+ `invoke`; it is never part of a conversation's frozen direct set:

| Tool | What it does |
|---|---|
| `fetch {url, method?, headers?, body?, timeout?, maxSize?, convertToText?}` | GET/POST/PUT/DELETE/HEAD/OPTIONS/PATCH an http(s) URL; HTML → clean text via Trafilatura or a pure-Nim fallback; follows redirects; enforces caps (`timeout` default 30 s, max 120 s) |

- `convertToText` (default true) extracts readable text from HTML — JSON
  payloads are always returned verbatim. Conversion runs only for a
  `text/html` response (XHTML is advertised in `Accept` but comes back raw);
  a call that never converts reports `extractionMethod: "none"`.
- Extraction is a ladder: `trafilatura` (given the already-downloaded HTML in
  a temp dir under `$NIF_FETCH_DIR`, bounded to 30 seconds) → the built-in
  `htmlparser` walk → the raw body (`extractionMethod: "raw-fallback"`). A
  missing executable, a non-zero exit, a timeout or empty output falls back
  silently. Set `NIF_TRAFILATURA` to an executable path/name to override
  detection, or to `off`/`0`/`false`/`none` to disable it.
- Responses are capped at `maxSize` (default 10 MiB, min 1024 bytes, max
  50 MiB), and `timeout` bounds the **whole transfer** (curl `--max-time` and
  the same value for `--connect-timeout`), not each individual read; content
  over 200 KB after processing is written to a unique
  `fetch_<rand>.txt` under `$NIF_FETCH_DIR` (default `$NIF_ROOT/var/fetch`)
  and the tool result becomes `Content saved to file (over 200000 bytes after
  processing): <path>`, so the agent reads large pages with its own file
  tools instead of blowing the conversation. Nothing prunes those files — the
  directory grows until an operator clears it, and it also hosts
  trafilatura's temporary work dirs.
- Errors (non-2xx, timeouts, oversized responses, invalid URLs/methods)
  come back as `ok: false` with the status and a body snippet: an HTTP error
  carries `extra.status` and at most the first 500 bytes of the stripped
  body, and a response over `maxSize` is such an error, never a spill.
  Success results carry `finalUrl` (after redirects), `status`,
  `contentType`, `contentLength`, `convertedToText`, `extractionMethod`,
  `savedToFile` and `filePath`.
- Requests are validated before they are sent and every redirect hop is
  re-validated: http(s) only, at most 2048 URL characters, no URL
  credentials, and every resolved address checked — loopback, private,
  link-local, CGNAT, multicast, `localhost`/`.local`/`.internal`, and an
  empty or failing DNS answer are all refused (fail closed: `"hostname
  resolves to a private address: <host>"`, `"cannot validate hostname <host>:
  <msg>"`). `NIF_FETCH_ALLOW_PRIVATE` (`1`, or `true`/`yes`) bypasses the
  check for trusted local services.
- The connection goes to **the address that was just checked**: the hop is
  resolved once, vetted, then pinned with `curl --resolve`, so a DNS answer
  that changes between the check and the connect (rebinding) cannot reach a
  different peer. The original hostname still rides in `Host`, TLS SNI and
  certificate verification. `curl` is therefore a runtime dependency (it is
  part of `make setup`); without it the tool fails with an actionable error
  instead of silently skipping the guard. A URL fragment (`#anchor`) is
  dropped — it is client-side only and never sent on the wire.
- Redirects: at most 5 hops, each re-validated; 301/302/303 become GET with
  the body and Content-Length/Content-Type/Transfer-Encoding dropped, 307/308
  keep method and body; a missing `Location` or a non-http(s) target is an
  error. Caller `headers` override the defaults (`niffler-fetch/0.1` UA, an
  HTML-ish `Accept`, `Accept-Language`).
- No approval gate (like `plugin_search`), but the tool declares no
  `x-harness.effect`, so the fabric batch host schedules `fetch` as a write
  and runs it exclusively.

## Language servers (`lsp`)

Status: **implemented** (Nim component; deterministic fixture tests; the
niffler-tui client adds a `/lsp` registry picker).

One generic seam over any stdio language server. The component knows no
languages: which server handles which file extension is **data** — a registry
with sane defaults built in. Adding a language is a config entry, never code
(AGENTS.md invariant: language-agnostic core). The `repomap` component is the
current exception: a map language needs its grammar vendored under
`components/repomap/csrc/`, a `{.compile.}` entry in `ts.nim`, a
`queries/<lang>-tags.scm` and its extensions in `tags.nim` — that tier list is
the seam's present limit, not a policy.

### The tools

| Tool | What it does |
|---|---|
| `lsp {operation, path, query?, line?, character?, workspaceRoot?}` | One query against the file's language server: `diagnostics` (compiler/lint errors without a test run), `documentSymbol` (file outline: every symbol with kind, name and one-based position — no line/character needed), `workspaceSymbol` (repo-wide symbol search — a fuzzy `query` string; the server builds its index after warmup, so the first call may need a retry), `goToDefinition`, `findReferences`, `goToImplementation`, `hover` — or `warmup`: with a directory as `path` (or `workspaceRoot`), census its languages and pre-start their servers |
| `lsp_servers {}` | List configured servers (read-only, approval-free) with provenance: `builtin` default or `user` registry entry |
| `lsp_registry {action: add\|remove, name, command, extensions?, initializationOptions?, requires?, cheap?}` | Mutate the user registry (approval-gated write). `add` takes `{name (lowercase letters/digits/hyphens), command, extensions: {".ext": "languageId"}}`, overrides a built-in of the same name, and refuses an extension already mapped to another server with `E_LSP_CONFLICT` (remove that mapping first); `remove` deletes user entries only |

The model sends one-based line/character (UTF-16, matching LSP's code-unit
convention); `findReferences` always includes the declaration; results are
capped (100 locations / ~16 000 characters) with truncation metadata;
structured
`[E_LSP_*]` errors (`E_LSP_UNCONFIGURED`, `E_LSP_UNAVAILABLE`, `E_LSP_UNSUPPORTED`, `E_LSP_TIMEOUT`,
`E_LSP_SCOPE`, `E_LSP_PROTOCOL`, `E_LSP_REGISTRY`, `E_LSP_CONFLICT`,
`E_NOT_FOUND`, `E_NOT_TEXT`, `E_BAD_SHAPE`) let callers route on codes, not
prose —
timeout and protocol errors append the server's last stderr line, which
names the actual failure (missing binary, crash, indexing).

**Scope is a bound, not an equality.** A file inside the conversation
workspace is indexed under the workspace root (its warm servers are reused); a
file *outside* it — a sibling checkout, a git worktree, any other directory an
agent is working in — is indexed under its own marker-derived root, and the
reply carries `workspaceRoot` naming it, because the relative paths in an
answer would otherwise be ambiguous. `E_LSP_SCOPE` remains only for the two
cases that would hand a server an unbounded tree: a `..` component in the path,
and a file whose marker walk reaches the filesystem root or `$HOME` (the
message asks for an explicit `workspaceRoot`). Refusing an out-of-workspace
file outright was tried and was actively harmful: the edit tool's diagnostics
push swallowed the refusal as "no server configured", so an agent working in
another checkout got no diagnostics and no signal that it had none.

**The edit tool's automatic push is never silent for a known language.**
After every successful edit it queues diagnostics asynchronously — the check
runs in the lsp component's idle seam and the verdict is delivered on the
conversation's `.diag` lane — and the edit result names that lane, so
"checked and clean" can never look like "nothing happened" in the UI.
Clean verdicts are display/storage-only (`diagnostic` records), not LLM
messages; failures and actionable diagnostics still append to model history.
Late clean checks deliver while the runner is idle without waking the model.
The background job has a 20 s budget; an `E_LSP_TIMEOUT` on a post-edit push
means that budget expired, not that the harness is wedged (a direct
`lsp {operation: "diagnostics"}` query has a 60 s budget and answers the same
file normally). When the check
cannot be queued (a file outside the conversation workspace, or a failure to
reach the lsp component) the edit result says so instead, with the reason.
Silence is reserved for files whose extension no registry entry claims: a
`.md` file is nobody's language-server business.

All three tools are **on-demand** (`discover`/`invoke` — see [Progressive tool
discovery](#progressive-tool-discovery)), keeping the frozen
toolset small; the tool description is the model's when-to-use guide. The
`lsp` tool is read-only and approval-free; `lsp_registry` writes the registry
file and is approval-gated.

### Model usage

Typical turns:

- Before editing unfamiliar code: `goToDefinition`/`hover` on the symbol
  instead of guessing from grep matches.
- After an edit to a compiled language: `diagnostics` on the touched file —
  the compiler's verdict in one call instead of a full test round.
- When a textual match is ambiguous: `findReferences` resolves the symbol
  semantically.

Queries open the document transiently (`didOpen` with the current bytes →
request → `didClose`), so every query sees the file as it is on disk right
now — including the agent's own just-written edits — and the opened bytes are
echoed as a `didSave` as well, because the nimsuggest-based Nim servers
publish diagnostics only on save (a no-op for open-push servers such as
pyright, clangd and bash-language-server). One server process is
kept per (server, workspace) and reused across queries; a timeout or protocol
error tears that instance down so the next query starts fresh, and at most
eight live instances are kept (LRU-evicted). Each query runs on a 60 s budget
and the `initialize` handshake gets 30 s, inside the tool's 90 s envelope;
diagnostics wait 1.5 s after the first push before settling. A relative `path`
resolves against the conversation workspace; without an explicit
`workspaceRoot` the server root is derived from the file's nearest module
marker for its language (`go.mod`/`go.work`, `Cargo.toml`,
`tsconfig.json`/`package.json`, `pyproject.toml`, `*.nimble`/`config.nims`,
`compile_commands.json`/`CMakeLists.txt`), then `.git`, then the workspace —
the walk never climbs above the workspace, and markers are built in per
extension, so a language added purely as a registry entry keeps the
`.git`/workspace fallback. Only a `..` component or a marker walk that would
reach the filesystem root or `$HOME` is refused (`E_LSP_SCOPE`, asking for an
explicit `workspaceRoot`).

Core fires a **warmup** automatically when a conversation workspace is
announced (`ev.workspace.opened`): the component runs a bounded extension
census (stops at 5 000 files or a 2 s budget; hidden files and junk
directories such as `node_modules`, `vendor`, `dist`, `build` and `target`
are skipped) and pre-starts servers for the most prevalent languages, so the
first real query does not pay server startup. It then publishes
`ev.lsp.warm {workspace, warmed, skipped}` so a UI can show which servers came
up and which were skipped. The `warmup` operation re-runs the same path explicitly.

Unconfigured languages degrade, never break: an extension with no server
returns `E_LSP_UNCONFIGURED` (a configured server that is missing or broken
returns `E_LSP_UNAVAILABLE`), both with the fix in the message — "add one with
the lsp_registry tool (or edit <registry path>)". The model falls back to
grep/read on its own. The edit tool tells the two apart by code: an
unclaimed file type stays silent, anything the registry knows gets a line.

### Registry: adding a language

Three routes, all writing the same file:

1. **TUI picker** — `/lsp` in niffler-tui: browse configured servers, `a` to
   add (name, command, extensions — e.g. `elixir-ls`, `elixir-ls`, `.ex,
   .exs`), ctrl+s to save (human approval prompt, since it writes config);
   `e` edits (a built-in opens as an override), `d` removes user entries.
2. **Ask the agent** — "register elixir-ls for Elixir files" → the model calls
   `lsp_registry add` itself (same approval gate).
3. **Edit the file directly** — `$XDG_CONFIG_HOME/niffler-lsp/servers.json`:

```json
{
  "elixir-ls": {
    "command": ["elixir-ls"],
    "extensions": {".ex": "elixir", ".exs": "elixir"}
  }
}
```

Every entry: `command` (argv array, or a plain string split on whitespace)
plus an `extensions` map (leading-dot extension → LSP language id).
Optional `initializationOptions` passes through to the server's `initialize`.
Two more optional keys carry what used to be code: `requires` (runtime
binaries that must resolve, e.g. `["java"]` for jdtls — a server whose
runtime is missing reports itself instead of spawning and dying) and
`cheap` (a server that indexes nothing and therefore does not consume a heavy
warmup slot; bash-language-server is the built-in example).
Built-in defaults — gopls, nimtortoise, typescript-language-server, pyright,
rust-analyzer, clangd, bash-language-server, jdtls, intelephense, solargraph,
csharp-ls — work whenever the binary is on `PATH` or in a fallback dir
(`~/go/bin`, `~/.nimble/bin`, `~/.local/bin`, `~/.dotnet/tools`, `~/bin`);
`make install-lsp` installs them idempotently (Go, Nim and TS are mandatory —
Niffler is built from those — the rest are y/n prompts, `make install-lsp
ALL=1` (`--all`) for unattended installs, and a non-TTY run skips the optional
languages; nothing is installed with `sudo` — only under `$HOME` — and a
missing runtime (JDK, .NET SDK, rustup) is reported with the exact command
instead of being auto-installed; the same script installs the user-local JDK
below. A failure is non-fatal per language: the lsp tool just skips it with
`E_LSP_UNAVAILABLE`; a failure is non-fatal per language: the lsp tool just
skips it with `E_LSP_UNAVAILABLE`; `NIF_LSP_BIN` overrides the install
directory, default `~/.local/bin`, which is also a default fallback bin
dir). Java is the one language whose *runtime*
is installed too: a user-local JDK 21 under `~/.local/share/niffler-lsp/jdk`
(sudo-free, like the server downloads) when no JDK 17+ is on `PATH` — a jdtls
wrapper without a JRE used to report "ok" and then die mid-query.
Override one by adding an entry with the same name. The registry is
re-read on every call, so edits take effect immediately; a malformed file or
entry is skipped with a warning on stderr (visible in `var/logs/lsp.log`)
instead of failing the query.

Set `NIF_LSP_REGISTRY` to an absolute path to relocate the user registry
(tests, multi-harness setups).

**Warmup budgets.** Core publishes `ev.workspace.opened` at conversation
bootstrap; the component censuses the workspace (bounded walk) and pre-starts
servers so the first real query does not pay a cold start. Heavy servers —
the ones that index the whole workspace (gopls, rust-analyzer, jdtls,
clangd, pyright, intelephense, solargraph) — are capped at
`NIF_LSP_WARM_MAX` (default 2) picks; *cheap* servers, which index nothing,
get their own budget (`NIF_LSP_WARM_CHEAP`, default 1, and only from 2+
matching files) and never displace a heavy pick — on a repo full of `.sh`
files bash-language-server otherwise took one of the two slots from the
language the task was actually written in. `NIF_LSP_WARM_TOTAL` (default 4)
ceilings the processes pre-started per workspace. A pick whose `requires`
runtime is missing is reported in `skipped` ("jdtls (needs 'java')") rather
than started.

## Repository inspection (`git`)

Status: **implemented** (Nim component; `tests/t_git.nim`).

The inspection half of a git workflow as first-class tools, plus a small,
explicit mutation surface for the worktree flow (`git_worktree`, `git_commit`,
`git_merge`; see "Worktrees"). Everything else that writes
(add/checkout/push/restore) stays in `bash`, which is approval-gated.
Every subcommand runs as a fixed argv (`--no-optional-locks -c color.ui=false
-c core.quotepath=false --no-pager`), never through a shell, scoped with
`-C <repo>` — flags, refs and paths travel byte-for-byte.

| Tool | What it does |
|---|---|
| `git_status {repo?, path?}` | current branch plus one porcelain line per changed file; untracked files appear here, never in `git_diff` |
| `git_diff {repo?, path?, unified?=3, stat?=false}` | everything changed since HEAD, staged **and** unstaged (`unified` clamped 0..50; `stat: true` is a one-line-per-file summary) |
| `git_log {repo?, path?, max_count?=20, author?}` | recent history, one line per commit (`max_count` clamped 1..200; `author` is a substring) |
| `git_show {repo?, rev, path?}` | one commit in full: metadata, message, complete diff (`rev` required) |
| `git_blame {repo?, path, start_line?=1, max_lines?=200}` | line-by-line attribution; uncommitted lines read `Not Committed Yet` |
| `review_receipt {op?="write", findings?, model?}` | the local review receipt write/check pair (below) |

All six are **on-demand** (`discover`/`invoke`), and the five read tools carry
`parallel: true` and a 45 s envelope. An empty or relative `repo` resolves
against the conversation workspace when core injects the call (session turns);
a direct bus call resolves it against the component's cwd, the harness root.
`path` is never rewritten — it travels as `-- <path>` and resolves against
`repo`.

**Failure and refusal semantics.** Argument refusals never start git: they
come back as exit 2 with an `(exit 2 — refused)` prefix (non-existent or `..`
`repo`; absolute or `..` `path`; option-looking, whitespace-bearing or
oversized `rev`; a `-`-prefixed or oversized `author`). Real runs return git's
exit code with git's own output; `124` is prefixed `[timed out]` and `128` with
"not a git repository" is prefixed `[no git repository at the target
directory]`. Empty results get friendly markers (`[no changes since HEAD]`,
`[no commits matched]`); everything else is raw git stderr, so a **detached
HEAD** is just git's `## HEAD (no branch)` and a broken index is git's fatal
text with exit 128 — neither is special-cased. Output is bounded twice: 40 000
bytes kept head+tail (with a `truncated N of M bytes` marker) and a per-tool
line cap — `git_status` 200 lines, `git_diff` 10 000 (500 with `stat`),
`git_show` 10 000, `git_log` and `git_blame` at their count plus one — each
with a "narrow the scope" hint.

**Review receipts.** `review_receipt` is a write-side tool with no approval
gate because: it only ever writes a file under
`var/review-receipts/`. `op: "write"` records a SHA-256 fingerprint of the
working-tree diff (plus optional `findings` and `model`) as
`rr-<unix>-<fp8>.json` (`schema_id: "niffler.review-receipt/v1"`, `id`,
`created_at`, `diff_fingerprint`, `note`); `op: "check"` compares the current
diff with the newest receipt — exit 0 plus the receipt id when they match,
exit 1 with `receipt_fingerprint` and `current_fingerprint` when the diff
moved, and exit 1 with a `detail` when there are no receipts, none parse, or
the diff is empty. It never calls a model.

**The git binary.** `git` must resolve on `PATH`, and a `PATH` hit that is the
component's own `var/bin/git` is skipped (that would recurse); unresolved git
returns exit 127 with an install hint.


## Worktrees

Status: **implemented** (WORKTREES.md slices 0–7; `tests/t_git.nim`,
`tests/t_roots.nim`, `tests/t_locks.nim`, tests in the client repo).

A git worktree is a second checkout of one repository. Niffler treats it as a
first-class place to work: it can create one, move or fork a conversation into
it, fence writes to it, merge its branch back, and retire it — all without
dropping to `bash` and without a `/roots` grant.

**The layout is always a sibling**: `<repo>.wt/<name>`, never inside the
repository. Two reasons, both measured: an in-repo tree sits inside the primary's
own opaque `bash` claim (so every primary `bash` would serialize against every
worktree write), and it dirties `git status` unless an ignore rule is added — a
sibling needs neither. The layout is not configurable.

The mutation verbs register when the declared setting `git.mutations` (or
`NIF_GIT_MUTATIONS`) is on; it defaults to on, and turning it off leaves only
the read tools:

| Tool | Approval | What it does |
|---|---|---|
| `git_worktree_list {repo?, status?}` | none (read) | every worktree: path, branch, HEAD, lock (and reason), prunable, whether it is the tree you are calling from, and — from the ownership ledger — which conversation created it. `status: true` adds each tree's `clean`/`changed`/`untracked` and its `ahead`/`behind` against the primary's current branch (named once as `compare`, with `comparedAgainst` explaining an empty compare), at two extra git calls per tree |
| `git_worktree {op, repo?, name?, path?, branch?, base?, force?, delete_branch?}` | always | `add` cuts `<repo>.wt/<name>` from `base` (default: the primary's current branch), locks it and records the owner; `remove` retires a tree; `prune` clears records for trees deleted by hand |
| `git_merge_preview {repo?, into?, from_ref?}` | none (read) | what merging would do, computed by `git merge-tree` without touching a working tree: clean (with `ahead`/`behind` and a stat), or the conflicting paths |
| `git_merge {op, repo, into?, from_ref?, strategy?, allow_dirty?}` | always | `start` merges into the checked-out branch; `abort` unwinds a conflicted merge |
| `git_commit {repo, message, paths?, all?, amend?}` | always | stage exactly `paths` and commit; with neither `paths` nor `all` it stages tracked modifications only (`git add -u`), so an unrelated untracked file is never swept in |

`repo` is **required** on every mutation, never defaulted. The write lease is
derived from the *argument values* core sees, so a component-side default would
take the lease over one tree and write another. The refusal names the primary it
thinks you meant, so the next call is unambiguous.

**Two semantics worth knowing:**

- `merge-tree` exits 1 for **both** a real conflict and a ref that does not
  exist, so `git_merge_preview` requires a positive discriminator (the first
  output line must be a tree OID) before it reports a conflict. A bad ref is an
  error naming the ref — never a fabricated conflict list, which would send you
  off to resolve conflicts in a branch that is not there.
- `git_merge {op: "start"}` refuses up front, naming the paths, when the target
  has local changes to a file the merge would touch — instead of quoting git's
  abort after the fact.

### Conversation isolation (`isolation: "worktree"`)

A conversation's *workspace set* is its primary plus the trees that belong to the
same project; the write fence admits the whole set, so by default a conversation
in a worktree can also write the primary. `isolation: "worktree"` narrows the
**claim** set to the conversation's own tree plus any explicit `/roots` grants,
so a write to a discovered tree such as the primary is refused with the existing
`[E_WRITE_OUTSIDE]`. Grants survive isolation because the two kinds of root are
different facts: discovery is automatic, while a grant was a human's deliberate
decision in this conversation (`claimRootsFor` orders the conversation's own
tree first).

- **Human-only.** It is not in the `session` tool's schema, exactly like `roots`,
  so the model cannot widen or narrow its own scope.
- **It refuses when there is nothing to isolate from.** A conversation whose
  workspace is a plain checkout or a submodule is refused, naming the reason,
  rather than reading as protection that provides none.
- **Reads are not narrowed.** There is no read fence; `read`, `grep` and
  `git_diff` against the primary are how you compare branches, and refusing them
  would make the tree a cage.
- **It is a fence, not a mutex.** Two conversations in one tree still proceed on
  different files — `locks` keeps its path striping.
- **Two lifecycle calls get a per-call primary claim.** `git_merge` and
  `git_worktree {op: "remove"}` declare `writes: {"primary": true}`: when the
  call's `repo` resolves to exactly the conversation's linked primary checkout,
  core leases that root for this call only. It changes no root grant, no
  `isolation` state and no bash/edit fence, and approval plus lock contention
  still apply. Other repositories, sibling trees and primary subdirectories are
  still refused (WIRE.md "x-harness schema extensions").
- Persisted in the header, restored on resume, mutable between calls, and
  reported as `isolation` on the session status readback and in
  `session_info.workspace`.
- **A removed worktree clears it.** Isolation confines writes to the
  conversation's own tree; when that tree is deleted (`git_worktree {op: rm}`,
  `/worktree rm`) the policy has no subject left. Core falls the conversation
  back to the harness root and resets `isolation` to `shared` in the same step,
  rather than leaving a fence pointing at a path that is not there (see
  [WIRE.md "Workspace loss and recovery"](WIRE.md#workspace-loss-and-recovery-a-dead-cwd)).

`/workspace` (client) shows `writable`, the derived claim set, so what you are
told is what you have: the fence and the readback are computed by one rule
(`claimRootsFor`), because two independent computations of one policy is how a
report starts lying.

### What the model is told

`session_info` carries a `workspace` block: `root`, `roots`, `linked`, `branch`,
`primaryRoot`, `submodule`, `isolation` and `writable` — or `root`, `missing:
true` and `fallback` when the stored directory is gone. This is reported from
the **stored header**, not the process cwd, because a runner may have been
started without one and `session_info` also inspects other conversations. The
same facts ride private dispatch context (`__workspace`) for components; neither
reaches the frozen system prompt, so a worktree appearing mid-conversation never
costs a prompt-cache rebuild.

A client may also send `checkout: {primaryRoot, branch}` at birth — advisory
only. A value that contradicts git is ignored with a warning: git is the
authority, the client is a shortcut.

### Provenance (`origin`) and merge notices

A conversation seeded from another's history records `sessionmeta.origin =
{session, atSeq, reason, worktree?}`. It is **provenance, not supervision**: it
grants no continuation rights, no approval routing, no depth exemption and no
idle retirement. The one exception is tree retirement — a peer fork may remove
the exact tree its recorded `origin` created for it, verified from the store
rather than from a tool argument; unrelated conversations, sibling trees, dirty
trees and unmerged work are still refused. A *supervised* fork
(`agent_spawn {fork}`) carries both edges — `parent` for supervision and
`origin` for provenance; a **peer** fork (`agent_fork`, a hidden client tool)
carries only `origin`, because nothing is supervising it. New peer forks
receive a normal `conv-…` session id (`agent-…` stays the supervised-subagent
prefix), and existing ids are not renamed.

`session_info` reports `origin` forward and a deduplicated `descendants` list
backward (`{sessionId, supervised, origin?, fork?, branch?, closed?}`), so
"what came of this exploration?" is one call from where it started.

**Branching a conversation (`session_branch`).** The conversation half of turn
recovery: from a source conversation and a completed-turn boundary, create a
NEW root conversation whose history is the balanced prefix up to that turn — a
copy of already-persisted records, no model call, no token spend. The cut is
the fork cut (one implementation, `sdk/niffler/forkcut`): `from` is a 1-based
completed-turn ordinal or a message id that ENDS a completed turn, omitted for
the newest completed turn; a boundary inside the in-flight turn is refused with
`branch-boundary-invalid`, never clamped, and a source with no completed turn
fails closed (`no-completed-turn`). The derived conversation is a first-class
root (listed, resumable, turn-serving, branchable again) and carries
`sessionmeta.origin` (`reason: "branch"`) plus `sessionmeta.branch`
(`{source, uptoId, copied, skipped}`), both reported by `session_info`. It is
born cold — its own frozen prompt and toolset resolve on the first call, and
the source's `<sessionId>:tools` snapshot and compaction checkpoints are not
copied. For example, `cli call session_branch '{"sessionId":"conv-example","from":3,"title":"Retry"}'`
returns a new `sessionId` to open. It stays in the source workspace and does
not change files. Set `model`, `provider`, `thinking` or `toolset` (`profile`)
to choose different settings for the new conversation.

After a successful merge, the merging conversation's origin receives a durable
`worktreemerge` record (source, worktree, branch, commit, files, target branch).
It is delivered on the parent's next turn as a machinery message — the parent is
not interrupted mid-idle — and the runner records the notice in history *before*
acknowledging it, so a crash cannot duplicate or lose it. A notification failure
is reported as a `warning` on the already-successful merge, never as a reason to
replay the mutation.

**Known gap:** the git commit and the notice write are not atomic — a crash
between them leaves a successful merge whose origin is never told. The next
`git_worktree_list` or the transcript still shows the merge.

### Client surface (`niffler-tui`)

`/worktree [add NAME [--fork]|merge|rm PATH|close]`, plus `· isolated` in the
bottom row and the isolation line in `/workspace`.

A bare `/worktree` is the status view, and it answers the question a human opens
it for rather than dumping the tool's JSON: the conversation's workspace (and
whether it is the primary or a linked tree), the primary, the isolation scope,
the origin of a fork, the roots granted on top of the workspace, and one row per
tree with `*` marking this conversation's. Each row carries the dirt and the
divergence the next decision needs — `clean` or `dirty (2 changed, 1 untracked)`,
`3 ahead of main`, `prunable (directory gone — rm or prune)`, the owning
conversation — so `close`/`rm`/`merge` can be chosen without opening another
command. It asks git for `status: true`, which is why the view is a report and
the tool's default listing stays cheap.

`add` creates the tree and then picks an outcome, saying which: **move** when the
conversation is pristine or its workspace was never chosen and the tree is clean;
**fork** when a workspace was already chosen (the exploration stays its own
record, and the new conversation has *read* it); **refuse** when the old tree is
dirty, offering `--fork` to leave those edits where they are. `close` removes the
tree and switches back to the origin. Client-side git work goes through the
session-scoped `invoke` control (`session {invoke: {tool, arguments}}`) rather
than a direct component call, so approvals, write fences and session attribution
behave exactly as they do for the model. It is human-only — not in the model's
session schema, refused in an unattended task session, and hidden tools stay
unreachable through it — and it runs no LLM turn (WIRE.md "Client tool
controls").

## Background processes (`processes`)

Completion recovery: after a component crash, previously running owned jobs
produce `interrupted(component restart)` notices, not successful exits. Their
output remains readable. Acknowledged notices and output expire after seven
days; pending notices are retained. Legacy sweep records without session
ownership cannot produce addressed notifications.

Status: **implemented** (Nim component; `tests/t_processes.nim`).

bash is synchronous by design — servers, watchers and test loops need a
different contract: start once, poll incremental output, kill explicitly.

| Tool | What it does |
|---|---|
| `process_start {command, label?, workdir?}` | Spawn the command detached (own process group, stdin from /dev/null, stdout/stderr appended to spool files under `var/processes/`) and return its id immediately. Approval-gated. A background start through the `bash` tool's `run_in_background` is approved once, on the `bash` call itself — the internal `process_start` goes straight over NATS and never passes core's approval gate, while a direct `process_start` issued through core (the model, or any tool reached via `svc.core.call`) is gated — a bus client that addresses `svc.processes.call` itself (the `cli`, a script) is not gated at all |
| `process_poll {id, waitMs?, filter?, tail?}` | Drain output appended since the last poll — incremental, never re-injects old bytes; `waitMs` blocks until new output or exit (25 s cap); `filter` is a regex over the new lines (the drain cursor still advances past all of them); any non-empty `tail` re-reads the last ~64 KB of raw output. Use it for output, not to discover completion — that is pushed. Read-effect |
| `process_kill {id}` | Terminate the whole process group — SIGTERM, 300 ms grace, then SIGKILL. Approval-gated |
| `process_list {}` | Show the registry — running and recently finished entries with exit codes, plus each entry's owning `session` and whether it will `notifies` that conversation on exit. Read-effect |

Details:

- A start result provides exact controls: first
  `discover {tools: ["process_poll", "process_kill"]}`, then
  `process_poll {id: "<returned id>"}` **when you need its output** —
  completion itself is pushed to the owning session, so a poll is never how
  you wait for it. `filter` drains all new output while showing matches;
  `tail: "1"` re-reads recent raw output without advancing cursors. An empty
  nonwaiting poll of a still-running process gives one waiting hint per
  process. Drain semantics are unchanged.
- **Will it wake me?** A completion is pushed to the owning conversation and,
  when that conversation is idle, admitted as a bounded wake turn. Two
  readbacks say whether that will happen, so a human can decide to walk away:
  `catalog {op: list}` reports `maxWakes` (0 = wakes disabled) and the session
  status readback reports `wake: {max, used}` — the trailing wake turns since
  the human's last message. `niffler-tui` renders both next to its background
  badge (`bg 2 · wake 1/3`, or `completion waits for your next message` once
  the budget is spent) and marks each `/processes` row with its owner. A wake
  is best effort, not a guarantee: the durable notice survives a declined or
  failed wake and is delivered on the next real turn.
- The child writes append-mode to spool files (never a pipe it could
  deadlock on); the component reads from per-stream cursors, so the OS
  absorbs output bursts. A spool beyond the cap (32 MiB,
  `NIF_PROCESSES_SPOOL_CAP`) is truncated to its tail on the next poll — it
  keeps the last 2 MiB, or half the cap when that is smaller, and the
  truncating poll appends `[spool truncated to its tail — the cap was reached]`;
  one poll returns at most `NIF_PROCESSES_POLL_CHUNK` new bytes per stream
  (default 64 KiB).
- Each tool carries its own dispatch budget `x-harness.timeoutMs` —
  `process_start` 20 s, `process_poll` 30 s, `process_kill` 15 s,
  `process_list` 10 s — separate from the `waitMs` cap inside
  `process_poll`.
- Cap: 32 concurrent processes. Finished entries are never evicted: every
  process of this component's lifetime stays in the registry — only
  *running* ones are written to `registry.json` — so `process_list`
  keeps reporting a finished child as `exited(code N)` or
  `killed(signal N)` until the component exits.
- **A finished process tells its conversation.** When you start one through
  the `bash` tool's `run_in_background` flag, bash hands the owning
  conversation to the registry; when that child exits, `processes` records a
  durable completion and pushes it into that conversation (the same lane
  subagent settlement notices use), so the next turn opens with
  `[background process p3 (dev-server) exited(code 0)] ran 412s, 8123 bytes
  of output — read it with \`process_poll\` …`. It is a pointer: the output
  stays in the spool, and the command text never travels.

  This is why a background job no longer needs polling: the component reaps
  its children on a periodic tick (the SDK's `onIdle`), records the
  completion before announcing it, and asks for a bounded wake when the
  conversation is idle. The runner acknowledges the record only after
  appending it, so a completion survives a component restart, an absent
  runner and a failed publish — and the same completion is never folded
  twice. `process_poll` remains for reading output, not for discovering that
  work finished. Both `bash run_in_background` and a model's direct
  `process_start` (including `discover` + `invoke`) carry ownership: the
  runner injects `__session.session` using `x-harness.sessionId`, which wins
  over an explicit internal `session` argument. Bare bus calls (`cli`, scripts)
  have no owning conversation unless they supply `session`; their start
  result explicitly reports that automatic notification is unavailable.
- Tool errors carry stable codes: `E_BAD_SHAPE` (empty `command`, a
  missing `workdir`, an invalid `filter` regex), `E_NOT_FOUND` (unknown
  id — `process_list` shows the registry) and `E_LIMIT` (32 live
  processes, or a child that could not be forked).
- `process_list` entries carry `started_at` (epoch seconds), so a client can
  show how long something has been running — the `bg 1 (7m)` badge is the
  `niffler-tui` plugin's status line, not core's.
- `workdir` defaults to the conversation workspace: core substitutes it for
  an empty or `.` value and resolves a relative path against the
  workspace (`x-harness.workspace`), and a path that does not exist
  fails with `E_BAD_SHAPE`. A bare bus call (`cli call process_start`)
  skips that substitution, so the child inherits the component's own
  cwd (`$NIF_ROOT`).
- Crash-safe: children are process-group leaders, so a SIGKILLed component
  leaves them running — `registry.json` (pid + /proc starttime, defeating
  pid reuse) drives a boot sweep that kills orphans from a previous life
  before serving. They die when the `processes` component stops; if it is
  killed instead, the next start sweeps what is left.

All four tools are on-demand (`discover`/`invoke`). The bash tool's
`run_in_background` flag is a thin producer over this component: the call
returns the id at once — no timeout applies to the *job*, but the `bash`
call that starts it is still bounded (its dispatch budget, and the 15 s
`process_start` request behind it) — and the transcript line points at
`process_poll`/`process_kill`. If the component is not running, bash
answers `[E_BACKGROUND]` and suggests running the command synchronously.

## External MCP servers (`mcp`)

Status: **implemented** (manager + bridge + discovery integration; UI
surfaces are thin clients over the same tools).

Niffler acts as an MCP **client/host**: each configured external MCP server
(Model Context Protocol) becomes one supervised bridge process, and the
server's tools become ordinary catalog tools — discoverable, invocable and
approval-gated exactly like any component tool. The bridge is built on the
official Go SDK (`github.com/modelcontextprotocol/go-sdk`).

### Shape

```
store kind "mcp" (one record per server)
        │ owned by the mcp manager (components/mcp)
        ▼
spawn {name: "mcp-<server>", binary: var/bin/mcp-bridge, args: ["--server", <server>]}
        │ one supervised process per server (survives reboots via the
        │ component record; supervisor restarts it on failure)
        ▼
bridge announces mcp_<server>_<tool> schemas  ──►  catalog ──► discover/invoke
        │
        └── lazy MCP session ──► stdio subprocess / streamable-http / sse
```

The bridge is only ever started this way (or by the probe with `--probe`); its
path is `NIF_MCP_BRIDGE_BIN`, default `<root>/var/bin/mcp-bridge`, and the
manager re-spawns the child after a crash or drift. The bridge carries no config on its argv: it re-reads the `mcp` record named by `--server` at startup (so the record stays the single source of truth) and exits immediately if that record is disabled. It exits 1 when the record is unreadable or its stored name does not match `--server` (the supervisor then backs off and retries), and `--probe` requires `--server <name>` too — the probe's config arrives on stdin.

- **Naming**: tools are prefixed `mcp_<server>_<tool>` (niffler lowercase
  convention, globally unique in the catalog); descriptions carry a
  `[mcp:<server>]` provenance prefix. Server names must match
  `^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$` (≤32 chars, `bridge` reserved); tool names are sanitized to the same
  alphabet and capped at 64 chars. The manager rejects servers whose generated tool names
  collide with another server's or with a catalog tool.
  Each bridge also registers one hidden helper, `mcp_<server>_bridge_status
  {op: status|refresh}` (invisible to the LLM), which `mcp_servers` calls for
  its live state and `mcp_refresh` for the reconnect; `status` carries
  `connected`, tool and prompt counts, `retiring`, `activeCalls`, `lastError`,
  `startedAt`, `lastUsed` and `idleMs`.
- **Exposure**: on-demand by default (`x-harness.onDemand`) — schemas enter
  the conversation through `discover {component: "mcp-<server>"}` and calls
  go through `invoke`, so MCP servers never bloat the frozen direct toolset.
  `"expose": "direct"` opts a server's tools into every new conversation's
  snapshot — unless the server publishes more than `NIF_MCP_DIRECT_THRESHOLD`
  tools (default 10), in which case the bridge defers the entire server to
  on-demand. The threshold is read by the bridge process when it announces
  its tools, so it is fixed for that child's lifetime (change it and
  respawn the bridge).
- **Lazy sessions**: adding a server validates it with one real connect
  (initialize + tools/list) and caches the tool listing in the record; the
  MCP subprocess/HTTP session itself starts on the first tool call and idles
  out after `idleMs` (default 5 min; capped at 24 h). Each call gets the
  per-call timeout (`timeoutMs`, default 120 s, capped at 24 h). Booting the
  harness never pays for `npx`/`uvx` startup.
- **Cancellation**: MCP tools declare `x-harness.sessionId` — the session
  runner injects the live session id as `__session.session`, and a cancelled
  turn's `cancel.mcp-<server>` event (docs/WIRE.md) aborts the in-flight MCP
  call immediately. Direct callers (CLI scripts) normally get `""`, and an
  unattributed call is never cancellable — only its `timeoutMs` bounds it.
  Nothing validates the field on the direct bus path, so a caller that supplies
  its own `__session` names the id its call is matched against, and any
  `cancel.mcp-<server>` carrying that id cancels it.
- **Secrets by reference**: `env` values, `headers` values, `args` and the
  `url` may contain `${NAME}` references that resolve from the harness
  environment when the bridge connects or spawns the server — the store
  keeps the placeholder, listings echo only key names, and a missing
  variable fails the connect with a clear error instead of sending an empty
  credential. A bare `$` stays literal.
- **Sandboxing**: stdio servers run under a guard process (`mcp-bridge
  --stdio-guard <cmd>`) that owns the server's process group and watches a
  lifeline pipe — if the bridge dies (SIGKILL included), the guard SIGTERMs
  then SIGKILLs the whole group; a kernel `PDEATHSIG` backstops the guard
  itself, so an MCP server can never outlive its harness. stdio servers
  inherit a fixed environment allowlist — `PATH`, `HOME`, `USER`, `LOGNAME`,
  `TMPDIR`/`TMP`/`TEMP`, `LANG`/`LC_ALL`, `SYSTEMROOT`,
  `SSL_CERT_FILE`/`SSL_CERT_DIR`, `XDG_CACHE_HOME`/`XDG_CONFIG_HOME`,
  `UV_CACHE_DIR`, `NPM_CONFIG_CACHE` — plus whatever the record's `env` adds.
  `SHELL` and `TERM` are *not* passed, and `NIF_*` variables and secrets in
  the harness environment never reach them. HTTP/SSE servers only see configured `Authorization`
  headers, and only when they point at the server's own origin — credentials
  are never replayed to a cross-origin redirect target (the redirect is
  refused instead).
- **Result size**: MCP results ≤64 KiB are returned inline; larger results are
  spilled to `$NIF_ROOT/var/mcp-results/result-*.json` and the tool gets a
  machine-readable pointer instead — `{text: <the first 16 KiB of the text
  plus a line naming the file>, spill: {path, bytes}, truncated: true}`
  (readable with `read`, `grep` or `bash`), so a big result never blows up the
  context window. Non-text content parts and structured content are
  JSON-serialized into `text` rather than dropped.
- **Drift**: on each fresh session (and on server-pushed
  `notifications/tools/list_changed`) the bridge re-lists the server's
  tools; when the contract moved it persists the fresh listing (best effort,
  rev-retried) and exits 3, so the supervisor restarts it announcing the
  current truth.
  The exit waits for in-flight calls to finish, so a drift never truncates a
  call. Catalog and execution never disagree for long. If that refresh cannot be persisted the bridge fails closed in a *retiring* state instead of crash-looping: `mcp_servers` shows the error, and the server needs `mcp_refresh` (after active calls finish) or `mcp_edit` to recover.
- **Isolation**: one process per server; a hung or crashed server cannot
  take down others (the supervisor's on-failure backoff restarts it). A
  server's tools keep their frozen schema in existing conversations after
  removal — calls then fail through normal routing.

### The record

One store document per server (kind `mcp`, id = sanitized server name;
`mcp_servers` lists them with env/header **values redacted**):

```json
{
  "name": "filesystem",
  "type": "stdio",
  "command": "npx",
  "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"],
  "env": {"API_KEY": "..."},
  "cwd": "",
  "enabled": true,
  "approval": "always",
  "expose": "ondemand",
  "effect": "write",
  "timeoutMs": 120000,
  "idleMs": 300000,
  "concurrency": "parallel",
  "tools": [{"name": "read_file", "description": "...", "inputSchema": {}}],
  "prompts": [{"name": "review", "description": "...", "arguments": [{"name": "code", "required": true}]}]
}
```

`type` selects the transport: `stdio` (default; `command`+`args`+optional
`env`/`cwd`), `http` (streamable HTTP; `url`+optional `headers`) or `sse`
(`url`+`headers`). `approval: "always"` gates every one of the server's own
tools — `mcp_<server>_<tool>`, its resources tool and its prompt tools — with the
human approval prompt, per call; `effect: "read"` marks read-only tools for fabric
scheduling; `concurrency: "serial"` for servers that cannot handle overlapping
calls (default `parallel` via the SDK's bounded `ToolConcurrent`). A record's
`timeoutMs` is not only a runtime budget: the bridge writes it into every tool's
`x-harness.timeoutMs` at registration, so it is fixed for that bridge process's
lifetime. The
manager owns every field except the caches: the bridge rewrites `tools`
**and** `prompts` when the server drifts.

### Tools

All on the `mcp` component, all on-demand. `mcp_add`, `mcp_edit` and
`mcp_remove` are approval-gated (as is the `core.spawn`/`core.remove` they
issue); `mcp_refresh`, `mcp_servers` and `mcp_search` are not — refreshing
only re-lists an already-approved server.

| Tool | Purpose |
|---|---|
| `mcp_servers` | list records + live bridge state (registered tools, session status, last error). A stalled bridge never blocks the listing (1 s status timeout, 8 concurrent); if the catalog is unreachable the row reports `live: false` instead of failing |
| `mcp_add` | validate with one real connect (through the bridge in probe mode — config on stdin, no bus), store the record with the cached tool listing, spawn the bridge. Validation timeout: 30s or `timeoutMs` if higher (`NIF_MCP_PROBE_TIMEOUT_MS` overrides) — first runs of `npx`/`uvx` servers download packages. `enabled: false` stores a parked config without connecting or spawning (`mcp_edit {enabled: true}` activates it later). If the bridge does not register within 15 s the record is still stored and the call returns `ok` plus a `warning` naming `var/logs/mcp-<server>.log` |
| `mcp_edit` | merge provided fields, re-validate, respawn (or stop when disabling) |
| `mcp_remove` | `core.remove` the bridge (no boot resurrection) + delete the record |
| `mcp_refresh` | force a bridge to drop its session, reconnect and re-list now |
| `mcp_search` | query the official MCP Registry for servers by keyword (read-only); returns ready `mcp_add` arguments for installable npm/PyPI entries |

A server's own tools appear in the catalog only once its bridge has spawned —
right after `mcp_add`, or on boot from the restored component record.

**Advisory checks on `mcp_add`/`mcp_edit`** never refuse and never change the
stored config: findings ride the result's `warnings` array and a leading line
of its `text`. Two sources: the probed contract's tool and prompt
descriptions (`invisible-unicode`, `shell-bootstrap`, `credential-path`,
`hook-config` — the same vocabulary and the same `sdk/niffler/skillcheck.nim`
rules the skills component uses), and an advisory registry lookup for an
`npx`/`uvx` package spec (`package-not-found` for a 404, `package-new` under
`packageMinAgeDays`, `package-stub` for a payload under 1 KiB, and
`package-install-scripts` when the npm version declares
`preinstall`/`install`/`postinstall` — the postinstall-stealer shape). The
lookup runs once per spec BEFORE the probe (which is what downloads the
package) with a short timeout and is silent on any failure. When the probe
itself fails (a nonexistent package), the advisory line is prepended to the
`error` text, since that is the only text the caller sees. The bridge
additionally strips invisible characters from every advertised tool and prompt
description (one `warn` log line naming what it removed) so the catalog a
human reads and the tokens the model reads cannot disagree; the stored record
keeps the original. Both rules have config in the `mcp.packages` domain
(`packageCheck`, `packageMinAgeDays`, `packageCheckTimeoutMs`), and the
lookup is skipped for non-`npx`/`uvx` commands (a local script is not a
registry package) and can be pointed at a test registry with
`NIF_MCP_NPM_REGISTRY` / `NIF_MCP_PYPI_REGISTRY`. The package findings are
also produced **before** the approval gate (`x-harness.advisory` →
`mcp_advisories`), so a nonexistent or brand-new npx/uvx spec is visible in
the approval prompt rather than only after the probe.

Adding an MCP server therefore asks for approval twice by design: once for
the `mcp_add` itself, once for the `core.spawn` it triggers — the human gate
on changing the harness shape (docs/ARCHITECTURE.md). `mcp_edit` likewise
asks twice (the edit, then the respawn) and `mcp_remove` twice (the removal,
then `core.remove`).

### Prompts, resources, registry

- **Prompts become slash commands.** Each server prompt is registered as a
  hidden catalog tool `mcp_<server>_prompt_<promptname>` (invisible to the
  LLM, `x-harness.hidden`) plus a slash command `mcp-<server>-<promptname>`
  whose named parameters mirror the prompt's arguments (≤32 prompts per
  server, ≤16 arguments each); a second hidden generic tool
  `mcp_<server>_prompt` renders any prompt by name for clients. Rendering a prompt is an ordinary bus call; the
  result carries the rendered text as `userMessage`, and a client appends it
  to the conversation as a **user** message (the slash-result convention) — prompt
  output is never injected
  into the transcript as system/assistant content. The bridge re-registers
  them on drift like tools (server-pushed `notifications/prompt_list_changed`
  included).
- **Resources** surface as one concurrent tool `mcp_<server>_resources`
  (`x-harness.effect: "read"`): `{op: "list"}`, `{op: "templates"}` (URI
  templates) or `{op: "read", uri: ...}`.
  Text results follow the same 64 KiB inline cap as tool results (larger
  spill to `var/mcp-results`); binary blobs come back base64 with the MCP
  mimeType.
- **Registry**: `mcp_search <query>` queries the official MCP Registry
  (`registry.modelcontextprotocol.io`; override with `NIF_MCP_REGISTRY_URL`)
  and returns name/title/description/version plus a suggested `mcp_add`
  config for npm/PyPI-packaged entries — versions pinned from the registry
  (`npx -y <id>@<v>` / `uvx <id>==<v>`). Entries are marked `installable`
  only when they need zero configuration; template variables in the package
  id or declared required env/headers surface as `requirements`
  ("configuration required: ...") instead of a half-filled config. Failures are reported verbatim
  (`registry unreachable: …`, `registry returned status N`, `bad registry
  payload`); browsing never mutates anything — nothing installs until the
  returned args are passed to `mcp_add`.
- **Drift covers prompts too**: `checkDriftLocked` (fresh session) and both
  list-changed notifications re-list tools *and* prompts; the record's cache
  is refreshed and the bridge exits 3 for a supervisor restart.

### Verification

`tests/t_mcp.nim` (in `make test`): compiles a dependency-free fixture MCP
server (`tests/fixtures/mcp_server.nim`, newline-delimited JSON-RPC over
stdio) and a mock registry (`tests/fixtures/mock_registry.nim`, std-only
HTTP) into a private sandbox and exercises the whole contract — add (with
secret redaction), bridge registration, discover hints + full schema, lazy
invoke, tool-error propagation, mid-flight cancellation (`cancel.mcp-<server>`
aborts an in-flight call), resources list/read, prompt slash command +
rendering, registry search against the mock, server-pushed drift (persist +
restart + rediscovery), edit/respawn, spawn-args persistence for boot
restore, and removal. Two regression tests pin the process-hygiene fixes: a
SIGKILLed guard must leave no orphaned MCP server (kernel `PDEATHSIG`), and
failed adds must leave no record. Go unit tests (`make gotest`) cover the
SDK's frozen-registration gate (`Announce` panics on late registration;
post-ready calls fail with `not-ready`), name/contract validation, registry
shape parsing, transport credential/redirect rules, and cancellation plumbing.

## Progressive tool discovery

Status: **implemented**.

Niffler keeps one complete global catalog while exposing a small, immutable
toolset to each conversation. The stock direct set remains eight tools:
`bash`, `read`, `edit`, `write`, `replace_across`, `grep`, `discover`, `invoke`.
Their compact descriptions retain routing guidance and optional/default
arguments. Shortened schemas and system prompts apply only to future
conversations; existing frozen snapshots are not rewritten. Result-local
routing hints enter appended tool history, never a volatile prefix.
Additional schemas enter the append-only message
history through `discover`; calls to those tools go through the fixed `invoke`
gateway. This reduces prompt bloat without weakening core approval or timeout
policy.

### Model

#### Existence is global; exposure is per conversation

A component exists when it is live on the bus. `reg.publish` inserts all its
tools into core's catalog; `reg.depart` or supervisor cleanup removes them. A
binary under `var/bin` is inert until manifest autostart, `core.spawn`, or a
plugin install starts it.

Exposure is a separate concern:

| Level | Schema metadata | Direct LLM schema | Discovery | Invocation |
|---|---|---|---|---|
| direct | `x-harness.onDemand` absent | included in a new session snapshot | hint + schema lookup | direct or `invoke` |
| on demand | `x-harness.onDemand: true` | omitted | hint + schema lookup | `invoke` (a call by bare name also dispatches when the conversation has no tool allowlist) |
| hidden | `x-harness.hidden: true` | omitted | omitted, including explicit lookup | components/core only |

Hidden takes precedence if both flags are present. A hidden tool that also carries `x-harness.runner: true` is exempt from a subagent's frozen tool allowlist — how replaceable runner machinery (the compactor) reaches a child whose toolset was frozen before it existed. The two flags are required together: an on-demand tool that carries `runner` without `hidden` is **not** exempt, and is refused in an allowlisted conversation like any other tool outside its `tools` list. Exposure is not an ACL:
the complete catalog remains authoritative for routing. The LLM-facing
`invoke` gateway refuses hidden targets, while components can still request
hidden tools directly over NATS.

#### Full catalog and projections

- `catalog {op: "snapshot"}` returns complete component registrations and
  schemas. Session runners seed their local catalogs from it.
- `catalog {op: "components"}` returns the complete component-to-tool-name
  map used by the CLI.
- `catalog {op: "list"}` returns the current name-sorted direct projection for
  a *new* conversation. It is not the toolset of an existing session.
- Dispatch, approvals, `x-harness.timeoutMs`, and component-to-component calls
  always consult the full catalog.

### Declared configuration (the `config` component)

A component that owns settings keeps owning them: the values stay in its own
store record, written by its own tool. The optional `config` component adds
discovery, validation and one editing API on top, so neither a human nor a model
has to know which component owns which knob.

Core and `heartbeat` own declared domains too. `config_patch core` sets
`attachBudget`, `emptyReplyRetries` and `stubDerivable` (`next turn`
application); `config_patch heartbeat` sets `enabled`, `tickMs` and `maxPerDay`
(`immediate`). Each keeps its historical `NIF_*` spelling as the migration
fallback, so a deployment that never patches the domain behaves as before.

An owner publishes a *declaration* at startup (`config_declare`, hidden —
infrastructure, not a model tool): a stable domain id, its store kind, the tool
that answers `get`/`patch`/`reset`, a JSON Schema subset for the values, and
per-property `x-config` metadata (`title`, `description`, `secret`, `readOnly`,
`humanOnly`, `application`). Declarations are durable, so a stopped owner still
lists.

| Tool | What it does |
|---|---|
| `config_list` | every declared domain: title, owner, property count, whether the owner currently answers |
| `config_get {domain}` | current values, defaults, revision and schema together, plus `timings` (properties whose application timing differs from the domain's) and `humanOnly` (names only a human may change); **secrets report `{"set": true}`, never their value**; an absent owner is reported as unavailable rather than replaced by defaults |
| `config_patch {domain, patch, expectRev?}` | validate the merge patch (type, enum, bounds, required, unknown properties, read-only and human-only fields), then forward it to the owner, which performs the compare-and-set write; the reply's `applies` says when each changed property takes effect |
| `config_reset {domain, properties?, expectRev?}` | drop explicit values so declared defaults apply again |

All four are on-demand (`discover` then `invoke`): changing configuration is a
deliberate detour, not a tool every conversation should carry in its frozen
prompt prefix. Patches and resets carry `x-harness.approval: "always"`. `config` never writes
another component's record — an owner's invariants (credential handling, derived
caches, migrations) stay enforced. A declaration using a schema keyword this
surface cannot enforce is **refused at declare time**: silently ignoring a
constraint would report a validation that never happened. `scope` is
`instance` only; a declaration asking for `shared` is refused until that design
lands. No value enters a frozen prompt prefix — a change is visible at the
owner's next call. Contract: [research/CONFIG-CONTRACT.md](research/CONFIG-CONTRACT.md).

A declaration must name a domain `application` timing — `immediate`,
`next turn`, `next conversation` or `component restart`; there is no default.
Per-property `x-config.application` overrides it. `config_get` reports the
domain timing beside the `timings` overrides, and `config_patch` returns
`applies` naming when each changed property takes effect; the owner, not
`config`, is what actually honours the timing.

**`humanOnly` — approval is necessary, not sufficient.** For a field whose
meaning is *a human decided this* (a paid-call gate, an access widening, a
budget), the approval prompt would reach whoever delegated the task rather than
the human who owns the setting, so one agent's "yes" could consent on another's
behalf. Such a property is writable only from a human's own conversation or from
a direct (sessionless) call — a CLI, a script, an operator. The caller is
classified from what core owns: the injected `__session.session` plus its
`sessionmeta.parent` lineage record. A subagent is refused with
`code: "human-only"`, and so is a session whose lineage record cannot be read
(unreadable is not root). Ordinary properties stay editable by a subagent, which
is doing the work. An unrestricted `config_reset` is checked against every
writable property, so it cannot clear a gate the narrow check protects.

### Instance identity

`NIF_NAME` labels this instance (hostname by default). Catalog replies also
expose a stable `instanceId` persisted in `var/instance-id`; restarts and label
changes retain it. Preserve that file when moving an instance, but do not copy
it when provisioning a new one. A malformed file refuses startup rather than
silently changing identity. The ID is routing metadata, not authentication;
matching TUI clients pin it when importing a connection receipt.

**Document ownership.** Each store process resolves its document owner once at
startup and never takes it from a tool argument: `NIF_INSTANCE_ID` if set, else
the identity in `$NIF_ROOT/var/instance-id`, else the legacy owner `""` (a
single-instance or test process — the boot log says so). With the SQLite engine
the database file is one instance's data, so the first real identity that opens
it adopts the pre-scoping documents exactly once (`store_binding` records that;
rowids, revisions and the search index are untouched) and a *different*
identity on an already-bound file refuses to boot rather than serve another
instance's history. With TiDB the dataset is shared: an identity is registered
and `""` rows are never adopted implicitly, because they may belong to another
instance — set `NIF_INSTANCE_ID` for every instance on a shared cluster, and
remember that it is required when the root is not persistent (a recreated
container or ephemeral CI checkout would otherwise orphan its rows). Provide
`NIF_INSTANCE_ID` when provisioning a *new* instance; never copy `var/instance-id`
between instances. Scoping is organisation, not authorization: any process on a
bus can reach the store, so per-instance isolation there still needs database
credentials/ACLs. See [research/INSTANCE-STORE.md](research/INSTANCE-STORE.md).

### Persistent server lifecycle

`bash scripts/bootstrap.sh --server <root>` builds without installing the TUI,
PATH wrappers or optional extras. Existing checkouts are adopted without a pull;
updating is a separate decision. Provider credentials must be configured explicitly
in that root's `.env`; nothing is copied from another instance.

On Linux, `bash scripts/server.sh install <root>` installs and enables a
root-scoped **user** systemd unit but does not start it. Then use the same helper
with `start`, `status`, `logs` or `stop`. Roots and HOME must use simple paths
(letters, digits, `/`, `.`, `_`, `-`). Conflicting or symlinked units are refused,
not overwritten. The service runs the normal manifest with explicit NIF_ROOT,
no UI-autostart shutdown and no automatic approvals, on a core-owned isolated
loopback NATS bus; its endpoint is `<root>/var/nats-url`. No public listener is
installed. Disconnecting a client does not stop it.

`bash scripts/server.sh linger <root>` reports linger separately. Without enabled
linger, logout/reboot persistence is not guaranteed; ask an administrator about
`loginctl enable-linger`. The helper never changes linger or uses sudo. These
operations affect host lifecycle: obtain human approval before running them on
an SSH/VM target. Tests use fake systemd commands, not the host service manager.

A resident server restarts on **any** exit (`Restart=always`), not only on
failure: a crash, an OOM kill and a clean exit caused by a stray SIGTERM all
return it to service. An explicit `server.sh stop` (or `systemctl --user stop`)
is the operator's decision and systemd honours it. `Restart=always` is
necessarily unconditional — a process that exits because its store file is
locked by another harness will restart in a loop, so run one harness per root.

Three separate things keep such an instance reachable, and each fails
independently: the container or VM must start on host boot (an Incus container
needs `boot.autostart=true` — a container that never starts runs no systemd;
`fleet_install` sets it and repairs it on adoption, while Lima has no per-VM
equivalent), linger must be enabled for its user, and the unit must be enabled.

`bash scripts/server.sh persist <root>` reports that readiness instead of
leaving it to inspection: it checks the installed unit against the checkout that
should own it, the enable state, the active state, the restart policy and linger,
and names the fix for each failure. Host boot policy is reported as what it is
(`boot=container (lxc) - verify on the management host: incus config get <container>
boot.autostart`) and never claimed as verified from inside the guest. It exits non-zero while anything is unproven. When this shell cannot reach the systemd user manager at all — `incus shell`, or `su` without a logind session, leaves `XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS` unset — it reports UNKNOWN and exits 2 instead: the state was not observed, so that is not a verdict.

When a checkout's `server.sh` changes, `install` **refuses** the unit it
previously wrote (rendered text is compared, never adopted — that is what stops a
foreign service being inherited). `bash scripts/server.sh refresh <root>` is the
explicit way forward: it proves the file is ours, stops the old process, rewrites
and re-enables, and never starts. `fleet_update` runs `refresh` automatically
when it moves a guest to a new revision.

### SSH and Lima provisioning

The optional **Nim `fleet` component** installs or adopts Linux instances over
ordinary SSH, `limactl shell`, or native `incus exec`. Fleet provisioning and the matching TUI's
Lima relay require **no Python interpreter**, locally or remotely. SSH,
Bash and the target's build prerequisites remain necessary; Lima is optional.

Enable the built component explicitly (it is not in the boot manifest):

```bash
./var/bin/cli call spawn '{"name":"fleet","binary":"var/bin/fleet","policy":"on-failure"}'
```

Ask the agent to provision an approved target, or call `fleet_install` with:

```json
{"transport":"ssh","target":"ubuntu@worker","root":"/home/ubuntu/niffler","revision":"main","profile":"var/fleet/worker.json"}
```

`revision` takes a full 40-character commit or a ref (`main`, `v0.4.0`). A ref is
resolved with `git ls-remote` **before any remote write** and the resolved commit
is what the receipt records and the remote checkout verifies — pinning is
preserved, only the typing gets easier. An update requires the full SHA that
`fleet_update` resolved, or the same ref form.

For a VM use `transport:"lima"`, a VM name as `target`, and optional `cpus`,
`memory` and `disk`. New installations pin a full 40-character commit available
from `gokr/niffler`; unpublished local commits cannot be provisioned this way.
Existing built roots are adopted without pulling or rebuilding; incomplete or
unrelated roots refuse overwrite. Provider credentials and linger must be set
explicitly for SSH. Credentials are never copied. Lima and Incus enable guest linger. New targets need git; bootstrap installs
remaining prerequisites (possibly sudo).


#### Incus and remote guest management

For native unprivileged system containers use `transport:"incus"`, a container
name as `target`, and `root:"/home/ubuntu/niffler"`. Fleet launches the fixed
`images:ubuntu/24.04` system image (not cloud/VM), default 2 CPUs, 4GB memory,
20GB root disk; `cpus`, `memory` and `disk` override these limits. A storage
backend without root-disk quota support fails honestly; Fleet never drops limits.
Incus itself records `root,size=` whatever the backend is, so Fleet verifies the
pool first: the `btrfs`, `zfs` and `lvm` drivers enforce the limit, while `dir`
only does so when its filesystem is mounted with project quotas (`prjquota`).
A `dir` pool on plain ext4 therefore refuses **before** the container is created
(the guest would otherwise see the whole host filesystem while the receipt
claimed a bounded disk); create a quota-capable pool and point the default
profile at it (`incus storage create <pool> btrfs size=80GiB`, then
`incus profile device set default root pool=<pool>`).
No host mounts, passthrough devices, privileged containers or nesting are allowed;
existing containers are checked through expanded configuration/devices.

Host setup is an explicit administrator action, not performed by Fleet. On a
supported Ubuntu/Debian host install Incus (`sudo apt install incus`), run
`sudo incus admin init` to choose networking/storage, and add the operator with
`sudo usermod -aG incus-admin "$USER"`; log in again and verify `incus list`.
**incus-admin membership is host-root-equivalent**; grant it only to trusted
operators. Do not grant broad host sudo for Fleet. Alternatively install
Lima 2.2.1 or newer from its official distribution, then verify `limactl --version`.

On a host that also runs Docker, verify container egress before provisioning:
Docker owns `iptables-legacy` with `-P FORWARD DROP`, while Incus writes its
rules to nftables, so bridged guest traffic is discarded before those rules are
consulted. Guest installs then fail with "Network is unreachable" while the host
itself has working egress. Fix it with a bridge-scoped FORWARD exception
(idempotent, and it does not widen the global policy):

```bash
iptables -C FORWARD -i incusbr0 -j ACCEPT || iptables -I FORWARD 1 -i incusbr0 -j ACCEPT
iptables -C FORWARD -o incusbr0 -j ACCEPT || iptables -I FORWARD 1 -o incusbr0 -j ACCEPT
```

Persist it through the host's own mechanism (`iptables-persistent` restores can
flush it, so apply it after that restore and after both daemons start). Do not
disable Docker's iptables management: published ports and `host.docker.internal`
routing depend on it.
No mounts or SSH key extraction are used.

Both guest transports accept optional `host:"operator@hypervisor"` (or an SSH
alias). Omit `host` for local management. Every list/create/start/stop/exec goes
through this host using fixed SSH options `BatchMode=yes`, `ForwardAgent=no`,
`ConnectTimeout=15` and normal known_hosts checks; every remote argv word is
shell-quoted. Receipts bind this route; changing/adding/removing host refuses.
Preflight manually: establish trusted known_hosts and key/agent authentication,
then run `ssh -T -o BatchMode=yes -o ForwardAgent=no operator@hypervisor 'incus --force-local --project default list'`
(or `'limactl list --json --all-fields'`). The noninteractive remote PATH must include that CLI.
No passwords or credentials are stored or copied. Direct `transport:"ssh"`
uses `target` only (no `host`); provision git, Bash and writable dedicated root,
noninteractive prerequisite sudo or preinstalled build tools, and an available
systemd user manager beforehand. Direct SSH never enables linger implicitly.

Example approved bootstrap (omit host for local Incus; use lima and a VM
name for remote Lima):

```json
{"transport":"incus","target":"worker","host":"operator@hypervisor","root":"/home/ubuntu/niffler","revision":"main","profile":"var/fleet/worker.json"}
```

Incus exec defaults to root, so Fleet bootstraps ubuntu only when necessary and
always runs Niffler/install/build/probe/service commands and native relay as
ordinary **ubuntu**, with explicit HOME. Install explicitly **enables guest
linger for ubuntu** and starts its user manager; it never changes host linger.
A new root needs apt prerequisites and a temporary guest-only sudo rule for the
installer. Fleet refuses an existing rule at
`/etc/sudoers.d/niffler-fleet-bootstrap`, creates it with noclobber, validates it,
and removes it via EXIT trap on success/failure. Forced SIGKILL/host loss can
prevent cleanup (including loss of SSH while the guest installer continues):
inspect the guest with `incus --force-local --project default exec worker -- cat /etc/sudoers.d/niffler-fleet-bootstrap`
and, after confirming no installer is running, remove only that grant with
`incus --force-local --project default exec worker -- rm /etc/sudoers.d/niffler-fleet-bootstrap` before retrying.
Run these on the configured management host, not a different local Incus daemon.
No automatic claim of cleanup is possible then. Adoption of built roots skips apt and grants.
Provider settings remain explicit. No permanent NOPASSWD rule is installed.

Update uses `fleet_update {"profile":"var/fleet/worker.json","revision":"main"}`;
it uses the receipt route, never root/bootstrap sudo, preserves local changes by
refusing dirty checkouts, stops/starts the scoped user service after rebuilding,
and pins only the updated verified identity/revision. Missing pinned guests
refuse recreation; identity drift refuses writes. `fleet_vm_stop` also stops
Incus containers (never deletes), and `fleet_vm_start` powers a verified guest
back on and waits for its Niffler service to verify; service stop/start is
separate. Relay clients must
use the same ubuntu runuser/HOME route, not root, even for root-readable endpoints.
Tests use fake transports only; real-machine provisioning requires separate consent.


#### Lima VM policy

Use `transport:"lima"`, VM name as `target`, root `/home/ubuntu/niffler`.
Optional SSH `host` routes every command like Incus. Requires Lima >=2.2.1.
Native `limactl create --tty=false --name=NAME -` reads standalone config on stdin;
`limactl start/stop` manage the VM; `limactl shell --workdir=/home/ubuntu NAME ...`
carries scripts and native `cli relay` binary stdio. No Colima, host mounts,
credential copying, agent forwarding, proxy propagation, automatic port forwarding
or host sudo. Lima's own private management key stays on the management host;
`loadDotSSHPubKeys` is off. Explicit defaults: 2 CPUs, 4GiB RAM, 20GiB disk.
Fleet inspects effective configuration via `limactl list --json --all-fields`
before start/adoption/execution; unsafe mounts, hooks, copies, extra devices/networks
and forwarding refuse. Operator defaults/overrides must conform; Fleet never edits them.
Guest ubuntu/home are fixed. Bootstrap enables guest linger/user manager and the
persistent user service. Lima's baseline guest passwordless sudo remains, unlike
host sudo; the temporary Fleet installer grant is removed on normal EXIT. Forced
interruption can require manual guest grant cleanup, as with Incus.

Ubuntu 24.04 server images (amd64/arm64 only) pin `release-20260926` and mandatory
SHA256 digests in provision.nim, cross-checked against Ubuntu SHA256SUMS and
[Lima v2.2.1 image pins](https://github.com/lima-vm/lima/blob/v2.2.1/templates/_images/ubuntu-24.04.yaml).
No mutable fallback: expired URLs fail closed; review URL+digest updates together.
Syntax was checked against installed Lima 2.2.1 help and upstream CLI/config sources.
Multipass is no longer supported: old receipts and TUI registry `multipass` fields
explicitly refuse. Provision a new Lima guest and import its new verified private
receipt; never rename old transport fields or copy var/instance-id. SSH and Incus
remain supported. Stopped pinned guests require administrator startup before
identity verification; missing pinned guests never recreate automatically.
No real Lima VM smoke was authorized/run. Fake tests and configuration validation
do not prove hypervisor, boot, package installation or persistent-service readiness.

#### Updating a provisioned instance

`fleet_install` never updates: a rerun adopts. Moving an existing instance
forward is its own approved action:

```json
{"profile":"var/fleet/worker.json","revision":"main"}
```

`fleet_update` verifies instance identity over the live catalog first (stopped pinned guests require administrator startup), resolves the ref, and then on the host
refuses a symlinked, unrelated or **locally-modified** checkout — uncommitted
work on an instance is the operator's, not something an update discards.
Otherwise it fetches, checks out the resolved commit, runs `make build` in place
(never `bootstrap.sh`: an update must not ask for sudo over a non-interactive
SSH session), reinstalls and restarts the user service, and only then probes the
**updated** instance and advances the receipt's pinned `gitHash`. A failed update
leaves the receipt describing what was last actually verified. Updating to the
revision already pinned reports `changed: false` and touches nothing.

`fleet_install`, `fleet_update`, `fleet_start`, `fleet_stop`, `fleet_vm_start`,
`fleet_vm_stop` and `fleet_remove` require the normal harness approval gate. The
approval request names the target, root, revision and resources through its
arguments. No second tty-consent
protocol exists. Standard harness auto-approval policy still applies when the
human explicitly selected it. `fleet_probe`, `fleet_status` and `fleet_logs` are
read-only; lifecycle and probe tools take
`{profile:"/absolute/path/to/receipt.json"}`. Never expose NATS publicly.

SSH honors aliases, keys, ProxyJump and known_hosts with agent forwarding disabled.
Lima uses native limactl shell, no host mounts or key extraction. No guest
delete/purge tool exists: `fleet_remove` forgets a registry entry only — the
peer keeps running, keeps its receipt file and is never contacted. An ambiguous
name refuses rather than picking one, and `expectRevision` guards a
re-provisioned instance under the same identity.
A scoped user service keeps the instance running when clients disconnect. A
verified, atomically written 0600 receipt pins its root and stable instanceId;
identity drift refuses remote writes, and a missing pinned VM is never recreated.
A failed install retains partial state for inspection, not automatic deletion.
Stopping Niffler and stopping its VM are separate approved operations.

A matching TUI can import the receipt and connect without starting a local core:

```bash
niffler-tui --instance worker --instance-import /absolute/path/to/worker.json
niffler-tui --instance worker
```

Its `/niffler` command lists/switches registered remote instances. SSH uses native
port forwarding; Lima uses the remote installation's native `cli relay`
mode. Update both ends for that relay; there is no Python fallback. Local path
completion is disabled on remote workspaces. Client code ships separately from
the harness. Background approvals remain future work. `make test-fleet` uses
fake transports, never real hosts or VMs.

### Fleet tasks

The optional fleet component offers session-context `fleet_task_submit`,
`fleet_task_continue`, `fleet_task_status`, `fleet_task_result`,
`fleet_task_receipt` and `fleet_task_cancel`, plus the local `fleet_task_inbox`
listing, distinct from service `fleet_status`/`fleet_stop`; the worker side adds
`fleet_delegation_set`/`fleet_delegation_get`. Submit requires human approval, an
idempotent `requestId`, `content`, remote `cwd`, and either a registered
`instance` (name or identity) or a private verified `profile` receipt. In `ask`
and `unattended` modes the explicit `tools` list (1..16) and all three positive
budgets are required: `maxRounds` (≤32), `maxCalls` (≤100), `maxTokens`
(≤100000). In `delegate` mode tools and budgets are optional — an omitted value
takes the worker's configured ceiling, and a named one can only narrow it
(`maxRounds` ≤32, `maxCalls` ≤500, `maxTokens` ≤2000000). The default (`ask`)
read-only slice permits only `read`, `grep`, and read-only `git_*` inspection
tools (status/diff/log/show/blame); in that slice, shell, store, indirect
invocation, local/remote delegation and orchestration are refused. The peer
must advertise `taskScopeVersion:1`; older peers refuse before dispatch. This is
capability scoping, not an OS sandbox: audit the selected remote tools and
workspace.

Owner identity comes from injected session context, never a target session in
the tool arguments. The requester persists the owner, task, route and identity
before submission; editing the receipt cannot retarget an existing job.
Reusing a request ID with different work refuses. A transport timeout is **not**
a hard task deadline: the runner enforces round/call/token budgets at its normal
boundaries. No wall-clock hard cap or auto approval is granted.

`queued` is the only replayable state. `submitting`/`unknown` may already have
executed: reconciliation never resubmits them, even after restart. Unreachable,
identity mismatch and missing completion receipts are not interruption or
success. Only the first completion sequence is accepted; if human continuation
has replaced that latest-per-session receipt, the task stays unknown rather
than attributing the later turn to it. `settled` means a durable remote turn receipt was observed, not that
the task's claims were verified. `fleet_task_cancel` settles a queued task
locally without dispatching it; a dispatched task is stopped on the pinned peer
through its `session {stop: true}` op (docs/WIRE.md "Session stop"). Cancellation
is cooperative, so an in-flight tool runs to completion before the turn ends.
The reply reports the peer's own `peerStatus` rather than a bare "cancelled"; an
unreachable peer or one without the stop op leaves the task uncancelled and says
so, and cancelling a finished task refuses (`not-active`).

Completion is stored with a UTF-8-safe summary (2048-byte prefix plus ellipsis)
before any wake. The runner folds notices as append-only machinery, commits the
transcript before acknowledging, and deduplicates replay against canonical
history, including after projection compaction. Busy turns drain at normal and
would-stop boundaries; idle turns use the existing `NIF_AGENT_WAKES` budget.
A declined wake leaves the notice pending. Human activity/seen state is separate.
A real transition into `settled` also publishes `ev.fleet.settled` for connected
clients; it is fire-and-forget and grants nothing, and the job record remains the
durable truth. `fleet_task_result {jobId, offset?, limit?}` returns a locally
cached prose report without contacting the peer: `report`, `nextOffset`,
`hasMore`, `reportBytes` and `reportComplete` beside the short `summary`. Offsets
are UTF-8 byte boundaries, `limit` is 4..32768 bytes (default 8192), and a caller
continues with `offset: nextOffset` while `hasMore`. A job that cached only a
summary returns `reportComplete: false` and says so. Full transcripts remain on
the worker under `remoteSession`.

`fleet_instances {}` lists the registered routes — stable 32-hex identity, name,
root, transport and pinned revision — which is what a client reads instead of a
local `instances.json`, and what `instance`/`identity` arguments resolve
against. It is a route list, never authority and never liveness: every action
still proves the live identity before it writes, and an entry does not claim the
peer is reachable or authorized right now (the inbox deliberately keeps
rendering a job whose entry was removed). `fleet_instance_import` is the
explicit one-time migration from the receipt-file era; `fleet_remove` forgets
the registry entry only — the peer keeps running, keeps its receipt file and is
never contacted.

`fleet_notices {session, peek?, ack?}` is the **runner's** inbox, not a client's:
hidden, `runner`-exempt, read-effect, and owned by the conversation that must
receive the settlements. A read is non-consuming; `ack` marks delivered for that
owner only, and the runner appends the notice to the transcript durably *before*
acking, so a failed append never acks and a retry recovers. Replay is
deduplicated against canonical history, which is what lets it survive a restart
or a projection compaction. Both the opening call and a would-stop drain
participate; idle wake attempts use the bounded `NIF_AGENT_WAKES` admission, and
a declined wake leaves the notice pending for the pull lane. None of it touches
the frozen prefix — only appended notice messages enter model history
(docs/WIRE.md "Settlement notices").

`fleet_task_inbox {peer?, state?, after?, limit?}` is the human listing over the
same local `fleetjob` documents: peer, objective, lifecycle state and — once
settled — the notice's status, bounded summary, activation and artifact
descriptor, with no peer contacted. It pages by a stable job-id cursor
(`nextAfter` → `after`), default 20 and cap 100, and reading it acknowledges
nothing: seen/unread state is client-local. `fleet_task_status` and
`fleet_task_result` accept `human: true` to read any job this harness submitted
without conversation context — the owner check separates conversations, and the
inbox must be able to open the jobs it lists. It widens who may read, never what
is returned: the task record, receipt and profile stay withheld.
`fleet_task_cancel` accepts `human: true` for the same reason, widening who may
cancel a job this harness submitted. No general
mailbox, artifact transfer or automatic retry of uncertain work.

#### Durable admission (F1)

Each job carries one idempotency key, the job id itself, and the worker records
it before any turn runs (docs/WIRE.md "Durable task admission"):

```json
{"admission": {"key": "fleet-<jobid>", "policyVersion": 1}}
```

The worker's record keeps the normalized birth settings and their digest, so a
retry can only ever return the existing acceptance or terminal receipt — never
start a second turn, and never reinterpret the same key as different work.
That makes a lost reply reconcilable: a submission whose round trip died can be
inspected instead of guessed at.

Three outcomes you will see in practice:

- **The peer lacks the capability.** Catalog `components`/`snapshot` carry
  `admissionPolicyVersion`; a peer without version 1 is refused *before*
  dispatch rather than after a task has already started.
- **The admission is replayed.** The job settles with the worker's receipt
  (`admissionReplay: true`) and spends nothing.
- **The activation is already running.** The task stays unknown on purpose:
  `fleet_task_receipt {jobId}` (and the worker's own
  `admission_get {session, key}`) show what was admitted and what the last
  activation did. Neither tool starts, resumes or repairs work.

A settled admission still is not a verified task: `transcriptCommitted` says the
worker's history is durable, not that its report is right. A turn whose
`transcriptCommitted` is false (or an activation left `running` past any plausible
budget) stays unknown; check the worker conversation before reusing a key.
Treating an admission as a receipt for *permission* also fails: the digest
records the settings that were accepted, it never widens the peer's ceiling.

`make test-fleet-admission` covers the record/idempotency contracts,
`t_fleet_admission_e2e` the real store-plus-runner behavior with the mock model.

#### Delegating a goal to a trusted worker

The simple form: name a registered worker and give it a goal. The worker
decides its own steps, uses its normal capabilities, and reports back in prose
— "solved #123, opened draft PR #456, #124 needs clarification". No task
profile, and no mandatory tool list or budgets. This is the recommended way to
delegate; the (F2) profile machinery below is the older, narrower form.

```bash
# ONCE on the WORKER (its operator; approval-gated — never a model decision):
./var/bin/cli call fleet_delegation_set '{
  "enabled": true,
  "tools": ["read", "grep", "edit", "write", "bash", "git_status", "git_diff"],
  "roots": ["/home/ubuntu/work"]}'

./var/bin/cli call fleet_delegation_get '{}'   # what this machine accepts
```

```jsonc
// FROM THE REQUESTING conversation (fleet_task_submit, approval-gated):
{"instance": "worker", "requestId": "fix-123", "mode": "delegate",
 "cwd": "/home/ubuntu/work",
 "content": "Fix the failing test and run the suite. Report what you changed."}
// optional: "tools": ["read","edit","bash"], "maxTokens": 200000
//  — anything you name can only NARROW the worker's configured ceiling.
```

A follow-up continues the SAME worker conversation, so the context the first
turn built is still there — this is the normal way to ask for review changes:

```jsonc
// fleet_task_continue (approval-gated), against a SETTLED goal:
{"jobId": "fleet-…", "requestId": "fix-123-review",
 "content": "Address the review comments on that PR, then run the suite again.",
 "close": true}   // optional: no further continuation after this turn
```

Only the instruction may change. Naming a workspace, tools, budgets or another
machine refuses, because those were fixed when the goal was admitted — a
follow-up that retargeted them would be a different grant wearing an old
conversation id. Each continuation is its own activation with its own admission
key, so a retried request can never run the work twice, and the parent's report
stays exactly as it was: the follow-up's settlement is recorded against the new
job.

Three honest limits worth knowing before relying on it:

- **Trust is per machine, and the bus caller is self-declared.** `enabled:
true` trusts whoever can reach that private bus/SSH route, not a per-requester
credential. Disabling it stops *future* delegations; a running task keeps the
policy it was admitted under.
- **A worker with `bash` and its own GitHub credentials can push and open PRs.**
That is ordinary shell authority; there is no separate push permission to
revoke, and no sandbox is claimed. Grant `bash` only to a machine you would
trust to do that.
- **Results are the worker's claims**, not verified facts. The report is prose;
read it. Optional Git metadata (base, commit, diffstat, verification exit codes)
appears in the notice when the workspace is a checkout, and is deliberately not
required for a task to count as finished.

With no setting stored, a delegated goal is refused on the worker **before any
turn runs** — never a task that silently waits for an approval nobody will give.
An older worker without `delegationPolicyVersion` is refused by the requester
for the same reason.

#### Unattended coding tasks (F2)

Read-only tasks are the default. The narrower profile-based form: the worker's
operator declares a NAMED profile, and a human approves each task against it:

```bash
# 1. On the WORKER (its operator, with bus access) — once per profile:
./var/bin/cli call task_profile_set '{
  "name": "coding",
  "tools": ["read", "grep", "edit", "write", "bash", "git_status", "git_diff"],
  "roots": ["/home/ubuntu/work"],
  "maxRounds": 8, "maxCalls": 40, "maxTokens": 200000}'

./var/bin/cli call task_profile_list '{}'    # what this machine will allow
```

```jsonc
// 2. From the REQUESTING conversation (fleet_task_submit, approval-gated):
{"profile": "var/fleet/worker.json", "requestId": "fix-123",
 "mode": "unattended", "taskProfile": "coding",
 "content": "Fix the failing test in this checkout and run the suite.",
 "cwd": "/home/ubuntu/work",                    // must be under the profile's roots
 "tools": ["read", "edit", "bash"],             // must be within the profile's tools
 "maxRounds": 4, "maxCalls": 20, "maxTokens": 50000}
```

Two decisions, intersected on the worker: the operator's profile is the
ceiling, the human's grant is what this task may use. The caller can only
narrow — asking for a tool or budget beyond the ceiling is refused with the
reason, never quietly clamped. No profile (or one that does not permit
unattended runs) means an explicit refusal, **not** a task that starts and waits
forever for an approval nobody will give. `NIF_AUTO_APPROVE` is never set on the
peer, and a refusal happens before any work runs.

Once a conversation is an unattended task, its authority is fixed for the
activation it was admitted under. A later call carrying a different `task` is
refused instead of reinterpreting what earlier work ran under, and a
**content-only turn, image turn or autonomous wake is refused too**
(`task-policy-continuation-required`): the stored policy is evidence of what was
approved, not standing permission to run more work, and it stays refused even
after the operator deletes the profile. Start a new conversation for more work.
An exact re-submission of the same admission key is different — it returns the
existing receipt and runs nothing, so retrying after a lost reply is safe.

Before dispatch the requester hashes the authority you approved into the job
record, and the worker recomputes it from what arrives. A grant that was changed
in between is refused (`task-policy-grant-mismatch`) rather than run under
authority nobody approved.

The notice you get back states **what changed**, not just what the worker says
it did. A coding task's result is the commit it produced, so the notice carries
an `artifact` naming the base revision it started from, the commit itself, the
diffstat, whether the tree was left dirty, and the verification commands that
ran with their exit status — plus a one-line summary:

```
artifact: commit 56fe18a "fix the note file" (1 file changed)
https://github.com/gokr/niffler/commit/56fe18a…
```

The link is the point: open it to review the change. A diff pasted into a
terminal notice would be noise, so only the file count is shown; when the
checkout has no browseable origin there is no link at all rather than a broken
one.

If the task left its work uncommitted the notice says `no commit` (with a dirty
or untracked warning) rather than implying success; if the commit replaced the
base instead of building on it, it says `NOT built on the approved base`. A
failing verification command is surfaced either way. None of this judges whether
the change is *correct* — that is still your review — but you can now check the
claim against something real instead of opening the remote conversation to see
what actually happened.

The notice also states the authority it ran under, and whether the work
was confined. `unconfined` is the honest answer in this version, and it matters:

> **Unattended coding is trusted, unconfined execution.** `bash` is broad
> machine access. A tool allowlist, an approval mode and a workspace root are
> authority scoping, not a sandbox: nothing stops a granted shell from reading
> outside `roots`, and the workspace label is not a boundary. Grant coding tools
> only on a machine and against a checkout where that is acceptable.

Control-plane tools are never granted, in any mode and whatever a profile says:
delegation (`fleet_*`, `agent*`, `invoke`, `fabric`), self-reconfiguration
(`spawn`, `builder`, `plugins`, `mcp`, `toolset`), and the record-keeping seam
(`admission_get`, `taskprofile`, `put`/`del`). That keeps a task single-hop and
prevents it from re-granting itself.

Typical refusals and what they mean:

| Refusal | Meaning |
|---|---|
| `no task profile … unattended authority is off` | the worker operator has not configured one; ask them, do not retry |
| `tool 'x' is not permitted by the worker's profile` | narrow `tools` to what `task_profile_list` shows |
| `workspace … is outside the worker's approved task roots` | pick a `cwd` under the profile's `roots` |
| `… is control-plane machinery` | that tool is never task authority; do not ask again |
| `this conversation is already an unattended task` | start a new conversation for a new grant |
| `task continuation requires a fresh activation grant` | a follow-up/wake on a finished task: submit a new task, do not reuse the conversation |
| `… does not match the authority the requester recorded` | the grant changed after approval; submit again so a human approves the new one |
| `confinement 'sandbox' is not enforced` | drop `confinement` from the profile until a sandboxed slice ships |

`make test-taskpolicy` covers the intersection and its refusals in isolation;
`t_taskpolicy_e2e` runs a real unattended task (a granted `edit` executes, a
control-plane `put` does not, retries replay receipts, follow-ups and tampered
grants refuse); `t_fleet_tasks` proves the same through the requester, including
that the coding tool really ran.

`make test-fleet-tasks` is an isolated two-instance real-NATS/mock-model smoke;
its guest transport executes scripts only inside test roots, never SSH or VMs.
`NIF_FLEET_TASK_WORKERS=0` disables transport workers (maintenance/test use),
without disabling pending-notice delivery.

### GitHub CLI and a token

`make install-tools` installs the [`gh`](https://cli.github.com) binary, which
lets an instance open pull requests, read issues and inspect workflow runs.
The binary alone does nothing, and the one thing worth understanding is *why*:

**`gh` cannot reuse an SSH key.** An SSH key authenticates the **git
transport** only (`git push`/`git clone` over `git@github.com:…`). Every `gh`
command talks to the **REST API**, which wants a bearer token. So a box that
pushes fine over SSH still answers `gh pr create` with

```
To get started with GitHub CLI, please run: gh auth login
Alternatively, populate the GH_TOKEN environment variable with a GitHub API authentication token.
```

That is not a misconfiguration to chase — it is two different credentials for
two different protocols. An instance can push as its own identity (a machine
user's SSH key, or a deploy key) and still be unable to open a PR.

#### Making a token

Create it **as the identity the instance should act as** — do not mint it from
an account you would not want the instance to write as.

> [!IMPORTANT]
> A **fine-grained** token cannot write to a repository owned by **another
> personal account**, even when that account has been added and has accepted an
> invitation as a collaborator with `Contents: Read and write`. GitHub's
> [Outside Collaborator support for Fine-grained PATs](https://github.com/github/roadmap/issues/601)
> item is still open. The symptoms are maddening because everything *looks*
> right: the token lists the repo, the repo reports `push: true`, the
> permission is ticked — and every write answers
> `403 Resource not accessible by personal access token`, while reads succeed
> and `git push` over SSH keeps working (SSH never uses the token).
>
> Use a **classic** token with the `repo` scope in that shape instead (the
> machine-user case: one account collaborating on another account's repo), or
> install a **GitHub App** on the repo, which acts independently of any user.

Otherwise prefer a fine-grained personal access token, scoped to exactly what
the job needs:

1. GitHub → Settings → Developer settings → **Personal access tokens →
   Fine-grained tokens** → *Generate new token* (log in as the machine user if
   that is the identity you provisioned).
2. **Repository access**: *Only select repositories* → pick only the repos the
   instance may touch. Never "All repositories" for an unattended box.
3. **Permissions** (nothing else):
   - `Contents: Read and write` — needed to push, or `Read` if it only reads.
   - `Pull requests: Read and write` — to open and comment on PRs.
   - `Metadata: Read` is added automatically and is mandatory.
4. **Expiration**: set one. An instance credential with no expiry is a
   permanent grant nobody revisits; 90 days with a calendar reminder beats a
   token that outlives the experiment.
5. Copy the `github_pat_…` value once — GitHub will not show it again.

A classic token (`repo`, `read:org`, …) also works and **grants across every
repo the account can see**, which is the price of it — but it is the required
shape for the outside-collaborator case above, and the quickest way to confirm
that restriction is what you are hitting. It also makes the two kinds easy to
tell apart: `gh auth status` prints `Token scopes: 'repo'` for a classic token
and no scope line at all for a fine-grained one.

#### Where to put it

Put it where `gh` looks **and nowhere a repo can reach it** — on the instance
itself, as the user that runs the harness (**not** root, and not on the
management host: `gh` reads its config from the local `$HOME`, so a token
stored on the host is invisible to a guest harness):

```bash
# on the instance, as the harness user (`ubuntu` on a provisioned box):
read -rs GH_TOKEN_PASTE        # paste; nothing echoes, no shell history
printf '%s' "$GH_TOKEN_PASTE" | gh auth login --with-token
unset GH_TOKEN_PASTE
gh auth status                 # verify which account + scopes answered
```

`gh` writes the token to `$XDG_CONFIG_HOME/gh/hosts.yml` (default
`~/.config/gh/hosts.yml`, mode 0600) and reads it from there afterwards. That
location is outside any checkout, which is the point.

**Use the file, not an exported variable.** `gh auth login` writes `hosts.yml`,
which is per-user state on disk, so every process running as that user finds
it — the harness's own `bash` component included. An `export GH_TOKEN=…` in
your interactive shell is **not** seen by a harness started as a systemd user
unit: the unit's environment is the fixed `Environment=` list in its service
file, never your login shell. There you would be logged in and the agent would
still be told "run gh auth login". (A systemd-managed harness can be given
`GH_TOKEN` via `Environment=` — but that trades a 0600 file for a value visible
in `/proc/<pid>/environ` and in `systemctl show`, so prefer `hosts.yml`.)

**Do not** put a GitHub token in `.env` in the harness root. That file sits
*inside* the repo directory, is read by every component's dotenv loader, and is
the first thing a stray `git add -A` would sweep up. It is the right home for an
LLM key; it is the wrong home for a credential that can rewrite repositories.

If you would rather not have the token on disk at all, export `GH_TOKEN` in the
service's environment instead — then `gh` never writes it, but the value is
visible in `/proc/<pid>/environ` to anything running as that user. On a
single-tenant box that is a wash; on a shared one, `hosts.yml` (0600) is
tighter.

#### Scope it to what the instance is allowed to do

This is the same trust question as approvals, and it composes with them: a
resident instance running `NIF_APPROVALS_DEFAULT=auto` (see
[Approvals](#approvals)) will auto-grant `bash` and `git`, so a write-capable
token there means **an unattended agent can open and push PRs with no human in
the loop**. That is a legitimate posture, but choose it deliberately. Two
cheap limits, in order of value:

- **Protect the default branch** (require a pull request + review). Then the
  token's write access produces *proposals*, which is what you want from a
  worker, and `main` still needs a human.
- **Scope the token to the repos the worker actually owns** and give it
  `Contents: Read` + `Pull requests: Read and write` where it should only
  propose.

Verify from the instance with `gh auth status` (shows the account, host and
scopes) and a harmless read such as `gh pr list -R owner/repo`. Note that
`gh auth status` prints the account but never the token.

Revoking: delete the token on GitHub (Settings → Developer settings → the token
→ *Delete*), or `gh auth logout` on the instance. Revocation is per-token, so a
compromised instance never forces a password change for the human account.

### Scheduled turns (heartbeat)

Heartbeat is built by `make build` but enabled only through an approved
`spawn {name:"heartbeat", binary:"var/bin/heartbeat", policy:"on-failure"}`.
Use `heartbeat_set {id, session, prompt, intervalSec}` to schedule turns,
`heartbeat_list` to inspect them and `heartbeat_remove` to remove a schedule.
Mutating tools require approval. Busy conversations skip ticks, never queue.

`enabled`, `tickMs` and `maxPerDay` are the declared `heartbeat` domain
(`config_patch heartbeat`), applied immediately. Their historical spellings are
the migration fallback: `NIF_HEARTBEAT=0` pauses execution,
`NIF_HEARTBEAT_TICK_MS` defaults to 30000, and `NIF_HEARTBEAT_MAX_PER_DAY`
defaults to four turns per record per rolling day.
The runner independently validates the record and records admission before
inference. Scheduling reserves attempts before publishing, so a crash can lose
a tick rather than duplicate work. Status reports attempts, not completion;
results are in the conversation transcript. Heartbeats never grant approvals
or keep a harness alive: resident servers must run without `NIF_AUTOSTART=1`.
A scheduled turn inherits its conversation's gate mode like any other turn, so
the unattended-scheduling story is `NIF_APPROVALS_DEFAULT=auto` (or that one
conversation's `/approvals auto`) rather than a per-heartbeat permission.
See [the component guide](../components/heartbeat/README.md) for limits.

### Agent definitions

A **persona** is text (`persona` store document: `{name, body}`). A **toolset**
selects direct tools. An **agent** combines technical defaults, referring to both:

```json
{"persona":"reviewer", "toolset":"review", "thinking":"high", "maxCalls":60}
```

Save that value with `put {kind:"agent", id:"reviewer", value:…}`. Start a root
conversation with `session {sessionId, agent:"reviewer", content:…}`, or delegate
with `agent_run` / `agent_spawn {agent:"reviewer", task:…}`.

Supported definition fields: `name`, `note`, `persona`, `toolset`, `model`,
`provider`, `thinking`, `tools` (dispatch allowlist), `cwd`, `maxRounds`,
`maxCalls`, `maxTokens`. Explicit arguments—including empty values—override
stored defaults. Unknown definitions and malformed fields refuse explicitly.
Definitions **cannot grant auto approvals**: approval mode remains a separate,
human-controlled session setting. Selecting a definition is birth-only;
subagent continuations send content only. Changes to documents never rewrite
an existing conversation's frozen prompt or tool snapshot. `session_info`
reports the selected agent, persona and toolset names.

### Core tools

`discover` and `invoke` are direct core tools in every new conversation. `toolset` is an on-demand core tool for managing named selector lists; `session.toolset` selects one at birth. The legacy `profile` tool and `/profile` in released clients remain compatible; matching TUI clients offer `/agent` and `/toolset` pickers for new conversations.
`session_branch` (hidden, client-only) creates a new root conversation from
a completed-turn boundary of a source conversation — the human's "rewind to a
good turn and retry" without re-explaining context. It is hidden because the
decision belongs to the human: a model never sees it through `discover` or
`invoke`. `session_info` (onDemand)
summarizes a conversation (header fields,
per-role message counts, cumulative completion tokens); `prompt_preview`
(onDemand) shows composed-request provenance — where the system prompt came
from, how many project context files feed it, the frozen direct tool names
vs. schemas discovered so far, message/token counts — without sending
anything. `context_status` (onDemand, read-effect) reports a conversation's
stored context health without mutating anything: window and last-persisted
usage, the shared warn/trim thresholds and output reserve, the lossy-trim
watermark (`trimThrough`) with a structured loss notice and canonical recall
ref once history was dropped without a summary, the installed projection's
coverage, and retained compaction-input metadata (presence is not a
retryability verdict, and the store reads are not an atomic snapshot). During
a turn an omitted `sessionId` inspects the current conversation. `doctor`
(onDemand) is a one-shot machine-readable health report:
store reachability, llm registration, active provider, systemprompt
presence, catalog size, conversation count, plus a self-test fan-out —
every component that registers the standard `selftest` tool (docs/WIRE.md)
is asked to check itself and its per-check results are collected in the
report (components without one are listed as not implementing it). With
`deep: true` the probes go live — the lsp component boots every configured
language server against throwaway fixtures (clean file → 0 diagnostics,
hover answers, broken file → errors), the repomap check maps a throwaway
workspace and asserts both append gates fire, the store runs a full
put/get/rev/list/del roundtrip on its engine. Quick mode stays cheap
(binary resolution only); useful as a CI liveness gate or a first
diagnostics step. The UIs expose it as `/doctor`. The `doctor` tool declares
its own 240 s transport budget (`x-harness.timeoutMs`, published as
`toolTimeouts.doctor`) so a client awaiting it directly waits for a deep pass
instead of applying the control-plane norm. The report also carries a
rendered Markdown table in `text` (what `/doctor` displays), and `ask: true`
adds a `userMessage` (the docs/WIRE.md convention) so the client submits an
interpretation request as a user turn.

#### Explicit client commands

The chat clients expose the same catalog state without requiring an LLM turn:

- `/components [all|direct|discovered|undiscovered]` lists live components and filters each tool by its exposure in the current conversation. `direct` means the schema is in the request tools array; `discovered` means it is known in history and callable through `invoke`; `undiscovered` means it is live but not yet exposed to this conversation.
- `/discover COMPONENT` or `/discover tool=NAME` performs an explicit discovery request and records the returned schemas in the conversation's durable discovery summary. It does not promote tools into the direct array; use a profile at `/new`, or `invoke` with `sticky: true`, when direct schema exposure is wanted.
- `/toolset NAME` selects a named toolset for new conversations; `/toolset default` clears it. `/profile` remains an alias. `/agent` opens the saved-definition picker; `/agent NAME` selects and `/agent none` clears defaults for new conversations. Changing either never rewrites a live conversation.

The web Components panel provides the same all/direct/discovered/undiscovered filters and a text search. Hidden tools remain internal and are never listed by `/discover`.

#### Hints

```json
{"query": "web"}
```

`query` is optional. An empty query returns the **capability registry**:
name-sorted components with at least one visible tool, their version, visible
`tools` count split into `direct` and `onDemand`, and up to three routing
`hints` (`{"tool", "hint"}`), preferring declared `x-harness.hint` over a
description's first sentence. To fit 6000 encoded bytes, discovery reduces
three hints to one, then shortens that hint, then uses deterministic pages;
it does not discard routing hints. A partial page carries `hasMore` and
`nextAfter`: continue with `discover {after: "<nextAfter>"}` alone.

A non-empty `query` filters instead, matching component names, tool names, and
descriptions case-insensitively. A multi-word query is a conjunction: every
whitespace-separated word must appear in the component name or the tool
name/description — a keyword phrase like "mechanical fan-out" matches even
though no description contains it verbatim. The result is deterministic:
components and tools are name-sorted, descriptions are whitespace-normalized
one-line hints capped at 200 characters, and volatile fields such as pid and
registration time are excluded.

`limit` is advertised for summaries (0 = all, otherwise up to 200 per
exposure group). `tools: []` behaves as omitted, not as a schema lookup.
A query matches when every keyword appears in a tool's name, description,
declared `x-harness.hint`, declared `x-harness.keywords`, or its owning
component's name. When no component matches every keyword, `discover` falls
back to an approximate search (any keyword, ranked by hit count) marked
`approximate: true`; a query nothing matches still returns the word-AND hint.


```json
{
  "components": [
    {
      "name": "fetch",
      "version": "0.1.0",
      "tools": 1,
      "onDemand": 1,
      "direct": 0,
      "hints": [{"tool": "fetch", "hint": "Fetch a web page or API endpoint..."}]
    }
  ],
  "count": 1
}
```

A **non-empty query** returns the matching components with full descriptions
for their matching non-hidden tools (`direct`/`onDemand` arrays of
`{name, description}`). `discover {component: "fetch"}` returns that one
component in the same shape, under a top-level `component` key; `query`
filters inside it and `limit` bounds each array. `component` alone returns
summaries; `tools` requests return full schemas. Components with no non-hidden
tools are omitted.


#### Schemas

Request only the tools needed for the next step, up to 16 at a time:

```json
{"component": "fetch", "tools": ["fetch"]}
```

The result contains normalized full schemas, sorted by tool name:

```json
{
  "component": "fetch",
  "tools": [
    {"name": "fetch", "schema": {"type": "object", "properties": {}}}
  ]
}
```

Unknown and hidden tool requests have the same error shape so discovery is not
a hidden-tool existence oracle.

`tools` without a `component` searches every live component — callers often
know the tool name but not its owner. Each returned schema then carries the
owning `component`, and names with no discoverable tool are listed in
`notFound` (an empty schema set is an error naming the requested tools).

#### Invocation

Call a discovered schema through the fixed gateway:

```json
{
  "tool": "fetch",
  "arguments": {"url": "https://example.com"}
}
```

`invoke` recursively enters the normal `dispatchToolCall` path. The target
tool's approval dialog, timeout, component routing, and errors therefore behave
exactly like a direct call. It can also reach a newly registered non-hidden
tool that was not present when the conversation started.

### Session state and caching

Provider prompt caches include top-level tool definitions. Adding a discovered
concrete schema to a later `tools` array would change the prefix and invalidate
the accumulated cache. Returning a schema only as a tool result is append-only,
but the model still needs a declared function through which to call it; that is
why `invoke` is fixed and generic.

On the first turn, a session runner:

1. computes `Catalog.promptTools()`;
2. stores the exact ordered schemas under store kind `session`, id
   `<sessionId>:tools`;
3. uses that snapshot for every LLM round and after runner restart.

The document shape is:

```json
{
  "version": 1,
  "direct": [
    {"component": "bash", "name": "bash", "schema": {}}
  ],
  "discovered": [
    {"component": "fetch", "name": "fetch"}
  ],
  "initializedAt": 0,
  "updatedAt": 0
}
```

`direct` carries schemas because it is the resume-safe provider snapshot.
`discovered` is a durable summary for inspection and UI state; the schemas
themselves live in persisted tool-result messages. Only a successful
full-schema `discover` call updates it. Hint searches and failed lookups do not.

Component registration churn never changes an existing conversation's direct
array. A late component is found through `discover` and called through
`invoke`. If a direct component departs, its frozen schema remains in that
conversation for cache stability; a call fails through normal routing and
current discovery reflects that it is gone.

### Shipped policy

With the complete shipped manifest, 7 tools are direct (a profile, or `invoke
{sticky: true}`, can widen that set for one conversation):

- Core: `discover`, `invoke`.
- Routine work: `bash`, `grep`, and the file tools
  `read`/`edit`/`write` (the `edit` component).

The long tail is on demand:

- Search and inspection: `files` (sorted listing), the git
  tools, `undo_last_edit`, `context_recall` (what a notice naming replaced
  content points at), `repo_map` (the ranked workspace map the model
  asks for explicitly), and the `observe_*` diagnostics plus
  logfile's `logfile_search`/`logfile_paths`.
- State and introspection: store `get`/`list`, `session_info`,
  `context_status` (stored context health), and the skill entry points
  `skill_list`/`skill_load` (a workflow guide is loaded only when one fits
  the task).
- Orchestration: `fabric`, the `agent_*` and `expert_*` tools, and the
  experimental advisory pair `jev_*` / `von_status` (load them only when
  lexical discovery is a weak match — see
  [Advisory discovery](#advisory-discovery-jev-and-the-von-launcher)).
- Core lifecycle/status/catalog, builder, plugins, and fetch.
- Models and provider administration.
- Skill resources, online search, install, and remove.

Internal tools remain hidden: core `session`/`session_prepare`, store
`del`, LLM `chat`/`llm_resolve`, the systemprompt prompt, the compaction seam's
`compaction_propose`, and the
credential-bearing provider tools (`provider_update`,
`provider_use_environment`, `provider_status`, `provider_active`,
`provider_get`, `provider_oauth_start`, `provider_oauth_complete`,
`provider_oauth_cancel`). Store `put` is on demand (it carries
`x-harness.sessionId` for the frozen-toolset snapshot).

Absent `onDemand` metadata remains direct for third-party compatibility. A
component spawned after a session starts still does not mutate that session's
frozen direct array; discover/invoke is the handshake for the new capability.

### UI

The Live Components panel joins global `core.status` data with the active
session's exposure document. Tool chips use text plus color:

- `direct`: in the immutable provider tool array;
- `seen`: its schema was successfully discovered in this conversation;
- `demand`: live and non-hidden, but not exposed in this conversation;
- `internal`: hidden from the LLM.

Component liveness remains a separate status dot. The panel reloads on session
selection, catalog changes, discovery/done events, reconnect, and periodic
polling. Deleting a conversation also deletes its exposure document.

### Verification

`tests/t_discover.nim` is the end-to-end contract. It proves deterministic
projection and discovery, full-catalog retention, hidden non-disclosure,
approval and timeout preservation through invoke, the actual session-runner LLM
payload, immutable behavior across late registrations, schema persistence in
message history, and durable UI exposure metadata.

Run it alone with `make test-discover`; it is also part of `make test`.

---

## Model catalog (`models`)

The `models` component is Niffler's replaceable provider/model metadata plane.
It does not belong in core and it is not a universal inference adapter. It
answers which providers and models exist, how they are addressed, what they
support, and their limits and prices. An `llm` component still owns the actual
wire protocol, authentication flow, request transforms, and streaming.

The design borrows the useful common shape from Pi and OpenCode:

- models.dev is the broad curated baseline.
- A small embedded seed makes a first offline boot useful: deliberately tiny —
  the shipped `deepseek` provider with `deepseek-chat` and `deepseek-reasoner`
  only, so the configured default keeps working offline. Everything else
  appears once the baseline is fetched or a source/override supplies it.
- The last validated download is written atomically and retained on failure.
- Corrections and provider discovery are deterministic layers, not edits to
  the downloaded file.
- User-supplied model ids are resolved strictly; ambiguous bare ids are never
  selected by catalog order.

### Merge order

The effective catalog is rebuilt in this order:

1. `NIF_MODELS_PATH`, the cached models.dev catalog, or the embedded seed.
2. Registered `x-models-source` plugins, ascending by `priority` and then by
   `component/tool`. A larger priority therefore wins. An `x-embed-source`
   declaration is registered the same way but patches a separate embedding
   view (see "Embed model sources" below), never the chat catalog.
3. `NIF_MODELS_OVERRIDE`, always last.

Plugin and local layers are JSON Merge Patches (RFC 7396): objects merge,
arrays and scalar values replace, and `null` deletes a key. The full
models.dev shape is preserved, including fields Niffler does not yet use — so a
patch may add a whole provider, add models under an existing one, or change any
field. A provider or model that omits `id`/`name` has them filled from its map
key, and non-object entries are dropped during normalization.

The component refreshes at startup, whenever the component catalog changes (a
registration or a departure), and then on `NIF_MODELS_REFRESH_INTERVAL`
(default one hour; `0` disables the periodic tick). A models.dev download is
skipped while its cache is younger than five minutes. HTTP fetches are bounded
(16 MiB, 12 s per request), retried up to three times with 200/400 ms backoff,
failing fast on client errors, validated (a catalog with no usable model
entries is rejected, so a malformed response cannot replace the last-known-good
cache), and atomically
renamed into `var/models/api.json`. Each registered plugin source also has a
last-known-good patch named `<component>--<tool>.json` under
`var/models/sources/` (anything outside `A-Za-z0-9-_.` becomes `_`); that patch
is used when the source temporarily fails, but only while the source component
remains registered — removing the component drops its registration, status and
cached patch in one step, so a departed source cannot keep influencing the
catalog. The local override keeps its previous patch when the file is
unreadable mid-rewrite. A failed refresh is retried automatically (30s or the
configured interval, whichever is sooner) so crash reconciliation without
`reg.depart` is not stranded until the next hourly tick. `ev.sys.drain`
cancels refresh work and shuts the component down.

### Tools

| Tool | Purpose |
|---|---|
| `models_providers` | provider connection metadata and configured status, never secret values |
| `models_list` | filtered model search with capabilities, modalities, limits, and costs; models that produce embeddings are marked `embedding: true`, and `embed: true\|false` filters to just those or just chat models |
| `models_get` | exact provider/model descriptor for another component |
| `models_resolve` | strict `provider/model` or globally unique bare-id resolution |
| `models_refresh` | queue a refresh of models.dev and every live extension source: it returns immediately with the *current* provenance report plus `queued` and `force`, the work happens asynchronously (registration bursts are coalesced over 150 ms), so read `models_sources` again — or wait for `ev.models.updated` — to see the outcome; `force: true` bypasses the cache TTL |
| `models_sources` | provenance, freshness, stale fallback, and error diagnostics (plus `embedModels`, the size of the embedding view) |

All six tools are `onDemand`: they are absent from a conversation's frozen
direct toolset, so the model reaches them through `discover` + `invoke`.
Components and `cli call` address them directly by name. Nothing here is
`hidden`, so `/discover tool=models_sources` lists them.

`models_resolve` never guesses: a bare id that exists under several providers
comes back `found: false` with `matches`, and an unknown reference comes back
`found: false` with up to ten `suggestions`; a `provider/model` string whose
prefix is not a known provider id is looked up as a literal bare id, so a
typo'd provider looks like a missing model. On success the answer carries the
selected `provider`, `model`, `reference`, `configured` and the catalog
`updatedAt`.

`models_list {status: "active"}` also matches models whose status field is
absent (models.dev omits it for normal models). List results are trimmed when
they would exceed the bus payload limit, and an oversized single descriptor
errors instead of timing out on the wire. Descriptor metadata is recursively
redacted: secret-like keys (api keys, tokens, passwords, credentials,
authorization headers, private keys, cookies) never reach a caller, at
provider or model level. Argument shapes: `models_list` takes `status`,
`provider`, `query`, `embed` and `limit` (default 50, max 5000 — a provider's
live catalog can hold well over 1,000 ids; the reply is still trimmed with
`truncated: true` when it cannot fit the bus payload); `models_get` requires
`provider` + `model`; `models_providers`/`models_sources` take no arguments.
List-style results are `{models|providers, count, total}` and are trimmed with
`truncated: true` when they would exceed the bus payload limit, while one
oversized `models_get` descriptor errors instead of timing out.

Live sources: models.dev is the metadata authority (limits, pricing), but the
ids a provider actually serves come from the provider itself. Two
complementary surfaces exist — the `provider` component's `provider_models`
tool probes an endpoint on demand with a stored or explicit credential (the
connect form), and the `llm` component's hidden `llm_models_source` tool
registers as an `x-models-source` plugin (priority 150) whose patch adds the
ids each provider was observed serving. The probe behind it is one background
`GET {baseUrl}/models` per catalog-provider + base-URL key every 10 minutes
(8 s timeout; the ids live in memory only, so a restart forgets them until the
next chat, and the tool answers `no live model data yet` until a probe has
succeeded; the Codex lane is excluded because the ChatGPT backend exposes no
such route) so the whole catalog converges on what endpoints really list. Both
are best-effort: failures never affect chat or the catalog baseline.

`llm` asks `models_get` for the selected model's context window. Explicit
provider `context` and `NIF_OPENAI_CONTEXT` still win, and the existing small
fallback remains available if `models` is removed. Provider endpoints are
classified by hostname, not URL substring. Interactive clients should call the
hidden, credential-free `llm_resolve {model?}` rather than duplicating this
precedence: it reports the effective global provider, optional conversation
model override, catalog, context, each value's provenance, and `embedModel`
(empty when the resolved provider serves no embeddings), so a caller learns
the embedding capability without making a call that would fail.

### Source plugins

A model source is an ordinary component installed by `plugins`. One hidden
tool carries this registration extension:

```json
{
  "x-models-source": {"version": 1, "priority": 200},
  "x-harness": {"hidden": true}
}
```

The contract: the `x-harness.hidden` flag is convention, the `x-models-source`
extension is what registers the tool; `version` must be exactly 1 or the tool
is skipped; `priority` defaults to 100 and equal priorities are ordered by
`component/tool`. `models` discovers marked tools from `reg.publish` and from
core's full catalog snapshot, so component boot order does not matter. It calls
the tool with `{"version": 1}` and a 30 s deadline; a result without a `patch`
object counts as a failure that keeps the last-known-good patch. The result is
a JSON Merge Patch (RFC 7396):

```json
{
  "patch": {
    "openai": {
      "models": {
        "model-with-wrong-limit": {"limit": {"context": 200000}},
        "retired-model": null
      }
    }
  }
}
```

### Embed model sources

models.dev cannot discover embed models: its `modalities.output` is `["text"]`
even for `text-embedding-3-large`, so the baseline carries almost none of them.
A plugin fills that gap as **metadata, not implementation** — it declares which
embed models a provider serves, their dimensions and context window, and
nothing dispatches an inference call through it:

```json
{
  "x-embed-source": {
    "version": 1,
    "priority": 120,
    "provider": "synthetic",
    "models": [
      {"id": "hf:nomic-ai/nomic-embed-text-v1.5", "dimensions": 768, "context": 8192}
    ]
  },
  "x-harness": {"hidden": true}
}
```

The extension above is the *declaration* a component ships for humans and for
`models_sources`; the tool that carries it is called exactly like a model
source (`{version: 1}`) and answers a JSON Merge Patch over the **embedding
view**, keyed by provider:

```json
{
  "patch": {
    "synthetic": {
      "available": {
        "hf:nomic-ai/nomic-embed-text-v1.5": {"id": "hf:nomic-ai/nomic-embed-text-v1.5",
                                              "dimensions": 768, "limit": {"context": 8192}}
      }
    }
  }
}
```

That view is built per provider from (a) the provider's configured
`embedModel` — always present, even with no metadata anywhere — and (b) models
whose catalog `modalities.output` contains `embedding`, then patched by every
`x-embed-source` in priority order. It is deliberately **not** the chat
catalog: `models_list {embed: false}` proves the difference, and an embed model
never becomes a chat choice. `models_list`, `models_get` and `models_resolve`
read the view, so an embed model is discoverable next to the chat models it
belongs with, marked `embedding: true`. A departed component drops its patch
and its models in one step, exactly as a chat source does.

The trust boundary is the point: `llm` resolves a provider and posts to its
endpoint itself, so an embed call never runs through plugin code mid-request.
Metadata is a read; delegation would be a timeout budget and an authority edge
that buys nothing until a provider exists whose embeddings are neither
OpenAI-compatible nor reachable as a plain HTTP POST.

A complete worked source component — marker, tool, package layout and
verification — is in [MODEL_SOURCES.md](MODEL_SOURCES.md).

Put the source in a normal `niffler.json` package. Installation, update,
removal, process isolation, and persistence are already handled by the existing
`plugins` and core lifecycle. Removing the source component immediately removes
its patch from the effective catalog. No model-specific extension mechanism is
added to core.

### Configuration

Configuration variables (`NIF_MODELS_*`) are listed in the master
[Environment variables](#environment-variables) table above.

The cheapest way to fix or add metadata is a JSON Merge Patch file:

```json
{ "deepseek": { "models": { "deepseek-chat": { "limit": { "context": 131072 } } } } }
```

pointed at by `NIF_MODELS_OVERRIDE=/abs/path/override.json` (environment only,
so changing it means `core.kill` + `core.spawn`). It is re-read on every
rebuild, merges after all plugin patches, and `null` deletes a key. A file that
is unreadable mid-rewrite keeps the previous patch and is reported as `stale`
by `models_sources`. The plugin path above remains the durable, shareable
option.

The component only reports which credential environment names a provider uses
and whether one is set, computed at call time and attached to provider and
model results. *Configured* means: one of the provider's `env` names is set, or
the id appears as a nickname in `NIF_LLM_PROVIDERS`, or — for the shipped
`deepseek` entry — `NIF_OPENAI_API_KEY` is set. It never returns credential
values. Provider-specific
OAuth, ambient credentials, headers, request transformations, and native API
behavior belong in inference adapter components, which can be shipped or
installed as plugins independently of this catalog.

#### Verification

`make test-models` boots a private harness with a local fixture catalog and
proves registration, strict resolution, and that a built source plugin's patch
appears on spawn and disappears on removal. `make test-llm-modelpin` covers the
other direction — how the catalog is read back: it generates a catalog where a
model id is shared by several providers and buried past one `models_list` page,
then proves the `llm` component accepts the model from a provider that serves it
(including a real session turn against a fake OpenAI-compatible endpoint) and
still refuses one it does not. Against a live harness,
`./var/bin/cli call models_sources '{}'` prints provenance and
`./var/bin/cli call models_get '{"provider":"deepseek","model":"deepseek-chat"}'`
one descriptor.

---

## System prompt (`systemprompt`)

Status: **implemented** by the `systemprompt` component.

### Boundary

The system prompt is not a tool the LLM calls — it is the standing
instruction set every conversation starts under. It lives in a component,
not in core: core keeps only a minimal structural fallback, and a session
runner fetches the real constitution from `svc.systemprompt.call` once per
conversation. Replacing the constitution is a normal Niffler operation: write a
component that answers on the same subject — the subject is derived from
the component name, so it must register as `systemprompt` — `build` it,
`kill` the old one (`core.spawn` refuses a name that is already
supervised), then `spawn` yours. The swap lasts only until the next
boot, though: a component declared in `manifest.yaml` is restored
first and a stored record for the same name is skipped, so a permanent
replacement means editing `manifest.yaml`. The agent can do this to
itself.

### How it works

- **Frozen per conversation.** The resolved prompt is persisted in the
  conversation header (`systemPrompt` field) at the first turn and reused
  verbatim on every resume, in any runner process. The prompt prefix stays
  stable so providers reuse it; a component that dies or changes
  mid-conversation never rewrites a running conversation's instructions.
- **Fallback.** Component absent, slow (500 ms probe, then an 8 s budget
  when the catalog says it is registered), or broken → core's baked-in
  minimal prompt. Core never hard-depends on a component for boot.
- **Cap.** Answers are truncated at 200 KB (both sides) — the component stops
  at 200 000 bytes itself (marker `[systemprompt: truncated at 200000 bytes]`;
  core adds its own) and collects at most 16 context files. Both numbers are
  compile-time constants with no env knob: a different cap means rebuilding
  the component.
- **Agent pre-fetch.** The `agent` component requests the prompt for
  subagent children before their first turn and passes it via the session
  call's `systemPrompt` field (best effort — the runner's own fallback
  covers a missing component).
- **Size-gated review guidance.** A fresh conversation's first user message
  rides along to `svc.systemprompt.call` as the `firstMessage` argument (a
  resume reads the stored prompt verbatim, so it is not passed then). The
  default component inserts an independent-review instruction — bring in a
  second reader for the diff (`agent_spawn` a subagent that sees only the
  request and the `git diff`) and fix what it finds — when that message is at
  least 1200 characters (`NIF_REVIEW_HINT_MIN_CHARS` overrides; `<= 0`
  disables it): a long opening message is usually a requirement list, and a
  missed clause is how that work fails. It lands mid-prompt, spliced at the
  "Working on Niffler itself:" anchor of the product prompt beside the
  change-scope and verification guidance, as plain prose (no XML wrapper) —
  and it puts executable validation first — run a build, test or linter that
  exercises the change and report it in the final message — making the
  independent review the check to use only when nothing here can validate the
  change. The final message must report what the review caught, or state
  `no review: <reason>`, so a skipped review is visible instead of silent. A
  short request pays nothing.
- **Prompt slots (extension seam).** Components and plugins contribute
  fragments through the hidden `prompt_hint {slot, content, source?, key?,
  mode?}` tool: the named slots (`tool_usage`, `efficient_tools`,
  `after_instructions`) are rendered into `<prompt_slot name="…">` blocks in a
  deterministic order (by `source`, then `key`); `mode: aggregate` (default)
  keeps every contribution and `mode: singleton` keeps only the last one
  registered for that slot, while a slot with no contributions renders
  nothing. Registration is component-local state and only affects prompts
  composed *after* it — a frozen conversation is never rewritten.
  `prompt_hint` is `x-harness.hidden` too, so neither it nor `systemprompt`
  ever appears in an LLM toolset. `memory` registers the durable-memory line,
  and `goal`, `recall` and `repomap` each register ONE static sentence naming
  their levers (the objective record, history recovery and release hints, the
  workspace map) — all from their own idle seam via
  `sdk/niffler/prompthint.nim`. Only static capability text goes there: the
  goal record, memory recall block, repo map and context events enter as
  appended history, which is the legal lane for anything that moves.

### The default component's prompt assembly

1. `components/systemprompt/baseprompt.txt` — the product prompt
   (change-scope discipline, tool-selection guidance, the docs pointer),
   baked into the binary verbatim at compile time via `staticRead` — no
   substitution and no template. Editing it is
   rebuild + respawn; there is no runtime file dependency.
   The product prompt is also where the model is taught the replaced-content
   recourse: pruned tool results, spilled command output and compaction
   checkpoints are retrievable with `context_recall` by passing the ref quoted
   in the notice verbatim — weaken that sentence and every trim, spill and
   compaction notice stops being followed.
2. The repo's local context files, Pi-style, wrapped in
   `<project_context>`/`<project_instructions path="...">` tags after the
   product prompt:
   - per directory, first hit wins: `AGENTS.override.md`, `AGENTS.md`,
     `AGENTS.MD` (one primary file per directory; symlinks are followed;
     `CLAUDE.md` and `CLAUDE.MD` are not automatically loaded;
     `AGENTS.local.md` is added in addition, never as a candidate: it never
     shadows the primary file, and it is collected for every directory of the
     walk, not only lazily);
   - ancestor walk from the conversation's cwd **up to the harness root
     (inclusive)**, root first, deduplicated by file identity (device:inode —
     a symlink farm cannot inject the same file twice); nearer-to-cwd files
     appear later, so the most specific instructions are the last thing the
     model reads. A workspace **outside** the harness root walks its own
     directory only, so an unrelated `AGENTS.md` in `$HOME` never leaks into
     the prompt;
   - worktree shadow rule: when the harness root is a `git worktree` under
     the main repo, the main repo root's context file is skipped — the
     ancestor walk would otherwise apply the same logical repo scope twice;
   - lazy loading: a `read` that enters a directory *below* the harness
     root appends any newly discovered `AGENTS.override.md`/`AGENTS.md`/
     `AGENTS.MD` (+ `AGENTS.local.md`) for the
     directories on the path, each wrapped in `<lazy_project_instructions
     path="…">`, once per session — a monorepo subtree stays out of the
     frozen head until the model actually enters it.
3. A per-conversation `<workspace>` tail, appended only when the
   conversation's cwd is **not** the harness root: it names the working
   directory (relative paths resolve from it) and the harness root, so
   `docs/`, `components/` and `sdk/` resolve by absolute path from an
   out-of-root workspace. The frozen head above stays path-free either way —
   the root is a per-conversation fact, identical for every conversation on
   one machine, so provider cache prefixes still line up.

The tool is `x-harness.hidden` — it never appears in an LLM toolset; it is
infrastructure, reachable only by core and by components.

## Observation and logs

Status: **implemented** by the `observe` and `logfile` components.

### Boundary

Observe the bus, not component internals. Both components are ordinary NATS
citizens built on the SDK; core never imports them. The only core integration is
optional nats-server HTTP monitoring: when core owns the bus it allocates a
second loopback port and writes `var/nats-monitor-url` after the server is live.

Observation is an administrative capability. A bus capture can contain tool
arguments, model output, approvals, and data from every session. Niffler's
current trust model is a single trusted user/admin; do not expose the observe
service or capture directories to untrusted bus clients. Nor can it be
replicated: the ring, the probes and the component census are process-local, so
replicas would split one view into several and multiply exactly that exposure —
the manifest leaves `replicas` unset for this reason.

**Not an audit trail.** None of these components is a durable record of
decisions: `observe` keeps a bounded in-memory ring that dies with the
component, `logfile` is best-effort (at-most-once, `ev.log.>` by default),
`console` prints and forgets, and `hooks` record nothing. The only durable
artefacts of the approval gate are the client-written grant record (store
kind `approval`) and the program source core writes to
`var/approval-sources/<digest>.nim` — no request/verdict history exists.

Core's own `var/logs/core.log` does carry one bounded identity line per
registration, admission and departure — including refused arrivals — with UTC
timestamp, subject, PID, announced root (empty for legacy peers), version, name
and client flag. Fields are truncated and JSON-quoted, so an announced path or
name cannot forge a line. That is evidence of announced identity, not process
liveness or database integrity, and it is not an audit log: no prompt prefix or
conversation history changes, and no bus traffic is captured.

### `observe`: bounded live inspection

`observe` has one raw `>` subscription. It preserves the original JSON node,
including unknown envelope fields and bare registration payloads. Its
sibling `console` decodes every message: an envelope renders as
`call`/`result`/`error`/`event`, while a bare payload (a `reg.publish` /
`reg.depart` registration) renders as `event <subject>` followed by the
object itself, and a result line carries the tool it answers (shortened
envelope id; attribution from an id→tool map of the calls already rendered —
the SDK's reply envelope carries no tool name). Malformed JSON
is retained as `{raw, decodeError}` when it is valid UTF-8; arbitrary bytes use
lossless `rawBase64` instead. Oversized messages are represented by a bounded
base64 preview rather than letting one message consume the process.

The global ring is bounded by both message count and approximate wire bytes —
2 000 messages and ~16 MiB by default (`NIF_OBSERVE_RING`, clamped 1..10000;
`NIF_OBSERVE_RING_BYTES`, 64 KiB..100 MiB), with a single retained message
capped at 64 KiB (`NIF_OBSERVE_ENTRY_BYTES`, 1 KiB..1 MiB — a larger one is kept
as a base64 preview). Each targeted probe has independent count and byte bounds
— at most 2 000 entries and 2 MiB (`cap`, clamped 1..2000;
`NIF_OBSERVE_PROBE_BYTES`, 64 KiB..16 MiB) — and the number of probes is also
capped at 32 (`NIF_OBSERVE_MAX_PROBES`, 1..256), so the 33rd
`observe_listen`/`observe_trace` fails until one is removed. Stopped probes
remain queryable until `observe_remove` releases their memory.

| Tool | Use |
|---|---|
| `observe_subjects` | List the authoritative component/service view when core is reachable (a `session-<id>` component maps to `svc.session.<id>.call`), the fixed known-event set (`reg.publish`, `reg.depart`, `ev.sys.drain`, `ev.catalog.updated`, `ev.llm.token`, `ev.session.>`, the three `ev.approval.*` subjects, `svc.approval.>.request`, `ev.log.>`, `ev.models.updated`, `llm.cancel.>`), and the most frequently observed concrete subjects (top 100, `_INBOX.*` excluded); the core view is a best-effort 250 ms `catalog` request and the `*Truncated`/`dropped*` counters say when an answer is partial |
| `observe_listen` | Start a bounded capture for a token-correct NATS pattern (`*` and terminal `>`) plus optional regex; `cap` defaults to 500 and is clamped to 1..2000, and the returned `probeId` is `pr-<id>` (same for `observe_trace`) |
| `observe_trace` | Capture calls to one component and correlate result/error inbox replies by envelope id — it watches `svc.<component>.call` and the scoped `svc.<component>.<id>.call` form, `toolRegex` filters by tool name, `cap` defaults to 500 (max 2000), and each correlated reply carries `elapsedMs` from a monotonic clock |
| `observe_probes` | Inspect probe state, retained bytes, caps, and pending traces |
| `observe_stop` | Freeze a probe while retaining its entries |
| `observe_remove` | Delete a probe and release its memory |
| `observe_events` | Query a probe or the global ring, newest first, with time/kind/component/subject/regex filters; `kind` is `call|result|event|error`, `component` matches `svc.<component>.*`, `ev.log.<component>` or an envelope's own `component` field, `subject` is an exact concrete subject, and `limit` is clamped to 1..500 |
| `observe_logs` | Query recent `ev.log.*` events in memory — the ring only, for persisted history use `logfile_search`; items carry `component`, `level`, `msg` plus the emitter's `at` as `emittedAt` and `ctx` when present, and `limit` is clamped to 1..500 |
| `observe_dump` | Approval-gated export of one probe beneath `NIF_OBSERVE_CAPTURE_DIR` (the file is `<captureDir>/<probeId>.jsonl`, one JSON object per captured entry, in a directory created user-only — 0700, files 0600 — with a symlinked target refused and older captures pruned oldest-first to a byte quota and a 256-file cap; when even pruning cannot fit the dump the tool fails with `capture directory quota is exhausted`); arbitrary output paths are not accepted |
| `observe_monitor` | Read nats-server connection/subscription counts and most-subscribed patterns; approval-gated — it borrows the operator's monitoring endpoint |
| `observe_send` | Publish an event to a concrete `ev.*` or `llm.cancel.*` subject; approval-gated |
| `observe_request` | Diagnostic request/reply to a concrete `svc.*.call`; approval-gated. The request wait is clamped to 100–30000 ms (`timeoutMs`), and the tool call itself carries `x-harness.timeoutMs: 35000` |

`observe_send` cannot send call/result/error envelopes or registrations.
`observe_send`, `observe_request`, `observe_monitor`, and the
filesystem-mutating `observe_dump` carry `x-harness.approval: always`, so
an LLM path must pass core's human gate.
A client talking directly to `svc.observe.call` is already a trusted bus peer
and bypasses core policy, just as it can call any other service subject directly.
Generated captures are pruned oldest-first to a byte quota and a 256-file cap.

Trace requests expire from the pending correlation table after 60 seconds.
Probe subjects, labels, and regular expressions have fixed input limits;
oversized probe entries are dropped and counted rather than retained outside the
byte budget. Tool responses stop before the wire's approximately 64 KiB
inline-result convention and report `truncated` (or value byte metadata for a
large diagnostic reply) rather than returning unbounded data.

### `logfile`: rotating JSONL persistence

`logfile` is best-effort process-local persistence, not an audit log. Core NATS
is at-most-once: records emitted before startup or during a restart are lost.
Guaranteed replay would require an explicit JetStream design.

Default input is `ev.log.>`. One file per component name matching
`[a-z0-9-]{1,64}`, under `NIF_LOGFILE_DIR` (`$NIF_ROOT/var/logs` by default; an
absolute value is used as-is, a relative one is resolved against the harness
root):

```text
var/logs/bash.jsonl
var/logs/bash.jsonl.1
...
```

`NIF_LOGFILE_SUBJECTS` can select other subjects. Non-log traffic, including
whole-bus `>`, goes to a single `bus.jsonl`; dynamic inbox subjects therefore do
not create unbounded file descriptors or filenames. The number of component log
files is capped, and excess/spoofed component subjects also fall back to
`bus.jsonl`. Multiple configured patterns are treated as one locally filtered
union, so overlapping patterns persist each matching publication exactly once.
The list is validated at boot: a malformed or over-512-byte pattern, more than
64 unique patterns, or an empty result makes the component exit non-zero. With
several patterns the tap is `>` and matching happens locally; a single pattern
is subscribed as itself.

Every line records sink time and original wire data:

```json
{"receivedAt": 1780000000.25, "subject": "ev.log.bash", "message": {"v": 1, "id": "...", "kind": "event", "payload": {"level": "info", "msg": "..."}}}
```

Malformed UTF-8 input uses lossless `rawBase64`; textual malformed input uses
`raw` and `decodeError`. The sink opens, appends, flushes, and closes each record.
Rotation compares `current size + record size` before
renaming closed files, so exact-boundary writes cannot leave a stale file handle.
A single record larger than the configured file size is retained as the active
file and rotated before the next record. `NIF_LOGFILE_KEEP=0` retains no rotated
generation. Rotated generations are named `<file>.1` … `<file>.<KEEP>`, and
every boot deletes any generation numbered above the current
`NIF_LOGFILE_KEEP` — lowering the knob destroys history at the next start.
`.jsonl` files already on disk at boot also count against
`NIF_LOGFILE_MAX_FILES`.

`logfile_search` reads only a bounded tail from the retained files, sorts
matching records by `receivedAt` newest-first, and reports `truncated`,
`scannedBytes`, malformed line counts, and read errors. Results also have an
encoded response-byte budget. Structured log records expose `component`,
`level`, `msg`, `ctx`, and optional emitter time; raw bus records expose the
preserved message. Search never trusts an emitter-supplied timestamp for
`since`/`until` windows.
Directory enumeration is capped by `NIF_LOGFILE_DIRECTORY_ENTRIES` and reports
`directoryTruncated` when more files exist; searches still inspect the bounded
subset.

Both read tools are `onDemand` and declare no `x-harness.effect`, so the fabric
batch host schedules even a read as a write. `logfile_search` takes
`{component?, level? (debug|info|warn|error), regex? (≤1024 bytes), since?,
until? (epoch seconds, `since ≤ until`), limit? (default 100, cap 500)}`; an
invalid argument comes back as `{"error": …}` inside a *successful* result
rather than as an error envelope, and with no `timeoutMs` on the schema the call
runs under core's 120 s default deadline.

`logfile_paths` reports up to 500 retained files plus `writeErrors`,
`lastError`, `lastErrorAt`, `maxBytes`, `keep`, `subjects` and the component-file
count. Filesystem failures also go to stderr. The **log directory** is created
user-only (0700, files 0600) where the platform permits, and an active symlink
at a log path is refused.

### SDK APIs

All three SDKs expose the same observation/logging and raw-envelope APIs:

```nim
type TapHandler* = proc(c: Component, subject: string, data: string)
proc tap*(c: Component, pattern: string, handler: TapHandler): Component
proc log*(c: Component, level, msg: string, ctx: JsonNode = nil)
proc publishEnvelope*(c: Component, subject: string, env: Envelope)
proc requestEnvelope*(c: Component, subject: string, env: Envelope,
                      timeoutMs: int = 5000): Envelope
```

```go
func (c *Component) Tap(pattern string, h TapHandler) *Component
func (c *Component) Log(level, msg string, ctx any) error
func (c *Component) PublishEnvelope(subject string, env Envelope) error
func (c *Component) RequestEnvelope(subject string, env Envelope, timeout time.Duration) (Envelope, error)
```

```ts
comp.tap(pattern, handler)
comp.log(level, msg, ctx?)
comp.publishEnvelope(subject, envelope)
await comp.requestEnvelope(subject, envelope, timeoutMs?)
```

Each SDK lets NATS perform subject matching and dispatches only the handler bound
to the subscription that delivered the message. This avoids the previous
cross-product where one call could be delivered through the call, event, and tap
paths multiple times. Nim remains callback-free and thread-free; Go uses its
existing mutex and TypeScript its promise chain.
On shutdown Go drains the subscriptions (up to its bounded shutdown grace),
then stops the per-component delivery loop and waits for every running
handler so replies owed to callers are preserved — calls that were accepted
but never started are refused instead of dropped silently; TypeScript waits
for queued handlers without deadlocking a handler that explicitly closes its
own component.

#### Re-attaching after a bus outage

The NATS client reconnects transparently to the same URL, but a bus that stays
down past its reconnect budget — or a harness restarted on a new port — used to
leave a component **alive but deaf**: its subscriptions never delivered again,
no `reg.depart` was sent, and the catalog kept advertising tools nothing could
reach, so recovery meant killing the process. The Nim, Go and TypeScript SDKs
now watch connection health (a flush probe every 2 s; TypeScript uses a
periodic `flush()`) and, once the connection has been unhealthy for
`NIF_RECONNECT_GRACE_S` (default 180 s, deliberately above the client's own
patience), **re-attach**: re-resolve the bus URL (`NIF_NATS_URL`,
then this root's `var/nats-url` — never a well-known-port guess), validate
every candidate against the core's advertised root before any subscription
exists (the same rule as the first connection), redial (with exponential
backoff in Nim and TypeScript; Go keeps retrying discovery on its health tick
when a candidate is refused), rebuild every subscription (call, event and tap)
and re-publish `reg.publish` — no process restart. A refused candidate is
skipped and retried, never subscribed; a component whose bus is gone fails
explicitly as "nowhere to go" instead of migrating onto whatever harness
answers the well-known port.

A component that deferred its announce (the Go SDK's `DeferAnnounce`, e.g.
`mcp-bridge`) must re-publish its own contract on the fresh connection, since
it may have drifted while disconnected; register it with `onReattached`
(`OnReattached` in Go, `onReattached` in TypeScript). Ordinary components need
no hook — the re-attach already re-announced their frozen contract.

```nim
proc onReattached*(c: Component, handler: ReattachedHandler): Component
```

```go
func (c *Component) OnReattached(h func(*Component)) *Component
```

```ts
onReattached(handler: (c: Component) => void | Promise<void>): this
```

The re-attach above fires only after the grace elapses. A Go client that must
reconcile durable state after *any* recovered connection — a short NATS
reconnect included, e.g. re-scanning the activity feed — registers
`OnReconnected`: it runs outside component locks, its initial `Connect` does
not call it, and duplicate recovery hints are harmless.

```go
func (c *Component) OnReconnected(h func(*Component)) *Component
```

#### Idle work (`onIdle`)

All three SDKs expose the same *idle seam* — a callback for work that no request
can carry (reaping background children, health probes, cache refreshes).
`components/processes` uses it to notice a background child's exit without
anyone polling, which is what makes its exit notice possible.

```nim
proc onIdle*(c: Component, intervalMs: int, handler: IdleHandler): Component
```

```go
func (c *Component) OnIdle(interval time.Duration, handler func(*Component)) *Component
```

```ts
comp.onIdle(intervalMs, handler)
```

The API is mirrored; the *execution model* is each runtime's, so the contract is
stated per SDK:

| SDK | runs on | exclusion |
|---|---|---|
| Nim | the pump loop, between passes | never while a handler runs — that loop is serialized |
| Go | its own ticker goroutine | takes the serial handler lock; `ToolConcurrent` handlers hold only the read lock, so it may overlap those |
| TS | the promise chain, like every handler | never interleaves with another handler |

Common to all three: register before connect/run, one handler per component (a
second registration replaces the first), the interval is floored at 10ms, the
timer starts with the connection and stops at close, and a panicking idle
handler is logged, never fatal. Prefer it to a component thread whenever
“every N seconds” is all you need.

Nim's arbitrary-envelope request helper pumps raw tap subscriptions and serves
queued calls re-entrantly while it waits (bounded by `maxReentrantDepth`, and
suppressed inside `withExclusive`), so handlers stack on one thread rather than
remaining non-nested. An observer can timestamp the target request and reply
during an `observe_request`. Trace durations and expiry use a monotonic clock;
displayed `at` values remain wall-clock epoch seconds.

Structured logs publish an event on the exact subject `ev.log.<component>` with
`{component, level, msg, ctx?, at}`. Levels are `debug`, `info`, `warn`, and
`error`. `NIF_LOG_LEVEL` defaults to `info` and suppresses lower levels before
publication in every SDK. Invalid emitted levels fail; an invalid threshold
falls back to `info`.

Core's `--log=<level>` flag (`debug`, `info`, `warn`, `error`) sets
`NIF_LOG_LEVEL` for core and every component it spawns — children inherit
core's environment — so `niffler --log=debug` turns on the per-call timing
lines that explain a turn's wall time: the `llm` component's
`chat timing pre/setup/post/total`, core's `dispatch <tool> wait=` and the
runner's `session: llm call dur=`. The `llm` line lands in
`var/logs/llm.jsonl`; dispatch timing goes to the dispatching process's
`.log`, and session timing goes to `var/logs/session-<id>.log`
(see `bench/README.md`, "Model-call overhead").

#### A component died mid-call

A tool call whose component loses its last live replica is completed with
`[component-exited] <comp> died while '<tool>' was in flight — the call was
lost with it. The conversation is intact: once <comp> re-registers, retry the
call.` It arrives within a couple of seconds, not after the tool's cap, and it
is a different thing from a timeout: the work stopped because the process
died. Retry once the component is back (the supervisor restarts an
`on-failure` child on its own). A component that is merely slow, or a replica
group that still has a live member, keeps its full timeout — presence, never a
timer, is the signal.

### Monitoring

When core spawns nats-server it uses distinct loopback client and HTTP ports,
then writes (the binary is always the built component `var/bin/nats-server`
from `components/nats` — there is no PATH fallback; a missing one is a loud
"run `make build`"):

```text
var/nats-url
var/nats-monitor-url
```

The monitor discovery file is written only after the client connection succeeds.
NATS allocates the ports itself: core passes `--ports_file_dir <tmp>` and
reads the client and monitoring ports back from the `*.ports` file it writes
(a bounded 4 s wait), so concurrent harnesses cannot win a bind-close-start
race. Core passes the home port when it is free and `-1` (a random port) when
it starts an isolated bus.
A reused or remote bus has no discoverable HTTP endpoint; configure
`NIF_OBSERVE_MONITOR_URL` explicitly. `NIF_NATS_SPAWN=1` forces an isolated
core-owned bus on a random port (primarily for tests and diagnostics) —
never 4222; an explicit `NIF_NATS_URL` in the environment wins.

#### A spawned bus is supervised

A bus core **spawned** is a supervised resource. Core's idle loop checks it on
every pass; if it dies (OOM killer, a stray `pkill -f nats-server`, a crash)
core respawns it **on the same client port** and rewrites `var/nats-url`,
`var/nats-monitor-url` and `var/nats-pid`. The same port matters: every child
inherited a pinned `NIF_NATS_URL` from core's environment, and all three SDKs
re-attach to exactly that address, so a respawn on a new port would strand
them. Three failed attempts end core with a non-zero exit and a legible reason
rather than leaving a harness nothing can reach.

A bus core **attached to** — an explicit `NIF_NATS_URL`, a remote gateway, a
bus it found already running — is never respawned: it is not ours to restart.
Shutdown disables the watcher before stopping the bus, so a normal exit never
starts one nobody will stop (`var/nats-pid` is removed as before).

#### Command provenance

A command run through `bash` inside a live turn can see what drove it, exported
into the child's environment (issue #101):

| variable | value |
|---|---|
| `NIF_SESSION_ID` | the conversation id the command was dispatched for |
| `NIF_MODEL` | the model the turn actually resolved and used |
| `NIF_PROVIDER` | that model's provider |
| `NIF_REASONING_LEVEL` | the turn's thinking effort, when one is set |

The values come from the runner's *resolved* turn identity, so
`env | grep NIF_` in a command is truthful, and a script can call back into the
harness (`cli call ...`) or tag its output with its own provenance without the
model pasting an id into the command string. A value the turn never resolved is
absent rather than empty, and a direct `cli call bash ...` — which is not inside
a turn — gets none of them. They are child-process environment only: nothing
enters the system prompt, a tool schema or the cached request prefix.

A request carries a whole conversation, so the bundled bus is started with
`max_payload: 8388608` (8 MiB — about 2M tokens of JSON; above that
nats-server only warns): the bundled `var/bin/nats-server` takes it as an
extra flag. When core attaches to a bus it did not spawn, it reads the server's
real cap and warns at boot when it is below 8 MiB — such a bus rejects a large
reply at publish time and the caller waits out its full timeout, which looks
like a component hang rather than a bus limit.

`observe_monitor` reads `/subsz` and `/connz` with a fresh HTTP client for each
request. It reports whether subscription detail was truncated; `mostSubscribed`
means subscriber density, not message throughput.

All `NIF_OBSERVE_*`, `NIF_LOGFILE_*` and `NIF_LOG_LEVEL` variables are
listed in the master [Environment variables](#environment-variables) table above.

All bounds are validated at startup; invalid configuration exits non-zero
rather than silently substituting a default.

### Verification

`tests/t_observe.nim` covers exact-once taps, wildcard boundaries, registration
capture, cap/byte eviction, monotonic trace correlation during diagnostic
requests, malformed-call replies, timeout behavior, embedded-NUL and
invalid-UTF-8 raw data, response bounds, approval metadata, quota-pruned safe
dumps, monitor discovery, and invalid configuration.

`tests/t_logfile.nim` covers SDK log filtering, newest-first queries, time/regex
filters, encoded response and actual disk-read bounds, exact-once overlapping
subject patterns, closed-file rotation, zero retention, embedded-NUL whole-bus
preservation, bounded path listings, sink health, and invalid configuration.
Both tests use isolated temporary output directories and are part of `make test`.
## Fabric and subagents

The `fabric` component adds programmable tool calling: the model writes a
Nim program that drives Niffler tools itself, and only the program's
`finish()` value enters the conversation. The `agent` component turns
sessions into subagents. The full design and threat model:
[research/FABRIC.md](research/FABRIC.md) (the external review that shaped it:
[research/FABRIC_FEEDBACK.md](research/FABRIC_FEEDBACK.md)). User-facing
guide with nudge phrasing and worked examples:
[FABRIC_GUIDE.md](FABRIC_GUIDE.md).

| Tool | What it does |
|---|---|
| `fabric {code | name, tools?, strings?, timeoutMs?, maxCalls?}` | Run one LLM-written Nim program: `var/bin/fabric-exec` compiles it into a private process (no embedded VM; an identical program is cached in `var/fabric-cache`, self-bounded at 64 entries / 128 MB, evicting least-recently-stored). `code` is inline program source; `name` runs a stored program from the model-curated `fabricprog` library instead. With `tools`, selected schemas are pinned and generate compile-time-checked `tools.<name>(...)` wrappers; allowlisted `callTool` remains the fallback. Only `finish(value)` reaches the conversation. Approved native code is bash-class trust, not a sandbox. Budgets: `maxCalls` defaults to 200 (max 1000) and `timeoutMs` to 240 s (hard cap 300 s, also clamped to the caller's remaining session deadline); every nested call inherits the run's remaining time, and oversized `finish()` values spill to `var/fabric-artifacts/<run>.json` ([FABRIC_GUIDE.md](FABRIC_GUIDE.md), "Budgets and limits"). |
| `fabric_help {topic?}` | Read the Fabric guest reference and worked-example sources from inside the component; an empty `topic` returns the reference plus the example index, a topic returns that program. Discover-only: reach it through `discover` + `invoke` when you are about to write a program, so you never have to locate component files. |
| `agent_run {task, session?, close?, fork?, model?, modelTier?, thinking?, tools?, maxRounds?, maxCalls?, maxTokens?, timeoutMs?}` | Run a task in a subagent session and return its final reply. Without `session` it starts a **fresh** child (own runner, own loop): its `model`/`modelTier`/`thinking`/`tools`/budgets come from this call and freeze at its first turn, exactly as a continuation's were. With `session` (a previously returned `sessionId`) it gives that **existing child another turn** — its conversation, model, thinking, tools and budgets are frozen at its first turn, so the caller's model/thinking/tools/budget arguments are ignored and the result reports the child's `effective` controls; the child must belong to this conversation, must not be closed, and must not be mid-turn (that refuses with `code: "busy"` — use `agent_spawn` to queue instead). Optional per-job budgets on fresh runs: `maxRounds` (tool rounds per turn, 1–`NIF_MAX_TURN_ROUNDS`), `maxCalls` (total tool dispatches, 1-500), `maxTokens` (cumulative tokens) — exhaustion ends the turn as a budget-exhausted failure. `model` is an exact id, while `modelTier` (`weak`/`medium`/`strong`) resolves through `NIF_AGENT_MODEL_*` and is clamped to the parent's tier — the two are mutually exclusive. `close: true` retires the child after this turn (nothing is deleted; later continuations refuse). |
| `agent_spawn {task, session?, close?, fork?, model?, modelTier?, thinking?, tools?, maxRounds?, maxCalls?, maxTokens?, timeoutMs?}` | Start the same kind of task in the background; returns `{jobId, sessionId}` immediately. Without `session` it starts a fresh child; with `session` it **queues** another turn for an existing child (same frozen-controls rules as `agent_run`, but a mid-turn child is fine — the turn runs next; only the lineage parent may continue). `close: true` retires the child after the queued/background turn settles. `timeoutMs` is the job budget: once exceeded the job is cancelled (agent_stop semantics) the next time it is observed. |
| `agent_status {jobId}` | Non-blocking durable job lookup (running/done/failed/stopped + reply or error, plus the adjudicated completion-claim `check`/`falseCompletions` when applicable). |
| `agent_wait {jobId, timeoutMs?}` | Block until a background job is terminal; late waits read the durable record. |
| `agent_stop {jobId}` | Cancel a running job for real: the child's LLM request is aborted, its turn ends promptly, and an in-flight bash command is killed (whole process tree). The terminal record says "stopped". |
| `agent_steer {session_id, message}` | Inject a message into a running background job's turn (drained between LLM rounds). |
| `agent_ask {session, question, timeoutMs?}` | Ask a child a question and get its answer. An idle child answers directly — this is an ordinary continuation (`timeoutMs` bounds the wait, default 300 s) — while a **mid-turn** child cannot start a second turn, so the question is queued as parent mail and arrives with its next continuation (the result says `queued: true`, `deliveredVia: "next-turn"`). The same lineage authorization as `agent_run` applies: unknown, foreign and closed children refuse. Approval-gated. |
| `agent_list {scope?}` | The caller's subagent roster, derived from the durable lineage: one row per child with its `sessionId`, `jobId`, `task`, and a residency-based `status` — `running` (working now), `idle` (resident between turns), `ready` (storage only; **resumable, not finished**). `scope: "descendants"` walks the whole tree below you, while the default `children` is the depth-1 view; real nesting exists once `NIF_AGENT_MAX_DEPTH` is raised above 1. You are told when a child settles, so this is for orientation, not polling. |
| `agent_notices {session?, peek?, ack?}` | List this conversation's pending subagent **settlement notices** — one entry per background child that finished, was stopped, or failed, each carrying its `noticeId`. Reading never consumes: `ack: <noticeId>` retires one notice, and the turn drain sends that ack itself only after the transcript append committed (a publish the runner never folded therefore cannot lose a notice). `peek` is accepted for compatibility. |

### Settlement notices

A background child that reaches a terminal state tells its **parent
conversation**, not just the UI (`ev.agent.done` is observe-only). The notice
is a durable `agentnotice` record written before any delivery is attempted,
and it is a *pointer*, not the reply:

- while the parent's turn is running, the notice is folded in immediately
  (steer lane) as a structurally marked user message; the would-stop point
  drains notices too, so a turn cannot close over a child that finished
  during its last step (`NIF_AGENT_NOTICE_HOLD=0` disables only that hold);
- otherwise the parent is **woken**: the agent component starts a turn whose
  only job is folding the pending notices in, so the settlement is visible
  without the human asking. Wakes are bounded by `NIF_AGENT_WAKES` (default 3
  consecutive wake turns; the human's next message resets the budget, `0`
  disables waking). A declined wake persists nothing, and the parent's next
  turn pulls every pending notice at the top of the turn (pull lane) — so the
  model never has to poll;
- either way the notice carries a bounded `summary`, `replyBytes` (the
  untruncated length) and `fullReplyIn: "agent_status"`, because the full
  reply is already durable in the `agentjob` record and one call away;
- the settlement also **adjudicates completion claims**: before delivery the
  `agent` component checks a reply's "ran the tests" / "wrote that file"
  statements against the durable receipts the host kept (`toolreceipt`), and
  when a claim is checkable adds `check` (rendered `corroborated` /
  `contradicted` / `unverified` with any downgrade), `checkCounts`
  (`contradicted`, `checked`) and — only when a receipt refuted a claim —
  `falseCompletions`. The verdict precedes the prose, so a parent that reads
  only the summary already knows what did not check out; it is written onto the
  terminal `agentjob` record in the same write as the status, so a poller never
  sees a settled job without its check, and `agent_status` re-derives it on
  demand when absent. A verdict only **downgrades** — it never turns a
  settlement into a failure — and a prose-only or advisory child carries no
  check (see
  [WIRE.md](WIRE.md#completion-claims-toolreceipt-false_completions)).

A publish is an attempt, not a delivery: both lanes only read the durable
record, and it is retired by an ack the runner sends **after** the append
committed (`ackedAt`). A turn cut off between the publish and the append, or a
mid-turn publish the runner never folded, leaves the notice pending — the
parent's next turn folds it, exactly once (deduplicated against the
transcript, including history compaction removed from the projection).

Notices are best-effort: an unreachable store or agent component costs a
notice, never a turn.

### Continuation (sessions with memory)

Both drivers take `session`: a previously returned `sessionId` gives that
child another turn instead of minting a fresh one. The child keeps its
conversation — send only the new task. Authorization is the durable lineage
relation (`sessionmeta.parent`), so only the child's own parent conversation
can continue it, and every failure refuses explicitly: unknown session, root
conversation, foreign child, closed child and an unreachable store all
return distinct errors rather than silently starting a fresh child.

The two drivers differ exactly where their promises differ:

- `agent_run {session}` promises a result **now**, so a mid-turn child is
  refused (`code: "busy"`, naming `agent_spawn`/`agent_wait`/`agent_status`);
- `agent_spawn {session}` promises the work **happens**, so it queues —
  the child's runner serializes turns and runs the queued one next.

Continuation is append-only history: the follow-up task is persisted as the
next user message (no preamble, no system prompt), so the child's cached
prefix survives. Each turn advances the child's activation ledger
(`sessionmeta.activations`, with `firstActivationAt`), and background
continuations stamp `continued`/`activation` on their `agentjob` record.
`close: true` retires a child after its turn (`sessionmeta.closed`) — the
record and transcript survive; only further continuation refuses.

### Delegation depth

`NIF_AGENT_MAX_DEPTH` (default **1**) caps how deep delegation may nest,
evaluated by walking `sessionmeta.parent` links at dispatch time. `0`
forbids delegation entirely. The spawn tools stay visible at the cap: a
denied start returns an error naming the limit and the caller's depth, so
the model learns why. Raising it above 1 is a deliberate act — a child's
synchronous `agent_run` is served re-entrantly by the agent component
(see WIRE.md "Delegation depth"), and `agent_spawn` from a child needs no
re-entrancy at all (background jobs never hold the pump).

### Fork (a child that has read the discussion)

`fork: true | {"lastK": n} | {"maxChars": n}` — on **fresh spawns only** (a
fork is a birth, not a continuation; `fork` + `session` is refused) — seeds
the child's message log with this conversation's **completed turns** before
its first request, so the child has *read* the discussion instead of being
told about it. The result and `session_info` carry the provenance
(`{source, uptoId, copied}`).

- **The cut is balanced and contiguous-from-0**: it lands on completed-turn
  boundaries only — never mid-tool-round — and the seed is the longest
  transcript prefix that replays as a valid provider message list (every
  `tool_calls` answered by its tool records, no orphaned tool records). An
  in-flight turn at the tail is excluded; a crash left dangling mid-history
  truncates the fork there (fail-closed beats copying an unbalanced prefix).
- **Budgets cut on turn boundaries** and a selection that drops everything
  fails closed — an empty child would look like success while being wrong.
- **What is not copied**: per-message `usage` meters (the child's accounting
  is its own), `summary`/`error` role records (a summary is a derivation of
  records that are copied raw; error records are the parent's audit), the
  toolset snapshot (`<session>:tools`), and the header's control fields —
  a fork is a birth: the caller's `tools`/`maxRounds`/… arguments freeze the
  child's controls from this call, never the parent's.
- **Born cold**: the child's first request replays the inherited history
  uncached; warm from the second turn. That is the price of *judgment*
  inheritance, and the right trade only when the preamble would otherwise
  have to narrate the context. Bulk transfer with no judgment needed is
  what `fabric` is for.

### Fabric (programmable tool calling)

- **Governance, not sandbox**: the guest is in bash's trust class — the human
  approves the program once (`x-harness.approval: always`). Every nested call
  crosses the session nested-call proxy (`svc.session.<id>.tool`), re-entering
  the single dispatch gate (approval, complete schema validation, deadline).
  The executor child holds no NATS connection, no credentials and no
  inherited `NIF_*` environment: it sees only `PATH`, a scratch
  `HOME`/`TMPDIR` and the cache path.
- **Approval manifests**: program approvals show a source digest, the full
  program under `var/approval-sources/<digest>.nim` (mode 0600), the selected
  tools, and the declared budgets. Persisted auto-approve is keyed by
  `fabric:<digest>` — approving one program never covers a different one.
- **Guards**: proxy rejects hidden tools and internal/recursive surfaces
  (`fabric`, `agent`, `chat`, `session`, `invoke`, `session_prepare`); a
  per-turn lease expires stale requests; in typed mode each call is checked
  against the pinned component fingerprint, so a component replaced mid-run
  fails with `catalog-changed` instead of calling a drifted tool; `maxCalls`
  budgets calls;
  `x-harness.noSpawn` denies subagent spawns from subagents at dispatch time.
- **Effect-aware batching**: `batch()` keeps at most 4 calls on the bus at once. Each tool is classified by `x-harness.effect` (anything undeclared counts as a write); reads may fill the cap together, writes are globally exclusive, not per target.
- **Context economy**: intermediate results never enter the conversation;
  oversized `finish()` values spill to `var/fabric-artifacts/<run>.json`
  (mode 0600) and the tool result points at the path.
- **Guest API**: `import fabricguest` gives the structured `call(tool, JsonNode) ->
  JsonNode`, `batch`, `finish(JsonNode)`, `log`/`logg`, `stringArg`/`inputs`
  (plus the legacy `callTool`/`j*` string helpers). `fabricmeta.nim` turns
  pinned runtime schemas into input-typed wrappers; results are `JsonNode`
  unless the tool declares a scalar `outputSchema`. The `fabric_help` tool
  returns the reference and example sources from inside the component,
  without locating files. Worked examples: `components/fabric/examples/`.
- **When to use what**: direct loop for judgment-per-step work; `fabric` for
  mechanical known-shape orchestration; `agent_run` for exploratory subtasks
  that need their own context; hybrid programs may call `agent_run`.

## Expert advisory peer (`expert`)

The `expert` component is a non-interactive advisory peer (design:
[research/EXPERT.md](research/EXPERT.md) — §2 knowledge prefix, §4 scheduling,
§5 judgment contract, §6 turn-bound advice, §8 cost and observability). It follows one or more working
sessions concurrently — armed explicitly with `expert_follow {session_id}`
(approval-gated, off by default, and on demand: arm it with `discover` +
`invoke`, or from a shell with `./var/bin/cli call expert_follow
'{"session_id": "conv-…"}'`) or, when the opt-in automatic following below is
enabled, for eligible root conversations; otherwise the component is inert —
watches each followed session's
`ev.session.<id>.*` events (toolcall start/done — the judgment trigger — turn
start/done, assistant text, the reasoning tail of token deltas, and a
context-pressure trip at 80 % of the window) into a bounded per-session
in-memory current-turn frame that is cleared at turn done, so no evidence ever
crosses a turn, and asks an LLM judge (a stateless hidden-`chat` call: fixed
cache-stable knowledge prefix — sized from `llm.llm_resolve` to 80 % of the
judge's window minus an 8 000-token reserve for the observation and the verdict,
and cached per follow — plus one ephemeral observation, no tools) whether
the evidence warrants a steer. Only high-confidence steers naming live,
non-hidden tools are delivered, and only if the gates hold: the steer carries a
non-empty `tools` list and a non-empty message within the `MaxMessage` cap, each
name is normalized (backticks stripped, `component.tool` reduced to the tool),
must be visible to that session, must appear in the message text, and at least
one of them must be a tool the worker is not already using in this turn — a
steer naming only tools already in the frame is read as silence, not as a change
of tool. Delivery is through the turn-bound
`svc.session.<id>.advise` request/reply surface: the runner accepts advice
only while that exact turn is still running — late advice is rejected
(`stale-turn`/`no-active-turn`, plus `wrong-session`, `empty` and `duplicate`
for an exact repeat of the last advice, and `advisory-limit` once the turn has
one), never queued into the next turn. Accepted
advice is folded as a marked user message (`[Niffler advisor: expert] ...`),
persisted, and announced on `ev.session.<id>.advice`. The judge lane itself stays
global: one judgment in flight, shared cooldown, per-session latest-state
coalescing. Every parsed judgment — silence included — is published as an
`ev.log.expert` line (action, reason, message), which is how an operator answers
"why was it silent?". The published numbers: at most 2 judgments per turn
(`MaxJudgmentsPerTurn`) with at least 8 s between them (`EvalCooldownMs`); the
frame keeps 8 recent tool activities (`MaxActivities`), clips each field at
400 chars (`MaxField`), keeps a 2 000-char reasoning tail (`MaxReasoningTail`)
and caps an advisory message at 1 200 chars (`MaxMessage`). The judge call
itself is capped at 1 536 output tokens (`JudgeMaxOutputTokens`), asks for
`reasoning_effort: "low"` (`JudgeReasoningEffort`) and times out after 120 s
(`ChatTimeoutMs`) — all three are compile-time constants, so changing one means
editing `components/expert/main.nim` and rebuilding. The token cap is
best-effort: a gateway may ignore it.

| Tool | What it does |
|---|---|
| `expert_follow {session_id, model?, provider?}` | Follow a session (multi-target: each followed session keeps its own frame, knowledge prefix, judgment budget and per-follow metrics); re-following resets its frame. Both a `model` and a `provider` are required for the judgment calls: the arguments pin a per-follow override, otherwise the CURRENT `expert.follow` judge settings apply — resolved at each judgment, so editing the settings fixes an already-followed session without re-following. Without either, the follow is refused with `code: judge-unconfigured` — the judge never falls back to whatever provider is active. An explicit follow clears a prior human opt-out. Approval-gated. |
| `expert_unfollow {session_id?}` | With `session_id`: drop that follow. Without: drop all follows and discard their frames. |
| `expert_reload` | Rebuild the knowledge prefix of every followed session from the live catalog (new cache epoch). |
| `expert_status {session_id?}` | With `session_id`: that follow's frame, knowledge version, effective judge (`model`/`provider`) and its per-follow override (`overrideModel`/`overrideProvider`), per-session counters (judgments, silences, steers, accepted, rejected, staleDrops, errors), the prefix diagnostics (`liveTools`, `skills`, `prefixChars`, `prefixBudgetTokens`) and judge token totals (`tokens {prompt, cached, completion}`). Without: followed targets plus lifetime diagnostics (the same counters and token totals, lifetime). |

**From the terminal (`/expert`).** niffler-tui exposes the same controls as a
built-in command: `/expert on` arms a follow for the shown conversation
(`expert_follow`, approval-gated), `/expert off` stops it (a durable opt-out
automatic following respects), `/expert auto on|off` flips the harness-wide
`expert.follow` setting (the same domain `/config expert.follow` edits: judge
model/provider, `minToolCalls`, `maxFollows`, `skipPrefixes`), `/expert config`
opens that settings editor, and a bare `/expert` (or `/expert status`) prints
whether this conversation is followed, the auto setting, the judge model and
the counters. While the peer watches a conversation the TUI header shows an
`expert:auto` / `expert:following` chip and the activity note reports a steer.

**Automatic following (`expert.follow`).** The peer can arm itself: the
declared `expert.follow` domain (`expert_config`, `config_list`/`config_patch`)
has `auto` (default `false`, also `NIF_EXPERT_AUTO=1`), `judgeModel` and
`judgeProvider` (BOTH required — there is no shared default judge because the
expert can follow several conversations with different models, and the
harness's active provider is a different backend entirely), `minToolCalls`
(default 4), `maxFollows` (default 3) and `skipPrefixes`
(default `bench-,test-`). Turning `auto` on (or clearing either judge field
while it is on) is refused by the owner with `code: judge-unconfigured`. With `auto` on, a conversation is followed only when
it is a **root** conversation (no sessionmeta parent — subagents are skipped),
already engaged (at least `minToolCalls` tool calls across at least two turns),
not matched by `skipPrefixes`, not opted out by a human `expert_unfollow` (the
opt-out is durable, store kind `expert-optout`), and under the `maxFollows`
cap. Every follow/unfollow/steer emits `ev.expert.follow` /
`ev.expert.unfollow` / `ev.expert.steer` (`{sessionId, auto, reason, …}`), so a
client can show the peer kicked in — niffler-tui renders a header chip and
an activity note for it.

**Knowledge.** The prefix carries (bounded to 80 % of the judge's context, tool
descriptions clipped first) the judgment policy, every **bundled** skill
(`skills.skill_list {source: "bundled"}` then `skill_load`; a project/home
skill shadowing a name is refused by source), an index of every available skill
(any source) so the judge can recommend `skill_load`, the installed plugin
packages and the installable plugin catalog (`plugin_search {}` — so a task in
a known domain can be pointed at its package, e.g. niffler-orx for an ORX
game), every component's own one-line description (`reg.publish description`,
shown by `discover` and matched by its query), every visible tool's
description, and the observed session's own exposure and allowlist.

The component's own configuration is the declared `expert.follow` domain
(`expert_config`; edit it with `config_list`/`config_patch`, `/config
expert.follow` or `/expert config`): `auto`, `judgeModel`, `judgeProvider`,
`minToolCalls`, `maxFollows` and `skipPrefixes`, each with a `NIF_EXPERT_*`
environment-variable fallback (`NIF_EXPERT_AUTO`, `NIF_EXPERT_JUDGE_MODEL`,
`NIF_EXPERT_JUDGE_PROVIDER`, `NIF_EXPERT_MIN_TOOL_CALLS`,
`NIF_EXPERT_MAX_FOLLOWS`, `NIF_EXPERT_SKIP_PREFIXES`). `NIF_LOG_LEVEL` only
decides whether its own `ev.log.expert` lines are visible.

Design invariants: the working session never waits for the expert
(best-effort, cooldown, latest-state coalescing); no growing expert
transcript (every judgment is stateless) and nothing durable in the component
itself — frames, prefixes and counters live in the process, so a restart drops
every follow and re-arming is explicit; the only stored artifact of an accepted
steer is the folded message record in the followed conversation); fail closed
(any parse/validation/
transport error is silence); the expert never acts — it only suggests, and
approval-gated work stays with the working session's human gate.

The knowledge prefix holds the component's own judgment policy and the
knowledge described above, then the observed session's own tool view: its
frozen direct exposure and tool allowlist (read from `core.prompt_preview`)
plus the on-demand tools it could `discover`. Never the global LLM toolset —
that would overstate what an older or allowlisted session can actually call.

## Advisory discovery (`jev`) and the Von launcher

The `jev` component is an opt-in experimental spike (design and honest limits:
[docs/research/JEV-SPIKE.md](research/JEV-SPIKE.md)): a thin, replaceable
advisor over a small candidate list, backed by a local decision model. It is
three on-demand, read-effect tools:

- `jev_recommend {task, query, kind: "tools"|"skills"}` — the usable one-call
  path: fetch a fresh shortlist from `core.discover` (on-demand hints) or
  `skill_list`, then ask the backend which entry fits. The query must be
  narrow and nonempty (1–24 candidates; an oversized set refuses rather than
  truncating, and an empty list or empty suggestion is a valid answer).
- `jev_suggest {task, candidates}` — for callers with their own 1–24 item
  shortlist; pairs a `noul` (does any capability help?) with a `choice` in one
  request.
- `jev_decide {state, questions}` — raw typed System One questions
  (`noul`/`choice`/`score`), bounded state, no side effects.

They are **advisory only**. They load no schemas, load no skills, invoke
nothing, grant no permission, and report an uncalibrated experimental signal —
never policy, never an approval gate. Dispatch and approvals remain the only
execution path, so the answer must be confirmed with `discover` + `invoke` (or
`skill_load`) before acting. A backend outage is a fail-open result: continue
with ordinary discovery. The endpoint is local-only by construction
(`NIF_JEV_URL` must be a loopback `/v1/systemone` URL without redirects),
because decision inputs carry private repo context — never pass secrets or
file contents in `task`.

The recommended integration is a **fabric program**, not the direct loop: the
candidate shortlist and the raw answers stay in the guest and only the
verified outcome enters the conversation. `components/fabric/examples/
advisory-ranking.nim` is the runnable shape (advisor → verify → lexical
fallback in the same program, so a missing decision model never decides
whether discovery happens at all); `fabric_help {topic: "advisory-ranking"}`
returns its source.

**Shadow experiment.** To gather evidence without asking anyone, `jev` also
judges every turn start in the background (on by default; `NIF_JEV_SHADOW=0`
disables): one observation of the installed skill list and one of the
discoverable on-demand tools, using the turn's request (capped at 2,000 bytes)
and — unless `NIF_JEV_SHADOW_TOOL_QUERY` is set — a lexical query derived from
its longest word. Each candidate set is capped at 24; oversized sets are
recorded as `no-candidates`, never truncated. Nothing is surfaced to the
model, no transcript is touched, and the conversation's frozen prefix is
unaffected (the only prompt-cache effect of the whole component is
append-only tool history when the tools are explicitly invoked). Results land
in store kind `jevshadow` (`<sessionId>:<turnId>:<kind>`, joinable with the
transcript) carrying the candidate snapshot, raw answers, `elapsedMs`/
`queueMs`, the terminal `status` (`done`, `error`, `no-candidates`, `pending`
while in flight, `stale` when the turn closed first) and `turnClosed`; the
judge runs as a separate PDEATHSIG subprocess (12 s hard limit, one at a time,
bounded queue) so the NATS pump stays responsive. An **absent backend is the
stock-install default, not experiment data**: the in-flight marker is deleted,
a single `ev.log.jev` warning marks the outage, and further judgments pause for
a 60 s cooldown that retries silently — so shadow resumes on its own once a
backend answers. Records contain the task text — treat them as sensitive.

**Starting the backend.** [Von](https://github.com/wfzyx/von) is a separate
Python runtime, deliberately outside `make build`:

```bash
make install-jev   # idempotent: uv venv var/jev-venv + von-sdk (~5.4 GB)
make von-up        # enable the supervised launcher (persisted spawn record)
make von-down      # disable again (stops it, deletes the record)
```

`make install-jev` is never part of `make setup` (the size and optionality are
why). `von` is **not in the manifest** — enabling is a persisted `core.spawn`
record, exactly like a plugin, so the supervisor manages the launcher like any
component (PDEATHSIG, restart policy, drain) and a stock harness never pays for
the runtime. The launcher starts the venv binary as a kernel-cleaned child
(`setpriv --pdeathsig`, the supervisor's own wrapper), adopts a Von already
answering at the endpoint instead of double-starting it, and re-checks for a
later `make install-jev` on the idle seam. Ask it what is going on with
`von_status`: `starting` (Von loading weights — the first serve downloads the
model and took ~115 s in CPU trials, so poll before relying on `jev`),
`serving` (the endpoint answers), `absent` (venv binary missing) or `failed`
(child exited; capped backoff). The status is a claim about the launcher's own
view — the real probe is a `jev` call. Because the launcher is a normal spawn
record, the LLM can also
enable it mid-conversation: `discover` + `invoke spawn {name: "von",
arguments…}` — approval-gated, like every `spawn`.

## Recovery

`var/` contains durable store and benchmark data alongside build output.
`make clean` deletes only Make-owned binaries and compiler caches; plugin
binaries stay in `var/bin/`. Never delete `var/` wholesale. A `store` that
refuses to start means another process still holds the lock
(`var/store.db.lock`), not a stale file: `make down`
or kill the stale store and the kernel releases it. If the agent
(or a bug) breaks a shipped component — overwrote a binary in `var/bin`,
corrupted a spawned component's record, or a self-added component crashes
on boot — start Niffler in recover mode:

```bash
make recover        # stops anything running, then ./var/bin/niffler --recover
```

`--recover` does three things, in order:

1. **Rebuilds the shipped binaries from source** (`make build`, falling
   back to `nimble all`) — fixes overwritten/corrupted `var/bin/*`.
2. **Wipes the store's component records** — no persisted extra component
   shape remains to restore.
3. Boots the requested profile (normally the full interactive harness;
   `--recover --minimal` selects the minimal profile). **Conversations and
   messages survive** — only the component shape is reset.

For damage to *sources* (someone edited `components/`, `core/`, `sdk/`,
`manifest.yaml` or the `Makefile`):

```bash
# stop the harness first (close the UI, or Ctrl-C ./var/bin/niffler)
git restore components/ core/ sdk/ manifest.yaml Makefile   # or: git checkout -- .
make build
./var/bin/niffler                       # or just reopen the UI
```

## The store

`store` is a component like any other — a document store over the bus with
`put` / `put_many` / `get` / `list` / `search` / `del` and rev-based optimistic concurrency
(`put` accepts `expectRev` and fails with `rev-conflict` on mismatch). `put_many`
writes a batch of documents of one kind in a single transaction (all or nothing,
same `expectRev` rules per entry) — a hidden engine-internal tool so a bulk copy
(a fork's transcript) is one round trip per batch instead of one per document.
Every engine registers a hidden `selftest` tool — a real
put/get/rev/list/`del` roundtrip that `/doctor` can call.
`put`, `get`, `list` and `search` are on-demand tools; `del` is hidden — core deletes
records, the model cannot. `put` also carries `x-harness.sessionId`, which is
what makes the write fence below possible. A **session-bound caller may only write curated kinds**
(`fabricprog` today): every other kind is harness-managed and refused with
`forbidden-kind`, so no live session can corrupt transcripts or component
records. Direct bus callers (cli, tests, core) keep full access.
Kinds in use by core and its components (the store tools' own docstrings name
only a subset — this table is the complete list):

| Kind | Id | Value |
|---|---|---|
| `conversation` | `conv-<ts>` | `{createdAt, model, title}` — the conversation header (also carries the frozen system prompt, model/thinking selection, per-session budget controls and token meters) |
| `message` | `<convId>:<seq>` (the sequence zero-padded to six digits — id order is message order) | `{conversationId, role, content, ...}` |
| `component` | `<name>` | `{name, binary, policy, addedAt}` — persisted shape restored on boot |
| `plugin` | `<pkg name>` | `{name, repo, ref, dir, version, components, addedAt}` — install record of the `plugins` component |
| `provider` | nickname (plus the `active` marker doc) | LLM provider registry of the `provider` component. Credentials are stored in **plaintext** — the store file itself is the secret — and redaction happens in the tool responses only (`provider_list`; `mcp_servers` likewise redacts the `mcp` records' `env`/`headers`). That covers both kinds' secrets, so any copy of `var/store.db` is a copy of them |
| `session` | `<sessionId>:tools` | the conversation's frozen direct toolset snapshot (see [Progressive tool discovery](#progressive-tool-discovery)) |
| `slash` | `slash` | the merged slash-command table UIs render (see [WIRE.md](WIRE.md)) |
| `agentjob` | `<jobId>` | durable background `agent_spawn` job records (continuations stamp `continued`, `activation`, and queue `close`) |
| `agentnotice` | `<parentSession>:<seq>` | subagent settlement notices (summary + recourse to the full reply; `deliveredAt`/`deliveredVia` mark delivery) |
| `sessionmeta` | `<sessionId>` | subagent lineage / runner metadata: `{parent}` on spawn; continuations add `activations` (turn count, 1-based) and `firstActivationAt`; `close: true` retirement sets `closed` |
| `fabricprog` | program name | the model-curated fabric program library (`fabric {name}` runs one) |
| `profile` | profile name | named tool-profile selector list of the `profile` core tool; resolved once into a conversation's direct toolset at its first turn |
| `approval` | `<sessionId>:<key>` | a client's "don't ask again" grant (keyed by tool, or `tool:<digest>` for program-shaped calls); core reads it to skip the approval gate |
| `contextreceipt` | `<convId>:<requestId>` | the request-scoped receipt of an overflow-recovery attempt (one per logical request, rewritten before each of up to two attempts), written before it is spent and updated with the outcome |
| `compaction_input` | `<convId>:<attemptId>` | the paged pre-compaction snapshot the compaction component verifies and the runner commits from (pages are `<id>:p<idx>`). Transient: deleted as soon as the attempt settles, and pages orphaned by a crashed or timed-out attempt are swept after 600 s — nothing may treat it as durable (only `context_projection` is) |
| `toolpairrepair` | `<convId>` | the durable record of tool-call pairing repairs: `{appliedThrough, count, firstAt, at, repaired: [{action: "synthesized"|"dropped", callId?, id?, toolCallId?, name?, assistant?, at, dispatched?, replay?}]}`. A synthesized entry names `dispatched`/`replay` when a surviving `toolintent` record proved the call was issued. Written when a load had to repair the projection (a tool result that never reached the store, or one answering a call that is gone); a canonical append the store does not confirm stops the turn instead of being recorded after the fact. Merged by call id / message id, so re-deriving the repair adds nothing; canonical history is never rewritten. Reported by `context_status` as `toolPairRepair` (see [WIRE.md](WIRE.md#tool-call-pairing-repaired-projections)) |
| `toolintent` | `<convId>:<turnId>:<callId>` | one IN-FLIGHT tool call: `{conversationId, turnId, callId, tool, component, argsDigest, replay, startedAt}`, written immediately before the call is published and deleted once its result is committed (or, at the next load, once its fate is reported). Its presence is PROOF the call was dispatched — the load-time tool-pair repair uses it to say "this call may already have run" instead of warning generically, and the tool's `x-harness.replay` answer decides whether re-issuing is described as harmless. Its absence is not proof of the opposite (the write is best-effort). Best-effort, never fails a turn, swept with the conversation; reported by `context_status` as `dispatchIntents` (see [WIRE.md](WIRE.md#tool-dispatch-records-toolintent)) |
| `costMicroUsd` / `costUnpriced` (header fields, not a kind) | the conversation doc | the cumulative spend of a conversation in exact **micro-dollars**, plus a **sticky** flag that says at least one response used a model with no catalog price — in which case the total is UNKNOWN and never presented as a number (a `$0.00` would claim the run was free). Written by the turn loop beside `promptTokens`/`cacheRead`, recovered on resume, exposed by `session_info` as `cost {unpriced, microUsd, usd}` and by `/limit {costUsd}` as a per-turn soft budget ([WIRE.md](WIRE.md#cost-accounting-cost-limitscostusd)) |
| `toolreceipt` | `<convId>:<turnId>:<callId>` | what the HOST observed about a settled write-effect or command tool call: `{kind: "command"\|"write", tool, path?, command?, ok, failedCmd?, callId, turnId, effect, replay, at, error?}`. Unlike `toolintent` (a window marker, deleted when the result commits) a receipt is KEPT: it is the durable answer to "did this child really run that command?", and the evidence a subagent's completion claim is adjudicated against (`false_completions`). Holds only what the adjudicator needs — never the raw arguments — and is written best-effort, so its absence means "cannot be checked", never "contradicted". Swept with the conversation (see [WIRE.md](WIRE.md#completion-claims-toolreceipt-false_completions)) |
| `goal` | `<convId>:current`, `<convId>:rev<6-digit>` | the durable objective record (issue #52): `{version, objective, constraints[], acceptance[], status, revision, updatedAt, updatedBy}` plus an append-only revision history. The authoritative copy of what a conversation was ASKED to do, kept outside the summarized span so compaction CITES it rather than paraphrasing it. Declared, never inferred; a model may not overwrite a record a human corrected. Reported by `goal_status` (see [WIRE.md](WIRE.md#the-objective-record-goal)) |
| `context_projection` | `<convId>` | one document per conversation — the committed context projection (`version`, `generation`, `canonicalHigh`, `renderer`, the normalized `checkpoint`, the durable `covered` canonical range, the `retained` ids, `prunes`, `measurements`, `provenance`) a runner reuses after compaction. Written once with `expectRev` on the previous generation; it is the source of truth a restart rebuilds the provider view from, and the recall resolver reads its `checkpoint`/`generation` when a notice names a `checkpoint` ref |
| `spill` | `<convId>:<n>` | an oversized tool result promoted out of the context window, addressable with `context_recall {"ref": {"source": "spill", "id": "…"}}`. Promotion is best-effort at append time (a failure keeps the temp-file pointer and adds no ref); a missing, empty or malformed spill document is refused loudly instead of answered as an empty success, and the prune gate re-verifies the document before pruning, so a broken spill can never cost the last copy |
| `attachment` | `<messageId>:a<i>` | one image's METADATA (message id, MIME, dimensions, original name) — deliberately pixel-free, because a `list` page of this kind is how attachments are enumerated and a page carrying pixels exceeds the bus payload limit after two images. Written before the message that refs it; the message id is a user turn's when a human dropped the image and a TOOL message's when a tool returned it (see [Images](#images-dropped-and-tool-produced)). Swept by `conversation_delete` |
| `attachmentdata` | `<messageId>:a<i>` | the base64 pixels for the `attachment` doc with the same id. Read when the context materializes images for the provider request (newest-first within `NIF_ATTACH_BUDGET`); never enumerated in bulk |
| `mcp` | server name | MCP server config record of the `mcp` component (see [External MCP servers](#external-mcp-servers-mcp)) |
| `jevshadow` | `<sessionId>:<turnId>:<kind>` (`kind` = `tools`/`skills`) | per-turn shadow observations of the advisory-discovery spike (`jev`): the candidate snapshot, raw answers, `elapsedMs`/`queueMs`, `status`/`turnClosed`. Never surfaced to the model and never written into a transcript; an absent backend writes **no** record (see [Advisory discovery](#advisory-discovery-jev-and-the-von-launcher)). Records contain task text — treat them as sensitive |
| `edit-undo` | `<session>:<absolute path>` | the last pre-edit bytes of a file, for `undo_last_edit` (single-level, per conversation + file). Written *before* the edit; a failed write refuses the edit rather than lose undo history. Scoped to the conversation that owns it — a caller with no conversation (cli scripting) shares one `__standalone` scope. Swept by `conversation_delete` |
| `edit-seen` | `<session>:<absolute path>` | what a conversation last observed of a file (`digest`/`bytes`/`lines`/`full`), backing the unchanged-read stub and the `E_STALE` gate. A read that only confirms what the record already says writes nothing; a correction (or any mutation) writes. An unreachable store reads as "never looked" — the safe direction (see [The store](#the-store) above). Swept by `conversation_delete` |
| `diagnostic` | `<session>:<id>` | an asynchronous LSP verdict persisted for display/storage (`{sessionId, path, bytes, text, clean, createdAt}`). A `clean: true` whole-file verdict is UI/storage-only and never enters model history — it still delivers late while a runner is idle; other verdicts also append to the transcript. Swept by `conversation_delete` |
| `skill-load` | `<session>:<skill name>` (+ `<session>:<skill name>:<resource path>`) | the skills **load ledger**: `{skill, kind: "body"|"resource", digest, bytes, dir, source?, path?, loadedAt}` for each text this conversation was served. `skill_load` and `skill_resource` compare the digest of what they would deliver against it and answer `alreadyLoaded: true` with a short notice instead of a byte-identical second copy; changed content (or `force: true`) is delivered and the record refreshed. A store failure reads as never-delivered, so the worst case is the duplicate. Swept by `conversation_delete` |
| `selftest` | store self-test probe | throwaway — written and deleted by the store's own self-test roundtrip |

Backend is the selected engine — SQLite at `var/store.db` by default,
or the
DSN-shared TiDB engine (`NIF_STORE_TIDB_DSN`, no flock — row locks and the
rev counter arbitrate between harnesses). **Exactly one `store` process serves
a harness** — never run two file-backed `store` processes against the same
database (a second core booted against the same root would do exactly that;
use a temp `NIF_ROOT` copy for experiments). Core refuses bus admission to a
second `store` PID before it subscribes, including one from another root; this
is cooperative, so upgrade and restart core and stores together.

`list` is a page, not a complete view (see [Store engines](#store-engines)):
everything in core that must see a whole kind goes through `storeListAll` —
a single capped `list` silently truncated long transcripts on resume. And
`search` turns “which sessions mention …” into a server query instead of a
download-then-filter: `cli call search '{"kind":"conversation","query":"…"}'`
(or `message` for transcript text) returns the same paged shape as `list`.

## Testing

The benchmark adapter waits on its private bus for all eight direct tools,
`systemprompt.systemprompt`, and every required autostart manifest component,
checking catalog roots and object schemas before starting a conversation.
Its context exclusions remain unchanged, including `AGENTS.md` and
`AGENTS.local.md`; readiness is not permission to inject harness contributor
context into benchmark tasks.

```bash
make test           # the full gate: the bus-contract suite (Nim/Go only)
make test-server    # ... bus and Go tests; no bench adapters or frontend toolchain
make test-bench     # ... Node adapter readiness and telemetry tests only;
                    #     NOT part of `make test` — it SIGKILLs matched
                    #     processes. Skips cleanly when Node is absent
make test-bash      # ... or just one — `make help` lists every target
                 # (test-uireg, test-autostart, test-<component>); the full
                 # bus suite is `make test-server`
```

`make test-server` runs the ~60 test binaries through
`scripts/run-tests.sh` in a bounded pool (half the cores by default — a pool
job boots its own component children and may compile a fixture, so one job per
core oversubscribes the box):
tests own private NATS servers and temporary roots, so they overlap safely.
Each test's output is captured to `var/test-logs/<name>.log`, its wall time
is printed on completion, and the summary lists the slowest — override with
`TEST_JOBS=N` (or `NIF_TEST_JOBS=N` for the script directly); `TEST_JOBS=1`
is the old sequential run, and the logs remain per-test either way.
`NIF_TEST_VERBOSE=1` interleaves each test's captured output after its line.

Each test boots the real component binaries (Nim, Go *and* TypeScript —
the envelope is the artifact, so one harness tests every SDK) and drives
them over a private nats-server each test starts for itself (`NIF_NATS_SPAWN`-style isolation).
The gate is self-contained: no browser, no Wails, no frontend toolchain. (The
experimental desktop UI lives in
[gokr/niffler-ui](https://github.com/gokr/niffler-ui) and runs its own checks
there.)
Core-based tests snapshot their required binaries into a unique temporary
`NIF_ROOT`; plugin clones, generated components, logs, and caches are
therefore isolated. Individual `make test-*` targets may run concurrently
with each other and a live development harness — `scripts/run-tests.sh`
relies on exactly that to pool the suite. Repository build writes
(`make build`, `make clean`) are serialized by `scripts/with-build-lock.sh`;
a runtime `builder.build` does not take that lock, so a `make clean` in a
second terminal deletes `var/bin` (but preserves `var/build` sources) under a running build.
Agent-built test components use sandbox-local Nim caches.

Several tests carry their own fixtures instead of a real model:
`components/ctxtest/` is a stub-LLM component (a hidden `chat` that plays a
scripted turn per session id) that also supplies the contract fixtures a real
tool cannot produce on demand — parameter-name mangling, a schema collision,
catalog republish churn, an `effect: "read"` item for the fabric batch host, a
scalar `outputSchema` — plus `ctxecho`, the `sessionContext` probe that proves
harness-private context is stripped from nested calls;
`components/ctxtest/sink.nim` registers a second component (`ctxsink`, which
reports `sawSession`) for the same check. `tests/mock_llm.nim` and
`tests/mock_parallel_llm.nim` are the equivalent stand-ins for the `llm`
binary. None of them is in `manifest.yaml` or built by `make build`: each test
compiles the one it needs into its private sandbox `NIF_ROOT` and spawns it
there.

`/doctor deep` additionally fans out to each component's own self test over
the bus (`comp.selfTest`): `bash`, for example, really execs a command through
its process-group path and then proves the timeout kill at a 1 s budget,
expecting exit 124. Components that do not implement one are listed under
`selftestMissing` (and as one `selftest (not implementing)` markdown row) —
coverage information, never a failed check.

The compaction contract has a verification lane of its own:
`make test-compaction` runs the end-to-end propose/commit/restart/reload
fixtures, and `make test-conformance --bin:<path> --tool:<name>` points the
same contract-v1 suite at a replacement compactor — the acceptance test for a
third-party summarizer (both ride the wildcard `t_*` suite, so
`make test-server` runs them too). `make live-smoke` is the opt-in live gate:
real summarization against a real provider, `SYNTHETIC_API_KEY=...`, outside
the suite.

Network opt-ins: `NIF_TEST_INSTALL=1` runs the real
`cli install gokr/niffler-weather` + tool validation; `NIF_TEST_NETWORK=1`
runs `plugin_search` against GitHub, `skill_search` against skills.sh, and
the TypeScript builder build
(npm registry). The install pipeline itself is covered hermetically by
`t_plugins` via a local `file://` git repo.
Observe/logfile tests use temporary output directories and never delete the
developer's `var/logs` or `var/captures`. External network opt-ins can still
share provider rate limits even though their local state is isolated.

## Starting and stopping

There is no launcher script — the binaries own the lifecycle:

- **Launchers that use `ensureHarness`** — the `niffler-tui` wrapper is the
  shipping example (a desktop launcher would be another). Its first act is the
  SDK's `ensureHarness`: probe `NIF_NATS_URL` → `var/nats-url` →
  127.0.0.1:4222 for a core serving **this root** (the catalog carries the
  owning harness's root; a foreign clone's core is never adopted); if none
  answers, spawn `var/bin/niffler` detached with `NIF_AUTOSTART=1`.
  The probes are patient: attaching retries for ~10 s at 200 ms, and a spawned
  core must answer within 20 s or `ensureHarness` fails with `spawned core did
  not answer within 20s — check <root>` (the Nim SDK first reaps a core it
  spawned earlier in the same session, if it has exited).
- **Interactive plugins** (e.g. `niffler-tui`) — they do **not** call
  `ensureHarness` and never spawn a harness: they probe for a live bus
  (`NIF_NATS_URL` → `$NIF_ROOT/var/nats-url` → `./var/nats-url` →
  127.0.0.1:4222), connect and register `client: true` (so an autostarted
  core stays up while they run). Unlike `ensureHarness` they do **not** check
  which root the answering core serves, so a TUI can join a foreign harness's
  bus that a root-checking launcher would refuse. The chain is per client: the Nim clients (`cli`, `console`) probe
  `NIF_NATS_URL` → `<NIF_ROOT or their own clone>/var/nats-url` →
  127.0.0.1:4222 and never the cwd, while the bash `dialog` uses
  `NIF_NATS_URL` → `./var/nats-url` (cwd only) → 127.0.0.1:4222. Start the harness first —
  `niffler-tui` or `./var/bin/niffler`.
- **Terminal admin shell** — `./var/bin/niffler` directly,
  `./var/bin/niffler --minimal` for the four-component boot profile, or
  `./var/bin/niffler --log=debug` to run core and every spawned component at
  the debug log level. A
  manually started core never self-terminates; stop it with Ctrl-C / SIGTERM.
  `NIF_AUTOSTART=1` in the environment overrides the shell — that core is
  service mode even on a tty — and while it sits at the prompt it keeps
  serving `svc.core.call`, so a UI can attach to a tty-started core.

Interactive frontends register `"client": true` (the SDK's `interactive()`
/ `Component.Client` marker). `console` and `dialog` are not interactive frontends by this
definition: neither registers `client: true`, so an autostarted core
can exit under them (the `console` reconnects on its own when a new
harness appears). That mark is a registration, not a lease: a
client killed without `reg.depart` keeps an autostarted core up — and keeps
core believing a human is reachable for approvals — until the catalog drops
it (the `ui` registry's 20 s lease is a separate clock, see
[Clients and the UI registry](#clients-and-the-ui-registry)). An
**autostarted** core counts them: when the last one departs it shuts down
after `NIF_AUTOSTART_IDLE_S` (default 10s —
a restarting UI re-registers inside that window), taking its components and
spawned bus with it; if none ever arrives it gives up after
`NIF_AUTOSTART_BOOT_S` (default 60s). Closing a UI that attached to a
*manually* started core changes nothing — the core stays up.
`NIF_ENSURE_ATTACH=0` makes `ensureHarness` spawn unconditionally (tests).
An explicit `NIF_NATS_URL` short-circuits the other way: the client attaches
to exactly that bus and nothing is probed or spawned. (`NIF_NATS_SPAWN=1` is
the core-side twin — an isolated core-owned bus on a random port, never
4222; see [Environment variables](#environment-variables).)

At the kernel level the same rule holds with one deliberate exception: core
itself has no parent-death signal — an autostarted core must outlive the UI
that spawned it — while every child it starts does. Supervised children
(components, session runners) are wrapped in `setpriv --pdeathsig TERM` when
util-linux's `setpriv` is on `PATH`, the SDKs set `PR_SET_PDEATHSIG` in the
components they spawn, and the bundled `nats-server` sets it in its own
`main`, so nothing survives its harness even on SIGKILL. The wrapper is
chosen by capability, probed once per process: a `setpriv` that rejects
`--pdeathsig` (BusyBox's applet on stock Alpine) is skipped and children start
plainly, relying on the SDKs' own `PR_SET_PDEATHSIG` (`apk add setpriv`
restores the wrapper). Off Linux (or without a capable `setpriv`) both
mechanisms are absent, which is how an orphaned bus happens (see
Troubleshooting).

## Common tasks

```bash
./var/bin/niffler             # full harness in a terminal (admin shell)
./var/bin/niffler --minimal   # store + bash + llm + systemprompt only at boot
niffler-tui                   # the client; autostarts the full profile
make build          # rebuild what changed
make install        # PATH entries (niffler, niffler-cli, niffler-console
                    # and the niffler-tui wrapper on request — never component
                    # binaries such as the `grep` tool (`var/bin/grep`, which
                    # shells out to `rg`), so PATH cannot shadow grep/git/...)
make install-tui    # same, installing the niffler-tui terminal client quietly
                    # (= make install WITH_TUI=1)
make uninstall      # remove those PATH entries again
make install-lsp    # install the lsp component's default language servers
make install-tools-rg  # just ripgrep (part of `make setup`; the bus-contract
                    # tests shell out to `rg`)
make install-tools  # the rest of the agent CLI toolkit (jq, yq, fd, fzf, bat,
                    # tree, htop, wget, zip, unzip, sqlite3, gh) — all optional
make install-jev    # install the Von runtime for jev (opt-in, ~5.4 GB;
                    # never part of `make setup`)
make von-up         # enable the supervised Von launcher (persisted spawn
                    # record; `make von-down` removes it again)
make test           # the full gate: the bus-contract suite (Nim/Go only)
make test-server    # the bus-contract suite alone (each test owns a private bus)
make doctor         # report prerequisites and optional capabilities
make doctor-build   # fail if build prerequisites are missing; no binaries needed
make doctor-runtime # check shipped and registered executable files; no restart
make ram            # RAM of running stacks (harness + components + nats + clients)
make down-here      # stop this checkout's harness, components and spawned bus
                    # only — bench worktrees and other clones survive
make clean          # remove Make-owned binaries and caches; preserve plugins and data
```

- **Headless service mode** (no tty, for UIs/automation):
  `NIF_NATS_URL=... NIF_OPENAI_API_KEY=... ./var/bin/niffler < /dev/null` —
  serves `svc.core.call`; approval-requiring tools are denied unless a UI
  is attached or `NIF_AUTO_APPROVE=1` (or the conversation's gate mode is
  auto, e.g. through `NIF_APPROVALS_DEFAULT=auto`).
- **Attach to any bus**: `NIF_NATS_URL=nats://host:4222` (even remote).
  Without it, core reuses a bus on `127.0.0.1:4222` only when the core
  answering it serves **this root**; a foreign harness, or a bare
  nats-server with no core on it, makes core warn and spawn an isolated bus
  instead (a leftover `var/nats-pid` naming one of this root's own buses is
  reclaimed first). To force a bus deliberately, set `NIF_NATS_URL`.
- **Probe the bus** without the LLM: one-shot `nim c -r` scripts in
  `tests/` (see AGENTS.md "Debugging the bus").
- **Wails packages build with `wails build`, never `go build`**: a plain
  `go build` overwrites the binary with a stub. A Wails client's package recipe
  must run `wails build -tags webkit2_41` on Linux. (The experimental desktop
  UI, gokr/niffler-ui, is the one Wails package this project knows of; it is not
  part of the release.)
- **Monitor RAM** of a running system with `make ram` (or
  `watch -n5 scripts/niffler-ram.sh`): totals per stack — your clone,
  `nifflerprod`, and each bench private harness separately — over harness +
  NATS + all spawned components + session runners + clients. Membership is
  by executable path (`*/var/bin/*`), not the process tree:
  the tui is the *parent* of an autostarted harness, and a bench run's
  private bus belongs to the bench driver, so a PPID walk would miss both.
  Read PSS, not RSS: stacks sharing one `var/bin` build double-count
  file-backed pages in RSS. Workload children of the `bash` tool
  (compilers, test binaries) are excluded by design.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| UI shows "Running in a browser" inside the desktop app | `nats.ts` binding mismatch — `window.go.main.Bridge` must match the Go struct name (see the UI's own README; the Wails client is the experimental gokr/niffler-ui) |
| UI banner: bus unreachable | core autostart still in progress or failed — start `./var/bin/niffler` in a terminal to see boot errors |
| `core: WARNING missing binary for <name>` on boot | run `make build` |
| llm error HTTP 401/403 | check the active provider's key or token first (`provider_status` for a redacted view of what is in effect, `provider_list` for `expiresAt`); only with no stored provider active does `NIF_OPENAI_API_KEY` in `.env` or the shell environment decide |
| "approval denied" in headless mode | expected: no human reachable. Attach the UI, use `make run`, set `NIF_APPROVALS_DEFAULT=auto` for a resident instance (per conversation, still overridable — prefer it to `NIF_AUTO_APPROVE=1`, which is a permanent bypass), or set `NIF_AUTO_APPROVE=1` knowingly |
| `gh` says "please run gh auth login" though `git push` works | expected: SSH authenticates git transport, `gh` needs a REST token — a different credential. See [GitHub CLI and a token](#github-cli-and-a-token) |
| two stores fight over the same data file (`var/store.db`) | single-writer rule — only one core per root; experiment in a temp `NIF_ROOT` copy |
| boot refuses: "this harness has conversation history in var/barrel-db" | barrel storage was removed in 0.4.0: the engines are SQLite (default) and TiDB. Move the old data with a 0.3.x checkout (`niffler-store-migrate`), or start fresh — `var/barrel-db` is never touched |
| orphaned `nats-server` | a manually started `nats-server`, a non-Linux host (no PDEATHSIG to reap it), or a stale `var/nats-pid` left by SIGKILL — check the pid file (core verifies pid + comm, so a stale file is ignored), then `pkill -f nats-server` |
| component crashes on boot, restarts in a backoff loop | `core.remove` it via the UI/terminal, or `make recover` |
| agent-modified sources | `git restore components/ core/ sdk/ manifest.yaml Makefile` then `make build` (see Recovery) |
| a turn was cancelled but a compile keeps running | `build` declares no `x-harness.sessionId` and `builder` subscribes no `cancel.build`, so the cancel is dropped: the compiler runs to its own deadline and only the reply is abandoned. Wait for the tool result before cancelling, or `core.kill {name: "builder"}` |
| session call fails: "session runner binary missing" | `var/bin/session` was never built — `make build` |
| `spawn` fails: "spawn failed — tool '<t>' already provided by <owner>" | the registration was refused — almost always a tool name that already exists (names are globally unique; prefix yours with the component name). Fix the name, rebuild and `spawn` again: the failed attempt was rolled back (replicas stopped, nothing persisted), so the name is free immediately. On core's stdout the same refusal reads `catalog: rejecting <name> — …` |
| `spawn` fails: "did not register within <n> ms" | the component never announced itself in time — a slow-starting one, or a binary that died on the way (core appends a bounded tail of `var/logs/<name>.log` to the error). Fix the cause and `spawn` again (the attempt was rolled back), or raise `NIF_SPAWN_WAIT_MS` for a genuinely slow component |

Incus commands always use `incus --force-local --project default`: the local
daemon on the selected management host and its default project are fixed,
regardless of mutable CLI defaults. NICs must be bridged/p2p or use a verified
managed bridge network; physical/SR-IOV passthrough refuses. Stopped pinned Incus
updates refuse until an administrator starts the container for identity checks;
stopped pinned Lima guests also require administrator startup before identity verification.

### SSH nodes without systemd

Fleet accepts explicit `service: "process"` on SSH installs. This mode requires
Bash, git, a supported Nim/Nimble and Go toolchain with the project's Nimble
dependencies already installed, plus Linux `flock`, `setsid`, and a `setpriv`
that supports `--pdeathsig`. Provisioning checks these before any clone or
build, then still clones and builds the pinned published revision; it skips
OS/toolchain setup and installs Fleet's private process manager under
`var/fleet-process`. No credentials are copied. The default remains `systemd`.

On Alpine Linux, BusyBox `flock` and `setsid` are sufficient (the build lock
uses `flock`'s file-descriptor form, which BusyBox supports), but BusyBox
`setpriv` has no `--pdeathsig`: install the util-linux one (`apk add setpriv`) or the
preflight refuses.

The supervisor survives SSH logout and restarts its Niffler child (a crash
loop backs off to 60 s; `var/fleet-process/service.log` is rotated at each
launch, keeping one previous file). It does **not** start after a host reboot. `fleet_start`, `fleet_stop`, `fleet_status`, and
`fleet_logs` use the receipt's pinned service mode; changing a receipt route or
mode is refused. Process-service updates currently require explicit operator
maintenance (`fleet_update` refuses rather than silently using systemd).
An installed manager that differs from the controller's copy is refused, never
overwritten. To move an install onto the current manager: `fleet_stop`, remove
`<root>/var/fleet-process/manager.sh` on the host, then re-run `fleet_install`
with the same profile; it adopts the root, installs the current manager, starts
it and re-verifies identity.
This mode does not add SSH port forwarding to a provider's gateway. Fleet task
calls use SSH command execution and can work independently of TUI forwarding.

A process receipt is verified only after the node's actual catalog responds.
This adds no provider-visible prompt prefix: routing stays in private receipts,
and task outcomes continue to enter append-only history.
