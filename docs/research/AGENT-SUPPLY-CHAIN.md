# Agent-supply-chain checks: content inspection + package verification

Status: **shipped on `main`** (2026-12-27, the slice below). Two advisory
checks prompted by the AntiBluff post (r/CyberNews 1yudr1c, 2026-12-27) on
poisoned `SKILL.md` files and slopsquatted MCP packages. Both are warnings,
not gates: the harness keeps its structural defenses (approval-gated install,
env allowlist, prompts-as-history) and adds an informational read.

Implemented: `sdk/niffler/skillcheck.nim` (+ `tests/t_skillcheck_unit.nim`,
`make test-skillcheck`), wired into `components/skills/main.nim` (`skill_load`,
`skill_resource`, `skill_install` with the cloned commit SHA, `skill_list`,
`skill_audit`) and covered in `tests/t_skills.nim`;
`components/mcp/inspect.go` + `packagecheck.go` (+ Go unit tests), wired into
`mcp_add`/`mcp_edit` with the `mcp.packages` domain;
`components/mcp-bridge/describe.go` stripping invisible characters from
advertised descriptions; `tests/t_mcp.nim` block against the mock registry
(`/npm-good` 200, everything else 404). The visibility decision from the
"how a user sees it" review: findings lead the result's `text` projection
(which the model reads first and a client's tool card shows as a preview),
`warnings` stays machine-readable, a failed probe prepends the line to
`error`, and the bridge scrubs the catalog text. Docs: MANUAL "Skills" and
"External MCP servers" paragraphs, WIRE "Advisory warnings on tool results",
both localized manuals.

What exists today, verified in source on 2026-12-27:

- `components/skills/main.nim` — `skill_load` returns the SKILL.md body
  verbatim; `skill_install` clones `--depth 1`, `copyDir`s the tree, records
  no commit SHA; no content inspection of any kind; `skill_audit` is a
  shadowing/invalidity inventory only.
- `components/mcp-bridge/operations.go` — tool `description` goes into the
  catalog verbatim (prefix `[mcp:<server>] ` only); no inspection.
- `components/mcp/main.go` — `mcp_add` takes `command`/`args` as given and
  probes with one real connect; no existence/age check; no `--ignore-scripts`
  injection for `npx`. (Verified: npm 12 blocks lifecycle scripts by default
  via its new `allow-scripts` gate, but `--dangerously-allow-all-scripts` or
  an older npm runs them; `uvx` has `--no-build` but no install-script
  switch.)

## 1. Content inspection (advisory `warnings` on load/install/add)

One pure helper per side, no bus, no network — testable without a harness.

### 1a. `sdk/niffler/skillcheck.nim` (shared by `skills`; reusable by `mcp`)

`proc inspectText(text: string; kind: string): seq[CheckFinding]` where
`CheckFinding = object kind, detail, line: int` and the stable finding kinds
are:

| kind | rule |
|---|---|
| `invisible-unicode` | C0 controls except `\n\t\r`, DEL, zero-width (U+200B–200D, U+2060, U+FEFF), bidi controls (U+202A–202E, U+2066–2069), tag block (U+E0000–E007F), variation selectors (U+FE00–FE0F, U+E0100–E01EF) |
| `shell-bootstrap` | a line containing a pipe-to-shell (`curl … \| sh|bash`, `wget … \| sh|bash`, `\| sudo sh`), an `eval $(curl…)`, a `base64 -d \| sh`, or `irm … \| iex` — reported as prose the model may follow, not malware |
| `credential-path` | references to `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.netrc`, a `.env` outside the workspace, keychain paths — informational |
| `hook-config` | a mention of `.claude/settings.json`, `.cursorrules`, `hooks` — Niffler never reads them; a skill that ships one is telling the model to write it |

Design rules, all load-bearing:

- **Advisory only.** Findings are returned in a `warnings` array
  (`{kind, detail, line}`); `ok` stays true, nothing refuses, nothing blocks
  `skill_load`/`mcp_add`. The human sees the array; the model sees one short
  line in the result text ("warning: 2 advisory checks: invisible-unicode
  (line 14), shell-bootstrap (line 3)") so it can weigh the instruction
  before following it.
- **No panic on legitimate docs.** `shell-bootstrap` is a finding, never a
  refusal: Hugging Face's `hf-cli` SKILL.md documents `curl | bash` (the
  AntiBluff false positive). The finding names the line so the human decides.
- **Bounded work.** Cap at 200 000 bytes (the existing `MaxContentBytes`) and
  a 500-finding cap; the scan is one linear pass, no regex backtracking
  (a rune scan for the unicode classes, `splitLines` for the patterns).
- **No new component and no new tool name for 1a** — the findings ride the
  existing results. `skill_audit` gains a per-row `findings` summary (a cheap
  reuse of the same helper) and the `mcp_add`/`mcp_edit` results gain a
  `warnings` array for the probed tool/prompt descriptions.

Where it hooks in:

| site | call | result field |
|---|---|---|
| `skill_load` | `inspectText(skill.content, "skill")` | `warnings: [{kind, detail, line}]` + one text line |
| `skill_resources`/`skill_resource` | inspect the resource on read | same |
| `skill_install` | inspect the chosen skill's body before `copyDir` | `warnings` in the install result; also the **commit SHA** it cloned (`git rev-parse HEAD` into the result and into a `skill-install` store doc for provenance) |
| `skill_audit` | `findings` per on-disk skill | one line per finding |
| `mcp_add`/`mcp_edit` (after `probe`) | `inspectText(t.Description, "tool-description")` for every `t` in `tools` + `prompts` | `warnings` in the `addResult`/edit result; the bridge's `mcp_servers` row can carry `warningCount` |
| `mcp-bridge` registration | (optional, 1b) trim invisible Unicode from descriptions before advertising | — |

### 1b. (stretch, narrower) MCP registration hygiene

The catalog advertises `description` verbatim. Zero-width/bidi characters in
a tool description are **invisible to a human reading the catalog** while the
model reads them as tokens — the same stego the post's second attack uses.
Unlike skill prose (delivered once as a tool result), a tool description is
re-sent on **every request** (it is in the frozen direct-tool set for
`expose: direct` servers, and in `discover` output otherwise). So the cheap,
non-controversial half is: strip zero-width/bidi from `description` at
registration time (a `sanitizeDescription` in `mcp-bridge/operations.go`),
keeping the original in the record, and emit one grep-able `WARNING` log line
naming the server/tool. That is defense in depth, not a policy.

Open question for 1b: `expose: direct` puts a server's schemas into the frozen
prefix, so "describe what the model sees" and "advertise the sanitized text"
must be the same string. Sanitizing at registration makes them identical.

## 2. Slopsquatting check for `npx`/`uvx` MCP packages (advisory)

`mcp_search` pins versions for entries **it** returned
(`npx -y <id>@<ver>`, `uvx <id>==<ver>`), but `mcp_add` accepts any `command`
+ `args` — a model-invented package id goes straight to `npx`/`uvx`. The
check is one registry lookup, **before** the probe (so it costs nothing when
it cannot answer):

`proc checkPackageSpec(command string; args []string) (spec string, ok bool)`
— recognizes `npx`/`uvx` (and `npm exec`/`uv tool run`) invocations, extracts
the package specifier (`@scope/name` or `name`, with `@version`/`==version`
if present), and returns it. Then:

| command | lookup | fields |
|---|---|---|
| npm (`npx`) | `https://registry.npmjs.org/<escaped id>` (full packument; 139 KiB for a typical scoped server; the abbreviated form omits `time.created`) | `time.created` → age; whether the requested version exists; `versions[latest].dist.unpackedSize` and `fileCount`; whether the version's `scripts` has an `install`/`postinstall`/`preinstall` |
| PyPI (`uvx`) | `https://pypi.org/pypi/<id>/json` | `releases[latest]` file sizes (a "0 bytes of code" stub shows as a ~65-byte sdist/whl); first `upload_time` → age |

Findings (same `CheckFinding` shape, so one `warnings` array on the
`mcp_add` result):

- `package-not-found` — 404: the package does not exist (a hallucinated name
  about to be squatted, or a typo).
- `package-new` — first publish < 30 days ago (configurable
  `packageMinAgeDays`, default 30; 0 disables).
- `package-stub` — the tarball/wheel is < 1 KiB of payload or declares no
  code files (the "hollow PyPI placeholder" shape: `mcp-server-memory@0.0.1`
  with 0 bytes of Python).
- `package-install-scripts` — npm `scripts.postinstall`/`install`/
  `preinstall` present (the postinstall stealer shape). The finding is
  reported whether or not the local npm blocks it — an older npm or a user
  `npmrc` runs it.

**What it does NOT do:** no blocking, no `--ignore-scripts` injection (that
would change the command the human approved — their approval prompt shows
`npx -y <pkg>`, not `npx --ignore-scripts -y <pkg>`), no network call when
the spec is not `npx`/`uvx` (a `python ./server.py` or `node dist/index.js`
local command is not a registry package), and **any failure is silent**: a
registry outage, timeout (2 s per lookup, one attempt) or a non-JSON body
yields `warnings` unchanged and the probe proceeds.

Config: one new owner domain on `mcp` (`mcp.packages`), matching the existing
`mcp.limits` pattern:

```
packageCheck: bool          (default true)
packageMinAgeDays: int      (default 30, 0 disables the age finding)
packageCheckTimeoutMs: int  (default 2000)
```

The check runs in `manager.add`/`edit` once per `npx`/`uvx` spec (no cache:
`mcp_add` is rare and the answer is the point).

## Tests

| contract | test | what it pins |
|---|---|---|
| 1a unit | `tests/t_skillcheck_unit.nim` (like `t_fsgate_unit`/`t_goalrecord_unit`, no bus) | each finding kind fires on a fixture string; the Hugging Face `curl | bash` doc yields `shell-bootstrap` but not a refusal; zero-width/bidi/tag chars detected with line numbers; 200 KiB cap; empty/clean text → `[]` |
| 1a component | the existing `tests/t_skills.nim` gains a block | a poisoned fixture skill (zero-width name + `curl | bash` line) loads **ok** with `warnings` populated; a clean skill has none; `skill_install` reports the commit SHA and the same `warnings` |
| 1a mcp | `tests/t_mcp.nim` gains a block | a fixture server whose tool description carries zero-width chars advertises sanitized text and reports a `warnings` row with the kind; a clean fixture has none |
| 2 unit | `components/mcp/package_test.go` (Go unit, `go test ./...`) | spec extraction for `npx -y @scope/name@1.2.3`, `uvx pkg==1.0`, `npm exec`; the four findings against canned packument/PyPI JSON; 404 → `package-not-found`; a timeout/non-JSON → no findings, no error |
| 2 contract | `tests/t_mcp.nim` gains a block using the existing `mock_registry.nim` pattern (a mock npm/PyPI endpoint via an override env var) | `mcp_add` of an `npx` fixture whose package 404s returns a `package-not-found` warning and still stores/probes the server (warnings never refuse) |

No new `make` target is needed: `test-skills`, `test-mcp` and `make gotest`
(`components/mcp` is already in the go list) cover it. `tests/t_skillcheck_unit`
would be added to `make test-server`'s pool like the other unit tests.

## Deliberately out of scope

- **Blocking or gating.** Both are advisories; a finding never refuses a
  load or an add. The existing approval gates stay the human boundary.
- **AST / YARA / local-LLM analysis** (what AntiBluff does). Niffler has no
  static-analysis stack and a local model in the install path would be a new
  component and a new failure mode; the cheap wins are the unicode scrub, the
  shell-bootstrap line, and the registry fact (existence/age/stub/scripts).
- **MCP OS sandboxing** (the third, unasked item from the earlier exchange):
  a separate slice under SANDBOX-NEXT-SLICE ("extending the declaration to the
  other readers … MCP servers"), not part of this scope.
- **A pinned commit for `skill_install`.** Recording the SHA (1a) is cheap
  provenance; making the ref a required argument is a contract change and a
  separate decision.
- **A lockfile / min-release-age policy for `plugins` and `builder`.** The
  backlog item ("Supply-chain policies for packages", BACKLOG.md) covers the
  wider envelope; this scope is only the two surfaces in the AntiBluff post.

## Order

1. `skillcheck.nim` + `t_skillcheck_unit` (pure, ~120 lines + test).
2. Wire it into `skill_load`/`skill_install`/`skill_audit` + `t_skills`.
3. `sanitizeDescription` in `mcp-bridge` + `warnings` in `mcp_add`/`edit`
   results + `t_mcp`.
4. `packagecheck.go` in `components/mcp` (pure, unit-testable) +
   `package_test.go`; wire into `add`/`edit`; `mcp.packages` domain; `t_mcp`
   block with a mock registry.
5. Docs: MANUAL "Skills" and "External MCP servers" gain one paragraph each
   ("advisory warnings", what they never do), WIRE a short "Advisory warnings"
   shape under the skills/MCP sections; localize per the change-English-first
   rule.
