## repomap component — the ranked repo map (docs/research/REPOMAP.md).
##
## Two surfaces, one job: orient a conversation in a workspace.
##
## - tool `repo_map {workspace?, focus?, mentionedIdents?, budget?}`:
##   onDemand, read-effect. The ranked, budget-capped map — the model's
##   explicit pull, available regardless of the append gates.
## - auto-append (**on by default**, the "autoAppend" setting opts out; the
##   NIF_REPOMAP_AUTOAPPEND environment variable still works as the
##   migration path),
##   and gated): core announces every conversation workspace on
##   ev.workspace.opened (already carries the conversation id). We build
##   the map and publish it to svc.session.<id>.map, where the session
##   runner drains it (core/dispatch.nim pumpMap) and appends it to history
##   once. The map arrives rather than being sought, because onDemand tools
##   never activate on their own (zero discover calls in 58 Multi10 cells).
##   The A/B found that unconditional injection was regime-shaped and could
##   cost more tokens; gates now withhold micro repos and stub maps.
##   Admission gates (docs/research/REPOMAP-GATES.md): a workspace below
##   the census floor never builds; a rendered stub (byte/symbol/file
##   counts) never publishes. Withheld maps are logged; the tool path is
##   never gated.
##
## Every failure is silent or a structured error: no language server, no
## grammars for the languages present, an unreadable file — none of it may
## fail a conversation. Cache: per-file JSON under var/repomap-tags/
## (mtime-keyed, the aider pattern); a cache failure degrades to in-memory.

import std/[json, os, sequtils, strutils, times]

import checksums/sha1
import natsnim
import niffler/sdk
import niffler/prompthint
import niffler/readscope
import niffler/configowner
import tags, score, repomap

const
  MAP_DEFAULT_BUDGET = 1024    # ~4KB of map; aider's default
  MAP_MAX_BUDGET = 4096
  WALK_MAX_FILES = 5000        # census cap (same as lsp warmup)
  WALK_BUDGET_SECS = 5.0       # census wall-clock budget
  # No per-build cap: the build is parse-on-miss per file (mtime-keyed,
  # never re-parsing an unchanged file), so the tool call's x-harness
  # timeoutMs is the per-build cap. A separate 90s constant would be a
  # second clock nobody reads — deleted rather than wired (A495).
  TAGS_CACHE_DIR = "var" / "repomap-tags"   # CACHE_VERSION lives in the dir
                                             # name when the format changes

# Admission gates for the auto-append only (docs/research/REPOMAP-GATES.md);
# the repo_map tool is never gated. Thresholds calibrated from the bench
# stores' published maps: the stub class (pre-language-tier lanes) sat at
# 4-9 symbols across 1-4 files in 100-3100 bytes, healthy maps at 59-119
# symbols across 19-48 files in 3.5-4.6KB; micro repos (full30) census 1-31
# files, real OSS repos (Multi10) 72-1552. Overridable per-run for the bench.
const
  MAP_MIN_BYTES = 800          # rendered map body — below this it is a stub
  MAP_MIN_SYMBOLS = 25         # rendered symbol rows
  MAP_MIN_FILES = 5            # files with at least one rendered symbol
  MIN_WORKSPACE_CENSUS = 50    # covered source files; below this the map
                               # cannot pay (nothing to orient)

let ownerStore* = OwnerStore(kind: "repomap-settings", id: "main")

proc currentValues(c: Component): JsonNode =
  ## Settings are read per call, not cached at boot: a change through
  ## config_patch must take effect without restarting the component (the
  ## declaration states `application: immediate`).
  c.loadOwnerValues(ownerStore).values

proc intSetting(c: Component, name, envName: string, dflt: int): int =
  ## Owner-local read of the gates: stored value > env > default.
  settingInt(c.currentValues, name, envName, dflt)

const skipDirs = ["node_modules", "vendor", "dist", "build", "target",
                  "__pycache__", ".venv", "venv", "nimcache", "obj",
                  ".gradle", ".next", ".cache", ".tox", "site-packages",
                  ".git", "var", "logs", "scratch", ".worktrees", "docs",
                  "website"]

func cachePath(absFile: string): string =
  rootDir() / TAGS_CACHE_DIR / ($secureHash(absFile)) & ".json"

proc loadCachedTags(absFile: string, mtime: float): seq[Tag] =
  ## mtime-keyed per-file cache; a corrupt or stale entry is a miss. Any
  ## error degrades to a miss (the cache doctrine: never correctness).
  let cp = cachePath(absFile)
  if not fileExists(cp): return
  try:
    let doc = parseJson(readFile(cp))
    if doc{"mtime"}.getFloat(0.0) == mtime and doc{"tags"}.kind == JArray:
      for t in doc{"tags"}:
        result.add(Tag(relFname: t{"rel"}.getStr(""),
                       fname: absFile,
                       line: t{"line"}.getInt(-1),
                       col: t{"col"}.getInt(-1),
                       name: t{"name"}.getStr(""),
                       kind: (if t{"kind"}.getStr("") == "def": kDef else: kRef),
                       symKind: t{"symKind"}.getStr("")))
  except CatchableError:
    return

proc saveCachedTags(absFile: string, mtime: float, rel: string,
                    tags: seq[Tag]) =
  try:
    let arr = newJArray()
    for t in tags:
      arr.add(%*{"line": t.line, "col": t.col, "name": t.name,
                 "kind": (if t.kind == kDef: "def" else: "ref"),
                 "symKind": t.symKind, "rel": rel})
    let doc = %*{"mtime": mtime, "tags": arr}
    let cp = cachePath(absFile)
    createDir(cp.parentDir)
    let tmp = cp & ".tmp-" & $secureHash(cp & $epochTime())
    writeFile(tmp, $doc)
    moveFile(tmp, cp)
  except CatchableError:
    discard  # in-memory only

proc census(ws: string; pump: proc() = nil): seq[string] =
  ## Bounded source-file census of the workspace (extension coverage of the
  ## tags tiers: .nim/.nims, .go, .py, .ts, .js, .c/.h, .cpp/.hpp/.cc/.hh/
  ## .cxx/.hxx, .rs, .rb — see main.nim's walk below). Hidden dirs and known
  ## junk are
  ## skipped; caps keep huge trees O(budget). `pump` is called between
  ## directories so a long walk does not hold the component's pump (the Nim
  ## SDK is single-threaded; tick() there serves another session's call).
  var deadline = epochTime() + WALK_BUDGET_SECS
  var stack = @[ws]
  while stack.len > 0 and result.len < WALK_MAX_FILES and
      epochTime() < deadline:
    let dir = stack.pop()
    if pump != nil: pump()
    for kind, path in walkDir(dir, checkDir = true):
      if result.len >= WALK_MAX_FILES or epochTime() >= deadline: break
      case kind
      of pcDir:
        let name = splitFile(path).name
        if name.len > 0 and name[0] == '.': continue
        if name in skipDirs: continue
        stack.add(path)
      of pcFile:
        if isMasked(path): continue
        let ext = splitFile(path).ext.toLowerAscii()
        if ext in [".nim", ".nims", ".go", ".py", ".ts", ".js", ".c", ".h",
                   ".cpp", ".hpp", ".cc", ".hh", ".cxx", ".hxx", ".rs", ".rb"]:
          result.add(path)
        elif splitFile(path).name in ["README", "README.md", "Makefile",
            "package.json", "Cargo.toml", "go.mod", "config.nims"]:
          # special files ride along as bare map entries
          result.add(path)
      else: discard

proc relTo(ws, p: string): string =
  ## workspace-relative render path (forward slashes; the model's view)
  let r = if p.startsWith(ws): p[ws.len ..< p.len] else: p
  return r.strip(chars = {'/'}).replace('\\', '/')

proc buildFor(ws: string, opts: ScoreOptions; pump: proc() = nil): MapStats =
  ## Census + cached tags + scored map, with the append gates' counts.
  ## Deterministic for identical repo state (sorted census, stable
  ## scoring), so the same workspace yields a byte-identical map — the
  ## append's cache-stability requirement. Tool and append share this;
  ## the gates are applied by the caller (appendCensusOk/gatePasses).
  ## `pump` (tick) is called between files/directories: a large workspace
  ## takes seconds to tag, and the component's pump is single-threaded.
  let wsAbs = absolutePath(ws)
  let srcFiles = census(wsAbs, pump)
  if srcFiles.len == 0: return
  var tagsOf = proc(rel: string): seq[Tag] =
    if pump != nil: pump()
    let abs = wsAbs / rel
    # Check before cache lookup: cached tags can disclose the same source.
    if isMasked(abs) or not fileExists(abs): return
    let mtime = getLastModificationTime(abs).toUnixFloat()
    var t = loadCachedTags(abs, mtime)
    if t.len == 0:
      # parse on miss; never cache an empty result — a transient failure
      # (unreadable file, missing queries dir) must not poison the cache
      # until the file's mtime changes
      try:
        t = extractTags(rel, abs, readFile(abs))
        if t.len > 0: saveCachedTags(abs, mtime, rel, t)
      except CatchableError:
        return
    return t
  # score.nim sorts; give it workspace-relative paths
  let rels = srcFiles.mapIt(relTo(wsAbs, it))
  var opts2 = opts
  # focus paths arrive relative to the workspace already
  result = buildMapStats(rels, opts2, tagsOf)

proc appendCensusOk(c: Component, ws: string): bool =
  ## Size floor (gate 4): the census alone decides — no tag parsing for a
  ## workspace too small to orient in. Cheaper than buildFor and it is the
  ## first check the append handler runs.
  census(absolutePath(ws)).len >= intSetting(c, "minCensus",
    "NIF_REPOMAP_MIN_CENSUS", MIN_WORKSPACE_CENSUS)

proc appendGateReason(c: Component, st: MapStats): string =
  ## Content gate (gate 3): "" when the map is substantive enough to
  ## inject, else a short reason for the withheld log line.
  let minBytes = intSetting(c, "minBytes", "NIF_REPOMAP_MIN_BYTES", MAP_MIN_BYTES)
  let minSyms = intSetting(c, "minSymbols", "NIF_REPOMAP_MIN_SYMBOLS", MAP_MIN_SYMBOLS)
  let minFiles = intSetting(c, "minFiles", "NIF_REPOMAP_MIN_FILES", MAP_MIN_FILES)
  if st.text.len == 0: return "empty"
  if st.text.len < minBytes:
    return "stub: " & $st.text.len & "B < " & $minBytes & "B"
  if st.symbols < minSyms:
    return "stub: " & $st.symbols & " syms < " & $minSyms
  if st.files < minFiles:
    return "stub: " & $st.files & " files < " & $minFiles
  ""

proc resolveFocus(ws: string, args: JsonNode): seq[string] =
  if args{"focus"} == nil or args{"focus"}.kind != JArray: return
  for f in args{"focus"}:
    if f.kind != JString: continue
    var p = f.getStr("")
    if p.len == 0: continue
    if not p.isAbsolute(): p = ws / p
    result.add(relTo(absolutePath(ws), absolutePath(p)))

proc hRepoMap(c: Component, args: JsonNode): JsonNode =
  if args == nil or args.kind != JObject:
    raise newException(ValueError, "[E_BAD_SHAPE] repo_map request must be an object.")
  var ws = args{"workspace"}.getStr("")
  if ws.len == 0: ws = rootDir()
  if not ws.isAbsolute(): ws = rootDir() / ws
  if not dirExists(ws):
    raise newException(ValueError,
      "[E_NOT_FOUND] workspace directory not found: " & ws)
  if args{"focus"} != nil and args{"focus"}.kind != JArray:
    raise newException(ValueError,
      "[E_BAD_SHAPE] \"focus\" must be an array of file paths.")
  var budget = args{"budget"}.getInt(MAP_DEFAULT_BUDGET)
  if budget > MAP_MAX_BUDGET: budget = MAP_MAX_BUDGET
  var mentioned: seq[string]
  if args{"mentionedIdents"} != nil and args{"mentionedIdents"}.kind == JArray:
    for i in args{"mentionedIdents"}:
      if i.kind == JString and i.getStr("").len > 0:
        mentioned.add(i.getStr(""))
  let opts = ScoreOptions(focus: resolveFocus(ws, args),
                          mentionedIdents: mentioned,
                          budgetTokens: budget)
  let t0 = epochTime()
  let st = buildFor(absolutePath(ws), opts, proc() = tick(c))
  let map = st.text
  let ms = ((epochTime() - t0) * 1000).int
  if map.len == 0:
    return %*{"ok": true,
              "text": "No map: no supported source files found in " &
                      ws & " (tiers cover .nim/.nims, .go, .py, .ts, .js, " &
                      ".c/.h, .cpp/.hpp/.cc/.hh/.cxx/.hxx, .rs, .rb — " &
                      "tree-sitter for the non-Nim tiers, native tagger for Nim).",
              "files": 0}
  return %*{"ok": true, "text": map, "budget": budget, "buildMs": ms,
            "note": "snapshot of the workspace now — files you edit change it; call again for a fresh one"}

# ---------------------------------------------------------------------------
# component

let comp = newComponent("repomap", "0.1.0", "A ranked ~1KB map of the workspace's key files and symbols; auto-appended at conversation start.")

discard comp.tool("repo_map", toolSchema(%*{
  "workspace": {"type": "string",
           "description": "Directory to map (inside the conversation workspace); defaults to it"},
  "focus": {"type": "array", "items": {"type": "string"},
           "description": "Files the conversation is working on, relative to the workspace (the map ranks around them — their own definitions are omitted, you have them open)"},
  "mentionedIdents": {"type": "array", "items": {"type": "string"},
           "description": "Symbol names the task mentions — boosted in the ranking"},
  "budget": {"type": "integer", "minimum": 32, "maximum": 4096,
           "description": "Map size in tokens (default 1024, max 4096)"}
}, @[],
  "A ranked map of a workspace: the load-bearing files and their key definitions, in ~1KB. Use it to orient in an unfamiliar repo or to re-orient after a big refactor — it answers what the repo contains and what matters, before any grep or read. Pass focus (files you are working on) to rank around your work; pass mentionedIdents for symbols the task names. The map is a snapshot: it does not track your edits — call again for a fresh one. The workspace-open auto-append is gated, so do not rely on seeing it: call this when you need orientation."), hRepoMap,
  %*{"timeoutMs": 300000, "onDemand": true, "effect": "read",
     # §6.3 tier 2: the map is a snapshot of the tree, re-derivable on demand.
     "derivable": true,
     "workspace": {"pathFields": ["workspace"]}})

# ---------------------------------------------------------------------------
# auto-append: ev.workspace.opened -> svc.session.<id>.map

discard comp.on("ev.workspace.opened") do (c: Component, subject: string,
                                           payload: JsonNode):
  # Fire-and-forget from core's side, silent on our side: a map that never
  # arrives must never fail a conversation. The map goes to the session
  # runner's private .map subject; the runner drains it and appends once
  # (core/dispatch.nim pumpMap -> conversation drainMap).
  #
  # ON BY DEFAULT, still gated: the full30 micro repos were 30/30 both
  # ways but paid ~40% more tokens without the size floor. The Multi10 A/Bs
  # disagreed by regime, and early maps were stubs (see REPOMAP-GATES.md).
  # A qualifying large workspace now receives a substantive map once; turn
  # "autoAppend" off (config_patch repomap.gates) to opt out. The onDemand repo_map tool is
  # available regardless of this switch or the append gates.
  #
  # Admission gates (docs/research/REPOMAP-GATES.md): even on by default, the
  # append is withheld unless the workspace is big enough (size floor,
  # decided by the census before any parsing) and the rendered map is
  # substantive (content gate). The tool path below/alone is never gated —
  # a small map is a fine answer to an explicit question, just not worth
  # injecting unasked. Thresholds are settings (config_patch repomap.gates);
  # the NIF_REPOMAP_* variables remain as the migration path and bench seam.
  if not settingBool(c.currentValues, "autoAppend", "NIF_REPOMAP_AUTOAPPEND", true):
    return
  let ws = payload{"workspace"}.getStr("")
  let convId = payload{"conversationId"}.getStr("")
  if ws.len == 0 or convId.len == 0 or not dirExists(ws): return
  try:
    if not appendCensusOk(c, ws):
      c.log("info", "repo map withheld for " & convId &
            " (workspace below census floor)")
      return
    let st = buildFor(absolutePath(ws), ScoreOptions(
        budgetTokens: MAP_DEFAULT_BUDGET))
    let reason = appendGateReason(c, st)
    if reason.len > 0:
      c.log("info", "repo map withheld for " & convId & " (" & reason & ")")
      return
    publish(c.nc, "svc.session." & sanitizeSessionId(convId) & ".map",
      Envelope(v: 1, id: newId(), kind: ekEvent,
               payload: %*{"workspace": ws, "conversationId": convId,
                           "map": st.text}).encode())
    c.log("info", "repo map published for " & convId & " (" &
          $st.text.len & " bytes, " & $st.symbols & " syms)")
  except CatchableError as e:
    c.log("info", "repo map build failed: " & e.msg)

# ---------------------------------------------------------------------------
# configuration: declared in slice 4, served by this component's own record

let declaration* = %*{
  "domain": "repomap.gates", "version": 1, "owner": "repomap",
  "ownerTool": "repomap_config", "title": "Workspace map publication",
  "description": "When a conversation's workspace map is built and appended unasked.",
  "kind": ownerStore.kind, "id": ownerStore.id, "application": "immediate",
  "schema": {
    "type": "object",
    "properties": {
      "autoAppend": {"type": "boolean", "default": true, "x-config": {
        "title": "Append the map automatically",
        "description": "Publish a map to a new conversation's workspace when it passes the gates. Off: the map is only built when repo_map is called."}},
      "minCensus": {"type": "integer", "minimum": 1, "maximum": 100000,
                    "default": MIN_WORKSPACE_CENSUS, "x-config": {
        "title": "Size floor (covered files)",
        "description": "A workspace with fewer supported source files never gets an automatic map."}},
      "minBytes": {"type": "integer", "minimum": 1, "maximum": 1000000,
                   "default": MAP_MIN_BYTES, "x-config": {"title": "Minimum map bytes"}},
      "minSymbols": {"type": "integer", "minimum": 1, "maximum": 10000,
                     "default": MAP_MIN_SYMBOLS, "x-config": {"title": "Minimum rendered symbols"}},
      "minFiles": {"type": "integer", "minimum": 1, "maximum": 10000,
                   "default": MAP_MIN_FILES, "x-config": {"title": "Minimum files with symbols"}}},
    "additionalProperties": false}}

discard comp.tool("repomap_config", %*{
  "type": "object",
  "properties": {
    "op": {"type": "string", "enum": ["get", "patch", "reset"]},
    "patch": {"type": "object"},
    "properties": {"type": "array", "items": {"type": "string"}},
    "expectRev": {"type": "integer"}},
  "required": ["op"],
  "description": "Owner-side settings protocol for the repomap.gates configuration domain. Called by the config component, which validates the schema and enforces approval; never call it directly.",
  "x-harness": {"hidden": true}},
  proc(c: Component, args: JsonNode): JsonNode = c.ownerOp(ownerStore, args))

var declared = false
var hinted = false
discard comp.onIdle(200) do (c: Component):
  # Declare after registration: a request before comp.run() has no connection.
  # Best effort — a harness without the config component is a supported shape.
  if not declared:
    declared = c.declareConfig(declaration) or declared
  # The SAME seam carries the prompt hint: a second onIdle would REPLACE this
  # one silently (Nim SDK, one handler per component), so both jobs live here.
  if not hinted:
    hinted = registerPromptHint(c, "repomap", "workspace-map",
      "Call repo_map for a ranked map of the workspace before broad " &
      "exploration — what the tree contains and what matters, in about 1KB. " &
      "An auto-appended map, when present, is a snapshot from conversation " &
      "start; it does not track your edits.")

discard comp.selfTest(proc(c: Component, args: JsonNode): JsonNode =
  ## /doctor deep: map a tiny temp workspace and require real defs, then
  ## exercise both append gates on the same code path — the tiny workspace
  ## must be withheld, a padded one admitted.
  var ok = true
  var checks = newJArray()
  proc check(name: string, cond: bool, detail = "") =
    checks.add(%*{"name": name, "ok": cond,
                  "detail": (if cond: "" else: detail)})
    if not cond: ok = false
  try:
    let dir = getTempDir() / ("niffler-repomap-selftest-" & $secureHash(
        $epochTime()))
    createDir(dir)
    writeFile(dir / "a.nim", "proc alpha(x: int): int =\n  x\n\n" &
        "proc beta(): int =\n  alpha(2)\n")
    writeFile(dir / "b.py", "class Alpha:\n    def walk(self):\n        pass\n")
    let st = buildFor(absolutePath(dir), ScoreOptions(budgetTokens: 512))
    check("nim+py map has defs", st.text.contains("alpha") and
          st.text.contains("walk"), st.text)
    check("map mentions both files", st.text.contains("a.nim") and
          st.text.contains("b.py"), st.text)
    check("tiny workspace fails the size floor", not appendCensusOk(c, dir))
    check("tiny workspace fails the content gate",
          appendGateReason(c, st).len > 0, appendGateReason(c, st))
    # padded past both gates: 60 files x 4 defs each
    for i in 0 ..< 60:
      var src = ""
      for j in 0 ..< 4:
        src.add("proc fn" & $i & "x" & $j & "(x: int): int =\n  x + " &
                $j & "\n\n")
      writeFile(dir / ("pad" & $i & ".nim"), src)
    let st2 = buildFor(absolutePath(dir), ScoreOptions(budgetTokens: 4096))
    check("padded workspace clears the size floor", appendCensusOk(c, dir),
          $census(absolutePath(dir)).len)
    check("padded workspace clears the content gate",
          appendGateReason(c, st2).len == 0,
          appendGateReason(c, st2) & " syms=" & $st2.symbols &
          " files=" & $st2.files & " bytes=" & $st2.text.len)
    removeDir(dir)
  except CatchableError as e:
    check("selftest build", false, e.msg)
  return %*{"ok": ok,
            "summary": (if ok: "repo map green" else: "repo map failures above"),
            "checks": checks})

comp.run()
