## Exercise the real clean recipe in an isolated checkout, never the live var/.
import std/[os, osproc, tempfiles]

proc main() =
  let repo = getEnv("NIF_REPO_ROOT", getCurrentDir())
  let root = createTempDir("clean-contract-", "", repo / "var")
  defer: removeDir(root)
  createDir(root / "scripts")
  copyFile(repo / "Makefile", root / "Makefile")
  copyFile(repo / "scripts/with-build-lock.sh", root / "scripts/with-build-lock.sh")

  let preserved = ["var/store.db", "var/store.db-wal", "var/store.db-shm",
    "var/store.db.lock", "var/barrel-db/data", "var/bench/results/run.json",
    "var/logs/core.log", "var/plugins/example/source.nim",
    "var/build/custom.nim", "var/build/custom/main.go",
    "var/nats-url", "var/instance-id", "var/fleet/worker.json",
    "var/processes/registry.json", "var/processes/notices/p1.json",
    "var/unknown/future-state", "var/bin/community-plugin", "var/bin/tui",
    ".env"]
  let artifacts = ["var/bin/niffler", "var/bin/.mode", "var/bin/.build-flags",
    "var/nimcache/core/object.o", "nimcache/object.o"]
  for path in preserved:
    createDir(parentDir(root / path))
    writeFile(root / path, "preserve " & path)
  for path in artifacts:
    createDir(parentDir(root / path))
    writeFile(root / path, "build output")

  # Avoid inheriting the outer test suite's shared lock into this fixture.
  for attempt in 0..1:
    let command = "env -u MAKEFLAGS -u MFLAGS make --no-print-directory -C " &
      quoteShell(root) & " clean NIF_BUILD_LOCK=" &
      quoteShell(root / ".niffler-build.lock")
    let result = execCmdEx(command)
    doAssert result.exitCode == 0, result.output
    for path in preserved:
      doAssert fileExists(root / path), "clean deleted " & path
      doAssert readFile(root / path) == "preserve " & path
    for path in artifacts:
      doAssert not fileExists(root / path), "clean left " & path
    for path in ["var/nimcache", "nimcache"]:
      doAssert not dirExists(root / path), "clean left " & path
  # Exercise the actual mode switch with a one-binary inventory and a fake
  # compiler. No downloads or build against the developer's checkout.
  let tools = root / "tools"
  createDir(tools)
  writeFile(tools / "nim", """#!/bin/sh
set -eu
for arg; do case "$arg" in -o:*) out=${arg#-o:};; esac; done
printf '%s\n' "$NIMFLAGS" >"$out"
echo compiled >> builds
""")
  setFilePermissions(tools / "nim", {fpUserRead, fpUserWrite, fpUserExec})
  for filename in ["config.nims", "niffler.nimble"]:
    writeFile(root / filename, "")
  let makeMode = "env -u MAKEFLAGS -u MFLAGS -u NIF_LOCK_HELD -u NIMFLAGS make " &
    "--no-print-directory -j4 -C " & quoteShell(root) &
    " HOME=" & quoteShell(root) & " PATH=" & quoteShell(tools & ":" & getEnv("PATH")) &
    " SHIPPED_BINS=var/bin/niffler NIF_BUILD_LOCK=" & quoteShell(root / ".mode-test.lock")
  for pkg in ["yaml", "htmlparser", "checksums", "regex", "natsnim"]:
    createDir(root / ".nimble" / "pkgs2" / (pkg & "-fixture"))
  for (target, flags, expected) in [("build", "\n", 1),
      ("build-release", "-d:release\n", 2), ("build-release", "-d:release\n", 2),
      ("build", "\n", 3)]:
    let built = execCmdEx(makeMode & " " & target)
    doAssert built.exitCode == 0, built.output
    doAssert readFile(root / "var/bin/niffler") == flags, built.output
    doAssert readFile(root / "builds").len == expected * "compiled\n".len, built.output
    for path in preserved:
      doAssert readFile(root / path) == "preserve " & path

  # BusyBox flock (Alpine) has no -o: the wrapper must lock through an fd,
  # which both util-linux and BusyBox support, and still run the command.
  let shim = root / "shim"
  createDir(shim)
  writeFile(shim / "flock", "#!/bin/sh\necho \"$*\" >> " &
    quoteShell(root / "flock.args") & "\ncase \" $* \" in *' -o '*) exit 1;; esac\n")
  setFilePermissions(shim / "flock", {fpUserRead, fpUserWrite, fpUserExec})
  for shared in ["", "-s "]:
    let busybox = execCmdEx("env PATH=" & quoteShell(shim & ":" & getEnv("PATH")) &
      " bash scripts/with-build-lock.sh " & shared & "-- touch ran", workingDir = root)
    doAssert busybox.exitCode == 0, busybox.output
    doAssert fileExists(root / "ran"), "lock wrapper skipped the command"
    removeFile(root / "ran")
  doAssert readFile(root / "flock.args") == "-x 9\n-s 9\n", readFile(root / "flock.args")
  echo "CLEAN TEST PASSED"

main()
