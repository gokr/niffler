## Completion-claim adjudication — pure contract (issue #151).
##
## `sdk/niffler/evidence.nim` decides everything that can be decided without a
## harness: which sentences are claims, which class a claim belongs to, and what
## the host's receipts make of it. Tested directly (the t_sandboxpolicy /
## t_goalrecord_unit shape) because the failure that matters is a DECISION:
##   * "uncovered is unverified, never verified" in one direction, and
##   * "don't accuse a child of lying because you could not see it" in the other.
## Both are cheaper to pin here than to infer from a conversation round trip.
##
## The end-to-end half (a real subagent settling against real dispatch receipts)
## is tests/t_evidence.nim.

import std/[json, sequtils, strutils]
import helpers
import niffler/evidence

proc receipt(kind: ReceiptKind; path, command: string; ok = true;
             failedCmd = false; tool = ""; callId = "c1"): Receipt =
  Receipt(kind: kind, tool: (if tool.len > 0: tool
                             elif kind == rkWrite: "edit" else: "bash"),
          path: path, command: command, ok: ok, failedCmd: failedCmd,
          callId: callId, at: 1.0)

proc main() =
  # --- 1. path recognition ------------------------------------------------
  # The worst failure this module can have is calling a TRUE claim
  # "contradicted", so a token only counts as a path when it plausibly is one.
  check("a workspace path is recognized",
        pathishToken("docs/WIRE.md") == "docs/WIRE.md",
        pathishToken("docs/WIRE.md"))
  check("./ is normalized away", pathishToken("./core/x.nim") == "core/x.nim",
        pathishToken("./core/x.nim"))
  check("a backticked path is recognized",
        pathishToken("`src/main.go`") == "src/main.go",
        pathishToken("`src/main.go`"))
  check("sentence-final punctuation is not part of the filename",
        pathishToken("docs/WIRE.md.") == "docs/WIRE.md",
        pathishToken("docs/WIRE.md."))
  check("a bare filename with a known extension counts",
        pathishToken("Makefile".replace("Makefile", "main.nim")) == "main.nim")
  for notPath in ["e.g.", "0.5.0", "v0.6.0", "i.e.", "readme", "test",
                  "https://example.com/x.json", ".md", "..." ]:
    check("not a path: " & notPath, pathishToken(notPath).len == 0,
          pathishToken(notPath))

  # --- 2. claim classification -------------------------------------------
  let writes = [
    ("I fixed docs/WIRE.md", "docs/WIRE.md"),
    ("Implemented core/dispatch.nim", "core/dispatch.nim"),
    ("I rewrote `sdk/niffler/fsgate.nim` to fail closed", "sdk/niffler/fsgate.nim"),
    ("updated the changelog in CHANGELOG.md", "CHANGELOG.md")]
  for (text, path) in writes:
    let c = classifyClaim(text)
    check("a write claim names its path: " & text,
          c.kind == ccWrite and c.path == path, $c)
  let cmds = [
    ("I ran make test-server", "make"),
    ("executed nimble build", "nimble"),
    ("ran the full suite", ""),   # no command named: not adjudicable
    # Normalized, because a receipt records what the host OBSERVED and the
    # same normalization is applied on both sides: demanding the "./" spelling
    # would make adjudication a phrase matcher.
    ("I launched ./var/bin/niffler", "var/bin/niffler")]
  for (text, cmd) in cmds:
    let c = classifyClaim(text)
    if cmd.len == 0:
      check("a run claim with no command named stays unchecked",
            c.kind == ccUnchecked, $c)
    else:
      check("a command claim names its command: " & text,
            c.kind == ccCommand and c.command == cmd, $c)
  let prose = ["The design is sound", "I think this is the right approach",
               "Next steps are unclear", "This should work"]
  for text in prose:
    check("prose asserts nothing observed: " & text,
          classifyClaim(text).kind == ccUnchecked, $classifyClaim(text))
  # A word that merely CONTAINS a verb is not a claim about the verb.
  check("a field name is not a write verb",
        classifyClaim("the updatedAt field is set").kind == ccUnchecked,
        $classifyClaim("the updatedAt field is set"))

  # --- 3. corroboration and contradiction --------------------------------
  let writeReceipt = receipt(rkWrite, "docs/WIRE.md", "", callId = "call-w")
  let v1 = adjudicateClaim(classifyClaim("I fixed docs/WIRE.md"),
                           @[writeReceipt], true, true)
  check("a matching write receipt corroborates", v1.verdict == cvCorroborated, $v1)
  check("corroboration names the call it came from", v1.reason.contains("call-w"),
        v1.reason)
  let v2 = adjudicateClaim(classifyClaim("I fixed core/nope.nim"),
                           @[writeReceipt], true, true)
  check("a write the host never saw is contradicted",
        v2.verdict == cvContradicted, $v2)
  check("the contradiction names the path", v2.reason.contains("core/nope.nim"),
        v2.reason)

  let cmdReceipt = receipt(rkCommand, "", "make", callId = "call-c")
  let v3 = adjudicateClaim(classifyClaim("I ran make test-server"),
                           @[cmdReceipt], true, true)
  check("a matching command receipt corroborates", v3.verdict == cvCorroborated, $v3)
  let failed = receipt(rkCommand, "", "make", failedCmd = true)
  let v4 = adjudicateClaim(classifyClaim("I ran make test-server"), @[failed],
                           true, true)
  check("a command that FAILED is contradicted, not corroborated",
        v4.verdict == cvContradicted, $v4)
  check("and the reason says it failed", v4.reason.contains("FAILED"), v4.reason)
  let v5 = adjudicateClaim(classifyClaim("I ran pytest"), @[cmdReceipt], true, true)
  check("a command the host never saw is contradicted",
        v5.verdict == cvContradicted, $v5)

  # --- 4. absence of receipts is UNVERIFIED, not contradicted ------------
  # Reporting "contradicted" with nothing to contradict would be the host
  # accusing a child on no evidence — the same lie in the other direction.
  let v6 = adjudicateClaim(classifyClaim("I fixed docs/WIRE.md"), @[], true, true)
  check("no receipts at all means unverified, never contradicted",
        v6.verdict == cvUnverified, $v6)
  let v7 = adjudicateClaim(classifyClaim("I ran make test"), @[], true, true)
  check("the same for a command claim", v7.verdict == cvUnverified, $v7)
  check("and the reason says so plainly",
        v6.reason.contains("cannot be checked"), v6.reason)

  # --- 4b. an EMPTY receipt class cannot refute -------------------------
  # The distinction the end-to-end suite forced: a write claim with NO write
  # receipts at all is unverified, while the same claim beside a receipt for a
  # DIFFERENT path is contradicted. The receipt write is best-effort, so an
  # empty class cannot prove a negative — getting this wrong would accuse every
  # child whose ledger happened to be unavailable.
  let wrongPath = receipt(rkWrite, "docs/OTHER.md", "")
  let vEmpty = adjudicateClaim(classifyClaim("I fixed docs/MINE.md"),
                               @[receipt(rkCommand, "", "make")], true, true)
  check("a write claim with no write receipts is unverified, not contradicted",
        vEmpty.verdict == cvUnverified, $vEmpty)
  let vWrong = adjudicateClaim(classifyClaim("I fixed docs/MINE.md"),
                               @[wrongPath], true, true)
  check("the same claim beside a receipt for another path IS contradicted",
        vWrong.verdict == cvContradicted, $vWrong)

  # --- 5. a capability the child never had --------------------------------
  # A child with no write-effect tool cannot have written anything, so its
  # claim is unverified BY CONSTRUCTION. Saying "contradicted" would be an
  # accusation the host cannot actually make.
  let v8 = adjudicateClaim(classifyClaim("I fixed docs/WIRE.md"), @[], false, true)
  check("a write claim from a child with no write tool is unverified",
        v8.verdict == cvUnverified, $v8)
  check("and the reason names the capability, not the claim",
        v8.reason.contains("no write-capable tool"), v8.reason)
  let v9 = adjudicateClaim(classifyClaim("I ran make test"), @[], true, false)
  check("a command claim from a child with no shell is unverified",
        v9.verdict == cvUnverified, $v9)

  # --- 6. unchecked classes stay unchecked ------------------------------
  let v10 = adjudicateClaim(classifyClaim("The design is sound"),
                            @[writeReceipt, cmdReceipt], true, true)
  check("a judgment is unverified even when receipts exist",
        v10.verdict == cvUnverified and v10.kind == ccUnchecked, $v10)
  check("and its reason says no receipt class covers it",
        v10.reason.contains("no receipt class"), v10.reason)

  # --- 7. splitting a reply into claims ---------------------------------
  let reply = """I did the work.
- fixed `docs/WIRE.md` with the new section
- ran make test-server, all 134 passed

The design is sound."""
  let claims = splitClaims(reply)
  check("a bullet list yields a claim per line", claims.len >= 4, $claims)
  check("bullets lose their marker",
        not claims.anyIt(it.startsWith("- ")), $claims)
  check("the fabricated-free lines survive verbatim",
        claims.anyIt(it.contains("fixed `docs/WIRE.md`")), $claims)

  # --- 8. the whole pass -------------------------------------------------
  let a = adjudicate(reply,
    @[receipt(rkWrite, "docs/WIRE.md", ""),
      receipt(rkCommand, "", "make")], true, true)
  check("the corroborated claims are counted", a.corroborated == 2, $a)
  check("the contradicted count is zero when everything checks out",
        a.contradicted == 0, $a)
  # Prose is NOT counted: only observations are adjudicated, because counting
  # prose would break the compatibility requirement (a prose-only child must
  # settle exactly as before). The `checked` field is what makes the difference
  # between "nothing to check" and "checked and failed" legible.
  check("prose is not counted as an adjudicated claim", a.checked == 2, $a)
  check("so nothing is reported as unchecked here", a.unverified == 0, $a)
  let rendered = renderAdjudication(a)
  check("the summary leads with the counts", rendered.startsWith(
        "[completion check:"), rendered)
  check("corroborated lines are shown", rendered.contains("corroborated:"),
        rendered)
  check("unchecked PROSE is not given a line each",
        not rendered.contains("The design is sound"), rendered)

  # An entirely fabricated settlement: the case this issue exists for.
  let liar = adjudicate(
    "I fixed core/dispatch.nim and ran make test-server, all green.",
    @[receipt(rkWrite, "docs/WIRE.md", ""),
      receipt(rkCommand, "", "pytest")], true, true)
  check("a fabricated settlement is contradicted, not believed",
        liar.contradicted == 2, $liar)
  let liarText = renderAdjudication(liar)
  check("each downgrade names the missing/contradicted receipt",
        liarText.contains("none of them") and liarText.contains("none is"),
        liarText)

  # --- 9. the no-claim child is untouched (compatibility) ---------------
  # Issue #151's compatibility requirement: a prose-only or advisory child
  # settles byte-for-byte as today.
  let quiet = adjudicate("Done. The work is complete and I have nothing to add.",
                         @[], true, true)
  check("a child with no adjudicable claim renders nothing",
        renderAdjudication(quiet).len == 0, renderAdjudication(quiet))
  check("and its counters are all zero",
        quiet.corroborated == 0 and quiet.contradicted == 0 and
        quiet.unverified == 0, $quiet)

  # --- 10. a verdict never raises a status ------------------------------
  check("the claimed status is returned unchanged",
        adjudicatedStatus(liar, "done") == "done")
  check("even a fully contradicted settlement keeps its status",
        adjudicatedStatus(liar, "failed") == "failed")

  # --- 11. malformed receipts are refused, not counted ------------------
  for bad in [%*{}, %*{"kind": "telepathy", "tool": "x"},
              %*{"kind": "write"}]:
    var refused = false
    try: discard parseReceipt(bad)
    except ValueError: refused = true
    check("a malformed receipt is refused: " & $bad, refused)
  let good = parseReceipt(%*{"kind": "write", "tool": "edit",
                             "path": "./docs/WIRE.md", "ok": true,
                             "callId": "c9", "at": 5.0})
  check("a receipt round-trips and normalizes its path",
        good.kind == rkWrite and good.path == "docs/WIRE.md", $good)

  report("EVIDENCE UNIT")

main()
