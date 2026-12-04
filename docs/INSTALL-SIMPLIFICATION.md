# Proposal: simplify Niffler installation and builds

**Status: first pass implemented; remaining changes proposed.** Build mode
switches and `clean` now leave plugin binaries alone. Bootstrap builds once,
then calls the existing TUI/wrapper installer. `make setup` no longer installs
Node. This follows Inkling 2 Mini’s installation audit.

## Three supported paths

| Audience | Path | Outcome |
| --- | --- | --- |
| First-time user | Existing one-line bootstrap | Install the stable tag and the TUI by default; print `niffler-tui` as the next command. Preserve the pinned-ref and headless/server options. |
| Contributor | `make setup`, `make build`, `make test` | Install required compiler/system dependencies; build and test from the checkout. No Node, LSP or model downloads by default. |
| Maintainer/benchmarker | `make build-release` (`make release` also works) | Build optimized binaries into `var/bin` without deleting plugins. Separate staging is proposed below. Neither target publishes. |

## 1. Separate build ownership from runtime ownership

Previously debug/release switches could delete `var/bin/*`, rebuilding
shipped binaries but not installed plugins. The first pass keeps the existing
output location and compatibility targets: a flags stamp under the build
lock invalidates only shipped Nim binaries. `clean` uses the shipped and test
target inventories. Separate staging and explicit promotion are follow-ups.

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
- **Implemented:** `make doctor-build` checks build prerequisites without
  needing compiled binaries; `make doctor-runtime` checks Make-owned shipped
  executables and the installed plugin and spawn records on this checkout's
  live harness. Both exit nonzero on errors. Runtime reports **unknown** for an
  unreadable registry and suggests `plugin_update` for missing plugin binaries.
  Neither target builds, installs, starts or repairs anything. Plain
  `make doctor` remains the informational report, including optional capabilities.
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

## 4. Give the TUI a `/plugin` picker (companion-repo follow-up)

- Open **Installed** by default. Populate it from `plugin_installed` on the
  connected harness, not from local files or the live catalog alone. Show the
  package name, source, pinned ref and commit. Installed does not mean running.
- Offer **Browse** with search (`plugin_search`), and show which results are
  already installed. Selecting a result opens details, including the repository
  and version; it does not install on selection. Also allow an explicit repo/ref
  for packages not found by search.
- Confirm Install, Update/Repair and Remove in the picker. Dispatch the existing
  lifecycle tools through the normal approval path; the UI confirmation does not
  replace component approvals. Refresh Installed after a successful operation.
  Leave the result visible on failure and distinguish offline from empty.
- A follow-up to `plugin_installed` can report per-component binary presence
  and runtime state. Until then, don't infer “healthy” from the install record.
  Keep host prerequisites and optional runtimes out of the plugin picker unless
  they actually use the plugin lifecycle.

Prebuilt downloads, packaging changes and release automation are separate
projects. None is required to fix destructive rebuilds or streamline the
current installer.
