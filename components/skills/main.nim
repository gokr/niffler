## skills component — Agent Skills (SKILL.md) discovery, load and install,
## as a bus service.
##
## Skills are reusable instruction modules (the open Agent Skills
## spec: YAML frontmatter + markdown body) that guide how the agent
## approaches a class of work — they do not add tools, they add strategy.
## This component discovers them from the standard agent skill
## directories and exposes load/install/remove over the bus:
##
##   project: <conversation workspace>/.agents/skills
##   home:    ~/.agents/skills
##   bundled: shipped skills/ tree, with compiled-in fallback
##
## First match wins per name; discovery is a fresh scan per call. Foreign
## agent directories are not scanned implicitly. Direct bus calls without
## workspace context use NIF_ROOT as their project root.
##
## "Loading" a skill is progressive disclosure via the tool result: the
## component does not mutate any prompt; skill_load returns the full
## SKILL.md content into the conversation (the same mechanism opencode's
## skill tool uses). Resources (references/, scripts/, assets/) are pulled
## on demand through skill_resource. Delivery is recorded per conversation
## (store kind `skill-load`), so a second skill_load of a skill the
## conversation already holds answers with a short "already loaded" notice
## instead of a byte-identical second copy of the body.
##
## Install clones a git repo (owner/name, URL, or file:// for local
## mirrors), finds its SKILL.md files and copies the chosen skill into a
## Niffler-managed directory: ~/.agents/skills (global, default) or
## <workspace>/.agents/skills (project). Only those
## two roots are removable through skill_remove. This includes skills placed
## in ~/.agents/skills by other harnesses: removal is explicit and approved.
## Install/remove run no code — only SKILL.md trees are copied — but they
## do write outside var/, so both carry x-harness.approval.

import std/[algorithm, json, os, sequtils, streams, strutils,
            tables, times, uri]
import checksums/sha1
import niffler/sdk
import niffler/httpx
import niffler/readscope
import niffler/skillcheck
import yaml

let comp = newComponent("skills", "0.1.0", "Agent Skills (SKILL.md): list, load, resource access and git-based install/remove.")

const MaxContentBytes = 200_000

# --------------------------------------------------------------------------
# SKILL.md parsing (YAML frontmatter + markdown body)

type
  SkillResource = object
    kind: string      # reference | script | asset
    name: string
    relPath: string

  Skill = object
    name: string
    description: string
    version: string
    license: string
    tags: seq[string]
    allowedTools: seq[string]
    rootDir: string
    source: string    # project | home | bundled
    content: string
    resources: seq[SkillResource]

proc splitFrontmatter(content: string): tuple[frontmatter, body: string] =
  let lines = content.splitLines()
  if lines.len < 2 or lines[0] != "---":
    return ("", content)
  var endIdx = -1
  for i in 1 ..< lines.len:
    if lines[i] == "---":
      endIdx = i
      break
  if endIdx < 0:
    return ("", content)
  result.frontmatter = lines[1 ..< endIdx].join("\n")
  result.body = lines[(endIdx + 1) .. ^1].join("\n").strip()

proc yamlStr(node: YamlNode, key: string, default = ""): string =
  if node.kind != yMapping:
    return default
  for k, v in node.fields.pairs:
    if k.content == key and v.kind == yScalar:
      return v.content
  default

proc yamlSeq(node: YamlNode, key: string): seq[string] =
  result = @[]
  if node.kind != yMapping:
    return
  for k, v in node.fields.pairs:
    if k.content == key and v.kind == ySequence:
      for item in v.elems:
        if item.kind == yScalar:
          result.add(item.content)

proc parseSkillMarkdown(content: string, fallbackName: string): Option[Skill] =
  ## Parse SKILL.md text (YAML frontmatter + markdown body) into a Skill
  ## skeleton — no rootDir, no on-disk resources — or none on any failure.
  let (fm, body) = splitFrontmatter(content)
  if fm.len == 0:
    return none(Skill)
  var stream = newStringStream(fm)
  var node: YamlNode
  try:
    load(stream, node)
  except CatchableError:
    stream.close()
    return none(Skill)
  stream.close()
  var s: Skill
  s.name = yamlStr(node, "name", fallbackName)
  s.description = yamlStr(node, "description")
  s.version = yamlStr(node, "version")
  s.license = yamlStr(node, "license")
  s.tags = yamlSeq(node, "tags")
  s.allowedTools = yamlSeq(node, "allowed-tools")
  s.content = body
  if s.name.len == 0:
    return none(Skill)
  some(s)

proc parseSkillDir(skillDir: string): Option[Skill] =
  ## Parse <skillDir>/SKILL.md into a Skill, or none on any failure.
  let path = skillDir / "SKILL.md"
  if isMasked(path) or not fileExists(path):
    return none(Skill)
  try:
    let parsed = parseSkillMarkdown(readFile(path), skillDir.splitFile.name)
    if parsed.isNone:
      return none(Skill)
    var s = parsed.get
    s.rootDir = skillDir
    for (subName, kindLabel) in [("references", "reference"),
                                 ("scripts", "script"),
                                 ("assets", "asset")]:
      let subDir = skillDir / subName
      if dirExists(subDir):
        for kind, f in walkDir(subDir):
          if kind == pcFile and not isMasked(f):
            s.resources.add(SkillResource(kind: kindLabel,
                                          name: f.extractFilename,
                                          relPath: subName / f.extractFilename))
    return some(s)
  except CatchableError:
    return none(Skill)

const bakedSkillFiles = [
  # The bundled skills compiled into this binary. Keep in sync with the
  # repo's skills/ tree: the disk tree is authoritative when present (and
  # shadows these by name); this list is what binary-only deployments fall
  # back to. staticRead resolves relative to this source file, so building
  # the shipped component happens from the repo checkout, like
  # systemprompt's baseprompt.txt.
  ("niffler-harness", staticRead("../../skills/niffler-harness/SKILL.md")),
  ("niffler-tools", staticRead("../../skills/niffler-tools/SKILL.md")),
  ("niffler-fabric", staticRead("../../skills/niffler-fabric/SKILL.md")),
  ("todo-markdown", staticRead("../../skills/todo-markdown/SKILL.md")),
]

# The `dir` reported for a skill served from the compiled-in copies: it has
# no directory of its own (and no resources).
const bakedDir = "(baked)"

proc bakedSkills(): seq[Skill] =
  ## The bundled skills as parsed compile-time content. rootDir is the
  ## marker `(baked)`: resources are unavailable for baked entries (none
  ## of the bundled skills ship any).
  for (name, content) in bakedSkillFiles:
    let parsed = parseSkillMarkdown(content, name)
    if parsed.isSome:
      var s = parsed.get
      s.source = "bundled"
      s.rootDir = bakedDir
      result.add(s)

const skillsBundledDir {.strdefine.} = ""
  ## Compile-time fixture seam only; no runtime environment override.

var activeWorkspace = ""
  ## Handler-local context: the SDK serializes tools. Restored by the wrapper
  ## after every call, so conversations never inherit another's workspace.

proc projectRoot(): string =
  if activeWorkspace.len > 0: activeWorkspace else: rootDir()

proc bundledSkillsDir(root: string): string =
  ## Shipped tree, then relocated root tree, then baked fallback.
  when skillsBundledDir.len > 0:
    return skillsBundledDir
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  let repoSkills = repoRoot / "skills"
  if dirExists(repoSkills): return repoSkills
  root / "skills"

proc skillSearchPaths(root, home: string): seq[(string, string)] =
  ## Ordered sources; names resolve workspace > user > bundled.
  @[("project", root / ".agents" / "skills"),
    ("home", home / ".agents" / "skills"),
    ("bundled", bundledSkillsDir(rootDir()))]

proc discoverSkills(): seq[Skill] =
  ## Fresh full scan: recursive walk for SKILL.md, dedup by name, first
  ## match wins; the compiled-in bundled skills fill any name no disk
  ## source provided. Sorted by name.
  let root = projectRoot()
  let home = getHomeDir()
  var seen = initTable[string, bool]()
  for (source, dir) in skillSearchPaths(root, home):
    if not dirExists(dir):
      continue
    for path in walkDirRec(dir):
      if path.extractFilename != "SKILL.md":
        continue
      let s = parseSkillDir(path.parentDir)
      if s.isSome and not seen.hasKey(s.get.name):
        seen[s.get.name] = true
        var skill = s.get
        skill.source = source
        result.add(skill)
  for s in bakedSkills():
    if s.name notin seen:
      seen[s.name] = true
      result.add(s)
  result.sort(proc(a, b: Skill): int = cmp(a.name, b.name))

proc findSkill(name: string): Option[Skill] =
  for s in discoverSkills():
    if s.name == name:
      return some(s)
  none(Skill)

proc skillJson(s: Skill): JsonNode =
  %*{"name": s.name, "description": s.description, "version": s.version,
     "license": s.license, "tags": s.tags, "allowedTools": s.allowedTools,
     "source": s.source, "dir": s.rootDir}

# --------------------------------------------------------------------------
# load ledger: what THIS conversation has already been handed
#
# Loading a skill is progressive disclosure through the tool result: the body
# lands in history once. A second skill_load of the same name used to return
# the whole body again — a byte-identical duplicate, a full cache read for
# information the conversation already has, and an invitation to re-read a
# guide it should be following instead. `skill_resource` has the same shape one
# level down: pulling the same reference twice re-sends a file that is already
# in the transcript.
#
# The ledger makes the repeat answer "you have it" instead. It is keyed by
# (conversation, what was delivered) — the same shape as edit's undo/seen
# records, for the same reasons (docs/MANUAL.md "The store"): one store
# document per pair, so two conversations never see each other's loads, and
# core's conversation_delete sweeps the kind with the conversation that owns
# it.
#
# The record holds a DIGEST of the delivered text, not the text: the check is
# "byte-identical", not "a skill of that name was loaded", so content that
# changed on disk (an edit, a re-install, a different tree winning the name) is
# served fresh instead of being dismissed as already loaded. That keeps the
# answer honest in the one case where re-sending is correct.
#
# Failure is never the caller's problem: a store that is down or slow reads as
# "never delivered" (the safe direction — the text is sent again, exactly as
# before), and a failed write costs a duplicate, not a result.

const
  skillLoadKind = "skill-load"
    ## Store kind; id = "<sessionId>:<key>", where the key is the skill name
    ## for a skill body and "<skill>:<resource path>" for a resource. Core's
    ## conversation_delete sweeps this kind by the session prefix.
  skillLoadStoreTimeoutMs = 1000
    ## Budget for a ledger read that decides whether to send a body. A timeout
    ## reads as "never delivered", so an unreachable store costs a duplicate —
    ## never a result — and this stays short enough that a degraded harness does
    ## not pay a visible stall per load.
  skillLoadListTimeoutMs = 300
    ## Budget for the catalogue's marking read (skill_list / skill_resources).
    ## Purely advisory: a timeout leaves the entries unmarked, which is the
    ## pre-existing shape of the answer.
  skillLoadMarkTimeoutMs = 5000

proc resKey(skillName, relPath: string): string = skillName & ":" & relPath

proc resKeyPrefix(skillName: string): string = skillName & ":"

proc loadDocId(session, key: string): string = session & ":" & key

proc deliveryDigest(content: string): string =
  ## The digest of what is actually DELIVERED. skill_load truncates a body over
  ## MaxContentBytes, so the ledger must compare what the conversation
  ## received — hashing the full file would make a huge skill permanently
  ## "not yet loaded" to the catalogue and "loaded" to the load.
  if content.len > MaxContentBytes:
    $secureHash(content[0 ..< MaxContentBytes])
  else:
    $secureHash(content)

proc loadedDigests(session: string, prefix: string): Table[string, string] =
  ## key -> digest for every recorded delivery of this conversation, ONE store
  ## list rather than one read per candidate: the catalogue marks a whole skill
  ## list with a single hop (and no hop at all without a conversation, or when
  ## the store cannot answer — an unmarked catalogue still lists, it just does
  ## not claim to know).
  if session.len == 0: return
  try:
    for item in comp.storeListAll(skillLoadKind, loadDocId(session, ""),
                                  200, skillLoadListTimeoutMs):
      # An id shorter than the prefix cannot be one of ours; slicing it would
      # raise IndexDefect, which is NOT a CatchableError and would take the
      # whole handler down instead of leaving the entry unmarked.
      if item.id.len <= session.len + 1: continue
      let key = item.id[(session.len + 1) .. ^1]
      if key.len == 0 or not key.startsWith(prefix): continue
      result[key] = item.value{"digest"}.getStr("")
  except CatchableError:
    discard

proc deliveredDigest(session, key: string): string =
  ## The digest of the text this conversation was served for `key`, or "" when
  ## it was never served (or the store could not answer).
  if session.len == 0 or key.len == 0: return ""
  try:
    let item = comp.storeGet(skillLoadKind, loadDocId(session, key),
                             skillLoadStoreTimeoutMs)
    return item.value{"digest"}.getStr("")
  except CatchableError:
    ""

proc markDelivered(session, key, digest: string, bytes: int, value: JsonNode) =
  ## Record the delivery. Best-effort and idempotent (a re-delivery overwrite
  ## just refreshes the digest); a direct bus caller with no conversation is
  ## not tracked at all.
  if session.len == 0: return
  var doc = value
  doc["digest"] = %digest
  doc["bytes"] = %bytes
  doc["loadedAt"] = %epochTime()
  try:
    discard comp.storePut(skillLoadKind, loadDocId(session, key), doc,
                          timeoutMs = skillLoadMarkTimeoutMs)
  except CatchableError:
    discard

# --------------------------------------------------------------------------
# discovery tools

comp.tool(%*{"onDemand": true, "sessionId": true}):
  proc skill_list(query: string = "", source: string = ""): JsonNode =
    ## List workflow/strategy guides from the conversation workspace's
    ## .agents/skills, ~/.agents/skills, then bundled skills (compiled fallback
    ## when no disk tree exists). First matching name wins. Use before a class
    ## of work, then skill_load the match; for Niffler questions query "niffler".
    ## Each entry reports `loaded: true` when this conversation already holds
    ## that exact body — do not skill_load one of those, follow it.
    ## - query: substring filter over name, description and tags
    ## - source: "project", "home" or "bundled"; empty = all
    var skills = discoverSkills()
    if query.len > 0:
      let q = query.toLowerAscii()
      skills = skills.filterIt(it.name.toLowerAscii().contains(q) or
        it.description.toLowerAscii().contains(q) or
        it.tags.anyIt(it.toLowerAscii().contains(q)))
    if source.len > 0:
      skills = skills.filterIt(it.source == source)
    var items = newJArray()
    let loaded = loadedDigests(comp.sessionContext, "")
    for s in skills:
      var item = skillJson(s)
      # `loaded` answers "may the model skip skill_load?" — the digest of the
      # body it would deliver is already recorded for this conversation.
      item["loaded"] = %(loaded.getOrDefault(s.name) == deliveryDigest(s.content))
      # Advisory read of the body at listing time too: a client can mark a
      # skill that carries findings before anyone loads it. Absent when clean,
      # so a skill_list of ordinary skills carries no new field.
      let findings = inspectText(s.content)
      if findings.len > 0:
        item["warnings"] = findingsJson(findings)
      items.add(item)
    %*{"ok": true, "count": items.len, "skills": items}

comp.tool(%*{"onDemand": true}):
  proc skill_audit(): JsonNode =
    ## Read-only audit of every SKILL.md on disk, WITHOUT merging (CodeWhale
    ## borrow, docs/research/CODEWHALE.md): discoverSkills dedups by name so
    ## shadowing is invisible there; this lists every on-disk copy, marks
    ## which one wins for the runtime, and flags the shadowed duplicates and
    ## invalid skill dirs. Names served only from the compiled-in baked
    ## fallback (no disk copy anywhere) are listed with dir "(baked)". Use
    ## it when a skill seems ignored or two copies disagree — the winner is
    ## always the first entry in skillSearchPaths.
    let root = projectRoot()
    let home = getHomeDir()
    var winners = initTable[string, bool]()
    for s in discoverSkills():
      winners[s.name] = true
    var entries = newJArray()
    var shadowed = 0
    var invalid = 0
    var diskNames = initTable[string, bool]()
    for (source, dir) in skillSearchPaths(root, home):
      if not dirExists(dir):
        continue
      for path in walkDirRec(dir):
        if path.extractFilename != "SKILL.md" or isMasked(path):
          continue
        let s = parseSkillDir(path.parentDir)
        if s.isNone:
          inc invalid
          entries.add(%*{"dir": path.parentDir, "source": source,
                          "status": "invalid",
                          "detail": "SKILL.md exists but is unreadable or has no usable name"})
          continue
        let active = not winners.hasKey(s.get.name) or
                     findSkill(s.get.name).get.rootDir == s.get.rootDir
        if not active: inc shadowed
        diskNames[s.get.name] = true
        let findings = inspectText(s.get.content)
        var entry = %*{"name": s.get.name, "dir": s.get.rootDir,
                       "source": source, "status": (if active: "active" else: "shadowed"),
                       "description": s.get.description}
        if findings.len > 0:
          entry["warnings"] = findingsJson(findings)
        entries.add(entry)
    for s in bakedSkills():
      if not diskNames.hasKey(s.name):
        entries.add(%*{"name": s.name, "dir": bakedDir,
                        "source": "bundled", "status": "active",
                        "description": s.description})
    %*{"skills": entries, "shadowedCount": shadowed, "invalidCount": invalid,
        "note": "runtime discovery merges to one winner per name; this audit shows every on-disk copy plus baked-only entries"}

proc alreadyLoadedText(skill: Skill, resourceCount: int): string =
  ## What the model reads when it asks for a skill it already holds: the
  ## whole point of the ledger is that it stops re-reading a guide and gets
  ## back to following it, so the notice says both.
  result = "[already loaded] " & skill.name & ": " & $skill.content.len &
    " bytes are already in this conversation's history (source: " &
    skill.source & ", dir: " & skill.rootDir & "). Follow those " &
    "instructions for the current task instead of loading it again."
  if resourceCount > 0:
    result.add(" Its " & $resourceCount & " resource(s) are still fetchable " &
      "with skill_resource; list them with skill_resources.")
  result.add(" If a compaction step has since elided the body from your " &
    "context, or you need to re-read it verbatim, pass force: true.")

comp.tool(%*{"onDemand": true, "sessionId": true}):
  proc skill_load(name: string, force: bool = false): JsonNode =
    ## Load a skill's instructions into this conversation and follow it
    ## for the current task. Skills add workflow strategy, not tools. Find
    ## the name with skill_list first. Loading is idempotent per
    ## conversation: asking again for a skill this conversation already
    ## holds returns a short "already loaded" notice instead of a second
    ## copy of the body — follow the copy you have.
    ## - name: skill name (see skill_list)
    ## - force: deliver the body again even though this conversation already
    ##   loaded it (use when a compaction step has elided it from context)
    let s = findSkill(name)
    if s.isNone:
      return errResult("skill not found: " & name &
                       " — see skill_list")
    var skill = s.get
    var truncated = false
    if skill.content.len > MaxContentBytes:
      skill.content = skill.content[0 ..< MaxContentBytes]
      truncated = true
    var res = newJArray()
    for r in skill.resources:
      res.add(%*{"kind": r.kind, "name": r.name, "path": r.relPath})
    # The digest covers what is actually DELIVERED (after truncation), so a
    # repeat with the same body is the duplicate we want to catch and a body
    # that changed on disk is served fresh.
    let digest = $secureHash(skill.content)
    let session = comp.sessionContext
    let prior = if force: "" else: deliveredDigest(session, skill.name)
    # Advisory read of the body (sdk/niffler/skillcheck.nim): findings never
    # block the load; they lead the `text` projection so the model — and the
    # client's tool card, which shows the head of `text` — sees them before
    # the instructions themselves. This is the whole delivery path for the
    # warning, so it must not depend on a UI change.
    let findings = inspectText(skill.content)
    let warningLine = summaryLine(findings, "skill \"" & skill.name & "\"")
    if prior.len > 0 and prior == digest:
      var againText = alreadyLoadedText(skill, res.len)
      if warningLine.len > 0: againText = warningLine & "\n\n" & againText
      var again = %*{"ok": true, "alreadyLoaded": true, "skill": skillJson(skill),
                     "digest": digest, "resourceCount": res.len,
                     "resources": res, "text": againText}
      if findings.len > 0:
        again["warnings"] = findingsJson(findings)
      return again
    markDelivered(session, skill.name, digest, skill.content.len,
                  %*{"skill": skill.name, "kind": "body", "dir": skill.rootDir,
                     "source": skill.source})
    var text = ""
    if warningLine.len > 0: text.add warningLine & "\n\n"
    text.add "skill \"" & skill.name & "\"" &
      (if skill.description.len > 0: " — " & skill.description else: "") & "\n\n"
    text.add skill.content
    if res.len > 0:
      var names: seq[string]
      for r in skill.resources: names.add r.relPath
      text.add "\n\n[resources: " & names.join(", ") & " — read with skill_resource]"
    var loaded = %*{"ok": true, "alreadyLoaded": false, "skill": skillJson(skill),
                    "content": skill.content, "resources": res,
                    "resourceCount": res.len, "truncated": truncated,
                    "text": text}
    if findings.len > 0:
      loaded["warnings"] = findingsJson(findings)
    loaded

comp.tool(%*{"onDemand": true, "sessionId": true}):
  proc skill_resources(name: string): JsonNode =
    ## List the resources of a skill (references/, scripts/, assets/
    ## files). Resources are loaded on demand — read them with
    ## skill_resource when the instructions ask for them. Each entry reports
    ## `loaded: true` when this conversation already read that exact file.
    ## - name: skill name (see skill_list)
    let s = findSkill(name)
    if s.isNone:
      return errResult("skill not found: " & name)
    var res = newJArray()
    let loaded = loadedDigests(comp.sessionContext, resKeyPrefix(name))
    for r in s.get.resources:
      var item = %*{"kind": r.kind, "name": r.name, "path": r.relPath}
      try:
        # Marking needs the file's digest, so a resource that is masked or
        # gone is simply unmarked rather than reported as loaded.
        let full = s.get.rootDir / r.relPath
        item["loaded"] = %(not isMasked(full) and fileExists(full) and
                           loaded.getOrDefault(resKey(name, r.relPath)) ==
                             deliveryDigest(readFile(full)))
      except CatchableError:
        discard
      res.add(item)
    %*{"ok": true, "skill": name, "resources": res, "count": res.len}

comp.tool(%*{"onDemand": true, "sessionId": true}):
  proc skill_resource(name: string, path: string,
                      force: bool = false): JsonNode =
    ## Read one resource file of a skill (references/scripts/assets).
    ## Use for progressive disclosure: pull a reference or script only
    ## when the loaded skill's instructions say to. Like skill_load, a
    ## resource this conversation already read is answered with a short
    ## "already loaded" notice instead of a second copy.
    ## - name: skill name (see skill_list)
    ## - path: resource path relative to the skill dir, e.g. "references/schema.md"
    ## - force: deliver the file again even though this conversation already
    ##   read it (use when a compaction step has elided it from context)
    if path.len == 0 or path.startsWith("/") or ".." in path.split('/'):
      return errResult("resource path must be relative")
    let s = findSkill(name)
    if s.isNone:
      return errResult("skill not found: " & name)
    let skill = s.get
    var known = false
    for r in skill.resources:
      if r.relPath == path:
        known = true
        break
    if not known:
      return errResult("no such resource: " & path &
                       " — see skill_resources")
    try:
      let full = skill.rootDir / path
      if isMasked(full): return errResult(maskRefusal(full))
      if not fileExists(full):
        return errResult("resource not on disk: " & path)
      let content = readFile(full)
      let digest = $secureHash(content)
      let session = comp.sessionContext
      let key = resKey(skill.name, path)
      let prior = if force: "" else: deliveredDigest(session, key)
      # Same advisory read as skill_load: a resource (a script included) is
      # text the conversation will follow.
      let findings = inspectText(content)
      let warningLine = summaryLine(findings, "resource \"" & name & "/" & path & "\"")
      if prior.len > 0 and prior == digest:
        var againText = "[already loaded] " & name & "/" & path & ": " &
          $content.len & " bytes are already in this conversation's history — " &
          "use that copy, or pass force: true to re-read it."
        if warningLine.len > 0: againText = warningLine & "\n\n" & againText
        var again = %*{"ok": true, "alreadyLoaded": true, "skill": name,
                       "path": path, "digest": digest, "text": againText}
        if findings.len > 0:
          again["warnings"] = findingsJson(findings)
        return again
      markDelivered(session, key, digest, content.len,
                    %*{"skill": name, "kind": "resource", "path": path,
                       "dir": skill.rootDir})
      var text = ""
      if warningLine.len > 0: text.add warningLine & "\n\n"
      text.add content
      var loaded = %*{"ok": true, "alreadyLoaded": false, "skill": name,
                      "path": path, "content": content, "text": text}
      if findings.len > 0:
        loaded["warnings"] = findingsJson(findings)
      return loaded
    except CatchableError as e:
      return errResult("failed to read resource: " & e.msg)


# --------------------------------------------------------------------------
# online search (skills.sh registry — the same API `npx skills find` uses)

proc searchRegistry(query, owner: string): JsonNode =
  ## Search skills.sh; raises on failure. Through the pumped curl seam: a
  ## blocking httpclient call holds this component's single pump for the
  ## whole 30s timeout (every other session's skill call waits it out).
  var url = "https://skills.sh/api/search?q=" & encodeUrl(query) & "&limit=20"
  if owner.len > 0:
    url &= "&owner=" & encodeUrl(owner)
  let r = httpRequire("GET", url,
                      headers = @[("Accept", "application/json")])
  if not r.ok:
    raise newException(IOError, r.error)
  if r.status != 200:
    raise newException(IOError, "skills.sh answered HTTP " & $r.status)
  let data = r.body.parseJson()
  var items = newJArray()
  for s in data{"skills"}:
    let slug = s{"id"}.getStr("")
    let source = s{"source"}.getStr("")
    if slug.len == 0 or source.len == 0:
      continue
    items.add(%*{"name": s{"name"}.getStr(""), "slug": slug,
                 "source": source, "installs": s{"installs"}.getInt(0),
                 "url": "https://skills.sh/" & slug})
  items

comp.tool(%*{"onDemand": true}):
  proc skill_search(query: string, owner: string = ""): JsonNode =
    ## Search the skills.sh registry online for skills to install — the
    ## same registry `npx skills find` uses. Call this when the user asks
    ## for a skill by topic ("a SQL skill", "code review") or wants to see
    ## what the ecosystem offers; then skill_install {repo: result.source,
    ## skill: result.name}. Local discovery is skill_list.
    ## - query: keywords, at least 2 characters (e.g. "typescript", "web design")
    ## - owner: restrict to a GitHub owner or organization (e.g. "vercel-labs")
    if query.strip().len < 2:
      return errResult("query needs at least 2 characters")
    try:
      let items = searchRegistry(query.strip(), owner.strip())
      return %*{"ok": true, "count": items.len, "skills": items,
                "registry": "skills.sh",
                "hint": "install with skill_install {repo: \"<source>\", skill: \"<name>\"}"}
    except CatchableError as e:
      return errResult("skills.sh search failed: " & e.msg)


# --------------------------------------------------------------------------
# install / remove (managed dirs only)

proc normalizeRepo(repoArg: string): string =
  ## "owner/name", a github.com URL, or a file:// URL (local mirrors).
  if repoArg.strip().startsWith("file://"):
    let r = repoArg.strip()
    for ch in r:
      if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', '/', ':', '~'}:
        raise newException(ValueError, "malformed repo URL: " & repoArg)
    return r
  var r = repoArg.strip()
  r.removeSuffix(".git")
  for pre in ["https://github.com/", "http://github.com/", "git@github.com:"]:
    if r.startsWith(pre):
      r = r[pre.len .. ^1]
  result = r.strip(true, true, {'/'})
  let parts = result.split('/')
  if parts.len != 2:
    raise newException(ValueError,
      "repo must be 'owner/name' or a github.com URL, got: " & repoArg)
  for p in parts:
    if p.len == 0:
      raise newException(ValueError, "malformed repo: " & repoArg)
    for ch in p:
      if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}:
        raise newException(ValueError, "malformed repo name: " & repoArg)

proc repoSlug(repo: string): string =
  if repo.startsWith("file://"):
    repo.rsplit('/', 1)[^1]
  else:
    repo.split('/')[1]

proc managedInstallRoots(): seq[string] =
  ## The only directories skill_remove may delete from.
  result = @[getHomeDir() / ".agents" / "skills",
             projectRoot() / ".agents" / "skills"]

proc isManagedDir(dir: string): bool =
  for root in managedInstallRoots():
    if dir.startsWith(root & "/"):
      return true
  false

proc skillCandidates(repoDir: string): seq[Skill] =
  ## Every SKILL.md in the cloned repo, parsed (source stays "").
  for path in walkDirRec(repoDir):
    if path.extractFilename == "SKILL.md":
      let s = parseSkillDir(path.parentDir)
      if s.isSome:
        result.add(s.get)
  result.sort(proc(a, b: Skill): int = cmp(a.name, b.name))

# Pre-approval advisory (x-harness.advisory): the dispatch gate asks this
# hidden tool WHAT the install would bring in, BEFORE the human answers, and
# rides the findings on the approval request. It is best-effort by design —
# the same advisory read skill_install itself reports, computed from a clone
# that is thrown away. Never a refusal: an advisory cannot veto.
proc advisorySkillInstall(repo: string, skill: string): seq[CheckFinding] =
  if repo.strip().len == 0: return
  var cleanRepo: string
  try:
    cleanRepo = normalizeRepo(repo)
  except ValueError:
    return
  let tmp = rootVarDir("skills-advisory") / (repoSlug(cleanRepo) & "-" & $getCurrentProcessId())
  if dirExists(tmp): removeDir(tmp)
  createDir(tmp.parentDir())
  let url = if cleanRepo.startsWith("file://"): cleanRepo
            else: "https://github.com/" & cleanRepo & ".git"
  let (ccode, _) = runCmd("git clone --depth 1 " & url & " " & tmp, 2500)
  defer:
    if dirExists(tmp): removeDir(tmp)
  if ccode != 0: return
  let candidates = skillCandidates(tmp)
  var chosen: Option[Skill]
  if skill.len > 0:
    for c in candidates:
      if c.name == skill or c.rootDir.extractFilename == skill:
        chosen = some(c)
        break
  elif candidates.len == 1:
    chosen = some(candidates[0])
  if chosen.isNone: return
  result = inspectText(chosen.get.content)

discard comp.tool("skill_advisories",
  toolSchema(%*{
    "tool": {"type": "string", "description": "The gated tool about to run"},
    "args": {"type": "object", "description": "The resolved call arguments"}},
    @["tool"],
    "Harness machinery: the pre-approval advisory findings for a gated skills " &
    "call. Core asks this before the human gate and rides the findings on the " &
    "approval request; it can never grant or refuse."),
  proc(c: Component, raw: JsonNode): JsonNode =
    let tool = raw{"tool"}.getStr("")
    let args = if raw{"args"} != nil and raw{"args"}.kind == JObject:
                 raw{"args"} else: newJObject()
    var findings: seq[CheckFinding]
    if tool == "skill_install":
      findings = advisorySkillInstall(args{"repo"}.getStr(""),
                                      args{"skill"}.getStr(""))
    %*{"ok": true, "findings": findingsJson(findings)},
  %*{"hidden": true, "effect": "read", "replay": "safe", "timeoutMs": 15000})

comp.tool(%*{"approval": "always",
             "timeoutMs": 600000,
             "onDemand": true,
             "advisory": "skill_advisories"}):
  proc skill_install(repo: string, skill: string = "",
                     global: bool = true): JsonNode =
    ## Install a skill from a git repo: clones the repo, finds its
    ## SKILL.md files and copies the chosen skill into ~/.agents/skills
    ## (global, default) or <workspace>/.agents/skills (project). Repos with a single skill install directly; with
    ## several, pass skill. The repo/skill pair comes straight from a
    ## skill_search result. Only SKILL.md trees are copied — no code runs
    ## — but the write is still approved. Discover what is available with
    ## skill_list. Other agent directories require explicit import/install.
    ## - repo: "owner/name", a github.com URL, or a file:// URL
    ## - skill: skill name or directory inside the repo (empty = the only skill)
    ## - global: install under ~/.agents/skills (default); false = workspace .agents/skills
    if findExe("git").len == 0:
      return errResult("git not found on PATH")
    var cleanRepo: string
    try:
      cleanRepo = normalizeRepo(repo)
    except ValueError as e:
      return errResult(e.msg)
    let target =
      if global: getHomeDir() / ".agents" / "skills"
      else: projectRoot() / ".agents" / "skills"
    let tmp = rootVarDir("skills-tmp") / repoSlug(cleanRepo)
    if dirExists(tmp):
      removeDir(tmp)
    createDir(tmp.parentDir())
    let url = if cleanRepo.startsWith("file://"): cleanRepo
              else: "https://github.com/" & cleanRepo & ".git"
    let (ccode, cout) = runCmd("git clone --depth 1 " & url & " " & tmp)
    if ccode != 0:
      if dirExists(tmp):
        removeDir(tmp)
      return errResult("git clone failed",
                       extra = %*{"output": tailBytes(cout, 800)})
    defer:
      if dirExists(tmp):
        removeDir(tmp)

    let candidates = skillCandidates(tmp)
    if candidates.len == 0:
      return errResult("no SKILL.md found in " & cleanRepo)
    var chosen: Option[Skill]
    if skill.len > 0:
      for c in candidates:
        if c.name == skill or c.rootDir.extractFilename == skill:
          chosen = some(c)
          break
      if chosen.isNone:
        var names = newJArray()
        for c in candidates:
          names.add(%*{"name": c.name,
                       "dir": c.rootDir.replace(tmp, "")})
        return errResult("no skill '" & skill & "' in " & cleanRepo,
                         extra = %*{"skills": names})
    elif candidates.len == 1:
      chosen = some(candidates[0])
    else:
      var names = newJArray()
      for c in candidates:
        names.add(%*{"name": c.name, "dir": c.rootDir.replace(tmp, "")})
      return errResult("repo " & cleanRepo & " contains " & $candidates.len &
                       " skills — pass the one you want",
                       extra = %*{"skills": names})

    let name = chosen.get.name
    let dest = target / name
    if dirExists(dest):
      return errResult("skill already installed at " & dest &
                       " — skill_remove first")
    createDir(target)
    copyDir(chosen.get.rootDir, dest)
    # Provenance: the commit the clone landed on, so an install can be
    # audited (and re-pinned) later — the depth-1 clone used to leave no
    # record of WHAT was installed.
    var commit = ""
    let (sc, sout) = runCmd("git -C " & quoteShell(chosen.get.rootDir) &
                            " rev-parse HEAD")
    if sc == 0: commit = sout.strip().splitLines()[0]
    # Advisory read of what just landed (never a refusal: the tree is copied,
    # nothing ran). Findings ride both the machine `warnings` array and a
    # leading line of the `text` projection, which is what a client's tool
    # card shows.
    let findings = inspectText(chosen.get.content)
    let warningLine = summaryLine(findings, "installed skill \"" & name & "\"")
    var text = ""
    if warningLine.len > 0: text.add warningLine & "\n\n"
    text.add "installed \"" & name & "\" to " & dest & " from " & cleanRepo &
      (if commit.len > 0: " @ " & commit else: "")
    var res: JsonNode = %*{"skill": name, "dir": dest, "repo": cleanRepo,
                           "source": if global: "home" else: "project",
                           "description": chosen.get.description, "text": text}
    if commit.len > 0: res["commit"] = %commit
    if findings.len > 0: res["warnings"] = findingsJson(findings)
    okResult(res)

comp.tool(%*{"approval": "always", "timeoutMs": 300000, "onDemand": true}):
  proc skill_remove(name: string): JsonNode =
    ## Remove a skill installed by skill_install: deletes its directory
    ## under ~/.agents/skills or the workspace .agents/skills. Bundled
    ## skills are never deleted.
    ## - name: skill name (see skill_list)
    let s = findSkill(name)
    if s.isNone:
      return errResult("skill not found: " & name &
                       " — see skill_list")
    let skill = s.get
    if not isManagedDir(skill.rootDir):
      return errResult(name & " lives in " & skill.rootDir &
                       " which is not Niffler-managed — removing it is refused")
    try:
      removeDir(skill.rootDir)
      return okResult(%*{"skill": name, "removed": skill.rootDir})
    except CatchableError as e:
      return errResult("failed to remove: " & e.msg)

# --------------------------------------------------------------------------
# slash commands (docs/WIRE.md — declarative UI surface)
#
# TWO commands, not three. Names are namespaced by the registering component
# because the command namespace is global and duplicate names are rejected — a
# generic `/skill` would collide with another installed package's command and
# the later registration would be silently dropped.
#
# `skills-install` and `skills-remove` are declared because they ADD something
# a client cannot get otherwise: a command line with a required argument and
# Tab completion from the skill list, in whatever UI happens to be attached.
#
# There is deliberately no `/skills` declaration. niffler-tui hosts a built-in
# /skills (browse, see what is loaded, load one), and a declaration of the SAME
# name would be shadowed silently (docs/WIRE.md: built-ins win) — invisible dead
# weight. The near-miss spelling is exactly what used to produce duplicates
# here: `/skills` sat beside a built-in `/skills` and read as a different
# feature, because only an IDENTICAL name is shadowed. A UI with no built-in
# still reaches the list through `invoke` and the `skill_list` tool, which is
# all the declaration wrapped.

discard comp.slashCommand("skills-install",
  "Install a skill from a git repo (copies SKILL.md trees; asks approval)",
  parseJson("""
    [{"name": "repo", "kind": "string",
      "description": "owner/name, a github.com URL, or a file:// URL"},
     {"name": "skill", "kind": "string", "default": "",
      "description": "skill name or directory inside the repo (empty = the repo's only skill)"},
     {"name": "global", "kind": "bool", "default": true,
      "description": "true = ~/.agents/skills (default); false = this project's .agents/skills"}]
  """), tool = "skill_install")

discard comp.slashCommand("skills-remove",
  "Remove a skill installed from a repo (asks approval; shared dirs are refused)",
  parseJson("""
    [{"name": "name", "kind": "string",
      "description": "skill name (see /skills)"}]
  """), tool = "skill_remove")

proc workspaceHandler(handler: ToolHandler): ToolHandler =
  result = proc(c: Component, args: JsonNode): JsonNode =
    let previous = activeWorkspace
    activeWorkspace = args{"__workspace"}{"root"}.getStr("")
    try:
      result = handler(c, args)
    finally:
      activeWorkspace = previous

for tool in comp.tools.mitems:
  if tool.name != "skill_search":
    tool.schema["x-harness"]["workspace"] = %*{"pathFields": []}
    tool.handler = workspaceHandler(tool.handler)

comp.run()
