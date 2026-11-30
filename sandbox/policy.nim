## The sandbox launcher's launch policy — one immutable request per command.
##
## Deliberately tiny (SANDBOX-PLAN §2): a canonical workspace, a canonical cwd
## inside it, optional extra writable roots, optional masked paths, an explicit
## environment and an exact argv. There is no policy lattice, no glob language
## and no per-privilege ordering — those were rejected before implementation,
## not after.
##
## This module is pure path/argv logic so it can be tested without spawning
## anything (tests/t_sandbox.nim exercises it directly).

import std/[os, strutils]

type
  Backend* = enum
    ## What actually confined a launch. `bkNone` is a refusal, never a fallback.
    bkNone = "none"
    bkWrap = "bwrap"       ## full promise: reads and writes confined
    bkLandlock = "landlock" ## writes confined, reads unconfined

  LaunchRequest* = object
    ## One resolved launch. Every path is canonical and absolute.
    workspace*: string     ## the conversation workspace (writable)
    cwd*: string           ## working directory inside the workspace
    extraRoots*: seq[string] ## additional writable directories (operator config)
    readOnlyRoots*: seq[string]
      ## additional READ-only directories (a human's `session {sandbox
      ## addRead}`). Before this vocabulary existed a policy naming one made the
      ## guard refuse the whole launch, so an approval meant to widen READS
      ## disabled `bash` entirely — the opposite of what the human asked for.
    masks*: seq[string]    ## paths made unreadable/unwritable (secrets)
    argv*: seq[string]     ## exact command, never a shell string
    envKeep*: seq[string]  ## environment allowlist (empty = launcher default)
    reach*: string         ## "strict" | "compat" | "" (operator default): which
                           ## promise this launch makes. Per launch, so a
                           ## policy-driven command states its own reach instead
                           ## of inheriting an ambient env var.
    statusFile*: string    ## where the launcher writes its own evidence, after
                           ## the command exits (launcher-owned; never trusted
                           ## from the command's own output)

  SandboxError* = object of CatchableError

proc canonicalExisting*(path: string): string =
  ## Absolute, symlink-resolved path. The backend decides on the real path:
  ## a workspace reached through a symlinked `var` and one reached directly are
  ## the same directory, and comparing spellings made every launch miss
  ## (see procutil.realPathOf for the sibling bug that motivated this).
  proc realpath(p: cstring, buffer: pointer): cstring {.
    importc, header: "<stdlib.h>".}
  proc free(p: pointer) {.importc, header: "<stdlib.h>".}
  let resolved = realpath(path.cstring, nil)
  if resolved == nil:
    raise newException(SandboxError, "cannot resolve existing path: " & path)
  result = $resolved
  free(resolved)

proc canonicalMask*(path: string): string =
  ## Bind masking one pathname does not hide other hard links to its inode.
  ## Refuse such files instead of searching the filesystem for aliases.
  result = canonicalExisting(path)
  let info = getFileInfo(result)
  if info.kind != pcFile:
    raise newException(SandboxError, "secret masks currently require a regular file: " & path)
  if info.linkCount != 1:
    raise newException(SandboxError, "secret has hard-link aliases; refusing incomplete mask: " & path)

proc insideRoot(ws, path: string): bool =
  ## True when `path` is `ws` itself or below it. Prefix comparison is done on
  ## whole path components so `/ws-other` is not treated as inside `/ws`.
  if ws.len == 0 or path.len == 0: return false
  ws == "/" or path == ws or path.startsWith(ws & "/")

proc masksInsideWorkspace*(req: LaunchRequest): int =
  ## How many requested masks sit inside the writable workspace.
  ##
  ## MEASURED, not assumed: on this backend an in-workspace mask is just as
  ## strong as an outside one for a guarded command — reads, copies AND deletes
  ## of the masked path all fail (`Permission denied`; remove reports `Device or
  ## resource busy` because it is a mount point), and the host file is
  ## untouched. An earlier draft claimed the command could simply `cp` the
  ## secret away; the measurement disproved that.
  ##
  ## The honest residual risk is therefore not "the command copies it" but
  ## **scope**: a mask applies only to commands launched THROUGH this guard. Any
  ## other reader of that path — another tool (`read`, grep traversal), a
  ## different component, an unguarded launch, or version-control history —
  ## still sees the file. Inside a workspace that is worth flagging, because
  ## that is exactly where other tools are pointed.
  for m in req.masks:
    if insideRoot(req.workspace, m): inc result

proc validate*(req: LaunchRequest): string =
  ## Returns "" when the request is launchable, else a human-readable reason.
  ## Validation is fail-closed: anything unclear refuses the command rather
  ## than running it with a weaker policy than asked for.
  if req.workspace.len == 0:
    return "no workspace: a guarded launch needs an authoritative workspace root"
  if not dirExists(req.workspace):
    return "workspace does not exist: " & req.workspace
  if req.cwd.len > 0:
    if not dirExists(req.cwd):
      return "cwd does not exist: " & req.cwd
    if not insideRoot(req.workspace, req.cwd):
      var ok = false
      for r in req.extraRoots:
        if insideRoot(r, req.cwd): ok = true
      if not ok:
        return "cwd is outside the workspace and its granted roots: " & req.cwd
  for r in req.extraRoots:
    if r.len == 0 or not dirExists(r):
      return "granted root does not exist: " & (if r.len == 0: "(empty)" else: r)
  for r in req.readOnlyRoots:
    if r.len == 0 or not dirExists(r):
      return "read-only root does not exist: " & (if r.len == 0: "(empty)" else: r)
    # A read-only root nested INSIDE a writable one is shadowed by the write
    # bind (bwrap mounts the read-only one first, then the writable parent), so
    # the launch would run wider than the policy asked. Refusing beats silently
    # granting a write the human withheld.
    for w in @[req.workspace] & req.extraRoots:
      if insideRoot(r, w) or insideRoot(w, r):
        return "read-only root " & r &
          " overlaps a writable root; approve it writable or drop it"
  if req.argv.len == 0:
    return "no command to run"
  for m in req.masks:
    if m.len == 0: return "empty mask path"
  ""

proc effectiveDir*(req: LaunchRequest): string =
  ## The directory the command runs in — cwd when given, else the workspace.
  if req.cwd.len > 0: req.cwd else: req.workspace
