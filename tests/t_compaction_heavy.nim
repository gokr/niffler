## t_compaction_heavy — compaction of a span that carries IMAGES and too many
## tokens to summarize in one auxiliary request.
##
## Two live failures on conv-1798508748574757888-1945044-80 (the worktree fork
## of a 3508-message rockrun conversation, 524288-token window):
##
##   1. every attempt died with `compactor call failed: key not in object`.
##      core's snapshotForm keeps `attachments` and DELETES `attachText`, and
##      the compactor called `delete("attachText")` unconditionally — Nim's
##      JsonNode.delete raises KeyError on an absent key, the handler aborted
##      and answered an error envelope. No compaction could ever commit on a
##      conversation that ever attached an image.
##
##   2. even without the crash, the covered span (~1.29M tokens) went to the
##      SAME 524288-token model as ONE auxiliary request, because the only
##      bound was a TOTAL input budget of `target * maxLlmCalls` (~1.8M).
##
## This test builds exactly that shape — tool results with image attachments
## in the covered span, and a span far larger than the aux model's window —
## and asserts the shipped compactor commits anyway:
##   * the image row is summarized without aborting;
##   * NO auxiliary request exceeds the model window (the enforcing mock
##     refuses at it, so a passing turn proves nothing overflowed);
##   * the span was consolidated over SEVERAL calls, merged into one
##     checkpoint, and the projection committed;
##   * the checkpoint keeps the conversation's objective.

import std/[json, os, osproc, strutils, times]
import natsnim
import helpers

proc waitComponent(nc: NatsConnection, name: string, secs = 30): bool =
  for i in 0 ..< secs * 5:
    try:
      let snap = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
      if snap{"components"}{name} != nil: return true
    except CatchableError:
      discard
    sleep(200)

proc stopHard(p: var Process) =
  if p != nil and p.running():
    p.terminate()
    sleep(800)
    if p.running(): p.kill()
    sleep(300)
  if p != nil: p.close()
  p = nil

proc putDoc(nc: NatsConnection, kind, id: string, value: JsonNode) =
  let r = call(nc, "store", "put",
    %*{"kind": kind, "id": id, "value": value}, 10_000)
  doAssert r{"ok"}.getBool(false), "put " & kind & "/" & id & ": " & $r

proc getDoc(nc: NatsConnection, kind, id: string): JsonNode =
  let r = call(nc, "store", "get", %*{"kind": kind, "id": id}, 10_000)
  if r{"ok"}.getBool(false): r{"value"} else: nil

proc requestLog(path: string): seq[JsonNode] =
  if not fileExists(path): return
  for line in lines(path):
    let trimmed = line.strip()
    if trimmed.len > 0:
      try: result.add(parseJson(trimmed))
      except CatchableError: discard

proc seedImageAndBulk(nc: NatsConnection, convId: string, seqStart: int,
                      pairs: int, bodyBytes: int,
                      toolBytes: int, toolGroups = 1): int =
  ## Completed turns whose tool results are BIG (so the covered span cannot be
  ## summarized in one request) and whose FIRST tool result carries an image
  ## attachment with NO `attachText` — exactly the stored shape
  ## `snapshotForm` produces and the one that raised KeyError.
  result = seqStart
  for pair in 0 ..< pairs:
    putDoc(nc, "message", convId & ":" & align($result, 6, '0'),
      %*{"role": "user",
         "content": "WORK-OBJECTIVE-MARKER " & $pair & " " &
                    repeat("u", bodyBytes),
         "conversationId": convId, "createdAt": epochTime(),
         "turnId": "turn-" & $pair})
    inc result
    # ONE assistant message with N parallel tool calls, then one tool result
    # per call id: a repeated call id makes core's tool-pair repair drop the
    # results as unpaired, which would hide the size this fixture is about.
    var calls = newJArray()
    for g in 0 ..< toolGroups:
      calls.add(%*{"id": "call-" & $pair & "-" & $g, "type": "function",
                   "function": {"name": "bash",
                                "arguments": "{\"command\":\"true\"}"}})
    putDoc(nc, "message", convId & ":" & align($result, 6, '0'),
      %*{"role": "assistant", "content": newJNull(), "tool_calls": calls,
         "conversationId": convId, "createdAt": epochTime(),
         "turnId": "turn-" & $pair})
    inc result
    for g in 0 ..< toolGroups:
      var toolMsg = %*{"role": "tool", "tool_call_id": "call-" & $pair & "-" & $g,
                       "name": "bash",
                       "content": "tool output " & $pair & "/" & $g & " " &
                                  repeat("t", toolBytes),
                       "conversationId": convId, "createdAt": epochTime(),
                       "turnId": "turn-" & $pair}
      if g == 0 and (pair == 0 or pair == 3):
        # The stored attachment shape: refs, NO attachText (core's snapshotForm
        # dropped it before hashing the row).
        toolMsg["attachments"] = %*[{"id": convId & ":" & $pair & ":a0",
                                     "name": "shot" & $pair & ".png",
                                     "mimeType": "image/png", "bytes": 4000,
                                     "b64": 5, "width": 1280, "height": 720}]
        toolMsg["imageCount"] = %1
      putDoc(nc, "message", convId & ":" & align($result, 6, '0'), toolMsg)
      inc result
    putDoc(nc, "message", convId & ":" & align($result, 6, '0'),
      %*{"role": "assistant",
         "content": "turn " & $pair & " settled " & repeat("a", 200),
         "conversationId": convId, "createdAt": epochTime(),
         "turnId": "turn-" & $pair})
    inc result

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  for name in ["niffler", "session", "store-sqlite", "bash", "cli"]:
    if not fileExists(repoRoot / "var" / "bin" / name):
      fail("missing " & name & " binary — run `make build` first")
      quit(1)

  let sandbox = newCoreSandbox("compactionheavy",
    ["store", "bash", "llm", "compaction", "recall"])
  let root = sandbox.root
  defer:
    if getEnv("NIF_CONF_KEEP", "0") != "1": removeDir(root)
    else: echo "KEPT ", root
  discard fixtureBin(sandbox, "llm", repoRoot / "tests" / "mock_llm.nim",
                     prebuiltName = "fixture-mock-llm")

  let logPath = root / "mock-requests.log"
  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()
  # The aux model's window is SMALL on purpose: a single-request summarizer
  # would blow it (the mock refuses) while the chunked one fits. The reserve
  # mirrors the live 524288/65536 shape so admission fires compaction rather
  # than a trim.
  let window = 30000
  let extra = @[
    ("NIF_AUTO_APPROVE", "1"),
    ("NIF_MOCK_CTX", $window),
    ("NIF_CTX_RESERVE", "4000"),
    ("NIF_MOCK_LOG", logPath),
    ("NIF_COMPACTION_TOOL", "compaction_propose")]
  var coreProc = startComponent(sandbox.sandboxBin("niffler"), url,
    root = root, extra = extra,
    logFile = root / "var" / "test-logs" / "core-compaction-heavy.log")
  defer: coreProc.stopHard()
  doAssert waitComponent(nc, "store"), "store did not register"
  doAssert waitComponent(nc, "llm"), "mock llm did not register"
  doAssert waitComponent(nc, "compaction"), "compaction did not register"

  let convId = "conv-heavy-" & $int(epochTime())
  putDoc(nc, "conversation", convId,
    %*{"createdAt": epochTime(), "systemPrompt": "Small frozen system prompt",
       "modelOverride": "mock-parent-model", "title": "heavy span fixture"})
  # 6 completed turns, each with 8 tool results of 6000 chars. Every result
  # stays BELOW core's 8192-char middle-prune threshold on purpose, so the
  # honest size of the spanned history survives admission and the compactor
  # really faces ~72k tokens: far over the window as ONE auxiliary request,
  # chunkable in a handful.
  discard seedImageAndBulk(nc, convId, 1, 6, 400, 6_000, toolGroups = 8)

  # The image row itself must be in the snapshot the compactor reads. Assert
  # the stored shape we rely on: attachments present, attachText absent.
  let stored = getDoc(nc, "message", convId & ":000003")
  check("the fixture seeds an attachment row with no attachText",
        stored != nil and stored{"attachments"} != nil and
        stored{"attachText"} == nil, $stored)

  let turn = call(nc, "core", "session",
    %*{"sessionId": convId, "content": "CURRENT-OBJECTIVE-HEAVY",
       "tools": ["bash"]}, 300_000)
  check("the turn completes (compaction did not abort)",
        turn{"turnError"}.getStr("").len == 0, turn{"turnError"}.getStr(""))
  check("no 'key not in object' failure anywhere in the turn",
        not ($turn).contains("key not in object"), $turn)

  let projection = getDoc(nc, "context_projection", convId)
  check("an image-carrying span still commits a checkpoint projection",
        projection != nil and projection{"generation"}.getInt(0) == 1,
        (if projection == nil: "projection missing" else: $projection))
  check("the checkpoint keeps the conversation objective",
        projection != nil and
        projection{"checkpoint"}{"objective"}.getStr("").contains(
          "WORK-OBJECTIVE-MARKER"),
        (if projection == nil: "" else:
          projection{"checkpoint"}{"objective"}.getStr("")))
  check("the settled snapshot was cleaned up",
        call(nc, "store", "list",
          %*{"kind": "compaction_input", "idPrefix": convId & ":", "limit": 100},
          10_000){"items"}.len == 0)

  let log = requestLog(logPath)
  var compactionCalls = 0
  var largest = 0
  var mergedPartial = false
  var imageElisions = 0
  for row in log:
    if row{"purpose"}.getStr("") != "compaction": continue
    inc compactionCalls
    let count = row{"estimate"}.getInt(0)
    if count > largest: largest = count
    if row{"partialCheckpoint"}.getInt(0) > 0: mergedPartial = true
    imageElisions = max(imageElisions, row{"imageElisions"}.getInt(0))
  check("an over-window span is consolidated over several auxiliary calls",
        compactionCalls > 1, $compactionCalls)
  check("a later call carries the partial checkpoint it merges into",
        mergedPartial, $compactionCalls)
  # The enforcing mock refuses anything over its window, so a completed turn
  # already proves the fit; assert it directly too, because that is the rule.
  check("no auxiliary compaction request exceeded the model window",
        largest <= window and largest > 0, $largest)
  # The image row's TEXT — never its pixels — is what the summarizer was given.
  # At least one image row is inside the summarized span and reaches the
  # summarizer as text. (Which chunks carry it depends on the cut the compactor
  # chose; the point is that an image row is SUMMARIZABLE at all, which is
  # exactly what used to abort the handler.)
  check("an image-carrying row reached the summarizer as elided text",
        imageElisions >= 1, $imageElisions)
  var pixelsSent = false
  for row in log:
    if row{"purpose"}.getStr("") == "compaction" and
        row{"imageParts"}.getInt(0) > 0:
      pixelsSent = true
  check("the summarizer was never sent image parts", not pixelsSent)

  report("compaction heavy span")

when isMainModule:
  main()
