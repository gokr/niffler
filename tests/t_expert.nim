## expert advisory peer tests (docs/research/EXPERT.md).
##
## Boots a sandbox core (store + bash + git) with a test-only mock llm
## (tests/mock_llm.nim) and the expert component. One expert follows one
## working session; the scripted working turn calls bash, giving the expert a
## window to judge and deliver turn-bound advice mid-turn. Asserts the full
## loop: ev.session.*.turn start/done with a shared turnId, the advise
## request/reply accepted while the turn is live, the advisory folded into
## the conversation as a marked user message (and persisted), expert_status
## diagnostics, and stale-advise rejection after the turn ends.

import std/[json, os, osproc, strutils, times]
import natsnim
import envelope
import helpers

proc waitComponent(nc: NatsConnection, name: string, secs = 20): bool =
  ## Poll the catalog's component view until `name` is registered.
  for i in 0 ..< secs * 5:
    let snap = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
    if snap{"components"}{name} != nil:
      return true
    sleep(200)
  return false

proc adviseRequest(nc: NatsConnection, sessionId: string,
                   payload: JsonNode, timeoutMs = 10_000): JsonNode =
  ## Publish an advise request to the runner's turn-bound surface and return
  ## the {accepted, reason?} reply.
  let data = callEnvelope("advise", payload, "t-expert").encode()
  var msg: ptr natsMsg
  let st = natsConnection_Request(addr msg, nc.conn,
    ("svc.session." & sessionId & ".advise").cstring,
    data.cstring, data.len.cint, timeoutMs.int64)
  if st != NATS_OK:
    return %*{"error": "nats " & $st}
  let r = decode($natsMsg_GetData(msg))
  natsMsg_Destroy(msg)
  return r.args

proc drainTurnEvents(sub: ptr natsSubscription): seq[JsonNode] =
  ## Collect whatever ev.session.*.turn events are queued right now.
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, sub, 100)
    if st != NATS_OK: break
    let env = decode($natsMsg_GetData(msg))
    natsMsg_Destroy(msg)
    if env.kind == ekEvent and env.payload != nil:
      result.add(env.payload)

proc stopHard(p: var Process) =
  if p != nil and p.running():
    p.terminate()
    sleep(500)
    if p.running(): p.kill()
    sleep(100)
  if p != nil: p.close()
  p = nil

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  for bin in ["niffler", "session", "store-sqlite", "bash", "git", "expert",
              "skills"]:
    if not fileExists(repoRoot / "var" / "bin" / bin):
      fail("missing binary " & bin & " — run `make build` first")
      quit(1)
  let sandbox = newCoreSandbox("expert", ["store", "config", "bash", "git",
                                          "llm", "skills", "expert"])
  let root = sandbox.root
  echo "sandbox root: ", root
  # Replace the copied real llm binary with the test-only mock (no provider,
  # no network): same component name, same hidden chat tool contract.
  let llmBin = sandbox.sandboxBin("llm")
  let compProc = startProcess("nim", args = [
    "c", "--hints:off", "--warnings:off",
    "--path:" & repoRoot / "sdk",
    "-o:" & llmBin,
    repoRoot / "tests" / "mock_llm.nim"],
    options = {poUsePath, poStdErrToStdOut})
  defer: compProc.close()
  if waitForExit(compProc, fixtureCompileTimeoutMs) != 0:
    fail("mock llm failed to compile")
    quit(1)
  # NOTE: sandbox intentionally kept on failure for post-mortem (cleaned by OS)

  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()

  let mockLog = root / "var" / "mock-llm.jsonl"
  var coreProc = startComponent(sandbox.sandboxBin("niffler"), url, root = root,
                                extra = [("NIF_AUTO_APPROVE", "1"),
                                         ("NIF_MOCK_LOG", mockLog)],
                                logFile = root / "var" / "test-logs" / "core-expert.log")
  defer: stopHard(coreProc)

  var coreUp = false
  for i in 0 ..< 100:
    let r = call(nc, "core", "catalog", %*{"op": "list"}, 3_000)
    if r{"error"} == nil and r{"tools"} != nil:
      coreUp = true
      break
    sleep(200)
  check("core up", coreUp)

  # The manifest autostarts every sandbox component; wait for the ones the
  # scenario actually depends on (llm + expert register their tools, git
  # provides the git_diff tool the mock's steer names).
  check("store registered", waitComponent(nc, "store"))
  check("config registered", waitComponent(nc, "config"))
  check("mock llm registered", waitComponent(nc, "llm"))
  check("git registered", waitComponent(nc, "git"))
  check("skills registered", waitComponent(nc, "skills"))
  check("expert registered", waitComponent(nc, "expert"))

  # The expert declares its settings domain from its first idle tick (about
  # half a second after registration), and config answers "not found" until
  # that lands. Wait for the declaration before touching expert.follow.
  var domainReady = false
  for _ in 0 ..< 100:
    let listed = call(nc, "config", "config_list", %*{})
    for d in listed{"domains"}:
      if d{"domain"}.getStr("") == "expert.follow": domainReady = true
    if domainReady: break
    sleep(100)
  check("expert.follow domain declared", domainReady)

  # Watch the turn lifecycle events for the session we are about to run.
  var turnSub: ptr natsSubscription
  let tst = natsConnection_SubscribeSync(addr turnSub, nc.conn,
                                         "ev.session.*.turn".cstring)
  check("subscribe ev.session.*.turn", checkStatus(tst))
  defer: natsSubscription_Destroy(turnSub)

  let sessionId = "conv-expert-" & $int(epochTime())

  # The judge must be configured: there is no shared default (the expert can
  # follow several conversations with different models), and the harness's
  # active provider is a different backend entirely.
  let unconfigured = call(nc, "expert", "expert_follow",
                          %*{"session_id": sessionId}, 15_000)
  check("expert_follow refused without a configured judge",
        not unconfigured{"ok"}.getBool(true) and
        unconfigured{"code"}.getStr() == "judge-unconfigured" and
        unconfigured{"error"}.getStr().contains("judgeProvider"), $unconfigured)
  # Automatic following cannot be armed without a judge either: the owner
  # refuses the settings change, not just the follow.
  let autoRefused = call(nc, "config", "config_patch",
                         %*{"domain": "expert.follow", "patch": {"auto": true}},
                         15_000)
  check("auto-follow refused without a configured judge",
        not autoRefused{"ok"}.getBool(true) and
        autoRefused{"error"}.getStr().contains("judgeProvider"), $autoRefused)
  let setJudge = call(nc, "config", "config_patch", %*{
    "domain": "expert.follow",
    "patch": {"judgeProvider": "mock-provider", "judgeModel": "mock-model"}},
    15_000)
  check("judge settings accepted", setJudge{"ok"}.getBool(false), $setJudge)
  let autoAllowed = call(nc, "config", "config_patch",
                         %*{"domain": "expert.follow", "patch": {"auto": true}},
                         15_000)
  check("auto-follow allowed once a judge is configured",
        autoAllowed{"ok"}.getBool(false), $autoAllowed)
  # A restarted expert must LOAD the stored settings: the snapshot starts
  # empty and is only refreshed by ev.config.updated, so without an explicit
  # load on first use a restart saw auto=false and no judge until someone
  # patched the domain again.
  discard call(nc, "core", "kill", %*{"name": "expert"}, 15_000)
  sleep(300)
  let respawned = call(nc, "core", "spawn",
                       %*{"name": "expert", "binary": "var/bin/expert"}, 20_000)
  check("expert respawned", respawned{"ok"}.getBool(false), $respawned)
  check("expert re-registered", waitComponent(nc, "expert"))
  var reloaded: JsonNode = nil
  for _ in 0 ..< 50:
    reloaded = call(nc, "expert", "expert_status", %*{}, 10_000)
    if reloaded{"auto"}.getBool(false): break
    sleep(100)
  check("restarted expert loads auto from the store",
        reloaded{"auto"}.getBool(false), $reloaded)
  check("restarted expert loads the judge pair",
        reloaded{"judgeConfigured"}.getBool(false) and
        reloaded{"judgeModel"}.getStr("") == "mock-model" and
        reloaded{"judgeProvider"}.getStr("") == "mock-provider", $reloaded)

  # With auto on, clearing the judge model must be refused too: that change
  # would leave automatic following armed without a judge.
  let resetJudge = call(nc, "config", "config_reset", %*{
    "domain": "expert.follow", "properties": ["judgeModel"]}, 15_000)
  check("clearing the judge model refused while auto is on",
        not resetJudge{"ok"}.getBool(true) and
        resetJudge{"error"}.getStr().contains("judgeProvider"), $resetJudge)
  # Auto off again: the three scenarios arm follows explicitly.
  let autoOff = call(nc, "config", "config_patch",
                     %*{"domain": "expert.follow", "patch": {"auto": false}},
                     15_000)
  check("auto-follow turned off", autoOff{"ok"}.getBool(false), $autoOff)

  # A record that predates the rule (auto on, no judge — the state real
  # deployments were left in) must be repair-able one field at a time: the
  # owner refuses only arming auto without a judge and breaking a configured
  # pair while auto is on, never the first half of a repair.
  let cleared = call(nc, "config", "config_reset", %*{
    "domain": "expert.follow",
    "properties": ["judgeModel", "judgeProvider"]}, 15_000)
  check("judge fields cleared while auto is off", cleared{"ok"}.getBool(false), $cleared)
  discard call(nc, "store", "put", %*{"kind": "expert-settings", "id": "main",
    "value": {"values": {"auto": true}}}, 10_000)
  let repairOne = call(nc, "config", "config_patch", %*{
    "domain": "expert.follow", "patch": {"judgeProvider": "mock-provider"}},
    15_000)
  check("legacy auto-on record can set judgeProvider first",
        repairOne{"ok"}.getBool(false), $repairOne)
  let repairTwo = call(nc, "config", "config_patch", %*{
    "domain": "expert.follow", "patch": {"judgeModel": "mock-model"}}, 15_000)
  check("then judgeModel", repairTwo{"ok"}.getBool(false), $repairTwo)
  let breakPair = call(nc, "config", "config_reset", %*{
    "domain": "expert.follow", "properties": ["judgeProvider"]}, 15_000)
  check("breaking a configured pair while auto is on refused",
        not breakPair{"ok"}.getBool(true) and
        breakPair{"error"}.getStr().contains("judgeProvider"), $breakPair)
  let autoOff2 = call(nc, "config", "config_patch",
                      %*{"domain": "expert.follow", "patch": {"auto": false}},
                      15_000)
  check("auto-follow turned off again", autoOff2{"ok"}.getBool(false), $autoOff2)

  # Arm the expert BEFORE the turn so it sees the turn-start event. No
  # provider/model arguments: the configured judge settings supply both.
  let follow = call(nc, "expert", "expert_follow",
                    %*{"session_id": sessionId}, 15_000)
  check("expert_follow ok", follow{"ok"}.getBool(false), $follow)
  check("expert_follow captured knowledge",
        follow{"knowledgeVersion"}.getStr("").len > 0, $follow)

  # One working turn: mock round 1 returns a bash tool_call (the expert gets
  # its mid-turn window), the advisory is folded, round 2 ends the turn.
  let turn = call(nc, "core", "session",
                  %*{"sessionId": sessionId, "content": "Show me the diff"},
                  120_000)
  check("turn ok", turn{"error"} == nil, $turn)
  check("turn reply is the scripted final",
        turn{"reply"}.getStr("") == "working-done", $turn)

  # Turn lifecycle: start + done sharing one non-empty turnId, start carries
  # the user request.
  let events = drainTurnEvents(turnSub)
  var startEv: JsonNode = nil
  var doneEv: JsonNode = nil
  for e in events:
    if e{"phase"}.getStr("") == "start" and startEv == nil: startEv = e
    if e{"phase"}.getStr("") == "done" and doneEv == nil: doneEv = e
  check("turn start event seen", startEv != nil, $events)
  check("turn done event seen", doneEv != nil, $events)
  if startEv != nil and doneEv != nil:
    let tid = startEv{"turnId"}.getStr("")
    check("turnId non-empty", tid.len > 0, $startEv)
    check("turn events share turnId",
          tid == doneEv{"turnId"}.getStr(""), $doneEv)
    check("turn start carries the user request",
          startEv{"content"}.getStr("") == "Show me the diff", $startEv)

  # The advisory was accepted mid-turn and folded into the conversation as a
  # marked user message (persisted via the store).
  let msgs = call(nc, "store", "list",
                  %*{"kind": "message", "idPrefix": sessionId & ":",
                     "limit": 200}, 10_000)
  check("advisory folded into transcript",
        ($msgs).contains("[Niffler advisor: expert]"), $msgs)

  # Diagnostics reflect one accepted steer. The session form returns that
  # follow's frame (target, skills, knowledgeVersion, per-session counters);
  # the no-arg aggregate form only carries the target list + lifetime
  # diagnostics (expert multi-target).
  let status = call(nc, "expert", "expert_status",
                    %*{"session_id": sessionId}, 10_000)
  check("expert_status ok", status{"ok"}.getBool(false), $status)
  check("expert_status target", status{"target"}.getStr("") == sessionId,
        $status)
  check("expert saw a steer", status{"steers"}.getInt(0) >= 1, $status)
  check("expert steer accepted", status{"accepted"}.getInt(0) >= 1, $status)
  check("expert token accounting reports cached input",
        status{"tokens"}{"cached"}.getInt(0) >= 800 and
        status{"tokens"}{"prompt"}.getInt(0) >= 900, $status)
  check("expert_status reports the configured judge",
        status{"provider"}.getStr("") == "mock-provider" and
        status{"model"}.getStr("") == "mock-model", $status)
  # A settings change applies to an ALREADY-followed session without a
  # re-follow: the judge is resolved at judgment time, not frozen at follow.
  discard call(nc, "config", "config_patch", %*{
    "domain": "expert.follow", "patch": {"judgeModel": "live-model"}}, 15_000)
  let liveStatus = call(nc, "expert", "expert_status",
                        %*{"session_id": sessionId}, 10_000)
  check("settings change re-resolves the judge of an existing follow",
        liveStatus{"model"}.getStr("") == "live-model", $liveStatus)
  discard call(nc, "config", "config_patch", %*{
    "domain": "expert.follow", "patch": {"judgeModel": "mock-model"}}, 15_000)
  # The judge call carried the configured provider/model, never a default.
  check("mock llm request log captured", fileExists(mockLog))
  var sawJudge = false
  var judgeProvider = ""
  var judgeModel = ""
  if fileExists(mockLog):
    for line in lines(mockLog):
      let row = parseJson(line)
      if row{"sessionId"}.getStr("").startsWith("expert-"):
        sawJudge = true
        judgeProvider = row{"provider"}.getStr("")
        judgeModel = row{"model"}.getStr("")
  check("judge called with the configured provider and model",
        sawJudge and judgeProvider == "mock-provider" and
        judgeModel == "mock-model", $judgeProvider & " / " & $judgeModel)
  # The knowledge prefix embeds the reviewed bundled skills (the sandbox
  # runs the real skills component, so the load path is exercised end to
  # end) — the judge's steer guidance comes from them.
  check("expert loaded every bundled skill",
        status{"skills"} != nil and status{"skills"}.getElems().len >= 3 and
        $status["skills"] == $status["skills"] and
        ($status["skills"]).contains("niffler-tools") and
        ($status["skills"]).contains("niffler-harness"),
        $status)
  let v1 = status{"knowledgeVersion"}.getStr("")

  # Turn-bound guarantee: after the turn, a late advise is rejected, never
  # queued into the next turn.
  let late = adviseRequest(nc, sessionId, %*{
    "sessionId": sessionId, "turnId": "turn-bogus",
    "kind": "advisor", "source": "expert", "content": "late advice"})
  check("late advise rejected", late{"accepted"}.getBool(false) == false,
        $late)
  check("late advise reason",
        late{"reason"}.getStr("") in ["no-active-turn", "stale-turn"], $late)

  # Scenario 2 — session-visible knowledge: a session frozen with a tool
  # allowlist of ["bash"] cannot reach git_diff (the allowlist gates even
  # discover/invoke), so the mock's git_diff steer must be suppressed as
  # not visible. The expert armed at follow time has no exposure to read
  # yet (the session has never run a turn), falls back to the global direct
  # set, and must rebuild at the first turn start — the suppression proves
  # the rebuild happened with the allowlist applied.
  sleep(9000)  # EvalCooldownMs spacing: this turn needs its own judgment
  let s2 = "conv-expert-" & $int(epochTime())
  let follow2 = call(nc, "expert", "expert_follow",
                     %*{"session_id": s2, "provider": "mock-provider",
                        "model": "override-model"}, 15_000)
  check("expert_follow s2 ok", follow2{"ok"}.getBool(false), $follow2)
  let turn2 = call(nc, "core", "session",
                   %*{"sessionId": s2, "content": "Show me the diff",
                      "tools": ["bash"]}, 120_000)
  check("s2 turn ok", turn2{"error"} == nil, $turn2)
  sleep(500)  # let the expert finish the judgment the turn triggered
  let status2 = call(nc, "expert", "expert_status", %*{}, 10_000)
  check("s2 steer suppressed as not session-visible",
        status2{"steers"}.getInt(0) == 1, $status2)
  check("s2 suppression counted", status2{"errors"}.getInt(0) >= 1, $status2)
  let status2s = call(nc, "expert", "expert_status",
                      %*{"session_id": s2}, 10_000)
  check("s2 turn-start rebuild changed the knowledge version",
        status2s{"knowledgeVersion"}.getStr("") != v1, $status2s)
  check("per-follow model/provider override reported",
        status2s{"provider"}.getStr("") == "mock-provider" and
        status2s{"model"}.getStr("") == "override-model", $status2s)
  var sawOverride = false
  if fileExists(mockLog):
    for line in lines(mockLog):
      let row = parseJson(line)
      if row{"sessionId"}.getStr("") == "expert-" & s2 and
          row{"model"}.getStr("") == "override-model" and
          row{"provider"}.getStr("") == "mock-provider":
        sawOverride = true
  check("judge override reached the llm call", sawOverride)

  # Scenario 3 — tool-change gate: a steer naming only tools already in the
  # activity frame (the worker is mid-bash) is repetition, not a correction.
  # The expert must suppress it structurally, without any phrase matching.
  sleep(9000)  # cooldown spacing, as above
  let s3 = "conv-expert-" & $int(epochTime())
  let follow3 = call(nc, "expert", "expert_follow",
                     %*{"session_id": s3}, 15_000)
  check("expert_follow s3 ok", follow3{"ok"}.getBool(false), $follow3)
  let turn3 = call(nc, "core", "session",
                   %*{"sessionId": s3, "content": "Run the build"}, 120_000)
  check("s3 turn ok", turn3{"error"} == nil, $turn3)
  sleep(500)
  let status3 = call(nc, "expert", "expert_status", %*{}, 10_000)
  check("s3 steer suppressed by the tool-change gate",
        status3{"steers"}.getInt(0) == 1, $status3)
  check("s3 suppression counted as silence",
        status3{"silences"}.getInt(0) >= 1, $status3)

  report("EXPERT")

main()
