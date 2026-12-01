# Bash guard + read scope — current status

Status: implemented on `main`, opt-in and off by default. Linux bwrap integration
and partial tool mask checks are experimental behavior, not completion of the
[conversation-policy target](SANDBOX-CONVERSATION-POLICY.md). Seatbelt remains
unimplemented. This file owns current behavior; older sandbox plans are history.
A configured mask is not approved-root read confinement.

Two distinct things consult this file's machinery, and they have different
reach: the **operator env guard** (`NIF_BASH_SANDBOX=on`, `compat` unless
`NIF_SANDBOX_STRICT=1`) and a **conversation's own policy** (`session {sandbox}`,
human-only, always `strict`). Neither shuts the other off: a policy saying
`enabled: false` cannot un-guard an operator who asked for `on`.

## Read scope (tools, not just commands)

A shell guard constrains a COMMAND through a mount policy. It cannot constrain
an in-process reader, so the same masked paths are also consulted by readers
via `sdk/niffler/readscope.nim` — one policy, one spelling, shared so two lists
cannot silently disagree:

- `read` (edit) refuses a masked path with `[E_MASKED]`, at the single place the
  component reads a file for display, so every argument shape (`path`,
  `reads[].path`, `windows[]`, glob-selected items) is covered by construction.
  Symlink aliases are refused too: the comparison is on canonical paths.
- `read`'s MUTATION path refuses as well. An edit necessarily reads the old
  bytes and its diff would echo them back.
- `grep`/`files` filter results through one funnel (`finish`), because argument
  checks are insufficient: `path` legitimately points at the workspace, and a
  traversal rooted there reaches masked files no argument names. `files` is
  covered too — a masked file's *name* is part of what masking hides.

Honest limits, stated rather than implied:

- Result filtering removes what would have been RETURNED, not what was read.
- This is a deny of declared absolute paths on canonical paths. It cannot hide a
  copy, an undeclared hard link, or the same bytes reached through a path that
  was never declared. It is a mask, not a confidentiality model.
- Relative mask entries are the shell guard's per-launch shorthand; a reader has
  no launch to resolve against, so it honours only absolute entries rather than
  guessing a workspace.
- `repomap` omits masked files from its census and checks again before
  cached-tag lookup or parsing. Both tool and auto-append map construction use
  this path; previously cached source tags cannot bypass the check.
- Skills discovery/load/audit skip masked on-disk SKILL.md files; resource
  listing/loading excludes masked resources. Baked-in bundled content is not
  an on-disk read and is not erased by a runtime mask.
- `fetch` is **not** refused under masks: HTTP retrieval keeps working, and
  only the external trafilatura extractor is withheld (the in-process HTML
  parser handles conversion instead). Protocol restrictions are unchanged, so
  `file://` and other non-HTTP schemes stay rejected. A fixture-server test
  proves real retrieval success under masks without internet access.
- `lsp` is **not** refused wholesale either: read-only registry listings still
  answer. Actions that would start a language server refuse with
  `E_MASK_UNCONFINED`, because a server reads project configuration and
  dependencies beyond the file named in the call. Masked paths are refused
  directly with `E_MASKED`, including the user registry file.
- `observe` and `builder` still refuse their tool actions wholesale under masks
  (`E_MASK_UNCONFINED`). Observe exposes bus payloads rather than only files,
  so a path check cannot redact what it already captured; builder compiles
  source that can pull in arbitrary local inputs.
- An earlier revision of this change refused `fetch` and all `lsp` actions too.
  That was precautionary rather than evidence-backed — no bypass was
  demonstrated — so it was narrowed to the actions above.

## Enable

Set these in the operator environment before starting the bash component:

```text
NIF_BASH_SANDBOX=on
NIF_BASH_SANDBOX_MASKS=/absolute/path/to/secret
```

Masks are exact existing files, one per line; relative entries resolve against
that call's primary workspace. Set `.env` to protect each workspace's top-level
`.env`; this is not an automatic recursive `.env` search. Missing configured
paths refuse rather than omit protection. Symlink masks resolve to the canonical
regular file; reads through that symlink and the canonical spelling are tested.
Files with multiple hard links refuse before user code runs: masking one name
would leave another readable. Concurrent alias creation/path replacement and
secret copies remain outside the current guarantee; no complete confidentiality
claim is made.

Session calls receive a workspace root through existing runner-owned private
context. Direct operator calls need `NIF_BASH_SANDBOX_ROOT`. A cwd does not
establish workspace authority. The bus is still trusted-local; manually forged
private context is not authenticated. Only the primary workspace is writable,
not every automatically discovered sibling checkout.

## Current behavior

- A guarded launch asks the launcher for one of two reaches, and the launch
  status always records which one ran (`reach: compat|strict`):
  - **`compat`** — read-only host root, writable workspace, private tmpfs
    `/tmp`, fresh `/proc`, minimal `/dev`, isolated network, dropped
    capabilities. The default for the **operator env** guard
    (`NIF_BASH_SANDBOX=on`), because silently tightening it would break
    toolchains an operator already runs.
  - **`strict`** — the host root is not mounted at all; only reviewed runtime
    binds (system executables and shared libraries), the workspace, the
    policy's WRITE roots and private scratch exist. A conversation whose own
    sandbox policy is `enabled` always gets this; an operator raises the env
    guard to it with `NIF_SANDBOX_STRICT=1`.
- Child environment is cleared and sets only fixed PATH, HOME, TMPDIR, LANG.
  User toolchains outside system PATH (or under `/usr/local`, nix) may require
  an explicit policy write root or a reviewed runtime bind.
- Under `compat`, arbitrary host reads remain possible except explicitly masked
  paths. It is **not** a workspace-only filesystem view or chroot; that is what
  `strict` gives you, and only for `bash`.
- The **filesystem tools are now governed by a conversation policy** for the
  tools that declare `x-harness.sandbox` — `read`, `edit`, `write`,
  `replace_across`, `undo_last_edit`, `grep` and `files` decide every open and
  create through `sdk/niffler/fsgate.nim` (canonical-path roots, read/write
  split, deny basenames, fail-closed on an unreadable policy, and traversal
  filtering for searches). Every OTHER reader — `git`, `lsp`, `repomap`, MCP
  servers, the builder — still acts under the workspace set plus the operator
  masks, which is why status readbacks keep saying `enforced: false` for the
  conversation as a whole and name the enforcing halves in `seams`.
- Read-only policy roots are honored by the launcher as `--ro-allow` (a read
  bind, never a writable one); a read-only root overlapping a writable one
  refuses, because the writable bind would shadow it.
- Background calls refuse until startup evidence and lifecycle integrate with
  the processes component. Benchmark container-map combination also refuses.
- Requested masks refuse under Landlock; a degraded backend must never silently
  ignore them. Landlock without masks remains a separate opt-in prototype, and a
  **strict** request never degrades to it at all.
- Existing off-mode execution is unchanged. Guarded timeout still reports 124;
  tested descendants do not survive timeout.
- `sandbox.state` is `applied` when the ACTUAL launch acknowledged. A bootstrap
  inside the real bwrap invocation performs the policy checks with a **negative
  test that would succeed unsandboxed** plus a workspace-writable positive
  control, writes an acknowledgment line to its stdout, closes nothing further,
  and only then execs the user command. The parent consumes exactly that line
  and forwards the command's remaining output byte-for-byte, so the user
  command cannot spoof the marker, suppress it, or have its output rewritten.
  No acknowledgment means the command never started: exit 125, `applied:false`.
  (This host's bwrap has no `--preserve-fds`, so the marker uses stdout rather
  than an extra descriptor.)
- An earlier self-check ran a SEPARATE bwrap process and therefore could not
  attest to the real launch. It also first tested "a write at `/` must fail" —
  which fails for an ordinary user with or without a sandbox, so a backend
  confining nothing passed. `tests/t_sandbox.nim` keeps both as permanent
  regressions: a non-confining fake bwrap, and a fake that skips the bootstrap.
- Honest limit: the system bwrap and `/bin/sh` bootstrap are trusted. This is
  not attestation against a malicious backend or arbitrary same-user host code.

## Verification

`tests/t_bash_guard.nim` exercises actual NATS calls: alternating A/B/A roots,
configured secret masking, provider-env stripping, cross-workspace write denial,
timeout/descendant teardown and missing-root/background refusals. It is picked
up by `make test-server`. `make test-sandbox` covers the helper separately.

`tests/t_readscope.nim` drives the real `edit` and `grep` components over NATS
with a mask configured (a filename the policy does NOT need to know, so nothing
there depends on `.env` being special). It covers both failure shapes — a
DIRECT name (refused, policy named, symlink alias refused too) and a TRAVERSAL
that never names the file (workspace-wide search, match-all sweep, and the file
listing) — and asserts unmasked files still read and edit normally, because a
policy that denied everything would pass the denial checks while breaking the
tool. Note for future readers: an absence assertion ("does not contain X")
passes trivially when the call itself failed, so this test first proves each
tool actually answered.

Availability and policy probes now have 5-second bounds with process-group
teardown. `bash_sandbox_status` is an on-demand read tool: it distinguishes
configured/off from backend availability and warns that neither attests to the
actual launch. Guarded tool text also renders the policy-check limitation.

Cancellation-specific and spill regressions now pass through the real bash
component: cancel returns 130 and descendants cannot perform a delayed write;
large output remains capped and the trusted parent preserves its full spill.
Self-check writes use a random owned workspace directory, never a fixed user
filename. Status records also use a private random directory, not predictable
shared-temp filenames.

Remaining before calling the target complete: filesystem-tool enforcement for
the approved group, network permission as its own per-conversation policy,
migration of the experimental mask-triggered refusals to the agreed per-tool
policy, guarded background integration, concurrent alias/race hardening and
actual macOS implementation (Seatbelt has no implementation at all yet).
Persisted conversation policy, uniform propagation and the strict reachable set
for foreground Linux `bash` are implemented.

No blanket whole-harness protection: the checks itemized above are partial
mask coverage, not a complete read boundary. Native Fabric, plugins, MCP and
other unconfined paths remain outside this guard.

Prompt effect: existing direct schemas and frozen system prefix unchanged.
The new status tool is on-demand; discovery adds append-only history. Private
workspace context exists already. Status/refusals append ordinary tool results.
