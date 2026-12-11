## t_controls — conversation controls: /approvals, /limit and the keep-going
## question (docs/WIRE.md "Conversation controls").
##
## Contract under test:
## - `session {approvals}` sets this conversation's gate mode: ""/"ask" gates
##   every x-harness.approval tool, "auto" grants them without asking anyone;
## - `session {limits}` sets the human's SOFT turn limits (rounds/tokens/
##   seconds): reaching one asks the human "keep going?" over the approval
##   transport instead of ending the turn, and a yes extends that limit by one
##   step. Job-scoped budgets (maxRounds/maxCalls/maxTokens) stay hard and
##   never ask — a subagent cannot negotiate its own budget;
## - both controls persist in the conversation header, are echoed by the status
##   readback and the turn result, and are validated (bad values are refused);
## - a session call that arrives while a turn is running is refused with
##   "busy" instead of being left unanswered until the client's deadline (the
##   /export hang: a 10s client deadline against a turn-length wait).
##
## Everything runs against a sandbox core plus the test-only mock LLM
## (tests/mock_llm.nim, NIF_MOCK_ROUNDS scripted bash rounds), with this test
## process acting as the human on svc.approval.<caller>.request.

import std/[json, os, osproc, strutils, times]
import natsnim
import envelope
import helpers

# ---------------------------------------------------------------------------
# fixture: sandbox core + mock LLM

type
  Probe = object
    sandbox: TestSandbox
    server: Process
    nc: NatsConnection
    core: Process

proc buildMockLlm(sandbox: TestSandbox) =
  ## Replace the sandbox's llm binary with the deterministic test mock
  ## (t_expert/t_ctxcompact pattern): no provider, no network.
  ##
  ## Copied from the prebuilt fixture rather than compiled here. This test
  ## builds a fresh probe (and therefore a fresh mock) several times, and
  ## under the pool those concurrent `nim c` runs died without compiler
  ## output — the load failure FIXTURE_BINS exists to prevent (Makefile
  ## comment at var/bin/fixture-mock-llm). `make test-server` builds it; a
  ## bare `make test-controls` builds it through the same dependency.
  let prebuilt = sandbox.repoRoot / "var" / "bin" / "fixture-mock-llm"
  if not fileExists(prebuilt):
    fail("missing " & prebuilt & " — run `make build` first (the mock is a " &
         "test fixture, built by FIXTURE_BINS)")
    quit(1)
  copyFileWithPermissions(prebuilt, sandbox.sandboxBin("llm"))

proc waitComponent(nc: NatsConnection, name: string, secs = 25): bool =
  ## Wait for a component to appear in core's authoritative catalog snapshot.
  ## Not `reg.publish`: that announcement is fire-once per connect, so a
  ## fast-booting child (the mock LLM) can beat this process's subscription
  ## and then never be seen again.
  for i in 0 ..< secs * 5:
    let snap = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
    if snap{"components"}{name} != nil:
      return true
    sleep(200)
  false

proc startProbe(tag: string, extra: seq[(string, string)] = @[]): Probe =
  result.sandbox = newCoreSandbox(tag, ["store", "bash", "llm"])
  buildMockLlm(result.sandbox)
  let started = startNats()
  result.server = started.prc
  result.nc = waitConnect(started.url)
  # NIF_AUTO_APPROVE=0 / NIF_AUTO_CONTINUE=0: the gate must be live, whatever
  # the ambient environment says (the suite may run under automation).
  # NIF_APPROVALS_DEFAULT="" pins the same for the instance default, which the
  # "instanceDefault" block below re-enables for its own probe.
  var env = @[("NIF_AUTO_APPROVE", "0"), ("NIF_AUTO_CONTINUE", "0"),
              ("NIF_APPROVALS_DEFAULT", "")]
  for kv in extra: env.add(kv)
  result.core = startComponent(result.sandbox.sandboxBin("niffler"),
                               started.url, root = result.sandbox.root,
                               extra = env,
                               logFile = result.sandbox.root / "var" /
                                         "test-logs" / "core-" & tag & ".log")
  doAssert waitComponent(result.nc, "store"), tag & ": store did not register"
  doAssert waitComponent(result.nc, "llm"), tag & ": llm did not register"

proc stopProbe(p: var Probe) =
  if p.core != nil: stopProcess(p.core)
  p.nc.close()
  if p.server != nil: stopServer(p.server)
  if p.sandbox.root.len > 0: removeDir(p.sandbox.root)

# ---------------------------------------------------------------------------
# the approval transport, from this process's side

proc openSub(nc: NatsConnection, subject: string): ptr natsSubscription =
  var sub: ptr natsSubscription
  if not checkStatus(natsConnection_SubscribeSync(addr sub, nc.conn,
                                                  subject.cstring)):
    fail("subscribe " & subject)
  sub

proc pollEnv(sub: ptr natsSubscription,
             timeoutMs: int64): tuple[found: bool, env: Envelope] =
  ## Poll one message; found is false when nothing arrived within the timeout.
  var msg: ptr natsMsg
  if natsSubscription_NextMsg(addr msg, sub, timeoutMs) != NATS_OK:
    return (false, Envelope())
  let data = $natsMsg_GetData(msg)
  natsMsg_Destroy(msg)
  try:
    return (true, decode(data))
  except CatchableError:
    return (false, Envelope())

proc serviceQuestions(nc: NatsConnection, subs: openArray[ptr natsSubscription],
                      answer: string, seen: var seq[JsonNode]): int =
  ## Answer every pending question on the approval transport: ack first (take
  ## responsibility), then the verdict. `answer` is "yes" (keep going / grant),
  ## "no" (stop / deny) or "silent" (answer nothing at all — the fail-closed
  ## path: the gate finds no human and denies).
  for sub in subs:
    var polled = pollEnv(sub, 0)
    while polled.found:
      let payload = polled.env.payload
      seen.add(payload)
      let id = payload{"id"}.getStr("")
      if answer != "silent":
        nc.publish("ev.approval.reply",
          Envelope(v: 1, id: newId(), kind: ekEvent,
                   payload: %*{"id": id, "ack": true}).encode())
        nc.publish("ev.approval.reply",
          Envelope(v: 1, id: newId(), kind: ekEvent,
                   payload: %*{"id": id, "ok": answer == "yes"}).encode())
      inc result
      polled = pollEnv(sub, 0)

proc publishCall(nc: NatsConnection, subject, reply: string, env: Envelope) =
  let data = env.encode()
  if not checkStatus(natsConnection_PublishRequest(nc.conn, subject.cstring,
                                                   reply.cstring, data.cstring,
                                                   data.len.cint)):
    fail("publish to " & subject)

proc callerOf(env: Envelope): JsonNode =
  ## Normalize a call reply: the payload either way (error or result).
  if env.kind == ekError:
    return %*{"error": env.error{"message"}.getStr("component error"),
              "code": env.error{"code"}.getStr("")}
  env.args

proc driveTurn(p: Probe, args: JsonNode, caller = "probe",
               answer = "yes", seen: var seq[JsonNode],
               timeoutMs = 120_000): JsonNode =
  ## Send one session call and stay on the approval transport while it runs,
  ## so a turn that asks a question gets an answer. Returns the reply payload
  ## (an {"error": ...} object on failure or timeout).
  let nc = p.nc
  let inbox = "_INBOX.controls." & newId()
  let replies = openSub(nc, inbox)
  let directed = openSub(nc, "svc.approval." & caller & ".request")
  let broadcast = openSub(nc, "ev.approval.request")
  defer:
    natsSubscription_Destroy(replies)
    natsSubscription_Destroy(directed)
    natsSubscription_Destroy(broadcast)
  publishCall(nc, "svc.core.call", inbox,
              callEnvelope("session", args, caller))
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    discard serviceQuestions(nc, [directed, broadcast], answer, seen)
    let polled = pollEnv(replies, 20)
    if polled.found: return callerOf(polled.env)
  return %*{"error": "timeout driving session call"}

proc toolText(nc: NatsConnection, sessionId: string): string =
  ## Concatenated tool-role message bodies of one conversation.
  let msgs = call(nc, "store", "list",
                  %*{"kind": "message", "idPrefix": sessionId & ":",
                     "limit": 200}, 15_000)
  result = ""
  if msgs{"items"} == nil: return
  for item in msgs{"items"}:
    let v = item{"value"}
    if v{"role"}.getStr("") == "tool":
      result.add(v{"content"}.getStr("") & "\n")

proc errorRecords(nc: NatsConnection, sessionId: string): seq[JsonNode] =
  ## The audit records a turn end writes (role "error").
  let msgs = call(nc, "store", "list",
                  %*{"kind": "message", "idPrefix": sessionId & ":",
                     "limit": 200}, 15_000)
  result = @[]
  if msgs{"items"} == nil: return
  for item in msgs{"items"}:
    let v = item{"value"}
    if v{"role"}.getStr("") == "error":
      result.add(v)

proc limitQuestions(seen: openArray[JsonNode]): seq[JsonNode] =
  ## Only the turn-limit questions (bash approvals share the transport).
  result = @[]
  for q in seen:
    if q{"tool"}.getStr("") == "turn-limit": result.add(q)

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  if not fileExists(resolveStoreBin(repoRoot)):
    fail("missing store binary — run `make build` first")
    quit(1)

  # -------------------------------------------------------------------------
  # 1. the controls themselves: set, read back, validate, persist, clear
  block controls:
    var p = startProbe("controls")
    defer: p.stopProbe()
    let nc = p.nc
    let sid = "controls-" & $int(epochTime())

    let setMode = call(nc, "core", "session",
                       %*{"sessionId": sid, "approvals": "auto"}, 60_000)
    check("approvals auto is accepted", setMode{"error"} == nil and
          setMode{"approvals"}.getStr("") == "auto", $setMode)

    # A bare sessionId is the read-only status readback.
    let st = call(nc, "core", "session", %*{"sessionId": sid}, 60_000)
    check("status readback echoes the gate mode",
          st{"approvals"}.getStr("") == "auto" and
          st{"limits"}{"rounds"}.getInt(-1) == 0, $st)

    let setLimits = call(nc, "core", "session",
      %*{"sessionId": sid, "limits": %*{"rounds": 2, "tokens": 5000}}, 60_000)
    check("limits are accepted and echoed",
          setLimits{"limits"}{"rounds"}.getInt(0) == 2 and
          setLimits{"limits"}{"tokens"}.getInt(0) == 5000 and
          setLimits{"limits"}{"seconds"}.getInt(-1) == 0, $setLimits)

    let header = call(nc, "store", "get",
                      %*{"kind": "conversation", "id": sid}, 15_000)
    check("controls persist in the conversation header",
          header{"value"}{"approvals"}.getStr("") == "auto" and
          header{"value"}{"limits"}{"rounds"}.getInt(0) == 2, $header)

    let badMode = call(nc, "core", "session",
                       %*{"sessionId": sid, "approvals": "sometimes"}, 60_000)
    check("an unknown gate mode is refused",
          badMode{"error"}.getStr("").contains("ask or auto"), $badMode)
    let badRound = call(nc, "core", "session",
      %*{"sessionId": sid, "limits": %*{"rounds": 0}}, 60_000)
    check("zero is not a limit",
          badRound{"error"}.getStr("").contains("between 1 and 200"),
          $badRound)
    let badKey = call(nc, "core", "session",
      %*{"sessionId": sid, "limits": %*{"nope": 3}}, 60_000)
    check("an unknown limit name is refused",
          badKey{"error"}.getStr("").contains("unknown limit"), $badKey)
    let badSeconds = call(nc, "core", "session",
      %*{"sessionId": sid, "limits": %*{"seconds": 999_999}}, 60_000)
    check("a limit beyond its ceiling is refused",
          badSeconds{"error"}.getStr("").contains("between 1 and 86400"),
          $badSeconds)

    let cleared = call(nc, "core", "session",
      %*{"sessionId": sid, "limits": %*{}, "approvals": ""}, 60_000)
    check("empty values clear both controls",
          cleared{"approvals"}.getStr("") == "" and
          cleared{"limits"}{"rounds"}.getInt(-1) == 0 and
          cleared{"limits"}{"tokens"}.getInt(-1) == 0, $cleared)

  # -------------------------------------------------------------------------
  # 1b. /compact is a content-less control call: accepted, explicitly declined
  # when no compaction component is configured, and it appends no user message
  # (a compaction is an action, not a turn).
  block compactControl:
    var p = startProbe("compact")
    defer: p.stopProbe()
    let nc = p.nc
    let sid = "compact-" & $int(epochTime())
    let control = call(nc, "core", "session",
                       %*{"sessionId": sid, "compact": true}, 60_000)
    check("compact control is accepted without a compactor",
          control{"ok"}.getBool(false) and
          not control{"compacted"}.getBool(true) and
          control{"reason"}.getStr("").contains("no compaction component"),
          $control)
    let msgs = call(nc, "store", "list",
                    %*{"kind": "message", "idPrefix": sid & ":",
                       "limit": 200}, 15_000)
    check("compact control appends no user message",
          msgs{"items"} == nil or msgs{"items"}.len == 0, $msgs)

  # -------------------------------------------------------------------------
  # 2. approvals auto really grants; ask without a human really denies
  block gate:
    var p = startProbe("gate", @[("NIF_MOCK_ROUNDS", "1"),
                                 ("NIF_MOCK_TOOLCMD", "echo controls-ok")])
    defer: p.stopProbe()
    let nc = p.nc

    let autoSid = "gate-auto-" & $int(epochTime())
    let autoSet = call(nc, "core", "session",
                       %*{"sessionId": autoSid, "approvals": "auto"}, 60_000)
    check("gate: mode set", autoSet{"approvals"}.getStr("") == "auto", $autoSet)
    var autoSeen: seq[JsonNode] = @[]
    let autoTurn = driveTurn(p, %*{"sessionId": autoSid,
                                   "content": "run the gated tool"},
                             answer = "silent", seen = autoSeen)
    check("gate: turn completes in auto mode",
          autoTurn{"error"} == nil and autoTurn{"turnError"}.getStr("") == "",
          $autoTurn)
    check("gate: the gated tool ran and nobody was asked",
          autoSeen.len == 0 and toolText(nc, autoSid).contains("controls-ok"),
          "questions=" & $autoSeen.len & " text=" & toolText(nc, autoSid))

    let askSid = "gate-ask-" & $int(epochTime())
    var askSeen: seq[JsonNode] = @[]
    let askTurn = driveTurn(p, %*{"sessionId": askSid,
                                  "content": "run the gated tool"},
                            answer = "silent", seen = askSeen)
    check("gate: the turn still completes when the call is denied",
          askTurn{"error"} == nil, $askTurn)
    check("gate: the call was asked about and denied without a human",
          askSeen.len == 1 and toolText(nc, askSid).contains("approval denied"),
          "questions=" & $askSeen.len & " text=" & toolText(nc, askSid))

  # -------------------------------------------------------------------------
  # 2b. the instance default (NIF_APPROVALS_DEFAULT): the shape a resident
  # remote instance needs — a conversation nobody has decided about inherits
  # auto approval, the human's explicit ask overrides it for that one
  # conversation, and clearing returns to the default.
  block instanceDefault:
    var p = startProbe("approvdefault", @[("NIF_APPROVALS_DEFAULT", "auto"),
                                           ("NIF_MOCK_ROUNDS", "1"),
                                           ("NIF_MOCK_TOOLCMD", "echo default-ok")])
    defer: p.stopProbe()
    let nc = p.nc

    # a) an undecided conversation inherits the default
    let freshSid = "default-fresh-" & $int(epochTime())
    let fresh = call(nc, "core", "session", %*{"sessionId": freshSid}, 60_000)
    check("instance default: an undecided conversation reads as auto",
          fresh{"approvals"}.getStr("") == "auto", $fresh)

    # b) the default reaches the GATE, not only the readback: the gated tool
    # runs and nobody is asked
    var defaultSeen: seq[JsonNode] = @[]
    let defaultTurn = driveTurn(p, %*{"sessionId": freshSid,
                                      "content": "run the gated tool"},
                                answer = "silent", seen = defaultSeen)
    check("instance default: the turn completes with no human reachable",
          defaultTurn{"error"} == nil and
          defaultTurn{"turnError"}.getStr("") == "", $defaultTurn)
    check("instance default: the gated tool ran and nobody was asked",
          defaultSeen.len == 0 and toolText(nc, freshSid).contains("default-ok"),
          "questions=" & $defaultSeen.len & " text=" & toolText(nc, freshSid))

    # c) an explicit ask overrides the default for THIS conversation
    let askSid = "default-ask-" & $int(epochTime())
    let askSet = call(nc, "core", "session",
                      %*{"sessionId": askSid, "approvals": "ask"}, 60_000)
    check("instance default: an explicit ask is accepted and echoed",
          askSet{"approvals"}.getStr("") == "ask", $askSet)
    let askHeader = call(nc, "store", "get",
                         %*{"kind": "conversation", "id": askSid}, 15_000)
    check("instance default: the explicit ask is persisted distinctly",
          askHeader{"value"}{"approvals"}.getStr("") == "ask", $askHeader)
    var askSeen: seq[JsonNode] = @[]
    let askTurn = driveTurn(p, %*{"sessionId": askSid,
                                  "content": "run the gated tool"},
                            answer = "silent", seen = askSeen)
    check("instance default: the override gates the tool again",
          askTurn{"error"} == nil and askSeen.len == 1 and
          toolText(nc, askSid).contains("approval denied"),
          "questions=" & $askSeen.len & " text=" & toolText(nc, askSid))

    # d) and it stays put across repeated reads — an implementation that
    # rewrote the header with the EFFECTIVE mode would flip the human's
    # choice back to the default, so the durable record is what must hold
    var stable = true
    for i in 0 ..< 3:
      let again = call(nc, "core", "session", %*{"sessionId": askSid}, 60_000)
      if again{"approvals"}.getStr("") != "ask": stable = false
    let stableHeader = call(nc, "store", "get",
                            %*{"kind": "conversation", "id": askSid}, 15_000)
    check("instance default: the override survives repeated reads",
          stable and stableHeader{"value"}{"approvals"}.getStr("") == "ask",
          $stableHeader)

    # e) clearing returns to the default, and persists SILENCE (not today's
    # effective value) so a later change of the knob still applies
    let cleared = call(nc, "core", "session",
                       %*{"sessionId": askSid, "approvals": ""}, 60_000)
    check("instance default: clearing returns to the default",
          cleared{"approvals"}.getStr("") == "auto", $cleared)
    let clearedHeader = call(nc, "store", "get",
                             %*{"kind": "conversation", "id": askSid}, 15_000)
    check("instance default: clearing persists silence, not the value",
          clearedHeader{"value"}{"approvals"}.getStr("") == "",
          $clearedHeader)

    # f) the default also covers a DIRECT, context-free core call — core's own
    # gate answering core's own tools. This is the path `plugin_install` takes
    # (the plugins component calls core.spawn; it is not a conversation, so no
    # session, caller or gate mode exists). Without this fallback every plugin
    # install on a detached resident instance dies with "spawn needs a human
    # but no interactive client is attached", and the instance can never
    # extend itself — the exact failure that started this work.
    #
    # Probed with `spawn`, the same gated tool the installer uses, aimed at a
    # binary that does NOT exist: core checks the gate first and only then
    # looks for the binary, so the error names which path ran — "approval
    # denied" means the gate refused, "binary not found" means it let the
    # call through. Nothing is spawned and nothing is persisted either way.
    let spawnInbox = "_INBOX.controls.spawn." & newId()
    let spawnReplies = openSub(nc, spawnInbox)
    publishCall(nc, "svc.core.call", spawnInbox,
                callEnvelope("spawn",
                  %*{"name": "probe-absent",
                     "binary": "var/bin/no-such-component"}, ""))
    let spawnReply = pollEnv(spawnReplies, 60_000)
    natsSubscription_Destroy(spawnReplies)
    let spawnPayload = if spawnReply.found: callerOf(spawnReply.env)
                       else: %*{"error": "no reply to direct spawn"}
    check("instance default: a direct core call is not left gated with no human",
          spawnPayload{"error"}.getStr("").contains("binary not found"),
          $spawnPayload)
    # and the conversation's own ask still outranks the default for ITS calls
    let pinned = call(nc, "core", "session", %*{"sessionId": askSid}, 60_000)
    check("instance default: the per-conversation mode is still authoritative",
          pinned{"approvals"}.getStr("") == "auto", $pinned)

  # -------------------------------------------------------------------------
  # 2c. the SAME direct call stays gated when the instance default is off:
  # the fallback must key off the knob, not merely off "no conversation".
  block defaultOff:
    var p = startProbe("approvdefaultoff", @[("NIF_MOCK_ROUNDS", "1")])
    defer: p.stopProbe()
    let nc = p.nc
    let offInbox = "_INBOX.controls.spawnoff." & newId()
    let offReplies = openSub(nc, offInbox)
    publishCall(nc, "svc.core.call", offInbox,
                callEnvelope("spawn",
                  %*{"name": "probe-absent-off",
                     "binary": "var/bin/no-such-component"}, ""))
    let offReply = pollEnv(offReplies, 30_000)
    natsSubscription_Destroy(offReplies)
    let offPayload = if offReply.found: callerOf(offReply.env)
                     else: %*{"error": "no reply"}
    check("instance default off: a direct core call is still denied",
          offPayload{"error"}.getStr("").contains("approval denied"),
          $offPayload)

  # -------------------------------------------------------------------------
  # 3. a soft round limit asks; yes continues the turn, no ends it
  # 4. a job-scoped round budget stays hard and never asks
  block limits:
    var p = startProbe("limits", @[("NIF_MOCK_ROUNDS", "3"),
                                   ("NIF_MOCK_TOOLCMD", "true")])
    defer: p.stopProbe()
    let nc = p.nc

    let yesSid = "limit-yes-" & $int(epochTime())
    discard call(nc, "core", "session",
                 %*{"sessionId": yesSid, "limits": %*{"rounds": 1}}, 60_000)
    var yesSeen: seq[JsonNode] = @[]
    let yesTurn = driveTurn(p, %*{"sessionId": yesSid, "content": "keep working"},
                            answer = "yes", seen = yesSeen)
    let yesQuestions = limitQuestions(yesSeen)
    check("soft limit: the turn asked before giving up",
          yesQuestions.len >= 1, $yesSeen)
    check("soft limit: the question names the dimension, the detail and the session",
          yesQuestions.len > 0 and
          yesQuestions[0]{"purpose"}.getStr("") == "continue" and
          yesQuestions[0]{"args"}{"dimension"}.getStr("") == "rounds" and
          yesQuestions[0]{"args"}{"detail"}.getStr("").contains("limit 1") and
          yesQuestions[0]{"sessionId"}.getStr("") == yesSid, $yesQuestions)
    check("soft limit: a yes lets the turn finish",
          yesTurn{"error"} == nil and yesTurn{"turnError"}.getStr("") == "" and
          yesTurn{"reply"}.getStr("").contains("done"), $yesTurn)

    let noSid = "limit-no-" & $int(epochTime())
    discard call(nc, "core", "session",
                 %*{"sessionId": noSid, "limits": %*{"rounds": 1}}, 60_000)
    var noSeen: seq[JsonNode] = @[]
    let noTurn = driveTurn(p, %*{"sessionId": noSid, "content": "keep working"},
                           answer = "no", seen = noSeen)
    check("soft limit: a no ends the turn, named as a limit not a failure",
          noTurn{"turnError"}.getStr("").contains("turn limit reached"),
          $noTurn)
    var sawLimitRecord = false
    for rec in errorRecords(nc, noSid):
      if rec{"error"}.getStr("") == "limit-rounds": sawLimitRecord = true
    check("soft limit: the transcript records a distinct limit error kind",
          sawLimitRecord, $errorRecords(nc, noSid))
    let after = call(nc, "core", "session", %*{"sessionId": noSid}, 60_000)
    check("soft limit: the conversation and its limits survive the turn end",
          after{"limits"}{"rounds"}.getInt(0) == 1, $after)

    # job-scoped budget: hard, silent, never asks
    let jobSid = "limit-job-" & $int(epochTime())
    var jobSeen: seq[JsonNode] = @[]
    let jobTurn = driveTurn(p, %*{"sessionId": jobSid,
                                  "content": "keep working", "maxRounds": 1},
                            answer = "yes", seen = jobSeen)
    check("job budget: still ends the turn hard",
          jobTurn{"turnError"}.getStr("").contains("round budget exhausted"),
          $jobTurn)
    check("job budget: a subagent cannot negotiate its budget",
          limitQuestions(jobSeen).len == 0, $jobSeen)

  # -------------------------------------------------------------------------
  # 5. the seconds limit is checked while a tool call is in flight
  block seconds:
    var p = startProbe("seconds", @[("NIF_MOCK_ROUNDS", "2"),
                                    ("NIF_MOCK_TOOLCMD", "sleep 2")])
    defer: p.stopProbe()
    let nc = p.nc
    let sid = "limit-seconds-" & $int(epochTime())
    discard call(nc, "core", "session",
                 %*{"sessionId": sid, "limits": %*{"seconds": 1}}, 60_000)
    var seen: seq[JsonNode] = @[]
    let turn = driveTurn(p, %*{"sessionId": sid, "content": "work for a while"},
                         answer = "yes", seen = seen)
    let questions = limitQuestions(seen)
    check("seconds limit: the turn asked about the clock",
          questions.len >= 1 and
          questions[0]{"args"}{"dimension"}.getStr("") == "seconds",
          $questions)
    check("seconds limit: a yes lets the turn finish",
          turn{"error"} == nil and turn{"turnError"}.getStr("") == "", $turn)

  # -------------------------------------------------------------------------
  # 6. a session call that arrives mid-turn is refused with "busy"
  # (the /export hang: the client's deadline expired against a turn-length
  # wait; the runner now answers instead of staying silent)
  block midTurnBusy:
    # NIF_AUTO_APPROVE=1 for THIS probe only: the scripted bash must really
    # run its sleep, otherwise the approval is denied and the turn ends in a
    # few seconds instead of forty — and the mid-turn window closes before the
    # second check lands. Auto-approval is not what this block tests.
    var p = startProbe("busy", @[("NIF_MOCK_ROUNDS", "2"),
                                 ("NIF_MOCK_TOOLCMD", "sleep 20"),
                                 ("NIF_AUTO_APPROVE", "1")])
    defer: p.stopProbe()
    let nc = p.nc
    let sid = "busy-" & $int(epochTime())
    var seen: seq[JsonNode] = @[]

    let inbox = "_INBOX.busy." & newId()
    let replies = openSub(nc, inbox)
    let directed = openSub(nc, "svc.approval.probe.request")
    let turns = openSub(nc, "ev.session.*.turn")
    let calls = openSub(nc, "ev.session.*.toolcall")
    defer:
      natsSubscription_Destroy(replies)
      natsSubscription_Destroy(directed)
      natsSubscription_Destroy(turns)
      natsSubscription_Destroy(calls)
    publishCall(nc, "svc.core.call", inbox,
                callEnvelope("session", %*{"sessionId": sid, "content": "work"},
                             "probe"))

    # Wait for the turn to start (the runner is now inside runTurn).
    var started = false
    let startDeadline = epochTime() + 60.0
    while not started and epochTime() < startDeadline:
      discard serviceQuestions(nc, [directed], "yes", seen)
      let polled = pollEnv(turns, 50)
      if polled.found and polled.env.payload{"phase"}.getStr("") == "start":
        started = true
    check("mid-turn: the turn started", started)

    # Wait until the turn is provably inside a tool DISPATCH: that is the
    # window whose idle slots pump the runner's call subject. (An approval
    # wait pumps the same surfaces now — askHuman's onIdle hook — so busy
    # refusals stay instant there too.) The scripted bash call sleeps, so
    # the window is wide.
    var dispatching = false
    let dispatchDeadline = epochTime() + 30.0
    while not dispatching and epochTime() < dispatchDeadline:
      discard serviceQuestions(nc, [directed], "yes", seen)
      let polled = pollEnv(calls, 50)
      if polled.found and polled.env.payload{"phase"}.getStr("") == "start" and
          polled.env.payload{"tool"}.getStr("") == "bash":
        dispatching = true
    check("mid-turn: a tool dispatch is in flight", dispatching)

    # A read-only session call is now answered at once with busy — no hang.
    let busyInbox = "_INBOX.busy2." & newId()
    let busyReplies = openSub(nc, busyInbox)
    defer: natsSubscription_Destroy(busyReplies)
    let askedAt = epochTime()
    publishCall(nc, "svc.core.call", busyInbox,
                callEnvelope("session", %*{"sessionId": sid}))
    var refusal: string = ""
    var observed: string = "no reply"
    # A window well inside one scripted bash call (sleep 20): the turn cannot
    # end before this, so a late answer cannot masquerade as a fast one.
    let busyDeadline = epochTime() + 5.0
    while refusal.len == 0 and epochTime() < busyDeadline:
      # Stay on the approval transport even here: an unanswered question must
      # never be the reason the turn ends inside this window.
      discard serviceQuestions(nc, [directed], "yes", seen)
      let polled = pollEnv(busyReplies, 50)
      if polled.found:
        observed = $callerOf(polled.env)
        refusal = callerOf(polled.env){"error"}.getStr("")
        # A status-shaped answer means the call was served normally instead:
        # a timing failure, not a pass — and its shape is what we want to see.
        if refusal.len == 0:
          refusal = "(served as a normal status call: " & observed[0 ..< 80] & ")"
    let elapsed = epochTime() - askedAt
    check("mid-turn: the call is answered at once, not left hanging",
          refusal.len > 0 and elapsed < 10.0,
          "in " & $elapsed & "s: " & refusal & " | " & observed)
    check("mid-turn: the refusal names the reason",
          refusal.contains("mid-turn — retry"), refusal)

    # A client that addresses the RUNNER directly (svc.session.<id>.call, the
    # docs' "clients keep a single stable address" notwithstanding) gets the
    # same refusal from the runner's own idle-slot pump.
    let directInbox = "_INBOX.busy3." & newId()
    let directReplies = openSub(nc, directInbox)
    defer: natsSubscription_Destroy(directReplies)
    let directAt = epochTime()
    publishCall(nc, "svc.session." & sid & ".call", directInbox,
                callEnvelope("session", %*{"sessionId": sid}))
    var directRefusal: string = ""
    var directObserved: string = "no reply"
    let directDeadline = epochTime() + 5.0
    while directRefusal.len == 0 and epochTime() < directDeadline:
      discard serviceQuestions(nc, [directed], "yes", seen)
      let polled = pollEnv(directReplies, 50)
      if polled.found:
        directObserved = $callerOf(polled.env)
        directRefusal = callerOf(polled.env){"error"}.getStr("")
        if directRefusal.len == 0:
          directRefusal = "(served normally: " & directObserved[0 ..< 80] & ")"
    check("mid-turn: a direct runner call is refused just as fast",
          directRefusal.contains("mid-turn — retry") and
          epochTime() - directAt < 5.0,
          directRefusal & " | " & directObserved)

    # ---------------------------------------------------------------------
    # 6b. LIVE CONTROLS are served mid-turn instead of refused
    # (docs/research/CONTROL-MIDTURN.md): a human who wants to switch model,
    # change thinking effort or grant a root must not have to stop the turn.
    # Each of these is read by a turn only when it starts, so "applied now,
    # effective next turn" is honest — and a granted root is the one that
    # applies from the NEXT TOOL CALL, which the fence recomputes per dispatch.
    block midTurnControls:
      # Still inside the scripted bash sleep, so the turn is provably running.
      let ctlInbox = "_INBOX.ctl." & newId()
      let ctlReplies = openSub(nc, ctlInbox)
      defer: natsSubscription_Destroy(ctlReplies)
      publishCall(nc, "svc.core.call", ctlInbox,
                  callEnvelope("session", %*{"sessionId": sid,
                                             "thinking": "high"}))
      var ctlReply: JsonNode = nil
      let ctlDeadline = epochTime() + 8.0
      while ctlReply == nil and epochTime() < ctlDeadline:
        discard serviceQuestions(nc, [directed], "yes", seen)
        let polled = pollEnv(ctlReplies, 50)
        if polled.found: ctlReply = callerOf(polled.env)
      check("mid-turn: a live control is answered, not refused with busy",
            ctlReply != nil and ctlReply{"error"} == nil, $ctlReply)
      check("mid-turn: the control reports that it applies to the next turn",
            ctlReply != nil and
            ctlReply{"appliesTo"}.getStr("") == "next-turn", $ctlReply)
      # The running turn keeps the effort it started with; the header carries
      # the new one for the next turn.
      let header = call(nc, "store", "get",
                        %*{"kind": "conversation", "id": sid})
      check("mid-turn: the thinking change is persisted for the next turn",
            header{"value"}{"thinkingEffort"}.getStr("") == "high", $header)

      # A granted root is accepted mid-turn as well...
      let grantDir = p.sandbox.root / "granted-mid-turn"
      createDir(grantDir)
      let rootsInbox = "_INBOX.roots." & newId()
      let rootsReplies = openSub(nc, rootsInbox)
      defer: natsSubscription_Destroy(rootsReplies)
      publishCall(nc, "svc.core.call", rootsInbox,
                  callEnvelope("session", %*{"sessionId": sid,
                                             "roots": {"add": [grantDir]}}))
      var rootsReply: JsonNode = nil
      let rootsDeadline = epochTime() + 8.0
      while rootsReply == nil and epochTime() < rootsDeadline:
        discard serviceQuestions(nc, [directed], "yes", seen)
        let polled = pollEnv(rootsReplies, 50)
        if polled.found: rootsReply = callerOf(polled.env)
      check("mid-turn: a root grant is accepted while the turn runs",
            rootsReply != nil and rootsReply{"error"} == nil, $rootsReply)
      let granted = call(nc, "store", "get",
                         %*{"kind": "grantedroot", "id": sid & ":roots"})
      check("mid-turn: the grant is durably persisted",
            granted{"value"} != nil and
            ($granted{"value"}).contains(grantDir), $granted)

      # …and the controls that genuinely need the turn's context still refuse.
      let escInbox = "_INBOX.esccall." & newId()
      let escReplies = openSub(nc, escInbox)
      defer: natsSubscription_Destroy(escReplies)
      publishCall(nc, "svc.core.call", escInbox,
                  callEnvelope("session", %*{"sessionId": sid,
                                             "isolation": "shared"}))
      var escRefusal = ""
      let escDeadline = epochTime() + 8.0
      while escRefusal.len == 0 and epochTime() < escDeadline:
        discard serviceQuestions(nc, [directed], "yes", seen)
        let polled = pollEnv(escReplies, 50)
        if polled.found:
          escRefusal = callerOf(polled.env){"error"}.getStr("")
      check("mid-turn: isolation still needs the turn to finish",
            escRefusal.contains("mid-turn — retry"), escRefusal)

    # The turn itself is unaffected: it finishes normally.
    var turnReply: JsonNode = nil
    let doneDeadline = epochTime() + 60.0
    while turnReply == nil and epochTime() < doneDeadline:
      discard serviceQuestions(nc, [directed], "yes", seen)
      let polled = pollEnv(replies, 50)
      if polled.found: turnReply = callerOf(polled.env)
    # `$nil` would SIGSEGV inside std/json and hide which check failed, so the
    # detail string is built from a nil-safe copy.
    check("mid-turn: the running turn still finishes",
          turnReply != nil and turnReply{"turnError"}.getStr("") == "",
          if turnReply == nil: "no reply" else: $turnReply)


  # -------------------------------------------------------------------------
  # 7. a session call that arrives while the turn waits for an approval is
  # answered at once (the askHuman idle hook pumps the same surfaces as a
  # dispatch wait) — the "I typed a prompt and nothing happened" hang
  block approvalBusy:
    var p = startProbe("approvalbusy", @[("NIF_MOCK_ROUNDS", "1"),
                                         ("NIF_MOCK_TOOLCMD", "true")])
    defer: p.stopProbe()
    let nc = p.nc
    let sid = "approvalbusy-" & $int(epochTime())
    var seen: seq[JsonNode] = @[]
    let inbox = "_INBOX.approvalbusy." & newId()
    let replies = openSub(nc, inbox)
    let directed = openSub(nc, "svc.approval.probe.request")
    let broadcast = openSub(nc, "ev.approval.request")
    defer:
      natsSubscription_Destroy(replies)
      natsSubscription_Destroy(directed)
      natsSubscription_Destroy(broadcast)
    publishCall(nc, "svc.core.call", inbox,
                callEnvelope("session",
                             %*{"sessionId": sid, "content": "work"},
                             "probe"))

    # Wait until the bash question is published: the runner is now inside
    # the approval wait loop, not a dispatch wait.
    var asked = false
    let askDeadline = epochTime() + 60.0
    while not asked and epochTime() < askDeadline:
      if serviceQuestions(nc, [directed, broadcast], "silent", seen) > 0:
        asked = true
      else:
        let polled = pollEnv(replies, 20)
        if polled.found:
          fail("turn ended before the approval was asked: " &
               $callerOf(polled.env))
    check("approval wait: the question was asked", asked, $seen)

    # A read-only session call during the approval wait is answered at once
    # with busy — no hang until the approval times out.
    let busyInbox = "_INBOX.approvalbusy2." & newId()
    let busyReplies = openSub(nc, busyInbox)
    defer: natsSubscription_Destroy(busyReplies)
    let askedAt = epochTime()
    publishCall(nc, "svc.core.call", busyInbox,
                callEnvelope("session", %*{"sessionId": sid}))
    var refusal: string = ""
    let busyDeadline = epochTime() + 5.0
    while refusal.len == 0 and epochTime() < busyDeadline:
      let polled = pollEnv(busyReplies, 50)
      if polled.found:
        refusal = callerOf(polled.env){"error"}.getStr("")
    check("approval wait: the call is answered at once, not left hanging",
          refusal.contains("mid-turn — retry") and
          epochTime() - askedAt < 5.0, refusal)

    # Answering the question lets the turn finish normally.
    var turnReply: JsonNode = nil
    let doneDeadline = epochTime() + 60.0
    while turnReply == nil and epochTime() < doneDeadline:
      discard serviceQuestions(nc, [directed, broadcast], "yes", seen)
      let polled = pollEnv(replies, 50)
      if polled.found: turnReply = callerOf(polled.env)
    check("approval wait: the turn finishes after the answer",
          turnReply != nil and turnReply{"turnError"}.getStr("") == "",
          $turnReply)

  # -------------------------------------------------------------------------
  # 8. a __cancel control published while the turn waits for an approval
  # aborts the wait: the turn ends as cancelled instead of waiting out the
  # approval timeout (the two-channel stop's runner half)
  block cancelDuringApproval:
    var p = startProbe("cancelapproval", @[("NIF_MOCK_ROUNDS", "2"),
                                           ("NIF_MOCK_TOOLCMD", "true")])
    defer: p.stopProbe()
    let nc = p.nc
    let sid = "cancelapproval-" & $int(epochTime())
    var seen: seq[JsonNode] = @[]
    let inbox = "_INBOX.cancelapproval." & newId()
    let replies = openSub(nc, inbox)
    let directed = openSub(nc, "svc.approval.probe.request")
    let broadcast = openSub(nc, "ev.approval.request")
    defer:
      natsSubscription_Destroy(replies)
      natsSubscription_Destroy(directed)
      natsSubscription_Destroy(broadcast)
    publishCall(nc, "svc.core.call", inbox,
                callEnvelope("session",
                             %*{"sessionId": sid, "content": "work"},
                             "probe"))
    var asked = false
    let askDeadline = epochTime() + 60.0
    while not asked and epochTime() < askDeadline:
      if serviceQuestions(nc, [directed, broadcast], "silent", seen) > 0:
        asked = true
      else:
        let polled = pollEnv(replies, 20)
        if polled.found:
          fail("turn ended before the approval was asked: " &
               $callerOf(polled.env))
    check("cancel approval: the question was asked", asked, $seen)

    # The two-channel stop's runner half: the __cancel control on the steer
    # channel. No answer is ever given to the pending question.
    let cancelAt = epochTime()
    nc.publish("svc.session." & sid & ".steer",
      Envelope(v: 1, id: "cancel-approval", kind: ekEvent,
               payload: %*{"__cancel": true}).encode())
    var turnReply: JsonNode = nil
    let doneDeadline = epochTime() + 30.0
    while turnReply == nil and epochTime() < doneDeadline:
      let polled = pollEnv(replies, 50)
      if polled.found: turnReply = callerOf(polled.env)
    check("cancel approval: the turn ends cancelled, promptly",
          turnReply != nil and
          turnReply{"turnError"}.getStr("").contains("cancelled") and
          epochTime() - cancelAt < 15.0,
          "took " & $(epochTime() - cancelAt) & "s: " & $turnReply)

    # Client invokes are not turns: neither an old stop nor a stop arriving
    # during their approval may stand in for the human's verdict.
    for attempt in 0 .. 1:
      nc.publish("svc.session." & sid & ".steer",
        Envelope(v: 1, id: newId(), kind: ekEvent,
                 payload: %*{"__cancel": true}).encode())
      sleep(200)
      publishCall(nc, "svc.core.call", inbox,
        callEnvelope("session", %*{"sessionId": sid, "invoke": {
          "tool": "bash", "arguments": {"command": "printf control-ok"}}}, "probe"))
      var question: JsonNode = nil
      let controlDeadline = epochTime() + 20.0
      while question == nil and epochTime() < controlDeadline:
        let polled = pollEnv(directed, 50)
        if polled.found: question = polled.env.payload
      check("client invoke: approval still required after stop",
            question != nil, $question)
      if question != nil:
        check("client invoke: approval carries conversation identity",
              question{"sessionId"}.getStr("") == sid, $question)
        nc.publish("svc.session." & sid & ".steer",
          Envelope(v: 1, id: newId(), kind: ekEvent,
                   payload: %*{"__cancel": true}).encode())
        sleep(300)
        check("client invoke: idle stop does not answer the approval",
              not pollEnv(replies, 100).found)
        nc.publish("ev.approval.reply",
          Envelope(v: 1, id: newId(), kind: ekEvent,
                   payload: %*{"id": question{"id"}.getStr(""),
                               "ok": attempt == 0}).encode())
      var controlReply: JsonNode = nil
      while controlReply == nil and epochTime() < controlDeadline:
        let polled = pollEnv(replies, 50)
        if polled.found: controlReply = callerOf(polled.env)
      if attempt == 0:
        check("client invoke: explicit approval executes the tool",
              controlReply != nil and
              controlReply{"result"}{"text"}.getStr("").contains("control-ok"),
              $controlReply)
      else:
        check("client invoke: explicit denial still refuses the tool",
              controlReply != nil and
              controlReply{"error"}.getStr("").contains("approval denied"),
              $controlReply)

  # -------------------------------------------------------------------------
  # 8b. A __cancel that arrives while the runner is IDLE must not abort the
  # next turn. Reported shape: "I press ESC twice, then I must type continue
  # twice before anything happens — the second continue gives me another
  # cancelled".
  #
  # The stray control needs a SUBSCRIBER with no turn running, which is why
  # this takes two turns on one session: the first turn creates the runner and
  # its steer subscription; after it finishes the runner sits idle with the
  # subscription live; the cancel then lands unread AND raises no flag; the
  # second turn must still run.
  #
  # (An earlier version of this test published the cancel BEFORE any runner
  # existed. NATS drops a message with no subscriber, so nothing was ever
  # queued and the test passed with the bug present — a test that cannot fail.)
  block staleCancelDoesNotAbortNextTurn:
    var p = startProbe("stalecancel", @[("NIF_MOCK_ROUNDS", "2")])
    defer: p.stopProbe()
    let nc = p.nc
    let sid = "stalecancel-" & $int(epochTime())

    proc runTurn(content: string): JsonNode =
      let inbox = "_INBOX.stalecancel." & newId()
      let replies = openSub(nc, inbox)
      defer: natsSubscription_Destroy(replies)
      publishCall(nc, "svc.core.call", inbox,
                  callEnvelope("session", %*{"sessionId": sid,
                                             "content": content}, "probe"))
      let deadline = epochTime() + 90.0
      while epochTime() < deadline:
        let polled = pollEnv(replies, 50)
        if polled.found: return callerOf(polled.env)
      nil

    # Turn 1: creates the runner. The runner stays alive afterwards (idle
    # retirement is 600s by default, far beyond this test).
    let first = runTurn("first")
    check("stale cancel: the first turn completes",
          first != nil and first{"turnError"}.getStr("") == "", $first)

    # The straggler: a cancel published while NO turn runs. Now the steer
    # subscription EXISTS (the runner is alive), so this is genuinely queued.
    # Wait until the runner is genuinely IDLE before publishing: its main loop
    # does not pump the steer subscription while waiting for calls, so the
    # control stays UNREAD in the subscription until the next turn starts.
    # That is the deterministic shape of the bug — no race with the previous
    # turn's tail. (With a short wait the message could be consumed by the
    # tail's dispatch pumps instead, which is why an earlier version of this
    # test passed with the bug present.)
    sleep(1500)
    nc.publish("svc.session." & sid & ".steer",
      Envelope(v: 1, id: "stale-cancel", kind: ekEvent,
               payload: %*{"__cancel": true}).encode())
    sleep(1000)

    # Turn 2 must run to completion, not die on the queued control.
    let second = runTurn("second")
    check("stale cancel: the NEXT turn runs to completion, not cancelled",
          second != nil and second{"turnError"}.getStr("") == "", $second)
    check("stale cancel: it produced an answer",
          second != nil and second{"reply"}.getStr("").len > 0, $second)

  # -------------------------------------------------------------------------
  # 8c. The reported sequence: ESC twice cancels a turn, and the "continue"
  # the human types afterwards RUNS instead of dying on a stale control.
  #
  # The cancel must be published once the turn is genuinely WORKING
  # (ev.session.<id>.toolcall), not on a blind sleep: a control published
  # before the turn starts is, correctly, discarded as stale — so a test that
  # publishes early tests the opposite of its name. The detailed end-to-end
  # coverage (one 'continue', no second cancellation) lives in
  # tests/t_esccancel.nim, which runs this sequence in isolation; here it is
  # kept to the turn outcome so the suite's runtime stays bounded.
  block escapeTwiceThenContinue:
    var p = startProbe("esc2continue", @[("NIF_MOCK_ROUNDS", "3"),
                                         ("NIF_MOCK_TOOLCMD", "sleep 4")])
    defer: p.stopProbe()
    let nc = p.nc
    let sid = "esc2continue-" & $int(epochTime())
    let toolSub = openSub(nc, "ev.session." & sid & ".toolcall")
    defer: natsSubscription_Destroy(toolSub)
    let inbox = "_INBOX.esc2." & newId()
    let replies = openSub(nc, inbox)
    defer: natsSubscription_Destroy(replies)
    publishCall(nc, "svc.core.call", inbox,
                callEnvelope("session", %*{"sessionId": sid,
                                           "content": "work"}, "probe"))
    var working = false
    let startDeadline = epochTime() + 30.0
    while not working and epochTime() < startDeadline:
      working = pollEnv(toolSub, 50).found
    check("esc twice: the turn reached a tool call (live for a cancel)",
          working)
    for i in 1 .. 2:
      nc.publish("svc.session." & sid & ".steer",
        Envelope(v: 1, id: "esc-" & $i, kind: ekEvent,
                 payload: %*{"__cancel": true}).encode())
      sleep(120)
    var first: JsonNode = nil
    let firstDeadline = epochTime() + 60.0
    while first == nil and epochTime() < firstDeadline:
      let polled = pollEnv(replies, 50)
      if polled.found: first = callerOf(polled.env)
    check("esc twice: the turn ends cancelled",
          first != nil and first{"turnError"}.getStr("").contains("cancelled"),
          $first)

  # -------------------------------------------------------------------------
  # 9. `session {stop: true}` DURING a turn is accepted and stops it. This is
  # the one op that must not answer "busy": it is the only way a caller with
  # no bus subscription of its own (a Fleet requester across the country) can
  # cancel a running turn, and it used to be refused with exactly that busy
  # error — the moment it was needed. Regression for pumpBusyCall's exception.
  block stopDuringTurn:
    var p = startProbe("stopmidturn", @[("NIF_MOCK_ROUNDS", "2"),
                                        ("NIF_MOCK_TOOLCMD", "sleep 30"),
                                        ("NIF_AUTO_APPROVE", "1")])
    defer: p.stopProbe()
    let nc = p.nc
    let sid = "stopmidturn-" & $int(epochTime())
    var seen: seq[JsonNode] = @[]
    let turnInbox = "_INBOX.stopmidturn." & newId()
    let turnReplies = openSub(nc, turnInbox)
    let directed = openSub(nc, "svc.approval.probe.request")
    let calls = openSub(nc, "ev.session.*.toolcall")
    defer:
      natsSubscription_Destroy(turnReplies)
      natsSubscription_Destroy(directed)
      natsSubscription_Destroy(calls)
    publishCall(nc, "svc.core.call", turnInbox,
                callEnvelope("session", %*{"sessionId": sid, "content": "work"},
                             "probe"))

    # Wait until a real tool dispatch is in flight: the wide window in which
    # the runner's idle slots serve the busy pump.
    var dispatching = false
    let dispatchDeadline = epochTime() + 60.0
    while not dispatching and epochTime() < dispatchDeadline:
      discard serviceQuestions(nc, [directed], "yes", seen)
      let polled = pollEnv(calls, 50)
      if polled.found and polled.env.payload{"phase"}.getStr("") == "start" and
          polled.env.payload{"tool"}.getStr("") == "bash":
        dispatching = true
    check("stop mid-turn: a tool dispatch is in flight", dispatching)

    # THE regression: a stop call lands on the general surface (svc.core.call,
    # what a remote peer uses) while the turn runs.
    let stopInbox = "_INBOX.stopcall." & newId()
    let stopReplies = openSub(nc, stopInbox)
    defer: natsSubscription_Destroy(stopReplies)
    let stoppedAt = epochTime()
    publishCall(nc, "svc.core.call", stopInbox,
                callEnvelope("session", %*{"sessionId": sid, "stop": true}))
    var stopReply: JsonNode = nil
    let stopDeadline = epochTime() + 5.0
    while stopReply == nil and epochTime() < stopDeadline:
      discard serviceQuestions(nc, [directed], "yes", seen)
      let polled = pollEnv(stopReplies, 50)
      if polled.found: stopReply = callerOf(polled.env)
    check("stop mid-turn: the stop call is answered at once, not refused busy",
          stopReply != nil and stopReply{"error"}.getStr("").len == 0 and
          epochTime() - stoppedAt < 5.0,
          $stopReply)
    check("stop mid-turn: it reports REQUESTED, never a claimed outcome",
          stopReply != nil and stopReply{"stopped"}.getStr("") == "requested" and
          stopReply{"note"}.getStr("").contains("confirm"),
          $stopReply)

    # ...and the turn really ends, rather than running out its sleep.
    var turnReply: JsonNode = nil
    let doneDeadline = epochTime() + 25.0
    while turnReply == nil and epochTime() < doneDeadline:
      discard serviceQuestions(nc, [directed], "yes", seen)
      let polled = pollEnv(turnReplies, 50)
      if polled.found: turnReply = callerOf(polled.env)
    check("stop mid-turn: the running turn actually stops",
          turnReply != nil and
          turnReply{"turnError"}.getStr("").contains("cancelled") and
          epochTime() - stoppedAt < 20.0,
          "took " & $(epochTime() - stoppedAt) & "s: " & $turnReply)

  report("CONTROLS")

main()
