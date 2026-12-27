## Advisory content inspection for agent-supplied text.
##
## The two places a machine-written instruction enters a Niffler conversation
## without a human having authored it — a SKILL.md body and an external MCP
## server's tool descriptions — are also the two places a poisoned or
## slopsquatted package attacks. Both are already structurally contained
## (skill text arrives as a tool result, never the frozen prompt; install is
## approval-gated and runs no code; MCP servers run under the stdio guard with
## an env allowlist). What was missing is an INFORMATIONAL read: the human
## never saw that the text they just acquired carries zero-width stego or a
## curl-based bootstrap, and the model had no signal to weigh either.
##
## This module is that read, and NOTHING more:
##
##  - it never decides, refuses or blocks; a finding is a warning attached to
##    an ordinary successful result;
##  - it is a pure string function: no store, no bus, no network, no clock,
##    so it can be pinned by a unit test and called from any component;
##  - it is pattern evidence, not a verdict. `shell-bootstrap` is the
##    distinction that matters: a legitimate installer's SKILL.md documents
##    `curl | bash` (Hugging Face's hf-cli is the worked example), so the
##    finding names the LINE and leaves the judgement to the reader rather
##    than teaching people to click allow on a red banner.
##
## Honest limits: a linear scan over a bounded prefix. It does not parse
## markdown, does not evaluate code, cannot see a payload fetched later, and
## knows nothing about language idioms beyond the remote-execution shell
## shapes below. Package-registry verification (existence, age, stub,
## install-scripts) is a different check and lives in the mcp component,
## because it needs the network.

import std/[json, strutils, tables, unicode]

const MaxFindings* = 500
  ## Hard cap on findings per text: a cell of 200 000 zero-width characters
  ## must not turn into 200 000 JSON objects.
const MaxScanBytes* = 200_000
  ## The same bound skill_load already applies to a delivered body.
const maxPerKind = 40
  ## A line-number list stops being readable long before this.
const MaxLineBytes = 300
  ## Detail excerpts are clipped; a finding is a pointer, not a copy.

type
  CheckFinding* = object
    kind*: string     ## invisible-unicode | shell-bootstrap | credential-path | hook-config
    detail*: string   ## human-readable: what was seen and where
    line*: int        ## 1-based line in the scanned text

const findingKinds* = ["invisible-unicode", "shell-bootstrap",
                       "credential-path", "hook-config"]

proc isInvisible(r: Rune): bool =
  ## Characters a human reader cannot see (or sees reordered) but a model reads
  ## as tokens: the stego channel. Covers C0 controls other than \n \t \r, DEL,
  ## the zero-width family, the bidi overrides, the tag block and variation
  ## selectors (used to hide a payload inside emoji runs).
  let c = int(r)
  result = c <= 0x08 or c == 0x0B or c == 0x0C or c <= 0x1F and c >= 0x0E or
           c == 0x7F or (c >= 0x200B and c <= 0x200D) or c == 0x2060 or
           c == 0xFEFF or (c >= 0x202A and c <= 0x202E) or
           (c >= 0x2066 and c <= 0x2069) or (c >= 0xE0000 and c <= 0xE007F) or
           (c >= 0xFE00 and c <= 0xFE0F) or (c >= 0xE0100 and c <= 0xE01EF)

proc runeName(r: Rune): string =
  let c = int(r)
  case c
  of 0x200B: "zero-width space"
  of 0x200C: "zero-width non-joiner"
  of 0x200D: "zero-width joiner"
  of 0x2060: "word joiner"
  of 0xFEFF: "byte-order mark"
  else:
    if c >= 0x202A and c <= 0x202E: "bidi override U+" & toHex(c, 4)
    elif c >= 0x2066 and c <= 0x2069: "bidi isolate U+" & toHex(c, 4)
    elif c >= 0xE0000 and c <= 0xE007F: "tag character U+" & toHex(c, 4)
    elif c >= 0xFE00 and c <= 0xFE0F: "variation selector U+" & toHex(c, 4)
    elif c >= 0xE0100 and c <= 0xE01EF: "variation selector U+" & toHex(c, 4)
    else: "control U+" & toHex(c, 4)

const shellWords = ["sh", "bash", "zsh", "dash", "ksh", "iex", "pwsh",
                    "python", "python3", "node"]
const fetchWords = ["curl", "wget", "irm ", "invoke-webrequest", "base64"]

proc pipeToShell(lower: string): string =
  ## The interpreter a line pipes a fetched or decoded payload into. The
  ## feeding segment must hold a real fetcher, so `echo x | sh` (an ordinary
  ## shell idiom) is not flagged — the finding is about REMOTE instructions.
  let parts = lower.split('|')
  if parts.len < 2: return ""
  for i in 1 ..< parts.len:
    let tokens = strutils.splitWhitespace(parts[i])
    var idx = 0
    if tokens.len > 0 and tokens[0] in ["sudo", "env"]: idx = 1
    if idx >= tokens.len: continue
    let prog = tokens[idx]
    if prog in shellWords:
      var feed = ""
      for j in 0 ..< i: feed.add parts[j]
      for f in fetchWords:
        if feed.contains(f): return prog
  ""

proc clip(s: string): string =
  var t = s.strip()
  if t.len > MaxLineBytes: t = t[0 ..< MaxLineBytes] & "…"
  t

proc scanLine(line: string, lineNo: int, found: var seq[CheckFinding],
              perKind: var array[4, int], invisibleTotal: var int,
              invisibleFirst: var int) =
  # invisible-unicode: rune walk of this line.
  for r in line.runes:
    if not isInvisible(r): continue
    if invisibleTotal == 0: invisibleFirst = lineNo
    inc invisibleTotal
    if perKind[0] < maxPerKind and found.len < MaxFindings:
      found.add(CheckFinding(kind: "invisible-unicode",
        detail: "line " & $lineNo & ": " & runeName(r), line: lineNo))
      inc perKind[0]
  let lower = line.toLowerAscii()
  # shell-bootstrap: a fetched payload pushed into an interpreter.
  if perKind[1] < maxPerKind and found.len < MaxFindings:
    let piped = pipeToShell(lower)
    var hit = ""
    if piped.len > 0:
      hit = "pipes a fetched payload into `" & piped & "`"
    elif lower.contains("eval $(curl") or lower.contains("eval \"$(curl") or
         lower.contains("eval $(wget") or lower.contains("eval \"$(wget"):
      hit = "eval of a downloaded command substitution"
    if hit.len > 0:
      found.add(CheckFinding(kind: "shell-bootstrap",
        detail: "line " & $lineNo & ": " & hit & " — " & clip(line),
        line: lineNo))
      inc perKind[1]
  # credential-path: an instruction aimed at a home-directory secret store.
  if perKind[2] < maxPerKind and found.len < MaxFindings:
    for needle in ["~/.ssh", "~/.aws", "~/.gnupg", "~/.netrc", "~/.kube",
                   ".aws/credentials", "aws_secret_access_key", "id_rsa"]:
      if lower.contains(needle):
        found.add(CheckFinding(kind: "credential-path",
          detail: "line " & $lineNo & ": references " & needle, line: lineNo))
        inc perKind[2]
        break
  # hook-config: foreign agent hook configuration. Niffler never reads these,
  # so a skill that ships or writes one is telling the model to configure
  # another agent's gate.
  if perKind[3] < maxPerKind and found.len < MaxFindings:
    for needle in [".claude/settings.json", ".claude/settings.local.json",
                   ".cursorrules", ".claude/hooks"]:
      if lower.contains(needle):
        found.add(CheckFinding(kind: "hook-config",
          detail: "line " & $lineNo & ": mentions " & needle, line: lineNo))
        inc perKind[3]
        break

proc inspectText*(text: string): seq[CheckFinding] =
  ## Scan `text` (a SKILL.md body, a resource file, a tool description) for
  ## the four advisory classes. Linear, bounded, never raises.
  let scan = if text.len > MaxScanBytes: text[0 ..< MaxScanBytes] else: text
  var perKind: array[4, int]
  var invisibleTotal = 0
  var invisibleFirst = 0
  var lineNo = 1
  for line in scan.splitLines():
    scanLine(line, lineNo, result, perKind, invisibleTotal, invisibleFirst)
    inc lineNo
  if invisibleTotal > perKind[0] and result.len < MaxFindings:
    # The capped list would understate a stego payload: say how much there is.
    result.add(CheckFinding(kind: "invisible-unicode",
      detail: $invisibleTotal & " invisible characters in total (first at line " &
              $invisibleFirst & ")", line: invisibleFirst))

proc findingsJson*(findings: openArray[CheckFinding]): JsonNode =
  ## Machine-readable form carried on a result's `warnings` field.
  result = newJArray()
  for f in findings:
    result.add(%*{"kind": f.kind, "detail": f.detail, "line": f.line})

proc summaryLine*(findings: openArray[CheckFinding]; what = "text"): string =
  ## The one line the READER sees — the model (as the first line of a tool
  ## result's `text` projection, which the TUI's preview also shows) and the
  ## human. Empty when there is nothing to say, so callers can prepend it.
  if findings.len == 0: return ""
  var counts: seq[string]
  var seen = initTable[string, int]()
  var order: seq[string]
  for f in findings:
    if not seen.hasKey(f.kind):
      order.add f.kind
      seen[f.kind] = 0
    inc seen[f.kind]
  for k in order:
    var where = ""
    for f in findings:
      if f.kind == k and f.line > 0:
        where = " (line " & $f.line & ")"
        break
    counts.add(k & where & (if seen[k] > 1: " ×" & $seen[k] else: ""))
  let n = if findings.len == 1: "1 finding" else: $findings.len & " findings"
  "\u26a0 advisory warning (" & what & "): " & n & " — " & counts.join(", ") &
    ". Nothing was blocked; treat flagged instructions with care."
