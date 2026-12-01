## Filesystem-tool confinement contract (issue #91, item 3).
##
## The shell guard confines a bash LAUNCH. This suite is about the other half:
## the in-process file tools (`read`, `edit`, `write`, `replace_across`,
## `undo_last_edit`, `grep`, `files`) must obey the same conversation policy
## when it is enabled, and must be byte-for-byte unchanged when it is not.
##
## Driven through the real components over NATS rather than by calling
## `fsgate` directly: a correct gate that a tool forgets to call confines
## nothing, so every assertion here is "this tool REFUSED" or "this tool still
## WORKED", never "this decision would have been right".
##
## The policy document is hand-built in the shape core injects (the same
## approach t_sandbox_strict uses for bash), so the suite needs no live runner:
## what a component receives is exactly what core sends.

import std/[json, os, osproc, strutils, times]
import natsnim
import helpers

proc gate(enabled = true, reads: seq[string], writes: seq[string],
          denies: seq[string] = @[".env"], unreadable = false): JsonNode =
  ## The `__sandbox` document core injects (core/dispatch.nim
  ## `sandboxPolicyFor`): the policy fields plus session/rev/persisted/enforced.
  result = %*{"version": 1, "enabled": enabled,
              "readRoots": reads, "writeRoots": writes,
              "denyPatterns": denies, "grants": %*{},
              "enforced": false, "session": "fstools-a",
              "rev": 1, "persisted": true}
  if unreadable: result["unreadable"] = %true

proc main() =
  let repo = getEnv("NIF_REPO_ROOT", getEnv("NIF_ROOT", getAppDir().parentDir()))
  for bin in ["edit", "grep", "store-sqlite"]:
    if not fileExists(repo / "var" / "bin" / bin):
      fail("missing binary " & bin & " — run `make build` first")
      quit(1)

  let root = tempRoot("fstools")
  defer: removeDir(root)
  let ws = root / "ws"
  let ro = root / "readonly"
  let outside = root / "outside"
  for d in [ws, ro, outside]:
    createDir(d)
  writeFile(ws / "inside.txt", "INSIDE-CONTENT\n")
  # Lazy instruction files: `read` loads AGENTS.* for the directories between
  # the target and the harness root — a read the model never asked for, of files
  # it never named. One of them is hidden by the policy's deny rule, and the
  # other is not, so the check proves the gate filters rather than drops.
  createDir(ws / "sub")
  writeFile(ws / "sub" / "x.txt", "SUB-CONTENT\n")
  writeFile(ws / "sub" / "AGENTS.override.md", "DENIED-INSTRUCTION\n")
  writeFile(ws / "sub" / "AGENTS.local.md", "ALLOWED-INSTRUCTION\n")
  writeFile(ws / ".env", "DENIED-SECRET=leak-me\n")
  writeFile(ro / "reference.txt", "READONLY-CONTENT\n")
  writeFile(outside / "host.txt", "HOST-SECRET-VALUE\n")

  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()

  # Subscribe to reg.publish BEFORE spawning: a component's startup
  # announcement can precede a subscription opened afterwards, which made a
  # green run depend on scheduling (helpers.waitRegistered's own warning).
  var regSub: ptr natsSubscription
  check("reg.publish subscription",
        checkStatus(natsConnection_SubscribeSync(addr regSub, nc.conn,
                                                 "reg.publish".cstring)))
  defer:
    if regSub != nil: natsSubscription_Destroy(regSub)

  # edit keeps undo + seen digests as store documents, and refuses a mutation
  # when it cannot persist undo — so the store is part of this contract.
  let store = startComponent(repo / "var" / "bin" / "store-sqlite", url, root = root)
  defer: stopProcess(store)
  let edit = startComponent(repo / "var" / "bin" / "edit", url, root = root)
  defer: stopProcess(edit)
  let grep = startComponent(repo / "var" / "bin" / "grep", url, root = root)
  defer: stopProcess(grep)

  # ONE wait for BOTH announcements. Two sequential waitRegisteredOn calls race
  # the announcements against each other: the first consumes whatever arrives
  # (including the second component's registration) while looking for its own
  # name, so a fast component could be reported missing after it had already
  # announced.
  proc waitAll(sub: ptr natsSubscription; names: openArray[string],
               secs = 30): bool =
    var seen: seq[string] = @[]
    let deadline = epochTime() + secs.float
    while epochTime() < deadline and seen.len < names.len:
      var msg: ptr natsMsg
      if natsSubscription_NextMsg(addr msg, sub, 250) != NATS_OK: continue
      let data = $natsMsg_GetData(msg)
      natsMsg_Destroy(msg)
      for n in names:
        if n notin seen and data.contains("\"" & n & "\""): seen.add n
    result = seen.len == names.len

  check("edit and grep register", waitAll(regSub, ["edit", "grep"]))

  # The store must ANSWER, not merely be spawned: `edit` refuses a mutation it
  # cannot record undo for (by design), so a check that ran while the store was
  # still opening would report E_UNDO_UNAVAILABLE for a correct component. Under
  # the pooled gate this was a real intermittent failure.
  var storeUp = false
  for _ in 0 ..< 100:
    if not call(nc, "store", "list", %*{"kind": "probe"}, 3000).hasKey("error"):
      storeUp = true
      break
    sleep(100)
  check("store answers before the first mutation", storeUp)

  let policy = gate(reads = @[ws, ro], writes = @[ws])
  let session = "fstools-a"

  proc rd(path: string, sbx: JsonNode, extra = %*{},
          sess = ""): JsonNode =
    ## `sess` exists for the lazy-instruction checks: `edit` remembers which
    ## instruction files a CONVERSATION already loaded, so re-using one session
    ## across an unconfined and a confined read would answer from that cache
    ## instead of exercising the gate.
    var args = %*{"path": path}
    for k, v in extra: args[k] = v
    if sbx != nil: args["__sandbox"] = sbx
    callAsSession(nc, "edit", "read", args,
                  (if sess.len > 0: sess else: session), 20_000)

  proc textOf(r: JsonNode): string =
    if r{"text"} != nil: r{"text"}.getStr("")
    elif r{"error"} != nil: r{"error"}.getStr("")
    else: $r

  # --- 1. no policy: every tool behaves exactly as before ------------------
  # This is the control the whole slice must not break: a direct bus call, or
  # a conversation that never enabled its sandbox, keeps full reach.
  let openRead = rd(outside / "host.txt", nil)
  check("unconfined read of an outside file works",
        textOf(openRead).contains("HOST-SECRET-VALUE"), $openRead)
  let openGrep = call(nc, "grep", "grep",
                      %*{"pattern": "HOST-SECRET-VALUE", "path": outside})
  check("unconfined grep of an outside tree works",
        textOf(openGrep).contains("HOST-SECRET-VALUE"), $openGrep)
  let openDenied = rd(ws / ".env", nil)
  check("an unconfined read still sees .env (the deny is policy data)",
        textOf(openDenied).contains("leak-me"), $openDenied)
  let openLazy = rd(ws / "sub" / "x.txt", nil, sess = "fstools-lazy-open")
  check("an unconfined read loads every lazy parent instruction",
        textOf(openLazy).contains("DENIED-INSTRUCTION") and
        textOf(openLazy).contains("ALLOWED-INSTRUCTION"), $openLazy)

  # --- 2. the workspace and approved roots still work ---------------------
  let insideRead = rd(ws / "inside.txt", policy)
  check("a confined read inside the workspace works",
        textOf(insideRead).contains("INSIDE-CONTENT"), $insideRead)
  # The lazy-instruction path is an unrequested read of a file the model did
  # not name, so it is gated too: a denied instruction file must not be injected
  # into the transcript by a read that "only" asked for another file, while an
  # allowed one still is.
  let deniedPolicy = gate(reads = @[ws, ro], writes = @[ws],
                          denies = @[".env", "AGENTS.override.md"])
  let lazyRead = rd(ws / "sub" / "x.txt", deniedPolicy,
                    sess = "fstools-lazy-confined")
  check("a confined read still loads an allowed instruction file",
        textOf(lazyRead).contains("ALLOWED-INSTRUCTION"), $lazyRead)
  check("a confined read does not load a denied instruction file",
        not textOf(lazyRead).contains("DENIED-INSTRUCTION"), $lazyRead)
  let roRead = rd(ro / "reference.txt", policy)
  check("a confined read of a read-only approved root works",
        textOf(roRead).contains("READONLY-CONTENT"), $roRead)

  # --- 3. an outside path is refused, with the policy as the reason -------
  let outsideRead = rd(outside / "host.txt", policy)
  let outsideText = textOf(outsideRead)
  check("a confined read outside the roots is refused",
        not outsideText.contains("HOST-SECRET-VALUE"), $outsideRead)
  check("the refusal is a sandbox refusal, not a missing file",
        outsideText.contains("outside this conversation's sandbox") and
        outsideText.contains("session {sandbox"), $outsideRead)

  # A relative path cannot smuggle reach either: it resolves under the
  # component root and is judged on where it lands.
  let relEscape = rd("../outside/host.txt", policy)
  check("a relative escape is refused too",
        not textOf(relEscape).contains("HOST-SECRET-VALUE"), $relEscape)

  # --- 4. the deny rule -----------------------------------------------------
  let denied = rd(ws / ".env", policy)
  check("a denied basename is refused inside an approved root",
        not textOf(denied).contains("leak-me"), $denied)
  check("the deny refusal names the rule",
        textOf(denied).contains("deny rule"), $denied)

  # --- 5. an unreadable policy refuses rather than falls open -------------
  let unreadable = rd(ws / "inside.txt", gate(unreadable = true,
    reads = @[ws], writes = @[ws]))
  check("an unreadable policy refuses even an allowed read",
        not textOf(unreadable).contains("INSIDE-CONTENT"), $unreadable)

  # --- 6. batch reads: one refusal never hides the other item -------------
  let batch = callAsSession(nc, "edit", "read", %*{
    "reads": [{"path": ws / "inside.txt"}, {"path": outside / "host.txt"}],
    "__sandbox": policy}, session)
  let batchText = $batch
  check("a batch keeps the allowed item", batchText.contains("INSIDE-CONTENT"),
        batchText)
  check("a batch refuses the outside item and leaks nothing",
        not batchText.contains("HOST-SECRET-VALUE"), batchText)

  # --- 7. select/glob traversal is adjudicated per file -------------------
  # A recursive glob can reach paths no argument names; the answer must omit
  # them rather than walk them and report their content.
  let escaped = callAsSession(nc, "edit", "read", %*{
    "reads": [{"glob": root / "**" / "*.txt", "pattern": "SECRET"}],
    "__sandbox": policy}, session)
  let escapedText = $escaped
  check("a select glob outside the roots returns no outside content",
        not escapedText.contains("HOST-SECRET-VALUE"), escapedText)
  let scoped = callAsSession(nc, "edit", "read", %*{
    "reads": [{"glob": ws / "**" / "*.txt", "pattern": "INSIDE-CONTENT"}],
    "__sandbox": policy}, session)
  check("a select glob inside the workspace still answers",
        ($scoped).contains("INSIDE-CONTENT"), $scoped)

  # --- 8. writes ------------------------------------------------------------
  let insideWrite = callAsSession(nc, "edit", "write",
    %*{"path": ws / "written.txt", "content": "WROTE-INSIDE\n",
       "__sandbox": policy}, session)
  check("a write inside the workspace works",
        insideWrite{"error"} == nil and fileExists(ws / "written.txt"),
        $insideWrite)
  let outsideWrite = callAsSession(nc, "edit", "write",
    %*{"path": outside / "planted.txt", "content": "PLANTED\n",
       "__sandbox": policy}, session)
  check("a write outside the roots is refused",
        outsideWrite{"error"} != nil and
        textOf(outsideWrite).contains("sandbox"), $outsideWrite)
  check("and nothing was created", not fileExists(outside / "planted.txt"))
  # The read/write split: an approval made for reading must not become a write.
  let roWrite = callAsSession(nc, "edit", "write",
    %*{"path": ro / "reference.txt", "content": "OVERWRITTEN\n",
       "__sandbox": policy}, session)
  check("a write into a READ-ONLY root is refused",
        roWrite{"error"} != nil and
        readFile(ro / "reference.txt") == "READONLY-CONTENT\n", $roWrite)

  # --- 9. edit and replace_across -----------------------------------------
  let okEdit = callAsSession(nc, "edit", "edit", %*{
    "path": ws / "inside.txt",
    "edits": [{"old_string": "INSIDE-CONTENT", "new_string": "EDITED"}],
    "__sandbox": policy}, session)
  check("an edit inside the workspace works",
        okEdit{"error"} == nil and readFile(ws / "inside.txt") == "EDITED\n",
        $okEdit)
  let outsideEdit = callAsSession(nc, "edit", "edit", %*{
    "path": outside / "host.txt",
    "edits": [{"old_string": "HOST-SECRET-VALUE", "new_string": "PWNED"}],
    "__sandbox": policy}, session)
  check("an edit outside the roots is refused",
        outsideEdit{"error"} != nil and
        readFile(outside / "host.txt") == "HOST-SECRET-VALUE\n", $outsideEdit)
  # replace_across is all-or-nothing by construction: a batch that names one
  # path outside the roots must modify NOTHING, not "everything except that one".
  writeFile(ws / "bulk.txt", "BULK-TOKEN\n")
  let bulk = callAsSession(nc, "edit", "replace_across", %*{
    "paths": [ws / "bulk.txt", outside / "host.txt"],
    "replace": [{"old": "BULK-TOKEN", "new": "REPLACED"}],
    "__sandbox": policy}, session)
  check("replace_across refuses a batch naming an outside path",
        bulk{"error"} != nil, $bulk)
  check("and the allowed file in that batch was left untouched",
        readFile(ws / "bulk.txt") == "BULK-TOKEN\n")
  let bulkOk = callAsSession(nc, "edit", "replace_across", %*{
    "paths": [ws / "bulk.txt"],
    "replace": [{"old": "BULK-TOKEN", "new": "REPLACED"}],
    "__sandbox": policy}, session)
  check("replace_across works inside the roots",
        bulkOk{"error"} == nil and readFile(ws / "bulk.txt") == "REPLACED\n",
        $bulkOk)

  # --- 10. undo obeys the same reach --------------------------------------
  # The file was edited inside the workspace, so undo history exists; the gate
  # must still refuse to WRITE outside the roots.
  let undoOutside = callAsSession(nc, "edit", "undo_last_edit",
    %*{"path": outside / "host.txt", "__sandbox": policy}, session)
  check("undo outside the roots is refused",
        undoOutside{"error"} != nil, $undoOutside)

  # --- 11. grep and files -------------------------------------------------
  let grepOutside = call(nc, "grep", "grep",
    %*{"pattern": "HOST-SECRET-VALUE", "path": outside, "__sandbox": policy})
  check("a confined grep refuses a search root outside the roots",
        not ($grepOutside).contains("HOST-SECRET-VALUE"), $grepOutside)
  check("and says why",
        textOf(grepOutside).contains("sandbox"), $grepOutside)
  let grepInside = call(nc, "grep", "grep",
    %*{"pattern": "EDITED", "path": ws, "__sandbox": policy})
  check("a confined grep inside the workspace still answers",
        ($grepInside).contains("EDITED"), $grepInside)
  # The deny rule applies to search RESULTS too: a traversal reaches .env
  # without naming it, so the filter is what keeps it out of the answer.
  let grepDenied = call(nc, "grep", "grep",
    %*{"pattern": "leak-me", "path": ws, "hidden": true,
       "__sandbox": policy})
  check("a confined grep does not return a denied basename's content",
        not ($grepDenied).contains("leak-me"), $grepDenied)
  let grepDeniedOpen = call(nc, "grep", "grep",
    %*{"pattern": "leak-me", "path": ws, "hidden": true})
  check("the same search unconfined still finds it (filter is policy, not luck)",
        ($grepDeniedOpen).contains("leak-me"), $grepDeniedOpen)
  let filesOutside = call(nc, "grep", "files",
    %*{"path": outside, "__sandbox": policy})
  check("a confined listing refuses an outside root",
        not ($filesOutside).contains("host.txt"), $filesOutside)
  let filesInside = call(nc, "grep", "files",
    %*{"path": ws, "__sandbox": policy})
  check("a confined listing of the workspace works",
        ($filesInside).contains("inside.txt"), $filesInside)

  # --- 12. the read-only root is READ-only for search too -----------------
  # A read approval must not let a writer path through the tools; here the
  # check is the analogous one on the search side (it reads, and that is all
  # a search ever does).
  let roGrep = call(nc, "grep", "grep",
    %*{"pattern": "READONLY-CONTENT", "path": ro, "__sandbox": policy})
  check("a read-only root is searchable",
        ($roGrep).contains("READONLY-CONTENT"), $roGrep)

  report("SANDBOX FSTOOLS")

main()
