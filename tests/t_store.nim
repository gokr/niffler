## store component tests — bus contract: document store semantics.
##
## Uses a temp NIF_ROOT so the real var/store.db is never touched.
## Covers put/get/list/del, rev-based optimistic concurrency, prefix
## listing, tombstones, and persistence across a store restart.

import std/[json, os, osproc, strutils]
import natsnim
import envelope
import helpers

proc main() =

  let root = getEnv("NIF_ROOT", getAppDir().parentDir())
  # Engine under test: NIF_STORE_BIN (an explicit binary) → NIF_STORE_BACKEND
  # → the shipped default engine, SQLite. `make test-store` and
  # `make test-store-tidb` run this exact contract against those two
  # (docs/research/STORE_V2.md); relative paths resolve against root.
  let bin = resolveStoreBin(root)
  if not fileExists(bin):
    fail(bin & " missing — run `make build` first")
    quit(1)

  let tmp = tempRoot("store")
  defer: removeDir(tmp)

  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()

  var storeProc = startComponent(bin, url, root = tmp)
  defer:
    if storeProc.running():
      storeProc.terminate()
      sleep(200)
    storeProc.close()

  check("store registers", waitRegistered(nc, "store"))
  if failures > 0:
    echo "store never came up — aborting"
    report("STORE TEST")

  var secondStore = startComponent(bin, url, root = tmp)
  let secondCode = secondStore.waitForExit(3000)
  if secondCode == -1:
    secondStore.terminate()
    sleep(200)
  secondStore.close()
  check("store rejects a second writer", secondCode != -1 and secondCode != 0)

  # A different database avoids flock: admission, not file locking, must
  # refuse an extra store before it acquires any call subscription.
  block admissionRejection:
    let rejectedRoot = tempRoot("store-rejected")
    defer: removeDir(rejectedRoot)
    let isolated = startNats()
    defer: stopServer(isolated.prc)
    var isolatedNc = waitConnect(isolated.url)
    defer: isolatedNc.close()
    var admissions: ptr natsSubscription
    doAssert natsConnection_SubscribeSync(addr admissions, isolatedNc.conn,
      "reg.admit") == NATS_OK
    defer: natsSubscription_Destroy(admissions)
    discard natsConnection_FlushTimeout(isolatedNc.conn, 1000)
    let rejected = startComponent(bin, isolated.url, root = rejectedRoot,
      logFile = rejectedRoot / "var" / "rejected.log")
    defer: stopProcess(rejected)
    var request: ptr natsMsg
    let admissionStatus = natsSubscription_NextMsg(addr request, admissions, 15_000)
    check("store requests admission before serving", admissionStatus == NATS_OK)
    if admissionStatus == NATS_OK:
      let identity = parseJson($natsMsg_GetData(request))
      let before = call(isolatedNc, "store", "list", %*{"kind": "test"}, 1000)
      check("store takes no calls while admission is pending", before{"error"} != nil)
      isolatedNc.publish($natsMsg_GetReply(request), $(%*{"ok": false,
        "name": "store", "pid": identity["pid"],
        "reason": "SINGLE-WRITER VIOLATION: test refusal"}))
      natsMsg_Destroy(request)
      discard natsConnection_FlushTimeout(isolatedNc.conn, 1000)
      let rejectedCode = rejected.waitForExit(5000)
      check("rejected store exits nonzero", rejectedCode != -1 and rejectedCode != 0)
      let after = call(isolatedNc, "store", "list", %*{"kind": "test"}, 1000)
      check("rejected store leaves no call subscription", after{"error"} != nil)
      check("store rejection reason survives in its process log",
        readFile(rejectedRoot / "var" / "rejected.log").contains("SINGLE-WRITER VIOLATION"))

  # Instance metadata is a separate bounded registry, not free-form docs.
  let identityA = repeat('a', 32)
  let identityB = repeat('b', 32)
  for identity in [identityB, identityA]:
    let registered = call(nc, "store", "instance_register", %*{
      "instanceId": identity, "name": "same label", "root": "/same/root", "gitHash": ""})
    check("instance registration " & identity, registered{"ok"}.getBool(false), $registered)
  let instances = call(nc, "store", "instance_list", %*{"limit": 1})
  check("instance registry pages in identity order",
    instances{"items"}.len == 1 and
    instances{"items"}[0]{"instanceId"}.getStr() == identityA and
    instances{"hasMore"}.getBool(false) and
    instances{"nextAfter"}.getStr() == identityA, $instances)
  let refreshed = call(nc, "store", "instance_register", %*{
    "instanceId": identityA, "name": "renamed", "root": "/new/root", "gitHash": "abc"})
  let refreshedList = call(nc, "store", "instance_list", %*{"limit": 1})
  check("registration refresh retains firstSeen",
    refreshed{"ok"}.getBool(false) and
    refreshedList{"items"}[0]{"name"}.getStr() == "renamed" and
    refreshedList{"items"}[0]{"firstSeen"} == instances{"items"}[0]{"firstSeen"}, $refreshedList)
  let invalidInstance = call(nc, "store", "instance_register", %*{
    "instanceId": "bad", "name": "x", "root": "/x", "gitHash": ""})
  check("instance registry rejects malformed identity",
    invalidInstance{"code"}.getStr() == "bad-request", $invalidInstance)

  # put/get round trip
  let p1 = call(nc, "store", "put",
                %*{"kind": "test", "id": "doc1", "value": %*{"hello": "world"}})
  check("store put ok", p1{"ok"}.getBool(false) and p1{"rev"}.getInt(-1) == 1, $p1)
  let g1 = call(nc, "store", "get", %*{"kind": "test", "id": "doc1"})
  check("store get returns value", g1{"value"}{"hello"}.getStr("") == "world", $g1)

  # rev bumps on update; optimistic concurrency enforced
  let p2 = call(nc, "store", "put",
                %*{"kind": "test", "id": "doc1", "value": %*{"hello": "v2"},
                   "expectRev": 1})
  check("store put expectRev ok", p2{"ok"}.getBool(false) and p2{"rev"}.getInt(-1) == 2, $p2)
  let conflict = call(nc, "store", "put",
                      %*{"kind": "test", "id": "doc1", "value": %*{"hello": "v3"},
                         "expectRev": 1})
  check("store rev conflict", not conflict{"ok"}.getBool(false) and
        conflict{"code"}.getStr("") == "rev-conflict", $conflict)

  # expectRev -1 is create-only: it can establish an owner without a
  # read-then-write race, and never overwrites an existing document.
  let created = call(nc, "store", "put",
                     %*{"kind": "create-only", "id": "owned", "value": %*{"by": "a"},
                        "expectRev": -1})
  check("store put expectRev -1 creates", created{"ok"}.getBool(false) and
        created{"rev"}.getInt(-1) == 1, $created)
  let taken = call(nc, "store", "put",
                   %*{"kind": "create-only", "id": "owned", "value": %*{"by": "b"},
                      "expectRev": -1})
  check("store put expectRev -1 refuses an existing doc",
        not taken{"ok"}.getBool(false) and taken{"code"}.getStr("") == "rev-conflict", $taken)
  check("create-only kept the first owner",
        call(nc, "store", "get", %*{"kind": "create-only", "id": "owned"}){"value"}{"by"}.getStr("") == "a")

  # list: ordered, prefix-filtered, limit
  discard call(nc, "store", "put", %*{"kind": "test", "id": "doc2",
                                      "value": %*{"n": 2}})
  discard call(nc, "store", "put", %*{"kind": "other", "id": "doc3",
                                      "value": %*{"n": 3}})
  let all = call(nc, "store", "list", %*{"kind": "test"})
  check("store list finds 2 docs", all{"items"}.len == 2, $all)
  let pref = call(nc, "store", "list", %*{"kind": "test", "idPrefix": "doc1"})
  check("store list prefix", pref{"items"}.len == 1 and
        pref{"items"}[0]{"id"}.getStr("") == "doc1", $pref)
  let lim = call(nc, "store", "list", %*{"kind": "test", "limit": 1})
  check("store list limit", lim{"items"}.len == 1, $lim)

  # --- search: the server-side session filter (issue #77, docs/WIRE.md) ---
  # Contract pinned here runs against EVERY engine (t_store picks the binary
  # up from NIF_STORE_BIN): matching, no-match, ordering/cursors, special
  # characters, and a result set past the 1000-item cap.
  discard call(nc, "store", "put", %*{"kind": "conversation", "id": "conv-s1",
                                      "value": %*{"title": "Can you check the PRs"}})
  discard call(nc, "store", "put", %*{"kind": "conversation", "id": "conv-s2",
                                      "value": %*{"title": "spike solution for JEV"}})
  discard call(nc, "store", "put", %*{"kind": "conversation", "id": "conv-s3",
                                      "value": %*{"title": "unrelated chat"}})
  discard call(nc, "store", "put",
               %*{"kind": "message", "id": "conv-s1:000001",
                  "value": %*{"role": "user",
                              "content": "where did we discuss the retry policy?"}})

  # match by title token: prefix + case-insensitive ("spike" → "spike solution")
  let sTitle = call(nc, "store", "search",
                    %*{"kind": "conversation", "query": "spike"})
  check("search matches a title token prefix",
        sTitle{"ok"}.getBool(false) and sTitle{"items"}.len == 1 and
        sTitle{"items"}[0]{"id"}.getStr("") == "conv-s2", $sTitle)
  # match by id (hyphen splits into tokens: "conv" AND "s1")
  let sId = call(nc, "store", "search",
                 %*{"kind": "conversation", "query": "conv-s1"})
  check("search matches a conversation id",
        sId{"ok"}.getBool(false) and sId{"items"}.len == 1 and
        sId{"items"}[0]{"id"}.getStr("") == "conv-s1", $sId)
  # AND across query words
  let sAnd = call(nc, "store", "search",
                  %*{"kind": "conversation", "query": "check prs"})
  check("search ANDs the query words",
        sAnd{"ok"}.getBool(false) and sAnd{"items"}.len == 1 and
        sAnd{"items"}[0]{"id"}.getStr("") == "conv-s1", $sAnd)
  # message content is searchable, and kinds never bleed into each other
  let sMsg = call(nc, "store", "search",
                  %*{"kind": "message", "query": "retry policy"})
  check("search finds message content",
        sMsg{"ok"}.getBool(false) and sMsg{"items"}.len == 1 and
        sMsg{"items"}[0]{"id"}.getStr("") == "conv-s1:000001", $sMsg)
  # --- indexed fields beyond content: tool-call arguments and reasoning ----
  # Pinned on BOTH engines: they had drifted (reasoning was indexed on sqlite
  # only), so the same query answered differently per store. A call message
  # carries no text in `content` at all, so without tool-call arguments
  # "which message looked at queue.nim?" is unanswerable from the store.
  discard call(nc, "store", "put",
               %*{"kind": "message", "id": "conv-s1:000002",
                  "value": %*{"role": "assistant", "content": "",
                              "tool_calls": [
                                {"id": "c1", "type": "function",
                                 "function": {"name": "read",
                                              "arguments": "{\"path\":\"internal/queueDepth.nim\"}"}}]}})
  let sArg = call(nc, "store", "search",
                  %*{"kind": "message", "query": "queueDepth"})
  check("search finds tool-call ARGUMENTS (a call message has no content text)",
        sArg{"ok"}.getBool(false) and sArg{"items"}.len == 1 and
        sArg{"items"}[0]{"id"}.getStr("") == "conv-s1:000002", $sArg)
  let sToolName = call(nc, "store", "search",
                       %*{"kind": "message", "query": "read queueDepth",
                          "idPrefix": "conv-s1:000002"})
  check("search matches the tool name and its argument together",
        sToolName{"ok"}.getBool(false) and sToolName{"items"}.len == 1,
        $sToolName)
  discard call(nc, "store", "put",
               %*{"kind": "message", "id": "conv-s1:000003",
                  "value": %*{"role": "assistant", "content": "the verdict",
                              "reasoning": "weighed PostgreSQL against SQLite for the queue"}})
  let sReason = call(nc, "store", "search",
                     %*{"kind": "message", "query": "PostgreSQL"})
  check("search finds REASONING in both engines (they had drifted)",
        sReason{"ok"}.getBool(false) and sReason{"items"}.len == 1 and
        sReason{"items"}[0]{"id"}.getStr("") == "conv-s1:000003", $sReason)

  let sKind = call(nc, "store", "search",
                   %*{"kind": "component", "query": "spike"})
  check("search never crosses kinds",
        sKind{"ok"}.getBool(false) and sKind{"items"}.len == 0, $sKind)
  # no match: ok with an empty page, never an error
  let sNone = call(nc, "store", "search",
                   %*{"kind": "conversation", "query": "nothingmatchesthis"})
  check("search no-match is ok + empty",
        sNone{"ok"}.getBool(false) and sNone{"items"}.len == 0 and
        not sNone{"hasMore"}.getBool(true), $sNone)
  # special characters: everything non-alphanumeric is a separator, so
  # "OR" can never act as an operator and quotes/%/_ cannot smuggle one in
  let sOr = call(nc, "store", "search",
                 %*{"kind": "conversation", "query": "conv OR nothingmatchesthis"})
  check("search treats OR as a plain word",
        sOr{"ok"}.getBool(false) and sOr{"items"}.len == 0, $sOr)
  let sPunct = call(nc, "store", "search",
                    %*{"kind": "conversation", "query": "%;\"'"})
  check("search rejects a punctuation-only query",
        not sPunct{"ok"}.getBool(true) and
        sPunct{"code"}.getStr("") == "bad-request", $sPunct)

  # --- issue #51: idPrefix scoping, ranked mode, snippets ------------------
  discard call(nc, "store", "put",
               %*{"kind": "message", "id": "conv-s2:000001",
                  "value": %*{"role": "user",
                              "content": "a second retry policy note"}})
  let sPrefix = call(nc, "store", "search",
                     %*{"kind": "message", "query": "retry",
                        "idPrefix": "conv-s1:"})
  check("search idPrefix narrows to one conversation",
        sPrefix{"ok"}.getBool(false) and sPrefix{"items"}.len == 1 and
        sPrefix{"items"}[0]{"id"}.getStr("") == "conv-s1:000001", $sPrefix)
  let sNoPrefix = call(nc, "store", "search",
                       %*{"kind": "message", "query": "retry"})
  check("search without idPrefix crosses conversations",
        sNoPrefix{"ok"}.getBool(false) and sNoPrefix{"items"}.len == 2,
        $sNoPrefix)

  let sRanked = call(nc, "store", "search",
                     %*{"kind": "message", "query": "retry", "rank": true,
                        "snippet": true})
  var sRankedOk = sRanked{"ok"}.getBool(false) and
    sRanked{"ranked"}.kind == JBool and sRanked{"items"}.len == 2
  for it in sRanked{"items"}:
    if it{"snippet"}.getStr("").len == 0: sRankedOk = false
  check("search rank+snippet answers with a ranked flag and span-marked hits",
        sRankedOk, $sRanked)

  # Ranked paging is an ENGINE feature: sqlite/sqlite-fts5 rank with bm25 and
  # page by offset; the tidb engine has no index, says `ranked: false` honestly
  # and pages the match set by id order. Assert each engine's own contract
  # instead of sqlite's — the honesty of the flag is the contract, not bm25.
  if sRanked{"ranked"}.getBool(false):
    # ranked paging by offset: pages cover the match set without gaps or
    # overlaps, and the reply names nextOffset when more remain
    discard call(nc, "store", "put",
                 %*{"kind": "message", "id": "conv-s3:000001",
                    "value": %*{"role": "user",
                                "content": "yet another retry policy thought"}})
    var rPage: seq[string] = @[]
    var rOffset = 0
    var rHasMore = true
    while rHasMore and rPage.len < 10:
      let pg = call(nc, "store", "search",
                    %*{"kind": "message", "query": "retry", "rank": true,
                       "limit": 1, "offset": rOffset})
      check("ranked page ok", pg{"ok"}.getBool(false), $pg)
      for it in pg{"items"}:
        rPage.add(it{"id"}.getStr(""))
      rHasMore = pg{"hasMore"}.getBool(false)
      if rHasMore:
        let nxt = pg{"nextOffset"}.getInt(-1)
        check("ranked page carries nextOffset", nxt > rOffset, $pg)
        rOffset = nxt
    check("ranked offset paging covers the match set exactly once",
          rPage.len == 3 and rPage == @["conv-s1:000001", "conv-s2:000001",
                                       "conv-s3:000001"] or
          (rPage.len == 3 and
           ("conv-s1:000001" in rPage) and ("conv-s2:000001" in rPage) and
           ("conv-s3:000001" in rPage)), $rPage)
  else:
    # The engine has no index, so it accepts `rank: true` and answers in id
    # order, SAYING SO with `ranked: false`. `offset` and `nextOffset` are
    # still contract, so paging must still cover the match set — an honest
    # `ranked: false` is not a licence to lose results.
    let offFirst = call(nc, "store", "search",
                        %*{"kind": "message", "query": "retry", "rank": true,
                           "limit": 1, "offset": 0})
    let offSecond = call(nc, "store", "search",
                         %*{"kind": "message", "query": "retry", "rank": true,
                            "limit": 1, "offset": 1})
    check("an unranked engine still pages by offset without repeating a hit",
          offFirst{"ok"}.getBool(false) and offSecond{"ok"}.getBool(false) and
          offFirst{"items"}.len == 1 and offSecond{"items"}.len == 1 and
          offFirst{"items"}[0]{"id"}.getStr("") !=
            offSecond{"items"}[0]{"id"}.getStr(""),
          $offFirst & " / " & $offSecond)

  # pagination: 25 conversations, every 5th not matching → 20 results, paged
  # in ascending id order with no gaps and no repeats (list's cursor rule)
  for i in 0 ..< 25:
    let sid = "srchp-" & align($i, 3, '0')
    let title = if i mod 5 == 0: "other title" else: "match " & sid
    discard call(nc, "store", "put",
                 %*{"kind": "conversation", "id": sid, "value": %*{"title": title}})
  var paged: seq[string] = @[]
  var after = ""
  for page in 0 ..< 10:
    var args = %*{"kind": "conversation", "query": "match", "limit": 7}
    if after.len > 0: args["after"] = %after
    let pg = call(nc, "store", "search", args)
    check("search page ok", pg{"ok"}.getBool(false), $pg)
    for it in pg{"items"}:
      paged.add(it{"id"}.getStr(""))
    if not pg{"hasMore"}.getBool(false): break
    let nxt = pg{"nextAfter"}.getStr("")
    check("search page carries nextAfter", nxt.len > 0, $pg)
    after = nxt
  check("search pages to the full result set", paged.len == 20, $paged)
  var ascending = true
  for i in 1 ..< paged.len:
    if paged[i - 1] >= paged[i]: ascending = false
  check("search results are in ascending id order", ascending, $paged)

  # large result set: 1050 matching docs cross the 1000-item cap, so the
  # first page is capped and hasMore + the cursor must carry the rest —
  # never a silent truncation
  for i in 0 ..< 1050:
    discard call(nc, "store", "put",
                 %*{"kind": "conversation",
                    "id": "srchlrg-" & align($i, 4, '0'),
                    "value": %*{"title": "haystack needle" & $i}})
  let big1 = call(nc, "store", "search",
                  %*{"kind": "conversation", "query": "haystack", "limit": 5000})
  check("search caps a page at 1000",
        big1{"ok"}.getBool(false) and big1{"items"}.len == 1000 and
        big1{"hasMore"}.getBool(false) and
        big1{"nextAfter"}.getStr("").len > 0, $big1{"items"}.len)
  let big2 = call(nc, "store", "search",
                  %*{"kind": "conversation", "query": "haystack",
                     "limit": 5000, "after": big1{"nextAfter"}.getStr("")})
  check("search pages past the cap without loss",
        big2{"ok"}.getBool(false) and big2{"items"}.len == 50 and
        not big2{"hasMore"}.getBool(true), $big2{"items"}.len)

  # del → tombstone: get returns not-found, list excludes it
  let d1 = call(nc, "store", "del", %*{"kind": "test", "id": "doc1"})
  check("store del ok", d1{"ok"}.getBool(false), $d1)
  let gone = call(nc, "store", "get", %*{"kind": "test", "id": "doc1"})
  check("store del tombstone", not gone{"ok"}.getBool(false) and
        gone{"code"}.getStr("") == "not-found", $gone)
  let afterDel = call(nc, "store", "list", %*{"kind": "test"})
  check("store list excludes tombstoned", afterDel{"items"}.len == 1, $afterDel)

  # --- put_many: one transaction for a bulk copy -------------------------
  # The fork copy of a long transcript (core/agent) writes its messages in
  # batches; the contract is put's semantics applied to every entry in ONE
  # transaction, all or nothing.
  let pmOk = call(nc, "store", "put_many",
                  %*{"kind": "bulk", "docs": [
                    {"id": "b1", "value": {"n": 1}},
                    {"id": "b2", "value": {"n": 2}},
                    {"id": "b3", "value": {"n": 3, "text": "bulksearchtoken"}}]})
  check("put_many writes the whole batch", pmOk{"ok"}.getBool(false) and
        pmOk{"written"}.getInt(0) == 3 and pmOk{"revs"}.len == 3, $pmOk)
  let bList = call(nc, "store", "list", %*{"kind": "bulk"})
  check("put_many docs are visible", bList{"items"}.len == 3 and
        bList{"items"}[0]{"id"}.getStr("") == "b1" and
        bList{"items"}[0]{"rev"}.getInt(0) == 1, $bList)
  # only conversation/message index value text; any other kind indexes its id
  # — a hit on the id proves put_many maintained the derived index row.
  let bSearch = call(nc, "store", "search",
                     %*{"kind": "bulk", "query": "b3"})
  check("put_many feeds the search index",
        bSearch{"ok"}.getBool(false) and bSearch{"items"}.len == 1 and
        bSearch{"items"}[0]{"id"}.getStr("") == "b3", $bSearch)
  # a rev conflict ANYWHERE rolls the WHOLE batch back: no partial copy
  let pmConflict = call(nc, "store", "put_many",
                        %*{"kind": "bulk", "docs": [
                          {"id": "b4", "value": {"n": 4}},
                          {"id": "b2", "value": {"n": 20}, "expectRev": -1}]})
  check("put_many is all-or-nothing on a conflict",
        not pmConflict{"ok"}.getBool(false) and
        pmConflict{"code"}.getStr("") == "rev-conflict", $pmConflict)
  let bAfterConflict = call(nc, "store", "list", %*{"kind": "bulk", "idPrefix": "b4"})
  check("put_many rolled the earlier entry back",
        bAfterConflict{"items"}.len == 0, $bAfterConflict)
  # upsert bumps revs; expectRev compares and sets
  let pmUpsert = call(nc, "store", "put_many",
                      %*{"kind": "bulk", "docs": [
                        {"id": "b1", "value": {"n": 10}},
                        {"id": "b2", "value": {"n": 20}, "expectRev": 1}]})
  check("put_many upserts and honours expectRev", pmUpsert{"ok"}.getBool(false) and
        pmUpsert{"revs"}.len == 2 and
        pmUpsert{"revs"}[1]{"rev"}.getInt(0) == 2, $pmUpsert)

  # unknown doc
  let nf = call(nc, "store", "get", %*{"kind": "nope", "id": "x"})
  check("store missing doc not-found", not nf{"ok"}.getBool(false) and
        nf{"code"}.getStr("") == "not-found", $nf)

  # persistence across restart (single-writer: restart sequentially)
  drain(nc)
  sleep(500)
  storeProc.close()
  storeProc = startComponent(bin, url, root = tmp)
  check("store restarts", waitRegistered(nc, "store"))
  let g2 = call(nc, "store", "get", %*{"kind": "test", "id": "doc2"})
  check("store persists across restart", g2{"ok"}.getBool(false), $g2)
  # the search path survives the restart too (index rebuilt from `docs` or
  # carried over, depending on the engine — same contract either way)
  let sAfter = call(nc, "store", "search",
                    %*{"kind": "conversation", "query": "spike"})
  check("search works after a store restart",
        sAfter{"ok"}.getBool(false) and sAfter{"items"}.len == 1 and
        sAfter{"items"}[0]{"id"}.getStr("") == "conv-s2", $sAfter)

  # ---------------------------------------------------------------------
  # vector search (docs/WIRE.md "Store contract", "Vector search"): the same
  # `search` tool, nearest-neighbour mode. Documents of kind `embedding` are
  # indexed as they are written; the reply is ordered by cosine distance and
  # the model partition is applied INSIDE the search, so k neighbours come
  # back rather than a post-filtered shortfall.
  const embeddingModel = "fixture-embed-3d"
  proc putEmbedding(id: string, vector: seq[float64], model = embeddingModel) =
    let value = %*{"model": model, "dimensions": vector.len,
                   "vector": vector, "source": "message", "sourceId": id}
    let r = call(nc, "store", "put",
                 %*{"kind": "embedding", "id": id, "value": value})
    check("embedding " & id & " stored", r{"ok"}.getBool(false), $r)

  putEmbedding("vec-cat", @[1.0, 0.0, 0.0])
  putEmbedding("vec-dog", @[0.9, 0.1, 0.0])
  putEmbedding("vec-volcano", @[0.0, 1.0, 0.0])
  putEmbedding("vec-other-model", @[1.0, 0.0, 0.0], model = "fixture-other-3d")

  # Vector search is an ENGINE feature, not a store-contract requirement: the
  # tidb engine refuses it explicitly ("vector search is not implemented by
  # this store engine") and sqlite implements it. Probe once and skip the whole
  # section when the engine declines — reading `items` off a refusal is how this
  # test used to crash on tidb instead of reporting anything.
  let nn = call(nc, "store", "search", %*{
    "kind": "embedding", "model": embeddingModel, "vector": [1.0, 0.0, 0.0]})
  if nn{"code"}.getStr("") == "unsupported":
    check("an engine without vector search refuses it explicitly",
          nn{"error"}.getStr("").contains("vector search"), $nn)
    echo "SKIP: vector search — " & nn{"error"}.getStr("")
  else:
    check("vector search answers a kNN envelope",
          nn{"ok"}.getBool(false) and nn{"vector"}.getBool(false) and
          nn{"ranked"}.getBool(false), $nn)
    check("vector search is nearest-first",
          nn{"items"}.len == 3 and
          nn{"items"}[0]{"id"}.getStr("") == "vec-cat" and
          nn{"items"}[1]{"id"}.getStr("") == "vec-dog" and
          nn{"items"}[2]{"id"}.getStr("") == "vec-volcano", $nn)
    check("an identical vector has distance 0",
          nn{"items"}[0]{"distance"}.getFloat(-1) < 0.0001, $nn)
    check("the model partition excludes other models' vectors",
          not ($nn).contains("vec-other-model"), $nn)

    let nnPaged = call(nc, "store", "search", %*{
      "kind": "embedding", "model": embeddingModel, "vector": [1.0, 0.0, 0.0],
      "limit": 1})
    check("vector search pages with hasMore",
          nnPaged{"items"}.len == 1 and nnPaged{"hasMore"}.getBool(false), $nnPaged)

    # An unindexable embedding is refused at WRITE time: a stored-but-unfindable
    # vector is the failure mode with no error anywhere to explain it.
    let badWidth = call(nc, "store", "put", %*{
      "kind": "embedding", "id": "vec-bad",
      "value": %*{"model": embeddingModel, "dimensions": 2,
                  "vector": [1.0, 0.0]}})
    check("an embedding of a new width creates its own index",
          badWidth{"ok"}.getBool(false), $badWidth)
    let mismatch = call(nc, "store", "put", %*{
      "kind": "embedding", "id": "vec-bad2",
      "value": %*{"model": embeddingModel, "dimensions": 5,
                  "vector": [1.0, 0.0, 0.0]}})
    check("a dimensions/vector mismatch is refused as bad-embedding",
          not mismatch{"ok"}.getBool(true) and
          mismatch{"code"}.getStr("") == "bad-embedding", $mismatch)

    # A vector query without a model is refused: two models are different
    # embedding spaces, so an unnamed one could only return nonsense.
    let noModel = call(nc, "store", "search", %*{
      "kind": "embedding", "vector": [1.0, 0.0, 0.0]})
    check("vector search refuses a missing model",
          not noModel{"ok"}.getBool(true) and
          noModel{"code"}.getStr("") == "bad-request", $noModel)

    # The vector index follows deletes in the same transaction.
    discard call(nc, "store", "del", %*{"kind": "embedding", "id": "vec-dog"})
    let afterVecDel = call(nc, "store", "search", %*{
      "kind": "embedding", "model": embeddingModel, "vector": [1.0, 0.0, 0.0]})
    check("a deleted embedding stops answering kNN",
          afterVecDel{"items"}.len == 2 and
          not ($afterVecDel).contains("vec-dog"), $afterVecDel)

  # And the text mode is untouched by the vector mode.
  let textStill = call(nc, "store", "search",
                       %*{"kind": "conversation", "query": "spike"})
  check("text search still answers beside the vector index",
        textStill{"items"}.len == 1, $textStill)

  drain(nc)
  sleep(500)
  report("STORE TEST")

main()
