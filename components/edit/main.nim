## edit component — the file-tools component: read, exact-text edit, write.
##
## The primary way the model touches files:
## - read: pageable plain-text reading (no line numbers — content copies
##   verbatim into edit's old_string).
## - edit: each edit matches an old_string that must occur exactly once
##   (ambiguous matches are refused with the occurrence count — fuzziness
##   never rescues ambiguity), so edits land on text the model actually
##   reproduced rather than on copied anchors. When the exact text is not
##   found, a guarded fallback cascade rescues common transcription slips:
##   per-line trailing whitespace, indentation drift, unicode punctuation
##   (smart quotes/dashes), double-escaped text, and finally block anchors
##   with a Levenshtein similarity check on the middle lines. Only the
##   matched original bytes are replaced, and a match whose span is wildly
##   larger than old_string is refused. Several edits per call are matched
##   against the same original content and may not overlap.
## - write: atomic whole-file create/overwrite/truncate.
## Every mutation is approval-gated and revertible with undo_last_edit
## (single-level per file, persisted across restarts, refused when the file
## changed after the edit). For deleting or moving large blocks without
## retyping them, install the niffler-hashline plugin and discover its
## anchored replace.

import std/[algorithm, base64, json, math, os, posix, sequtils,
            strutils, tables]
import checksums/sha1
import niffler/sdk
import niffler/readscope
import niffler/fsgate

proc posixStat(pathname: cstring, buf: var Stat): cint {.importc: "stat",
  header: "<sys/stat.h>".}
proc posixFchmod(fd: cint, mode: Mode): cint {.importc: "fchmod",
  header: "<sys/stat.h>".}
proc posixRename(oldpath, newpath: cstring): cint {.importc: "rename",
  header: "<stdio.h>".}

const
  MAX_BYTES = 100 * 1024 * 1024
  SNIFF_BYTES = 8192
  MAX_DIFF_LINES = 200
  FUZZY_SIMILARITY = 0.65   # block-anchor middle-line similarity threshold
  MAX_READ_LINES = 2000     # default read cap per call
  MAX_READ_ITEMS = 12       # read batch cap per call
  MAX_READ_BYTES = 256 * 1024
  MAX_READ_LINE_BYTES = 2 * 1024  # minified lines must not flood context
  MIN_STUB_BYTES = 512      # unchanged re-reads below this just re-dump
  DIAG_ACK_TIMEOUT_MS = 250  # the lsp enqueue ACK budget only. The request is
                             # already published, so a busy lsp pump (single
                             # threaded — its idle seam runs the previous check
                             # there) delays only our receipt, never the check
                             # and never the write that already happened.
                             # Waiting longer here is what made a cold server
                             # cost an edit 25s+, and because this component is
                             # single-threaded too, one waiting edit stalled
                             # every other session's mutation behind it.
  OUTLINE_MIN_LINES = 1000  # whole-reads above this get an lsp outline (NIF_READ_OUTLINE_LINES)
  OUTLINE_TIMEOUT_MS = 8_000  # the outline is opportunistic — never stall a read
  OUTLINE_MAX_PER_CALL = 2  # per batch call: 2 × timeout stays inside the read budget
  READ_IMAGE_MAX_PER_CALL = 4
    ## Images one `read` RESULT may contribute, across a batch. Mirrors core's
    ## per-result cap (core/attachments.nim attachResultMaxCount) because a
    ## component cannot ask core for it: a batch of twelve screenshots must
    ## report which of them did not come through rather than let core drop
    ## them silently.
  READ_IMAGE_MAX_BYTES = 3_500_000
    ## Read-image cap: above this the file is NOT attached and the caption
    ## says why. Sits under the harness's 4 MB per-image base64 ceiling with
    ## room for encoding, so an image this component agrees to send is one
    ## core will accept — a component offering more would only produce a
    ## refusal in the transcript. The provider's own limit is stricter in
    ## practice (Anthropic refuses past ~5 MB base64 and downscales beyond
    ## 1568px itself), which is why the caption tells the model to resize
    ## rather than this code doing it behind its back.

# ---------------------------------------------------------------------------
# line helpers + normalization

proc splitLf(text: string): seq[string] =
  ## Split on \n; a trailing newline does not produce a trailing empty line.
  if text.len == 0: return @[""]
  result = text.split('\n')
  if text.endsWith("\n"): result.setLen(result.len - 1)

proc detectEnding(content: string): string =
  let lfIdx = content.find('\n')
  if lfIdx < 0: return "\n"
  let crlfIdx = content.find("\r\n")
  if crlfIdx < 0: return "\n"
  if crlfIdx < lfIdx: "\r\n" else: "\n"

proc toLf(text: string): string =
  text.replace("\r\n", "\n").replace("\r", "\n")

proc restoreEnding(text, ending: string): string =
  if ending == "\r\n": text.replace("\n", "\r\n") else: text

proc stripBom(content: string): tuple[bom: string, text: string] =
  if content.startsWith("\uFEFF"): ("\uFEFF", content[3 .. ^1])
  else: ("", content)

proc trimEnd(line: string): string =
  ## Trailing spaces/tabs only — indentation is never normalized away
  ## (leading whitespace must match exactly, Nim/Python depend on it).
  var i = line.len
  while i > 0 and (line[i - 1] == ' ' or line[i - 1] == '\t'): dec i
  line[0 ..< i]

proc expand(path: string): string =
  let home = getHomeDir()
  if path == "~": home
  elif path.startsWith("~/"): home & path[1 .. ^1]
  else: path

proc toCwd(filePath, cwd: string): string =
  let expanded = expand(filePath)
  if expanded.startsWith("/"): expanded
  else: absolutePath(expanded, cwd)

proc followSymlink(path: string): string =
  result = path
  try:
    if symlinkExists(result): result = expandSymlink(result)
  except CatchableError:
    discard

# ---------------------------------------------------------------------------
# atomic write (write component's pattern)

proc writeAtomic(path: string, content: string) =
  ## Temp file + rename in the target directory; follows symlinks to the
  ## target, creates parent dirs, preserves permissions.
  var target = path
  if target.len == 0:
    raise newException(ValueError, "empty path")
  target = followSymlink(target)
  if dirExists(target):
    raise newException(ValueError, target & " is a directory")
  let dir = target.parentDir()
  if dir.len > 0: createDir(dir)
  var st: Stat
  let overwrote = posixStat(target.cstring, st) == 0
  let tmp = dir / (".tmp-" & newId())
  var f = open(tmp, fmWrite)
  try:
    f.write(content)
    if overwrote:
      discard posixFchmod(cint(f.getFileHandle()), st.st_mode and Mode(0o7777))
  finally:
    f.close()
  if posixRename(tmp.cstring, target.cstring) != 0:
    let err = $osLastError()
    if fileExists(tmp): removeFile(tmp)
    raise newException(IOError, "rename onto " & target & " failed: " & err)

# ---------------------------------------------------------------------------
# file loading

proc utfBom(sample: string): string =
  if sample.len >= 4 and sample[0 .. 3] == "\xFF\xFE\x00\x00": return "UTF-32LE"
  if sample.len >= 4 and sample[0 .. 3] == "\x00\x00\xFE\xFF": return "UTF-32BE"
  if sample.len >= 2 and sample[0 .. 1] == "\xFF\xFE": return "UTF-16LE"
  if sample.len >= 2 and sample[0 .. 1] == "\xFE\xFF": return "UTF-16BE"
  ""

type TextFile = object
  absPath: string
  bom: string
  ending: string
  normalized: string

proc sandboxGate(args: JsonNode): FsGate =
  ## The filesystem reach decision for this dispatch. Core injects `__sandbox`
  ## only for tools that declare `x-harness.sandbox`; an absent document means
  ## a direct bus call (no conversation, therefore no policy) and leaves the
  ## tools exactly as they were — the same rule stage B set for the shell
  ## guard, and the reason nothing here reads the process cwd for authority.
  gateFromContext(if args == nil: nil else: args{"__sandbox"})

proc loadText(displayPath: string, gate = FsGate()): TextFile =
  ## Read a text file for editing: relative paths resolve against NIF_ROOT,
  ## symlinks are followed to the target, the BOM is stripped (restored on
  ## write) and line endings normalized to \n (restored on write). Binaries,
  ## UTF-16/32 text and oversized files are refused.
  ##
  ## `gate` is the conversation's filesystem reach: every loader in this
  ## component funnels through here, so read, edit, replace_across and the
  ## select path are all covered at ONE place instead of four that could drift.
  let target = followSymlink(toCwd(displayPath, rootDir()))
  if dirExists(target):
    raise newException(ValueError,
      "[E_NOT_TEXT] " & displayPath & " is a directory — edit changes files; list it with bash")
  if not fileExists(target):
    raise newException(ValueError,
      "[E_NOT_FOUND] File not found: " & displayPath &
      " — edit only changes existing files; use write to create one")
  if getFileSize(target) > MAX_BYTES:
    raise newException(ValueError,
      "[E_FILE_TOO_LARGE] " & displayPath & " exceeds the 100MB edit limit; use bash")
  # Masked paths are outside tool authority for MUTATION as well as reading:
  # an edit necessarily reads the file, and the diff/observe path would then
  # echo the very content the mask exists to hide.
  if isMasked(target):
    raise newException(ValueError, "[E_MASKED] " & maskRefusal(displayPath))
  # A confined conversation reaches only its approved roots. Checked BEFORE the
  # read, so the bytes never enter this process, and after the mask check so a
  # masked path keeps its own, more specific refusal.
  guardRead(gate, target, displayPath)
  let raw = readFile(target)
  if raw.len == 0:
    raise newException(ValueError,
      "[E_EMPTY] " & displayPath & " is empty — use write to create content")
  let sampleLen = min(SNIFF_BYTES, raw.len)
  let sample = raw[0 ..< sampleLen]
  if '\0' in sample:
    raise newException(ValueError,
      "[E_NOT_TEXT] " & displayPath & " looks binary (NUL bytes) — edit only supports text")
  let bomEnc = utfBom(sample)
  if bomEnc.len > 0:
    raise newException(ValueError,
      "[E_NOT_TEXT] " & displayPath & " is " & bomEnc &
      " encoded — edit writes UTF-8; convert it with bash first")
  let (bom, body) = stripBom(raw)
  TextFile(absPath: target, bom: bom, ending: detectEnding(body),
           normalized: toLf(body))

# ---------------------------------------------------------------------------
# matching

proc countOccurrences(content, needle: string): tuple[count, first: int] =
  result.first = -1
  var i = 0
  while true:
    let idx = content.find(needle, i)
    if idx < 0: break
    if result.count == 0: result.first = idx
    inc result.count
    i = idx + needle.len

proc lineStarts(content: string): seq[int] =
  result = @[0]
  for i, ch in content:
    if ch == '\n': result.add(i + 1)

proc levenshtein(a, b: string): int =
  if a.len == 0: return b.len
  if b.len == 0: return a.len
  var prev = newSeq[int](b.len + 1)
  var cur = newSeq[int](b.len + 1)
  for j in 0 .. b.len: prev[j] = j
  for i in 1 .. a.len:
    cur[0] = i
    for j in 1 .. b.len:
      let cost = if a[i - 1] == b[j - 1]: 0 else: 1
      cur[j] = min(min(cur[j - 1] + 1, prev[j] + 1), prev[j - 1] + cost)
    swap(prev, cur)
  prev[b.len]

proc unicodeFold(s: string): string =
  ## Smart punctuation → ASCII (pi's normalizeForFuzzyMatch, minus NFKC):
  ## the usual transcription slips when a model retypes quoted text.
  const pairs = [
    ("\u2018", "'"), ("\u2019", "'"), ("\u201A", "'"), ("\u201B", "'"),
    ("\u201C", "\""), ("\u201D", "\""), ("\u201E", "\""),
    ("\u2010", "-"), ("\u2011", "-"), ("\u2012", "-"), ("\u2013", "-"),
    ("\u2014", "-"), ("\u2015", "-"), ("\u2212", "-"),
    ("\u00A0", " "), ("\u2002", " "), ("\u2003", " "), ("\u2004", " "),
    ("\u2005", " "), ("\u2006", " "), ("\u2007", " "), ("\u2008", " "),
    ("\u2009", " "), ("\u200A", " "), ("\u202F", " "), ("\u205F", " "),
    ("\u3000", " "), ("\u2026", "...")
  ]
  result = s
  for p in pairs: result = result.replace(p[0], p[1])

proc unescapeText(s: string): string =
  ## Unescape a double-escaped old_string: models sometimes write literal
  ## \n / \t inside tool args where real newlines were intended.
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len:
      case s[i + 1]
      of 'n': result.add('\n'); inc i, 2
      of 't': result.add('\t'); inc i, 2
      of 'r': result.add('\r'); inc i, 2
      of '"': result.add('"'); inc i, 2
      of '\'': result.add('\''); inc i, 2
      of '\\': result.add('\\'); inc i, 2
      else:
        result.add(s[i]); inc i
    else:
      result.add(s[i]); inc i

proc disproportionate(matched, oldString: string): bool =
  ## Guard against runaway fuzzy matches (opencode's rule): a candidate span
  ## spanning far more lines — or vastly more bytes — than old_string asked
  ## for is a sign the fallback latched onto the wrong region.
  let oldN = splitLf(oldString).len
  let searchN = splitLf(matched).len
  if searchN >= max(oldN + 3, oldN * 2): return true
  if oldN == 1: return false
  result = matched.strip().len >
    max(oldString.strip().len + 500, oldString.strip().len * 4)

# --- fallback tiers: each finds whole-line windows matching oldLines with a
# progressive normalization. A tier succeeds only when exactly one window
# matches; ambiguity is an error, never a license to go fuzzier.

type Window = tuple[w, m: int]

proc trailingTrimWindows(lines, oldLines: seq[string]): seq[Window] =
  let m = oldLines.len
  if m == 0 or lines.len < m: return @[]
  let strippedOld = oldLines.mapIt(trimEnd(it))
  for i in 0 .. lines.len - m:
    var ok = true
    for j in 0 ..< m:
      if trimEnd(lines[i + j]) != strippedOld[j]:
        ok = false
        break
    if ok: result.add((i, m))

proc fullTrimWindows(lines, oldLines: seq[string]): seq[Window] =
  ## Indentation drift: leading AND trailing whitespace forgiven per line.
  let m = oldLines.len
  if m == 0 or lines.len < m: return @[]
  let strippedOld = oldLines.mapIt(it.strip())
  for i in 0 .. lines.len - m:
    var ok = true
    for j in 0 ..< m:
      if lines[i + j].strip() != strippedOld[j]:
        ok = false
        break
    if ok: result.add((i, m))

proc unicodeWindows(lines, oldLines: seq[string]): seq[Window] =
  ## Smart quotes/dashes/unicode spaces folded to ASCII, trailing whitespace
  ## forgiven; indentation must still match.
  let m = oldLines.len
  if m == 0 or lines.len < m: return @[]
  let foldedOld = oldLines.mapIt(trimEnd(unicodeFold(it)))
  for i in 0 .. lines.len - m:
    var ok = true
    for j in 0 ..< m:
      if trimEnd(unicodeFold(lines[i + j])) != foldedOld[j]:
        ok = false
        break
    if ok: result.add((i, m))

proc blockAnchorWindows(lines, oldLines: seq[string]): seq[Window] =
  ## opencode's block-anchor fallback (cline/gemini lineage): first and last
  ## lines anchor the block; the middle only needs Levenshtein similarity
  ## >= FUZZY_SIMILARITY. Rescues a slightly-paraphrased middle. Needs at
  ## least 3 lines so the anchors carry meaning.
  let m = oldLines.len
  if m < 3 or lines.len < m: return @[]
  let first = oldLines[0].strip()
  let last = oldLines[m - 1].strip()
  let maxDelta = max(1, m div 4)
  var candidates: seq[tuple[i, j: int]] = @[]
  for i in 0 ..< lines.len:
    if lines[i].strip() != first: continue
    for j in i + 2 ..< lines.len:
      if lines[j].strip() == last:
        if abs((j - i + 1) - m) <= maxDelta:
          candidates.add((i, j))
        break
  for c in candidates:
    let actual = c.j - c.i + 1
    let toCheck = min(m - 2, actual - 2)
    if toCheck <= 0:
      result.add((c.i, actual))
      continue
    var similarity = 0.0
    for k in 1 ..< m - 1:
      if k >= actual - 1: break
      let a = lines[c.i + k].strip()
      let b = oldLines[k].strip()
      let maxLen = max(a.len, b.len)
      if maxLen == 0: continue
      similarity += (1.0 - levenshtein(a, b).float / maxLen.float) /
        toCheck.float
      if similarity >= FUZZY_SIMILARITY: break
    if similarity >= FUZZY_SIMILARITY:
      result.add((c.i, actual))

# ---------------------------------------------------------------------------
# diff rendering

proc compactDiff(oldContent, newContent: string, context = 3):
    tuple[diff: string, firstLine, lastLine: int] =
  ## Trimmed common prefix/suffix with a bounded changed middle and context
  ## lines around it (no LCS — one changed region per response is enough to
  ## show the model what landed where).
  let a = splitLf(oldContent)
  let b = splitLf(newContent)
  var p = 0
  while p < a.len and p < b.len and a[p] == b[p]: inc p
  var sa = a.len - 1
  var sb = b.len - 1
  while sa >= p and sb >= p and a[sa] == b[sb]:
    dec sa
    dec sb
  let oldMid = a[p ..< sa + 1]
  let newMid = b[p ..< sb + 1]
  result.firstLine = p + 1
  result.lastLine = p + newMid.len
  var outp: seq[string] = @[]
  let preStart = max(0, p - context)
  if preStart > 0: outp.add("  ...")
  for i in preStart ..< p: outp.add("    " & a[i])
  var shown = 0
  for line in oldMid:
    if shown >= MAX_DIFF_LINES:
      outp.add("  ... (removed lines truncated)")
      break
    outp.add("- " & line)
    inc shown
  shown = 0
  for line in newMid:
    if shown >= MAX_DIFF_LINES:
      outp.add("  ... (added lines truncated)")
      break
    outp.add("+ " & line)
    inc shown
  let postEnd = min(a.len, sa + 1 + context)
  for i in sa + 1 ..< postEnd: outp.add("    " & a[i])
  if postEnd < a.len: outp.add("  ...")
  result.diff = outp.join("\n")

# ---------------------------------------------------------------------------
# undo store (single-level, per file, persisted across restarts)

type UndoEntry = object
  content: string        # pre-edit content (LF-normalized)
  bom: string
  ending: string
  resultContent: string  # post-edit content, for staleness checks

# Undo and seen-state live in the STORE — one document per (conversation,
# file): kinds edit-undo / edit-seen, id "<session>:<absolute path>". They used
# to share one JSON file under XDG_CONFIG_HOME, rewritten in full on every
# mutation: machine-global (two conversations editing one file shared a single
# undo entry) and unbounded (measured 51 MB after a few bench runs), so a
# 27-file bulk replacement rewrote ~2.8 GB and held this component's pump for
# 53 s — stalling every other session's reads queued behind it. Store documents
# are O(1) to write, scoped to the conversation that owns them, and swept with
# it (core's conversation_delete drops both kinds).
const
  undoKind = "edit-undo"
  seenKind = "edit-seen"
  STORE_TIMEOUT_MS = 5000

# ---------------------------------------------------------------------------
# seen-state: what each conversation last observed of a file
#
# Keyed by (session, absolute target) so parallel conversations never see
# each other's state; calls without a session (cli scripting, other
# components) are never tracked and behave exactly as before. Digests cover
# the RAW file bytes (BOM and line endings included) — the same bytes read
# and write see on disk. Three consumers:
# - read: an unchanged FULL re-read returns a compact confirmation instead
#   of re-dumping bytes the conversation already holds,
# - edit: refuses to match against a file whose bytes changed since the
#   conversation last saw them (E_STALE — old_string may match text the
#   model has never seen),
# - write: reports lines + digest so "did it land?" needs no re-read.

type SeenEntry = object
  digest: string
  bytes: int
  lines: int
  full: bool     # the conversation holds (or can derive) the full content

var gLazyInstructions = initTable[string, bool]()

const instructionCandidates = ["AGENTS.override.md", "AGENTS.md", "AGENTS.MD"]
const localInstruction = "AGENTS.local.md"

proc lazyInstructionText(session, target: string, gate = FsGate()): string =
  ## Return newly discovered instructions for directories below the harness
  ## root. The initial system prompt already contains the root/ancestor
  ## constitution; read-triggered loading keeps monorepo subtrees out of that
  ## frozen prefix until the model actually enters one.
  ##
  ## `gate` matters here: this is a READ the model did not ask for, of files it
  ## did not name, so a confined conversation must not receive instructions out
  ## of a tree its policy excludes. Skipping them is silent by design — a
  ## policy refusal is not a read failure and must not turn a working read into
  ## an error.
  if session.len == 0: return ""
  var root = absolutePath(rootDir())
  while root.len > 1 and root.endsWith("/"): root.setLen(root.len - 1)
  let absoluteTarget = absolutePath(target)
  if not absoluteTarget.startsWith(root & "/"): return ""
  var dir = absoluteTarget.parentDir()
  var chunks: seq[string]
  while dir.len > root.len and dir.startsWith(root & "/"):
    var paths: seq[string]
    for name in instructionCandidates:
      let path = dir / name
      if fileExists(path):
        paths.add(path)
        break # primary files shadow each other in one directory
    let local = dir / localInstruction
    if fileExists(local): paths.add(local)
    for path in paths:
      if gate.isConfined and not gate.allowRead(path): continue
      let key = session & "\x1f" & path
      if gLazyInstructions.hasKey(key): continue
      gLazyInstructions[key] = true
      try:
        chunks.add("<lazy_project_instructions path=\"" &
                   relativePath(path, root) & "\">\n" & readFile(path) &
                   "\n</lazy_project_instructions>")
      except CatchableError:
        discard
    dir = dir.parentDir()
  if chunks.len == 0: return ""
  "[Instructions loaded because this read entered a subdirectory:\n" &
    chunks.join("\n\n") & "]"

proc unchangedText(path, raw: string): string =
  let (_, body) = stripBom(raw)
  "[unchanged] " & path & ": " & $raw.len & " bytes, " &
    $splitLf(toLf(body)).len & " lines, digest " & $secureHash(raw) &
    " — byte-identical to what this conversation last read/wrote, so the " &
    "bytes already in context are current; not re-dumping. Pass force=true " &
    "(or an offset/limit window) to see them again."

proc stateId(session, target: string): string = session & ":" & target

proc undoScope(session: string): string =
  ## Undo is conversation-scoped. A caller with no conversation (cli scripting,
  ## another component) shares one standalone scope — which is what it
  ## effectively had when undo was keyed by path alone, minus the collision
  ## with every live conversation editing the same file.
  if session.len > 0: session else: "__standalone"

proc putDoc(c: Component, kind, id: string, value: JsonNode): bool =
  ## One document per (conversation, file). Failure is the caller's business:
  ## a mutation refuses rather than lose undo history, an observation is
  ## best-effort.
  try:
    discard c.request("store", "put",
      %*{"kind": kind, "id": id, "value": value}, STORE_TIMEOUT_MS)
    result = true
  except CatchableError:
    result = false

proc getDoc(c: Component, kind, id: string): JsonNode =
  try:
    result = c.request("store", "get", %*{"kind": kind, "id": id},
                       STORE_TIMEOUT_MS){"value"}
  except CatchableError:
    result = nil

proc delDoc(c: Component, kind, id: string) =
  try:
    discard c.request("store", "del", %*{"kind": kind, "id": id},
                      STORE_TIMEOUT_MS)
  except CatchableError:
    discard

proc seenOf(c: Component, session, target: string): SeenEntry =
  ## What this conversation last observed of this file. The zero value means
  ## "never looked" — also what an unreachable store answers, which is always
  ## the safe direction: it costs a full dump or an unrefused edit, never a
  ## wrong refusal.
  result = SeenEntry()
  if session.len == 0: return
  let v = getDoc(c, seenKind, stateId(session, target))
  if v == nil or v.kind != JObject: return
  result = SeenEntry(digest: v{"digest"}.getStr(""),
                     bytes: v{"bytes"}.getInt(0),
                     lines: v{"lines"}.getInt(0),
                     full: v{"full"}.getBool(false))

proc observe(c: Component, session, target, raw: string, full: bool,
             persist = false) =
  ## Record what a conversation just observed. `persist` is the correction
  ## gate, not a durability knob: a read that only confirms what the record
  ## already says writes nothing (saving a bus round trip per read), while a
  ## read that observes different bytes writes the correction so a stale
  ## record cannot wedge edits that re-reads would otherwise never clear.
  ## Mutations always record.
  if session.len == 0 or not persist: return
  let (_, body) = stripBom(raw)
  discard putDoc(c, seenKind, stateId(session, target),
    %*{"digest": $secureHash(raw), "bytes": raw.len,
       "lines": splitLf(toLf(body)).len, "full": full})

proc undoEntry(c: Component, session, target: string): tuple[found: bool,
                                                             entry: UndoEntry] =
  result = (false, UndoEntry(ending: "\n"))
  let v = getDoc(c, undoKind, stateId(undoScope(session), target))
  if v == nil or v.kind != JObject: return
  let ending = v{"ending"}.getStr("\n")
  if ending != "\n" and ending != "\r\n": return
  result = (true, UndoEntry(content: v{"content"}.getStr(""),
                            bom: v{"bom"}.getStr(""),
                            ending: ending,
                            resultContent: v{"resultContent"}.getStr("")))

proc saveUndo(c: Component, session, path: string,
              entry: UndoEntry): tuple[persisted: bool, restore: proc()] =
  ## Persist the undo record BEFORE the edit is written; a failed persist
  ## refuses the edit (the file is never touched). restore() re-installs the
  ## previous record if the write itself fails.
  let id = stateId(undoScope(session), path)
  let previous = getDoc(c, undoKind, id)
  if not putDoc(c, undoKind, id,
      %*{"content": entry.content, "bom": entry.bom, "ending": entry.ending,
         "resultContent": entry.resultContent}):
    result.persisted = false
    return
  result.persisted = true
  result.restore = proc() =
    if previous == nil or previous.kind != JObject:
      delDoc(c, undoKind, id)
    else:
      discard putDoc(c, undoKind, id, previous)

proc clearUndo(c: Component, session, path: string) =
  delDoc(c, undoKind, stateId(undoScope(session), path))

# ---------------------------------------------------------------------------
# edit resolution

type Span = tuple[start, length: int, replacement: string, added, removed: int]

proc allSpans(content, needle, replacement: string): seq[Span] =
  ## Every non-overlapping occurrence of needle (replace_all).
  var i = 0
  while true:
    let idx = content.find(needle, i)
    if idx < 0: break
    result.add((idx, needle.len, replacement,
                splitLf(replacement).len, splitLf(needle).len))
    i = idx + needle.len

proc windowSpan(content: string, lines: seq[string], starts: seq[int],
                win: Window, oldNorm, newNorm: string): Span =
  ## Convert a matched whole-line window to a char span of the ORIGINAL
  ## bytes; the span swallows the newline after the last matched line so the
  ## replacement keeps following lines whole.
  let s = starts[win.w]
  let e = if win.w + win.m < lines.len: starts[win.w + win.m] else: content.len
  let matched = content[s ..< e]
  if disproportionate(matched, oldNorm):
    raise newException(ValueError,
      "[E_SPAN_TOO_LARGE] Refusing the fuzzy match: the matched span is " &
      "much larger than old_string. Re-read the file and provide the full " &
      "exact old_string for the intended replacement.")
  var replacement = newNorm
  if e > 0 and content[e - 1] == '\n' and replacement.len > 0 and
      not replacement.endsWith("\n"):
    replacement.add('\n')
  (s, e - s, replacement, splitLf(replacement).len, splitLf(matched).len)

proc resolveSpans(content, path: string, lines: seq[string], starts: seq[int],
                  oldNorm, newNorm: string, replaceAll: bool): seq[Span] =
  ## Match one edit against the content: exact first (uniqueness enforced —
  ## ambiguity is refused, never fuzzied away), then the fallback cascade
  ## for not-found cases. Returns the char spans to splice.
  let exact = countOccurrences(content, oldNorm)
  if exact.count > 1 and not replaceAll:
    raise newException(ValueError,
      "[E_AMBIGUOUS] old_string occurs " & $exact.count & " times in " & path &
      " — include surrounding lines to match once; set replace_all only if " &
      "every occurrence should change.")
  if exact.count >= 1:
    return allSpans(content, oldNorm, newNorm)

  let oldLines = splitLf(oldNorm)
  let tiers = @[(trailingTrimWindows, "trailing whitespace"),
                (fullTrimWindows, "indentation"),
                (unicodeWindows, "unicode punctuation"),
                (blockAnchorWindows, "block anchors")]
  var wins: seq[Window] = @[]
  var tierName = ""
  for (finder, name) in tiers:
    wins = finder(lines, oldLines)
    tierName = name
    if wins.len > 0: break
  if wins.len > 1:
    raise newException(ValueError,
      "[E_AMBIGUOUS] old_string (after " & tierName &
      " normalization) occurs " & $wins.len & " times in " & path &
      " — include surrounding lines to match once; set replace_all only if " &
      "every occurrence should change.")
  if wins.len == 1:
    return @[windowSpan(content, lines, starts, wins[0], oldNorm, newNorm)]

  # double-escaped old_string: unescape, then exact and trailing-trim
  let oldUn = unescapeText(oldNorm)
  if oldUn != oldNorm:
    let (cnt, first) = countOccurrences(content, oldUn)
    if cnt > 1:
      raise newException(ValueError,
        "[E_AMBIGUOUS] old_string (unescaped) occurs " & $cnt & " times in " &
         path & " — include surrounding lines to match once; set replace_all only if " &
         "every occurrence should change.")
    if cnt == 1:
      return @[(first, oldUn.len, newNorm,
                splitLf(newNorm).len, splitLf(oldUn).len)]
    wins = trailingTrimWindows(lines, splitLf(oldUn))
    if wins.len > 1:
      raise newException(ValueError,
        "[E_AMBIGUOUS] old_string (after escaped-text normalization) occurs " &
        $wins.len & " times in " & path &
        " — include surrounding lines to match once; set replace_all only if " &
        "every occurrence should change.")
    if wins.len == 1:
      return @[windowSpan(content, lines, starts, wins[0], oldNorm, newNorm)]

  raise newException(ValueError,
    "[E_NOT_FOUND] old_string not found in " & path &
    ". It must match the file exactly, including whitespace, indentation " &
    "and newlines — the fallbacks (trailing whitespace, indentation, " &
    "unicode punctuation, block anchors, escaped text) all failed. Read " &
    "the file and copy the text verbatim.")


var gOutlineBudget = 0
  ## Outline lookups left for the READ IN FLIGHT. A stack of counters, not one
  ## number: handlers are re-entered from inside a blocking one (the SDK's
  ## procutil onWait hook / tick, bounded by maxReentrantDepth), so a nested
  ## read would otherwise reset and consume the OUTER batch's budget — and the
  ## outer read would then pull outlines for every remaining file.
  ## Each read pushes its own OUTLINE_MAX_PER_CALL and pops it on return.
  ## Whole-read outline attempts left in the current read call; reset per
  ## dispatch in hReadTool. The SDK pump is single-threaded, so a module
  ## global is a safe per-call cap (latency guard, not correctness).

proc outlineMinLines(): int =
  ## NIF_READ_OUTLINE_LINES overrides the whole-read outline threshold;
  ## 0 disables the feature.
  try: result = parseInt(getEnv("NIF_READ_OUTLINE_LINES", $OUTLINE_MIN_LINES))
  except CatchableError: result = OUTLINE_MIN_LINES

proc outlineSection(c: Component, target, path: string, total: int): string =
  ## Whole-read outline: query the lsp component's documentSymbol instead of
  ## dumping the bytes (the model asked for the whole file, but what it
  ## usually wants is orientation). Read itself stays language-agnostic —
  ## which servers cover which extensions is the lsp registry's data, the
  ## same seam edit's diagnostics push uses. Every failure mode is silent:
  ## no lsp component (instant no-responders), no server for the extension
  ## (error envelope), a slow or cold server (timeout) — all fall back to
  ## the normal content read.
  if gOutlineBudget <= 0: return ""
  dec gOutlineBudget
  var resp: JsonNode
  try:
    resp = c.request("lsp", "lsp",
      %*{"operation": "documentSymbol", "path": target}, OUTLINE_TIMEOUT_MS)
  except CatchableError:
    return ""
  if not resp{"ok"}.getBool(false) or resp{"text"} == nil: return ""
  let outline = resp{"text"}.getStr("")
  if outline.len == 0: return ""
  result = path & " is " & $total & " lines. Outline (from the language server):\n\n" &
    outline &
    "\n\n[Outline instead of the full text. Read windows with offset/limit " &
    "(up to 12 ranges per call), or offset=1 to read the whole file anyway.]"

proc diagWhy(resp: JsonNode): string =
  ## One readable reason out of a failed lsp reply (its error code/message, or
  ## failing that its text), for the "not checked" note.
  let errN = resp{"error"}
  if errN != nil and errN.kind == JString and errN.getStr().len > 0:
    return errN.getStr()
  let textN = resp{"text"}
  if textN != nil and textN.kind == JString and textN.getStr().len > 0:
    return textN.getStr()
  return "diagnostics unavailable"

proc lspDiagnosticsSection(c: Component, session, target: string,
                           first, last: int): string =
  ## After a successful edit, ask the lsp component for diagnostics WITHOUT
  ## waiting for them. The check runs in the lsp component's idle seam and the
  ## rendered result is delivered on the conversation's .diag subject; core's
  ## runner drains it (pumpDiag) and appends it as history.
  ##
  ## This used to block the edit: every cold server cost 25s and answered
  ## "server busy or still indexing" (39 times in one ten-cell bench run, ~16
  ## minutes, no information). The check runs in the lsp component's idle
  ## seam; the edit only has to hand it over.
  ##
  ## The ack budget is short on purpose, and there is deliberately no second
  ## lookup when it runs out. The lsp component is single-threaded and runs
  ## the previous check in that same pump, so its answer to the NEXT request
  ## can be seconds away; asking it a second question (the old lsp_servers
  ## fallback) would re-block the edit on exactly the same queue. The request
  ## is already published when the ack misses its budget, so the verdict is
  ## on its way regardless — say so and return. This component's own pump is
  ## serialized too, so a mutation that waits here delays every other
  ## session's mutation as well.
  ##
  ## One case stays silent: a file type no registry entry claims (a .md edit
  ## is nobody's language-server business). Everything else gets a line, so
  ## "checked and clean" never looks like "nothing happened".
  if session.len == 0: return ""     # no conversation to report back to
  var resp: JsonNode
  try:
    resp = c.request("lsp", "lsp",
      %*{"operation": "diagnostics", "path": target, "async": true,
         "session": session, "first": first, "last": last},
      DIAG_ACK_TIMEOUT_MS)
  except CatchableError as e:
    if "E_LSP_UNCONFIGURED" in e.msg: return ""
    # A file outside the conversation's workspace is a fact about where the
    # agent is working: silently, it looks identical to "no server for this
    # file type" and a whole session can go by with no diagnostics and no
    # signal.
    if "E_LSP_SCOPE" in e.msg:
      return "\n\n[lsp: not checked — " & target & " is outside this " &
             "conversation's workspace; language-server diagnostics only " &
             "cover files inside it.]"
    if "timed out" in e.msg:
      return "\n\n[lsp: diagnostics queued — they arrive as a message " &
             "when the language server answers.]"
    return "\n\n[lsp: not checked — " & e.msg & "]"
  if not resp{"ok"}.getBool(false):
    return "\n\n[lsp: not checked — " & diagWhy(resp) & "]"
  let textN = resp{"text"}
  if textN == nil or textN.kind != JString or textN.getStr().len == 0:
    return ""
  return "\n\n[lsp: " & textN.getStr() & "]"

proc displayPath(args: JsonNode, path: string): string =
  ## Shorten only filenames inside the caller's workspace. Source text and
  ## machine paths remain untouched; external paths remain absolute.
  let workspace = args{"__workspace"}{"root"}.getStr("")
  if workspace.len == 0 or not path.isAbsolute(): return path
  var root = normalizedPath(workspace)
  var target = normalizedPath(path)
  try: root = expandFilename(root)
  except CatchableError: discard
  try: target = expandFilename(target)
  except CatchableError: discard
  if target == root: return "."
  let prefix = if root.endsWith($DirSep): root else: root & DirSep
  if target.startsWith(prefix): return relativePath(target, root)
  path

var gUndoHinted = initTable[string, bool]()

proc undoHint(args: JsonNode): string =
  ## One result-local routing hint per conversation, never a prompt splice.
  let session = args{"__session"}{"session"}.getStr("")
  if session.len == 0 or gUndoHinted.hasKey(session): return ""
  gUndoHinted[session] = true
  "\n[To revert: discover {tools: [\"undo_last_edit\"]}.]"

proc hEdit(c: Component, args: JsonNode): JsonNode =
  if args == nil or args.kind != JObject:
    raise newException(ValueError, "[E_BAD_SHAPE] Edit request must be an object.")
  var path = ""
  for key in ["path", "filePath", "file_path"]:
    let n = args{key}
    if n != nil and n.kind == JString and n.getStr().len > 0:
      path = n.getStr()
      break
  if path.len == 0:
    raise newException(ValueError,
      "[E_BAD_SHAPE] Edit request requires a non-empty \"path\" string.")
  var editsNode = args{"edits"}
  if editsNode != nil and editsNode.kind == JString:
    try: editsNode = parseJson(editsNode.getStr())
    except CatchableError:
      raise newException(ValueError,
        "[E_BAD_SHAPE] \"edits\" was a string but not valid JSON — pass an array of {old_string, new_string} objects.")
  if editsNode != nil and editsNode.kind == JObject:
    editsNode = %*[editsNode]
  if editsNode == nil or editsNode.kind != JArray or editsNode.len == 0:
    raise newException(ValueError,
      "[E_BAD_SHAPE] \"edits\" must be a non-empty array of {old_string, new_string} objects.")
  type PlannedEdit = object
    oldString: string
    newString: string
    replaceAll: bool
  var planned: seq[PlannedEdit] = @[]
  for ed in editsNode:
    if ed == nil or ed.kind != JObject:
      raise newException(ValueError,
        "[E_BAD_SHAPE] each element of \"edits\" must be an object with old_string and new_string.")
    var oldS = ""
    for key in ["old_string", "old_str", "oldText", "old"]:
      let n = ed{key}
      if n != nil and n.kind == JString: oldS = n.getStr(); break
    var newS = ""
    var newFound = false
    for key in ["new_string", "new_str", "newText", "new"]:
      let n = ed{key}
      if n != nil and n.kind == JString:
        newS = n.getStr()
        newFound = true
        break
    if oldS.len == 0:
      raise newException(ValueError,
        "[E_BAD_SHAPE] edits[].old_string must be a non-empty string (creating files is the write tool's job).")
    if not newFound:
      raise newException(ValueError,
        "[E_BAD_SHAPE] edits[].new_string must be a string (use \"\" to delete the matched text).")
    let ra = ed{"replace_all"}
    if ra != nil and ra.kind != JBool:
      raise newException(ValueError,
        "[E_BAD_SHAPE] edits[].replace_all must be a boolean.")
    let replaceAll = if ra != nil and ra.kind == JBool: ra.getBool() else: false
    planned.add(PlannedEdit(oldString: oldS, newString: newS,
                            replaceAll: replaceAll))

  let file = loadText(path, sandboxGate(args))
  let content = file.normalized

  # Staleness gate: this conversation last saw different bytes — external
  # change, or a bash mutation since the read/write. Refuse before matching:
  # old_string may still occur exactly once, but in text the model has
  # never seen.
  let session = args{"__session"}{"session"}.getStr("")
  if session.len > 0:
    let seen = seenOf(c, session, file.absPath)
    if seen.digest.len > 0 and seen.digest !=
        $secureHash(file.bom & restoreEnding(file.normalized, file.ending)):
      raise newException(ValueError,
        "[E_STALE] " & path & " changed since you last read/wrote it (" &
        $seen.bytes & " bytes then, " & $getFileSize(file.absPath) &
        " bytes now) — re-read it and redo the edit against current " &
        "content; your old_string may match text you have never seen.")

  let starts = lineStarts(content)
  let lines = splitLf(content)
  var spans: seq[Span] = @[]
  for p in planned:
    spans.add(resolveSpans(content, path, lines, starts,
                           toLf(p.oldString), toLf(p.newString), p.replaceAll))

  var ordered = spans
  ordered.sort(proc(a, b: Span): int = cmp(a.start, b.start))
  for i in 1 ..< ordered.len:
    if ordered[i - 1].start + ordered[i - 1].length > ordered[i].start:
      raise newException(ValueError,
        "[E_OVERLAP] two edits touch overlapping text in " & path &
        " — merge them into one edit.")

  var applied = content
  var addedTotal = 0
  var removedTotal = 0
  for i in countdown(ordered.len - 1, 0):
    let sp = ordered[i]
    applied = applied[0 ..< sp.start] & sp.replacement &
      applied[sp.start + sp.length .. ^1]
    addedTotal += sp.added
    removedTotal += sp.removed

  if applied == content:
    raise newException(ValueError,
      "[E_NO_CHANGE] The edit produced identical content in " & path &
      " — check old_string against new_string.")

  let entry = UndoEntry(content: content, bom: file.bom, ending: file.ending,
                        resultContent: applied)
  # Writing is a SEPARATE reach from reading: a read-only approval must not
  # become a write through a tool that happens to read first.
  guardWrite(sandboxGate(args), file.absPath, displayPath(args, path))
  let undo = saveUndo(c, session, file.absPath, entry)
  if not undo.persisted:
    raise newException(ValueError,
      "[E_UNDO_UNAVAILABLE] Could not persist undo history; " & path &
      " was NOT modified. Retry, or use bash if the store cannot be recovered.")
  try:
    writeAtomic(file.absPath, file.bom & restoreEnding(applied, file.ending))
  except CatchableError:
    undo.restore()
    raise
  if session.len > 0:
    # the model derives the post-edit content from what it saw plus the
    # edit, so carry the full flag rather than resetting it
    observe(c, session, file.absPath,
            file.bom & restoreEnding(applied, file.ending),
            seenOf(c, session, file.absPath).full, persist = true)
  let d = compactDiff(content, applied)
  let diagNote = lspDiagnosticsSection(c, session, file.absPath, d.firstLine, d.lastLine)
  let noun = if planned.len == 1: "edit" else: "edits"
  let lineSummary = if addedTotal > 0 or removedTotal > 0:
    " Added " & $addedTotal & " line(s), removed " & $removedTotal & " line(s)."
    else: ""
  result = %*{"text": "Successfully applied " & $planned.len & " " & noun &
                       " to " & displayPath(args, path) & "." & lineSummary &
                       "\n\nChange preview (- removed, + added; context included):\n" &
                       d.diff & diagNote & undoHint(args),
              "first_changed_line": d.firstLine,
              "last_changed_line": d.lastLine,
              "added_lines": addedTotal,
              "removed_lines": removedTotal,
              "edits_applied": planned.len}

# ---------------------------------------------------------------------------
# replace_across helpers — sed-style literal replace over a bounded file set.
#
# The gap Pi's bash corpus keeps filling: `sed -i 's/A/B/g' f*.go` plus a
# leftover check. Same sed semantics (literal needle, s///g per file,
# zero-match files pass), our rails on top: an undo pre-image budget, a
# glob-accident ceiling, per-file counts, per-file undo entries, and a
# refusal when NOTHING matched — sed silently
# "succeeds" on a mistyped needle. No dry-run round trip: the counting pass
# runs before any write inside the same call.

const MAX_REPLACE_FILES = 512  # glob-accident circuit breaker, NOT an
                               # ergonomic limit: sed parity means file
                               # count is not the risk (responses carry
                               # counts, not contents). The real bound is
                               # the undo pre-image budget below.
const MAX_UNDO_BYTES = 32 * 1024 * 1024  # per-call undo pre-image budget
const MAX_SELECT_FILES = 64      # select: files a call answers for (find |
                                 # head parity). Files past the cap are
                                 # counted in a notice, never silently lost.
const MAX_SELECT_FILE_SCAN = 512 # select: files ONE glob entry may inspect —
                                 # the replace_across circuit breaker. A
                                 # runaway "**" must not walk a whole tree to
                                 # answer a question about a dozen matches.
const MAX_SELECT_BYTES = 192 * 1024  # select: rendered-region budget per call
                                     # (the 512KB reply cap still applies)

proc isWordRune(r: char): bool =
  ## Word character for the `word` option (\b-style spans).
  r.isAlphaNumeric or r == '_'

proc wordEdge(content: string, start, finish: int): bool =
  ## True when content[start ..< finish] sits on word boundaries.
  (start == 0 or not isWordRune(content[start - 1])) and
    (finish >= content.len or not isWordRune(content[finish]))

type ReplaceRule = object
  oldString: string
  newString: string
  word: bool

proc applyRules(content: string, rules: seq[ReplaceRule]):
    tuple[applied: string, counts: seq[int]] =
  ## Sequential sed-style s///g per rule (later rules see earlier output),
  ## literal needles only; `word` restricts each match to word spans.
  ## Per-rule occurrence counts come back for the response.
  var applied = content
  var counts: seq[int] = @[]
  for rule in rules:
    counts.add(0)
    if rule.oldString.len == 0: continue
    var outp = ""
    var i = 0
    while true:
      let j = applied.find(rule.oldString, i)
      if j < 0:
        outp.add applied[i .. ^1]
        break
      outp.add applied[i ..< j]
      let finish = j + rule.oldString.len
      if rule.word and not wordEdge(applied, j, finish):
        outp.add rule.oldString
      else:
        outp.add rule.newString
        inc counts[^1]
      i = finish
    applied = outp
  result = (applied, counts)

proc globMatch(name, pat: string): bool =
  ## Minimal shell matcher for file names (* and ?).
  var si = 0
  var pi = 0
  var star = -1
  var mark = 0
  while si < name.len:
    if pi < pat.len and (pat[pi] == '?' or pat[pi] == name[si]):
      inc si
      inc pi
    elif pi < pat.len and pat[pi] == '*':
      star = pi
      mark = si
      inc pi
    elif star >= 0:
      pi = star + 1
      inc mark
      si = mark
    else:
      return false
  while pi < pat.len and pat[pi] == '*':
    inc pi
  result = pi == pat.len

proc expandGlob(pattern: string, limit = 0):
    tuple[files: seq[string], capped: bool] =
  ## File selection relative to the component root for standalone calls;
  ## core resolves conversation glob arguments to absolute workspace paths.
  ## "f*.go" selects one directory, "**/name*" recursively, "dir/**" every
  ## file below that directory. Sorted batches. A `limit` > 0 stops the walk
  ## once that many files are collected and reports `capped`, so a caller
  ## with a bounded budget never walks a whole tree first.
  let root = rootDir()
  let pat = pattern.replace("\\\\", "/")
  var files: seq[string] = @[]
  var capped = false
  if "**" in pat:
    let idx = pat.find("**/")
    if idx >= 0:
      let head = pat[0 ..< idx]
      let tail = if idx + 3 <= pat.high: pat[idx + 3 .. ^1] else: "*"
      let base = if head.len > 0: followSymlink(toCwd(head, root)) else: root
      if dirExists(base):
        for p in walkDirRec(base):
          if fileExists(p) and globMatch(p.extractFilename, tail):
            files.add(p)
            if limit > 0 and files.len >= limit:
              capped = true
              break
    else:
      # "dir/**" — a trailing separator, not "/**/". The head IS the
      # directory being asked about, so it must be kept: dropping it made
      # every "tui/**" walk the whole NIF_ROOT instead, and a select then
      # died on the first .git/index it met. A bare "**" still means every
      # file under the root.
      let head = pat[0 ..< pat.high]        # "dir/**" -> "dir/*"
      let cut = head.rfind('/')
      let dirPart = if cut >= 0: head[0 ..< cut] else: ""
      let filePart = if cut >= 0: head[cut + 1 .. ^1] else: head
      let base = if dirPart.len > 0: followSymlink(toCwd(dirPart, root))
                 else: root
      if dirExists(base):
        for p in walkDirRec(base):
          if fileExists(p) and globMatch(p.extractFilename, filePart):
            files.add(p)
            if limit > 0 and files.len >= limit:
              capped = true
              break
  else:
    for p in walkFiles(toCwd(pat, root)):
      if fileExists(p):
        files.add(p)
        if limit > 0 and files.len >= limit:
          capped = true
          break
  files.sort()
  result = (files: files, capped: capped)

proc hReplaceAcross(c: Component, args: JsonNode): JsonNode =
  ## Handler for replace_across — see the section doc above. Two phases:
  ## count and build post-content per file (nothing written), then write
  ## with per-file undo entries. Refusal has zero blast radius.
  if args == nil or args.kind != JObject:
    raise newException(ValueError,
      "[E_BAD_SHAPE] replace_across request must be an object.")
  var raw: seq[string] = @[]
  let pathsN = args{"paths"}
  if pathsN != nil:
    if pathsN.kind != JArray:
      raise newException(ValueError,
        "[E_BAD_SHAPE] replace_across \"paths\" must be an array of file paths.")
    for p in pathsN:
      if p.kind != JString or p.getStr().len == 0:
        raise newException(ValueError,
          "[E_BAD_SHAPE] replace_across \"paths\" entries must be non-empty strings.")
      raw.add(p.getStr())
  let globN = args{"glob"}
  if globN != nil:
    if globN.kind != JString or globN.getStr().len == 0:
      raise newException(ValueError,
        "[E_BAD_SHAPE] replace_across \"glob\" must be a non-empty pattern (f*.go, **/*.go).")
    raw.add(expandGlob(globN.getStr()).files)
  if raw.len == 0:
    if globN != nil:
      raise newException(ValueError,
        "[E_NO_MATCH] replace_across glob " & globN.getStr() &
        " matched no files — nothing was modified. Check the pattern and directory.")
    raise newException(ValueError,
      "[E_BAD_SHAPE] replace_across needs \"paths\" (explicit files) or " &
      "\"glob\" (e.g. \"f*.go\", \"**/*.go\").")
  var files: seq[string] = @[]
  # A glob may select paths outside the conversation's roots (core resolves the
  # pattern, but a recursive walk can leave the tree through a symlink). Refuse
  # the WHOLE call before phase 1 rather than silently skipping: replace_across
  # is atomic by construction, and a partial write is the blast radius it exists
  # to avoid.
  let gate = sandboxGate(args)
  for f in raw:
    let abs = followSymlink(toCwd(f, rootDir()))
    guardWrite(gate, abs, displayPath(args, f))
    if abs notin files:
      files.add(abs)
  if files.len > MAX_REPLACE_FILES:
    raise newException(ValueError,
      "[E_BAD_SHAPE] replace_across covers at most " & $MAX_REPLACE_FILES &
      " files per call (got " & $files.len &
      ") — narrow the glob or split into batches.")
  let rulesNode = args{"replace"}
  if rulesNode == nil or rulesNode.kind != JArray or rulesNode.len == 0:
    raise newException(ValueError,
      "[E_BAD_SHAPE] replace_across requires \"replace\": " &
      "[{\"old\": ..., \"new\": ...}] (non-empty).")
  var rules: seq[ReplaceRule] = @[]
  for r in rulesNode:
    if r == nil or r.kind != JObject:
      raise newException(ValueError,
        "[E_BAD_SHAPE] each \"replace\" entry must be an object with \"old\" and \"new\".")
    let oldN = r{"old"}
    let newN = r{"new"}
    if oldN == nil or oldN.kind != JString or oldN.getStr().len == 0:
      raise newException(ValueError,
        "[E_BAD_SHAPE] replace[].old must be a non-empty literal string.")
    if newN == nil or newN.kind != JString:
      raise newException(ValueError,
        "[E_BAD_SHAPE] replace[].new must be a string (\"\" deletes every occurrence).")
    let w = r{"word"}
    if w != nil and w.kind != JBool:
      raise newException(ValueError,
        "[E_BAD_SHAPE] replace[].word must be a boolean.")
    rules.add(ReplaceRule(oldString: toLf(oldN.getStr()),
                          newString: toLf(newN.getStr()),
                          word: if w != nil: w.getBool() else: false))
  var minMatches = 1
  let minN = args{"min_matches"}
  if minN != nil:
    if minN.kind != JInt:
      raise newException(ValueError,
        "[E_BAD_SHAPE] replace_across \"min_matches\" must be an integer.")
    minMatches = min(max(minN.getInt(1), 0), 10_000)

  # Phase 1 — count and build post-content per file; nothing is written yet.
  type Planned = tuple[path, pre, post, bom, ending: string,
                       counts: seq[int]]
  var planned: seq[Planned] = @[]
  var total = 0
  var missing: seq[string] = @[]
  var undoBytes = 0
  for abs in files:
    if not fileExists(abs):
      missing.add(abs)
      continue
    let file = loadText(abs, gate)
    let pre = file.normalized
    let (post, counts) = applyRules(pre, rules)
    for n in counts: total += n
    if post != pre:
      planned.add((abs, pre, post, file.bom, file.ending, counts))
      undoBytes += pre.len
  if undoBytes > MAX_UNDO_BYTES:
    raise newException(ValueError,
      "[E_TOO_LARGE] this call would persist " & $undoBytes &
      " bytes of undo pre-images (budget " & $MAX_UNDO_BYTES &
      ") across " & $planned.len & " changed file(s) — nothing was " &
      "modified. Split the batch (the rules apply identically per file).")

  # Phase 2 — refuse first, write second: a failed run mutates nothing.
  if total < minMatches:
    raise newException(ValueError,
      "[E_NO_MATCH] replace_across matched " & $total & " occurrence(s) " &
      "across " & $files.len & " file(s) (min_matches " & $minMatches &
      ") — nothing was modified. Check the literal \"old\" strings: " &
      "matching is exact (zero-match files pass like sed, but a zero-total " &
      "is refused so a mistyped needle cannot succeed).")
  # Pre-reserve every undo entry BEFORE the first write: a refusal at file
  # 40 must not leave files 1..39 changed.
  let session = args{"__session"}{"session"}.getStr("")
  var savedPaths: seq[string] = @[]
  for p in planned:
    let undo = saveUndo(c, session, p.path,
                        UndoEntry(content: p.pre, bom: p.bom,
                                  ending: p.ending, resultContent: p.post))
    if not undo.persisted:
      for sp in savedPaths:
        clearUndo(c, session, sp)
      raise newException(ValueError,
        "[E_UNDO_UNAVAILABLE] Could not persist undo history; nothing was " &
        "modified. Retry after the store recovers.")
    savedPaths.add(p.path)
  var changed: seq[string] = @[]
  var perFile = newJArray()
  var firstDiff = ""
  var diagNote = ""
  for p in planned:
    try:
      writeAtomic(p.path, p.bom & restoreEnding(p.post, p.ending))
    except CatchableError:
      # this file is unmodified; clear its reservation and surface. Earlier
      # files in this call keep their changes and their own undo entries.
      clearUndo(c, session, p.path)
      raise
    if session.len > 0:
      observe(c, session, p.path,
              p.bom & restoreEnding(p.post, p.ending), full = false,
              persist = true)
    changed.add(p.path)
    let d = compactDiff(p.pre, p.post)
    if firstDiff.len == 0:
      firstDiff = d.diff
      diagNote = lspDiagnosticsSection(c, session, p.path,
                                      d.firstLine, d.lastLine)
    perFile.add(%*{"path": p.path, "replaced": p.counts})
  var noMatch: seq[string] = @[]
  for abs in files:
    if abs notin changed and abs notin missing:
      noMatch.add(abs)
  var summary = "replaced " & $total & " occurrence(s) in " & $changed.len &
    " of " & $files.len & " file(s)."
  const maxListedFiles = 24
  for i, p in planned:
    if i >= maxListedFiles:
      summary.add("\n... " & $(planned.len - i) & " more changed files (counts in files).")
      break
    var n = 0
    for k in p.counts: n += k
    summary.add("\n" & displayPath(args, p.path) & " (" & $n & ")")
  for (label, paths) in [("no match", noMatch), ("missing", missing)]:
    if paths.len == 0: continue
    var shown: seq[string]
    for i in 0 ..< min(paths.len, maxListedFiles):
      shown.add(displayPath(args, paths[i]))
    summary.add("\n" & label & ": " & shown.join(", "))
    if paths.len > maxListedFiles:
      summary.add(" ... " & $(paths.len - maxListedFiles) & " more")
  summary.add(undoHint(args))
  if firstDiff.len > 0:
    summary.add("\n\nChange preview (first changed file; - removed, + added):\n" &
      firstDiff[0 .. min(firstDiff.high, 1200)] & diagNote)
  result = %*{"text": summary,
              "files": perFile,
              "files_changed": changed.len,
              "files_unchanged": noMatch.len + missing.len,
              "unmatched": noMatch, "missing": missing,
              "total_replaced": total}

# ---------------------------------------------------------------------------
# undo handler

proc hUndoLastEdit(c: Component, args: JsonNode): JsonNode =
  if args == nil or args.kind != JObject:
    raise newException(ValueError, "[E_BAD_SHAPE] Undo request must be an object.")
  let pathNode = args{"path"}
  if pathNode == nil or pathNode.kind != JString or pathNode.getStr().len == 0:
    raise newException(ValueError,
      "[E_BAD_SHAPE] Undo request requires a non-empty \"path\" string.")
  let path = pathNode.getStr()
  let target = followSymlink(toCwd(path, rootDir()))
  let session = args{"__session"}{"session"}.getStr("")
  guardRead(sandboxGate(args), target, displayPath(args, path))
  guardWrite(sandboxGate(args), target, displayPath(args, path))
  let (found, entry) = undoEntry(c, session, target)
  if not found:
    raise newException(ValueError,
      "No undo history for " & path & " — there is no previous edit to revert.")
  if not fileExists(target):
    clearUndo(c, session, target)
    raise newException(ValueError,
      "[E_UNDO_STALE] Cannot undo " & path & ": the file no longer exists.")
  let currentRaw = readFile(target)
  let expected = entry.bom & restoreEnding(entry.resultContent, entry.ending)
  if currentRaw != expected:
    clearUndo(c, session, target)
    raise newException(ValueError,
      "[E_UNDO_STALE] Cannot undo " & path &
      ": the file was modified after the edit, so undoing would overwrite those changes.")
  writeAtomic(target, entry.bom & restoreEnding(entry.content, entry.ending))
  clearUndo(c, session, target)
  # the model saw the revert diff, not the restored bytes: mark unseen so
  # the documented "re-read it before further edits" actually dumps
  observe(c, session, target, readFile(target), false, persist = true)
  let d = compactDiff(entry.resultContent, entry.content)
  result = %*{"text": "Undid the last edit on " & displayPath(args, path) &
              ". File reverted to its previous state; re-read it before further edits.",
              "first_changed_line": d.firstLine,
              "last_changed_line": d.lastLine}

# ---------------------------------------------------------------------------
# read handler

proc readPathArg(args: JsonNode, label: string): string =
  for key in ["path", "filePath", "file_path"]:
    let n = args{key}
    if n != nil and n.kind == JString and n.getStr().len > 0:
      return n.getStr()
  raise newException(ValueError,
    "[E_BAD_SHAPE] " & label & " requires a non-empty \"path\" string.")

type ImageInfo = object
  ok: bool
  mime: string
  width: int
  height: int

proc sniffImageInfo(raw: string): ImageInfo =
  ## Recognize an image by its MAGIC BYTES, and read its pixel dimensions.
  ## Deliberately extension-independent: a screenshot named `shot` or a
  ## committed fixture named `.gitkeep` is still an image, and a `.png` that
  ## is really text is still text — the bytes decide, exactly as the
  ## attachment contract does for a dropped image (core/attachments.nim owns
  ## the provider-side allowlist this mirrors). Nothing is decoded or
  ## re-encoded here: this component ships no image codec, so it reports what
  ## it can prove and leaves a capture that is too large to the caller.
  ## Dimensions are best-effort (0 when the header does not parse) and only
  ## feed the caption — a wrong guess costs a wrong number in a label, never
  ## a wrong payload.
  if raw.len < 16: return
  template b(i: int): int = ord(raw[i])
  template u16(i: int): int = b(i) or (b(i + 1) shl 8)
  template u32(i: int): int =
    b(i) or (b(i + 1) shl 8) or (b(i + 2) shl 16) or (b(i + 3) shl 24)
  template be32(i: int): int =
    (b(i) shl 24) or (b(i + 1) shl 16) or (b(i + 2) shl 8) or b(i + 3)
  if b(0) == 0x89 and b(1) == 0x50 and b(2) == 0x4E and b(3) == 0x47:
    # PNG: IHDR is the first chunk — width then height, big-endian.
    if raw.len >= 24: return ImageInfo(ok: true, mime: "image/png",
      width: be32(16), height: be32(20))
    return ImageInfo(ok: true, mime: "image/png")
  if b(0) == 0xFF and b(1) == 0xD8 and b(2) == 0xFF:
    # JPEG: walk the marker segments to the frame header (SOFn).
    var i = 2
    while i + 9 < raw.len:
      if b(i) != 0xFF: inc i; continue
      let marker = int(b(i + 1))
      if marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7):
        i += 2
        continue
      if marker == 0xD9 or marker == 0xDA: break   # end / start of scan
      let size = (int(b(i + 2)) shl 8) or int(b(i + 3))
      if size < 2: break
      if marker >= 0xC0 and marker <= 0xCF and
          marker != 0xC4 and marker != 0xC8 and marker != 0xCC:
        return ImageInfo(ok: true, mime: "image/jpeg",
          height: (int(b(i + 5)) shl 8) or int(b(i + 6)),
          width: (int(b(i + 7)) shl 8) or int(b(i + 8)))
      i += 2 + size
    return ImageInfo(ok: true, mime: "image/jpeg")
  if b(0) == 0x47 and b(1) == 0x49 and b(2) == 0x46:
    # GIF: the logical screen descriptor is little-endian, right after the
    # signature. Deliberately NOT refused when the version byte is odd — the
    # magic is enough to send it, and a provider is the authority on the rest.
    return ImageInfo(ok: true, mime: "image/gif",
      width: u16(6), height: u16(8))
  if b(0) == 0x52 and b(1) == 0x49 and b(2) == 0x46 and b(3) == 0x46 and
      raw.len >= 30 and b(8) == 0x57 and b(9) == 0x45 and b(10) == 0x42 and
      b(11) == 0x50:
    # WebP: three container layouts. VP8X carries the canvas size minus one;
    # VP8L packs both dimensions into one little-endian word; plain VP8
    # stores the frame size in its own header.
    if b(12) == 0x56 and b(13) == 0x50 and b(14) == 0x38 and b(15) == 0x58:
      return ImageInfo(ok: true, mime: "image/webp",
        width: 1 + (int(b(24)) or (int(b(25)) shl 8) or
                    (int(b(26)) shl 16)),
        height: 1 + (int(b(27)) or (int(b(28)) shl 8) or
                     (int(b(29)) shl 16)))
    if b(12) == 0x56 and b(13) == 0x50 and b(14) == 0x38 and b(15) == 0x4C:
      let bits = u32(21)
      return ImageInfo(ok: true, mime: "image/webp",
        width: 1 + (bits and 0x3FFF),
        height: 1 + ((bits shr 14) and 0x3FFF))
    return ImageInfo(ok: true, mime: "image/webp",
      width: u16(26) and 0x3FFF, height: u16(28) and 0x3FFF)
  if b(0) == 0x42 and b(1) == 0x4D:
    return ImageInfo(ok: true, mime: "image/bmp",
      width: u32(18), height: u32(22))
  ImageInfo()

proc formatSize(bytes: int): string =
  ## The caption's size field. Bytes below a kilobyte are reported in bytes:
  ## `${bytes div 1024}KB` said "0KB" for a small icon, which reads as a broken
  ## measurement in the one line the model gets about the image.
  if bytes >= 1024 * 1024: $round(bytes / (1024 * 1024), 1) & "MB"
  elif bytes >= 1024: $(bytes div 1024) & "KB"
  else: $bytes & "B"

proc imageCaption(shownPath: string, info: ImageInfo, bytes: int): string =
  ## The `text` field an image read returns. It is the whole LLM-facing
  ## channel besides the pixels (WIRE.md "Tool results"), so it carries what
  ## the model cannot see for itself: which file, what format, how big, and
  ## its dimensions — the facts a later request cannot recover once the image
  ## is elided from the projection and only this marker remains.
  result = "[image: " & shownPath & " " & info.mime & ", " &
    formatSize(bytes)
  if info.width > 0 and info.height > 0:
    result.add(", " & $info.width & "x" & $info.height)
  result.add("]")

proc hReadImage(c: Component, args: JsonNode, target, shownPath, raw: string): JsonNode =
  ## The `read` an image path gets instead of a binary refusal. Returns the
  ## pixels on the result's `images` channel plus a caption on `text`;
  ## core validates, stores and materializes them through the same path a
  ## dropped image takes, so nothing here can reach the provider unbounded.
  let info = sniffImageInfo(raw)
  if not info.ok: return nil
  var caption = imageCaption(shownPath, info, raw.len)
  let session = args{"__session"}{"session"}.getStr("")
  if raw.len > READ_IMAGE_MAX_BYTES:
    # Too large to send. Say so and name the lever instead of shipping a
    # payload the provider would reject for the whole conversation — and
    # never downscale silently: a resized image the model did not ask for is
    # a wrong answer to "what does this look like".
    caption.add("\n[not attached: " & formatSize(raw.len) &
      " is over the " & formatSize(READ_IMAGE_MAX_BYTES) &
      " read-image limit — resize it first (e.g. bash: magick/convert " &
      "-resize 1568x1568 in.png out.png) and read the result]")
    return %*{"text": caption, "image": info.mime, "attached": false}
  if session.len > 0:
    # The same seen-state a text read records, under the same correction gate
    # (an unchanged re-read writes nothing; only a correction does). An image
    # read delivers every byte, so it marks the file fully seen — `edit` on it
    # is still refused as binary, and undo stays keyed to the text tools.
    observe(c, session, target, raw, full = true,
            persist = seenOf(c, session, target).digest != $secureHash(raw))
  result = %*{"text": caption, "image": info.mime, "attached": true,
              "bytes": raw.len,
              "images": %*[{"type": "image", "name": shownPath,
                             "mimeType": info.mime,
                             "data": encode(raw),
                             "width": info.width,
                             "height": info.height}]}
  if info.width > 0: result["width"] = %info.width
  if info.height > 0: result["height"] = %info.height

proc hRead(c: Component, args: JsonNode): JsonNode =
  if args == nil or args.kind != JObject:
    raise newException(ValueError, "[E_BAD_SHAPE] Read request must be an object.")
  let path = readPathArg(args, "Read request")
  let offN = args{"offset"}
  let limN = args{"limit"}
  if offN != nil and offN.kind != JNull and
      (offN.kind != JInt or offN.getInt() < 1):
    raise newException(ValueError,
      "[E_BAD_SHAPE] \"offset\" must be a positive integer (1-indexed line).")
  if limN != nil and limN.kind != JNull and
      (limN.kind != JInt or limN.getInt() < 1):
    raise newException(ValueError,
      "[E_BAD_SHAPE] \"limit\" must be a positive integer.")
  let offset = if offN != nil and offN.kind == JInt: offN.getInt() else: 1
  let limit = if limN != nil and limN.kind == JInt: limN.getInt() else: MAX_READ_LINES
  let session = args{"__session"}{"session"}.getStr("")
  let force = args{"force"}.getBool(false)

  let target = followSymlink(toCwd(path, rootDir()))
  let shownPath = displayPath(args, path)
  let capture = args{"__capture"}.getBool(false)
  if dirExists(target):
    raise newException(ValueError,
      "[E_NOT_TEXT] " & shownPath & " is a directory — use read {reads: " &
      "[{glob: \"*\"}]} to list files, or discover {tools: [\"files\"]}.")
  if not fileExists(target):
    raise newException(ValueError,
      "[E_NOT_FOUND] File not found: " & path)
  if getFileSize(target) > MAX_BYTES:
    raise newException(ValueError,
      "[E_FILE_TOO_LARGE] " & path & " exceeds the 100MB read limit; use bash")
  # Read-scope policy, enforced at the ONE place this component reads a file for
  # display: every spelling that reaches it (path, reads[].path, windows[],
  # glob-selected items) is covered here, so a new shape cannot bypass the
  # check by accident. The refusal names the policy so the model reports a
  # policy decision instead of retrying variations.
  if isMasked(target):
    raise newException(ValueError, "[E_MASKED] " & maskRefusal(shownPath))
  # The conversation's filesystem reach, checked where the bytes are actually
  # read. Every spelling that reaches this point (path, reads[].path,
  # windows[], glob-selected items) is covered here by construction, so a new
  # argument shape cannot bypass the check — the same reason the mask check
  # above lives here rather than in the argument parsers.
  guardRead(sandboxGate(args), target, shownPath)
  let raw = readFile(target)
  let lazy = lazyInstructionText(session, target, sandboxGate(args))
  if raw.len == 0:
    let notice = "[] " & shownPath & " is empty (0 lines). Use write to create content."
    if capture: return %*{"text": notice, "__captureText": ""}
    return %notice
  let sampleLen = min(SNIFF_BYTES, raw.len)
  let sample = raw[0 ..< sampleLen]
  # An image is the one binary `read` can answer instead of refusing: it is
  # what visual debugging turns on (a screenshot, a rendered chart, a UI
  # fixture), and the alternative for the model is a dead end plus a bash
  # detour that still cannot show it anything. Sniffed AFTER the masked and
  # oversize gates above and BEFORE the binary refusal below, so every one of
  # those still applies; the text-encoding refusals stay after it, because a
  # UTF-16 TEXT file must keep its existing "convert it with bash" answer.
  if not capture:
    let imageResult = hReadImage(c, args, target, shownPath, raw)
    if imageResult != nil: return imageResult
  if '\0' in sample:
    raise newException(ValueError,
      "[E_NOT_TEXT] " & path & " looks binary (NUL bytes) — inspect with bash")
  let bomEnc = utfBom(sample)
  if bomEnc.len > 0:
    raise newException(ValueError,
      "[E_NOT_TEXT] " & path & " is " & bomEnc & " encoded — convert it with bash first")
  let (_, body) = stripBom(raw)
  let lines = splitLf(toLf(body))
  let total = lines.len
  # whole-read outline: a blind full read of a large file is the most
  # expensive call the model makes without knowing it — swap it for the lsp
  # outline when one is available (every failure silently falls back to the
  # content below). Deliberate windowing (explicit offset/limit), the
  # "dump it anyway" offset=1 and force re-dumps all bypass it.
  let outlineMin = outlineMinLines()
  if outlineMin > 0 and offN == nil and limN == nil and not force and
      not capture and total > outlineMin:
    let ol = outlineSection(c, target, shownPath, total)
    if ol.len > 0:
      if session.len > 0:
        # the model saw no bytes: keep any prior full-view state, and
        # persist only a correction (same rules as the windowed path)
        let dig = $secureHash(raw)
        let prev = seenOf(c, session, target)
        observe(c, session, target, raw, prev.full, persist = prev.digest != dig)
      return %ol
  # full view = one-shot whole-file delivery (explicit offset=1 is the
  # caller saying "dump it anyway" — the pre-force escape hatch)
  var fullDelivered = offN == nil and total <= limit and raw.len <= MAX_READ_BYTES
  if session.len > 0 and not force and not capture and fullDelivered and raw.len >= MIN_STUB_BYTES:
    let dig = $secureHash(raw)
    let seen = seenOf(c, session, target)
    if seen.digest == dig and seen.full:
      let unchanged = unchangedText(shownPath, raw)
      return %(if lazy.len > 0: lazy & "\n\n" & unchanged else: unchanged)
  if offset > total:
    let notice = "Offset " & $offset & " is beyond end of file (" & $total &
      " lines). Use offset=1 to read from the start."
    if capture: return %*{"text": notice, "__captureText": nil,
                          "__captureError": "Offset is beyond end of file."}
    return %notice
  let endIdx = min(offset - 1 + limit, total)
  var selected = lines[offset - 1 ..< endIdx]
  var omitted = false
  for i, line in selected:
    if line.len > MAX_READ_LINE_BYTES:
      selected[i] = "[line " & $(offset + i) & " exceeds " &
        $MAX_READ_LINE_BYTES & " bytes; content not shown. Use bash: sed -n '" &
        $(offset + i) & "p' <path> | head -c " & $MAX_READ_LINE_BYTES & "]"
      fullDelivered = false
      omitted = true
  var text = selected.join("\n")
  if toLf(body).endsWith("\n") and selected.len > 0: text.add("\n")
  var shownCount = selected.len
  if text.len > MAX_READ_BYTES:
    var cut = MAX_READ_BYTES
    while cut > 0 and (uint8(text[cut - 1]) and 0xC0) == 0x80: dec cut
    text = text[0 ..< cut]
    shownCount = text.split('\n').len
    text.add("\n... [truncated at " & $MAX_READ_BYTES &
      " bytes — page with offset/limit]")
    fullDelivered = false
    omitted = true
  let lastLine = offset + shownCount - 1
  if not text.endsWith("\n"): text.add("\n")
  if lastLine < total:
    text.add("\n[Showing lines " & $offset & "-" & $lastLine & " of " &
      $total & ". Use offset=" & $(lastLine + 1) & " to continue.]")
  elif offset > 1:
    text.add("\n[Showing lines " & $offset & "-" & $lastLine & " of " &
      $total & ".]")
  if session.len > 0:
    # track what this conversation last saw: a full view delivers every
    # byte; a window only carries an already-full view of identical bytes
    let dig = $secureHash(raw)
    let prev = seenOf(c, session, target)
    let same = prev.digest == dig
    observe(c, session, target, raw, fullDelivered or (same and prev.full),
            persist = not same)
  if lazy.len > 0:
    text = lazy & "\n\n" & text
  if capture:
    var source = ""
    if not omitted:
      source = lines[offset - 1 ..< endIdx].join("\n")
      if endIdx < total or toLf(body).endsWith("\n"): source.add("\n")
    result = %*{"text": text, "__captureText": (if omitted: newJNull() else: %source)}
    if omitted:
      result["__captureError"] = %"Read omitted bytes; use a narrower offset/limit window."
  else:
    result = %text

type ReadRequest = tuple[path: string, offset: int, limit: int,
                         hasRange: bool, err: string]

proc readRequestItem(item: JsonNode, label: string): ReadRequest =
  ## One array item ({path, offset?, limit?}) — or a plain string, read as
  ## {path: <item>} — normalized into a request or a per-item error.
  if item == nil or item.kind == JNull or item.kind == JInt or
      item.kind == JFloat or item.kind == JBool:
    return (path: "", offset: 1, limit: MAX_READ_LINES, hasRange: false,
            err: label & " items must be objects with a \"path\" " &
                 "or plain strings")
  if item.kind == JString:
    if item.getStr("").len == 0:
      return (path: "", offset: 1, limit: MAX_READ_LINES, hasRange: false,
              err: label & "[] path strings must be non-empty")
    return (path: item.getStr(""), offset: 1, limit: MAX_READ_LINES,
            hasRange: false, err: "")
  let pathNode = item{"path"}
  if pathNode == nil or pathNode.kind != JString or pathNode.getStr("").len == 0:
    return (path: "", offset: 1, limit: MAX_READ_LINES, hasRange: false,
            err: label & "[].path must be a non-empty string")
  let offN = item{"offset"}
  let limN = item{"limit"}
  if offN != nil and offN.kind != JNull and
      (offN.kind != JInt or offN.getInt() < 1):
    return (path: pathNode.getStr(""), offset: 1, limit: MAX_READ_LINES,
            hasRange: false, err: label & "[].offset must be a positive integer")
  if limN != nil and limN.kind != JNull and
      (limN.kind != JInt or limN.getInt() < 1):
    return (path: pathNode.getStr(""), offset: 1, limit: MAX_READ_LINES,
            hasRange: false, err: label & "[].limit must be a positive integer")
  let offset = if offN != nil and offN.kind == JInt: offN.getInt() else: 1
  let limit = if limN != nil and limN.kind == JInt: limN.getInt()
              else: MAX_READ_LINES
  (path: pathNode.getStr(""), offset: offset, limit: limit,
   hasRange: (offN != nil and offN.kind != JNull) or
             (limN != nil and limN.kind != JNull), err: "")

proc normalizeReadRequests(args: JsonNode): seq[ReadRequest] =
  ## Union semantics: every read-shaped key is honored, none conflicts.
  ## The sugar "path" (top-level offset/limit scope it) is the first item,
  ## then the canonical "reads" array, then the legacy "windows" (object
  ## items) and "paths" (string items) aliases. Identical (path, offset,
  ## limit) triples dedupe; malformed items become per-item errors instead
  ## of call failures. Only an empty request or the item cap raises.
  result = newSeq[ReadRequest]()
  var pathNode: JsonNode = nil
  for key in ["path", "filePath", "file_path"]:
    let n = args{key}
    if n != nil and n.kind != JNull:
      pathNode = n
      break
  let offN = args{"offset"}
  let limN = args{"limit"}
  let hasRange = (offN != nil and offN.kind != JNull) or
                 (limN != nil and limN.kind != JNull)
  let badRange = (offN != nil and offN.kind != JNull and
                  (offN.kind != JInt or offN.getInt() < 1)) or
                 (limN != nil and limN.kind != JNull and
                  (limN.kind != JInt or limN.getInt() < 1))
  if pathNode != nil:
    if pathNode.kind != JString or pathNode.getStr("").len == 0:
      result.add((path: "", offset: 1, limit: MAX_READ_LINES, hasRange: false,
                  err: "\"path\" must be a non-empty string"))
    elif badRange:
      result.add((path: pathNode.getStr(""), offset: 1, limit: MAX_READ_LINES,
                  hasRange: false,
                  err: "the sugar \"path\" takes a positive integer " &
                       "\"offset\"/\"limit\""))
    else:
      let offset = if offN != nil and offN.kind == JInt: offN.getInt() else: 1
      let limit = if limN != nil and limN.kind == JInt: limN.getInt()
                  else: MAX_READ_LINES
      result.add((path: pathNode.getStr(""), offset: offset, limit: limit,
                  hasRange: hasRange, err: ""))
  for field in ["reads", "windows", "paths"]:
    let node = args{field}
    if node == nil or node.kind == JNull: continue
    if node.kind == JArray:
      for item in node:
        let req = readRequestItem(item, field)
        var already = false
        if req.err.len == 0:
          for prev in result:
            if prev.err.len == 0 and prev.path == req.path and
                prev.offset == req.offset and prev.limit == req.limit:
              already = true
              break
        if not already: result.add(req)
    elif node.kind == JString:
      let req = readRequestItem(node, field)
      if req.err.len == 0: result.add(req)
    else:
      result.add((path: "", offset: 1, limit: MAX_READ_LINES, hasRange: false,
                  err: "\"" & field & "\" must be an array of " &
                       "{path, offset?, limit?} objects"))

proc hReadBatch(c: Component, args: JsonNode, requests: seq[ReadRequest],
                force: bool): JsonNode =
  ## Several files/ranges in one call. Per-item errors never hide the
  ## others and the aggregate stays below the bus-friendly 512KB bound.
  var blocks: seq[string]
  var items = newJArray()
  var used = 0
  var batchImages = newJArray()
  var batchDropped: seq[string]
  for req in requests:
    if req.err.len > 0:
      let name = if req.path.len > 0: req.path else: "<invalid item>"
      blocks.add("### " & name & "\n[E_BAD_SHAPE] " & req.err)
      items.add(%*{"path": req.path, "error": req.err})
      continue
    let shown = displayPath(args, req.path)
    let heading = if req.hasRange:
                    shown & ":" & $req.offset & "+" & $req.limit
                  else: shown
    try:
      var itemArgs = %*{"path": req.path, "force": force,
                        "__session": args{"__session"},
                        "__workspace": args{"__workspace"},
                        "__sandbox": args{"__sandbox"},
                        "__capture": args{"__capture"}.getBool(false)}
      if req.hasRange:
        itemArgs["offset"] = %req.offset
        itemArgs["limit"] = %req.limit
      let content = hRead(c, itemArgs)
      let text = if content.kind == JString: content.getStr()
                 else: content{"text"}.getStr()
      # `__captureText` is absent from every non-capture reply — including an
      # image result, which has no text source at all — and a nil VALUE inside
      # the reply object crashes the encode (std/json's toUgly dereferences
      # it). Normalize to an explicit null: the machine field is then "no
      # capturable text", which is exactly true.
      let source = if content.kind == JString: content
                   elif content{"__captureText"} != nil: content{"__captureText"}
                   else: newJNull()
      # An image item contributes pixels, not text: dropping them here would
      # answer a batch `read` of [{png}, {txt}] with the image's caption
      # alone — a silent loss the caller cannot detect from the reply.
      for img in content{"images"}.listOf:
        if batchImages.len < READ_IMAGE_MAX_PER_CALL:
          batchImages.add(img)
        else:
          batchDropped.add(req.path)
      if used + text.len > 512_000:
        blocks.add("### " & heading &
          "\n[read limit: aggregate output exceeds 512000 bytes; read remaining items separately]")
        items.add(%*{"path": req.path, "offset": req.offset, "limit": req.limit,
                     "error": "aggregate read output exceeds 512000 bytes; read remaining items separately"})
        break
      used += text.len
      blocks.add("### " & heading & "\n" & text)
      items.add(%*{"path": req.path, "offset": req.offset, "limit": req.limit,
                   "content": source})
    except CatchableError as e:
      blocks.add("### " & heading & "\n" & e.msg)
      items.add(%*{"path": req.path, "offset": req.offset, "limit": req.limit,
                   "error": e.msg})
  var text = blocks.join("\n")
  result = %*{"text": text, "items": items, "count": items.len}
  if batchImages.len > 0:
    result["images"] = batchImages
    result["imageCount"] = %batchImages.len
  if batchDropped.len > 0:
    # Say it in the text the model reads, not only in a machine field: the
    # images are capped per RESULT (core's own bound), so a 12-file batch of
    # screenshots legitimately exceeds it and the caller must know which
    # files did not come through.
    result["text"] = %(text & "\n[only " & $batchImages.len &
      " image(s) are attached per result; not attached: " &
      batchDropped.join(", ") & " — read them in separate calls]")
    result["imagesDropped"] = %batchDropped
  if args{"__capture"}.getBool(false):
    result["__captureText"] = newJNull()
    result["__captureError"] = %"A batch contains separate files/ranges; capture items.0.content (or another item) explicitly."

type SelectItem = object
  path: string          # empty when glob-based
  glob: string
  pattern: string       # empty = inventory mode (list matched paths)
  word: bool
  context: int          # lines around each hit (default 2)
  maxHits: int          # per item (default 8)

proc readSelectItems(args: JsonNode): seq[SelectItem] =
  ## Collect select-shaped items: reads[] entries (and the sugar keys) that
  ## carry "glob" or "pattern". The mix rule lives in hReadSelect.
  proc toItem(n: JsonNode): SelectItem =
    result = SelectItem(path: "", glob: "", pattern: "", word: false,
                        context: 2, maxHits: 8)
    let p = n{"path"}
    if p != nil and p.kind == JString: result.path = p.getStr()
    let g = n{"glob"}
    if g != nil and g.kind == JString: result.glob = g.getStr()
    let pat = n{"pattern"}
    if pat != nil and pat.kind == JString: result.pattern = pat.getStr()
    let w = n{"word"}
    if w != nil and w.kind == JBool: result.word = w.getBool()
    let ctx = n{"context"}
    if ctx != nil and ctx.kind == JInt:
      result.context = min(max(ctx.getInt(2), 0), 20)
    let mx = n{"max"}
    if mx != nil and mx.kind == JInt:
      result.maxHits = min(max(mx.getInt(8), 1), 64)
  let reads = args{"reads"}
  if reads != nil and reads.kind == JArray:
    for n in reads:
      if n != nil and n.kind == JObject and
          (n.hasKey("glob") or n.hasKey("pattern")):
        result.add(toItem(n))
  if args.hasKey("glob") or args.hasKey("pattern"):
    var sugar = newJObject()
    for k in ["path", "glob", "pattern", "word", "context", "max"]:
      if args.hasKey(k): sugar[k] = args{k}
    result.add(toItem(sugar))

proc hasSelectItem(args: JsonNode): bool =
  readSelectItems(args).len > 0

proc regexishPattern(p: string): bool =
  ## A pattern that looks like a regular expression rather than the literal
  ## substring select actually matches. Only used to explain a zero-hit
  ## answer, never to change matching.
  if p.len == 0: return false
  if p[0] in {'^', '.'} or p[^1] == '$': return true
  if "\\b" in p or "\\s" in p or "\\d" in p or "\\w" in p: return true
  p.contains({'|', '(', ')', '[', ']', '*', '+'})

proc hReadSelect(c: Component, args: JsonNode): JsonNode =
  ## Select mode: locate + fetch in one call — the grep-then-cat move Pi
  ## does in bash. Line-based literal matching (grep semantics: a hit is a
  ## line); regions copy verbatim into edit's old_string, so no line numbers,
  ## same as the content path. No pattern = inventory (the find/ls move).
  let items = readSelectItems(args)
  if items.len == 0:
    raise newException(ValueError,
      "[E_BAD_SHAPE] read select items need \"glob\" or \"pattern\".")
  let reads = args{"reads"}
  if reads != nil and reads.kind == JArray:
    var offenders: seq[string] = @[]
    var copyable = newJArray()
    var idx = -1
    for n in reads:
      inc idx            # JsonNode has no array pairs(); count items by hand
      if n == nil or n.kind != JObject: continue
      if not n.hasKey("glob") and not n.hasKey("pattern"):
        offenders.add("reads[" & $idx & "]")
        copyable.add(n)
    if offenders.len > 0:
      raise newException(ValueError,
        "[E_BAD_SHAPE] a select call cannot mix {path, offset, limit} " &
        "content reads with select items: " & offenders.join(", ") &
        " carry no \"glob\"/\"pattern\", so nothing was read. Retry " &
        "with {\"reads\": " & $copyable &
        "} as one call and the select items as another.")
  var blocks: seq[string] = @[]
  var jsItems = newJArray()
  var filesBudget = MAX_SELECT_FILES   # files that carry an answer
  var totalHits = 0
  var truncatedFiles = 0
  var unexaminedItems = 0
  var scanned = 0
  var captureBytes = 0
  var renderBytes = 0
  for it in items:
    let label = if it.glob.len > 0: it.glob else: it.path
    if filesBudget <= 0:
      # Nothing left to answer with: walk nothing more, say so at the end.
      inc unexaminedItems
      continue
    var targets: seq[string] = @[]
    var globCapped = false
    var anyHits = false
    if it.glob.len > 0:
      let walked = expandGlob(it.glob, MAX_SELECT_FILE_SCAN)
      targets = walked.files
      globCapped = walked.capped
    else:
      targets.add(followSymlink(toCwd(it.path, rootDir())))
    if targets.len == 0:
      blocks.add("### " & label & "\n[no files match]")
      continue
    var tIdx = 0
    while tIdx < targets.len:
      let abs = targets[tIdx]
      inc tIdx
      inc scanned
      if filesBudget <= 0:
        truncatedFiles += targets.len - tIdx + 1
        break
      if not fileExists(abs):
        jsItems.add(%*{"path": abs, "error": "not a file"})
        blocks.add("### " & displayPath(args, abs) &
                   "\n[skipped: not a file]")
        inc filesBudget    # an unreadable target is not an answer
        continue
      var content = ""
      try:
        content = loadText(abs, sandboxGate(args)).normalized
      except CatchableError as e:
        # One binary/directory target must not abort the batch: the content
        # path (hReadBatch) is per-item tolerant, and a select over a real
        # tree always meets an image, a binary or a subdirectory.
        var code = ""
        var msg = e.msg
        if msg.startsWith("[") and ']' in msg:
          let close = msg.find(']')
          code = msg[1 ..< close]
          msg = msg[close + 1 .. ^1].strip()
        jsItems.add(%*{"path": abs, "error": e.msg})
        blocks.add("### " & displayPath(args, abs) & "\n[skipped: " &
                   (if code.len > 0: code else: "unreadable") & "] " & msg)
        inc filesBudget    # an unreadable target is not an answer
        continue
      if it.pattern.len == 0:
        # inventory mode: paths only (the find/ls move)
        dec filesBudget
        jsItems.add(%*{"path": abs, "listed": true})
        blocks.add(displayPath(args, abs))
        continue
      let lines = splitLf(content)
      var hitLines: seq[int] = @[]
      var i = 0
      while hitLines.len < it.maxHits:
        let j = content.find(it.pattern, i)
        if j < 0: break
        let finish = j + it.pattern.len
        if not it.word or wordEdge(content, j, finish):
          var off = 0
          for k, ln in lines:
            if j >= off and j < off + ln.len + 1:
              hitLines.add(k)
              break
            off += ln.len + 1
        i = j + max(it.pattern.len, 1)
      if hitLines.len == 0:
        # No hits here: the file is still reported (a zero-hit row is the
        # answer "not in this file") but it does not consume the answer
        # budget — otherwise a 400-file glob could exhaust the cap with
        # files that matched nothing before the real hits were reached.
        jsItems.add(%*{"path": abs, "hits": 0})
        continue
      dec filesBudget
      anyHits = true
      hitLines.sort()
      var regions: seq[tuple[a, b: int]] = @[]
      for li in hitLines:
        let a = max(0, li - it.context)
        let b = min(lines.high, li + it.context)
        if regions.len > 0 and a <= regions[^1].b + 1:
          regions[^1].b = max(regions[^1].b, b)
        else:
          regions.add((a, b))
      var parts: seq[string] = @[]
      var rendered = 0
      for r in regions:
        let part = lines[r.a .. r.b].join("\n")
        if renderBytes + part.len > MAX_SELECT_BYTES:
          break
        renderBytes += part.len
        inc rendered
        parts.add(part)
      totalHits += hitLines.len
      var selectedItem = %*{"path": abs, "hits": hitLines.len,
                             "regions": regions.len}
      if args{"__capture"}.getBool(false):
        var sourceParts = newJArray()
        for r in regions:
          var size = 0
          for li in r.a .. r.b: size += lines[li].len + 1
          if size > 65536 or captureBytes + size > 512000:
            sourceParts.add(newJNull())
          else:
            var source = lines[r.a .. r.b].join("\n")
            if r.b < lines.high or content.endsWith("\n"): source.add("\n")
            captureBytes += source.len
            sourceParts.add(%source)
        selectedItem["contents"] = sourceParts
      jsItems.add(selectedItem)
      blocks.add("### " & displayPath(args, abs) & " (" & $hitLines.len & " hit(s), " &
                 $regions.len & " region(s); lines are verbatim)\n" &
                 parts.join("\n\n"))
      if rendered < regions.len:
        blocks.add("[region skipped: byte budget " & $MAX_SELECT_BYTES &
                   " reached — " & $(regions.len - rendered) &
                   " more region(s) in this file were not rendered; narrow " &
                   "the pattern or read the file with a \"limit\"]")
    if it.pattern.len > 0 and it.glob.len == 0 and targets.len == 1 and
        not anyHits and regexishPattern(it.pattern):
      blocks.add("[hint: \"pattern\" is a literal substring match " &
                 "(grep -F), not a regex — \"" & it.pattern &
                 "\" was searched verbatim and may want plain text]")
    if globCapped:
      blocks.add("[read limit: glob \"" & it.glob & "\" stopped after " &
                 $MAX_SELECT_FILE_SCAN & " files (scan cap) — narrow it]")
  var text = blocks.join("\n")
  if truncatedFiles > 0 or unexaminedItems > 0:
    text.add("\n[read limit: answer cap " & $MAX_SELECT_FILES & " files reached")
    if truncatedFiles > 0:
      text.add("; " & $truncatedFiles & " more matched file(s) were not read")
    if unexaminedItems > 0:
      text.add("; " & $unexaminedItems & " more select item(s) were not run")
    text.add(" — narrow the glob or add a pattern]")
  if text.len > 512_000:
    text = text[0 .. 512_000] &
      "\n[read limit: output truncated at 512000 bytes]"
  result = %*{"text": text, "items": jsItems, "count": totalHits,
              "files": jsItems.len}
  if args{"__capture"}.getBool(false):
    result["__captureText"] = newJNull()
    result["__captureError"] = %"Select output includes filenames and separate regions; capture items.0.contents.0 explicitly."

proc hReadTool(c: Component, args: JsonNode): JsonNode =
  ## Canonical read entry point: "reads" [{path, offset?, limit?}, ...]
  ## (1..12) with single-file sugar "path" + top-level offset/limit.
  ## Union semantics — sugar and array combine (sugar first), the legacy
  ## "windows"/"paths" aliases are honored, identical items dedupe — so no
  ## combination of keys is a shape error; only an empty request and the
  ## 12-item cap raise.
  if args == nil or args.kind != JObject:
    raise newException(ValueError,
      "[E_BAD_SHAPE] Read request must be an object.")
  if hasSelectItem(args):
    return hReadSelect(c, args)
  let requests = normalizeReadRequests(args)
  if requests.len == 0:
    raise newException(ValueError,
      "[E_BAD_SHAPE] read requires at least one file — {\"reads\": " &
      "[{\"path\": ...}, ...]} (1..12, or the single-file \"path\" sugar).")
  if requests.len > MAX_READ_ITEMS:
    raise newException(ValueError,
      "[E_BAD_SHAPE] read takes at most " & $MAX_READ_ITEMS &
      " files/ranges per call (got " & $requests.len &
      ") — split into batches.")
  let force = args{"force"}.getBool(false)
  let savedOutlineBudget = gOutlineBudget
  gOutlineBudget = OUTLINE_MAX_PER_CALL
  defer: gOutlineBudget = savedOutlineBudget
  if requests.len == 1 and requests[0].err.len == 0:
    # one item: plain content, no heading wrapper. Offset/limit are only
    # forwarded when the caller supplied a range, so the unchanged-stub
    # shortcut still keys off absent offset/limit.
    var itemArgs = %*{"path": requests[0].path, "force": force,
                      "__session": args{"__session"},
                      "__workspace": args{"__workspace"},
                      "__sandbox": args{"__sandbox"},
                      "__capture": args{"__capture"}.getBool(false)}
    if requests[0].hasRange:
      itemArgs["offset"] = %requests[0].offset
      itemArgs["limit"] = %requests[0].limit
    return hRead(c, itemArgs)
  return hReadBatch(c, args, requests, force)

# ---------------------------------------------------------------------------
# write handler

proc maxWriteBytes(): int =
  ## Content cap. Default sits just under NATS's 1MB payload limit so an
  ## oversized write gets a clear error from us instead of a bus-level
  ## rejection. NIF_WRITE_MAX_BYTES overrides (tests use a small value).
  result = parseInt(getEnv("NIF_WRITE_MAX_BYTES", "900000"))
  if result <= 0: result = 900000

proc hWrite(c: Component, args: JsonNode): JsonNode =
  if args == nil or args.kind != JObject:
    raise newException(ValueError, "[E_BAD_SHAPE] Write request must be an object.")
  let path = readPathArg(args, "Write request")
  let contentN = args{"content"}
  if contentN == nil or contentN.kind != JString:
    raise newException(ValueError,
      "[E_BAD_SHAPE] Write request requires a \"content\" string (empty truncates the file).")
  let content = contentN.getStr()
  if content.len > maxWriteBytes():
    raise newException(ValueError,
      "content is " & $content.len & " bytes, over the write cap of " &
      $maxWriteBytes() & " — use bash for large files")
  let target = followSymlink(toCwd(path, rootDir()))
  if dirExists(target):
    raise newException(ValueError,
      target & " is a directory — write needs a file path")
  # Write reach, before the file is touched: a create outside the policy's
  # writable roots is the accidental-damage class this gate exists for.
  guardWrite(sandboxGate(args), target, displayPath(args, target))
  let overwrote = fileExists(target)
  writeAtomic(target, content)
  let session = args{"__session"}{"session"}.getStr("")
  let (_, wbody) = stripBom(content)
  let wlines = splitLf(toLf(wbody)).len
  let digest = $secureHash(content)
  if session.len > 0:
    # the conversation authored every byte: it holds the full content
    observe(c, session, target, content, full = true, persist = true)
  let shownTarget = displayPath(args, target)
  result = %*{"path": target, "bytes_written": content.len,
              "lines": wlines, "digest": digest,
              "overwrote": overwrote,
              "text": (if overwrote:
                         "Overwrote " & shownTarget & " (" & $content.len &
                         " bytes, " & $wlines & " lines, digest " & digest & ")"
                       else:
                         "Wrote " & $content.len & " bytes (" & $wlines &
                         " lines, digest " & digest & ") to " & shownTarget)}

# ---------------------------------------------------------------------------
# component

let comp = newComponent("edit", "0.3.0", "File tools: read, edit, write, replace_across and undo_last_edit with staleness and read-scope gates.")

discard comp.tool("read", toolSchema(%*{
  "reads": {"type": "array", "minItems": 1, "maxItems": 12,
              "items": {"type": "object",
                "properties": {
                  "path": {"type": "string",
                           "description": "File to read"},
                  "glob": {"type": "string",
                           "description": "File pattern; **/ recurses"},
                  "pattern": {"type": "string",
                           "description": "Literal match; omit to list paths"},
                  "word": {"type": "boolean",
                           "description": "Require word boundaries (default false)"},
                  "context": {"type": "integer", "minimum": 0, "maximum": 20,
                           "description": "Neighbor lines (default 2)"},
                  "max": {"type": "integer", "minimum": 1, "maximum": 64,
                           "description": "Hits per item (default 8)"},
                  "offset": {"type": "integer", "minimum": 1,
                             "description": "Start line (default 1)"},
                  "limit": {"type": "integer", "minimum": 1,
                            "description": "Max lines (default 2000)"}},
                "required": [], "additionalProperties": false},
              "description": "Up to 12 file/range or select items"},
  "path": {"type": "string",
           "description": "One file"},
  "offset": {"type": "integer", "minimum": 1,
             "description": "1-based start line (default 1)"},
  "limit": {"type": "integer", "minimum": 1,
            "description": "Max lines (default 2000)"},
  "force": {"type": "boolean",
            "description": "Re-dump unchanged text (default false)"},
  "resolve_vars": {"type": "boolean",
            "description": "Resolve $name; default false keeps $ literal."},
  "save_as": {"description": "Save text as name, or {name,from} for a dotted field.",
            "oneOf": [{"type": "string"}, {"type": "object",
              "properties": {"name": {"type": "string"}, "from": {"type": "string"}},
              "required": ["name"], "additionalProperties": false}]}
}, @[],
  "Read verbatim text: path for one file, reads for up to 12 files/ranges; offset/limit window them. Select items use glob to list paths, or a literal pattern to fetch match regions. Do not mix content and select items. A path that IS an image (png/jpeg/gif/webp/bmp, detected by its bytes, not its extension) returns the image for you to LOOK AT instead of text — use it for screenshots, rendered charts and visual debugging; the caption names the file, format and dimensions. An image too large to send is reported as such, not resized: shrink it with bash and read the result."), hReadTool,
  %*{"timeoutMs": 60000, "parallel": true, "sessionId": true,
     "variables": true,
     # The conversation's filesystem reach. Declaring it is what makes core
     # inject `__sandbox` (stage B's opt-in-is-data rule): without the
     # declaration this tool receives nothing and a confined conversation's
     # `read` would keep reaching the whole filesystem.
     "sandbox": true,
     # `effect: read` is deliberate: fabric's batch host would otherwise
     # classify `read` as a write and serialize every batch read. The tool is
     # workspace-read-only; the only writes it can make are (a) the rare
     # correction to its per-file seen-state (the doc comment in observe()
     # spells out why losing one is a hint loss, never a correctness loss) and
     # (b) the undo store that `edit`/`write` own anyway.
     "effect": "read",
     # §6.3 tier 2: the result is a verbatim file read, so it is re-obtainable by
     # calling this tool again — the only cost is a re-read. That makes it safe
     # to elide once a superseded or stale result is not enough (see
     # x-harness.derivable in docs/WIRE.md). It is declared, not inferred: a
     # component that cannot guarantee re-obtainability simply omits it.
     "derivable": true,
     # A lost read RESULT is safe to re-issue: reading twice changes nothing on
     # disk. Every mutation in this component stays undeclared on purpose — the
     # default is `never`, because a second `edit` after a lost result would try
     # to apply an old_string the first one already consumed.
     "replay": "safe",
     "workspace": {"pathFields": ["path", "glob"],
                   "pathArrayFields": ["paths"],
                   "pathObjectArrayFields": [{"field": "reads",
                                              "pathField": "path"},
                                             {"field": "reads",
                                              "pathField": "glob"},
                                             {"field": "windows",
                                              "pathField": "path"}]}})

discard comp.tool("edit", toolSchema(%*{
  "path": {"type": "string",
           "description": "File to edit"},
  "edits": {"type": "array",
    "description": "Changes matched against the original file",
    "items": {"type": "object",
      "properties": {
        "old_string": {"type": "string",
          "description": "Exact original text (whitespace included)"},
        "new_string": {"type": "string",
          "description": "Replacement text; \"\" deletes old_string"},
        "replace_all": {"type": "boolean",
          "description": "Replace all occurrences (default false)"}
      },
      "allOf": [
        {"anyOf": [{"required": ["old_string"]}, {"required": ["old"]}]},
        {"anyOf": [{"required": ["new_string"]}, {"required": ["new"]}]}]}
  },
  "resolve_vars": {"type": "boolean",
    "description": "Resolve $name; default false keeps $ literal."},
  "save_as": {"description": "Save text as name, or {name,from} for a dotted field.",
    "oneOf": [{"type": "string"}, {"type": "object",
      "properties": {"name": {"type": "string"}, "from": {"type": "string"}},
      "required": ["name"], "additionalProperties": false}]}
}, @["path", "edits"],
  "Apply contextual replacements in one existing file. Copy old_string from a read; each must match once unless replace_all. All edits match the original file."), hEdit,
  %*{"approval": "always", "timeoutMs": 300000, "sessionId": true,
     "variables": true, "sandbox": true,
     "writes": {"paths": ["path"]},
     "workspace": {"pathFields": ["path"]}})

discard comp.tool("replace_across", toolSchema(%*{
  "paths": {"type": "array", "minItems": 1, "maxItems": 512,
            "items": {"type": "string"},
            "description": "Explicit files, combined with glob (max 512)"},
  "glob": {"type": "string",
           "description": "Additional file pattern; **/ recurses; combined with paths"},
  "replace": {"type": "array", "minItems": 1,
    "description": "Ordered literal replacement rules",
    "items": {"type": "object",
      "properties": {
        "old": {"type": "string",
          "description": "Literal text to replace everywhere"},
        "new": {"type": "string",
          "description": "Replacement; \"\" deletes"},
        "word": {"type": "boolean",
          "description": "Require word boundaries (default false)"}},
      "required": ["old", "new"]}},
  "min_matches": {"type": "integer", "minimum": 0,
    "description": "Refuse below this total match count (default 1)"},
  "resolve_vars": {"type": "boolean",
    "description": "Resolve $name; default false keeps $ literal."},
  "save_as": {"description": "Save text as name, or {name,from} for a dotted field.",
    "oneOf": [{"type": "string"}, {"type": "object",
      "properties": {"name": {"type": "string"}, "from": {"type": "string"}},
      "required": ["name"], "additionalProperties": false}]}
}, @["replace"],
  "Apply identical literal replacements across files selected by paths and/or glob; no pre-read needed. Every occurrence; rules run in order. Unmatched files pass, a zero total refuses. Use edit for contextual changes."), hReplaceAcross,
  %*{"approval": "always", "timeoutMs": 300000, "sessionId": true,
     "variables": true, "sandbox": true,
     "writes": {"paths": ["glob", "paths"]},
     "workspace": {"pathFields": ["glob"], "pathArrayFields": ["paths"]}})

discard comp.tool("undo_last_edit", toolSchema(%*{
  "path": {"type": "string",
           "description": "File to undo the last edit on"}
}, @["path"],
  "Undo the last edit on a file, restoring its exact previous bytes " &
  "(content, BOM and line endings included). Use when an edit produced " &
  "wrong results. History is per-file and single-level, persisted across " &
  "restarts; the undo is refused with E_UNDO_STALE when the file was " &
  "modified or deleted after the edit — re-read and edit forward instead. " &
  "The result shows the diff of the revert."), hUndoLastEdit,
  %*{"approval": "always", "timeoutMs": 120000, "onDemand": true,
     "sessionId": true, "sandbox": true,
     "workspace": {"pathFields": ["path"]}})

discard comp.tool("write", toolSchema(%*{
  "path": {"type": "string",
           "description": "File to write"},
  "content": {"type": "string",
              "description": "Full new content (\"\" truncates)"},
  "resolve_vars": {"type": "boolean",
              "description": "Resolve $name; default false keeps $ literal."},
  "save_as": {"description": "Save text as name, or {name,from} for a dotted field.",
              "oneOf": [{"type": "string"}, {"type": "object",
                "properties": {"name": {"type": "string"}, "from": {"type": "string"}},
                "required": ["name"], "additionalProperties": false}]}
}, @["path", "content"],
  "Create or overwrite a complete file atomically; creates parent directories. Use edit for partial changes. Cap " &
  $maxWriteBytes() & " bytes."), hWrite,
  %*{"approval": "always", "timeoutMs": 60000, "sessionId": true,
     "variables": true, "sandbox": true,
     "writes": {"paths": ["path"]},
     "workspace": {"pathFields": ["path"]}})

comp.run()
