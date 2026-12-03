## Host adjudication of a subagent's completion claim (issue #151).
##
## A subagent settles with PROSE, and nothing checked it. `agent_run` /
## `agent_spawn` return the child's final reply, the completion tap writes it to
## the `agentjob` record, and the parent receives a status, some prose and no
## corroboration — so a child that says "ran the suite, all green" or "wrote
## docs/WIRE.md" is believed whether or not the host ever observed that command
## or that write.
##
## The observations already exist: the runner drains every tool result, and
## since issue #143 it also records what was DISPATCHED. This module is the
## missing half — the check. It is deliberately PURE, like `goalrecord`,
## `sandboxpolicy` and `compaction`: no store, no bus, no clock. That is what
## lets the verdict rules be pinned by a unit test and lets two different
## components (agent, and any future host) reach the same verdict from the same
## inputs.
##
## Three rules hold the design up, and each of them exists because the opposite
## would be worse than saying nothing:
##
## 1. **A verdict DOWNGRADES, it never raises a status.** An unverifiable claim
##    cannot turn `done` into `failed`. The ledger is an honest negative, not a
##    gate — a gate here would make the settlement path able to strand a turn.
##
## 2. **Uncovered means UNVERIFIED, never verified.** A claim about a judgment
##    or a plan has no receipt class; reporting it as checked would be the same
##    lie in the other direction.
##
## 3. **A child cannot corroborate itself.** A receipt is evidence only for a
##    call the HOST observed. A path the child's own tool surface could not have
##    written is reported as such rather than trusted, and a class a child
##    cannot reach at all (no write-effect tool) makes its claim unverified by
##    construction, not by luck.

import std/[json, strutils]

type
  ClaimClass* = enum
    ccCommand = "command"   ## "I ran X" — covered by a bash invocation receipt
    ccWrite = "write"       ## "I wrote/fixed X" — covered by a write receipt
    ccUnchecked = "unchecked"  ## a judgment, a plan, an opinion: no receipt class

  Verdict* = enum
    cvCorroborated = "corroborated"  ## a receipt matches the claim
    cvContradicted = "contradicted"  ## receipts cover the class and NONE matches
    cvUnverified = "unverified"      ## no receipt class can speak to it

  ReceiptKind* = enum
    rkCommand = "command"
    rkWrite = "write"

  Receipt* = object
    kind*: ReceiptKind
    tool*: string
    path*: string        ## normalized workspace-relative path (write receipts)
    command*: string     ## the command's first token/verb (command receipts)
    ok*: bool            ## the tool reported success
    failedCmd*: bool     ## a command receipt whose command failed
    callId*: string
    at*: float

  Claim* = object
    text*: string
    kind*: ClaimClass
    path*: string
    command*: string

  ClaimVerdict* = object
    text*: string
    kind*: ClaimClass
    verdict*: Verdict
    reason*: string      ## always non-empty when not corroborated

  Adjudication* = object
    claims*: seq[ClaimVerdict]
    corroborated*, contradicted*, unverified*: int
    checked*: int        ## claims that had a class the host could speak to

const writeVerbs* = [
  "wrote", "written", "created", "added", "modified", "changed", "updated",
  "edited", "fixed", "patched", "implemented", "refactored", "removed",
  "deleted", "renamed", "moved", "rewrote", "applied"]
  ## English past-tense verbs that assert a WRITE happened. Deliberately a
  ## closed list read straight out of the sentence: the alternative is asking a
  ## model to classify its own claim, which is the thing being checked.

const commandVerbs = ["ran", "run", "executed", "invoked", "launched"]
  ## The verbs that assert an OBSERVED action.

const knownExtensions = [
  ".nim", ".go", ".ts", ".js", ".py", ".md", ".json", ".yaml", ".yml",
  ".toml", ".sh", ".css", ".html", ".rs", ".java", ".c", ".cpp", ".h",
  ".hpp", ".sql", ".txt", ".cfg", ".ini"]
  ## A token only counts as a path when it ends in one of these. Without the
  ## gate, prose like "e.g." or a version "0.5.0" reads as a filename — and a
  ## bogus path turns a true claim into a "contradicted" one, which is the worst
  ## failure this module can have.

proc normalizePath*(s: string): string =
  ## One spelling for a path claim and a write receipt to meet on. Shell-style
  ## and absolute spellings of the same workspace file must match, or a child is
  ## reported as lying when it merely wrote `./docs/WIRE.md` for `docs/WIRE.md`.
  result = s.strip()
  while result.startsWith("./") and result.len > 2:
    result = result[2 .. ^1]
  result = result.multiReplace(("\\", "/"))
  while result.contains("//"): result = result.replace("//", "/")

proc pathishToken*(tok: string): string =
  ## The workspace-relative path a token names, or "" when it is not a path.
  ## Trailing punctuation is stripped first: a child writes "`docs/WIRE.md`."
  ## and the sentence-final period is not part of the filename.
  var t = tok.strip(chars = {'`', '"', '\'', ',', ';', ':', ')', '(',
                              '[', ']', '*', '!'})
  # Trailing '.' is NOT stripped by the literal above: it is legal inside a
  # path ("./x", "../x") and stripping it first broke "./core/x.nim" into
  # "/core/x.nim". A sentence-final period is removed after the path test.
  if t.endsWith(".") and not t.endsWith("../"): t = t[0 .. ^2]
  if t.startsWith("./"): t = t[2 .. ^1]
  if t.len == 0 or t.contains("://"): return ""
  var matched = false
  for ext in knownExtensions:
    if t.toLowerAscii().endsWith(ext):
      matched = true
      break
  if not matched: return ""
  # A bare extension-with-no-stem ("the file .md") is not a path.
  let slash = t.rfind('/')
  let stem = if slash >= 0: t[slash + 1 .. ^1] else: t
  if stem.len <= 1 or stem[0] == '.': return ""
  for ch in t:
    if ch notin {'/', '.', '-', '_'} and not ch.isAlphaNumeric: return ""
  normalizePath(t)

proc isPathish*(s: string): bool = pathishToken(s).len > 0

proc findWriteVerb(s: string): string =
  ## The write verb a sentence uses, or "" — searched as whole words so
  ## "updatedAt" or "createdAt" in passing do not make prose a write claim.
  let lower = s.toLowerAscii()
  for verb in writeVerbs:
    var i = 0
    while true:
      let at = lower.find(verb, i)
      if at < 0: break
      let before = if at == 0: ' ' else: lower[at - 1]
      let afterIdx = at + verb.len
      let after = if afterIdx >= lower.len: ' ' else: lower[afterIdx]
      if not (before.isAlphaNumeric or before in {'_', '-'}) and
          not (after.isAlphaNumeric or after in {'_', '-'}):
        return verb
      i = at + 1

proc findCommandVerb(s: string): string =
  ## The observed-command verb a sentence uses, or "".
  let lower = s.toLowerAscii()
  for verb in commandVerbs:
    var i = 0
    while true:
      let at = lower.find(verb, i)
      if at < 0: break
      let before = if at == 0: ' ' else: lower[at - 1]
      let afterIdx = at + verb.len
      let after = if afterIdx >= lower.len: ' ' else: lower[afterIdx]
      if not (before.isAlphaNumeric or before in {'_', '-'}) and
          not (after.isAlphaNumeric or after in {'_', '-'}):
        return verb
      i = at + 1

proc commandNameAfter(s: string; verb: string): string =
  ## The command named after a run verb: the first token that is not a filler
  ## word. Only the leading token is kept, so a report of `make test-server`
  ## matches a receipt for the same command however the child quoted the rest.
  let lower = s.toLowerAscii()
  let at = lower.find(verb)
  if at < 0: return ""
  var toks = s[at + verb.len .. ^1].splitWhitespace()
  while toks.len > 0 and toks[0].toLowerAscii() in
      ["the", "a", "an", "it", "that", "this", "full", "whole", "my", "our",
       "suite", "tests", "test"]:
    toks.delete(0)
  if toks.len == 0: return ""
  var tok = toks[0].strip(chars = {'`', '"', '\'', ',', ';', ':', ')',
                                    '(', '[', ']', '*', '!'})
  # Normalize with the SAME rule as a path claim, so "./var/bin/niffler" and
  # "var/bin/niffler" are one command. Doing it inline here is what produced a
  # "/var/bin/niffler" spelling (the leading dot was eaten as sentence
  # punctuation), which no receipt could ever match.
  tok = normalizePath(tok)
  if tok.endsWith(".") and not tok.endsWith("../"): tok = tok[0 .. ^2]
  if tok.len == 0: return ""
  for ch in tok:
    if ch notin {'/', '.', '-', '_', ':'} and not ch.isAlphaNumeric: return ""
  tok

proc classifyClaim*(text: string): Claim =
  ## Decide what KIND of claim a sentence makes, and extract the noun it is
  ## about. Sentence-level on purpose: "I fixed X and the tests pass" contains
  ## two claims with different coverage, and treating it as one would let a
  ## fabricated half hide behind a true half.
  result.text = text.strip()
  result.kind = ccUnchecked
  if result.text.len == 0: return

  # Write claims first: they are the ones whose receipt class makes an absent
  # observation MEANINGFUL, and a sentence naming a path is almost always about
  # the path rather than about a command that happened to mention it.
  let writeVerb = findWriteVerb(result.text)
  if writeVerb.len > 0:
    for tok in result.text.splitWhitespace():
      let candidate = pathishToken(tok)
      if candidate.len > 0:
        result.kind = ccWrite
        result.path = candidate
        return

  # A bare path with no verb is still a claim about a file; whether it was
  # written or merely read is unknown, so it stays unchecked. The command check
  # comes next so "ran make test" is not swallowed by a stray path.
  let cmdVerb = findCommandVerb(result.text)
  if cmdVerb.len > 0:
    let cmd = commandNameAfter(result.text, cmdVerb)
    if cmd.len > 0:
      result.kind = ccCommand
      result.command = cmd
      return

proc splitClaims*(reply: string): seq[string] =
  ## Sentences, keeping code spans intact (a path inside backticks is the most
  ## common way a child cites one, and splitting mid-span would lose it).
  ## Bullet lines are their own claims: a settled child usually reports a list,
  ## and treating a whole list as one sentence would let one fabricated line
  ## hide behind a true one.
  for raw in reply.splitLines():
    var line = raw.strip()
    if line.len == 0: continue
    if line.startsWith("- ") or line.startsWith("* "):
      line = line[2 .. ^1].strip()
    elif line.len > 2 and line[0].isDigit and line[1] == '.':
      line = line[2 .. ^1].strip()
    for sentence in line.split(". "):
      # "fixed X and ran Y" asserts two separate observations with different
      # receipt classes; keeping it whole lets one fabricated half hide behind
      # a truthfully corroborated one.
      for part in sentence.split(" and "):
        let s = part.strip().strip(chars = {'.', '!', ' '})
        if s.len > 0: result.add s

proc parseReceipt*(node: JsonNode): Receipt =
  ## A stored receipt back into the ledger type. Raises on a malformed one:
  ## a receipt that cannot be read must not silently count as evidence.
  if node == nil or node.kind != JObject:
    raise newException(ValueError, "receipt must be an object")
  result.kind = case node{"kind"}.getStr("")
                of "command": rkCommand
                of "write": rkWrite
                else: raise newException(ValueError, "unknown receipt kind")
  result.tool = node{"tool"}.getStr("")
  if result.tool.len == 0:
    raise newException(ValueError, "receipt must name its tool")
  result.path = normalizePath(node{"path"}.getStr(""))
  result.command = node{"command"}.getStr("")
  result.ok = node{"ok"}.getBool(false)
  result.failedCmd = node{"failedCmd"}.getBool(false)
  result.callId = node{"callId"}.getStr("")
  result.at = node{"at"}.getFloat(0)

proc adjudicateClaim*(claim: Claim; receipts: seq[Receipt];
                      writeCapable, commandCapable: bool): ClaimVerdict =
  ## ONE claim against the host's receipts. `writeCapable`/`commandCapable` say
  ## whether the child's tool surface could ever have produced a receipt in that
  ## class: a child with no write tool cannot have written anything, so its
  ## "I fixed docs/WIRE.md" is unverified BY CONSTRUCTION — and saying
  ## "contradicted" would be an accusation the host cannot actually make.
  result.text = claim.text
  result.kind = claim.kind
  case claim.kind
  of ccUnchecked:
    result.verdict = cvUnverified
    result.reason = "no receipt class covers this kind of claim " &
      "(it is a judgment or a plan, not an observation)"
  of ccWrite:
    if not writeCapable:
      result.verdict = cvUnverified
      result.reason = "this child had no write-capable tool, so the host " &
        "could never have observed the write it claims"
      return
    var covered = 0
    for r in receipts:
      if r.kind != rkWrite: continue
      inc covered
      if r.path.len > 0 and r.path == claim.path and r.ok:
        result.verdict = cvCorroborated
        result.reason = "the host observed " & r.tool & " writing " &
          claim.path & " (call " & r.callId & ")"
        return
    if covered == 0:
      result.verdict = cvUnverified
      result.reason = "no write receipt exists for this child, so the claim " &
        "cannot be checked"
    else:
      result.verdict = cvContradicted
      result.reason = $covered & " write receipt(s) exist and none of them " &
        "touched " & claim.path
  of ccCommand:
    if not commandCapable:
      result.verdict = cvUnverified
      result.reason = "this child had no command-capable tool, so the host " &
        "could never have observed the run it claims"
      return
    var covered = 0
    for r in receipts:
      if r.kind != rkCommand: continue
      inc covered
      if r.command.len > 0 and r.command == claim.command:
        if r.failedCmd:
          result.verdict = cvContradicted
          result.reason = "the host observed `" & r.command &
            "` and it FAILED (call " & r.callId & ")"
        else:
          result.verdict = cvCorroborated
          result.reason = "the host observed `" & r.command & "` running " &
            "(call " & r.callId & ")"
        return
    if covered == 0:
      result.verdict = cvUnverified
      result.reason = "no command receipt exists for this child, so the run " &
        "it reports cannot be checked"
    else:
      result.verdict = cvContradicted
      result.reason = $covered & " command receipt(s) exist and none is `" &
        claim.command & "`"

proc adjudicate*(reply: string; receipts: seq[Receipt];
                 writeCapable, commandCapable: bool): Adjudication =
  ## Every claim in a settlement reply, judged against the host's receipts.
  ## Only assertions are judged: a sentence with no write verb and no "ran" is
  ## `unchecked`, which is the honest answer and the reason this cannot become
  ## a liar detector for prose.
  for text in splitClaims(reply):
    let claim = classifyClaim(text)
    # `ccUnchecked` means the sentence asserts no observation — prose, a plan,
    # an opinion. It is NOT a claim that was checked and failed to verify, and
    # counting it would break the compatibility requirement (a prose-only child
    # must settle exactly as before). Only an OBSERVATION can be adjudicated.
    if claim.kind == ccUnchecked: continue
    inc result.checked
    let verdict = adjudicateClaim(claim, receipts, writeCapable, commandCapable)
    result.claims.add verdict
    case verdict.verdict
    of cvCorroborated: inc result.corroborated
    of cvContradicted: inc result.contradicted
    of cvUnverified: inc result.unverified

proc renderAdjudication*(a: Adjudication): string =
  ## What the PARENT (and the human) sees. Adjudicated status first, then the
  ## receipts' verdict, and the child's prose is separate — never a preface the
  ## reader has to distrust afterwards.
  ##
  ## Empty when the child made no adjudicable claim: a prose-only or advisory
  ## child settles byte-for-byte as it did before, which is the compatibility
  ## requirement in issue #151.
  if a.claims.len == 0:
    return ""
  result = "[completion check: "
  result &= $a.corroborated & " corroborated, " & $a.contradicted &
            " contradicted, " & $a.unverified & " unchecked]\n"
  for c in a.claims:
    result &= "- " & $c.verdict & ": " & c.text & "\n"
    result &= "  " & c.reason & "\n"

proc adjudicatedStatus*(a: Adjudication; claimedStatus: string): string =
  ## Rule 1, in code: a verdict can only ever LOWER confidence in a settlement,
  ## and the status itself is never changed. Kept as a named proc so the rule is
  ## visible at the call site rather than implied by its absence.
  discard a
  claimedStatus
