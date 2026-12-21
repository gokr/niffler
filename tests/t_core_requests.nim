## Core must answer invalid request envelopes in both idle and busy pumps.

import std/[json, monotimes, os, strutils, tables, times]
import natsnim
import envelope
import ../core/[catalog, conversation, dispatch]
import helpers

proc main() =
  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()
  let cat = newCatalog(nc)
  var sub, replies: ptr natsSubscription
  doAssert natsConnection_SubscribeSync(addr sub, nc.conn, "svc.core.call") == NATS_OK
  doAssert natsConnection_SubscribeSync(addr replies, nc.conn, "test.replies") == NATS_OK
  defer: natsSubscription_Destroy(sub)
  defer: natsSubscription_Destroy(replies)
  var ct = CoreTools(nc: nc, cat: cat, coreSub: sub,
    pending: PendingCalls())
  for busy in [false, true]:
    for data in ["not json", "null", "[]",
                 """{"id":"keep-id","kind":"event","payload":{}}"""]:
      doAssert natsConnection_PublishRequest(nc.conn, "svc.core.call",
        "test.replies", data.cstring, data.len.cint) == NATS_OK
      doAssert natsConnection_FlushTimeout(nc.conn, 1000) == NATS_OK
      sleep(20)
      if busy: ct.pumpCoreWhileBusy()
      else: ct.pumpCoreCalls(sub)
      var msg: ptr natsMsg
      let st = natsSubscription_NextMsg(addr msg, replies, 500)
      check("invalid request answered (busy=" & $busy & "): " & data,
        st == NATS_OK)
      if st == NATS_OK:
        let response = decode($natsMsg_GetData(msg))
        natsMsg_Destroy(msg)
        check("bad-envelope reply", response.kind == ekError and
          response.error{"code"}.getStr("") == "bad-envelope")
        if data.contains("keep-id"):
          check("decodable id preserved", response.id == "keep-id")
  # An expired forward with no reply is retired even without a process exit.
  var lostReply: ptr natsSubscription
  doAssert natsConnection_SubscribeSync(addr lostReply, nc.conn,
    "test.lost-reply") == NATS_OK
  let forward = callEnvelope("session", %*{"sessionId": "lost-reply"})
  ct.pending.forwards.add(SessionForward(env: forward, reply: "test.replies",
    sub: lostReply, runnerPid: getCurrentProcessId(),
    deadline: getMonoTime() - initDuration(milliseconds = 1)))
  ct.pumpSessionForwards()
  check("an expired forward releases its inbox", ct.pending.forwards.len == 0)
  var expired: ptr natsMsg
  let expiredStatus = natsSubscription_NextMsg(addr expired, replies, 500)
  check("an expired forward answers its caller", expiredStatus == NATS_OK)
  if expiredStatus == NATS_OK:
    let response = decode($natsMsg_GetData(expired))
    natsMsg_Destroy(expired)
    check("expiry reports an unknown outcome on the original request",
      response.id == forward.id and response.kind == ekError and
      response.error{"code"}.getStr("") == "session-forward-timeout")

  # A forward to a runner that has just unsubscribed gets NATS 503 (no
  # responders) on its inbox: the registration is stale. That is NOT an
  # unknown outcome — nothing ran the call — so core drops the stale entry and
  # re-routes the call once (CI run 50695823978 failed t_agentfork with
  # "session runner inbox: no responders available for request" after an
  # idle-retired runner).
  block reroute503:
    # A runner subject with no subscriber, registered in the catalog with a
    # live pid (our own), exactly the state a retiring runner leaves behind
    # for the instant before its reg.depart is processed.
    let deadRunner = "session-503-retire"
    cat.applyReg(%*{"name": deadRunner, "version": "0.1.0",
                    "pid": getCurrentProcessId(), "tools": newJArray()})
    check("stale runner registration is live by pid",
          cat.components.hasKey(deadRunner))
    var rerouteEnv: Envelope
    var rerouteReply = ""
    var reroutes = 0
    ct.routeSession = proc(env: Envelope, reply: string) =
      inc reroutes
      rerouteEnv = env
      rerouteReply = reply
    # Fake an already-in-flight forward whose inbox saw a 503: publish a
    # request to a subject nobody subscribes to, on an inbox we own.
    var inboxSub: ptr natsSubscription
    doAssert natsConnection_SubscribeSync(addr inboxSub, nc.conn,
                                          "test.no-responders-inbox") == NATS_OK
    doAssert natsConnection_PublishRequest(nc.conn,
      ("svc." & deadRunner & ".call").cstring,
      "test.no-responders-inbox".cstring, "{}".cstring, 2.cint) == NATS_OK
    doAssert natsConnection_FlushTimeout(nc.conn, 1000) == NATS_OK
    let deadEnv = callEnvelope("session", %*{"sessionId": "503-retire"})
    ct.pending.forwards.add(SessionForward(env: deadEnv, reply: "test.replies",
      sub: inboxSub, runnerPid: getCurrentProcessId(),
      deadline: getMonoTime() + initDuration(minutes = 1)))
    sleep(100)
    ct.pumpSessionForwards()
    check("a 503 forward is dropped and re-routed once",
          ct.pending.forwards.len == 0 and reroutes == 1 and
          rerouteEnv.id == deadEnv.id and rerouteReply == "test.replies",
          "forwards=" & $ct.pending.forwards.len & " reroutes=" & $reroutes)
    check("the stale runner registration was dropped",
          not cat.components.hasKey(deadRunner))
    # Nothing was answered as a dead-runner error: the caller is waiting on
    # the re-routed attempt instead.
    var stray: ptr natsMsg
    check("no dead-runner error was published for the rerouted call",
          natsSubscription_NextMsg(addr stray, replies, 300) != NATS_OK)
    ct.routeSession = nil
  report("CORE REQUESTS")

main()
