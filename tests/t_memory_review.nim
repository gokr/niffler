## The write side of durable memory (structural review after a checkpoint).
##
## Recall is automatic; `memory_remember` is only ever called if the model thinks
## to call it. Everything downstream — `memory_search`, the injected blocks, the
## spend meter's evidence — is worthless if nothing is ever written, and until
## now the only thing prompting a write was the prompt hint. A long conversation
## that never thinks about memory learns nothing.
##
## The one moment the harness KNOWS something was learned is a checkpoint: a
## compaction or trim has just removed history, so the request itself is cheap
## and a model that ignores it loses the knowledge it is holding.
##
## Contracts:
##
##  1. the prompt is rendered by the MEMORY COMPONENT and appended by the
##     RUNNER as ordinary history (a `memoryReview` marker on a user message);
##  2. it is append-only: no `reset:*`, no prefix change;
##  3. it is one-shot per trigger and rate-limited — never one per round;
##  4. a missing/broken memory component costs the nudge, never the turn;
##  5. a conversation that never compacted gets nothing.
##
## Real harness, real compactor, mock LLM.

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

proc reviewMarks(nc: NatsConnection, conv: string): seq[JsonNode] =
  result = @[]
  let r = call(nc, "store", "list",
    %*{"kind": "message", "idPrefix": conv & ":", "limit": 1000}, 15_000)
  if r{"ok"}.getBool(false) and r{"items"} != nil:
    for item in r["items"]:
      let v = item{"value"}
      if v{"memoryReview"} != nil: result.add v

proc seedBulk(nc: NatsConnection, conv: string) =
  ## A body of history large enough to force the compaction ladder.
  var seqNo = 1
  for pair in 0 ..< 10:
    let id = conv & ":" & align($seqNo, 6, '0')
    discard call(nc, "store", "put",
      %*{"kind": "message", "id": id,
         "value": {"role": "user",
                   "content": "old request " & $pair & " " & repeat("u", 2200),
                   "conversationId": conv, "createdAt": epochTime()}}, 10_000)
    inc seqNo
    let id2 = conv & ":" & align($seqNo, 6, '0')
    discard call(nc, "store", "put",
      %*{"kind": "message", "id": id2,
         "value": {"role": "assistant",
                   "content": "old reply " & $pair & " " & repeat("a", 2200),
                   "conversationId": conv, "createdAt": epochTime()}}, 10_000)
    inc seqNo

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  for bin in ["niffler", "session"]:
    if not fileExists(repoRoot / "var" / "bin" / bin):
      fail("missing " & bin & " — run `make build` first")
      quit(1)
  let sandbox = newCoreSandbox("memreview",
    ["store", "bash", "llm", "memory", "compaction"])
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
    extra = @[("NIF_AUTO_APPROVE", "1"), ("NIF_TRUST", "always"),
              ("NIF_MOCK_CTX", "16000"), ("NIF_CTX_RESERVE", "7000")],
    logFile = root / "var" / "test-logs" / "core.log")
  defer: stopProcess(coreProc)
  doAssert waitComponent(nc, "store"), "store did not register"
  doAssert waitComponent(nc, "llm"), "llm did not register"
  doAssert waitComponent(nc, "memory"), "memory did not register"
  doAssert waitComponent(nc, "compaction"), "compaction did not register"

  # The renderer is on the component, not core: one writer, one wording.
  let rendered = call(nc, "memory", "memory_review_prompt",
    %*{"trigger": "compact", "workspace": root}, 20_000)
  check("the component renders the review prompt",
        rendered{"ok"}.getBool(false) and rendered{"available"}.getBool(false),
        $rendered)
  let text = rendered{"block"}.getStr("")
  check("the prompt asks for judgement, not a summary",
        text.contains("verified") and text.contains("non-obvious") and
        text.contains("actionable"), text)
  check("it names the four criteria a fact must meet",
        text.contains("durable") and text.contains("not guessed"), text)
  check("it tells the model to look before writing a duplicate",
        text.contains("memory_search"), text)
  check("and that doing nothing is a normal answer",
        text.contains("normal answer"), text)
  check("the prompt names the trigger it was rendered for",
        rendered{"trigger"}.getStr("") == "compact", $rendered)

  # --- 1. a compaction queues and appends the review ---------------------
  let conv = "memrev-" & $int(epochTime())
  discard call(nc, "store", "put",
    %*{"kind": "conversation", "id": conv,
       "value": {"createdAt": epochTime(), "title": "memory review fixture",
                 "cwd": root, "systemPrompt": "Small frozen system prompt"}},
    10_000)
  seedBulk(nc, conv)
  let turn = call(nc, "core", "session",
    %*{"sessionId": conv, "content": "continue"}, 240_000)
  check("the turn that compacts completes",
        turn{"turnError"}.getStr("").len == 0, $turn)
  var marks = reviewMarks(nc, conv)
  # A compaction happened in this harness (the fixture is deliberately over
  # budget); only then does the review make sense.
  let projection = call(nc, "store", "get",
    %*{"kind": "context_projection", "id": conv}, 10_000)
  let compacted = projection{"ok"}.getBool(false) and
                  projection{"value"}{"generation"}.getInt(0) >= 1
  check("the fixture really did compact (so this test is not vacuous)",
        compacted, "no context_projection was written")
  if compacted:
    check("the review prompt was appended as a USER message",
          marks.len == 1 and marks[0]{"role"}.getStr("") == "user", $marks.len)
    if marks.len == 1:
      check("it carries the component's text",
            marks[0]{"content"}.getStr("").contains("verified"),
            marks[0]{"content"}.getStr(""))
      check("it records the trigger that produced it",
            marks[0]{"memoryReview"}{"trigger"}.getStr("").len > 0,
            $marks[0]{"memoryReview"})
      check("and the display identity a UI can render",
            marks[0]{"memoryReview"}{"operation"}.getStr("") == "review",
            $marks[0]{"memoryReview"})
    # One per trigger, not one per round: the next quiet turn must not repeat.
    discard call(nc, "core", "session",
      %*{"sessionId": conv, "content": "and continue"}, 240_000)
    marks = reviewMarks(nc, conv)
    check("a quiet turn does NOT repeat the prompt",
          marks.len == 1, $marks.len)

  # --- 2. a conversation that never compacts gets nothing ----------------
  let quiet = conv & "-quiet"
  discard call(nc, "core", "session",
    %*{"sessionId": quiet, "content": "short and sweet"}, 120_000)
  check("a conversation under budget is never prompted",
        reviewMarks(nc, quiet).len == 0, $reviewMarks(nc, quiet).len)

  # --- 3. a missing memory component costs the nudge, never the turn -----
  let killed = call(nc, "core", "kill", %*{"name": "memory"}, 20_000)
  check("the memory component can be killed", killed{"error"} == nil, $killed)
  let mid = conv & "-mid"
  discard call(nc, "store", "put",
    %*{"kind": "conversation", "id": mid,
       "value": {"createdAt": epochTime(), "title": "mid conversation",
                 "cwd": root, "systemPrompt": "Small frozen system prompt"}},
    10_000)
  seedBulk(nc, mid)
  let midTurn = call(nc, "core", "session",
    %*{"sessionId": mid, "content": "continue"}, 240_000)
  check("a compaction without the memory component still completes",
        midTurn{"turnError"}.getStr("").len == 0, $midTurn)
  check("and no review is invented for it",
        reviewMarks(nc, mid).len == 0, $reviewMarks(nc, mid).len)
  # The premise of the assertions below: this conversation must ACTUALLY have
  # lost history, or "the review lands later" is testing nothing. Asserted, not
  # assumed — the first version of this test flaked exactly here.
  let midProjection = call(nc, "store", "get",
    %*{"kind": "context_projection", "id": mid}, 10_000)
  let midCompacted = midProjection{"ok"}.getBool(false) and
                     midProjection{"value"}{"generation"}.getInt(0) >= 1
  check("the memory-less conversation really did compact",
        midCompacted, "no context_projection for " & mid)
  let respawned = call(nc, "core", "spawn",
    %*{"name": "memory", "binary": sandbox.sandboxBin("memory")}, 30_000)
  check("the memory component can be respawned", respawned{"error"} == nil,
        $respawned)
  var back = false
  for i in 0 ..< 100:
    let snap = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
    if snap{"components"}{"memory"} != nil: back = true; break
    sleep(200)
  check("the respawned component re-registers", back, "")
  # The trigger stayed queued while nobody could render it, so the next turn
  # that crosses a boundary still gets its one prompt.
  discard call(nc, "core", "session",
    %*{"sessionId": mid, "content": "again"}, 240_000)
  check("the queued review lands once the component is back",
        reviewMarks(nc, mid).len == 1, $reviewMarks(nc, mid).len)

  report("MEMORY REVIEW")

main()
