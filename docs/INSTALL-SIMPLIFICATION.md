# Proposal: simplify Niffler installation and builds

**Status: proposed.** This follows Inkling 2 Mini’s installation audit. The
first priority is to make rebuilds safe, not to add another installer.

## Three supported paths

| Audience | Path | Outcome |
| --- | --- | --- |
| First-time user | Existing one-line bootstrap | Install the stable tag and the TUI by default; print `niffler-tui` as the next command. Preserve the pinned-ref and headless/server options. |
| Contributor | `make setup`, `make build`, `make test` | Install required compiler/system dependencies; build and test from the checkout. No Node, LSP or model downloads by default. |
| Maintainer/benchmarker | `make build-release` | Build optimized binaries without changing a running dev install. Keep `make release` as a compatibility alias after migrating its callers. Neither target publishes. |

## 1. Separate build ownership from runtime ownership

Today debug/release mode is tracked in `var/bin/.mode`. Both mode switches
can delete `var/bin/*`; shipped binaries are rebuilt but plugin binaries in
that directory are not. Mode switches and `clean` should not be implicit
plugin uninstall operations.

- Use the Makefile's shipped target inventory as the source of truth for
  build-owned paths, including test fixtures where appropriate. Do not infer
  ownership by globbing the runtime directory. Refuse plugin installs that
  would collide with a reserved shipped path.
- Build debug and optimized Nim outputs with separate output and cache paths.
  Keep `var/bin` as the compatible runtime location for existing manifests,
  wrappers and spawn records. `build-release` stages optimizations separately;
  an explicit install/promotion step under the existing build lock puts only
  shipped executables in `var/bin`. Prepare and verify the entire staged set
  before promotion; do not present per-file replacement as an atomic upgrade
  of a running harness. Promote with the affected harness stopped, and make
  failure visible. No restart of a different checkout.
- Inventory existing `make release` callers before changing output semantics
  (bootstrap, bench/service scripts and documentation). Move bootstrap and
  other runtime consumers to the explicit promotion step in the same change;
  do not ship a bootstrap that works only if a previous debug build exists.
- Make `clean` remove build-owned artifacts and caches only. Preserve unknown
  paths, plugins, spawn records, `.env`, and the store. Do not auto-move or
  repair already registered plugin binaries during rebuild.

**Acceptance:** In a disposable checkout, add a sentinel plugin executable
and state file. Build debug, build optimized, promote, switch back, and clean.
Check the sentinel and state hashes after each operation, and verify both build
variants actually use their intended flags. A staged build failure must leave
runtime binaries untouched. Run a bundle smoke test for bootstrap and a bench
smoke test so each selects the intended binaries.

## 2. Give setup, checks and repair one job each

- `make setup`: install only the prerequisites shared by the documented source
  build on Linux and macOS (native compiler/headers, Nim/Nimble packages, Go,
  and tooling actually required by the default workflow). Verify the list
  against a clean host before dropping anything. Keep Node for TS/bench use,
  LSPs, embedding weights and other extras explicit. Treat optional shell
  confinement as a separately reported capability; don't claim it is available
  without the backend probe.
- `make doctor`: distinguish build prerequisites, installed-runtime health,
  and optional capabilities. Offer a build check that works before any binary
  exists and a runtime check that reports missing shipped or registered plugin
  binaries. Exit nonzero for errors in the selected check, not optional gaps.
  If the registry cannot be read, report **unknown**, not healthy. Suggest the
  existing plugin repair path; `doctor` should not build, install or start it.
- Keep one bootstrap orchestrator and let it call the same setup, build and
  installation steps a maintainer can invoke directly. Keep tag resolution,
  headless/no-prompt controls and existing `.env` preservation. Group the
  README around the supported paths; link long troubleshooting to the manual.

**Acceptance:** Smoke-test new install, repeat install and headless install in
isolated homes. A missing compiler fails the build check with one actionable
next step; no Node does not block the default build. Removing a registered
plugin binary fails runtime health by name without modifying the registry.

## 3. Simplify test entry points after the output change

The full gate already has one shared `build` prerequisite (`test-server`);
don't replace it with a loop invoking each focused target. Retain focused
`make test-…` commands as self-contained checks, and consolidate repetitive
rules only where the fixture, environment and lock semantics really match.
Run the full gate from a clean tree and a warm tree, and verify neither a test
nor a focused shortcut silently boots the developer's live harness.

Prebuilt downloads, packaging changes and release automation are separate
projects. None is required to fix destructive rebuilds or streamline the
current installer.
