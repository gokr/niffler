## recall tests — the replaced-content reference space: ref resolution, the
## in-document grep (mode:match), and mode:search across a conversation's whole
## canonical history (including the span a trim or compaction removed from the
## projection, which no notice points at).
##
## Also pins the tool's *reachability*: context_recall must be x-harness.onDemand,
## never hidden. Every trim/prune notice in a conversation tells the model to use
## context_recall with the ref verbatim — a hidden tool is invisible to exactly
## that caller (discover never lists it, invoke refuses it), so the advice would
## be unactionable and the store the only way back. This check would have caught
## that; the component shipped with hidden: true and no test at all.

import std/[json, os, strutils, times]
import natsnim
import helpers

proc main() =
  let root = getEnv("NIF_ROOT", getAppDir().parentDir())
  let recallBin = root / "var" / "bin" / "recall"
  if not fileExists(recallBin):
    fail(recallBin & " missing — run `make build` first")
    report("RECALL TEST")
  let storeBin = resolveStoreBin(root)
  if not fileExists(storeBin):
    fail(storeBin & " missing — run `make build` first")
    report("RECALL TEST")

  let tmp = tempRoot("recall")
  defer: removeDir(tmp)

  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()

  # Capture the registration stream before the components start: the schema is
  # the contract the model sees, and the flags on it decide whether the tool is
  # reachable at all.
  var regSub: ptr natsSubscription
  let rsub = natsConnection_SubscribeSync(addr regSub, nc.conn,
                                          "reg.publish".cstring)
  check("subscribed to reg.publish", checkStatus(rsub), "reg.publish")

  let storeProc = startComponent(storeBin, url, root = tmp)
  defer: stopProcess(storeProc)
  let recallProc = startComponent(recallBin, url, root = tmp)
  defer: stopProcess(recallProc)

  # Read both announcements off the subscription opened BEFORE the spawns.
  # `reg.publish` carries the registration object *itself* — `envelope.decode`
  # leaves `payload` nil for it, which is why the payload-based drain this
  # replaces never captured anything — and it is fire-and-forget, so a
  # subscription opened after a spawn misses what already happened. Both matter
  # here: `recall` announces (one tool, no store) while `store` is still
  # opening its database, so waiting for store on a fresh subscription ate
  # recall's announcement and the check failed 15 s later; the nil `reg` then
  # reached `$reg` and segfaulted the run.
  var storeReg, recallReg: JsonNode
  block:
    let deadline = epochTime() + 20
    while epochTime() < deadline and (storeReg == nil or recallReg == nil):
      var msg: ptr natsMsg
      let st = natsSubscription_NextMsg(addr msg, regSub, 500)
      if st != NATS_OK: continue
      let data = $natsMsg_GetData(msg)
      natsMsg_Destroy(msg)
      var node: JsonNode
      try:
        node = parseJson(data)
      except CatchableError:
        continue
      case node{"name"}.getStr("")
      of "store": storeReg = node
      of "recall": recallReg = node
      else: discard
  check("store registers", storeReg != nil, "reg.publish")
  check("recall registers", recallReg != nil, "reg.publish")

  # --- the registered schema: reachable by the caller the notices address ----
  let reg = recallReg
  var hs: JsonNode
  if reg != nil:
    let tools = reg{"tools"}
    if tools != nil and tools.kind == JArray:
      for t in tools:
        if t{"name"}.getStr("") == "context_recall":
          hs = t{"schema"}{"x-harness"}
  # `$` on a nil JsonNode dereferences (json.nim has no nil guard), so the
  # detail strings are guarded: a missing announcement must report, not
  # segfault the run.
  let regText = if reg == nil: "no recall announcement captured" else: $reg
  let hsText = if hs == nil: "no recall schema in the announcement" else: $hs
  check("context_recall is registered", hs != nil, regText)
  check("context_recall is onDemand, not hidden",
        hs != nil and hs{"onDemand"}.getBool(false) and hs{"hidden"} == nil,
        "the notices tell the model to call it; hidden makes that impossible — " & hsText)
  check("context_recall declares sessionId (the runner injects the conversation)",
        hs != nil and hs{"sessionId"}.getBool(false), hsText)
  # context_release: the model's side of the release tier. It must be
  # reachable (onDemand, not hidden) and must CARRY the declaration the runner
  # keys on (x-harness.releaseHints: {field}), or the tier is dead code.
  var rs: JsonNode
  if reg != nil:
    let tools = reg{"tools"}
    if tools != nil and tools.kind == JArray:
      for t in tools:
        if t{"name"}.getStr("") == "context_release":
          rs = t{"schema"}{"x-harness"}
  check("context_release is registered and reachable", rs != nil,
        if reg == nil: "no recall announcement" else: $reg)
  check("context_release declares releaseHints and is not hidden",
        rs != nil and rs{"hidden"} == nil and
        rs{"onDemand"}.getBool(false) and
        rs{"releaseHints"}{"field"}.getStr("") == "refs" and
        rs{"releaseHints"}{"callIds"}.getStr("") == "callIds",
        if rs == nil: "missing" else: $rs)

  # --- seed a conversation whose middle stands in for dropped messages -------
  const conv = "conv-recalltest"
  let seeded = [
    ("000001", %*{"role": "user", "content": "Please look at the auth flow."}),
    ("000002", %*{"role": "assistant", "content": "I will read the middleware."}),
    ("000003", %*{"role": "tool",
                  "content": "src/auth.nim:41:5  error  ZEBRAFISH timeout after 250ms [pyright]\n" &
                             "src/auth.nim:60:1  warning  unused import os"}),
    ("000004", %*{"role": "assistant",
                  "content": "Found it: the zebrafish timeout is too low."}),
  ]
  for (seqNo, msg) in seeded:
    let r = call(nc, "store", "put",
                 %*{"kind": "message", "id": conv & ":" & seqNo, "value": msg},
                 10_000)
    check("seeded " & seqNo, r{"ok"}.getBool(false), $r)

  # --- mode:search: the question a ref cannot answer ------------------------
  let s1 = call(nc, "recall", "context_recall",
                %*{"mode": "search", "query": "ZEBRAFISH", "session": conv},
                15_000)
  check("search finds every mentioning message, case-insensitively",
        s1{"ok"}.getBool(false) and s1{"count"}.getInt(0) == 2, $s1)
  var s1ids: seq[string]
  for mm in s1{"matches"}: s1ids.add(mm{"id"}.getStr(""))
  var prefixOk = true
  for id in s1ids:
    if not id.startsWith(conv & ":"): prefixOk = false
  check("search reports the ids a follow-up can fetch (order is the ranking's)",
        conv & ":000003" in s1ids and prefixOk, $s1)
  check("search snippets show the matching line",
        "zebrafish" in s1{"matches"}[0]{"snippet"}.getStr("").toLowerAscii(),
        $s1)
  check("search runs on the store's search index (fallback only on store failure)",
        s1{"via"}.getStr("") == "store.search" and
        s1{"ranked"}.kind == JBool, $s1)

  let limited = call(nc, "recall", "context_recall",
                     %*{"mode": "search", "query": "zebrafish",
                        "session": conv, "limit": 1}, 15_000)
  check("search is bounded and says it capped",
        limited{"count"}.getInt(0) == 1 and limited{"capped"}.getBool(false),
        $limited)

  let toolOnly = call(nc, "recall", "context_recall",
                      %*{"mode": "search", "query": "zebrafish",
                         "session": conv, "role": "tool"}, 15_000)
  check("search can filter by role",
        toolOnly{"count"}.getInt(0) == 1 and
        toolOnly{"matches"}[0]{"role"}.getStr("") == "tool", $toolOnly)

  let none = call(nc, "recall", "context_recall",
                  %*{"mode": "search", "query": "no-such-token-xyz",
                     "session": conv}, 15_000)
  check("a search with no hits is an empty result, not an error",
        none{"ok"}.getBool(false) and none{"count"}.getInt(0) == 0, $none)

  # --- the round trip: search finds the message, ref reads it in full --------
  let full = call(nc, "recall", "context_recall",
                  %*{"mode": "full",
                     "ref": {"source": "canonical", "id": conv & ":000003"}},
                  15_000)
  check("a search hit reads back in full by ref",
        full{"ok"}.getBool(false) and "ZEBRAFISH" in full{"text"}.getStr(""),
        $full)

  let m = call(nc, "recall", "context_recall",
               %*{"mode": "match", "query": "unused import os",
                  "ref": {"source": "canonical", "id": conv & ":000003"}},
               15_000)
  check("mode:match greps one document's lines",
        m{"ok"}.getBool(false) and
        "unused import os" in m{"text"}.getStr("") and
        "ZEBRAFISH" notin m{"text"}.getStr(""), $m)

  # --- provenance: a leased session may not name another conversation as its
  # own. The runner injects __session, so a search that names a DIFFERENT
  # conversation while claiming that injected lease would mislabel where the
  # text came from. That refusal survives the cross-conversation change; what
  # went away was the claim that reading another conversation at all was
  # forbidden (which session_info had never honored anyway).
  let crossRead = call(nc, "recall", "context_recall",
                       %*{"mode": "search", "query": "zebrafish",
                          "session": conv,
                          "__session": {"session": "conv-other"}}, 15_000)
  check("a leased session may not name another conversation as its own",
        not crossRead{"ok"}.getBool(true) and
        "may not name another conversation" in crossRead{"error"}.getStr(""),
        $crossRead)
  check("the refusal points at scope:all as the supported route",
        "scope: \"all\"" in crossRead{"error"}.getStr(""), $crossRead)
  let ownRead = call(nc, "recall", "context_recall",
                     %*{"mode": "search", "query": "zebrafish",
                        "__session": {"session": conv}}, 15_000)
  check("a leased session reads its own history (explicit session = own conv)",
        ownRead{"ok"}.getBool(false) and ownRead{"count"}.getInt(0) == 2,
        $ownRead)

  # --- scope: all — cross-conversation search, and what it discloses -------
  # A conversation may now reach other conversations (the old refusal was
  # incoherent — session_info already read any header). What it must do is
  # SAY what it read, so the answer can be audited rather than inferred.
  let seeded2 = call(nc, "store", "put",
                     %*{"kind": "message", "id": "conv-searchother:000001",
                        "value": %*{"role": "user",
                                    "content": "ZEBRAFISH migration notes"}},
                     10_000)
  check("seeded a second conversation's message", seeded2{"ok"}.getBool(false),
        $seeded2)
  let allScope = call(nc, "recall", "context_recall",
                      %*{"mode": "search", "query": "zebrafish",
                         "scope": "all"}, 15_000)
  check("scope:all searches every conversation (direct bus caller)",
        allScope{"ok"}.getBool(false) and allScope{"count"}.getInt(0) == 3,
        $allScope)
  let scoped = call(nc, "recall", "context_recall",
                    %*{"mode": "search", "query": "zebrafish",
                       "session": conv}, 15_000)
  check("scope:session never sees another conversation's hits",
        scoped{"ok"}.getBool(false) and scoped{"count"}.getInt(0) == 2, $scoped)
  let leasedAll = call(nc, "recall", "context_recall",
                       %*{"mode": "search", "query": "zebrafish",
                          "scope": "all",
                          "__session": {"session": conv}}, 15_000)
  check("a leased session may search every conversation",
        leasedAll{"ok"}.getBool(false) and
        leasedAll{"count"}.getInt(0) >= 3, $leasedAll)
  var disclosed: seq[string] = @[]
  if leasedAll{"conversations"} != nil:
    for c in leasedAll["conversations"]: disclosed.add c.getStr("")
  check("the reply names every conversation it read",
        "conv-searchother" in disclosed and conv in disclosed, $disclosed)
  check("the foreign hit's own conversation is credited",
        leasedAll{"matches"}[0]{"id"}.getStr("").startsWith("conv-searchother"),
        $leasedAll{"matches"}[0])
  let badScope = call(nc, "recall", "context_recall",
                      %*{"mode": "search", "query": "zebrafish",
                         "session": conv, "scope": "planet"}, 15_000)
  check("search refuses an unknown scope",
        not badScope{"ok"}.getBool(true) and
        "scope" in badScope{"error"}.getStr(""), $badScope)

  # --- refusal paths are explicit -------------------------------------------
  let noConv = call(nc, "recall", "context_recall",
                    %*{"mode": "search", "query": "x"}, 15_000)
  check("search without a conversation says which argument is missing",
        not noConv{"ok"}.getBool(true) and "session" in noConv{"error"}.getStr(""),
        $noConv)
  let noQuery = call(nc, "recall", "context_recall",
                     %*{"mode": "search", "session": conv}, 15_000)
  check("search without a query says which argument is missing",
        not noQuery{"ok"}.getBool(true) and "query" in noQuery{"error"}.getStr(""),
        $noQuery)
  let badMode = call(nc, "recall", "context_recall",
                     %*{"mode": "teleport", "ref": {"source": "canonical",
                                                    "id": conv & ":000003"}},
                     15_000)
  check("an unknown mode is refused",
        not badMode{"ok"}.getBool(true) and "mode" in badMode{"error"}.getStr(""),
        $badMode)
  let badRef = call(nc, "recall", "context_recall",
                    %*{"mode": "full",
                       "ref": {"source": "canonical", "id": conv & ":999999"}},
                    15_000)
  check("an unresolvable ref fails loudly, not silently empty",
        not badRef{"ok"}.getBool(true) and "not found" in badRef{"error"}.getStr(""),
        $badRef)

  block releaseTool:
    let rel = call(nc, "recall", "context_release", %*{"session": conv,
      "refs": [%*{"source": "canonical", "id": conv & ":000003"},
               conv & ":000001", "other:000003", conv & ":999999"],
      "callIds": ["call-abc"]}, 10_000)
    check("context_release accepts a canonical tool result and callIds, refuses the rest",
          rel{"ok"}.getBool(false) and rel{"accepted"}.len == 2 and
          conv & ":000003" in $rel{"accepted"} and
          "call-abc" in $rel{"accepted"} and
          rel{"refused"}.len == 3, $rel)
    check("context_release says it is only a preference",
          rel{"note"}.getStr("").contains("only when context is reduced"), $rel)
    let bad = call(nc, "recall", "context_release", %*{"callIds": []}, 10_000)
    check("context_release refuses an empty or session-less call",
          not bad{"ok"}.getBool(true), $bad)

  block exchangeTests:
    let rows = [
      %*{"role":"assistant", "reasoning":"PRIVATE", "tool_calls":[
        {"id":"a","function":{"name":"one","arguments":"hello"}},
        {"id":"b","function":{"name":"two","arguments":repeat("x",5000)}}]},
      %*{"role":"tool","tool_call_id":"b","content":"second [full output: missing]"},
      %*{"role":"tool","tool_call_id":"a","content":"first"},
      %*{"role":"assistant","tool_calls":[{"id":"a","function":{"name":"three"}}]}]
    for i, row in rows:
      discard call(nc, "store", "put", %*{"kind":"message",
        "id":conv & ":00000" & $(5+i), "value":row}, 5000)
    template openPair(num, cid: string): JsonNode =
      call(nc, "recall", "context_recall", %*{"mode":"exchange", "session":conv,
        "callId":cid, "ref":{"source":"canonical","id":conv & ":00000" & num}}, 5000)
    let choices = openPair("5", "")
    check("parallel calls offer selection", choices{"choices"}.len == 2, $choices)
    let first = openPair("7", "")
    check("pair by id from result", "hello" in first{"text"}.getStr and
      "first" in first{"text"}.getStr and "PRIVATE" notin $first and
      "second" notin $first, $first)
    let second = openPair("5", "b")
    check("bounded pair from call", "second" in second{"text"}.getStr and
      second{"text"}.getStr.len < 4096 and second{"spillRef"} == nil, $second)
    let missing = openPair("8", "")
    check("unanswered group stays partial", missing{"partial"}.getBool, $missing)
    let foreign = call(nc,"recall","context_recall", %*{"mode":"exchange",
      "__session":{"session":"other"}, "ref":{"source":"canonical","id":conv & ":000007"}},5000)
    check("exchange respects session", not foreign{"ok"}.getBool, $foreign)
    let empty = call(nc,"recall","context_recall", %*{"mode":"history","session":conv},5000)
    check("history before compaction", empty{"ok"}.getBool and empty{"items"}.len == 0, $empty)

  report("RECALL TEST")

main()
