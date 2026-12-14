## The durable objective record, end to end (issue #52).
##
## A compaction checkpoint is a MODEL'S PARAPHRASE of history. This suite proves
## the thing the whole feature exists for: after the history has been
## summarized, the conversation STILL carries the objective in the user's own
## words — because the authoritative record was appended as history, not
## because the summarizer happened to preserve it.
##
## Contracts, in order:
##
##  1. the tool surface: declare → read back → amend, with revisions;
##  2. a model may not overwrite a record a HUMAN corrected (the rule that makes
##     a correction survive), and a stale compare-and-set base is refused;
##  3. the record enters the conversation as APPENDED HISTORY — a `role: user`
##     message carrying a `goal` marker — and is NOT re-appended on every turn;
##  4. after a compaction the objective is restated VERBATIM (the baseline
##     shape) even though the span that carried the user's request is gone;
##  5. no `reset:*` is emitted for a goal change: a revision moves the request
##     TAIL, so the prompt cache survives a change of mind;
##  6. killing and respawning the component loses nothing (the store is the
##     record), and a conversation with no goal at all is unaffected.
##
## Uses the deterministic mock LLM and a REAL harness so the runner's drain,
## the projection and the store are all the shipping ones.

import std/[json, os, osproc, strtabs, strutils, times]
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

proc getDoc(nc: NatsConnection, kind, id: string): JsonNode =
  let r = call(nc, "store", "get", %*{"kind": kind, "id": id}, 10_000)
  if r{"ok"}.getBool(false): r{"value"} else: nil

proc messageTexts(nc: NatsConnection, conv: string): seq[tuple[role: string,
                                                              goal: JsonNode,
                                                              content: string]] =
  let r = call(nc, "store", "list",
    %*{"kind": "message", "idPrefix": conv & ":", "limit": 1000}, 15_000)
  if r{"ok"}.getBool(false) and r{"items"} != nil:
    for item in r["items"]:
      let v = item{"value"}
      result.add((role: v{"role"}.getStr(""),
                  goal: v{"goal"}, content: v{"content"}.getStr("")))

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  for name in ["niffler", "session", "cli"]:
    if not fileExists(repoRoot / "var" / "bin" / name):
      fail("missing " & name & " binary — run `make build` first")
      quit(1)

  # The goal component plus what a compaction needs; `goal` is optional in the
  # manifest, so a suite that wants it must name it.
  let sandbox = newCoreSandbox("goal", ["store", "bash", "llm", "goal",
                                       "compaction", "recall"])
  let root = sandbox.root
  defer:
    if getEnv("NIF_TEST_KEEP") != "1": removeDir(root)
  discard fixtureBin(sandbox, "llm", repoRoot / "tests" / "mock_llm.nim",
                     prebuiltName = "fixture-mock-llm")
  discard fixtureBin(sandbox, "fixture-compaction",
                     repoRoot / "tests" / "compaction_contract" / "fixture.nim")

  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()
  let coreProc = startComponent(sandbox.sandboxBin("niffler"), url, root = root,
    extra = @[("NIF_AUTO_APPROVE", "1"), ("NIF_MOCK_CTX", "16000"),
              ("NIF_CTX_RESERVE", "7000")],
    logFile = root / "var" / "test-logs" / "core-goal.log")
  defer: stopProcess(coreProc)
  doAssert waitComponent(nc, "store"), "store did not register"
  doAssert waitComponent(nc, "goal"), "goal did not register"
  doAssert waitComponent(nc, "llm"), "mock llm did not register"

  let conv = "goal-" & $int(epochTime())

  # A BULK history under the conversation, so the compaction ladder actually
  # fires on the first turn. Without it the conversation sits comfortably under
  # the 16k window and the citation half of this suite proves nothing — which is
  # exactly what happened before this seeding was added (the suite reported
  # "citation is unproven" rather than passing silently).
  proc seedBulk(convId: string) =
    var seqNo = 1
    for pair in 0 ..< 8:
      let id = convId & ":" & align($seqNo, 6, '0')
      discard call(nc, "store", "put",
        %*{"kind": "message", "id": id,
           "value": {"role": "user",
                     "content": "old objective " & $pair & " " &
                                repeat("u", 2200),
                     "conversationId": convId, "createdAt": epochTime()}},
        10_000)
      inc seqNo
      let id2 = convId & ":" & align($seqNo, 6, '0')
      discard call(nc, "store", "put",
        %*{"kind": "message", "id": id2,
           "value": {"role": "assistant",
                     "content": "old result " & $pair & " " &
                                repeat("a", 2200),
                     "conversationId": convId, "createdAt": epochTime()}},
        10_000)
      inc seqNo
  # The header must exist before the seeding: a runner reading a conversation
  # whose header appears mid-load would pin a different cwd.
  discard call(nc, "store", "put",
    %*{"kind": "conversation", "id": conv,
       "value": {"createdAt": epochTime(), "title": "goal fixture",
                 "systemPrompt": "Small frozen system prompt"}}, 10_000)
  seedBulk(conv)

  # A tool call dispatched by the conversation's OWN runner — the path the model
  # takes, minus the model. `session {invoke}` is the real dispatch gate, so the
  # goal tools' `sessionId: true` context is core's, never the test's.
  proc invoke(session, tool: string, args: JsonNode,
              timeoutMs = 60_000): JsonNode =
    let data = callEnvelope("session",
      %*{"sessionId": session,
         "invoke": {"tool": tool, "arguments": args}}, "goaltest").encode()
    var msg: ptr natsMsg
    let st = natsConnection_Request(addr msg, nc.conn, "svc.core.call",
                                    data.cstring, data.len.cint,
                                    timeoutMs.int64)
    if not checkStatus(st): return %*{"error": "nats " & $st}
    let reply = decode($natsMsg_GetData(msg))
    natsMsg_Destroy(msg)
    if reply.kind == ekError:
      return %*{"error": reply.error{"message"}.getStr("component error")}
    reply.args

  proc inner(r: JsonNode): JsonNode =
    ## `session {invoke}` wraps a component's result in `{"result": …}`.
    if r{"result"} != nil: r{"result"} else: r

  # --- 1. declare, read back, amend -------------------------------------
  let declared = inner(invoke(conv, "goal_set", %*{
    "objective": "make the importer tolerate malformed CSV",
    "constraints": ["do not add a CSV library"],
    "acceptance": ["a malformed row is reported, not silently dropped"]}))
  check("a model can declare an objective", declared{"ok"}.getBool(false),
        $declared)
  check("the declaration lands at revision 1",
        declared{"revision"}.getInt(0) == 1, $declared)
  check("the declaration is attributed to the model",
        declared{"updatedBy"}.getStr("") == "model", $declared)

  let readBack = inner(invoke(conv, "goal_status", %*{}))
  check("the objective reads back verbatim",
        readBack{"goal"}{"objective"}.getStr("") ==
          "make the importer tolerate malformed CSV", $readBack)
  check("the constraints and acceptance survive",
        readBack{"goal"}{"constraints"}.len == 1 and
        readBack{"goal"}{"acceptance"}.len == 1, $readBack)
  check("the record governs the conversation", readBack{"governs"}.getBool(false),
        $readBack)

  let amended = inner(invoke(conv, "goal_update", %*{
    "acceptance": ["a malformed row is reported, not silently dropped",
                   "the happy path is unchanged"],
    "baseRevision": 1}))
  check("an amendment is accepted against the current base",
        amended{"ok"}.getBool(false) and amended{"revision"}.getInt(0) == 2,
        $amended)
  let stale = inner(invoke(conv, "goal_update", %*{
    "objective": "something else", "baseRevision": 1}))
  check("a stale base is refused, not silently applied",
        stale{"error"}.getStr("").contains("revision"), $stale)
  check("the record did not move", 
        inner(invoke(conv, "goal_status", %*{})){"revision"}.getInt(0) == 2)

  # --- 2. an amendment cannot erase what a human wrote -------------------
  # Simulate a human correction AT THE STORE (there is no human control in this
  # suite; the record shape is the contract, and the codec's writeVerdict is
  # what the component consults — t_goalrecord_unit pins that rule directly).
  var humanRec = getDoc(nc, "goal", conv & ":current").copy()
  humanRec["objective"] = %"import the Q3 ledger without losing rows"
  humanRec["revision"] = %3
  humanRec["updatedBy"] = %"user"
  humanRec["updatedAt"] = %epochTime()
  let putHuman = call(nc, "store", "put",
    %*{"kind": "goal", "id": conv & ":current", "value": humanRec}, 10_000)
  check("a human correction can be recorded", putHuman{"ok"}.getBool(false),
        $putHuman)
  # …and its history entry, which is what the component's own persistence does
  # for every write. Written here because this suite has no human control
  # surface to drive (goal_clear is the only human-only path, and it does not
  # take an objective); t_goalrecord_unit pins the resulting rules directly.
  discard call(nc, "store", "put",
    %*{"kind": "goal", "id": conv & ":rev" & align("3", 6, '0'),
       "value": humanRec}, 10_000)
  let overwrite = inner(invoke(conv, "goal_set", %*{
    "objective": "the model's preferred objective"}))
  check("a model may NOT overwrite a human-owned objective",
        overwrite{"error"}.getStr("").contains("USER"), $overwrite)
  let amendHuman = inner(invoke(conv, "goal_update", %*{
    "constraints": ["keep the ledger idempotent"]}))
  check("a model may NOT amend a human-owned objective either",
        amendHuman{"error"}.getStr("").contains("USER"), $amendHuman)
  check("the human's objective is untouched",
        getDoc(nc, "goal", conv & ":current"){"objective"}.getStr("") ==
          "import the Q3 ledger without losing rows")

  # --- 3/4/5. the record enters history, survives compaction, no rebuild --
  # A turn that forces the compaction ladder (a 16k window with a 7k reserve
  # and a seeded bulk history), carrying the objective through it.
  let turn1 = call(nc, "core", "session",
    %*{"sessionId": conv, "content": "keep going", "tools": ["bash"]},
    180_000)
  check("the turn with a governed objective completes",
        turn1{"turnError"}.getStr("").len == 0, $turn1)
  var goalBlocks: seq[tuple[role: string, goal: JsonNode, content: string]] = @[]
  for m in messageTexts(nc, conv):
    if m.goal != nil and m.goal.kind == JObject: goalBlocks.add m
  check("the objective was appended as a USER-role history message",
        goalBlocks.len >= 1 and goalBlocks[0].role == "user", $goalBlocks.len)
  check("the appended block carries the objective verbatim",
        goalBlocks.len >= 1 and
        goalBlocks[0].content.contains("import the Q3 ledger without losing rows"),
        (if goalBlocks.len > 0: goalBlocks[0].content else: "no block"))
  check("the block is marked with its revision and digest",
        goalBlocks.len >= 1 and goalBlocks[0].goal{"revision"} != nil and
        goalBlocks[0].goal{"digest"}.getStr("").len > 0,
        (if goalBlocks.len > 0: $goalBlocks[0].goal else: "no block"))
  let blocksAfterTurn1 = goalBlocks.len

  # A second, quiet turn must NOT re-append: the history already carries the
  # current revision, and repeating it every turn would be a pure token tax.
  let turn2 = call(nc, "core", "session",
    %*{"sessionId": conv, "content": "and again", "tools": ["bash"]},
    180_000)
  check("a quiet turn completes", turn2{"turnError"}.getStr("").len == 0, $turn2)
  var blocksAfterTurn2 = 0
  for m in messageTexts(nc, conv):
    if m.goal != nil and m.goal.kind == JObject: inc blocksAfterTurn2
  check("an unchanged objective is not re-appended",
        blocksAfterTurn2 == blocksAfterTurn1,
        $blocksAfterTurn1 & " -> " & $blocksAfterTurn2)

  # A revision CHANGE appends the new one (tail, not prefix).
  let putRev = call(nc, "store", "put",
    %*{"kind": "goal", "id": conv & ":current", "value": block:
      var v = getDoc(nc, "goal", conv & ":current").copy()
      v["revision"] = %4
      v["objective"] = %"import the Q3 ledger, and report every skipped row"
      v["updatedAt"] = %epochTime()
      v}, 10_000)
  check("a new revision can be recorded", putRev{"ok"}.getBool(false), $putRev)
  let turn3 = call(nc, "core", "session",
    %*{"sessionId": conv, "content": "continue", "tools": ["bash"]},
    180_000)
  check("the turn after a revision change completes",
        turn3{"turnError"}.getStr("").len == 0, $turn3)
  var latest = ""
  var sawChanged = false
  for m in messageTexts(nc, conv):
    if m.goal != nil and m.goal.kind == JObject:
      latest = m.content
      if m.goal{"revision"}.getInt(0) == 4: sawChanged = true
  check("the changed objective is appended and names the new text",
        sawChanged and latest.contains("report every skipped row"), latest)
  check("the changed block is the CHANGED shape, not a baseline",
        latest.contains("conversation_objective_changed"), latest)

  # --- 5b. a checkpoint CITES the objective, it does not paraphrase it ----
  # The failure this whole feature exists for: three generations of "summarize
  # the summary" and the objective is a paraphrase of a paraphrase. A checkpoint
  # may summarize progress; its `objective` field must come from the record.
  var projection: JsonNode = nil
  for i in 0 ..< 20:
    projection = getDoc(nc, "context_projection", conv)
    if projection != nil: break
    sleep(500)
  check("a committed checkpoint was produced in this conversation",
        projection != nil and projection{"generation"}.getInt(0) >= 1,
        (if projection == nil: "no context_projection record was written"
         else: $projection))
  if projection != nil:
    let cpObjective = projection{"checkpoint"}{"objective"}.getStr("")
    # Compare against the revision that was in force WHEN it compacted — the
    # compaction fired during the first turn, before the later revision change,
    # so comparing against the CURRENT record would be comparing across time and
    # would fail for the right reason on the wrong axis.
    # Every objective this conversation ever recorded, current revision
    # included: the checkpoint must cite one of them rather than produce a
    # sentence of its own.
    var cited: seq[string] = @[]
    let history = call(nc, "store", "list",
      %*{"kind": "goal", "idPrefix": conv & ":", "limit": 100}, 10_000)
    if history{"ok"}.getBool(false) and history{"items"} != nil:
      for item in history["items"]:
        let obj = item{"value"}{"objective"}.getStr("")
        if obj.len > 0 and obj notin cited: cited.add obj
    check("the checkpoint's objective is one of the RECORD's objectives",
          cpObjective in cited,
          "checkpoint: [" & cpObjective & "] record revisions: " & $cited)
    check("the checkpoint did not invent or paraphrase an objective",
          not cpObjective.contains("old objective"),
          "checkpoint: [" & cpObjective & "]")
    check("the checkpoint's objective is not a summary of the messages",
          cpObjective == "import the Q3 ledger without losing rows",
          "checkpoint: [" & cpObjective & "]")

  proc describeJson(node: JsonNode): string =
    ## A bounded failure detail. `toUgly` (what `$` calls) walks a node's
    ## children and SEGFAULTS on a nil one, and a failure message builds its
    ## string unconditionally — so an absent field would crash the very
    ## assertion that was meant to report it. A non-null object is safe;
    ## anything else is rendered by kind.
    if node == nil or node.kind == JNull: return "nil"
    if node.kind in {JObject, JArray}:
      for _, v in node:
        if v == nil: return "<null child>"
    $node

  # --- 5c. a goal revision does NOT move the frozen prefix ---------------
  # The record is appended history by design (AGENTS.md "Prompt-cache
  # discipline"): it must not rewrite the conversation's frozen system prompt
  # or its frozen direct tool schemas, and it must not emit a `reset:*` rebuild.
  # Asserted rather than left to a comment, and covering BOTH kinds of change:
  # a revision the conversation already sees (a normal append) and a revision
  # forced out of band. A change that quietly re-resolved the toolset would
  # still produce working turns and silently cost a cache rebuild per
  # conversation.
  proc prefixOf(session: string): JsonNode =
    var header: JsonNode = nil
    var tools: JsonNode = nil
    let h = call(nc, "store", "get", %*{"kind": "conversation", "id": session},
                 10_000)
    if h{"ok"}.getBool(false) and h{"value"} != nil:
      header = h{"value"}{"systemPrompt"}
    let t = call(nc, "store", "get",
      %*{"kind": "session", "id": session & ":tools"}, 10_000)
    if t{"ok"}.getBool(false): tools = t{"value"}{"direct"}
    %*{"systemPrompt": header, "direct": tools}

  let prefixBefore = prefixOf(conv)
  # A revision change through the real tool, not an out-of-band write.
  let bumped = inner(invoke(conv, "goal_set", %*{
    "objective": "import the Q3 ledger without losing a single row",
    "constraints": ["keep the ledger idempotent"],
    "acceptance": ["every skipped row is reported"]}))
  # The previous revision was human-owned, so this is refused; use a
  # conversation whose objective the model still owns for the prefix check.
  let prefixConv = conv & "-prefix"
  discard call(nc, "core", "session",
    %*{"sessionId": prefixConv, "content": "start", "tools": ["bash"]},
    180_000)
  let beforeChange = prefixOf(prefixConv)
  discard inner(invoke(prefixConv, "goal_set", %*{
    "objective": "a first objective"}))
  discard call(nc, "core", "session",
    %*{"sessionId": prefixConv, "content": "work", "tools": ["bash"]},
    180_000)
  let afterFirst = prefixOf(prefixConv)
  check("declaring an objective does not move the prefix",
        beforeChange == afterFirst,
        describeJson(beforeChange) & " -> " & describeJson(afterFirst))
  discard inner(invoke(prefixConv, "goal_update", %*{
    "status": "paused"}))
  discard call(nc, "core", "session",
    %*{"sessionId": prefixConv, "content": "again", "tools": ["bash"]},
    180_000)
  let afterSecond = prefixOf(prefixConv)
  check("a revision change does not move the prefix",
        afterFirst == afterSecond,
        describeJson(afterFirst) & " -> " & describeJson(afterSecond))
  check("the frozen system prompt is intact",
        afterSecond{"systemPrompt"}.kind == JString and
        afterSecond{"systemPrompt"}.getStr("").len > 0,
        describeJson(afterSecond))
  check("the frozen direct toolset is intact",
        afterSecond{"direct"} != nil and afterSecond{"direct"}.len > 0,
        describeJson(afterSecond))
  # The control is the SAME conversation before it had a goal: the prefix
  # SHAPE (systemPrompt + direct toolset keys) must already be present before
  # the objective existed, so the equality checks above can only be measuring
  # the append. A never-created conversation has no prefix at all, and
  # comparing against one would test the store's error path, not this.
  check("the prefix shape predates the objective",
        beforeChange != nil and beforeChange.kind == JObject and
        beforeChange.hasKey("systemPrompt") and beforeChange.hasKey("direct"),
        describeJson(beforeChange))
  discard prefixBefore
  discard bumped

  # --- 6. the component is disposable -----------------------------------
  # The record is the store's, so a kill+respawn loses nothing — the whole
  # reason the objective lives in a component instead of in a runner's memory.
  let beforeKill = getDoc(nc, "goal", conv & ":current")
  let killed = call(nc, "core", "kill", %*{"name": "goal"}, 20_000)
  check("the goal component can be killed", killed{"error"} == nil, $killed)
  let respawned = call(nc, "core", "spawn",
    %*{"name": "goal", "binary": sandbox.sandboxBin("goal")}, 30_000)
  check("the goal component can be respawned", respawned{"error"} == nil,
        $respawned)
  check("the record survived the component's death",
        getDoc(nc, "goal", conv & ":current"){"objective"}.getStr("") ==
          beforeKill{"objective"}.getStr(""))
  var goalBack = false
  for i in 0 ..< 100:
    let r = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
    if r{"components"}{"goal"} != nil: goalBack = true; break
    sleep(200)
  check("the respawned component re-registers", goalBack, "")

  # --- 7. a conversation with no objective is unaffected -----------------
  let plain = conv & "-plain"
  let plainTurn = call(nc, "core", "session",
    %*{"sessionId": plain, "content": "just work", "tools": ["bash"]},
    180_000)
  check("a conversation with no goal runs normally",
        plainTurn{"turnError"}.getStr("").len == 0, $plainTurn)
  var strayBlocks = 0
  for m in messageTexts(nc, plain):
    if m.goal != nil and m.goal.kind == JObject: inc strayBlocks
  check("and no goal block is invented for it", strayBlocks == 0, $strayBlocks)

  report("GOAL")

main()
