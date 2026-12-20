## The Nim SDK pump's concurrency contract.
##
## One process serves a component's svc.<name>.call queue group with a single
## thread, so a handler that blocks holds every other session's call to that
## component. The fix is two seams, and both are pinned here against a real
## component (tests/fixtures/sdk_pump.nim):
##
##   * a handler that waits with tick() SERVES queued calls re-entrantly —
##     the shape bash/agent/fetch/processes/fabric/compaction rely on;
##   * a handler inside withExclusive() does NOT — the shape `locks` uses for
##     check-then-act state, where a nested handler would read a table that
##     does not yet hold the claim the outer handler just decided.
##
## Measured with wall time, because "it answered eventually" is exactly the
## failure: before the fix a second call waited out the first's whole runtime.

import std/[json, os, osproc, strutils, times]
import natsnim
import envelope
import helpers

proc main() =
  let root = getEnv("NIF_ROOT", getAppDir().parentDir())
  let bin = root / "var" / "bin" / "fixture-sdk-pump"
  if not fileExists(bin):
    fail(bin & " missing — run `make build` first")
    quit(1)
  let tmp = tempRoot("sdkpump")
  defer: removeDir(tmp)
  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()
  let pumpProc = startComponent(bin, url, root = tmp)
  defer:
    if pumpProc.running():
      pumpProc.terminate()
      sleep(200)
    pumpProc.close()
  check("the pump fixture registers", waitRegistered(nc, "sdkpump"))

  # --- 1. a blocking handler that pumps serves a queued call ---------------
  block:
    let data = callEnvelope("slowpump", %*{"ms": 3000}).encode()
    let inbox = "_INBOX.test.sdkpump.a"
    var sub: ptr natsSubscription
    doAssert checkStatus(natsConnection_SubscribeSync(addr sub, nc.conn,
                                                      inbox.cstring))
    doAssert checkStatus(natsConnection_PublishRequest(nc.conn,
      "svc.sdkpump.call".cstring, inbox.cstring, data.cstring, data.len.cint))
    sleep(200)  # let the slow handler enter its wait loop
    let t0 = epochTime()
    let r = call(nc, "sdkpump", "echo_marker", %*{"tag": "b"})
    let latency = epochTime() - t0
    check("a queued call is served while a pumping handler blocks",
          r{"tag"}.getStr("") == "b" and latency < 1.5,
          "latency " & formatFloat(latency, ffDecimal, 2) & "s: " & $r)
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, sub, 15000)
    check("the pumping handler still answers its own caller",
          st == NATS_OK and ($natsMsg_GetData(msg)).contains("\"pump\""),
          $st)
    if st == NATS_OK: natsMsg_Destroy(msg)
    natsSubscription_Destroy(sub)

  # --- 2. withExclusive does NOT serve a queued call until it returns ------
  # The nested-call hazard: a handler that decides from shared state and then
  # persists it (a store write pumps) must keep the queue out in between.
  block:
    let data = callEnvelope("slowexclusive", %*{"ms": 1500}).encode()
    let inbox = "_INBOX.test.sdkpump.b"
    var sub: ptr natsSubscription
    doAssert checkStatus(natsConnection_SubscribeSync(addr sub, nc.conn,
                                                      inbox.cstring))
    doAssert checkStatus(natsConnection_PublishRequest(nc.conn,
      "svc.sdkpump.call".cstring, inbox.cstring, data.cstring, data.len.cint))
    sleep(200)  # let the exclusive handler enter its wait loop
    let t0 = epochTime()
    let r = call(nc, "sdkpump", "echo_marker", %*{"tag": "c"})
    let latency = epochTime() - t0
    check("an exclusive handler does not serve a queued call mid-section",
          r{"tag"}.getStr("") == "c" and latency >= 0.8,
          "latency " & formatFloat(latency, ffDecimal, 2) & "s: " & $r)
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, sub, 15000)
    check("the exclusive handler answers its own caller afterwards",
          st == NATS_OK and ($natsMsg_GetData(msg)).contains("\"exclusive\""),
          $st)
    if st == NATS_OK: natsMsg_Destroy(msg)
    natsSubscription_Destroy(sub)

  # --- 3. a subscription EVENT is served while a handler pumps --------------
  # comp.on handlers (skEvent) used to be main-loop only, so ev.workspace.opened
  # (lsp warmup, memory birth recall, repomap auto-map) waited out any long
  # handler in another conversation. tick() now serves them, like taps.
  var seenSub: ptr natsSubscription
  doAssert checkStatus(natsConnection_SubscribeSync(addr seenSub, nc.conn,
                                                    "ev.sdkpump.seen".cstring))
  defer: natsSubscription_Destroy(seenSub)
  proc seenTag(tag: string; waitMs: int): bool =
    ## Wait for ev.sdkpump.seen carrying `tag` (the event handler's echo).
    let deadline = epochTime() + waitMs.float / 1000.0
    while epochTime() < deadline:
      var m: ptr natsMsg
      let st = natsSubscription_NextMsg(addr m, seenSub, 50)
      if st == NATS_OK:
        let d = $natsMsg_GetData(m)
        natsMsg_Destroy(m)
        if d.contains("\"" & tag & "\""): return true
      elif st != NATS_TIMEOUT:
        return false
    false
  block:
    let data = callEnvelope("slowpump", %*{"ms": 2500}).encode()
    let inbox = "_INBOX.test.sdkpump.ev"
    var sub: ptr natsSubscription
    doAssert checkStatus(natsConnection_SubscribeSync(addr sub, nc.conn,
                                                      inbox.cstring))
    doAssert checkStatus(natsConnection_PublishRequest(nc.conn,
      "svc.sdkpump.call".cstring, inbox.cstring, data.cstring, data.len.cint))
    sleep(300)  # let the slow handler enter its wait loop
    let env = Envelope(v: 1, id: newId(), kind: ekEvent,
                       payload: %*{"tag": "ev-1"})
    nc.publish("ev.sdkpump.ping", env.encode())
    check("a subscription event is served while a handler pumps",
          seenTag("ev-1", 2000),
          "ev.sdkpump.ping was not handled during a 2.5s handler")
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, sub, 15000)
    check("the pumping handler still replies after the event",
          st == NATS_OK and ($natsMsg_GetData(msg)).contains("\"pump\""),
          $st)
    if st == NATS_OK: natsMsg_Destroy(msg)
    natsSubscription_Destroy(sub)

  # --- 3b. ...but NOT inside a withExclusive section ------------------------
  block:
    let data = callEnvelope("slowexclusive", %*{"ms": 2000}).encode()
    let inbox = "_INBOX.test.sdkpump.ex"
    var sub: ptr natsSubscription
    doAssert checkStatus(natsConnection_SubscribeSync(addr sub, nc.conn,
                                                      inbox.cstring))
    doAssert checkStatus(natsConnection_PublishRequest(nc.conn,
      "svc.sdkpump.call".cstring, inbox.cstring, data.cstring, data.len.cint))
    sleep(300)  # inside the exclusive section now
    let env = Envelope(v: 1, id: newId(), kind: ekEvent,
                       payload: %*{"tag": "ev-2"})
    nc.publish("ev.sdkpump.ping", env.encode())
    check("an exclusive section defers a subscription event too",
          not seenTag("ev-2", 700),
          "ev.sdkpump.ping was handled inside withExclusive")
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, sub, 15000)
    check("the exclusive handler answers, then the event is served",
          st == NATS_OK and
          ($natsMsg_GetData(msg)).contains("\"exclusive\""), $st)
    if st == NATS_OK: natsMsg_Destroy(msg)
    natsSubscription_Destroy(sub)
    check("the deferred event is served once the section ends",
          seenTag("ev-2", 6000),
          "ev.sdkpump.ping never handled after the section")

  # --- 4. the queue drains normally after an exclusive section -------------
  let after = call(nc, "sdkpump", "echo_marker", %*{"tag": "d"})
  check("the component answers normally after an exclusive section",
        after{"tag"}.getStr("") == "d", $after)

  drain(nc)
  sleep(600)
  check("the fixture drains and exits", not pumpProc.running())
  report("SDK PUMP TEST")

main()
