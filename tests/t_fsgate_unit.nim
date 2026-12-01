## Filesystem reach gate — pure contracts, no bus.
##
## `sdk/niffler/fsgate.nim` is the decision every in-process file tool asks
## before it opens a path. It is tested directly here (like t_sandboxpolicy does
## for the policy codec) because the failure that matters is a DECISION, and a
## decision is cheaper to pin down than a component round trip: an absent
## context must mean unchanged behavior, an unreadable one must mean refuse, and
## the two root sets must never be conflated.
##
## The components' own enforcement is proved separately (tests/t_sandbox_fstools
## drives the real `edit`/`grep` binaries over NATS), because a correct gate
## that a tool forgets to call confines nothing.

import std/[json, os, strutils]
import helpers
import niffler/fsgate

proc main() =
  # Masking is an operator-level env input; the unit test must not inherit one
  # from a developer shell or a harness-spawned bash.
  putEnv("NIF_BASH_SANDBOX_MASKS", "")

  let root = tempRoot("fsgate-unit")
  defer: removeDir(root)
  let ws = root / "ws"
  let granted = root / "granted"
  let readOnly = root / "readonly"
  let outside = root / "outside"
  for d in [ws, granted, readOnly, outside]:
    createDir(d)
  writeFile(ws / "inside.txt", "inside\n")
  writeFile(ws / ".env", "SECRET=1\n")
  writeFile(granted / "extra.txt", "extra\n")
  writeFile(readOnly / "ro.txt", "ro\n")
  writeFile(outside / "host.txt", "host\n")

  proc ctx(enabled = true, reads: seq[string] = @[], writes: seq[string] = @[],
           denies: seq[string] = @[".env"]): JsonNode =
    %*{"version": 1, "enabled": enabled, "readRoots": reads,
       "writeRoots": writes, "denyPatterns": denies, "grants": {},
       "enforced": false, "session": "fsgate-unit"}

  proc policy(reads: seq[string], writes: seq[string],
              denies: seq[string] = @[".env"]): JsonNode =
    ctx(true, reads, writes, denies)

  # --- 1. absent context is unchanged behavior -------------------------------
  # A direct bus call has no conversation, so it has no policy. If absence ever
  # read as "confined with no roots", every standalone script and every
  # component-to-component call would stop working.
  let none = gateFromContext(nil)
  check("no context means unconfined", none.reach == frUnconfined and
        not none.isConfined)
  check("no context allows an outside read", none.allowRead(outside / "host.txt"))
  check("no context allows an outside write", none.allowWrite(outside / "host.txt"))
  check("no context raises nothing",
        (proc(): bool =
          try: guardRead(none, outside / "host.txt", "host.txt")
          except CatchableError: return false
          true)())

  # --- 2. a policy that is OFF is still unconfined ---------------------------
  let off = gateFromContext(ctx(false, @[ws], @[ws]))
  check("an off policy does not confine", off.reach == frUnconfined)

  # --- 3. an unreadable policy refuses, it does not fall open ----------------
  # The whole point: a tool that met "nil" would take its unrestricted path, so
  # core sends an explicit marker and the gate must refuse everything.
  let broken = gateFromContext(%*{"version": 1, "enabled": true, "unreadable": true})
  check("an unreadable policy is its own state", broken.reach == frUnreadable)
  check("an unreadable policy refuses a read inside the workspace",
        not broken.allowRead(ws / "inside.txt"))
  check("an unreadable policy refuses a write inside the workspace",
        not broken.allowWrite(ws / "inside.txt"))
  let brokenRefusal = broken.readRefusal(ws / "inside.txt", "inside.txt")
  check("the unreadable refusal names the cause and the fix",
        brokenRefusal.contains("could not be read") and
        brokenRefusal.contains("session {sandbox}"), brokenRefusal)

  # --- 4. confined: the read set, the write set, and no conflation -----------
  let p = gateFromContext(policy(@[ws, readOnly, granted], @[ws, granted]))
  check("a declared policy confines", p.reach == frConfined)
  check("inside the workspace reads", p.allowRead(ws / "inside.txt"))
  check("inside the workspace writes", p.allowWrite(ws / "inside.txt"))
  check("an approved extra root reads", p.allowRead(granted / "extra.txt"))
  check("an approved extra root writes", p.allowWrite(granted / "extra.txt"))
  # The read/write split is the reason this module exists at all: an approval the
  # human made for READS must never become a write.
  check("a read-only root reads", p.allowRead(readOnly / "ro.txt"))
  check("a read-only root does NOT write", not p.allowWrite(readOnly / "ro.txt"))
  check("an outside file does not read", not p.allowRead(outside / "host.txt"))
  check("an outside file does not write", not p.allowWrite(outside / "host.txt"))

  # A sibling whose name starts with the root's is NOT inside it.
  let sibling = root / "ws-other"
  createDir(sibling)
  writeFile(sibling / "x.txt", "x\n")
  check("a prefix-sibling directory is outside the root",
        not p.allowRead(sibling / "x.txt"))

  # Relative spellings never authorize: only an absolute path inside a root.
  check("an unsymlinked sibling path stays outside",
        not p.allowRead(root / ".." / root.extractFilename / "outside" / "host.txt"))

  # --- 5. symlink aliases resolve before the decision ------------------------
  # The root is compared canonically, so a route through a symlink is judged by
  # where it LANDS — both directions matter.
  createSymlink(ws, root / "alias-into-ws")
  createSymlink(outside, root / "alias-out-of-ws")
  check("a symlink into the workspace is allowed",
        p.allowRead(root / "alias-into-ws" / "inside.txt"))
  check("a symlink out of the workspace is refused",
        not p.allowRead(root / "alias-out-of-ws" / "host.txt"))

  # --- 6. deny patterns -----------------------------------------------------
  check("the default deny hides the workspace .env",
        not p.allowRead(ws / ".env"))
  check("the deny is a basename, so a deeper copy is hidden too",
        (block:
          createDir(ws / "sub")
          writeFile(ws / "sub" / ".env", "DEEP=1\n")
          not p.allowRead(ws / "sub" / ".env")))
  check("the deny does not widen to a similar name",
        (block:
          writeFile(ws / "env.example", "X=1\n")
          p.allowRead(ws / "env.example")))
  check("a deny also blocks the WRITE path",
        not p.allowWrite(ws / ".env"))
  let denyWhy = p.readRefusal(ws / ".env", ".env")
  check("the deny refusal names the rule, not the file",
        denyWhy.contains("deny rule") and denyWhy.contains("session {sandbox}"),
        denyWhy)

  # A glob or path deny pattern is refused at the policy boundary rather than
  # silently masking nothing — the same rule bash/guard.nim applies.
  for bad in ["*.env", "sub/.env"]:
    let g = gateFromContext(ctx(true, @[ws], @[ws], @[bad]))
    check("an unsupported deny pattern makes the policy unreadable: " & bad,
          g.reach == frUnreadable)
    check("and says why: " & bad, g.reason.contains("deny pattern"), g.reason)

  # --- 7. malformed roots ---------------------------------------------------
  for bad in [%*"not-an-array", %*["relative/dir"], %*[1]]:
    var c = ctx(true, @[ws], @[ws])
    c["readRoots"] = bad
    let g = gateFromContext(c)
    check("a malformed readRoots refuses everything: " & $bad,
          g.reach == frUnreadable and not g.allowRead(ws / "inside.txt"))

  # A root that no longer exists is DROPPED with a note rather than bricking the
  # conversation: dropping can only narrow reach, and a deleted approval must not
  # take the workspace down with it.
  let gone = root / "deleted-root"
  var vanished = ctx(true, @[ws, gone], @[ws])
  let vg = gateFromContext(vanished)
  check("a vanished root is dropped, not fatal", vg.reach == frConfined,
        vg.reason)
  check("the surviving workspace root still works", vg.allowRead(ws / "inside.txt"))
  check("the drop is reported", vg.reason.contains("deleted-root"), vg.reason)

  # --- 8. operator masks are honored by the same gate -----------------------
  # readscope's mask list is an operator decision independent of the policy; a
  # confined conversation must not gain a way around it by being confined.
  let maskedFile = ws / "masked.conf"
  writeFile(maskedFile, "MASKED=1\n")
  putEnv("NIF_BASH_SANDBOX_MASKS", maskedFile)
  check("a masked path is refused even inside the roots",
        not p.allowRead(maskedFile))
  let maskWhy = p.readRefusal(maskedFile, "masked.conf")
  check("the mask refusal is the shared one", maskWhy.contains("operator-masked"),
        maskWhy)
  putEnv("NIF_BASH_SANDBOX_MASKS", "")

  # --- 9. the guard helpers raise the shared code, and only when confined ---
  var raised = false
  try: guardWrite(p, outside / "host.txt", "host.txt")
  except ValueError as e: raised = e.msg.startsWith("[E_SANDBOX]")
  check("guardWrite raises E_SANDBOX outside the write roots", raised)
  raised = false
  try: guardWrite(none, outside / "host.txt", "host.txt")
  except ValueError: raised = true
  check("guardWrite is silent when unconfined", not raised)

  # --- 10. result filtering (the traversal half) ----------------------------
  let listing = outside / "host.txt" & "\n" & ws / "inside.txt" & "\n"
  let filtered = filterReachLines(p, listing)
  check("a listing drops the outside path",
        not filtered.contains("host.txt") and filtered.contains("inside.txt"),
        filtered)
  check("an unconfined gate returns the text unchanged",
        filterReachLines(none, listing) == listing)
  # A match line carries "<path>:<line>:<text>", and the path may contain ':'
  # itself — the filter walks separators rather than trusting the first one.
  let matchLines = ws / "inside.txt" & ":1:inside" & "\n" &
                   outside / "host.txt" & ":1:host" & "\n"
  let filteredMatches = filterReachLines(p, matchLines)
  check("a grep match line is kept for an approved path",
        filteredMatches.contains("inside.txt:1:inside"), filteredMatches)
  check("a grep match line is dropped for an outside path",
        not filteredMatches.contains("host.txt:1:host"), filteredMatches)
  check("an unreadable gate keeps no path lines",
        not filterReachLines(broken, listing).contains("host.txt") and
        not filterReachLines(broken, listing).contains("inside.txt"))

  # rg's own diagnostics carry no absolute path and must survive filtering: a
  # confined search that reported nothing at all would be indistinguishable from
  # a broken tool.
  let diag = "(exit 127)\nripgrep (rg) is not installed on this machine\n"
  check("path-less diagnostics survive an unreadable gate",
        filterReachLines(broken, diag).contains("not installed"))

  # --- 11. the machine-readable verdict never over-claims -------------------
  let st = enforcementStatus(p)
  check("the status names the state", st{"state"}.getStr("") == "confined", $st)
  check("the status carries the roots it will honor",
        st{"readRoots"} != nil and st{"writeRoots"} != nil, $st)
  let ust = enforcementStatus(none)
  check("an unconfined gate says so", ust{"state"}.getStr("") == "unconfined", $ust)

  report("FSGATE UNIT")

main()
