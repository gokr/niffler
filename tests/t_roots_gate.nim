## t_roots_gate — a ROOT GRANT asked for by the model needs a human.
##
## `session {roots: {add: [...]}}` widens the conversation's write fence, so it
## is a policy change and not an ordinary control. The human's own client (the
## TUI's /roots add, the cli driver — a `client: true` registration) makes it
## directly. Anyone else — the model, through a shell or a tool, whose bus call
## carries no interactive client as its caller — must have it APPROVED on the
## same approval transport a tool gate uses.
##
## The regression this exists for: conv-96096b9894da ran
## `cli call session '{"roots": {"add": ["/home/gokr/git/nifflerprod"]}}'` from
## bash and core applied the grant with no prompt at all, so the model widened
## its own fence. (`cli call` sends an envelope with NO caller, which is exactly
## the "not a human client" case this test drives.)
##
## Contract:
## - a root change from a caller that is not a registered interactive client
##   provokes an approval request carrying the paths under `roots.add`;
## - a human APPROVAL applies and persists the grant, and the reply says so;
## - a DENIAL or an unanswered request leaves the granted set untouched and
##   answers `approval-denied` (fail closed, never a silent grant);
## - a root change from a registered interactive client applies with NO prompt
##   (the human's own /roots add must not be gated);
## - an INVALID request (relative, missing, "/", the primary) is still refused
##   as before, and is refused BEFORE any human is asked — the gate never puts
##   a malformed request in front of a human.

import std/[json, os, osproc, strutils, times]
import natsnim
import envelope
import helpers

type
  Probe = object
    sandbox: TestSandbox
    server: Process
    nc: NatsConnection
    core: Process

proc boot(tag: string): Probe =
  result.sandbox = newCoreSandbox(tag, ["store", "bash", "locks"])
  let (server, url) = startNats()
  result.server = server
  result.nc = waitConnect(url)
  # NIF_AUTO_APPROVE=0: the gate must be live whatever the ambient env says
  # (a developer running this inside a harness would otherwise auto-approve
  # everything and the test would prove nothing).
  result.core = startComponent(result.sandbox.sandboxBin("niffler"), url,
                               root = result.sandbox.root,
                               extra = [("NIF_AUTO_APPROVE", "0"),
                                        ("NIF_APPROVALS_DEFAULT", "")])
  var ready = false
  for i in 0 ..< 150:
    let probe = call(result.nc, "core", "status", %*{}, 2000)
    if probe{"error"} == nil or not ($probe).contains("nats 23"):
      ready = true
      break
    sleep(200)
  doAssert ready, tag & ": core never answered"

proc stop(p: var Probe) =
  if p.core.running(): p.core.terminate()
  discard p.core.waitForExit(3000)
  p.core.close()
  p.nc.close()
  stopServer(p.server)

proc openSub(nc: NatsConnection, subject: string): ptr natsSubscription =
  let st = natsConnection_SubscribeSync(addr result, nc.conn, subject.cstring)
  if not checkStatus(st):
    fail("subscribe " & subject)
  result

proc pollEnv(sub: ptr natsSubscription,
             timeoutMs: int64): tuple[found: bool, env: Envelope] =
  var msg: ptr natsMsg
  if natsSubscription_NextMsg(addr msg, sub, timeoutMs) != NATS_OK:
    return (false, Envelope())
  let data = $natsMsg_GetData(msg)
  natsMsg_Destroy(msg)
  try:
    return (true, decode(data))
  except CatchableError:
    return (false, Envelope())

proc answer(nc: NatsConnection, payload: JsonNode, verdict: bool) =
  let id = payload{"id"}.getStr("")
  nc.publish("ev.approval.reply",
    Envelope(v: 1, id: newId(), kind: ekEvent,
             payload: %*{"id": id, "ack": true}).encode())
  nc.publish("ev.approval.reply",
    Envelope(v: 1, id: newId(), kind: ekEvent,
             payload: %*{"id": id, "ok": verdict}).encode())

proc sessionCallWithCaller(p: Probe, sessionId: string, args: JsonNode,
                           caller: string, verdict: string,
                           seen: var seq[JsonNode],
                           timeoutMs = 25000): JsonNode =
  ## Drive one `session` call through the real core subject while staying on
  ## the approval transport. `verdict` is "approve" | "deny" | "silent".
  var full = args.copy()
  full["sessionId"] = %sessionId
  let inbox = "_INBOX.rootsgate." & newId()
  let replies = openSub(p.nc, inbox)
  let broadcast = openSub(p.nc, "ev.approval.request")
  defer:
    natsSubscription_Destroy(replies)
    natsSubscription_Destroy(broadcast)
  let data = callEnvelope("session", full, caller).encode()
  discard natsConnection_PublishRequest(p.nc.conn, "svc.core.call".cstring,
                                        inbox.cstring, data.cstring,
                                        data.len.cint)
  var reply: JsonNode = nil
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while reply == nil and epochTime() < deadline:
    var polledQ = pollEnv(broadcast, 0)
    while polledQ.found:
      seen.add(polledQ.env.payload)
      if verdict != "silent":
        answer(p.nc, polledQ.env.payload, verdict == "approve")
      polledQ = pollEnv(broadcast, 0)
    let polled = pollEnv(replies, 50)
    if polled.found:
      reply = if polled.env.kind == ekError:
                %*{"error": polled.env.error{"message"}.getStr(""),
                   "code": polled.env.error{"code"}.getStr("")}
              else: polled.env.args
  if reply == nil: result = %*{"error": "timeout driving the session call"}
  else: result = reply

proc rootsOf(p: Probe, sessionId: string): seq[string] =
  ## The granted roots, read back from the durable `grantedroot` document —
  ## an encoded sandbox policy, so the set lives under `writeRoots`.
  let doc = call(p.nc, "store", "get",
                 %*{"kind": "grantedroot", "id": sessionId & ":roots"}, 10_000)
  result = @[]
  let v = doc{"value"}{"writeRoots"}
  if v != nil and v.kind == JArray:
    for r in v: result.add r.getStr("")

proc main() =
  let root = tempRoot("rootsgate")
  defer: removeDir(root)
  let ws = root / "ws"
  let sibling = root / "sibling"
  let other = root / "other"
  createDir(ws)
  createDir(sibling)
  createDir(other)

  var p = boot("roots-gate")
  defer: stop(p)
  let sid = "conv-roots-gate"

  # askHuman refuses to publish when NO interactive client is attached
  # (clientCount() == 0 is the fail-closed rule), so a human has to be
  # reachable before any prompt can exist at all.
  registerFakeClient(p.nc, "tui-test-client")
  sleep(300)

  # Pin the workspace so "the primary workspace" names a real directory.
  var noSeen: seq[JsonNode] = @[]
  let pinned = sessionCallWithCaller(p, sid, %*{"cwd": ws}, "", "approve",
                                     noSeen, 30000)
  check("conversation answers and pins its workspace",
        pinned{"error"} == nil and pinned{"cwd"}.getStr("") == ws, $pinned)

  # --- 1. a caller that is NOT an interactive client must be approved -------
  var seen: seq[JsonNode] = @[]
  let asked = sessionCallWithCaller(p, sid, %*{"roots": {"add": [sibling]}},
                                    "", "approve", seen)
  check("a model-style root grant is accepted once a human approves",
        asked{"error"} == nil, $asked)
  check("the approval request carried the requested path",
        seen.len > 0 and seen[0]{"tool"}.getStr("") == "roots" and
        ($seen[0]{"roots"}{"add"}).contains(sibling), $(seen.len > 0))
  check("the grant is persisted",
        sibling in rootsOf(p, sid), $rootsOf(p, sid))

  # --- 2. a DENIAL leaves the set untouched, fail closed -------------------
  var seen2: seq[JsonNode] = @[]
  let refused = sessionCallWithCaller(p, sid, %*{"roots": {"add": [other]}},
                                      "", "deny", seen2)
  check("a denied root grant is refused with approval-denied",
        refused{"error"} != nil and
        refused{"code"}.getStr("") == "approval-denied", $refused)
  check("a denied grant changes nothing",
        other notin rootsOf(p, sid) and sibling in rootsOf(p, sid),
        $rootsOf(p, sid))

  # --- 3. SILENCE is a denial too (nobody answered the popup) --------------
  # The client gives up waiting; the runner is still holding the gate, and the
  # nested-ask guard would deny everything after it, so answer late to free it.
  var seen3: seq[JsonNode] = @[]
  let silent = sessionCallWithCaller(p, sid, %*{"roots": {"add": [other]}},
                                     "", "silent", seen3, 8000)
  check("an unanswered root grant is denied (never silently applied)",
        silent{"error"} != nil and other notin rootsOf(p, sid), $silent)
  for q in seen3: answer(p.nc, q, false)      # free the gate again
  sleep(200)

  # --- 4. the HUMAN's own client applies with no prompt --------------------
  var seen4: seq[JsonNode] = @[]
  let direct = sessionCallWithCaller(p, sid, %*{"roots": {"add": [other]}},
                                     "tui-test-client", "silent", seen4)
  check("a registered interactive client grants directly, with no prompt",
        direct{"error"} == nil and other in rootsOf(p, sid), $direct)
  check("and no approval request was raised for it", seen4.len == 0,
        $seen4.len)

  # --- 5. validation still runs FIRST: a malformed request never asks ------
  var seen5: seq[JsonNode] = @[]
  let bad = sessionCallWithCaller(p, sid, %*{"roots": {"add": ["relative"]}},
                                  "", "approve", seen5)
  check("an invalid root is refused before any human is asked",
        bad{"error"} != nil and seen5.len == 0, $bad)

  # --- 6. removing a root is the same policy change -------------------------
  var seen6: seq[JsonNode] = @[]
  let removed = sessionCallWithCaller(p, sid, %*{"roots": {"remove": [sibling]}},
                                      "", "approve", seen6)
  check("a removal is gated the same way and honoured on approval",
        removed{"error"} == nil and sibling notin rootsOf(p, sid), $removed)

  # --- 7. `approvals: auto` does NOT open this gate ------------------------
  # The live case (conv-96096b9894da) was an `approvals: auto` conversation,
  # so the blanket gate-off must not be what re-admits the model's own fence
  # widening: that flag is about TOOL calls, and a root grant is a policy
  # change. A caller that is not an interactive client is still asked.
  let auto = sessionCallWithCaller(p, sid, %*{"approvals": "auto"},
                                   "tui-test-client", "silent", seen6)
  check("the conversation can be put in approvals: auto",
        auto{"error"} == nil, $auto)
  var seen7: seq[JsonNode] = @[]
  let underAuto = sessionCallWithCaller(p, sid, %*{"roots": {"add": [other]}},
                                        "", "deny", seen7)
  check("automode still asks for a model-style root grant",
        seen7.len > 0 and underAuto{"code"}.getStr("") == "approval-denied",
        $underAuto)

  report("ROOTS GATE")

main()
