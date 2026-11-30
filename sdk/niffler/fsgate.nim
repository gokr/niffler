## Filesystem reach gate: does a READER/WRITER tool get to touch this path?
##
## The sandbox policy (`sandboxpolicy.nim`) records what a human decided; the
## shell guard (`sandbox/`) enforces it for a `bash` LAUNCH. This module is the
## third seam: the in-process file tools (`read`, `edit`, `write`, `grep`,
## `files`, ...) have no mount namespace to bend, so they can only decline to
## return bytes or refuse to write them. Same policy, same spelling, one
## implementation — because a per-component copy of "is this path inside my
## roots" is how one of them silently drifts and leaks.
##
## What this is NOT, stated rather than implied:
##
## - Not a kernel boundary. A component that reads a file without asking is
##   unaffected until it is updated; a same-user process outside the harness
##   is not governed at all. This is the tools' own reach, not containment of
##   a hostile process.
## - Not canonical-path-proof against a race: both sides are resolved before
##   the check and the file is opened after it. Mistake-and-probing defense,
##   the same honesty `readscope.nim` states for masks.
## - Not a replacement for `readscope`: operator masks deny a path for every
##   reader regardless of policy, so this gate CHECKS them too. A confined
##   read refuses a masked path; an unconfined one keeps refusing it through
##   `readscope` exactly as before.
##
## Input is the `__sandbox` document core injects (`x-harness.sandbox` in a
## tool's schema). Callers pass what they received and are never asked to
## decide — the decision (including "unreadable policy refuses") lives here.

import std/[json, os, strutils, sequtils]
import ./readscope
import ./procutil

type
  FsReach* = enum
    ## What the tools are allowed to do in this dispatch. Three states, never
    ## two: an unreadable policy is not "off", because a tool that meets
    ## "nothing" takes its unrestricted path (the fail-open the shell guard
    ## already refuses).
    frUnconfined = "unconfined"   ## no policy context, or a policy that is off
    frConfined = "confined"       ## only the policy's roots, minus denies/masks
    frUnreadable = "unreadable"   ## malformed/unreadable: refuse everything

  FsGate* = object
    reach*: FsReach
    readRoots*, writeRoots*: seq[string]
      ## Canonical (symlink-resolved) spellings, so a route through a
      ## symlinked parent still matches the root it lands in.
    denyBasenames*: seq[string]
      ## Exact basenames the policy denies anywhere inside a root. Basename
      ## only (`bash/guard.nim:policyDenyMasks` refuses globs too), so this
      ## never invents a pattern language.
    reason*: string
      ## Why the gate is unreadable, or which entries were dropped — shown to
      ## the model so a refusal reads as a policy decision, not a bug.

proc canonicalDir(path: string): string =
  ## Absolute, symlink-resolved, trailing-slash-insensitive. A path that does
  ## not resolve (deleted directory, permission) returns "" and the caller
  ## decides; `realPathOf` tolerates a non-existent tail so this still works
  ## for a file that is about to be created.
  var p = path.strip()
  if p.len == 0: return ""
  try:
    p = realPathOf(p)
  except CatchableError:
    return ""
  while p.len > 1 and p.endsWith("/"): p.setLen(p.len - 1)
  p

proc insideRoot*(root, path: string): bool =
  ## Is `path` the root itself or below it? Whole-component comparison, so
  ## `/ws-other` is not inside `/ws`.
  if root.len == 0 or path.len == 0: return false
  if path == root: return true
  if root == "/": return path.startsWith("/")
  path.startsWith(root & "/")

proc coveredBy*(path: string, roots: openArray[string]): bool =
  for r in roots:
    if insideRoot(r, path): return true
  false

proc collectRoots(node: JsonNode, field: string, gates: var FsGate,
                  into: var seq[string]): string =
  ## Absent is fine (a policy written by an older build); present-and-wrong is
  ## a refusal. An entry that no longer resolves is DROPPED with a note rather
  ## than bricking every read: a deleted approved root must not take the
  ## workspace down with it, and dropping can only narrow reach.
  if node == nil or node.kind == JNull: return ""
  if node.kind != JArray: return field & " must be an array"
  for item in node:
    if item.kind != JString or item.getStr().len == 0:
      return field & " entries must be nonempty path strings"
    if not item.getStr().isAbsolute():
      return field & " entries must be absolute paths (got " & item.getStr() & ")"
    let c = canonicalDir(item.getStr())
    if c.len == 0 or not dirExists(c):
      if gates.reason.len > 0: gates.reason.add "; "
      gates.reason.add "dropped unusable " & field & " entry " & item.getStr()
      continue
    if c notin into: into.add c
  ""

proc collectDenyPatterns(node: JsonNode, into: var seq[string]): string =
  ## Mirrors bash/guard.nim: a basename only. A glob or path pattern is
  ## refused here as well, because "masked nothing while reporting protection"
  ## is the failure mode both seams exist to avoid.
  if node == nil or node.kind == JNull: return ""
  if node.kind != JArray: return "denyPatterns must be an array"
  for item in node:
    if item.kind != JString: return "denyPatterns entries must be strings"
    let p = item.getStr().strip()
    if p.len == 0 or p == "." or p == ".." or p.contains('/') or
        p.contains('\\'):
      return "unsupported deny pattern (basename only): " & p
    if p.anyIt(it in {'*', '?', '[', ']'}):
      return "unsupported deny pattern (no globbing): " & p
    if p notin into: into.add p
  ""

proc gateFromContext*(ctx: JsonNode): FsGate =
  ## Build the gate from the injected `__sandbox` document (or its absence).
  ##
  ## Absent context means a direct bus call: no conversation, therefore no
  ## policy, therefore unchanged behavior — the same rule stage B settled for
  ## the shell guard, and the reason a component must not fall back to its own
  ## cwd for authority.
  result = FsGate(reach: frUnconfined, readRoots: @[], writeRoots: @[],
                  denyBasenames: @[], reason: "")
  if ctx == nil or ctx.kind != JObject: return
  if ctx{"unreadable"}.getBool(false):
    result.reach = frUnreadable
    result.reason = "the conversation's sandbox policy could not be read"
    return
  if not ctx{"enabled"}.getBool(false): return
  result.reach = frConfined
  var problems: seq[string] = @[]
  let r1 = collectRoots(ctx{"readRoots"}, "readRoots", result, result.readRoots)
  let r2 = collectRoots(ctx{"writeRoots"}, "writeRoots", result, result.writeRoots)
  let r3 = collectDenyPatterns(ctx{"denyPatterns"}, result.denyBasenames)
  for p in [r1, r2, r3]:
    if p.len > 0: problems.add p
  if problems.len > 0:
    result.reach = frUnreadable
    result.reason = problems.join("; ")

proc isConfined*(gate: FsGate): bool =
  gate.reach != frUnconfined

proc denyMatch*(gate: FsGate, canonicalPath: string): string =
  ## The deny pattern that covers this path, else "". Every path COMPONENT is
  ## compared: a deny names a file anywhere inside an approved tree, which is
  ## what "the workspace's .env" means to a human writing the policy.
  if gate.denyBasenames.len == 0: return ""
  for comp in canonicalPath.split('/'):
    if comp in gate.denyBasenames: return comp
  ""

proc allowRead*(gate: FsGate, path: string): bool =
  ## For filtering/listing callers that must not raise per item: true when the
  ## path may be read under this gate.
  if gate.reach == frUnconfined: return true
  if gate.reach == frUnreadable: return false
  if isMasked(path): return false
  let c = canonicalDir(path)
  if c.len == 0: return false
  if gate.denyMatch(c).len > 0: return false
  coveredBy(c, gate.readRoots)

proc allowWrite*(gate: FsGate, path: string): bool =
  if gate.reach == frUnconfined: return true
  if gate.reach == frUnreadable: return false
  if isMasked(path): return false
  let c = canonicalDir(path)
  if c.len == 0: return false
  if gate.denyMatch(c).len > 0: return false
  coveredBy(c, gate.writeRoots)

proc describeRoots(roots: seq[string]): string =
  if roots.len == 0: "(none)"
  else: roots.join(", ")

proc refusal(gate: FsGate, path, shown, op: string): string =
  case gate.reach
  of frUnconfined:
    ""
  of frUnreadable:
    "refused: " & shown & " — " & gate.reason &
      ". The filesystem tools fail closed on an unreadable policy rather " &
      "than run unconfined; a human can repair it with session {sandbox}."
  of frConfined:
    let c = canonicalDir(path)
    if c.len == 0:
      return "refused: " & shown & " cannot be resolved on disk, and a " &
        "confined conversation refuses paths it cannot check"
    if isMasked(path):
      return maskRefusal(shown)
    let hit = gate.denyMatch(c)
    if hit.len > 0:
      return "refused: " & shown & " matches the conversation sandbox's " &
        "deny rule \"" & hit & "\" — that name is hidden from tools inside " &
        "every approved root. Only a human can change the deny rules " &
        "(session {sandbox})."
    if coveredBy(c, if op == "write": gate.writeRoots else: gate.readRoots):
      return ""
    "refused: " & shown & " is outside this conversation's sandbox for " &
      op & ". Readable roots: " & describeRoots(gate.readRoots) &
      "; writable roots: " & describeRoots(gate.writeRoots) &
      ". A human can widen it (session {sandbox: {addRead: [...]}}); a " &
      "model cannot, and the refusal is a policy decision rather than a " &
      "missing file."

proc readRefusal*(gate: FsGate, path, shown: string): string =
  ## "" when the read is allowed, else one sentence the model can report.
  gate.refusal(path, shown, "read")

proc writeRefusal*(gate: FsGate, path, shown: string): string =
  gate.refusal(path, shown, "write")

proc guardRead*(gate: FsGate, path, shown: string) =
  ## Raise the shared refusal. Components call this at the ONE place where the
  ## file is opened, so every argument shape (path, reads[], windows[], a glob
  ## selection) is covered by construction.
  let why = gate.readRefusal(path, shown)
  if why.len > 0: raise newException(ValueError, "[E_SANDBOX] " & why)

proc guardWrite*(gate: FsGate, path, shown: string) =
  let why = gate.writeRefusal(path, shown)
  if why.len > 0: raise newException(ValueError, "[E_SANDBOX] " & why)

proc matchLinePath(line: string): string =
  ## The file path of an rg output line, or "" when the line carries none.
  ##
  ## rg (and this component's own listing/heading decorations) write
  ## `<path>:<line>:<text>`, `<path>-<line>-<text>` for context and
  ## `<path>` alone for a listing. The path may itself contain a colon, so the
  ## boundary is not "the first separator": it is the first separator
  ## FOLLOWED by digits and then the SAME separator again — the shape
  ## `displayPaths` already relies on. Returning the whole line instead would
  ## adjudicate `…/.env:1` as a filename, and a deny rule on `.env` would then
  ## miss the very line it must hide.
  if not line.startsWith("/"): return ""
  for i in 0 ..< line.len:
    if line[i] notin {':', '-'}: continue
    var j = i + 1
    while j < line.len and line[j] in {'0'..'9'}: inc j
    if j == i + 1: continue
    if j < line.len and line[j] == line[i]:
      return line[0 ..< i]
  if ':' notin line and '-' notin line: return line
  ""

proc filterReachLines*(gate: FsGate, output: string): string =
  ## Drop lines whose path is outside the gate's readable roots.
  ##
  ## This is the traversal half: a search rooted at an approved tree can still
  ## descend into a directory that another root joins (or a symlink that leaves
  ## it), and argument checks never see those files. `grep`/`files` filter here
  ## rather than at the arguments, exactly like the mask filter, and the same
  ## honest limit applies: it removes what would have been RETURNED, not what
  ## was read.
  ##
  ## Unconfined gates return the text untouched (byte-identical off mode), and
  ## a line that carries no absolute path — rg's own diagnostics and the
  ## caller's decorations — is kept: this function only adjudicates paths.
  if gate.reach == frUnconfined: return output
  for line in output.splitLines():
    var keep = false
    if line.len == 0 or not line.startsWith("/"):
      # No path to adjudicate: rg's own diagnostics, a `[no matches]` marker,
      # the caller's decorations. Dropping them would make a confined search
      # look like a broken tool rather than a policy decision.
      keep = true
    else:
      let path = matchLinePath(line)
      keep = if path.len > 0: gate.allowRead(path) else: gate.allowRead(line)
    if keep:
      result.add line
      result.add "\n"
  if output.len > 0 and not output.endsWith("\n") and result.endsWith("\n"):
    result.setLen(result.len - 1)

proc enforcementStatus*(gate: FsGate): JsonNode =
  ## Machine-readable verdict for a tool's own status/readback: says which
  ## state the gate is in, never more. `applied` here means "this dispatch was
  ## adjudicated by a policy", not "the OS confined anything".
  %*{"state": $gate.reach,
     "readRoots": gate.readRoots,
     "writeRoots": gate.writeRoots,
     "denyPatterns": gate.denyBasenames,
     "detail": gate.reason}
