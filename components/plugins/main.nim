## plugins component — ecosystem discovery and install, as a bus service.
##
## Third-party components are distributed as plain git repos: one repo = one
## package = N components, described by a niffler.json manifest at the root
## ({"name", "version", "manifestVersion"?, "components":
##   [{"name", "lang", "main"?, "project"?, "build"?, "sources"?,
##     "env"?, "interactive"?}]}).
## Manifest v1 keeps the compact source form for backwards compatibility.
## Manifest v2 points builder at a real project: package.json/package-lock.json,
## go.mod/go.sum and .nimble/lockfiles remain the package's own dependency
## declaration, while the recipe only describes reproducible argv steps.
## Discovery is GitHub topic search (topic:niffler-component) — no registry.
## GitHub ANDs query words, so plugin_search retries a zero-hit multi-word
## query with fewer words (see the plugin_search docstring).
##
## Install: shallow clone into var/plugins/<repo>@<ref>/, then build every
## component from source through the builder component (the same path the
## agent uses for its own components — the harness already ships Nim/Go and
## builds its own extensions). Service components are core.spawned;
## interactive components are built for the user to start in a terminal.
## Go clones get an untracked go.work redirecting the SDK replace to this
## harness, so a manual `make` in var/plugins/<pkg>@<ref>/ builds too.
## Installed packages are
## recorded in the store (kind "plugin") so plugin_update and plugin_remove
## know their shape. var/ is disposable runtime state; the store record is
## what survives (docs/MANUAL.md).
##
## Requires: git and network access. The GitHub API is used unauthenticated
## (60 req/h/IP — plenty for discovery). Installs run arbitrary third-party
## code: install/update/remove carry x-harness.approval, and core's own
## spawn/remove gate fires per component on top.

import std/[json, os, sequtils, strutils, times, uri]
import niffler/sdk
import niffler/httpx
import versions

let comp = newComponent("plugins", "0.1.0", "Install, update, search and remove community component packages (GitHub topic niffler-component).")

const githubApi = "https://api.github.com"
const topic = "niffler-component"

proc root(): string = rootDir()

# --------------------------------------------------------------------------
# repo/ref plumbing

proc normalizeRepo(repoArg: string): string =
  ## Accepts "owner/name", github.com URLs (https or ssh) → "owner/name",
  ## or a "file:///path/to/repo" URL (local git repos — tests, mirrors).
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
  ## Directory slug for a repo: basename for file:// URLs, owner/name's
  ## name part for GitHub repos.
  if repo.startsWith("file://"):
    result = repo.rsplit('/', 1)[^1]
  else:
    result = repo.split('/')[1]

proc checkRef(r: string): string =
  result = r.strip()
  for ch in result:
    if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', '/'}:
      raise newException(ValueError, "malformed ref: " & r)

proc resolveTag(repo: string): string =
  ## Latest release tag; else the highest version tag — many component
  ## packages tag without publishing GitHub releases (gokr/niffler-tui),
  ## and without this fallback a tag-pinned install on such a repo could
  ## never move forward; else "" when the repo has neither (or the API is
  ## rate-limited).
  ##
  ## A fresh client per probe: a stale pooled connection (e.g. a 404 the
  ## server already closed — the normal answer for a release-less repo)
  ## would hang the next read on the same client.
  block releases:
    let r = httpGetJson(githubApi & "/repos/" & repo & "/releases/latest")
    if r.ok and r.status == 200:
      try:
        result = r.body.parseJson(){"tag_name"}.getStr("")
      except CatchableError:
        result = ""
  if result.len > 0: return
  block tags:
    let r = httpGetJson(githubApi & "/repos/" & repo & "/tags?per_page=100")
    if r.ok and r.status == 200:
      try:
        let list = r.body.parseJson()
        var names: seq[string]
        if list != nil and list.kind == JArray:
          for t in list:
            names.add(t{"name"}.getStr(""))
        result = latestVersionTag(names)
      except CatchableError:
        result = ""

proc defaultBranch(repo: string): string =
  let r = httpGetJson(githubApi & "/repos/" & repo)
  if r.ok and r.status == 200:
    try:
      result = r.body.parseJson(){"default_branch"}.getStr("main")
    except CatchableError:
      result = "main"
  else:
    result = "main"

# --------------------------------------------------------------------------
# store records (kind "plugin": id = package name)

proc pluginRecord(pkg: string): JsonNode =
  ## The stored install record, or nil when not installed or the store is
  ## unreachable (callers treat nil as "not installed" — fail closed).
  try:
    return comp.storeGet("plugin", pkg).value
  except CatchableError:
    discard
  return nil

proc saveRecord(pkg: string, value: JsonNode) =
  ## A refused put is exceptional (never silently dropped) — the raise
  ## surfaces as an error envelope to the install tool.
  discard comp.storePut("plugin", pkg, value)

proc dropRecord(pkg: string) =
  comp.storeDel("plugin", pkg)

proc recordCheckoutGone(rec: JsonNode): bool =
  ## True when the recorded checkout no longer exists: no update can repair
  ## such a record in place (nothing to pull or rebuild), only a fresh
  ## install can. Binaries are deliberately not consulted — a live checkout
  ## with missing/dirty artifacts is plugin_update's repair-build path.
  let dir = rec{"dir"}.getStr("")
  dir.len == 0 or not dirExists(dir)

proc pluginRecordsForRepo(repo: string): seq[JsonNode] =
  ## Install records are keyed by manifest name, which need not equal the
  ## repo basename ("testpkg" installed from "tplugrepo"), so match on the
  ## recorded repo instead of guessing the key. An unreachable store yields
  ## no records (fail closed, like pluginRecord); the install then fails
  ## later at its first store write.
  try:
    for item in comp.storeList("plugin", "", 1000, 10_000):
      let v = item.value
      if v != nil and v{"repo"}.getStr("") == repo: result.add(v)
  except CatchableError:
    discard

proc repoHead(dir: string): string =
  ## Return the checkout commit used to build an installed package.
  let r = runCmd("git -C " & quoteShell(dir) & " rev-parse HEAD", 15_000)
  if r.code == 0:
    return r.output.strip()
  ""

proc generatedPluginPath(path: string): bool =
  ## Ignore files generated by normal manual builds when checking whether the
  ## package source was edited locally.
  let p = path.replace('\\', '/')
  p == "go.work" or p == "go.work.sum" or p == "package-lock.json" or
    p == "yarn.lock" or p == "pnpm-lock.yaml" or
    p.startsWith("bin/") or p.startsWith("dist/") or
    p.startsWith("node_modules/") or p.startsWith("target/") or
    p.startsWith("nimcache/") or p.startsWith("build/")

proc repoHasSourceChanges(dir: string): bool =
  ## Detect tracked edits and meaningful untracked files in the clone. The
  ## generated go.work/build outputs are explicitly not source changes.
  let r = runCmd("git -C " & quoteShell(dir) &
                 " status --porcelain --untracked-files=all", 15_000)
  if r.code != 0: return true
  for line in r.output.splitLines():
    if line.len < 3: continue
    var path = line[3 .. ^1].strip()
    let arrow = path.rfind(" -> ")
    if arrow >= 0: path = path[arrow + 4 .. ^1].strip()
    if line[0 .. 1] == "??" and generatedPluginPath(path): continue
    return true
  false

proc artifactsNeedRebuild(rec: JsonNode, commit: string): bool =
  ## Old records have no builtCommit, so they get one repair build. Later
  ## no-op pulls remain cheap while still repairing missing binaries, runtime
  ## bundles, or locally edited package sources.
  if commit.len == 0 or rec{"builtCommit"}.getStr("") != commit:
    return true
  if repoHasSourceChanges(rec{"dir"}.getStr("")): return true
  let comps = rec{"components"}
  if comps == nil or comps.kind != JArray or comps.len == 0: return true
  for item in comps:
    let binary = item{"binary"}.getStr("")
    if binary.len == 0 or not fileExists(binary): return true
    let runtime = item{"runtime"}.getStr("")
    if runtime.len > 0 and not dirExists(runtime): return true
  false

# --------------------------------------------------------------------------
# install / update / remove internals

type
  ManifestComp = tuple[name, lang, main, project: string,
                       sources, env, defines: seq[string],
                       steps, artifact: JsonNode,
                       interactive: bool, manifestVersion: int]
  Manifest = tuple[name, version: string, manifestVersion: int,
                   comps: seq[ManifestComp]]

proc validManifestSourcePath(path: string): bool =
  if path.len == 0 or path.isAbsolute(): return false
  let parts = path.replace('\\', '/').split('/')
  not parts.anyIt(it.len == 0 or it == "." or it == "..")

proc validManifestProjectPath(path: string): bool =
  if path == ".": return true
  validManifestSourcePath(path)

proc readManifest(dir: string): Manifest =
  let path = dir / "niffler.json"
  if not fileExists(path):
    raise newException(ValueError,
      "no niffler.json in the repo root — is this a component package?")
  let m = readFile(path).parseJson()
  result.name = m{"name"}.getStr("")
  result.version = m{"version"}.getStr("")
  result.manifestVersion = m{"manifestVersion"}.getInt(1)
  if result.manifestVersion notin [1, 2]:
    raise newException(ValueError, "niffler.json: manifestVersion must be 1 or 2")
  if result.name.len == 0:
    raise newException(ValueError, "niffler.json has no 'name'")
  let comps = m{"components"}
  if comps == nil:
    raise newException(ValueError, "niffler.json has no 'components' array")
  for e in comps:
    var mc: ManifestComp
    mc.name = e{"name"}.getStr("")
    mc.lang = e{"lang"}.getStr(e{"language"}.getStr("")).toLowerAscii()
    if mc.lang == "typescript": mc.lang = "ts"
    mc.main = e{"main"}.getStr("")
    mc.project = e{"project"}.getStr(".")
    mc.steps = nil
    mc.artifact = nil
    mc.manifestVersion = result.manifestVersion
    if result.manifestVersion == 1:
      if not validManifestSourcePath(mc.main):
        raise newException(ValueError,
          "niffler.json: invalid component main path '" & mc.main & "'")
    else:
      if mc.main.len > 0 or not validManifestProjectPath(mc.project):
        raise newException(ValueError,
          "niffler.json: v2 components use a safe project path, not main")
      let build = e{"build"}
      if build == nil or build.kind != JObject or
         build{"steps"} == nil or build{"artifact"} == nil or
         build{"steps"}.kind != JArray or build{"artifact"}.kind != JObject:
        raise newException(ValueError,
          "niffler.json: v2 component needs build.steps and build.artifact")
      mc.steps = build{"steps"}
      mc.artifact = build{"artifact"}
      let runner = mc.artifact{"runner"}.getStr("").toLowerAscii()
      let artifactPath = mc.artifact{"path"}.getStr("")
      if not validManifestSourcePath(artifactPath) or
         runner notin ["executable", "node"]:
        raise newException(ValueError,
          "niffler.json: v2 artifact needs a safe path and runner")
    mc.interactive = e{"interactive"}.getBool(false)
    mc.sources = @[]
    let sourcesArr = e{"sources"}
    if sourcesArr != nil:
      if result.manifestVersion != 1 or mc.lang != "go" or
         sourcesArr.kind != JArray:
        raise newException(ValueError,
          "niffler.json: sources must be an array on a Go component")
      let mainDir = mc.main.splitFile().dir
      for sourceNode in sourcesArr:
        let source = sourceNode.getStr("")
        if not validManifestSourcePath(source) or
           source.splitFile().dir != mainDir or
           not source.endsWith(".go") or source.endsWith("_test.go"):
          raise newException(ValueError,
            "niffler.json: invalid same-package Go source '" & source & "'")
        if source == mc.main or source in mc.sources:
          raise newException(ValueError,
            "niffler.json: duplicate Go source '" & source & "'")
        mc.sources.add(source)
    mc.env = @[]
    let envArr = e{"env"}
    if envArr != nil:
      for en in envArr:
        mc.env.add(en.getStr(""))
    mc.defines = @[]
    let definesArr = e{"defines"}
    if definesArr != nil:
      if result.manifestVersion != 1 or definesArr.kind != JArray:
        raise newException(ValueError,
          "niffler.json: defines must be an array on " & mc.name)
      for dn in definesArr:
        mc.defines.add(dn.getStr(""))
    if mc.name.len == 0 or
       (result.manifestVersion == 1 and mc.main.len == 0):
      raise newException(ValueError,
        "niffler.json component entry needs name and (for v1) main")
    if mc.lang notin ["nim", "go", "ts"]:
      raise newException(ValueError,
        "niffler.json: unsupported lang '" & mc.lang & "' for " & mc.name)
    if result.manifestVersion == 1:
      if not fileExists(dir / mc.main) or symlinkExists(dir / mc.main):
        raise newException(ValueError,
          "niffler.json: " & mc.main & " not found or is a symlink for component " & mc.name)
    elif not dirExists(dir / mc.project) or symlinkExists(dir / mc.project):
      raise newException(ValueError,
        "niffler.json: project " & mc.project &
        " not found or is a symlink for component " & mc.name)
    for source in mc.sources:
      if not fileExists(dir / source) or symlinkExists(dir / source):
        raise newException(ValueError,
          "niffler.json: " & source & " not found or is a symlink for component " & mc.name)
    result.comps.add(mc)
  if result.comps.len == 0:
    raise newException(ValueError, "niffler.json lists no components")

proc spawnComponent(mc: ManifestComp, binary: string): JsonNode =
  try:
    discard comp.request("core", "spawn",
                         %*{"name": mc.name, "binary": binary}, 360_000)
    return %*{"name": mc.name, "binary": binary, "spawned": true}
  except CatchableError as e:
    return %*{"name": mc.name, "binary": binary, "spawned": false,
              "error": e.msg}

proc buildComp(mc: ManifestComp, dest, binDir: string): JsonNode =
  ## Build only. Spawning is deliberately a second phase so an update can
  ## compile every replacement before it stops the currently running package.
  createDir(binDir)
  try:
    var r: JsonNode
    if mc.manifestVersion == 2:
      let buildArgs = %*{"lang": mc.lang, "name": mc.name,
                         "sourceRoot": absolutePath(dest),
                         "project": mc.project, "steps": mc.steps,
                         "artifact": mc.artifact, "publish": false}
      r = comp.request("builder", "build_package", buildArgs, 600_000)
    else:
      var buildArgs = %*{"lang": mc.lang, "name": mc.name,
                         "source": readFile(dest / mc.main)}
      if mc.defines.len > 0:
        buildArgs["defines"] = %mc.defines
      if mc.sources.len > 0:
        var files = newJObject()
        for source in mc.sources:
          files[source.extractFilename()] = %readFile(dest / source)
        buildArgs["files"] = files
      r = comp.request("builder", "build", buildArgs, 320_000)
    if not r{"ok"}.getBool(false):
      result = %*{"ok": false, "name": mc.name, "spawned": false,
                  "error": "build failed: " & tailBytes(r{"error"}.getStr("?"), 400)}
      if r{"log"} != nil: result["log"] = r{"log"}
      return
    result = %*{"ok": true, "name": mc.name, "binary":
                absolutePath(r{"binary"}.getStr(binDir / mc.name)),
                "built": "source", "spawned": false}
    if r{"runtime"} != nil: result["runtime"] = r{"runtime"}
    if r{"runner"} != nil: result["runner"] = r{"runner"}
    if r{"staged"} != nil: result["staged"] = r{"staged"}
    if mc.env.len > 0: result["env"] = %mc.env
    if r{"log"} != nil: result["log"] = r{"log"}
  except CatchableError as e:
    result = %*{"ok": false, "name": mc.name, "spawned": false,
                "error": "build failed: " & e.msg}

proc spawnBuilt(mc: ManifestComp, built: JsonNode): JsonNode =
  result = built
  if not built{"ok"}.getBool(false): return
  if mc.interactive:
    result["interactive"] = %true
    result["spawned"] = %false
    return
  let spawned = spawnComponent(mc, built{"binary"}.getStr(""))
  result["spawned"] = %spawned{"spawned"}.getBool(false)
  if spawned{"error"} != nil: result["error"] = spawned{"error"}

proc buildComponents(mf: Manifest, dest, binDir: string):
    tuple[items: JsonNode, ok: bool] =
  result.items = newJArray()
  result.ok = true
  for mc in mf.comps:
    let built = buildComp(mc, dest, binDir)
    result.items.add(built)
    if not built{"ok"}.getBool(false): result.ok = false

proc spawnComponents(mf: Manifest, built: JsonNode): JsonNode =
  result = newJArray()
  for i, mc in mf.comps:
    result.add(spawnBuilt(mc, built[i]))

proc cleanupBuilt(items: JsonNode) =
  ## Remove v2 candidates and runtime bundles when a later package component
  ## fails to build. Published v1 binaries and an installed package's live
  ## artifacts are never touched here.
  if items == nil: return
  for item in items:
    if not item{"ok"}.getBool(false): continue
    if item{"staged"}.getBool(false):
      let binary = item{"binary"}.getStr("")
      let runtime = item{"runtime"}.getStr("")
      try:
        if binary.len > 0 and fileExists(binary): removeFile(binary)
        if runtime.len > 0 and dirExists(runtime): removeDir(runtime)
      except CatchableError:
        discard

proc publishBuilt(mf: Manifest, built: JsonNode): bool =
  ## Publish all v2 candidates only after every recipe in the package passed.
  ## The candidate and final binary live on the same filesystem, so each
  ## replacement is one rename and the old running process keeps its mapped
  ## executable. Node bundles are already versioned and need no rename.
  try:
    for item in built:
      if item{"staged"}.getBool(false) and
         not fileExists(item{"binary"}.getStr("")):
        return false
    for i, mc in mf.comps:
      let item = built[i]
      if not item{"staged"}.getBool(false): continue
      let candidate = item{"binary"}.getStr("")
      let final = absolutePath(root() / "var" / "bin" / mc.name)
      if fileExists(final): removeFile(final)
      moveFile(candidate, final)
      item["binary"] = %final
      item["staged"] = %false
    true
  except CatchableError:
    false

proc writeGoWork(dest: string, mf: Manifest) =
  ## Untracked go.work in a clone that redirects the repo's sibling-checkout
  ## SDK replace (`replace niffler.dev/sdk => ../niffler/sdk/go`) to this
  ## harness's sdk/go, so a manual `make` in the plugin directory builds
  ## out of the box. go.mod itself is left untouched — a dirty tracked file
  ## would break the next `git pull --ff-only` in plugin_update. Repos with
  ## their own committed go.work are left alone.
  let work = dest / "go.work"
  if fileExists(work): return
  var modDirs: seq[string]
  for path in walkDirRec(dest):
    if "/.git/" in path: continue
    if path.endsWith("/go.mod"):
      modDirs.add(path.parentDir())
  if modDirs.len == 0: return  # no Go modules — nothing to redirect
  # Use-list = the modules this package's manifest actually builds, so a
  # broken/unrelated nested module cannot poison workspace builds. Fall
  # back to the root module when no Go source matches.
  var use: seq[string]
  for d in modDirs:
    for mc in mf.comps:
      if mc.lang != "go": continue
      var inModule = false
      for src in mc.sources & @[mc.main]:
        let p = dest / src
        if p == d or p.startsWith(d & "/"): inModule = true
      if inModule:
        use.add(d)
        break
  if use.len == 0 and (dest / "go.mod") in modDirs:
    use.add(dest)
  if use.len == 0: return
  # Mirror the module's own go directive (patch versions included) so the
  # workspace never out-requires the installed toolchain.
  var goLine = ""
  for d in use:
    for line in lines(d / "go.mod"):
      let l = line.strip()
      if l.startsWith("go "):
        goLine = l
        break
    if goLine.len > 0: break
  if goLine.len == 0: goLine = "go 1.24"
  var content = goLine & "\n\n"
  for d in use:
    let rel = relativePath(d, dest).replace('\\', '/')
    content.add("use " & (if rel == ".": "." else: "./" & rel) & "\n")
  content.add("\nreplace niffler.dev/sdk => \"" & root() / "sdk" / "go" & "\"\n")
  writeFile(work, content)

proc cleanupRuntimes(rec: JsonNode)
proc removeComps(rec: JsonNode): JsonNode

proc rebuildPackage(rec: JsonNode, branch, commit: string,
                    sourceUpdated: bool): JsonNode =
  ## Build a package at its current checkout and replace supervised services
  ## only after every component builds. This is also the repair path for an
  ## old install record or a missing interactive binary when git pull is a
  ## no-op.
  let dest = rec{"dir"}.getStr("")
  if dest.len == 0 or not dirExists(dest):
    return errResult("package directory missing: " & dest)
  if commit.len == 0:
    return errResult("cannot record the package checkout commit")
  var mf: Manifest
  try:
    mf = readManifest(dest)
  except CatchableError as e:
    return errResult("manifest invalid; existing components remain running: " & e.msg)
  if mf.manifestVersion == 1: writeGoWork(dest, mf)
  let built = buildComponents(mf, dest, root() / "var" / "bin")
  if not built.ok:
    cleanupBuilt(built.items)
    return errResult(
      (if sourceUpdated: "pulled new commits but build failed; old components remain running"
       else: "installed artifacts are stale and rebuild failed; old components remain running"),
      extra = %*{"components": built.items, "commit": commit})
  if not publishBuilt(mf, built.items):
    cleanupBuilt(built.items)
    return errResult(
      (if sourceUpdated: "pulled new commits but publish failed; old components remain running"
       else: "installed artifacts are stale and publish failed; old components remain running"),
      extra = %*{"components": built.items, "commit": commit})
  let removed = removeComps(rec)
  cleanupRuntimes(rec)
  let components = spawnComponents(mf, built.items)
  var installed = 0
  for st in components:
    if st{"spawned"}.getBool(false) or st{"interactive"}.getBool(false):
      inc installed
  if installed == 0:
    return errResult("no component could be rebuilt",
                     extra = %*{"components": components, "removed": removed,
                                "commit": commit})
  saveRecord(mf.name, %*{"name": mf.name,
                         "repo": rec{"repo"}.getStr(""),
                         "ref": branch, "dir": dest, "version": mf.version,
                         "manifestVersion": mf.manifestVersion,
                         "builtCommit": commit, "components": components,
                         "addedAt": rec{"addedAt"}.getFloat(epochTime())})
  result = okResult(%*{"package": mf.name, "repo": rec{"repo"}.getStr(""),
                       "ref": branch, "commit": commit,
                       "updated": sourceUpdated, "rebuilt": true,
                       "repaired": not sourceUpdated,
                       "components": components, "removed": removed})

proc doInstall(repo, refArg: string, replacing: JsonNode = nil): JsonNode =
  ## Resolve ref (latest release tag, else default branch — skipped for
  ## local file:// repos, which clone HEAD), clone, then build each
  ## component, spawn service components and persist the record. Interactive
  ## components are installed binaries that the user starts in a terminal.
  let local = repo.startsWith("file://")
  var refTag = checkRef(refArg)
  if refTag.len == 0 and not local:
    refTag = resolveTag(repo)
  if refTag.len == 0 and not local:
    refTag = defaultBranch(repo)
  let slug = repoSlug(repo)
  let pkgSlug = slug & "@" & (if refTag.len > 0: refTag else: "head")
  let dest = root() / "var" / "plugins" / pkgSlug
  if dirExists(dest):
    # a leftover clone from a failed/aborted install is stale when no
    # record exists for its manifest name — clear it and start fresh
    var oldName = ""
    try:
      let oldMf = readManifest(dest)
      oldName = oldMf.name
    except CatchableError:
      discard
    if oldName.len > 0 and pluginRecord(oldName) != nil:
      return errResult("already installed: " & oldName &
                       " — use plugin_update, or plugin_remove first")
    removeDir(dest)
  createDir(dest.parentDir())
  # NIF_GIT_MIRROR rewrites the clone host (e.g. a CNB/Gitee mirror) for
  # networks where github.com cloning is throttled; API/search stay on
  # GitHub, which is usually still reachable.
  let mirror = getEnv("NIF_GIT_MIRROR").strip(chars = {'/', ' '})
  let url =
    if local: repo
    elif mirror.len > 0: mirror & "/" & repo & ".git"
    else: "https://github.com/" & repo & ".git"
  let (ccode, cout) = if refTag.len > 0:
    runCmd("git clone --depth 1 --branch " & refTag & " " & url & " " & dest)
  else:
    runCmd("git clone --depth 1 " & url & " " & dest)
  if ccode != 0:
    if dirExists(dest): removeDir(dest)
    return errResult("git clone failed", extra = %*{"output": tailBytes(cout, 800)})

  let mf = readManifest(dest)
  if mf.manifestVersion == 1: writeGoWork(dest, mf)
  let binDir = root() / "var" / "bin"
  let built = buildComponents(mf, dest, binDir)
  if not built.ok:
    cleanupBuilt(built.items)
    removeDir(dest)
    return errResult("package build failed; no components were stopped",
                     extra = %*{"components": built.items})
  if not publishBuilt(mf, built.items):
    cleanupBuilt(built.items)
    removeDir(dest)
    return errResult("package publish failed; no components were stopped",
                     extra = %*{"components": built.items})

  # An update has now proved that every replacement builds. Only this point
  # is allowed to stop the old package; a failed recipe leaves it running.
  var removed = newJArray()
  if replacing != nil:
    removed = removeComps(replacing)
    cleanupRuntimes(replacing)
  let components = spawnComponents(mf, built.items)
  var installed = 0
  for st in components:
    if st{"spawned"}.getBool(false) or st{"interactive"}.getBool(false):
      inc installed
  if installed == 0:
    removeDir(dest)
    return errResult("no component could be installed",
                     extra = %*{"components": components, "removed": removed})

  let builtCommit = repoHead(dest)
  saveRecord(mf.name, %*{"name": mf.name, "repo": repo, "ref": refTag,
                         "dir": dest, "version": mf.version,
                         "manifestVersion": mf.manifestVersion,
                         "builtCommit": builtCommit,
                         "components": components, "addedAt": epochTime()})
  result = okResult(%*{"package": mf.name, "repo": repo, "ref": refTag,
                       "dir": dest, "components": components,
                       "removed": removed})

proc cleanupRuntimes(rec: JsonNode) =
  ## Runtime bundles are versioned, so an update can leave the old Node
  ## process alive while the new one is built and published. Remove the old
  ## bundle only after core.remove has drained that process.
  let comps = rec{"components"}
  if comps == nil: return
  for e in comps:
    let runtime = e{"runtime"}.getStr("")
    try:
      if runtime.len > 0 and dirExists(runtime): removeDir(runtime)
    except CatchableError:
      discard

proc cleanupArtifacts(rec: JsonNode) =
  ## The supervisor owns processes, while plugins owns the published build
  ## artifacts. Remove them only after core.remove.
  let comps = rec{"components"}
  if comps == nil: return
  cleanupRuntimes(rec)
  for e in comps:
    let binary = e{"binary"}.getStr("")
    try:
      if binary.len > 0 and fileExists(binary): removeFile(binary)
    except CatchableError:
      discard

proc removeComps(rec: JsonNode): JsonNode =
  ## core.remove every recorded component; tolerate individual failures.
  result = newJArray()
  let comps = rec{"components"}
  if comps == nil: return result
  for e in comps:
    let name = e{"name"}.getStr("")
    if name.len == 0: continue
    if e{"interactive"}.getBool(false):
      result.add(%*{"name": name, "removed": true, "interactive": true,
                    "note": "not supervised; stop any running terminal client manually"})
      continue
    try:
      discard comp.request("core", "remove", %*{"name": name}, 360_000)
      result.add(%*{"name": name, "removed": true})
    except CatchableError as err:
      result.add(%*{"name": name, "removed": false, "error": err.msg})

proc doUpdateBranch(pkg: string, rec: JsonNode): JsonNode =
  ## In-place update for a package pinned to a branch rather than a release
  ## tag. A no-op pull stays cheap only when the checkout and its recorded
  ## artifacts are current; old records and missing/dirty artifacts take the
  ## repair build path.
  let dest = rec{"dir"}.getStr("")
  var branch = rec{"ref"}.getStr("")
  if dest.len == 0 or not dirExists(dest):
    return errResult("package directory missing: " & dest)
  if branch.len == 0:
    let (bcode, bout) = runCmd("git -C " & quoteShell(dest) &
                               " rev-parse --abbrev-ref HEAD")
    if bcode != 0:
      return errResult("git rev-parse failed", extra = %*{"output": tailBytes(bout, 800)})
    branch = bout.strip()
    if branch.len == 0 or branch == "HEAD":
      return errResult("clone is in detached-HEAD state — reinstall instead")
  let before = repoHead(dest)
  if before.len == 0:
    return errResult("git rev-parse failed")
  let (pcode, pout) = runCmd(
    "git -C " & quoteShell(dest) & " pull --ff-only origin " & branch, 60_000)
  if pcode != 0:
    return errResult("git pull failed", extra = %*{"output": tailBytes(pout, 800)})
  let after = repoHead(dest)
  if after.len == 0:
    return errResult("git rev-parse failed after pull")
  let needsRepair = artifactsNeedRebuild(rec, after)
  if after == before and not needsRepair:
    if branch != rec{"ref"}.getStr(""):
      try:
        let mf = readManifest(dest)
        if mf.manifestVersion == 1: writeGoWork(dest, mf)
        saveRecord(mf.name, %*{"name": mf.name, "repo": rec{"repo"}.getStr(""),
                               "ref": branch, "dir": dest, "version": mf.version,
                               "manifestVersion": mf.manifestVersion,
                               "builtCommit": after,
                               "components": rec{"components"},
                               "addedAt": rec{"addedAt"}.getFloat(epochTime())})
      except CatchableError:
        discard
    else:
      try:
        let mf = readManifest(dest)
        if mf.manifestVersion == 1: writeGoWork(dest, mf)
      except CatchableError:
        discard
    return okResult(%*{"updated": false, "rebuilt": false,
                       "ref": branch, "commit": after})
  return rebuildPackage(rec, branch, after, sourceUpdated = after != before)

proc pinsTag(rec: JsonNode): bool =
  ## Does the record's ref name a tag in the install's clone? "Move the pin
  ## to the newer release" only makes sense from tag to tag: a branch pin
  ## (the user asked to track main) must keep following that branch — main
  ## is routinely ahead of the newest release, so repointing it at a tag
  ## would silently *downgrade* the install.
  let dest = rec{"dir"}.getStr("")
  let refName = rec{"ref"}.getStr("")
  if dest.len == 0 or refName.len == 0 or not dirExists(dest): return false
  let (code, _) = runCmd("git -C " & quoteShell(dest) &
                         " rev-parse --verify -q " &
                         quoteShell("refs/tags/" & refName))
  code == 0

proc toPkgs(items: JsonNode): JsonNode =
  ## GitHub search "items" -> compact package list (repo, description,
  ## stars, url) for plugin_search.
  result = newJArray()
  if items == nil: return
  for item in items:
    result.add(%*{"repo": item{"full_name"}.getStr(""),
                  "description": item{"description"}.getStr(""),
                  "stars": item{"stargazers_count"}.getInt(0),
                  "url": item{"html_url"}.getStr("")})

# --------------------------------------------------------------------------
# tools

comp.tool(%*{"onDemand": true}):
  proc plugin_search(query: string = ""): JsonNode =
    ## Search GitHub for installable Niffler component packages. The
    ## community publishes them as repos tagged with the topic
    ## "niffler-component", so this needs no registry. Use this when the
    ## user asks what extra capabilities exist, then present the results
    ## and let the user pick before calling plugin_install.
    ## - query: Keywords to narrow the search (e.g. "weather"); empty lists all known packages
    ##
    ## Matching is GitHub's, not ours: space-separated words are ANDed
    ## against each repo's name, description and topics, so "stock price
    ## quote" matches only repos containing ALL three words — one fluffy
    ## word zeroes the result set. Prefer 1-3 broad keywords or synonyms
    ## ("stocks" beats "stock price quote"). A multi-word query with zero
    ## hits is retried automatically: last word dropped repeatedly, then
    ## each word alone (first query with hits wins). The response lists
    ## every query tried in "attempts", the winning one in "query", and
    ## sets "note" when results come from a relaxed query.
    const maxCalls = 6    # stay clear of GitHub's 10 searches/min (anon)

    var calls = 0
    var tried: seq[JsonNode] = @[]  # one entry per query actually sent
    var items: JsonNode             # search "items" of the first query with hits
    var hitQuery = ""               # the query that produced them
    var apiErr = ""                 # first transport/API error, if any

    proc doSearch(terms: seq[string]): int =
      ## One GitHub call: returns its total_count (-1 on error), records
      ## the attempt, and captures the first query that returns hits.
      inc calls
      let q = "topic:" & topic &
              (if terms.len > 0: " " & terms.join(" ") else: "")
      # A GitHub search: through the pumped curl seam so a slow (or
      # rate-limited) lookup cannot hold every other session's call to this
      # component for its 30s timeout.
      let r = httpGetJson(githubApi & "/search/repositories?q=" &
                          encodeUrl(q) & "&per_page=20&sort=stars")
      if not r.ok:
        apiErr = r.error
        tried.add(%*{"query": q, "error": r.error})
        return -1
      try:
        let resp = r.body.parseJson()
        let n = resp{"total_count"}.getInt(0)
        tried.add(%*{"query": q, "results": n})
        if n > 0 and items == nil:
          items = resp{"items"}
          hitQuery = q
        return n
      except CatchableError as e:
        apiErr = e.msg
        tried.add(%*{"query": q, "error": e.msg})
        return -1

    let words = query.strip().splitWhitespace()
    let fullQuery = "topic:" & topic &
                    (if words.len > 0: " " & words.join(" ") else: "")

    if words.len <= 1:
      discard doSearch(words)
    else:
      # AND semantics mean each extra word can only shrink the set: drop
      # the last word and retry until one word remains or something hits.
      var w = words
      var count = doSearch(w)
      while count == 0 and w.len > 1 and calls < maxCalls and apiErr.len == 0:
        w = w[0 ..< w.high]
        count = doSearch(w)
      # Still nothing: the key word may sit mid-sentence ("weather berlin"
      # would stop at generic "weather" matches above). Sweep single words,
      # skipping the one already tried alone as the final prefix.
      if count == 0 and apiErr.len == 0:
        for term in words:
          if calls >= maxCalls or apiErr.len > 0: break
          if w.len == 1 and w[0] == term: continue
          if doSearch(@[term]) > 0: break

    if items == nil:
      var err = "no packages found"
      if apiErr.len > 0:
        err = "GitHub search failed: " & apiErr
      return errResult(err, extra = %*{"attempts": tried})

    var res = okResult(%*{"packages": toPkgs(items),
                          "query": hitQuery, "attempts": tried,
                          "hint": "install with plugin_install {repo: \"owner/name\"}"})
    if hitQuery != fullQuery:
      res["note"] = %("GitHub ANDs all query words against name, description and topics; '" &
        fullQuery & "' matched 0 results, so these come from the relaxed query in 'query'")
    return res


comp.tool(%*{"onDemand": true}):
  proc plugin_installed(): JsonNode =
    ## List the third-party component packages installed on this harness
    ## (name, repo, pinned ref, current checkout commit, and the components
    ## each provides). Use this to answer "what plugins do we have?" and to
    ## find the package name for plugin_update / plugin_remove.
    var pkgs = newJArray()
    for item in comp.storeList("plugin", "", 100, 10_000):
      # Store records carry no commit field: derive it from the checkout
      # at read time so /status and other clients get truthful provenance
      # without requiring a reinstall or a store migration.
      var value = item.value
      let dir = value{"dir"}.getStr("")
      if dir.len > 0 and dirExists(dir):
        let rev = runCmd("git -C " & quoteShell(dir) & " rev-parse HEAD", 15_000)
        if rev.code == 0 and rev.output.strip().len > 0:
          value["commit"] = %rev.output.strip()
      pkgs.add(value)
    return okResult(%*{"packages": pkgs})


comp.tool(%*{"approval": "always", "timeoutMs": 600000, "onDemand": true,
             "writes": {"harness": ["var/plugins", "var/bin"]}}):
  proc plugin_install(repo: string, version: string = ""): JsonNode =
    ## Install a community component package from GitHub: clones the repo
    ## into var/plugins (pinned to version, else the latest release tag,
    ## else the highest version tag, else the default branch), compiles
    ## every component from source via the builder component, then spawns
    ## each service component — every spawn asks the human for separate
    ## approval. Manifest components with interactive:true are built but not
    ## spawned; the user starts their binary in a terminal. Discover packages
    ## with plugin_search first whenever possible; installs run third-party
    ## code on this machine (source builds, so exactly the published code).
    ## - repo: "owner/name" or a github.com URL, e.g. "gokr/niffler-weather"
    ## - version: Git tag or branch to install (empty = latest release, else default branch)
    ## A record whose checkout is gone can never be repaired in place, so
    ## the install drops it — stopping its supervised components first —
    ## and proceeds fresh; no plugin_remove round-trip needed.
    if findExe("git").len == 0:
      return errResult("git not found on PATH")
    let cleanRepo = normalizeRepo(repo)
    for rec in pluginRecordsForRepo(cleanRepo):
      if not recordCheckoutGone(rec):
        return errResult("already installed: " & rec{"name"}.getStr("") &
                         " — use plugin_update for a newer version, or plugin_remove first")
      # stale record: stop its components, remove the dead artifacts and
      # record, then fall through to a fresh install
      let name = rec{"name"}.getStr("")
      echo "plugin_install: stale record for " & name &
           " (checkout gone) — reinstalling from scratch"
      discard removeComps(rec)
      cleanupArtifacts(rec)
      try:
        dropRecord(name)
      except CatchableError:
        discard
    let r = doInstall(cleanRepo, version)
    if not r{"ok"}.getBool(false): return r
    r["note"] = %"service components restart on harness boot; interactive components must be started manually"
    return r


comp.tool(%*{"approval": "always", "timeoutMs": 600000, "onDemand": true,
             "writes": {"harness": ["var/plugins", "var/bin"]}}):
  proc plugin_update(package: string): JsonNode =
    ## Update an installed package. When a tag-pinned install has a newer
    ## release tag — or, on a repo that publishes no releases, a newer
    ## version tag — the pin moves to it: the current components are removed
    ## and reinstalled fresh at the new tag (each service removal and spawn
    ## asks the human for approval). A branch pin (or a refless file://
    ## install) instead follows its branch in place, in-place
    ## `git pull --ff-only` on the existing clone, and only rebuilds
    ## components when the pull actually moved HEAD; a no-op pull is
    ## reported without touching any component. Local file:// installs are
    ## the same branch case with the branch read from the clone itself (they
    ## never record a ref).
    ## Interactive components are rebuilt but not started.
    ## Reports updated:false when there was nothing new (latest release
    ## already pinned, or the branch pull was a no-op).
    ## A BRANCH pin never graduates to a release here, on purpose: a branch
    ## install was asked to track that branch, and main is routinely ahead of
    ## the newest release, so repointing it at a tag would silently downgrade
    ## the install. To adopt a release from a branch install, remove and
    ## reinstall it pinned: plugin_remove, then
    ## plugin_install {repo, version: "vX.Y.Z"} (the install refuses while a
    ## record exists, so the remove is required).
    ## A record whose checkout is gone cannot be updated in place: its
    ## supervised components are stopped, the dead artifacts and record
    ## dropped, and the package reinstalled from scratch.
    ## - package: Installed package name (see plugin_installed)
    let rec = pluginRecord(package)
    if rec == nil:
      return errResult("package not installed: " & package &
                       " — see plugin_installed")
    let repo = rec{"repo"}.getStr("")
    if repo.len == 0:
      return errResult("record for " & package &
                       " carries no repo — plugin_remove it and reinstall")
    if recordCheckoutGone(rec):
      # Reinstall from scratch: stop the recorded components, drop the dead
      # record (runtime bundles too — publish rewrites binaries in place),
      # then clone and build fresh. The recorded ref is the pin to re-clone;
      # an empty ref keeps following the default branch / latest release,
      # exactly as the original install did.
      echo "plugin_update: checkout for " & package &
           " is gone — reinstalling from scratch"
      discard removeComps(rec)
      cleanupRuntimes(rec)
      try:
        dropRecord(package)
      except CatchableError:
        discard
      let r = doInstall(repo, rec{"ref"}.getStr(""))
      if not r{"ok"}.getBool(false):
        return errResult("reinstall of " & package & " failed",
                         extra = %*{"detail": r})
      r["updated"] = %true
      r["reinstalled"] = %true
      return r
    # Local file:// repos have no GitHub releases; skip the API round-trip
    # (offline it would hang resolveTag's client for its full timeout).
    let latest = if repo.startsWith("file://"): "" else: resolveTag(repo)
    if latest.len == 0 or not pinsTag(rec):
      return doUpdateBranch(package, rec)
    if latest == rec{"ref"}.getStr(""):
      let dir = rec{"dir"}.getStr("")
      let commit = repoHead(dir)
      if artifactsNeedRebuild(rec, commit):
        return rebuildPackage(rec, latest, commit, sourceUpdated = false)
      if dir.len > 0 and dirExists(dir):
        try:
          let mf = readManifest(dir)
          if mf.manifestVersion == 1: writeGoWork(dir, mf)
        except CatchableError:
          discard
      return okResult(%*{"updated": false, "rebuilt": false,
                         "ref": latest, "commit": commit})
    # doInstall builds the new checkout before removing the old components.
    # If any recipe fails, the old record and live processes remain intact.
    let r = doInstall(repo, latest, replacing = rec)
    if not r{"ok"}.getBool(false):
      return errResult("update failed; old package remains installed",
                       extra = %*{"detail": r})
    if dirExists(rec{"dir"}.getStr("")):
      removeDir(rec{"dir"}.getStr(""))
    return okResult(%*{"updated": true, "from": rec{"ref"}.getStr(""),
                       "to": latest, "install": r})


comp.tool(%*{"approval": "always", "timeoutMs": 300000, "onDemand": true,
             "writes": {"harness": ["var/plugins", "var/bin"]}}):
  proc plugin_remove(package: string): JsonNode =
    ## Uninstall a package: core.remove each supervised component (they will
    ## not come back on the next boot), delete the local clone and drop the
    ## install record. Interactive clients are not supervised; stop any live
    ## terminal process manually. Each service removal asks for approval.
    ## - package: Installed package name (see plugin_installed)
    let rec = pluginRecord(package)
    if rec == nil:
      return errResult("package not installed: " & package)
    let removed = removeComps(rec)
    cleanupArtifacts(rec)
    let dir = rec{"dir"}.getStr("")
    if dir.len > 0 and dirExists(dir):
      removeDir(dir)
    try:
      dropRecord(package)
    except CatchableError as e:
      return okResult(%*{"removed": removed,
                         "warning": "record not deleted (store down?): " & e.msg})
    return okResult(%*{"package": package, "removed": removed})


# --------------------------------------------------------------------------
# tools only — no slash surface
#
# This component used to register five slash commands (`/plugins`,
# `/plugins-search`, `/plugins-install`, `/plugins-update`,
# `/plugins-remove`). They were what a UI had before an interactive surface
# existed: each one was a bare command line handed to one tool, so every step
# — search, pick, confirm, update, remove — was the human's to type.
#
# niffler-tui's built-in `/plugin` replaces all five with one picker over the
# same tools (`/plugin` browses installed packages, `/plugin browse [words]`
# opens the catalog, `/plugin install owner/repo [ref]` installs, and the
# per-package rows drive update/repair and removal through the conversation's
# ordinary approval gate). Keeping the declarative surface as well did not
# shadow the duplicate — slash names are one global namespace and only an
# IDENTICAL name is shadowed (`/help` vs `/help`) — so `/plugins` and
# `/plugin` both appeared in a client's command list, which is what made them
# look like two different things.
#
# Nothing is lost: the five tools stay registered (plugin_installed,
# plugin_search, plugin_install, plugin_update, plugin_remove) and are what
# the picker calls, `cli install` drives them directly, and a UI without a
# picker still reaches them through `invoke`. This is the one-sided removal
# docs/MANUAL.md describes for a surface a client has taken over — and the
# reason it belongs here rather than in the client: a built-in shadows only its
# exact name, so a surface removed in the component disappears for EVERY
# client at once, while one removed in a client leaves the duplicates visible
# everywhere else.

comp.run()
