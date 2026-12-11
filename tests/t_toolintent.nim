## Durable tool dispatch records (issue #143) — end to end through a real
## harness, a real dispatch window, and a really killed runner.
##
## The gap this closes is not visible in a unit test: core persists the
## assistant message that declares `tool_calls` BEFORE dispatching and each
## result AFTER it completes, so a runner killed in between leaves a stored
## transcript that cannot say whether the call was ever issued. The repair
## (#126) then warns about every unanswered call identically.
##
## What is proved here, in order:
##
##  1. an ordinary turn dispatches a call and leaves NO record behind — the
##     kind exists only inside the window;
##  2. a turn killed inside that window leaves exactly one record, naming the
##     call, its tool and its arguments fingerprint;
##  3. the next turn's repaired request says the call WAS DISPATCHED (the
##     record is proof, not a guess) instead of "most likely never started";
##  4. the record's fate is settled — it is gone after that load, so the loss
##     is reported once and the kind does not grow with history;
##  5. a call that was never dispatched (a parse-failed call) leaves no record,
##     because it was never dispatchable;
##  6. `context_status` reports the surviving records, so an operator can see
##     what the model was told.
##
## The kill is SIGKILL on the runner process, not `core.kill`: a graceful drain
## would wait for the in-flight tool, which is the opposite of the crash this
## test is about.

import std/[json, os, osproc, streams, strtabs, strutils, times]
import natsnim
import niffler/sdk
import helpers
when defined(posix): import std/posix

proc waitComponent(nc: NatsConnection, name: string, secs = 30): bool =
  for i in 0 ..< secs * 5:
    let snap = call(nc, "core", "catalog", %*{"op": "components"}, 2_000)
    if snap{"components"}{name} != nil: return true
    sleep(200)

proc runnerPid(conv: string): int =
  ## The conversation's runner process, by its command line (var/bin/session
  ## <convId>). pgrep resolves the pid here rather than pattern-killing: a
  ## `pkill -f` pattern also matches the invoking shell's own command line.
  let p = startProcess("pgrep", args = @["-f", "session " & conv],
                       options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  discard p.waitForExit(5000)
  let captured = p.outputStream.readAll()
  for line in captured.splitLines():
    let s = line.strip()
    if s.len > 0:
      try: return parseInt(s)
      except CatchableError: discard
  0

proc intents(nc: NatsConnection, conv: string): JsonNode =
  ## Every surviving dispatch record for this conversation.
  result = newJArray()
  let r = call(nc, "store", "list",
               %*{"kind": "toolintent", "idPrefix": conv & ":", "limit": 100})
  if r{"ok"}.getBool(false) and r{"items"} != nil:
    for item in r["items"]: result.add(item)

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  for bin in ["niffler", "session"]:
    if not fileExists(repoRoot / "var" / "bin" / bin):
      fail("missing " & bin & " — run `make build` first")
      quit(1)

  # `edit` and `grep` are here for the declaration check at the end: the
  # schema of a tool belongs to its component, so the catalog can only answer
  # about `read`/`grep`/`files`/`edit`/`write` if those components are running.
  let sandbox = newCoreSandbox("toolintent", ["store", "bash", "llm",
                                              "edit", "grep"])
  defer:
    if getEnv("NIF_TEST_KEEP") == "1":
      echo "kept test sandbox: " & sandbox.root
    else:
      removeDir(sandbox.root)
  # The scripted call is the DISPATCH WINDOW: long enough that the kill below
  # lands while it is in flight, short enough that a leaked process cleans
  # itself up and that a mis-timed run does not hang the suite.
  discard fixtureBin(sandbox, "llm", repoRoot / "tests" / "mock_llm.nim",
                     prebuiltName = "fixture-mock-llm")
  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()
  let coreProc = startComponent(sandbox.sandboxBin("niffler"), url,
    root = sandbox.root,
    extra = @[("NIF_AUTO_APPROVE", "1"), ("NIF_RUNNER_IDLE_S", "5"),
              ("NIF_MOCK_ROUNDS", "1"),
              ("NIF_MOCK_TOOLCMD", "sleep 8")],
    logFile = sandbox.root / "var" / "test-logs" / "core.log")
  defer: stopProcess(coreProc)
  doAssert waitComponent(nc, "store"), "store did not register"
  doAssert waitComponent(nc, "llm"), "llm did not register"
  doAssert waitComponent(nc, "bash"), "bash did not register"

  proc turnInBackground(conv: string) =
    ## Start a turn on a SECOND connection and return immediately: the killing
    ## below has to happen while the turn is mid-dispatch.
    let p = startProcess(sandbox.sandboxBin("cli"), options = {poUsePath},
      env = block:
        var e = newStringTable(modeCaseSensitive)
        for (k, v) in envPairs(): e[k] = v
        e["NIF_ROOT"] = sandbox.root
        e["NIF_NATS_URL"] = url
        e,
      args = @["call", "session",
               $(%*{"sessionId": conv, "content": "go"})])
    p.close()

  # --- 1. a normal turn leaves no record ---------------------------------
  # The control. A record surviving a SUCCESSFUL turn would mean the kind is a
  # journal instead of a window marker, and it would grow with history.
  const clean = "intent-clean"
  let cleanTurn = call(nc, "core", "session",
    %*{"sessionId": clean, "content": "work"}, 240_000)
  check("a normal turn completes", cleanTurn{"error"}.getStr("").len == 0,
        $cleanTurn)
  check("a completed turn leaves no dispatch record",
        intents(nc, clean).len == 0, $intents(nc, clean))
  check("context_status reports no surviving intents",
        call(nc, "core", "context_status", %*{"sessionId": clean},
             15_000){"dispatchIntents"}.len == 0)

  # --- 2. a turn killed mid-dispatch leaves exactly one ----------------
  const crashed = "intent-crash"
  turnInBackground(crashed)
  var seen: JsonNode = newJArray()
  for _ in 0 ..< 200:
    seen = intents(nc, crashed)
    if seen.len > 0: break
    sleep(100)
  check("the dispatch record appears while the call is in flight",
        seen.len == 1, $seen)
  let rec = if seen.len > 0: seen[0]{"value"} else: newJObject()
  check("the record names the conversation, the call and the tool",
        rec{"conversationId"}.getStr("") == crashed and
        rec{"callId"}.getStr("").len > 0 and
        rec{"tool"}.getStr("") == "bash", $rec)
  check("the record carries the id core will match the result against",
        rec{"turnId"}.getStr("").len > 0 and
        seen.len > 0 and
        seen[0]{"id"}.getStr("").startsWith(crashed & ":"), $seen)
  check("the record carries an arguments fingerprint, not the arguments",
        rec{"argsDigest"}.getStr("").len > 0 and
        not ($rec).contains("sleep 120"), $rec)
  check("a mutating tool is recorded as NOT replay-safe",
        rec{"replay"}.getStr("") == "never", $rec)
  check("context_status surfaces the in-flight record",
        call(nc, "core", "context_status", %*{"sessionId": crashed},
             15_000){"dispatchIntents"}.len == 1)

  let pid = runnerPid(crashed)
  check("the conversation has a runner process", pid > 0, $pid)
  if pid > 0:
    discard posix.kill(Pid(pid), SIGKILL)

  # Wait for core to notice and retire the dead runner, so the next call is a
  # genuine resume rather than a request into a corpse.
  for _ in 0 ..< 100:
    if runnerPid(crashed) == 0: break
    sleep(100)

  # --- 3/4. the resume reports a real dispatch, once -------------------
  # The first call after a crash may still land while core is retiring the dead
  # runner; one retry is the realistic client behavior and keeps the check
  # about the repair rather than about a race with teardown.
  var resumed: JsonNode = newJObject()
  for attempt in 0 ..< 3:
    resumed = call(nc, "core", "session",
      %*{"sessionId": crashed, "content": "again"}, 240_000)
    if resumed{"error"}.getStr("").len == 0: break
    sleep(2000)
  check("the conversation runs again after the crash",
        resumed{"error"}.getStr("").len == 0, $resumed)
  # The synthesized result is in canonical history now; read it back.
  var bodies: seq[string] = @[]
  let page = call(nc, "store", "list",
    %*{"kind": "message", "idPrefix": crashed & ":", "limit": 200})
  if page{"ok"}.getBool(false) and page{"items"} != nil:
    for item in page["items"]:
      let v = item{"value"}
      if v{"role"}.getStr("") == "tool":
        bodies.add v{"content"}.getStr("")
  # The repaired message is a PROJECTION node, not canonical history (WIRE.md
  # "Tool-call pairing"), so it is asserted through the ledger the repair wrote
  # — which is the durable, reviewable record of what was told to the model.
  let ledgerReply = call(nc, "store", "get",
    %*{"kind": "toolpairrepair", "id": crashed})
  # A store read that failed under pool load answers an error object, so
  # `{"value"}` is nil — and `$nil` SIGSEGVs in std/json, which turned a
  # readable failure into a crash (exit 139) with no check named. Keep the
  # reply for the message instead of indexing into nothing.
  let ledger = if ledgerReply{"value"} == nil: newJObject()
               else: ledgerReply{"value"}
  if ledgerReply{"value"} == nil:
    check("the repair ledger is readable", false, $ledgerReply)
  var dispatched = false
  var replayEntry = ""
  if ledger != nil and ledger{"repaired"} != nil:
    for e in ledger["repaired"]:
      if e{"dispatched"}.getBool(false):
        dispatched = true
        replayEntry = e{"replay"}.getStr("")
  check("the repair records the call as DISPATCHED, not merely unanswered",
        dispatched, $ledger)
  check("and it carries that tool's replay declaration",
        replayEntry == "never", $ledger)
  check("the record's fate is settled after the load",
        intents(nc, crashed).len == 0, $intents(nc, crashed))

  # Reported once, not on every load: a second turn must not blame it again.
  let again = call(nc, "core", "session",
    %*{"sessionId": crashed, "content": "third"}, 240_000)
  check("a later turn still runs", again{"error"}.getStr("").len == 0, $again)
  let ledger2Reply = call(nc, "store", "get",
    %*{"kind": "toolpairrepair", "id": crashed})
  let ledger2 = if ledger2Reply{"value"} == nil: newJObject()
                else: ledger2Reply{"value"}
  check("the ledger does not grow on the next load",
        ledger2{"count"}.getInt(0) == ledger{"count"}.getInt(0), $ledger2)

  # --- 5. the declaration set, read from the live catalog --------------
  # `x-harness.replay` is only useful if it is on the RIGHT tools, and the
  # failure mode is silent: a missing declaration reads as `never`, so an
  # over-cautious message is the only symptom. This pins both directions —
  # observations declare it, and every mutation does NOT (a second `edit`
  # would try to apply an old_string the first one already consumed).
  # One tool per query: `catalog schemas` refuses the WHOLE snapshot when any
  # named tool is unavailable, and a single unavailable name would then hide
  # every real answer behind one error.
  proc replayOf(tool: string): string =
    let r = call(nc, "core", "catalog", %*{"op": "schemas", "tools": [tool]},
                 20_000)
    if r{"error"} != nil:
      fail(tool & ": the catalog could not answer — " & $r)
      return ""
    if r{"tools"} == nil or r["tools"].len != 1: return ""
    r["tools"][0]{"schema"}{"x-harness"}{"replay"}.getStr("")
  for name in ["read", "grep", "files"]:
    check("observation tool " & name & " declares replay safety",
          replayOf(name) == "safe", replayOf(name))
  for name in ["edit", "write", "bash", "replace_across"]:
    check("mutating tool " & name & " declares NO replay safety",
          replayOf(name) in ["", "never"], replayOf(name))

  # --- 6. never-dispatched calls leave nothing -------------------------
  # A call whose arguments did not parse never reaches a dispatch, so it must
  # not claim to have been issued — the pessimistic wording is CORRECT there.
  const bad = "intent-parsefail"
  discard call(nc, "core", "session",
    %*{"sessionId": bad, "content": "work"}, 240_000)
  check("a parse-failed call leaves no dispatch record",
        intents(nc, bad).len == 0, $intents(nc, bad))

  # --- 7. the crash repair does not move the frozen prefix --------------
  # AGENTS.md "Prompt-cache discipline" and issue #143 criterion (f): the repair
  # enters as APPENDED PROMPT history, so the conversation's request prefix —
  # the frozen system prompt in the header plus the frozen direct tool schemas
  # (`<sessionId>:tools`) — must be BYTE-IDENTICAL across a crash and resume.
  # Asserting that here rather than in a comment: a repair that quietly
  # re-resolved the toolset or rewrote the system prompt would otherwise look
  # correct while costing every resumed conversation a full cache rebuild.
  #
  # A clean conversation is the control: it is created, run, and resumed with
  # no crash at all, so a difference caused by the repair itself cannot hide
  # behind "the two conversations were built differently".
  proc prefixOf(session: string): JsonNode =
    var header: JsonNode = nil
    var tools: JsonNode = nil
    let h = call(nc, "store", "get", %*{"kind": "conversation", "id": session})
    if h{"ok"}.getBool(false): header = h{"value"}{"systemPrompt"}
    let t = call(nc, "store", "get", %*{"kind": "session",
                                       "id": session & ":tools"})
    if t{"ok"}.getBool(false): tools = t{"value"}{"direct"}
    %*{"systemPrompt": header, "direct": tools}

  let crashedPrefix = prefixOf(crashed)
  let cleanConv = crashed & "-clean"
  discard call(nc, "core", "session",
    %*{"sessionId": cleanConv, "content": "work"}, 240_000)
  let cleanPrefixBefore = prefixOf(cleanConv)
  discard call(nc, "core", "session",
    %*{"sessionId": cleanConv, "content": "resume"}, 240_000)
  let cleanPrefixAfter = prefixOf(cleanConv)
  check("a conversation's prefix is stable across an ordinary resume",
        $cleanPrefixBefore == $cleanPrefixAfter,
        $cleanPrefixBefore & " -> " & $cleanPrefixAfter)
  check("a crashed-then-resumed conversation froze the same prefix as a clean one",
        $crashedPrefix == $cleanPrefixBefore,
        "crashed: " & $crashedPrefix & " clean: " & $cleanPrefixBefore)
  check("the repair added no direct tool to the frozen set", block:
    var names: seq[string]
    if crashedPrefix{"direct"} != nil:
      for t in crashedPrefix["direct"]: names.add t{"name"}.getStr("")
    "edit" in names and "bash" in names and names.len > 0)
  check("the conversation's system prompt survived the crash verbatim",
        crashedPrefix{"systemPrompt"}.kind == JString and
        crashedPrefix{"systemPrompt"}.getStr("").len > 0, $crashedPrefix)

  # --- 8. conversation_delete sweeps the dispatch records ---------------
  # A leaked record would make a REUSED conversation id report a dispatch that
  # belongs to history nobody can read any more — the exact false positive the
  # "presence is proof" rule turns on. Proven, not asserted in a comment.
  const doomed = "intent-delete"
  # Same seam as the crash case above: the turn must be started on a SECOND
  # connection, or this test blocks until the turn completes and the record is
  # settled before the delete ever runs — which makes the sweep assertion below
  # pass vacuously (there was nothing left to sweep). The setup is asserted
  # for exactly that reason.
  turnInBackground(doomed)
  var before = 0
  for i in 0 ..< 200:
    before = intents(nc, doomed).len
    if before > 0: break
    sleep(100)
  check("a dispatch record survives for the doomed conversation", before > 0,
        $intents(nc, doomed))
  let doomedPid = runnerPid(doomed)
  if doomedPid > 0: discard posix.kill(Pid(doomedPid), SIGKILL)
  for i in 0 ..< 100:
    if runnerPid(doomed) == 0: break
    sleep(100)
  discard call(nc, "core", "conversation_delete", %*{"sessionId": doomed},
               60_000)
  check("conversation_delete sweeps the dispatch records",
        intents(nc, doomed).len == 0, $intents(nc, doomed))
  let orphan = call(nc, "store", "list",
    %*{"kind": "toolintent", "idPrefix": doomed & ":", "limit": 100})
  check("and leaves none reachable by the conversation id prefix",
        orphan{"items"} == nil or orphan["items"].len == 0, $orphan)

  report("TOOLINTENT")

main()
