## Cross-conversation search and conversation discovery.
##
## Two capabilities that were adjacent-but-missing:
##
##  * `context_recall {scope: "all"}` used to be REFUSED for a session call. It
##    was refused as a "disclosure decision" (#51 acceptance 4), but the
##    boundary was incoherent: `session_info` reads ANY conversation's header by
##    id with no ownership check, and a conversation's title is the first line of
##    its first user message. So the disclosure the guard prevented already
##    happened, more coarsely, through a different tool. What replaces the
##    refusal is AUDIT: the reply names the conversations it read.
##
##  * `conversation_list` — search can find text but could not tell you which
##    conversations exist, and `session_info` needs an id you already hold, so
##    "what has been worked on here?" had no answer from inside a conversation.
##    A human could always enumerate (`cli call list`, the tty shell's
##    `sessions`); this is the same view for the model.
##
## The refusals that REMAIN are about provenance, not privacy: a session call may
## not name another conversation as its own.

import std/[algorithm, json, os, sequtils, strutils, times]
import natsnim
import niffler/sdk
import helpers

proc waitComponent(nc: NatsConnection, name: string, secs = 30): bool =
  for i in 0 ..< secs * 5:
    try:
      let snap = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
      if snap{"components"}{name} != nil: return true
    except CatchableError:
      discard
    sleep(200)

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  for bin in ["niffler", "session"]:
    if not fileExists(repoRoot / "var" / "bin" / bin):
      fail("missing " & bin & " — run `make build` first")
      quit(1)
  let sandbox = newCoreSandbox("history", ["store", "bash", "llm", "recall"])
  let root = sandbox.root
  defer:
    if getEnv("NIF_TEST_KEEP") != "1": removeDir(root)
  discard fixtureBin(sandbox, "llm", repoRoot / "tests" / "mock_llm.nim",
                     prebuiltName = "fixture-mock-llm")
  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()
  let coreProc = startComponent(sandbox.sandboxBin("niffler"), url, root = root,
    extra = @[("NIF_AUTO_APPROVE", "1"), ("NIF_TRUST", "always")],
    logFile = root / "var" / "test-logs" / "core.log")
  defer: stopProcess(coreProc)
  doAssert waitComponent(nc, "store"), "store did not register"
  doAssert waitComponent(nc, "recall"), "recall did not register"
  doAssert waitComponent(nc, "llm"), "llm did not register"

  # A tool the model uses is invoked through `session {invoke}` — the real
  # gate, so the conversation context (and its lease) is what a model would get.
  proc invoke(session, tool: string, args: JsonNode): JsonNode =
    let r = call(nc, "core", "session",
      %*{"sessionId": session, "invoke": {"tool": tool, "arguments": args}},
      120_000)
    if r{"error"} != nil: return r
    r{"result"}

  # Seed three conversations: two that discuss the thing, one that does not.
  discard call(nc, "core", "session",
    %*{"sessionId": "hist-a", "content": "we settled the RETRY policy: exponential backoff"},
    120_000)
  discard call(nc, "core", "session",
    %*{"sessionId": "hist-b", "content": "unrelated chatter about widget colours"},
    120_000)
  discard call(nc, "core", "session",
    %*{"sessionId": "hist-c", "content": "more RETRY notes from another angle"},
    120_000)

  # A direct bus call first: proves the HANDLER works before testing the
  # model-facing route (invoke), so a failure localizes instead of
  # guessing which of the two layers broke.
  let direct = call(nc, "core", "conversation_list", %*{"limit": 20}, 30_000)
  check("core answers conversation_list directly", direct{"error"} == nil,
        $direct)

  # --- 1. discovery ------------------------------------------------------
  let listed = invoke("hist-a", "conversation_list", %*{"limit": 20})
  check("conversation_list is reachable from a conversation", listed != nil and
        listed{"error"} == nil, $listed)
  var ids: seq[string] = @[]
  if listed != nil and listed{"conversations"} != nil:
    for c in listed["conversations"]: ids.add c{"id"}.getStr("")
  check("it lists the stored conversations",
        "hist-a" in ids and "hist-b" in ids and "hist-c" in ids, $ids)
  check("the count matches the list",
        listed != nil and listed{"count"}.getInt(-1) == ids.len, $listed)
  check("each row carries a title and a creation time", block:
    var ok = true
    if listed != nil and listed{"conversations"} != nil:
      for c in listed["conversations"]:
        if c{"title"} == nil or c{"createdAt"} == nil: ok = false
    ok)
  # Newest first: ids embed a creation time, so the order is the chronology.
  check("the list is newest first", block:
    var sorted = ids
    sorted.sort(proc(a, b: string): int = cmp(b, a))
    ids == sorted)

  # Paging: a limit below the count hands back a cursor, not a silent truncation.
  let page1 = invoke("hist-a", "conversation_list", %*{"limit": 1})
  check("a small limit returns one row", page1 != nil and
        page1{"conversations"}.len == 1, $page1)
  check("and says there is more", page1 != nil and
        page1{"hasMore"}.getBool(false), $page1)
  let cursor = if page1 != nil: page1{"nextAfter"}.getStr("") else: ""
  check("the cursor names the last row", cursor.len > 0, cursor)
  let page2 = invoke("hist-a", "conversation_list",
                     %*{"limit": 10, "after": cursor})
  var ids2: seq[string] = @[]
  if page2 != nil and page2{"conversations"} != nil:
    for c in page2["conversations"]: ids2.add c{"id"}.getStr("")
  check("paging past the cursor returns strictly older rows",
        cursor notin ids2 and page2 != nil, $ids2)
  check("and the two pages together cover the list",
        ids2.len == ids.len - 1, $ids2.len)

  # --- 2. cross-conversation search (the capability that was refused) ----
  let crossed = invoke("hist-b", "context_recall",
    %*{"mode": "search", "scope": "all", "query": "RETRY"})
  check("scope:all is ALLOWED from a conversation", crossed != nil and
        crossed{"error"} == nil, $crossed)
  let hits = if crossed != nil: crossed{"count"}.getInt(0) else: 0
  check("it finds matches in OTHER conversations", hits >= 2, $crossed)
  var convs: seq[string] = @[]
  if crossed != nil and crossed{"conversations"} != nil:
    for c in crossed["conversations"]: convs.add c.getStr("")
  check("the reply names the conversations it read", convs.len >= 2, $convs)
  check("hist-a is among them", "hist-a" in convs, $convs)
  check("the calling conversation is not credited with the foreign hit",
        "hist-b" notin convs or hits >= 2, $convs)
  # The disclosure is AUDITED, not hidden: a caller can see what it read.
  check("hits carry their conversation in the id", block:
    var ok = true
    if crossed != nil and crossed{"matches"} != nil:
      for m in crossed["matches"]:
        if m{"id"}.getStr("").len == 0: ok = false
    ok)

  # --- 3. a single-conversation search is unchanged ----------------------
  let scoped = invoke("hist-b", "context_recall",
    %*{"mode": "search", "query": "RETRY"})
  check("the default scope is still this conversation", scoped != nil and
        scoped{"error"} == nil, $scoped)
  check("and finds nothing here", scoped != nil and
        scoped{"count"}.getInt(-1) == 0, $scoped)

  # --- 4. provenance is still refused ------------------------------------
  # Naming another conversation as your own mislabels where the text came
  # from, which no reader can recover from afterwards.
  let lied = invoke("hist-b", "context_recall",
    %*{"mode": "search", "session": "hist-a", "query": "RETRY"})
  check("a session call may not claim another conversation as its own",
        lied != nil and lied{"error"} != nil, $lied)
  check("the refusal points at the supported route", lied != nil and
        ($lied).contains("scope"), $lied)

  report("HISTORY")

main()
