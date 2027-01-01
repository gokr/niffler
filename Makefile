# Niffler — build without knowing Go, Nim or Wails.
#
#   make all    build core + components (default)
#   make setup  install all prerequisites for this platform (Ubuntu/macOS)
#   make doctor check prerequisites and report what is missing
#
# Starting/stopping is not make's job: launch niffler-tui (it boots core on
# demand, and the last interactive client stops it) or ./var/bin/niffler in a
# terminal (the admin shell).
#
# Every binary target tracks its sources, so `make all` is a no-op
# when nothing changed. Nim keeps its own incremental cache (nimcache/) on top.
#
# Full install instructions per platform: README.md.

SHELL   := /bin/bash
ROOT    := $(abspath .)
# choosenim and Nimble-installed helpers.
export PATH := $(HOME)/.nimble/bin:$(PATH)

# platform detection for the setup/doctor targets
UNAME_S := $(shell uname -s)
IS_MAC  := $(filter Darwin,$(UNAME_S))
IS_LNX  := $(filter Linux,$(UNAME_S))
SUDO    := $(if $(filter 0,$(shell id -u)),,sudo)

ifneq ($(IS_MAC),)
# libclang needs the SDK headers; the linker needs Homebrew's native libraries.
export SDKROOT ?= $(shell xcrun --show-sdk-path 2>/dev/null)
BREW_PREFIX := $(shell brew --prefix 2>/dev/null)
export LIBRARY_PATH := $(BREW_PREFIX)/lib$(if $(LIBRARY_PATH),:$(LIBRARY_PATH))
endif

# per-binary sources: a change in one component rebuilds only that binary;
# a change in the SDK rebuilds everything that imports it
SDK_NIM  := $(wildcard sdk/*.nim sdk/niffler/*.nim)
CORE_NIM := $(wildcard core/*.nim)
SDK_GO   := $(filter-out %_test.go,$(wildcard sdk/go/*.go)) sdk/go/go.mod sdk/go/go.sum
NIM_CONF := config.nims niffler.nimble

# Multi-file component source sets. Wildcards, not hand-written lists: a
# prerequisite list that misses one file ships the PREVIOUS binary while the
# tree and the tests look current (it happened — components/lsp/roots.nim was
# absent from var/bin/lsp, so `make test-lsp` ran a build without the change,
# and `make` called the target up to date). `_test.*` is filtered out: only
# `go build`/`nim c` of the test target compiles it, so a test-only edit must
# not rebuild the component.
NIM_SRCS = $(filter-out %_test.nim,$(wildcard components/$(1)/*.nim))
GO_SRCS  = $(filter-out %_test.go,$(wildcard components/$(1)/*.go)) components/$(1)/go.mod components/$(1)/go.sum

# Build mode: `make build` compiles debug (fast, runtime checks on) — right
# for development and CI. `make release` rebuilds into var/bin with
# -d:release (optimized) for benching and production; `make build` swaps
# the debug binaries back. Go components are unaffected (I/O-bound).
# A mode switch makes shipped Nim targets stale, not unrelated binaries.
NIMFLAGS ?=
MODE := var/bin/.build-flags

# A Wails-based desktop UI lives outside this repository (gokr/niffler-ui) as
# an experimental side project: unmaintained right now, not built, installed or
# tested from here, and never consulted by `make all`/`make build`/`make test`.
# niffler-tui is the client that ships.
BUILD_LOCK := bash scripts/with-build-lock.sh
TEST_LOCK  := bash scripts/with-build-lock.sh -s
# Per-file recipes lock themselves unless a held lock is already active
# (the `components` aggregate holds one exclusive lock around the whole
# build generation and exports this marker to the inner sub-make).
BUILD_WRAP = $(if $(NIF_LOCK_HELD),,$(BUILD_LOCK))

# store-sqlite compiles C for sqlite-vec, and that C does `#include "sqlite3.h"`
# while mattn/go-sqlite3 ships the amalgamation as `sqlite3-binding.h`. Point
# cgo at mattn's own header — never the system one, which is a different SQLite
# version than the one mattn links in. Shared here so the build and `make
# gotest` cannot drift apart.
#
# The snippet is spliced into a single-quoted `bash -c '...'` recipe, so it must
# contain NO single quotes of its own — they would close the outer quoting and
# fail with a bare "syntax error: unexpected end of file". It also avoids double
# quotes around go's -f format: they survive as literal characters, so the path
# ends up as ""/path/to/mod"" and cp reports a missing file. A module path has
# no spaces, so the format needs no quoting at all. mattn ships the header
# read-only, so `cp` lands a 444 file that a second run cannot overwrite —
# remove it first and make the shim writable, or every build after the first
# fails with "Permission denied".
#
# `go mod download` comes first and is load-bearing: `go list -m` reports the
# Dir of a module that go.mod names but nobody has fetched as EMPTY with exit
# status 0 — it does not download to answer the query. On a cold module cache
# (every fresh CI runner: nothing to restore, since there is no go.sum at the
# repo root) that made every build die with "cannot locate mattn/go-sqlite3"
# a second before the build that would have fetched it.
SQLITE_VEC_INC = shim="$${TMPDIR:-/tmp}/niffler-sqlite-inc"; mkdir -p "$$shim"; \
	go mod download github.com/mattn/go-sqlite3; \
	mattn=$$(go list -m -f={{.Dir}} github.com/mattn/go-sqlite3); \
	[ -n "$$mattn" ] || { echo "store-sqlite: cannot locate mattn/go-sqlite3 (run go mod download in components/store-sqlite)" >&2; exit 1; }; \
	rm -f "$$shim/sqlite3.h"; cp "$$mattn/sqlite3-binding.h" "$$shim/sqlite3.h"; \
	chmod u+w "$$shim/sqlite3.h"

.DEFAULT_GOAL := all

.PHONY: help all build components components-inner run down down-here \
         test test-server test-bench test-bash test-sdk-pump test-store test-store-tidb test-builder test-console test-plugins test-skills test-fetch \
        test-models test-embed-chain test-provider test-observe test-logfile test-hooks test-hooks-veto test-hookpolicy-unit test-core test-discover test-cli test-jev test-von \
        test-systemprompt test-grep test-git test-edit test-expert test-mcp test-uireg test-heartbeat test-fleet-admission test-taskpolicy test-codingartifact test-server-lifecycle test-fleet \
        test-retry-unit test-ctx-accounting test-context-status test-compaction \
        test-compaction-pack \
        test-arbitration test-approval-breaker test-core-config \
        test-toolpair-unit test-toolpair-heal test-dotenv test-dotenv-ts \
        test-autostart test-smoke smoke clean gotest \
        install uninstall install-tui \
        setup doctor recover install-go install-nim \
        install-node install-native-deps install-nim-deps check-nim-deps \
        install-tools install-lsp install-jev von-up von-down

.PHONY: help-tests help-advanced build-release release stop stop-all test-go

help:
	@echo 'Niffler — everyday commands (default: build)'
	@echo ''
	@echo 'Build and install'
	@echo '  build           Debug binaries; incremental, no dependency installation'
	@echo '  build-release   Optimized local binaries; NOT a tag or GitHub release'
	@echo '  install         Build + PATH wrappers; optionally install the TUI'
	@echo '  uninstall       Remove PATH wrappers; keep data and installed plugins'
	@echo '  clean           Remove shipped build/test artifacts and compiler caches'
	@echo '                  Plugin binaries, store, benchmarks, logs and var/build/ survive'
	@echo ''
	@echo 'Run and inspect'
	@echo '  run             Build + interactive admin shell (not the chat UI)'
	@echo '  stop            Stop THIS checkout and its bus; preserve all data'
	@echo '  ram             Show memory usage of running Niffler stacks'
	@echo ''
	@echo 'Verify and set up'
	@echo '  test            Full gate: bus contracts + Go/vet + benchmark and fleet unit tests'
	@echo '  test-clean      Isolated regression test for data-safe cleanup'
	@echo '  setup           Install platform prerequisites (may use sudo/network)'
	@echo '  doctor          Report prerequisites and optional capabilities'
	@echo '  doctor-build    Check build prerequisites (no binaries required)'
	@echo '  doctor-runtime  Check shipped and registered executables (live registry)'
	@echo ''
	@echo 'More: make help-tests | make help-advanced'
	@echo 'Compatibility aliases remain available: all, release, down-here, gotest.'

help-tests:
	@echo 'Tests (private NATS servers and isolated runtime roots)'
	@echo '  test / test-server   Same full gate; includes Go/vet and native Fleet tests'
	@echo '  test-go              Go unit tests + vet; race detector on audited packages'
	@echo '  test-bench           Node benchmark unit tests; not a model eval, and not'
	@echo '                       part of make test (they SIGKILL matched processes)'
	@echo '  test-embed-chain     The embed-model chain: a provider record's embedModel'
	@echo '                       reaches the models catalog (never the chat list)'
	@echo '  test-clean           Cleanup contract only; no full build or live store access'
	@echo '  test-fleet           Mocked provisioning tests; no real SSH/VM mutations'
	@echo '  test-fleet-tasks     Two-instance task smoke (real bus/runners, mock model)'
	@echo '  test-fleet-admission Durable admission + receipt contracts'
	@echo '  test-fleet-faults    Record/dispatch/append/ack crash windows'
	@echo '  test-server-lifecycle  Isolated server lifecycle contract'
	@echo '  test-<component>     Focused contracts, e.g. test-store, test-core, test-edit'
	@echo '  test-store-tidb       Needs NIF_STORE_TIDB_DSN pointing at a test database'
	@echo '  live-smoke           OPT-IN: real provider calls, spends tokens'
	@echo '  smoke               Legacy alias for test-smoke'
	@echo ''
	@echo 'Overrides: TEST_JOBS=N (bus pool), CORES=N (default pool sizing)'
	@echo 'Contract logs: var/test-logs/. Most focused targets also build shipped binaries.'

help-advanced:
	@echo 'Optional installation (network access; some targets need privileges)'
	@echo '  install-tui          install WITH_TUI=1'
	@echo '  install-lsp          Language servers (ALL=1 for unattended installation)'
	@echo '  install-tools        Optional agent CLI toolkit'
	@echo '  install-jev          Optional Von runtime (~5.4 GB); not part of setup'
	@echo '  install-sandbox-profile / uninstall-sandbox-profile'
	@echo '                       Optional AppArmor configuration for bubblewrap'
	@echo '  install-go / install-nim / install-node / install-native-deps / install-nim-deps'
	@echo '                       Individual installers; Node is opt-in (not in setup)'
	@echo '  von-up / von-down    Persist/remove supervised Von launcher (live harness needed)'
	@echo ''
	@echo 'Disruptive operations — not cleanup'
	@echo '  recover              Rebuild, restart interactively, DELETE spawned-component'
	@echo '                       records; conversations survive (legacy UI stop is global)'
	@echo '  stop-all             GLOBAL: stop harnesses and NATS across checkouts'
	@echo '                       Legacy alias: down. Prefer stop for normal use.'
	@echo ''
	@echo 'Install overrides: NIF_BIN_DIR=~/bin WITH_TUI=1 FORCE=1'
	@echo 'Build internals: components, components-inner, check-nim-deps; prefer build.'
	@echo 'Aliases: all=build, release=build-release, down-here=stop, gotest=test-go.'

# Clear public names; retain historical spellings for scripts and CI.
build-release: release
stop: down-here
stop-all: down
test-go: gotest

all: build

# ---------------------------------------------------------------------------
# core + components

var/bin:
	@mkdir -p var/bin

var/bin/niffler: $(CORE_NIM) $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) -o:$@ core/niffler.nim

var/bin/session: $(CORE_NIM) $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) -o:$@ core/session.nim

# store-sqlite — the storage engine (docs/research/STORE_V2.md M3): the
# DEFAULT, selected at boot via NIF_STORE_BACKEND=sqlite (unset means sqlite;
# the Nim/bitbarrel engine was removed in 0.4.0).
#
# cgo is deliberate (docs/research/STORE_V2.md "Driver"): mattn/go-sqlite3
# vendors the SQLite amalgamation and sqlite-vec-go-bindings vendors its C, so
# the only prerequisite is a C compiler — which building Nim already needs.
# No libsqlite3-dev, no runtime .so, no extension loading.
#
# That claim needs one include path to hold. sqlite-vec's cgo package compiles
# its own C with `-DSQLITE_CORE`, which makes its header `#include "sqlite3.h"`,
# while mattn ships the amalgamation as `sqlite3-binding.h` — so a bare C
# compiler is NOT enough and the build dies with "sqlite3.h: No such file or
# directory". Installing libsqlite3-dev would satisfy it but compile the
# extension against the SYSTEM SQLite, a different version from the one mattn
# links in (3.45 vs its vendored 3.46 at the time of writing) — an ABI mismatch
# waiting to happen. Instead point cgo at mattn's own amalgamation header,
# resolved through `go list` so it follows whatever version go.mod pins. Nothing
# is copied into the repo or the module cache; the shim dir is rebuilt per build.
#
# -tags sqlite_fts5 is NOT optional: mattn ships FTS5 off by default, and the
# store's search index (migration 00002, `docs_fts`) is built on it — without
# the tag `CREATE VIRTUAL TABLE … USING fts5` fails at boot.
var/bin/store-sqlite: $(wildcard components/store-sqlite/*.go) components/store-sqlite/go.mod components/store-sqlite/go.sum \
    $(wildcard components/store-sqlite/migrations/*.sql) $(SDK_GO) | var/bin
	@$(BUILD_WRAP) bash -c 'set -e; cd components/store-sqlite; \
		$(SQLITE_VEC_INC); \
		CGO_ENABLED=1 CGO_CFLAGS="-I$$shim" go build -tags sqlite_fts5 -o ../../var/bin/store-sqlite .'

# store-tidb — the TiDB/MySQL engine (M4): a network-shared store, many
# harnesses can serve from one cluster. Selected at boot
# via NIF_STORE_BACKEND=tidb; needs NIF_STORE_TIDB_DSN. Pure Go, no cgo.
var/bin/store-tidb: $(wildcard components/store-tidb/*.go) components/store-tidb/go.mod components/store-tidb/go.sum \
    $(wildcard components/store-tidb/migrations/*.sql) $(SDK_GO) | var/bin
	$(BUILD_WRAP) bash -c 'cd components/store-tidb && go build -o ../../var/bin/store-tidb .'

var/bin/bash: $(call NIM_SRCS,bash) $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/bash/main.nim

var/bin/edit: components/edit/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/edit/main.nim

# Write arbitration (docs/research/WRITE-ARBITRATION.md): the lock table core's
# dispatch gate consults before a mutating tool runs.
var/bin/locks: components/locks/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/locks/main.nim

# Language-server seam (docs/OCTOFRIEND-STEAL.md): one `lsp` tool over any
# configured stdio server; the registry is data, languages are never code.
var/bin/lsp: $(call NIM_SRCS,lsp) $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/lsp/main.nim

# Repomap (docs/research/REPOMAP.md): ranked workspace map; the C in csrc/
# is pulled in by ts.nim's {.compile.} pragmas (this list is rebuild
# tracking only).
REPOMAP_CSRC := $(wildcard components/repomap/csrc/tree_sitter/lib/src/*.c) \
  $(wildcard components/repomap/csrc/tree_sitter/lib/src/unicode/*.h) \
  components/repomap/csrc/go/parser.c \
  components/repomap/csrc/python/parser.c components/repomap/csrc/python/scanner.c \
  components/repomap/csrc/typescript/parser.c components/repomap/csrc/typescript/scanner.c \
  components/repomap/csrc/javascript/parser.c components/repomap/csrc/javascript/scanner.c \
  components/repomap/csrc/c/parser.c \
  components/repomap/csrc/cpp/parser.c components/repomap/csrc/cpp/scanner.c \
  components/repomap/csrc/rust/parser.c components/repomap/csrc/rust/scanner.c \
  components/repomap/csrc/ruby/parser.c components/repomap/csrc/ruby/scanner.c
var/bin/repomap: components/repomap/main.nim components/repomap/tags.nim \
    components/repomap/score.nim components/repomap/repomap.nim \
    components/repomap/ts.nim $(REPOMAP_CSRC) $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/repomap/main.nim

# Repomap tags seam (docs/research/REPOMAP.md): tree-sitter C runtime + 3
# grammars vendored under csrc/ (wasm excluded); the {.compile.} pragmas in
# ts.nim pull the C in and headers resolve via --cincludes. Queries live in
# components/repomap/queries. The native Nim tier needs no C.
var/bin/test_t_repomap_tags: tests/t_repomap_tags.nim components/repomap/tags.nim \
    components/repomap/score.nim components/repomap/repomap.nim \
    components/repomap/ts.nim $(REPOMAP_CSRC) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk \
	  -o:$@ tests/t_repomap_tags.nim

var/bin/test_t_repomap_score: tests/t_repomap_score.nim components/repomap/tags.nim \
    components/repomap/score.nim components/repomap/repomap.nim $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk \
	  -o:$@ tests/t_repomap_score.nim

var/bin/test_t_repomap: tests/t_repomap.nim components/repomap/main.nim \
    components/repomap/tags.nim components/repomap/score.nim \
    components/repomap/repomap.nim components/repomap/ts.nim $(REPOMAP_CSRC) \
    $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/t_repomap.nim

# A test that imports a component's source (here: the pure root/marker seam)
# must rebuild when that source changes, exactly like the component itself.
var/bin/test_t_lsp: $(call NIM_SRCS,lsp)

# Background processes with an owner: start once, poll incremental output,
# kill explicitly (docs/OCTOFRIEND-STEAL.md, "Steal 5 follow-up").
var/bin/processes: components/processes/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/processes/main.nim

var/bin/heartbeat: components/heartbeat/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/heartbeat/main.nim

# Provisioning is opt-in; a stock harness starts neither fleet nor heartbeat.
var/bin/fleet: components/fleet/process_service.sh $(call NIM_SRCS,fleet) $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/fleet/main.nim

var/bin/test_t_fleet: $(call NIM_SRCS,fleet) var/bin/fleet
var/bin/test_t_fleet_tasks: $(call NIM_SRCS,fleet) var/bin/fleet
var/bin/test_t_fleet_admission: $(SDK_NIM) $(CORE_NIM)
var/bin/test_t_fleet_admission_e2e: $(CORE_NIM) $(SDK_NIM) var/bin/session var/bin/niffler
var/bin/test_t_taskpolicy: $(SDK_NIM) $(CORE_NIM)
var/bin/test_t_codingartifact: $(SDK_NIM) $(CORE_NIM)
var/bin/test_t_taskpolicy_e2e: $(CORE_NIM) $(SDK_NIM) var/bin/session var/bin/niffler
var/bin/test_t_fleet_heartbeat: $(call NIM_SRCS,fleet) var/bin/nats-server
var/bin/test_t_fleet_faults: $(call NIM_SRCS,fleet) var/bin/fleet var/bin/fixture-fleet-fault-store
var/bin/cli: $(call NIM_SRCS,cli)
var/bin/test_t_relay: $(call NIM_SRCS,cli) var/bin/cli

var/bin/grep: components/grep/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/grep/main.nim

var/bin/git: components/git/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/git/main.nim

var/bin/mcp: $(wildcard components/mcp/*.go) components/mcp/go.mod components/mcp/go.sum $(SDK_GO) | var/bin
	$(BUILD_WRAP) bash -c 'cd components/mcp && go build -o ../../var/bin/mcp .'

var/bin/mcp-bridge: $(wildcard components/mcp-bridge/*.go) components/mcp-bridge/go.mod components/mcp-bridge/go.sum $(SDK_GO) | var/bin
	$(BUILD_WRAP) bash -c 'cd components/mcp-bridge && go build -o ../../var/bin/mcp-bridge .'

var/bin/builder: components/builder/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/builder/main.nim

var/bin/plugins: $(call NIM_SRCS,plugins) $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/plugins/main.nim

var/bin/config: components/config/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/config/main.nim

var/bin/skills: components/skills/main.nim \
    $(wildcard skills/*/SKILL.md) $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/skills/main.nim

var/bin/systemprompt: components/systemprompt/main.nim \
    components/systemprompt/baseprompt.txt $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/systemprompt/main.nim

var/bin/recall: components/recall/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/recall/main.nim

var/bin/memory: components/memory/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/memory/main.nim

var/bin/goal: components/goal/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/goal/main.nim

var/bin/compaction: components/compaction/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/compaction/main.nim

var/bin/jev: components/jev/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/jev/main.nim

var/bin/von: components/von/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/von/main.nim

var/bin/fetch: components/fetch/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/fetch/main.nim

var/bin/observe: components/observe/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/observe/main.nim

var/bin/logfile: components/logfile/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/logfile/main.nim

var/bin/console: components/console/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/console/main.nim

var/bin/cli: components/cli/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/cli/main.nim

var/bin/llm-openai: components/llm-openai/main.go components/llm-openai/go.mod components/llm-openai/go.sum $(SDK_GO) | var/bin
	$(BUILD_WRAP) bash -c 'cd components/llm-openai && go build -o ../../var/bin/llm-openai .'

# nats-server — the bus itself as a first-class component: a faithful rebuild
# of the official binary (in-process server library), so `make build` alone
# satisfies the NATS dependency (core prefers it over PATH, core/niffler.nim).
var/bin/nats-server: $(wildcard components/nats/*.go) components/nats/go.mod components/nats/go.sum | var/bin
	$(BUILD_WRAP) bash -c 'cd components/nats && go build -o ../../var/bin/nats-server .'

var/bin/models: $(call GO_SRCS,models) components/models/seed.json $(SDK_GO) | var/bin
	$(BUILD_WRAP) bash -c 'cd components/models && go build -o ../../var/bin/models .'

var/bin/provider: $(call GO_SRCS,provider) $(SDK_GO) | var/bin
	$(BUILD_WRAP) bash -c 'cd components/provider && go build -o ../../var/bin/provider .'

var/bin/llm: $(call GO_SRCS,llm) $(SDK_GO) | var/bin
	$(BUILD_WRAP) bash -c 'cd components/llm && go build -o ../../var/bin/llm .'

var/bin/agent: components/agent/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/agent/main.nim

# hooks — operator shell commands on selected bus events (off by default in
# the runtime manifest, but built and tested: t_hooks needs the binary).
var/bin/hooks: components/hooks/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/hooks/main.nim

# expert — advisory peer (docs/research/EXPERT.md): follows one session, LLM-judged,
# turn-bound steer. Inert until expert_follow names a target.
var/bin/expert: components/expert/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/expert/main.nim

# Native guest compiler/supervisor: no embedded VM/compiler-source dependency.
var/bin/fabric-exec: components/fabric/executor.nim components/fabric/fabricguest/fabricguest.nim components/fabric/fabricguest/fabricmeta.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/fabric/executor.nim

var/bin/fabric: components/fabric/fabric.nim components/fabric/framing.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/fabric/fabric.nim

# dialog (the SDK-free bash demo) lives in examples/dialog/ now — out of the
# shipped build; see its README. It was the only reason natscli/jq/zenity
# were ever installed.
# Fail helpfully, not with 'cannot open file: regex' mid-build: the Nim
# packages live in the nimble store (make setup / install-nim-deps puts them
# there), and a fresh clone — or a pull that adds a dependency — trips this
# check first with the exact fix.
check-nim-deps:
	@missing=""; for pkg in yaml htmlparser checksums regex natsnim; do \
		ls -d "$(HOME)/.nimble/pkgs2/$$pkg"-* >/dev/null 2>&1 || missing="$$missing $$pkg"; \
	done; \
	if [ -n "$$missing" ]; then \
		echo "nimble packages missing:$$missing — run 'make install-nim-deps' (or 'make setup')"; \
		exit 1; \
	fi

SHIPPED_BINS := var/bin/niffler var/bin/session var/bin/store-sqlite var/bin/store-tidb var/bin/bash \
	var/bin/niffler-sandbox \
	var/bin/edit var/bin/locks var/bin/lsp var/bin/repomap var/bin/processes var/bin/heartbeat var/bin/fleet var/bin/grep var/bin/git \
	var/bin/builder var/bin/plugins var/bin/config var/bin/skills var/bin/fetch var/bin/jev var/bin/von var/bin/local-embed \
	var/bin/observe var/bin/logfile var/bin/console \
	var/bin/cli var/bin/llm-openai var/bin/models var/bin/provider var/bin/llm \
	var/bin/agent var/bin/expert var/bin/fabric var/bin/fabric-exec var/bin/systemprompt \
	var/bin/recall var/bin/memory var/bin/goal var/bin/compaction \
	var/bin/hooks var/bin/nats-server \
	var/bin/mcp var/bin/mcp-bridge

GO_BINS := $(addprefix var/bin/,store-sqlite store-tidb llm-openai models provider llm nats-server mcp mcp-bridge)
$(filter-out $(GO_BINS),$(SHIPPED_BINS)): $(MODE)

# Check effective flags on every build, but preserve the stamp mtime when
# they match. The lock covers both the stamp and the entire build. Run the
# stamp before the inner make so it sees the new mtime on its first stat.
.PHONY: build-flags
build-flags: | var/bin
	@set -e; printf '%s\n' "$$NIMFLAGS" > $(MODE).tmp; \
	if cmp -s $(MODE).tmp $(MODE); then rm -f $(MODE).tmp; \
	else mv -f $(MODE).tmp $(MODE); fi

# Direct binary targets also work in a new checkout.
$(MODE): | var/bin
	$(BUILD_WRAP) $(MAKE) --no-print-directory build-flags

export NIMFLAGS
components:
	$(BUILD_LOCK) env NIF_LOCK_HELD=1 $(MAKE) --no-print-directory build-with-flags

.PHONY: build-with-flags
build-with-flags: build-flags
	@$(MAKE) --no-print-directory components-inner

components-inner: check-nim-deps $(SHIPPED_BINS)

build: components

release:
	@$(MAKE) --no-print-directory components NIMFLAGS=-d:release
	@echo "Optimized binaries in var/bin; 'make build' restores debug binaries."

# CLI/terminal integration: niffler-prefixed symlinks + the on-demand
# niffler-tui wrapper in a user bin dir (see scripts/install.sh — never
# component binaries, so PATH cannot be shadowed by grep/git/edit/...).
install: build
	./scripts/install.sh

uninstall:
	./scripts/install.sh --uninstall

# install-tui = install WITH_TUI=1: the terminal client installs through the
# plugin lifecycle like any other package (see scripts/install.sh).
install-tui:
	$(MAKE) --no-print-directory install WITH_TUI=1

# ---------------------------------------------------------------------------
# run / test

run: build
	./var/bin/niffler

# ram: how much memory is a running Niffler stack? harness + nats + every
# spawned component + session runners + clients (tui/cli/console/ui),
# grouped per stack (dev clone vs nifflerprod vs bench private harnesses).
# See scripts/niffler-ram.sh for the membership rule (exe under var/bin —
# a PPID walk would miss the tui parent and the bench driver's bus).
ram:
	bash scripts/niffler-ram.sh

# down: stop every harness/component of this repo plus the bus. Needed when
# a stray detached core (e.g. one autostarted by a UI whose terminal is gone)
# keeps var/barrel-db.lock and a fresh harness's store refuses to start.
# Bracketed patterns avoid pkill matching this recipe's own shell; killing
# all nats-server instances is intentional: orphaned buses outlive their
# harness (see AGENTS.md) and cannot be matched by path.
down:
	@pkill -f "var/bin/[n]iffler" 2>/dev/null; \
	 pkill -f "niffler/var/[b]in" 2>/dev/null; \
	 pkill -f "niffler-[u]i" 2>/dev/null; \
	 pkill -x nats-server 2>/dev/null; \
	 sleep 1; echo "down: harnesses, components and nats-server stopped"

# down-here: the scoped variant — kills only processes whose executable
# lives under this root's var/bin (plus this root's spawned bus via
# var/nats-pid), so bench worktrees, other clones and their private buses
# survive. See scripts/down-here.sh for the pinning rules; the global
# `down` above stays for the stray-everything case.
down-here:
	@bash scripts/down-here.sh "$(ROOT)"

# The env every test binary runs under. NIF_REPO_ROOT/NIF_ROOT are what the
# Makefile has always passed; the `env -u` prefix is hygiene: a shell that
# EXPORTED .env (a harness-spawned shell, or anyone who `set -a`'d it) leaks
# NIF_OPENAI_* into every sandbox, where t_provider then legitimately finds a
# complete environment provider and fails two checks that assert a clean one.
# Tests that want a provider env set it themselves per component (see
# tests/t_provider.nim's environment cases).
TEST_ENV := env -u NIF_OPENAI_API_KEY -u NIF_OPENAI_BASE_URL \
                -u NIF_OPENAI_MODEL -u NIF_OPENAI_PROTOCOL -u NIF_PROVIDER \
                "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)"

# Bus-contract suite parallelism: a bounded pool over the isolated test
# binaries (each owns its NATS server + temp root). Override per run:
#   make test-server TEST_JOBS=1                 # sequential (old behavior)
#   make test-server TEST_JOBS=$(nproc)          # one job per core (old default)
# Half the cores by default: a pool job is not one process — it boots its own
# core/store/llm children, and several tests compile a fixture with `nim c` —
# so one job per core oversubscribes the box. That showed up as
# load-dependent failures (drain races in t_processes, fixture compiles
# timing out) rather than as useful speed.
CORES ?= $(shell (nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2) | head -1)
TEST_JOBS ?= $(shell c=$(CORES); n=$$((c / 2)); [ $$n -lt 2 ] && n=2; echo $$n)

var/bin/smoke: tests/smoke.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/smoke.nim

# ---------------------------------------------------------------------------
# tests: one binary per tests/*.nim; `make test-server` runs the whole suite
# through scripts/run-tests.sh in a bounded pool (TEST_JOBS, default half the
# cores — CORES overrides the machine reading, TEST_JOBS the pool depth).
# Runtime state and NATS are isolated per test, so individual test
# targets may run concurrently with each other and a live harness.
# Individual: make test-bash, test-store, test-store-sqlite, test-store-tidb,
# test-builder, test-console, test-plugins, test-skills, test-fetch,
# test-core, test-discover, test-cli, test-systemprompt,
# test-observe, test-logfile, test-models, test-grep,
# test-git, test-mcp, test-controls, test-smoke.

TEST_NIM  := tests/smoke.nim $(wildcard tests/t_*.nim)
TEST_BINS := $(patsubst tests/%.nim,var/bin/test_%,$(TEST_NIM))

# Test-only fixture components, built ONCE for the whole suite. Each session
# test copies one into its sandbox (tests/helpers.nim:fixtureBin); compiling
# them per sandbox started a dozen concurrent `nim c` runs per pooled gate and
# those died under load without any compiler output (issue #108, deterministic
# in CI). Not part of `build` — they are fixtures, not shipped components.
FIXTURE_BINS := var/bin/fixture-skills-baked var/bin/fixture-fleet-fault-store var/bin/ctxtest var/bin/ctxsink var/bin/fixture-mock-llm var/bin/fixture-compaction var/bin/fixture-mcp-server var/bin/fixture-slow-lsp var/bin/fixture-image-tool var/bin/fixture-embed-source var/bin/fixture-component-death var/bin/fixture-sdk-pump var/bin/fixture-advisor

var/bin/fixture-embed-source: tests/fixtures/embed_source.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/fixtures/embed_source.nim

var/bin/fixture-fleet-fault-store: tests/fixtures/fleet_fault_store.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/fixtures/fleet_fault_store.nim

# Issue #116: a component whose tool blocks forever, so a test can SIGKILL it
# with the call in flight and check that the caller fails fast instead of
# waiting out the tool cap.
var/bin/fixture-component-death: tests/fixtures/component_death.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/fixtures/component_death.nim

var/bin/fixture-skills-baked: components/skills/main.nim $(wildcard skills/*/SKILL.md) $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -d:skillsBundledDir=$(ROOT)/var/no-bundled-fixture-tree -o:$@ components/skills/main.nim

var/bin/ctxtest: components/ctxtest/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/ctxtest/main.nim

# A busy `lsp` stand-in (answers only after SLOW_LSP_MS): pins the contract
# that a mutation never waits for the language server's ack.
var/bin/fixture-slow-lsp: tests/fixtures/slow_lsp.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/fixtures/slow_lsp.nim

var/bin/ctxsink: components/ctxtest/sink.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ components/ctxtest/sink.nim

var/bin/fixture-mock-llm: tests/mock_llm.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/mock_llm.nim

var/bin/fixture-compaction: tests/compaction_contract/fixture.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/compaction_contract/fixture.nim

# A dependency-free stdio MCP server (t_mcp and t_cli_run both need one).
var/bin/fixture-mcp-server: tests/fixtures/mcp_server.nim $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) -o:$@ tests/fixtures/mcp_server.nim

# A component that returns images on its tool results: no shipped component
# does (yet), and the contract under test (docs/WIRE.md "Tool results") is
# core's, so t_tool_images needs a producer to hand core results it could not
# otherwise be shown.
var/bin/fixture-image-tool: tests/fixtures/image_tool.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/fixtures/image_tool.nim

# The Nim pump's two concurrency seams (t_sdk_pump): a blocking handler that
# calls tick() must serve a queued call; one inside withExclusive must not.
var/bin/fixture-sdk-pump: tests/fixtures/sdk_pump.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/fixtures/sdk_pump.nim

# A gated tool + the hidden advisory tool the dispatch gate asks before the
# human answers (x-harness.advisory, t_advisory_gate).
var/bin/fixture-advisor: tests/fixtures/advisory_tool.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/fixtures/advisory_tool.nim

var/bin/test_%: tests/%.nim tests/helpers.nim $(SDK_NIM) $(CORE_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ tests/$*.nim

# The sandbox launcher (sandbox/) is a helper binary, not a component: it has
# no NATS surface and is exec'd by a component. Not in the manifest.
var/bin/test_t_sandbox: tests/t_sandbox.nim sandbox/policy.nim $(NIM_CONF)
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) -o:$@ tests/t_sandbox.nim

var/bin/niffler-sandbox: sandbox/main.nim sandbox/policy.nim sandbox/landlock.nim $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) -o:$@ sandbox/main.nim

var/bin/test_t_schema_validation: core/schema_validation.nim

var/bin/test_t_catalog: core/catalog.nim core/schema_validation.nim

var/bin/test_t_core_requests: $(wildcard core/*.nim)

var/bin/test_t_approval_manifest: core/approval.nim core/catalog.nim

var/bin/test_t_retry_unit: core/retry.nim

var/bin/test_t_supervisor_backoff: core/supervisor.nim core/catalog.nim
var/bin/test_t_supervisor_setpriv: core/supervisor.nim core/catalog.nim sdk/niffler/procutil.nim

var/bin/test_t_ctx_accounting: core/conversation.nim core/compaction.nim
var/bin/test_t_context_status: $(wildcard core/*.nim) var/bin/niffler

# The attachment contract is pure (core/attachments.nim); the end-to-end
# suite drives a full core, and its runner is a separate binary — rebuild
# both before either test binary so a stale runner cannot pass a stale test.
var/bin/test_t_attachments_unit: core/attachments.nim

var/bin/test_t_attachments: core/conversation.nim core/attachments.nim \
    var/bin/session var/bin/niffler

# Tool-produced images (docs/WIRE.md "Tool results"): the contract is core's
# (validation, storage, projection, elision), so the runner and core must be
# current before the test binary.
var/bin/test_t_tool_images: core/conversation.nim core/attachments.nim \
    var/bin/session var/bin/niffler var/bin/fixture-image-tool

var/bin/test_t_context_drains: core/conversation.nim
var/bin/test_t_toolpair_unit: core/conversation.nim
var/bin/test_t_transcript_safety: var/bin/fixture-fleet-fault-store

# The repair is core's (a projection rule) but its proof is end to end: a real
# sandbox conversation whose stored transcript lost a tool result must run
# again against a provider that enforces pairing.
var/bin/test_t_toolpair_heal: core/conversation.nim core/dispatch.nim \
    var/bin/session var/bin/niffler var/bin/fixture-mock-llm
var/bin/test_t_discover: core/catalog.nim

# Drives the real llm + models binaries in a sandbox against a fake provider:
# a stale llm would pass the docs but fail the contract this test pins, so
# rebuild both before the test binary.
var/bin/test_t_llm_modelpin: var/bin/llm var/bin/models

# Same contract shape, other failure: a conversation's PROVIDER pin must never
# be answered by another backend when the registry cannot resolve it.
var/bin/test_t_provider_pin: var/bin/llm var/bin/models

# The full gate, self-contained: core + components + the bus-contract suite
# (each test owns a private NATS server and a temporary root).
#
# Deliberately NOT test-bench. Those Node tests drive host-scoped process
# surgery — `bench/tests/kill-run.test.mjs` executes `scripts/kill-run.sh`,
# which scans /proc and SIGKILLs what it matches — and an unscoped match there
# once killed the invoking user's whole session (gnome-shell, the session bus,
# every application) in the middle of an ordinary `make test`. A gate that runs
# with the user's session authority must not do that. Bench coverage is opt-in
# via `make test-bench`; CI runs it as its own step, where the runners ship Node.
test: test-server

# The bus-contract suite: one test per component + smoke + the Go unit tests.
#
# Deliberately does NOT depend on test-bench: the suite is pure Nim/Go and a
# stock harness install has no Node — requiring it made `make test-server`
# abort with `node: command not found` before running a single contract test.
# `make test` does not pull it in either (see the note above): these are Node
# tests that stop processes by scanning /proc, so they stay opt-in here and CI
# runs them as their own step, so the benchmark adapters keep their coverage.
test-bench:
	@mkdir -p var
	@if ! command -v node >/dev/null 2>&1; then \
		echo "test-bench: SKIPPED — Node is not installed (only the benchmark"; \
		echo "  adapters need it; the bus-contract gate does not). Run"; \
		echo "  'make install-node' to cover them."; \
	else \
		node --test bench/tests/*.test.mjs; \
	fi

.PHONY: test-clean
test-clean: var/bin/test_t_clean
	$(TEST_LOCK) $(TEST_ENV) ./var/bin/test_t_clean

test-fleet: build var/bin/test_t_fleet
	$(TEST_LOCK) $(TEST_ENV) ./var/bin/test_t_fleet

test-fleet-registry: build var/bin/test_t_fleet_registry
	$(TEST_LOCK) $(TEST_ENV) ./var/bin/test_t_fleet_registry

test-fleet-tasks: build var/bin/test_t_fleet_tasks
	$(TEST_LOCK) $(TEST_ENV) ./var/bin/test_t_fleet_tasks

test-fleet-admission: build var/bin/test_t_fleet_admission
	$(TEST_LOCK) $(TEST_ENV) ./var/bin/test_t_fleet_admission

test-taskpolicy: build var/bin/test_t_taskpolicy
	$(TEST_LOCK) $(TEST_ENV) ./var/bin/test_t_taskpolicy

test-codingartifact: build var/bin/test_t_codingartifact
	$(TEST_LOCK) $(TEST_ENV) ./var/bin/test_t_codingartifact

test-fleet-faults: build var/bin/test_t_fleet_faults
	$(TEST_LOCK) $(TEST_ENV) ./var/bin/test_t_fleet_faults

test-server: build $(TEST_BINS) $(FIXTURE_BINS) gotest
	$(TEST_LOCK) $(TEST_ENV) NIF_TEST_JOBS=$(TEST_JOBS) \
		bash scripts/run-tests.sh -- $(TEST_BINS)

test-bash:    build var/bin/test_t_bash    ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_bash
test-sdk-pump: build var/bin/test_t_sdk_pump var/bin/fixture-sdk-pump ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_sdk_pump
test-store:   build var/bin/test_t_store   ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_store
# Same bus-contract test against the TiDB engine — needs a live server:
# NIF_STORE_TIDB_DSN=root@tcp(127.0.0.1:4000)/test (docker run -p 4000:4000 pingcap/tidb).
test-store-tidb: build var/bin/test_t_store
	@if [ -z "$$NIF_STORE_TIDB_DSN" ]; then \
		echo "SKIP: test-store-tidb — set NIF_STORE_TIDB_DSN (e.g. \"root@tcp(127.0.0.1:4000)/test\")"; \
	else \
		$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" \
			NIF_STORE_BIN="$(ROOT)/var/bin/store-tidb" ./var/bin/test_t_store; \
	fi
test-builder: build var/bin/test_t_builder ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_builder
test-branch: build var/bin/test_t_branch var/bin/fixture-mock-llm ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_branch
test-console: build var/bin/test_t_console ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_console
test-plugins: build var/bin/test_t_plugins ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_plugins
test-dotenv:  build var/bin/test_t_dotenv ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_dotenv
# The same rule in the TypeScript SDK (the Go mirror runs inside `make gotest`).
# Optional like every Node target: a stock install has no Node.
test-dotenv-ts:
	@if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then \
		cd sdk/ts && npm run build --silent >/dev/null && node test/dotenv.test.js; \
	else echo "SKIP: test-dotenv-ts — node and npm are not installed"; fi
test-config:  build var/bin/test_t_config ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_config
test-skills:  build var/bin/test_t_skills var/bin/fixture-skills-baked ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_skills
test-jev: build var/bin/test_t_jev ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_jev
test-von: build var/bin/test_t_von ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_von
test-fetch:   build var/bin/test_t_fetch   ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_fetch
test-core:    build var/bin/test_t_core    ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_core
test-systemprompt: build var/bin/test_t_systemprompt ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_systemprompt
test-discover: build var/bin/test_t_discover ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_discover
test-profile: build var/bin/test_t_profile ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_profile
test-observe: build var/bin/test_t_observe ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_observe
test-logfile: build var/bin/test_t_logfile ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_logfile
test-recall:  build var/bin/test_t_recall  ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_recall
test-memory:  build var/bin/test_t_memory  ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_memory
# The end-to-end half: a real core + runner + memory, asserting a fact reaches a
# conversation's PERSISTED transcript unasked, appended after the user message,
# with the frozen system prompt untouched — and shared by a worktree.
var/bin/test_t_memory_live: tests/t_memory_live.nim tests/helpers.nim $(SDK_NIM) $(CORE_NIM) \
    var/bin/niffler var/bin/session var/bin/memory var/bin/fixture-mock-llm
test-memory-live: build var/bin/test_t_memory_live ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_memory_live
# Validation of the RETRIEVAL half: the store's vector path end to end (kNN
# ordering, model isolation, honest refusals) and — pinned as a
# regression test — scoped retrieval without cross-repository leakage
# (docs/research/MEMORY.md §7). NIF_STORE_BACKEND=tidb asserts that engine's
# explicit "unsupported" refusal instead.
test-memory-vector: build var/bin/test_t_memory_vector ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_memory_vector
# Validation of the ACCUMULATION half: selective collection (no automatic
# transcript-to-facts extractor), provenance, the subagent write rule, and the
# recall block reaching the persisted transcript without touching the prefix.
test-memory-feed: build var/bin/test_t_memory_feed ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_memory_feed
test-workspaces: build var/bin/test_t_workspaces ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_workspaces
test-hooks:  build var/bin/test_t_hooks  ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_hooks
test-hooks-veto: build var/bin/test_t_hooks_veto
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_hooks_veto
test-hookpolicy-unit: var/bin/test_t_hookpolicy_unit
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_hookpolicy_unit
# The compactor's prompt budgeting (components/compaction/pack.nim): pricing,
# whole-tool-group boundaries and the per-call chunking that keeps one
# auxiliary request inside the model window. Pure — no bus, no provider.
test-compaction-pack: var/bin/test_t_compaction_pack
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_compaction_pack
test-uireg:  build var/bin/test_t_uireg  ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_uireg
test-models:  build var/bin/test_t_models  ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_models

test-embed-chain: build var/bin/test_t_embed_chain var/bin/fixture-embed-source
	$(TEST_LOCK) $(TEST_ENV) ./var/bin/test_t_embed_chain
test-llm-modelpin: build var/bin/test_t_llm_modelpin ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_llm_modelpin
test-provider-pin: build var/bin/test_t_provider_pin ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_provider_pin
test-provider: build var/bin/test_t_provider ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_provider
test-cli: build var/bin/test_t_cli var/bin/test_t_cli_catalog
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_cli
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_cli_catalog
test-grep:    build var/bin/test_t_grep    ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_grep
test-git:     build var/bin/test_t_git     ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_git
test-esccancel: build var/bin/test_t_esccancel ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_esccancel
test-stalecancel: build var/bin/test_t_stalecancel ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_stalecancel
test-liveset: build var/bin/test_t_liveset ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_liveset
test-agentinherit: build var/bin/test_t_agentinherit ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_agentinherit
# The fixture MCP server (tests/fixtures/mcp_server.nim) is compiled by the
# test itself into the sandbox; t_mcp needs the mcp manager + bridge binaries.
test-mcp:     build var/bin/test_t_mcp     ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_mcp
test-edit:    build var/bin/test_t_edit    ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_edit
test-locks:   build var/bin/test_t_locks   ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_locks
# Two runs: the default must refuse and degraded opt-in must confine writes.
test-sandbox: build var/bin/test_t_sandbox var/bin/niffler-sandbox
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_sandbox
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" NIF_SANDBOX_ALLOW_DEGRADED=1 ./var/bin/test_t_sandbox
# Filesystem-tool confinement (issue #91 item 3): the pure reach-gate decision
# plus the real edit/grep components refusing what the policy excludes.
# The write side of durable memory. Recall is automatic; memory_remember is
# only ever called if the model thinks to call it, so a checkpoint (the one
# moment the harness knows something was learned) queues a bounded review
# prompt, rendered by the memory component and appended as ordinary history.
test-memory-review: build var/bin/test_t_memory_review var/bin/fixture-mock-llm var/bin/memory var/bin/compaction
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_memory_review
# Cross-conversation search + conversation discovery. The refusal that used to
# guard scope:all was incoherent (session_info already read any conversation's
# header); what replaced it is AUDIT — the reply names what it read.
test-history: build var/bin/test_t_history var/bin/fixture-mock-llm var/bin/recall
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_history
# Per-turn cost accounting and the soft spend budget (issue #82): the catalog
# prices every model already carried, and nothing read them.
test-cost: build var/bin/test_t_costmeter_unit var/bin/test_t_cost var/bin/fixture-mock-llm var/bin/models
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_costmeter_unit
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_cost
# Host-adjudicated completion claims (issue #151): a subagent's citations are
# checked against the receipts the host kept, and unverifiable ones are
# DOWNGRADED (never a status change) with false_completions counted.
test-evidence: build var/bin/test_t_evidence_unit var/bin/test_t_evidence var/bin/agent var/bin/fixture-mock-llm
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_evidence_unit
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_evidence
# The durable objective record (issue #52): the record survives compaction by
# being CITED, not paraphrased.
test-goal: build var/bin/test_t_goalrecord_unit var/bin/test_t_goal var/bin/goal var/bin/compaction var/bin/fixture-mock-llm var/bin/fixture-compaction
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_goalrecord_unit
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_goal
test-fsgate: build var/bin/test_t_fsgate_unit
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_fsgate_unit
test-skillcheck: build var/bin/test_t_skillcheck_unit
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_skillcheck_unit
test-fstools: build var/bin/test_t_sandbox_fstools var/bin/edit var/bin/grep var/bin/store-sqlite
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_sandbox_fstools
test-arbitration: build var/bin/test_t_arbitration ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_arbitration
test-approval-breaker: build var/bin/test_t_approval_breaker ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_approval_breaker
test-core-config: build var/bin/test_t_core_config ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_core_config
test-edit-lsp-slow: build var/bin/test_t_edit_lsp_slow var/bin/fixture-slow-lsp ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_edit_lsp_slow
test-vars:    build var/bin/test_t_vars    ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_vars
test-lsp:     build var/bin/test_t_lsp     ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_lsp
test-repomap: build var/bin/test_t_repomap_tags var/bin/test_t_repomap_score \
    var/bin/test_t_repomap ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_repomap_tags && env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_repomap_score && env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_repomap
test-server-lifecycle: var/bin/test_t_server
	$(TEST_LOCK) $(TEST_ENV) ./var/bin/test_t_server

test-heartbeat: build var/bin/ctxtest var/bin/test_t_heartbeat ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_heartbeat
test-processes: build var/bin/test_t_processes ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_processes
test-expert:  build var/bin/test_t_expert  ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_expert
test-parallel: build var/bin/test_t_parallel ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_parallel
test-component-death: build var/bin/test_t_component_death var/bin/fixture-component-death ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_component_death
test-buslife: build var/bin/test_t_buslife ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_buslife
test-provenance: build var/bin/test_t_provenance ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_provenance
test-stuck: build var/bin/test_t_stuck ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_stuck
test-smoke:   build var/bin/test_smoke     ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_smoke
test-autostart: build var/bin/test_t_autostart ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_autostart
test-fabric: build var/bin/test_t_fabric var/bin/test_t_fabric_frames var/bin/test_t_fabric_cancel ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_fabric_frames && env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" python3 tests/t_fabric_native.py && env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_fabric && env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_fabric_cancel
test-nested: build var/bin/test_t_nested var/bin/test_t_schema_validation ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_schema_validation && env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_nested
test-approval: build var/bin/test_t_approval_manifest ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_approval_manifest
# The prebuilt mock is a dependency, not a side effect: the test copies it
# into each probe sandbox instead of compiling it per probe (the load failure
# FIXTURE_BINS exists to prevent).
test-controls: build var/bin/test_t_controls var/bin/fixture-mock-llm ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_controls
test-retry-unit: build var/bin/test_t_retry_unit ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_retry_unit
test-ctx-accounting: build var/bin/test_t_ctx_accounting ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_ctx_accounting
test-context-status: build var/bin/test_t_context_status ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_context_status
test-prompthints: build var/bin/test_t_prompthints ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_prompthints
test-context-release: build var/bin/test_t_context_release var/bin/fixture-mock-llm ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_context_release
test-context-drains: build var/bin/test_t_context_drains ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_context_drains
test-toolpair-unit: build var/bin/test_t_toolpair_unit ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_toolpair_unit
# Durable tool dispatch records (issue #143): a turn killed mid-dispatch leaves
# evidence that the call was issued, and the repaired request says so.
test-toolintent: build var/bin/test_t_toolintent var/bin/cli var/bin/fixture-mock-llm
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_toolintent
test-toolpair-heal: build var/bin/test_t_toolpair_heal ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_toolpair_heal
test-compaction: build var/bin/test_t_compaction ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_compaction
# §8.7 conformance runner: suite run proves the shipped component; point
# third-party implementations at it with
#   ./var/bin/test_t_compaction_conformance --bin:PATH --tool:NAME
test-conformance: build var/bin/test_t_compaction_conformance ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_compaction_conformance
# §8 live gate: real provider, real summarization, continuity + recall +
# latency measured end to end. Not in the CI suite — spends tokens:
#   SYNTHETIC_API_KEY=... make live-smoke
live-smoke: build var/bin/test_compaction_live_smoke ; $(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_compaction_live_smoke

smoke: test-smoke  # legacy alias

# Go unit tests (models, provider, both llm adapters, sdk) — no shared runtime
# state, part of `make test`.
gotest:
	cd sdk/go && go test -race ./... && go vet ./...
	cd components/mcp && go test -race ./... && go vet ./...
	cd components/mcp-bridge && go test -race ./... && go vet ./...
	cd components/models && go test ./... && go vet ./...
	cd components/provider && go test ./... && go vet ./...
	cd components/llm && go test ./... && go vet ./...
	cd components/llm-openai && go test ./... && go vet ./...
	cd components/store-sqlite && bash -c 'set -e; $(SQLITE_VEC_INC); \
		CGO_ENABLED=1 CGO_CFLAGS="-I$$shim" go test -tags sqlite_fts5 ./... && \
		CGO_ENABLED=1 CGO_CFLAGS="-I$$shim" go vet -tags sqlite_fts5 ./...'
	cd components/store-tidb && go test ./... && go vet ./...
	cd components/nats && go test ./... && go vet ./...

# recover: rebuild binaries and wipe spawned-component records only.
# var/ also contains durable data (including conversations), not just builds.
recover: build
	@pkill -f "niffler-ui" 2>/dev/null; \
	 pkill -f "$(ROOT)/var/bin/niffler$$" 2>/dev/null; sleep 1; true
	./var/bin/niffler --recover

# Explicit build-output allowlist: never remove var/ itself. Preserve the
# store (including WAL/SHM/lock files), runtime state and var/build sources.
clean:
	$(BUILD_LOCK) bash -ec 'rm -f -- $(SHIPPED_BINS) $(TEST_BINS) $(FIXTURE_BINS) var/bin/smoke $(MODE) $(MODE).tmp var/bin/.mode; rm -rf -- var/nimcache nimcache'

# ---------------------------------------------------------------------------
# prerequisites

# Keep package-manager writes serial, including under make -j. Native headers
# and Clang must exist before Nimble builds Futhark and BitBarrel.
setup:
	@set -e; for target in install-native-deps install-nim install-nim-deps \
		install-go install-tools-rg; do \
		$(MAKE) --no-print-directory $$target; \
	done
	@echo "setup done — verify with 'make doctor', then 'make'"

define check_tool
	@if command -v $(1) >/dev/null 2>&1; then \
		echo "  $(1): OK"; \
	else \
		echo "  $(1): MISSING — run 'make $(2)'"; \
	fi
endef

.PHONY: doctor-build doctor-runtime
doctor-build:
	@bash scripts/check-nim-toolchain.sh
	@command -v nimble >/dev/null || { echo "nimble missing — run 'make install-nim'"; exit 1; }
	@command -v go >/dev/null || { echo "Go missing — run 'make install-go'"; exit 1; }
	@$(MAKE) --no-print-directory check-nim-deps

doctor-runtime:
	@status=0; for bin in $(SHIPPED_BINS); do \
		if [ ! -f "$$bin" ] || [ ! -x "$$bin" ]; then \
			echo "  MISSING or not executable: $$bin — run 'make build'"; status=1; \
		fi; \
	done; \
	if [ -x var/bin/cli ]; then \
		NIF_ROOT="$(ROOT)" ./var/bin/cli doctor-runtime || status=1; \
	else \
		echo '  Registered plugin and spawn binaries: UNKNOWN — CLI unavailable'; status=1; \
	fi; exit $$status

doctor:
	@echo "Prerequisites:"
	@bash scripts/check-nim-toolchain.sh || true
	$(call check_tool,nimble,install-nim)
	$(call check_tool,cc,install-native-deps)
	@# PCRE is gone for good: observe/logfile/processes use the pure-Nim regex
	@missing=""; for pkg in yaml htmlparser checksums regex natsnim; do \
		p=$$(nimble path $$pkg 2>/dev/null | tail -1); \
		[ -d "$$p" ] || missing="$$missing $$pkg"; \
	done; \
	if [ -z "$$missing" ]; then echo "  Nim packages: OK"; \
	else echo "  Nim packages MISSING:$$missing — run 'make install-nim-deps'"; fi
	$(call check_tool,go,install-go)
	@if [ -x var/bin/nats-server ]; then \
		echo "  nats-server: OK (bundled, var/bin)"; \
	else \
		echo "  nats-server: MISSING — 'make build' builds our own (components/nats); no external nats-server is ever used"; \
	fi
	@if node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 20 ? 0 : 1)' 2>/dev/null; then \
		echo "  node (20+): OK"; \
	else echo "  node: MISSING or too old — optional: only the bench adapter tests ('make test-bench') need it; 'make install-node' to add it"; fi
	$(call check_tool,npm,install-node)
	@echo "Optional (generally useful on the CLI):"
	$(call check_tool,jq,install-tools)
	$(call check_tool,rg,install-tools-rg)
	$(call check_tool,gh,install-tools)
	@echo "     agent CLI toolkit (yq, fd, fzf, bat, tree, htop, wget,"
	@echo "     zip, unzip, sqlite3, gh): 'make install-tools'"
	@echo "  (the bash dialog demo lives in examples/dialog — its nats CLI + zenity"
	@echo "   dependencies are its own; see examples/dialog/README.md)"
	@echo "  ts components: node + npm (above) — typescript comes from npm per build;"
	@echo "                  npm registry access needed for TS source/package recipes"
	@if [ -x var/jev-venv/bin/von ]; then \
		echo "  jev backend (Von): installed — 'make von-up' enables the supervised launcher"; \
	else \
		echo "  jev backend (Von): not installed (optional) — 'make install-jev', then 'make von-up'"; \
	fi
	@# The sandbox backend, probed the way the launcher probes it: a backend
	@# that starts commands but confines nothing must not read as available.
	@# Only meaningful once niffler-sandbox is built, so absent binaries report
	@# "run make build" rather than a false OK.
	@if [ -x var/bin/niffler-sandbox ]; then \
		if out=$$(var/bin/niffler-sandbox probe < /dev/null 2>/dev/null | tail -1); then \
			case "$$out" in \
			*'"backend":"bwrap"'*) echo "  sandbox backend: bwrap — confined bash can promise reads AND writes confined";; \
			*'"backend":"landlock"'*) echo "  sandbox backend: landlock — writes confined, reads UNCONFINED (see NIF_SANDBOX_ALLOW_DEGRADED)";; \
			*) echo "  sandbox backend: UNAVAILABLE — $${out:-no answer}; a policy-enabled conversation will refuse to run bash";; \
			esac; \
		else echo "  sandbox backend: probe failed"; fi; \
	elif [ -n "$(IS_LNX)" ]; then \
		echo "  sandbox backend: unknown — var/bin/niffler-sandbox not built yet ('make build')"; \
	else \
		echo "  sandbox backend: n/a — Seatbelt (macOS) is not implemented; confined bash is Linux-only"; \
	fi
	@if [ -n "$(IS_LNX)" ] && command -v bwrap >/dev/null 2>&1; then \
		if ! var/bin/niffler-sandbox probe < /dev/null 2>/dev/null | tail -1 | grep -q '"backend":"bwrap"'; then \
			echo "     (bwrap is installed but unusable — on Ubuntu 23.10+ AppArmor blocks"; \
			echo "      unprivileged user namespaces: 'make install-sandbox-profile')"; \
		fi; \
	fi
	@echo "Then: make — then launch niffler-tui (the client) or ./var/bin/niffler (admin shell)"

install-go:
	@if command -v go >/dev/null 2>&1; then echo "go: already installed"; \
	elif [ -n "$(IS_MAC)" ]; then brew install go; \
	elif command -v snap >/dev/null 2>&1; then $(SUDO) snap install go --classic; \
	else echo "Install Go from https://go.dev/dl (or use your package manager)"; fi

install-lsp:
	@# Language servers behind the lsp component defaults (gopls, nimtortoise,
	@# typescript-language-server, pyright, rust-analyzer, clangd,
	@# bash-language-server, jdtls, csharp-ls). Go/Nim/TS mandatory, rest y/n;
	@# `make install-lsp ALL=1` installs everything unattended.
	@bash scripts/install-lsp.sh $(if $(filter 1,$(ALL)),--all,)

install-sandbox-profile:
	@# Let bubblewrap create user namespaces on Ubuntu 23.10+ (AppArmor refuses
	@# CLONE_NEWUSER to unconfined programs, which disables bwrap outright).
	@# This profiles the BINARY THAT CREATES THE NAMESPACE — /usr/bin/bwrap today,
	@# not our wrapper (AppArmor attaches per exec). See SANDBOX-ROUTE.md section 4.
	@# Idempotent, non-fatal, and deliberately NOT part of `make setup`.
	@# Needs root:  make install-sandbox-profile SUDO=1
	@bash scripts/install-sandbox-profile.sh $(if $(filter 1,$(SUDO)),--sudo,)

uninstall-sandbox-profile:
	@bash scripts/install-sandbox-profile.sh --uninstall $(if $(filter 1,$(SUDO)),--sudo,)

.PHONY: install-embed embed-up embed-down test-memory-vector test-memory-feed test-memory-embed-chain
install-embed:
	bash scripts/install-embed.sh

var/bin/local-embed: components/local-embed/main.nim $(SDK_NIM) $(NIM_CONF) | var/bin
	$(BUILD_WRAP) nim c --hints:off $(NIMFLAGS) --path:sdk -o:$@ $<

embed-up: var/bin/local-embed
	./var/bin/cli call spawn '{"name":"local-embed","binary":"var/bin/local-embed"}'

embed-down:
	./var/bin/cli call remove '{"name":"local-embed"}'

test-memory-embed-chain: build var/bin/test_t_memory_embed_chain
	$(TEST_LOCK) env "NIF_REPO_ROOT=$(ROOT)" "NIF_ROOT=$(ROOT)" ./var/bin/test_t_memory_embed_chain

install-jev:
	@# The Von runtime behind the jev component (venv + von-sdk). Opt-in:
	@# ~5.4 GB including CUDA wheels; model weights download on first serve.
	@# Never part of `make setup` — the harness runs fine without Von.
	@bash scripts/install-jev.sh
von-up:
	@# Enable the supervised Von launcher: a persisted core.spawn record,
	@# restored on every boot until `make von-down` (needs a live harness).
	./var/bin/cli call spawn '{"name":"von","binary":"var/bin/von"}'

von-down:
	@# Disable: stop the launcher and delete the persisted record.
	./var/bin/cli call remove '{"name":"von"}'

install-native-deps:
	@# Native prerequisites: TLS headers and a C compiler. The compiler serves
	@# two consumers: vendored tree-sitter (repomap) and cgo in store-sqlite
	@# (mattn/go-sqlite3 + sqlite-vec, both compiling their C in — see the
	@# var/bin/store-sqlite target). natsnim is pure Nim.
	@if [ -n "$(IS_MAC)" ]; then \
		xcode-select -p >/dev/null 2>&1 || { echo "Install Xcode command-line tools: xcode-select --install"; exit 1; }; \
		brew install pkg-config; \
	else \
		$(SUDO) apt-get update && \
		$(SUDO) apt-get install -y build-essential curl ca-certificates git \
			pkg-config libssl-dev bubblewrap; fi
	@# bubblewrap is what makes a confined bash command possible on Linux
	@# (sandbox/main.nim probes it and refuses when it is unusable). It is NOT
	@# installed on macOS: it is a Linux-namespace tool, and the macOS answer is
	@# Seatbelt, which is not implemented yet — so there is deliberately no
	@# Homebrew line here pretending otherwise.
	@if [ -n "$(IS_LNX)" ] && ! command -v bwrap >/dev/null 2>&1; then \
		echo "  note: bubblewrap did not install — confined bash will refuse"; \
	fi

install-nim:
	@if ! command -v nim >/dev/null 2>&1; then \
		echo "Installing Nim via choosenim (~/.nimble/bin) ..."; \
		set -o pipefail; curl -sSf https://nim-lang.org/choosenim/init.sh | sh -s -- -y 2.4.2; \
	fi
	@bash scripts/check-nim-toolchain.sh

install-nim-deps:
	@bash scripts/check-nim-toolchain.sh
	@nimble install -y --depsOnly
	@# nimble can exit 0 even when a dependency's own install failed, and
	@# 'nimble path' also
	@# exits 0 for missing packages — verify each one actually landed.
	@for pkg in yaml htmlparser checksums regex natsnim; do \
		p=$$(nimble path $$pkg 2>/dev/null | tail -1); \
		if [ ! -d "$$p" ]; then \
			echo "nimble: package '$$pkg' did not install — rerun after 'make install-native-deps'"; \
			exit 1; \
		fi; \
	done

# The agent CLI toolkit: the small, constantly-reached-for tools an LLM uses
# through the bash component (jq and friends). One command, idempotent per
# tool, failures non-fatal — a missing tool only costs a fallback to
# coreutils. See scripts/install-tools.sh for the set and why each is there.
install-tools:
	@bash scripts/install-tools.sh

# Just ripgrep, from the same table: `setup` guarantees it because the
# bus-contract suite's grep/files tests shell out to it (t_grep,
# t_readscope, t_parallel). The grep COMPONENT degrades gracefully without
# it — that is why the rest of the toolkit stays an optional extra — but a
# green `make test` must not depend on an optional install.
install-tools-rg:
	@bash scripts/install-tools.sh rg

install-node:
	@# Node is OPTIONAL (Niffler core is Nim + Go): it serves TypeScript
	@# components, npx skills and npm-based MCP servers. Never fatal.
	@if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then \
		if [ -n "$(IS_MAC)" ]; then brew install node; \
		elif command -v snap >/dev/null 2>&1; then $(SUDO) snap install node --classic --channel=22; \
		else echo "note: node/npm absent — optional; needed only for TS components,"; \
		     echo "      npx skills and npm MCP servers. Install Node.js 20+ from"; \
		     echo "      https://nodejs.org/ (or your version manager) when you want them"; fi; \
	elif node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 20 ? 0 : 1)' 2>/dev/null; then \
		echo "node: OK (20+)"; \
	else echo "note: node is older than 20 — TS components want 20+; upgrade when it matters"; fi

# Ubuntu 24.04 apt ships Node 18; the TypeScript SDK and ts components want 20+.
