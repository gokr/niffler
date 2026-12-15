## Hooks steering gate — end-to-end (issue #146).
##
## t_hookpolicy_unit pins the decisions; this file proves they are WIRED:
## core asks the preflight tool once per dispatch, a deny never reaches the
## target component, an ask uses the existing approval transport, an allow
## never bypasses x-harness.approval, and NIF_AUTO_APPROVE cannot turn a deny
## into an allow. Each case boots its own harness so the policy (read at boot)
## is the only variable.

import std/[json, os, osproc, strutils, times]
import natsnim
import envelope
import helpers

const approvalAlwaysTool = "bash"

type
  Case = object
    name: string
    policy: string          ## "" = no policy file
    autoApprove: bool
    strictEnv: bool         ## assert the component's strict behavior via policy
    extraEnv: seq[(string, string)]

proc policyFile(root, content: string): string =
  result = root / "hook-policy.json"
  writeFile(result, content)

proc describeForTest(node: JsonNode): string =
  if node == nil: return "nil"
  if node.kind == JObject:
    for _, v in node:
      if v == nil: return "<null child>"
  $node

proc invoke(nc: NatsConnection, session, tool: string, args: JsonNode,
            caller = "hooktest", timeoutMs = 60_000): JsonNode =
  ## Client control invoke (the docs' "no inference" tool path): it goes
  ## through the same dispatch gate as a model call, with a caller identity.
  let data = callEnvelope("session",
    %*{"sessionId": session,
       "invoke": {"tool": tool, "arguments": args}}, caller).encode()
  var msg: ptr natsMsg
  let st = natsConnection_Request(addr msg, nc.conn, "svc.core.call",
                                  data.cstring, data.len.cint,
                                  timeoutMs.int64)
  if st == NATS_TIMEOUT: return %*{"error": "timeout"}
  if not checkStatus(st): return %*{"error": "nats " & $st}
  let reply = decode($natsMsg_GetData(msg))
  natsMsg_Destroy(msg)
  if reply.kind == ekError:
    return %*{"error": reply.error{"message"}.getStr("component error"),
              "code": reply.error{"code"}.getStr("")}
  # Success wraps as {ok, result}; a refusal arrives as {error}.
  if reply.args{"result"} != nil: return reply.args{"result"}
  reply.args

proc deniedText(r: JsonNode): string =
  ## A denied tool call surfaces either as {error} on the invoke envelope or as
  ## an error result from the tool; both are "the model sees the reason".
  if r == nil: return ""
  if r{"error"}.getStr("").len > 0: return r{"error"}.getStr("")
  if r{"code"}.getStr("").len > 0:
    return r{"code"}.getStr("") & " " & r{"text"}.getStr("")
  if r{"text"}.getStr("").len > 0: return r{"text"}.getStr("")
  $r

proc drain(sub: ptr natsSubscription): seq[JsonNode] =
  ## Every event currently queued on a subscription, decoded.
  while true:
    var msg: ptr natsMsg
    if natsSubscription_NextMsg(addr msg, sub, 0) != NATS_OK: break
    let data = $natsMsg_GetData(msg)
    natsMsg_Destroy(msg)
    try: result.add(decode(data).payload)
    except CatchableError: discard

proc openSub(nc: NatsConnection, subject: string): ptr natsSubscription =
  var sub: ptr natsSubscription
  if not checkStatus(natsConnection_SubscribeSync(addr sub, nc.conn,
                                                  subject.cstring)):
    fail("subscribe " & subject)
  sub

type
  Harness = object
    root: string
    server: Process
    core: Process
    hooks: Process
    nc: NatsConnection

proc boot(tag, policy, autoApprove: string,
          extra: seq[(string, string)] = @[],
          components: seq[string] = @["store", "bash", "llm", "hooks"]):
    tuple[h: Harness, url: string] =
  let started = startNats()
  result.h.server = started.prc
  result.url = started.url
  let sandbox = newCoreSandbox(tag, components)
  # newCoreSandbox owns its own root; use it as the harness root.
  result.h.root = sandbox.root
  createDir(result.h.root / "ws")
  var env = @[("NIF_AUTO_APPROVE", autoApprove),
              ("NIF_AUTO_CONTINUE", "0"),
              ("NIF_APPROVALS_DEFAULT", "")]
  if policy.len > 0:
    env.add(("NIF_HOOKS_POLICY", policyFile(result.h.root, policy)))
  for kv in extra: env.add(kv)
  result.h.core = startComponent(result.h.root / "var" / "bin" / "niffler",
                                 started.url, root = result.h.root, extra = env,
                                 logFile = result.h.root / "core.log")
  result.h.nc = waitConnect(started.url)
  var up = false
  for i in 0 ..< 150:
    let c = call(result.h.nc, "core", "catalog", %*{"op": "components"},
                 5_000)
    if c{"components"}{"store"} != nil and c{"components"}{"bash"} != nil and
        c{"components"}{"hooks"} != nil:
      up = true
      break
    sleep(200)
  if not up:
    echo "CORE LOG:\n" & readFile(result.h.root / "core.log")
    fail(tag & ": harness never came up")
  discard sandbox  # the sandbox record is only for the root/copies

proc stop(h: var Harness) =
  try: h.nc.close()
  except CatchableError: discard
  if h.core != nil: stopProcess(h.core)
  if h.hooks != nil: stopProcess(h.hooks)
  if h.server != nil: stopServer(h.server)
  if h.root.len > 0: removeDir(h.root)

proc withHarness(tag, policy, autoApprove: string,
                 body: proc(nc: NatsConnection, root: string),
                 components: seq[string] = @["store", "bash", "llm", "hooks"]) =
  var (h, url) = boot(tag, policy, autoApprove, @[], components)
  defer: stop(h)
  body(h.nc, h.root)

proc main() =
  let bash = approvalAlwaysTool

  # --- 1. no policy: dispatch is unchanged and no gate exists -------------
  withHarness("hookveto-open", "", "1", proc(nc: NatsConnection, root: string) =
    let marker = root / "should-not-exist"
    let r = invoke(nc, "hook-open", bash,
                   %*{"command": "echo open-path-ran"})
    check("a tool still runs with no hooks policy",
          deniedText(r).contains("open-path-ran"), deniedText(r))
    let cat = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
    check("the hooks component is present but has no policy",
          cat{"components"}{"hooks"} != nil)
    # `evaluated: 0` is the honest "nothing configured" answer; the gate
    # asked exactly once and got no matching hooks.
    # With no policy the preflight tool is NOT REGISTERED at all: the gate has
    # nothing to find, so no request is published and no probe timeout can
    # exist. A registered-but-idle gate would still cost a round trip on every
    # dispatch, which is exactly the latency the no-config path must not pay.
    let hooksEntry = cat{"components"}{"hooks"}
    var preflightAbsent = hooksEntry != nil
    var toolNames = "<no tools>"
    if preflightAbsent:
      # The component view is {component: [tool names...]}, so the entry IS
      # the array.
      toolNames = $hooksEntry
      preflightAbsent = not toolNames.contains("hooks_preflight")
    check("with no policy the preflight tool is absent",
          preflightAbsent, "hooks entry present: " & $(hooksEntry != nil))
    let gateProbe = call(nc, "hooks", "hooks_preflight",
      %*{"tool": "bash", "component": "bash", "effect": "write",
         "args": %*{"command": "echo hi"}}, 3_000)
    check("calling the absent gate fails (no responder)",
          gateProbe{"error"}.getStr("").len > 0, $gateProbe)
    discard marker)

  # --- 2. deny: no execution, no approval prompt, reason in the result ----
  let denyPolicy = $(%*{"hooks": [
    %*{"id": "no-rm", "event": "preToolUse",
       "match": {"tool": "bash", "command": "*rm -rf*"},
       "action": "deny", "reason": "rm -rf is forbidden in this workspace"}]})
  withHarness("hookveto-deny", denyPolicy, "1", proc(nc: NatsConnection,
                                                    root: string) =
    let marker = root / "hook-denied-ran"
    let approvals = openSub(nc, "ev.approval.request")
    let directed = openSub(nc, "svc.approval.*.request")
    let audit = openSub(nc, "ev.hook.execution")
    defer:
      natsSubscription_Destroy(approvals)
      natsSubscription_Destroy(directed)
      natsSubscription_Destroy(audit)
    let r = invoke(nc, "hook-deny", bash,
      %*{"command": "rm -rf " & (root / "ws") & " && touch " & marker})
    let text = deniedText(r)
    check("a denied call never ran",
          not fileExists(marker), text)
    check("the denial is marked as policy, not an approval decline",
          text.contains("E_HOOK_DENIED") and text.contains("no-rm"),
          text)
    check("the hook reason reaches the model",
          text.contains("rm -rf is forbidden"), text)
    sleep(300)
    check("a deny does not reach the human gate",
          drain(approvals).len == 0 and drain(directed).len == 0,
          $drain(approvals) & $drain(directed))
    var denyEvent: JsonNode = nil
    for e in drain(audit):
      if e{"verdict"}.getStr("") == "deny": denyEvent = e
    check("the deny is audited append-only",
          denyEvent != nil and
          denyEvent["hookId"].getStr("") == "no-rm", $denyEvent)
    # A command that does NOT match still runs: the policy is narrow, not a
    # blanket bash denial.
    let ok = invoke(nc, "hook-deny-ok", bash, %*{"command": "echo allowed"})
    check("a non-matching command is unaffected",
          deniedText(ok).contains("allowed"), deniedText(ok)))

  # --- 3. allow does not bypass x-harness.approval ------------------------
  let allowPolicy = $(%*{"hooks": [
    %*{"id": "allow-all", "event": "preToolUse", "action": "allow",
       "match": {"tool": "*"}}]})
  withHarness("hookveto-allow", allowPolicy, "0", proc(nc: NatsConnection,
                                                       root: string) =
    let r = invoke(nc, "hook-allow", bash, %*{"command": "echo should-wait"})
    check("a hook allow still hits the human approval gate",
          deniedText(r).contains("approval denied"), deniedText(r)))

  # --- 4. NIF_AUTO_APPROVE skips the prompt but not a deny ----------------
  withHarness("hookveto-auto", denyPolicy, "1", proc(nc: NatsConnection,
                                                     root: string) =
    let r = invoke(nc, "hook-auto", bash, %*{"command": "rm -rf /tmp/x"})
    check("auto-approve cannot turn a hook deny into an allow",
          deniedText(r).contains("E_HOOK_DENIED"), deniedText(r)))

  # --- 5. strict fails closed; non-strict fails open ----------------------
  let strictPolicy = $(%*{"hooks": [
    %*{"id": "strict-broken", "event": "preToolUse", "match": {"tool": "bash"},
       "action": "allow", "strict": true, "command": "exit 7",
       "reason": "broken policy"}]})
  withHarness("hookveto-strict", strictPolicy, "1", proc(nc: NatsConnection,
                                                         root: string) =
    let marker = root / "strict-ran"
    let cat = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
    check("the strict harness has a bash tool",
          cat{"components"}{"bash"} != nil, $cat)
    let r = invoke(nc, "hook-strict", bash,
      %*{"command": "touch " & marker})
    check("a strict hook that fails denies",
          deniedText(r).contains("E_HOOK_DENIED") and not fileExists(marker),
          deniedText(r)))
  let openPolicy = $(%*{"hooks": [
    %*{"id": "open-broken", "event": "preToolUse", "match": {"tool": "bash"},
       "action": "deny", "strict": false, "command": "exit 7",
       "reason": "broken policy"}]})
  withHarness("hookveto-openfail", openPolicy, "1", proc(nc: NatsConnection,
                                                         root: string) =
    let r = invoke(nc, "hook-openfail", bash, %*{"command": "echo ran-open"})
    check("a non-strict hook that fails is warn-and-allow",
          deniedText(r).contains("ran-open"), deniedText(r)))

  # --- 6. fold: deny beats allow ------------------------------------------
  let foldPolicy = $(%*{"hooks": [
    %*{"id": "a-allow", "event": "preToolUse", "match": {"tool": "bash"},
       "action": "allow"},
    %*{"id": "b-deny", "event": "preToolUse", "match": {"tool": "bash"},
       "action": "deny", "reason": "second hook says no"}]})
  withHarness("hookveto-fold", foldPolicy, "1", proc(nc: NatsConnection,
                                                     root: string) =
    let r = invoke(nc, "hook-fold", bash, %*{"command": "echo no"})
    check("allow + deny folds to deny",
          deniedText(r).contains("E_HOOK_DENIED") and
          deniedText(r).contains("second hook says no"), deniedText(r)))

  # --- 7. ask routes through the existing approval transport -------------
  let askPolicy = $(%*{"hooks": [
    %*{"id": "ask-bash", "event": "preToolUse", "match": {"tool": "bash"},
       "action": "ask", "reason": "the operator wants to see bash"}]})
  withHarness("hookveto-ask", askPolicy, "0", proc(nc: NatsConnection,
                                                   root: string) =
    let directed = openSub(nc, "svc.approval.*.request")
    let broadcast = openSub(nc, "ev.approval.request")
    defer:
      natsSubscription_Destroy(directed)
      natsSubscription_Destroy(broadcast)
    let inbox = "hook-ask-inbox"
    let inboxSub = openSub(nc, inbox)
    defer: natsSubscription_Destroy(inboxSub)
    let req = callEnvelope("session",
      %*{"sessionId": "hook-ask",
         "invoke": {"tool": bash, "arguments": %*{"command": "echo approved"}}},
      "hooktest").encode()
    if not checkStatus(natsConnection_PublishRequest(nc.conn,
        "svc.core.call".cstring, inbox.cstring, req.cstring, req.len.cint)):
      fail("ask: publish")
    var sawHookReason = false
    var answered = false
    var replyText = ""
    let deadline = epochTime() + 60.0
    while epochTime() < deadline:
      for sub in [directed, broadcast]:
        for p in drain(sub):
          if p{"hookReason"}.getStr("").contains("the operator wants to see bash"):
            sawHookReason = true
          let id = p{"id"}.getStr("")
          if id.len > 0:
            nc.publish("ev.approval.reply",
              Envelope(v: 1, id: newId(), kind: ekEvent,
                       payload: %*{"id": id, "ack": true}).encode())
            nc.publish("ev.approval.reply",
              Envelope(v: 1, id: newId(), kind: ekEvent,
                       payload: %*{"id": id, "ok": true}).encode())
            answered = true
      var msg: ptr natsMsg
      if natsSubscription_NextMsg(addr msg, inboxSub, 50) == NATS_OK:
        let data = $natsMsg_GetData(msg)
        natsMsg_Destroy(msg)
        try:
          let env = decode(data)
          if env.kind == ekError:
            replyText = env.error{"message"}.getStr("")
          elif env.args{"result"} != nil:
            replyText = $env.args{"result"}
          else:
            replyText = $env.args
        except CatchableError: discard
        break
    check("the human saw the hook reason",
          sawHookReason, "no hookReason on the approval request")
    check("the ask was answered through the existing transport", answered)
    check("a granted ask runs the tool", replyText.contains("approved"),
          replyText)
    discard)

  # --- 7b. another conversation cannot escape the policy ------------------
  # A delegated child is an ordinary session runner with its own conversation
  # (docs/WIRE.md "Subagent continuation"): the policy is a property of the
  # dispatch gate, which every runner goes through, so a denial applies to a
  # child exactly as to its parent. Drive a second conversation through the
  # same client-invoke path the TUI uses — the shape a subagent's tool call
  # takes — and assert the verdict does not depend on the conversation.
  withHarness("hookveto-child", denyPolicy, "1", proc(nc: NatsConnection,
                                                     root: string) =
    let r = invoke(nc, "child-conv", bash,
                   %*{"command": "rm -rf /tmp/child"})
    check("a second (delegated-shaped) conversation is denied too",
          deniedText(r).contains("E_HOOK_DENIED"), deniedText(r))
    check("the child's result names the policy",
          deniedText(r).contains("no-rm"), deniedText(r)))

  # --- 7c. subagent path: a delegated child meets the same gate ------------
  # A delegated child is an ordinary session runner with its own conversation
  # (docs/WIRE.md "Subagent continuation"): the policy is a property of the
  # dispatch gate, which every runner goes through, so a child cannot route
  # around it by being a different conversation. This case boots the test-only
  # stub llm (ctxtest) whose "agt-hookparent" parent delegates a child that
  # runs the forbidden command; the assertion is on the CHILD's transcript.
  block subagentCase:
    let tag = "hookveto-subagent"
    let repoRoot = getEnv("NIF_REPO_ROOT", getAppDir().parentDir())
    # No "llm" in the manifest: the test-only ctxtest stub registers the
    # `chat` tool under its own name, and the runner resolves a provider by
    # TOOL name, not by the component name "llm". t_agent works the same way.
    let sandbox = newCoreSandbox(tag, ["store", "bash", "hooks"])
    # Kept on failure for post-mortem, matching t_agent; the OS reclaims it.
    let ctxBin = fixtureBin(sandbox, "ctxtest",
                            repoRoot / "components" / "ctxtest" / "main.nim")
    copyFileWithPermissions(repoRoot / "var" / "bin" / "agent",
                            sandbox.sandboxBin("agent"))
    let started = startNats()
    defer: stopServer(started.prc)
    var nc = waitConnect(started.url)
    defer: nc.close()
    let policyPath = policyFile(sandbox.root,
      $(%*{"hooks": [
        %*{"id": "no-rm-child", "event": "preToolUse",
           "match": {"tool": "bash", "command": "*rm -rf*"},
           "action": "deny", "reason": "rm -rf is forbidden"}]}))
    let coreProc = startComponent(sandbox.sandboxBin("niffler"), started.url,
      root = sandbox.root,
      extra = @[("NIF_AUTO_APPROVE", "1"),
                ("NIF_HOOKS_POLICY", policyPath),
                ("NIF_AGENT_WAKES", "0"),
                ("NIF_AGENT_NOTICE_HOLD", "0")],
      logFile = sandbox.root / "core.log")
    defer: stopProcess(coreProc)
    # Wait for CORE first: components announce reg.publish once, fire-and-
    # forget, and a manual (non-manifest) component started before core's
    # catalog subscription exists is never heard from again. t_agent waits for
    # the same reason; starting ctxtest/agent immediately lost them.
    var coreReady = false
    for i in 0 ..< 150:
      let c = call(nc, "core", "catalog", %*{"op": "list"}, 3_000)
      if c{"error"} == nil and c{"tools"} != nil:
        coreReady = true
        break
      sleep(200)
    check("core is serving before the manual components start", coreReady)
    let agentProc = startComponent(sandbox.sandboxBin("agent"), started.url,
      root = sandbox.root,
      extra = @[("NIF_AGENT_WAKES", "0"),
                ("NIF_AGENT_NOTICE_HOLD", "0")],
      logFile = sandbox.root / "agent.log")
    defer: stopProcess(agentProc)
    let ctxProc = startComponent(ctxBin, started.url, root = sandbox.root,
                                 logFile = sandbox.root / "ctxtest.log")
    defer: stopProcess(ctxProc)
    var up = false
    for i in 0 ..< 150:
      let c = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
      if c{"components"}{"store"} != nil and c{"components"}{"bash"} != nil and
          c{"components"}{"hooks"} != nil and c{"components"}{"agent"} != nil and
          c{"components"}{"ctxtest"} != nil:
        up = true
        break
      sleep(200)
    if not up:
      echo "SUBAGENT CORE LOG: " & readFile(sandbox.root / "core.log")
    check("the subagent harness came up", up)
    let parent = call(nc, "core", "session",
      %*{"sessionId": "agt-hookparent", "content": "go"}, 180_000)
    check("the parent turn completed",
          parent != nil and parent.kind == JObject and
          parent{"turnError"}.getStr("").len == 0,
          (if parent == nil or parent.kind != JObject: "nil reply"
           elif parent{"turnError"} == nil: "reply keys: " & $parent
           else: $parent{"turnError"}))
    var childId = ""
    for i in 1 .. 8:
      let m = call(nc, "store", "get",
        %*{"kind": "message",
           "id": "agt-hookparent:" & align($i, 6, '0')}, 10_000)
      if m{"error"} != nil: break
      let content = m{"value"}{"content"}.getStr("")
      let marker = "\"sessionId\":\"agent-"
      let at = content.find(marker)
      if at >= 0:
        let start = at + marker.len - "agent-".len
        var e = start
        while e < content.len and content[e] != '"': inc e
        childId = content[start ..< e]
        break
    check("a child session was created", childId.len > 0, childId)
    var childText = ""
    # The child's runner writes its transcript during the delegated turn, so
    # it should be there by the time agent_run returns — but under a loaded
    # pool the parent's reply can arrive before the last store write is
    # visible. Poll briefly rather than asserting on a race.
    for attempt in 0 ..< 50:
      childText = ""
      if childId.len > 0:
        for i in 1 .. 12:
          let m = call(nc, "store", "get",
            %*{"kind": "message", "id": childId & ":" & align($i, 6, '0')},
            10_000)
          if m{"error"} != nil: break
          childText.add m{"value"}{"content"}.getStr("")
      if childText.contains("E_HOOK_DENIED"): break
      sleep(200)
    check("the delegated child is denied by the same policy",
          childText.contains("E_HOOK_DENIED") and
          childText.contains("rm -rf is forbidden"),
          "childId=" & childId & " text=" & childText)
    check("the child did not run the forbidden command",
          not fileExists("/tmp/hook-child-target"), childText)

  # --- 7c-2. the parallel wave cannot bypass the gate ----------------------
  # `grep` is x-harness.parallel, so two greps in one assistant message fan
  # out as a wave. A wave is a scheduling optimization; the gate runs before
  # a call is fired, exactly like the serial path. The policy denies only the
  # call whose pattern matches, so one wave item must be refused while its
  # sibling and the following serial call still run.
  block waveCase:
    let tag = "hookveto-wave"
    let started = startNats()
    defer: stopServer(started.prc)
    let sandbox = newCoreSandbox(tag, ["store", "bash", "grep", "llm", "hooks"])
    defer: removeDir(sandbox.root)
    # Replace the real llm with the deterministic scripted mock (the same
    # prebuilt fixture t_compaction uses).
    let mockBin = getEnv("NIF_REPO_ROOT", getAppDir().parentDir()) /
                  "var" / "bin" / "fixture-mock-llm"
    if not fileExists(mockBin):
      fail("missing " & mockBin & " — run `make build` first")
    copyFileWithPermissions(mockBin, sandbox.sandboxBin("llm"))
    var nc = waitConnect(started.url)
    defer: nc.close()
    let policyPath = policyFile(sandbox.root,
      $(%*{"hooks": [
        %*{"id": "no-needle", "event": "preToolUse",
           "match": {"tool": "grep", "args": {"pattern": "*needle*"}},
           "action": "deny", "reason": "needle searches are forbidden"}]}))
    let script = %*[%*{"calls": [
      %*{"name": "grep", "arguments": %*{"pattern": "needle", "path": "."}},
      %*{"name": "grep", "arguments": %*{"pattern": "haystack", "path": "."}},
      %*{"name": "bash", "arguments": %*{"command": "echo wave-serial-ok"}}]}]
    let coreProc = startComponent(sandbox.sandboxBin("niffler"), started.url,
      root = sandbox.root,
      extra = @[("NIF_AUTO_APPROVE", "1"),
                ("NIF_HOOKS_POLICY", policyPath),
                ("NIF_MOCK_ROUNDS", "1"),
                ("NIF_MOCK_TOOLJSON", $script),
                ("NIF_MOCK_TOOLCMD", "true")],
      logFile = sandbox.root / "core.log")
    defer: stopProcess(coreProc)
    var up = false
    for i in 0 ..< 150:
      let c = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
      if c{"components"}{"store"} != nil and c{"components"}{"grep"} != nil:
        up = true
        break
      sleep(200)
    check("the wave harness came up", up)
    let conv = "hook-wave"
    let turn = call(nc, "core", "session",
                    %*{"sessionId": conv, "content": "go"}, 180_000)
    check("the wave turn completed",
          turn != nil and turn.kind == JObject and
          turn{"turnError"}.getStr("").len == 0,
          (if turn == nil: "nil reply" else: describeForTest(turn)))
    var transcript = ""
    for i in 1 .. 12:
      let m = call(nc, "store", "get",
        %*{"kind": "message", "id": conv & ":" & align($i, 6, '0')}, 10_000)
      if m{"error"} != nil: break
      transcript.add m{"value"}{"content"}.getStr("") & "\n"
    check("the denied wave item never ran",
          transcript.contains("E_HOOK_DENIED") and
          transcript.contains("needle searches are forbidden"), transcript)
    # The sibling's RESULT is what proves it ran (grep reports "(exit 1)" for
    # no matches); the pattern itself lives in the assistant's tool_calls, not
    # in a message's text content.
    check("the sibling wave item still ran",
          transcript.contains("(exit 1)"), transcript)
    check("the serial call after the wave still ran",
          transcript.contains("wave-serial-ok"), transcript)

  # --- 7c-2. a malformed policy fails closed, and says why -----------------
  block malformed:
    let tag = "hookveto-badpolicy"
    let started = startNats()
    defer: stopServer(started.prc)
    let sandbox = newCoreSandbox(tag, ["store", "bash", "hooks"])
    defer: removeDir(sandbox.root)
    var nc = waitConnect(started.url)
    defer: nc.close()
    let policyPath = policyFile(sandbox.root, "{ this is not json")
    let coreProc = startComponent(sandbox.sandboxBin("niffler"), started.url,
      root = sandbox.root,
      extra = @[("NIF_AUTO_APPROVE", "1"),
                ("NIF_HOOKS_POLICY", policyPath)],
      logFile = sandbox.root / "core.log")
    defer: stopProcess(coreProc)
    var up = false
    for i in 0 ..< 150:
      let c = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
      if c{"components"}{"store"} != nil and
          c{"components"}{"hooks"} != nil:
        up = true
        break
      sleep(200)
    check("the malformed-policy harness came up", up)
    let direct = call(nc, "hooks", "hooks_preflight",
      %*{"tool": "bash", "component": "bash", "effect": "write",
         "args": %*{"command": "echo hi"}}, 10_000)
    check("the component reports its policy error",
          direct{"policyError"}.getStr("").contains("policy invalid") or
          direct{"policyError"}.getStr("").contains("not found"),
          describeForTest(direct))
    let r = invoke(nc, "hook-badpolicy", bash, %*{"command": "echo hi"})
    check("an unreadable policy fails closed, not open",
          deniedText(r).contains("E_HOOK_DENIED") and
          deniedText(r).contains("policy"), deniedText(r))

  # --- 7c-3. an ask with no human reachable is denied, like any approval ---
  withHarness("hookveto-ask-nohuman", askPolicy, "0",
              proc(nc: NatsConnection, root: string) =
    let r = invoke(nc, "hook-ask-nohuman", bash,
                   %*{"command": "echo nobody-home"})
    check("an ask with no human reachable is denied",
          deniedText(r).contains("E_HOOK_ASK_DENIED") or
          deniedText(r).contains("no human"), deniedText(r)))

  # --- 7d. the model cannot remove the policy ----------------------------
  # `kill`/`remove`/`spawn`/`conversation_delete` are core tools, so they pass
  # the SAME gate. A policy that forbids removing the component that enforces
  # it therefore cannot be switched off by the agent — the denial happens
  # before the human gate and before the kill. (An operator with a shell can
  # always edit the policy file or kill the process; the gate protects against
  # the agent's choices, not the operator's.)
  block policyProtect:
    let tag = "hookveto-protect"
    let started = startNats()
    defer: stopServer(started.prc)
    let sandbox = newCoreSandbox(tag, ["store", "bash", "hooks"])
    defer: removeDir(sandbox.root)
    var nc = waitConnect(started.url)
    defer: nc.close()
    let policyPath = policyFile(sandbox.root,
      $(%*{"hooks": [
        %*{"id": "protect-hooks", "event": "preToolUse",
           "match": {"tool": "kill"}, "action": "deny",
           "reason": "the policy component may not be killed by a tool"}]}))
    let coreProc = startComponent(sandbox.sandboxBin("niffler"), started.url,
      root = sandbox.root,
      extra = @[("NIF_AUTO_APPROVE", "1"),
                ("NIF_HOOKS_POLICY", policyPath)],
      logFile = sandbox.root / "core.log")
    defer: stopProcess(coreProc)
    var up = false
    for i in 0 ..< 150:
      let c = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
      if c{"components"}{"store"} != nil and
          c{"components"}{"hooks"} != nil:
        up = true
        break
      sleep(200)
    check("the protect harness came up", up)
    let killed = invoke(nc, "hook-protect", "kill", %*{"name": "hooks"})
    check("the agent cannot kill the policy component",
          deniedText(killed).contains("E_HOOK_DENIED") and
          deniedText(killed).contains("protect-hooks"), deniedText(killed))
    let catAfter = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
    check("the policy component is still registered",
          catAfter{"components"}{"hooks"} != nil)
    # And the ordinary path is untouched: an ungated read still works.
    let ok = invoke(nc, "hook-protect-2", bash,
                    %*{"command": "echo policy-still-on"})
    check("other calls are unaffected",
          deniedText(ok).contains("policy-still-on"), deniedText(ok))

  # --- 8. prompt-cache discipline: a denial does not move the prefix ------
  withHarness("hookveto-prefix", denyPolicy, "1", proc(nc: NatsConnection,
                                                       root: string) =
    let conv = "hook-prefix"
    proc prefix(): JsonNode =
      let h = call(nc, "store", "get",
        %*{"kind": "conversation", "id": conv}, 10_000)
      let t = call(nc, "store", "get",
        %*{"kind": "session", "id": conv & ":tools"}, 10_000)
      %*{"systemPrompt": (if h{"ok"}.getBool(false): h{"value"}{"systemPrompt"}
                          else: nil),
         "direct": (if t{"ok"}.getBool(false): t{"value"}{"direct"} else: nil)}
    # Create the conversation first: the prefix snapshot has to be of a
    # conversation that already EXISTS (the deny path must not be what created
    # it), otherwise "unchanged" compares absence with presence.
    discard invoke(nc, conv, bash, %*{"command": "echo warmup"})
    let before = prefix()
    let r = invoke(nc, conv, bash, %*{"command": "rm -rf /tmp/x"})
    check("the prefix test's call was denied",
          deniedText(r).contains("E_HOOK_DENIED"), deniedText(r))
    let after = prefix()
    check("the frozen prefix is unchanged by a denial", before == after,
          "prefix moved")
    let ctx = openSub(nc, "ev.session." & conv & ".context")
    defer: natsSubscription_Destroy(ctx)
    discard invoke(nc, conv, bash, %*{"command": "rm -rf /tmp/y"})
    sleep(300)
    var resetSeen = false
    for p in drain(ctx):
      if ($p).contains("reset:"): resetSeen = true
    check("a denial never emits a reset:* rebuild reason", not resetSeen))

  report("HOOKS VETO")

main()