## Process + output utilities shared by every component that shells out.
##
## Extracted from six components that each grew the same hard-won
## implementation notes:
## - osproc's waitForExit(timeout) SIGKILLs the child itself and returns
##   137, so the timeout branch would never fire — poll peekExitCode and
##   own the kill (exit code 124 on timeout).
## - piped output deadlocks chatty children (the OS pipe buffer fills and
##   nobody drains it before waitForExit returns) — combined output goes
##   to a temp file instead, which has no such limit.
## - output is capped before it travels as a tool result (a JSON envelope
##   must never blow the conversation): head + tail with an exact marker,
##   and byte tails snapped to UTF-8 boundaries so a multi-byte character
##   (CJK in compiler output, etc.) never poisons the JSON envelope.

import std/[os, osproc, posix, sequtils, strutils, times]

type
  RunResult* = tuple[code: int, output: string]

var callCounter = 0
  ## Calls are serialized (single-threaded SDK poll loop), so a plain
  ## counter is enough to keep temp-file names unique across calls.

var onWait*: proc() = nil
  ## Called from runCmd's wait loop. The SDK installs one that keeps the
  ## component alive while a handler blocks: the Nim pump is single-threaded,
  ## so a handler waiting on a child shell is the only thing that can serve
  ## the next queued call (see sdk.nim tick/). nil (library use, tests) is
  ## fine — the wait just sleeps.
  ##
  ## A plain proc var, not a closure: this file is shared with core and the
  ## standalone clients, none of which own a Component.

proc readCapture(tmpPath: string): string =
  try:
    if fileExists(tmpPath):
      result = readFile(tmpPath)
    else:
      # The subshell died before its redirection was set up — typically an
      # unterminated heredoc or unbalanced quote: bash exits 2 with the
      # diagnostics on the parent's stderr, never in the capture file. Say
      # so, or the caller sees a bare exit code with zero explanation.
      result = "[no output captured — the command failed to parse or start; " &
               "check quoting and heredoc termination]\n"
  finally:
    if fileExists(tmpPath):
      try: removeFile(tmpPath)
      except CatchableError: discard

proc selfBinaryReplaced*(): bool =
  ## True when the file this process was exec'd from is gone — i.e. a rebuild
  ## (`make build`) replaced the binary in place. Linux resolves
  ## `/proc/self/exe` to `<path> (deleted)` in that case, and
  ## `getAppFilename()` returns that string verbatim.
  when defined(linux):
    result = getAppFilename().endsWith(" (deleted)")
  else:
    result = false

proc selfBinaryPath*(): string =
  ## Path to THIS executable that is still runnable after `make build`
  ## replaced it on disk.
  ##
  ## A long-lived component is rebuilt in place while it runs. Linux then
  ## resolves `/proc/self/exe` to `<path> (deleted)`, `getAppFilename()`
  ## returns that string verbatim, and every re-exec fails with ENOENT naming
  ## a path that never existed:
  ##
  ##   fleet idle: No such file or directory
  ##   Additional info: /…/var/bin/fleet (deleted)
  ##
  ## Silent in the worst way: the supervisor's child looks healthy while its
  ## subprocesses never start, so `fleet` stopped reconciling and every task
  ## sat at `queued` with `checkedAt: 0` — which reads like an unreachable peer.
  ##
  ## `/proc/self/exe` itself IS executable and still reaches the original
  ## inode (verified: a child exec'd through it runs the pre-replacement
  ## binary). Stripping the " (deleted)" suffix would NOT work — that path now
  ## names the replacement, or nothing at all. So return the procfs path
  ## whenever the on-disk name is stale.
  let raw = getAppFilename()
  when defined(linux):
    if raw.endsWith(" (deleted)"):
      return "/proc/self/exe"
  raw

proc cloexecInheritedFds*() =
  ## Mark every open fd above stderr close-on-exec, right before spawning a
  ## child. Pipes/sockets created by the spawn itself come later and stay
  ## inheritable, so the child still gets its explicit stdio — but nothing
  ## else leaks across exec. Without this, a long-lived parent hands ALL of
  ## its open pipe ends to every child: the supervisor's /bin/sh spawns left
  ## each component holding ~3 stale pipe ends per earlier component (fabric
  ## sat at 67 pipe fds, all inherited), and children even carried fds from
  ## whatever terminal launched the harness. No-op where /proc is missing
  ## (macOS).
  try:
    for kind, path in walkDir("/proc/self/fd"):
      let fdStr = path.splitPath.tail
      if fdStr.allCharsInSet({'0'..'9'}):
        let fd = fdStr.parseInt.cint
        if fd > 2:
          let flags = posix.fcntl(fd, posix.F_GETFD)
          if flags >= 0:
            discard posix.fcntl(fd, posix.F_SETFD, flags or posix.FD_CLOEXEC)
  except CatchableError:
    discard

var pdeathsigProbed = false
var pdeathsigSetpriv = ""

proc pdeathsigSetprivPath*(): string =
  ## The setpriv to wrap a child in for kernel-enforced cleanup
  ## (`setpriv --pdeathsig TERM <child>`), or "" when none is usable — then
  ## spawn the child plainly. Probes the capability once per process, never
  ## mere presence: BusyBox (stock Alpine) ships a setpriv applet that
  ## rejects --pdeathsig, and wrapping with it fails every spawn. Linux only.
  when defined(linux):
    if not pdeathsigProbed:
      pdeathsigProbed = true
      let sp = findExe("setpriv")
      if sp.len > 0:
        try:
          let p = startProcess(sp, args = ["--pdeathsig", "TERM", "true"],
                               options = {poStdErrToStdOut})
          if p.waitForExit(5000) == 0: pdeathsigSetpriv = sp
          p.close()
        except CatchableError:
          discard
    pdeathsigSetpriv
  else:
    ""

proc killGroup*(pid: Pid, sig: cint) =
  ## Signal the command's whole process group. The forked child made itself
  ## the group leader via setpgid(0, 0), so a negative-pid kill reaches the
  ## bash wrapper AND every descendant (a bare kill(pid) would orphan
  ## grandchildren — `sleep 100 &` keeps running after bash dies).
  discard posix.kill(-pid, sig)

proc realPathOf*(path: string): string =
  ## Canonical absolute path with symlinks resolved — `expandFilename`
  ## normalizes `.`/`..` but does NOT follow links on POSIX, and that gap is
  ## exactly what broke the hosted-bench sandbox map: the bench root carries
  ## a symlinked `var`, so a mapping entry and the agent's cwd naming the
  ## same directory compared unequal and every command died with `exit 125`.
  ## A path whose tail does not exist yet (a cwd inside a directory the
  ## workspace has not created) resolves through its deepest EXISTING
  ## ancestor, so ancestry still matches and the command fails later with
  ## docker's own error instead of a misleading "no sandbox image".
  proc resolve(p: cstring; buf: pointer): cstring {.
    importc: "realpath", header: "<stdlib.h>".}
  proc freeMem(p: pointer) {.importc: "free", header: "<stdlib.h>".}
  var tail: seq[string] = @[]
  var probe = normalizedPath(absolutePath(path))
  while true:
    let resolved = resolve(probe.cstring, nil)
    if resolved != nil:
      result = $resolved
      freeMem(cast[pointer](resolved))
      break
    let parent = probe.parentDir
    if parent == probe or parent.len == 0:  # hit the root unresolved
      result = probe
      break
    tail.insert(probe.lastPathPart, 0)
    probe = parent
  for part in tail:
    result = result / part

proc netScoped*(script: string, cwd = ""): string =
  ## Wrap a command so it runs with no network — and optionally inside a
  ## task's prepared environment. Both modes fail loud: a silent fallback
  ## would reopen the hole these exist to close.
  ##
  ## - NIF_BASH_SANDBOX_MAP="<absolute-dir>=<image>" lines (hosted
  ##   benchmarks, e.g. the DeepSWE port): the longest matching directory
  ##   prefix of `cwd` selects the image, and the command runs in a fresh
  ##   `docker run --rm --network none` of it with ONLY the workspace
  ##   bind-mounted at the same path. That is the upstream agent container's
  ##   semantics: the image's toolchains and caches, the workspace, and
  ##   nothing else on this machine — held-out materials and other
  ##   checkouts are unreachable by construction. Container state beyond
  ##   the workspace does not survive between commands (workspace is the
  ##   only persistent state). With NIF_BASH_CONTAINER_MAP="<root>=<name>"
  ##   the benchmark owns a persistent offline container instead: execute
  ##   as the host UID/GID, keeping scratch and services between commands.
  ##   Missing entries refuse rather than silently falling back.
  ##
  ## - NIF_BASH_NET=off: the lightweight variant — `unshare` netns on the
  ##   host userland (loopback up, no routes). Needs unprivileged user
  ##   namespaces: AppArmor-restricted Ubuntu refuses them without root.
  ##
  ## Exported for tests.
  let map = getEnv("NIF_BASH_SANDBOX_MAP", "").strip()
  if map.len > 0:
    # Both sides are canonicalized before matching. The map is written by
    # another process (the bench's prepare.mjs) and the cwd arrives from the
    # harness, so a symlinked or `/./`-laden spelling of the SAME directory
    # used to miss: the whole run died with `exit 125` per command (deepswe
    # pilot10: 83/83 bash calls failed because the bench root carries a
    # `var` symlink and the agent's workspace did not). Match on the real
    # path, mount the mapping's own spelling (what the writer chose), and
    # build the `-w` from the canonical dir the match proved to be inside.
    let dir = realPathOf(if cwd.len > 0: absolutePath(cwd) else: getCurrentDir())
    var image = ""
    var root = ""
    var rootAbs = ""
    for line in map.splitLines():
      let eq = line.find('=')
      if eq <= 0: continue
      let raw = line[0 ..< eq].strip()
      if raw.len == 0: continue
      let prefix = realPathOf(absolutePath(raw))
      # Longest matching workspace root wins. The ROOT is what gets mounted
      # (a subdir cwd must still see the whole repo); the requested dir is
      # only the working directory inside it.
      if prefix.len <= rootAbs.len: continue
      if dir == prefix or dir.startsWith(prefix & "/"):
        root = raw
        rootAbs = prefix
        image = line[eq + 1 .. ^1].strip()
    if image.len == 0:
      return "echo 'NIF_BASH_SANDBOX_MAP: no sandbox image for " &
        dir.replace("'", "") & "' >&2; exit 125"
    # `-w` must name a directory that exists in the container: the mounted
    # root is the mapping's spelling, so a canonicalized dir that only
    # differs by spelling is still mounted at the root's own path.
    let workDir = if rootAbs.len > 0: root / dir[rootAbs.len .. ^1] else: dir
    # The bind mount is host-owned while the container runs as root, so tools
    # that verify repository ownership refuse the workspace: git answers every
    # command with "detected dubious ownership in repository at ..." (deepswe
    # agent runs had to `git config --global --add safe.directory '*'`
    # themselves before anything worked). The image ships the upstream agent's
    # container, where the workspace IS owned by the running user, so declare
    # the mount safe on git's behalf — same command, minus a discovery round.
    let containers = getEnv("NIF_BASH_CONTAINER_MAP", "").strip()
    if containers.len > 0:
      var container = ""
      for line in containers.splitLines():
        let eq = line.find('=')
        if eq > 0 and realPathOf(line[0 ..< eq]) == rootAbs:
          container = line[eq + 1 .. ^1].strip()
      if container.len == 0:
        return "echo 'No persistent task container mapped' >&2; exit 125"
      return "docker exec --user " & $getuid() & ":" & $getgid() &
        " -e HOME=/root -w " & quoteShell(workDir) & " " &
        quoteShell(container) & " bash -c " & quoteShell(script)
    let inner = "git config --global --add safe.directory " &
                quoteShell(root) & " 2>/dev/null || true\n" & script
    return "docker run --rm --network none -v " &
      quoteShell(root & ":" & root) & " -w " & quoteShell(workDir) &
      " " & quoteShell(image) & " bash -c " & quoteShell(inner)
  if getEnv("NIF_BASH_NET", "").strip() != "off":
    return script
  when defined(linux):
    "unshare --net --map-root-user -- bash -c " &
      quoteShell("ip link set lo up 2>/dev/null || true\n" & script)
  else:
    "echo 'NIF_BASH_NET=off needs Linux unshare(1)' >&2; exit 125"

proc runCmd*(cmd: string, timeoutMs: int = 120_000,
             cancelled: proc(): bool = nil, workingDir: string = "",
             env: seq[(string, string)] = @[]): RunResult =
  ## Run `cmd` via bash -c and return its exit code plus the combined
  ## stdout+stderr, captured through a temp file (pipes deadlock chatty
  ## children). The command runs as the leader of its own process group, so
  ## a timeout or cancellation kills the whole tree, not just the bash
  ## wrapper. On timeout the exit code is 124; when the optional `cancelled`
  ## probe turns true (checked every 50ms) it is 130. Output is whatever the
  ## command produced before dying.
  ##
  ## `env` entries are exported into the CHILD only (the fork happens before
  ## any of this is visible to the parent), so a caller can hand a command
  ## session provenance (issue #101) without mutating this process's own
  ## environment — which other calls, the SDK and the component's own logs
  ## share. An empty value is an error the caller must not make: absence is
  ## how "unset" is expressed here.
  inc callCounter
  cloexecInheritedFds()
  let tmpPath = getTempDir() /
    ("niffler-run-" & $getCurrentProcessId() & "-" & $callCounter & ".out")
  # Wrapped in a subshell so the redirection covers the whole command
  # (incl. `;`/`&&`-chains), not just its last statement. A command holding
  # a heredoc needs the closing paren on its own line: glued onto a final
  # `EOF` delimiter line, the heredoc would swallow the redirection and
  # bash would exit 2 before any output could be captured.
  let close = if cmd.contains("<<"): "\n" else: " "
  let wrapped = "( " & cmd & close & ") > " & quoteShell(tmpPath) & " 2>&1"
  let argv = allocCStringArray(["bash", "-c", wrapped])
  defer: deallocCStringArray(argv)
  let pid = posix.fork()
  if pid == 0:
    # Child: become a process-group leader BEFORE exec (no race with the
    # parent's kill), then exec the command. execvp resolves bash via PATH;
    # exitnow is _exit — no Nim teardown in the forked child.
    discard posix.setpgid(0, 0)
    # Die with the component (Linux). Without this, a forked child is NOT
    # cleaned up when its parent dies: it is a different process group, so no
    # group kill reaches it, and nothing here asked the kernel to watch the
    # parent. The supervisor wraps CHILDREN in `setpriv --pdeathsig`, but this
    # fork is invisible to it — so an in-flight `make test-server` (or any long
    # bash tool) outlived its component and kept running detached, contradicting
    # AGENTS.md's "nothing survives its harness, even on SIGKILL". Measured:
    # such a child was still alive after the component took SIGTERM.
    #
    # PDEATHSIG holds only across fork/exec, which is exactly the window here
    # (the child is about to execvp and never forks again). The getppid re-check
    # closes the race where the parent died between fork() and this call: in
    # that case we were already re-parented and must not keep running.
    when defined(linux):
      proc prctl(option: cint): cint {.varargs, importc,
                                       header: "<sys/prctl.h>".}
      const prSetPdeathsig = 1.cint   # PR_SET_PDEATHSIG
      const sigTermSignal = 15.cint
      let ppidBefore = posix.getppid()
      discard prctl(prSetPdeathsig, sigTermSignal)
      if posix.getppid() != ppidBefore:
        posix.exitnow(128)            # parent already gone: run nothing
    # Provenance for THIS command only. Set after the fork, so the parent's
    # environment is untouched; a child that cannot set one of these must not
    # run with a half-identity, so treat failure as a refusal.
    #
    # libc setenv directly, like the prctl above: Nim's os.putEnv is not
    # async-signal-safe and may allocate, and this is a forked child before
    # exec where the only safe calls are libc ones. The declaration lives here
    # because std/posix does not export setenv.
    proc cSetenv(name, value: cstring, overwrite: cint): cint
      {.importc: "setenv", header: "<stdlib.h>".}
    for (k, v) in env:
      if cSetenv(k.cstring, v.cstring, 1) != 0:
        posix.exitnow(126)
    if workingDir.len > 0 and posix.chdir(workingDir) != 0:
      posix.exitnow(126)
    discard posix.execvp("bash", argv)
    posix.exitnow(127)
  if pid < 0:
    raise newException(IOError,
      "fork failed for: " & cmd[0 ..< min(cmd.len, 80)])
  result.code = -1
  let deadline = epochTime() + timeoutMs.float / 1000.0
  var status: cint = 0
  var killedByCancel = false
  while epochTime() < deadline:
    # NOTE: osproc's waitForExit(timeout) SIGKILLs the child itself and
    # returns 137 — poll waitpid(WNOHANG) and own the kill instead.
    let r = posix.waitpid(pid, status, WNOHANG)
    if r == pid:
      result.code =
        if WIFEXITED(status): WEXITSTATUS(status).int
        else: 128 + WTERMSIG(status).int  # died by signal, on its own
      break
    if cancelled != nil and cancelled():
      killedByCancel = true
      break
    if onWait != nil: onWait()
    sleep(50)
  if result.code == -1:
    killGroup(pid, SIGTERM)
    var reaped = false
    for i in 0 ..< 20:  # up to ~1s of grace for SIGTERM
      let r = posix.waitpid(pid, status, WNOHANG)
      if r == pid: reaped = true; break
      sleep(50)
    if not reaped:
      killGroup(pid, SIGKILL)
      discard posix.waitpid(pid, status, 0)
    result.code = if killedByCancel: 130 else: 124
  result.output = readCapture(tmpPath)

proc runArgv*(exe: string, args: seq[string], timeoutMs: int = 120_000,
              workingDir: string = ""): RunResult =
  ## runCmd for a fixed executable + argv: every element is quoteShell'd,
  ## so arguments (patterns, refs, paths) travel byte-for-byte — the shell
  ## only joins words. Nothing ever needs escaping by the caller.
  ## workingDir chdirs the child before exec (e.g. so tool-relative paths
  ## and rg globs resolve against the search root).
  runCmd(exe & " " & args.mapIt(quoteShell(it)).join(" "), timeoutMs,
         workingDir = workingDir)

proc pluralize(label: string, n: int): string =
  ## Naive last-word plural handling for the cap markers: "result lines"
  ## with n=1 becomes "result line". Good enough for our fixed labels.
  if n == 1:
    if label[^1] == 's': label[0 ..< label.len - 1] else: label
  elif label[^1] == 's': label
  else: label & "s"

proc capBytes*(s: string, maxBytes: int,
               hint = "narrow the command for the missing part"): string =
  ## Cap s to maxBytes keeping head + tail (most commands' interesting
  ## bits are at one end or the other) with a marker saying exactly how
  ## much was cut, so the model can re-run a narrower query.
  if s.len <= maxBytes: return s
  let headLen = maxBytes div 2
  let tailLen = maxBytes - headLen
  let omitted = s.len - maxBytes
  result = s[0 ..< headLen] &
    "\n\n[... truncated " & $omitted & " of " & $s.len &
    " bytes (capped at " & $maxBytes & ") — " & hint & " ...]\n\n" &
    s[s.len - tailLen ..< s.len]

proc capLines*(s: string, maxLines: int, label = "result lines",
               hint = "raise the cap or narrow the pattern"): string =
  ## Keep the first maxLines lines of s; drop the tail with an exact
  ## marker. `label` names what a line is ("result lines", "lines",
  ## "paths") for the marker text.
  if s.len == 0: return s
  var lines = s.split('\n')
  if lines[^1].len == 0: lines.setLen(lines.len - 1)  # trailing-newline artifact
  if lines.len <= maxLines: return s
  let dropped = lines.len - maxLines
  result = lines[0 ..< maxLines].join("\n") &
    "\n\n[... " & $dropped & " more " & pluralize(label, dropped) &
    " — " & hint & " ...]\n"

proc tailBytes*(s: string, n: int): string =
  ## Last n bytes of s, snapped forward to a UTF-8 boundary so a
  ## multi-byte character is never split into invalid UTF-8 — a broken
  ## rune would poison the JSON envelope downstream. Prefixed with "…".
  if s.len <= n: return s
  var start = s.len - n
  while start > 0 and (s[start].uint8 and 0xC0) == 0x80:
    inc start  # skip continuation bytes: start at the rune's first byte
  return "…" & s[start .. ^1]
