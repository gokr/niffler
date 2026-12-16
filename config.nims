# Niffler compiler config
# All dependencies come from nimble (niffler.nimble); the pkgs2 scan below
# keeps plain `nim c` invocations (builder, smoke test) resolving them even
# when nimble.paths is stale.

import std/[os, strutils]
# Local natsnim checkout (client development): NATSNIM_SRC wins over the
# nimble-installed copy when set.
if existsEnv("NATSNIM_SRC"):
  switch("path", getEnv("NATSNIM_SRC"))

let pkgsDir = getHomeDir() / ".nimble" / "pkgs2"
if dirExists(pkgsDir):
  for kind, path in walkDir(pkgsDir):
    let base = path.extractFilename()
    for prefix in ["lz4wrapper-", "crunchy-", "supersnappy-", "sunny-", "yaml-",
                   "natsnim-", "htmlparser-",
                   "checksums-", "regex-", "unicodedb-"]:
      if base.startsWith(prefix):
        switch("path", path)
        # natsnim keeps its sources in src/ (srcDir in its nimble file).
        if base.startsWith("natsnim-") and dirExists(path / "src"):
          switch("path", path / "src")

# The local SDK (sdk/niffler/*, sdk/subjects.nim). The Makefile and nimble tasks
# pass --path:sdk explicitly, but config.nims is what *everything else* reads:
# a plain `nim check components/x/main.nim` and every language server driving
# nimsuggest. Without it an SDK import fails ("cannot open file: niffler/sdk")
# and the fallout is a hundred phantom "undeclared identifier" errors — which is
# exactly what an edit's LSP diagnostics reported for this repo.
let sdkDir = thisDir() / "sdk"
if dirExists(sdkDir):
  switch("path", sdkDir)

# HTTPS for std/httpclient in every build (shipped components, builder-built
# tools, plugins, smoke, probes). Needs libssl-dev (Ubuntu) / Xcode CLT
# (macOS) — `make setup` installs it.
switch("define", "ssl")

# Link PCRE explicitly instead of loading it by a bare filename at runtime
# (Homebrew libraries are outside macOS's default dlopen search path) — but
# only when the headers exist: Linux machines with just the runtime package
# (no libpcre3-dev) have no pcre.h, and Nim's default pattern dlopens
# libpcre.so.3 there. `make setup` installs the dev package on Ubuntu.
when defined(macosx):
  switch("define", "usePcreHeader")
  switch("passL", "-lpcre")
elif fileExists("/usr/include/pcre.h") or fileExists("/usr/local/include/pcre.h"):
  switch("define", "usePcreHeader")
  switch("passL", "-lpcre")
when defined(macosx):
  # Runtime builder invokes Nim directly, outside the Makefile environment.
  # Futhark's libclang needs the SDK too; preserve an explicitly selected SDK.
  if getEnv("SDKROOT").len == 0:
    putEnv("SDKROOT", staticExec("xcrun --show-sdk-path").strip())
  let brewPrefix = staticExec("brew --prefix").strip()
  switch("passC", "-I" & quoteShell(brewPrefix / "include"))
  switch("passL", "-L" & quoteShell(brewPrefix / "lib"))

# Per-entrypoint nim cache. Nim's default is ~/.cache/nim/<project>_d, so every
# component named main.nim collides across worktrees. One cache per checkout is
# still unsafe because `make -j` compiles several entrypoints concurrently.
# Use the project path relative to this config as a stable, filesystem-safe key:
# parallel component/test builds cannot overwrite each other's objects, while
# repeat builds of the same entrypoint remain incremental. Test sandboxes that
# provide an explicit cache path keep overriding this setting.
let cacheKey = projectPath().relativePath(thisDir()).changeFileExt("").replace(DirSep, '_')
switch("nimcache", thisDir() / "var" / "nimcache" / cacheKey)

when defined(release):
  switch("opt", "speed")
else:
  switch("debuginfo")
  switch("stacktrace", "on")
  switch("linetrace", "on")

# begin Nimble config (version 2)
when withDir(thisDir(), system.fileExists("nimble.paths")):
  include "nimble.paths"
# end Nimble config
