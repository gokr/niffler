## Session runner — one conversation, one process.
##
## Spawned by the system harness (core/niffler.nim: ensureRunner) with the
## session id as argv. Serves svc.session.<sessionId>.call: runs turn per
## request via conversation.nim (resume from the store on first use),
## emitting ev.session.<id>.* events. Core tools (including discover) go
## back over the bus to svc.core.call — one implementation, in the system.
##
## The process is the unit of isolation: kill the runner, every other
## session keeps going. On SIGTERM/ev.sys.drain it departs and exits.
## Runners are ephemeral — history lives in the store; a fresh runner
## resumes the conversation on the next session call.

import std/[json, os, strutils, tables, times]
when defined(posix):
  import std/posix
import natsnim
import ../sdk/dotenv
import ../sdk/envelope
import ../sdk/subjects
import approval
import catalog
import conversation
import dispatch
import supervisor

var gStop = false

proc onSig(sig: cint) {.noconv.} =
  gStop = true

proc main() =
  if paramCount() < 1:
    stderr.writeLine("session: needs a session id as argument")
    quit(1)
  let sessionId = paramStr(1)
  let root = getEnv("NIF_ROOT", getAppDir().parentDir().parentDir())
  loadDotEnv(root / ".env")

  if not checkStatus(nats_Open(-1)):
    quit(1)
  var nc = connect(getEnv("NIF_NATS_URL", "nats://127.0.0.1:4222"))

  var cat = newCatalog(nc)
  var approval = newApproval(nc, cat, tty = false)
  var ct = CoreTools(nc: nc, cat: cat, sup: nil, root: root,
                     approval: approval, coreSub: nil, runner: true,
                     pending: PendingCalls(),
                     tokenStream: new(TokenStream),
                     steerStream: new(SteerStream),
                     adviseStream: new(AdviseStream),
                     mapStream: new(MapStream),
                     diagStream: new(DiagStream),
                     memoryStream: new(MemoryStream),
                     priceBook: new(PriceBook),
                     activeTurn: new(ActiveTurn),
                     lockState: new(LockState),
                     sessionAllowlist: new(seq[string]))
  # Persisted per-conversation auto-approve (see niffler.nim): the gate
  # consults the store so a decision made in any client is honored here too.
  approval.checkAuto = proc(session, tool: string): bool =
    try:
      return ct.storeGetItem("approval", session & ":" & tool).value != nil
    except CatchableError:
      return false

  # Seed the catalog with everything registered before we connected
  # (reg.publish is fire-once; late joiners ask the system for a snapshot),
  # then follow reg.> live from there.
  try:
    let snap = dispatchToolCall(ct, "catalog", %*{"op": "snapshot"}, 15_000)
    for comp in snap{"components"}:
      # Name the component in any failure. A seed that dies on one malformed
      # registration used to abort with a bare message, leaving the runner
      # tool-blind with nothing saying WHICH component did it — and a runner
      # that cannot see the catalog answers every invoke with "not available",
      # which reads like a missing tool rather than a broken registration.
      let label = comp{"name"}.getStr("?")
      try:
        cat.applyReg(comp)
      except CatchableError as e:
        echo "session: WARNING cannot seed " & label & ": " & e.msg &
             " — continuing; other components still register"
  except CatchableError as e:
    echo "session: WARNING cannot seed catalog: " & e.msg

  let name = subjects.runnerName(sessionId)
  let subject = sessionSubject(sessionId)
  var sub: ptr natsSubscription
  let st = natsConnection_QueueSubscribeSync(addr sub, nc.conn, subject.cstring,
                                             "session".cstring)
  if not checkStatus(st):
    stderr.writeLine("session: subscribe " & subject & ": " & getErrorString(st))
    quit(1)

  # Steering channel: sync subscribe to svc.session.<id>.steer. pumpSteer drains
  # it from dispatch's idle slot while a turn is running, so a client can inject
  # a message into the live turn (Pi-style steering) without a new session call.
  let steerSubjectStr = steerSubject(sessionId)
  var steerSub: ptr natsSubscription
  let sst = natsConnection_SubscribeSync(addr steerSub, nc.conn, steerSubjectStr.cstring)
  if not checkStatus(sst):
    stderr.writeLine("session: subscribe " & steerSubjectStr & ": " & getErrorString(sst))
    quit(1)
  ct.steerStream.sub = steerSub
  # Repo-map channel: the repomap component publishes a finished workspace
  # map here after ev.workspace.opened; pumpMap drains (idle slot + dispatch
  # idle slots), drainMap appends it once per conversation
  # (docs/research/REPOMAP.md).
  let mapSubjectStr = mapSubject(sessionId)
  var mapSub: ptr natsSubscription
  let mst = natsConnection_SubscribeSync(addr mapSub, nc.conn,
                                         mapSubjectStr.cstring)
  if not checkStatus(mst):
    stderr.writeLine("session: subscribe " & mapSubjectStr & ": " &
                     getErrorString(mst))
    quit(1)
  ct.mapStream.sub = mapSub
  # Async LSP-diagnostics channel: the edit tool asks the lsp component for
  # diagnostics without waiting; the component publishes each edited file's
  # rendered result here when its server answers (a cold rust-analyzer/jdtls
  # needs minutes), pumpDiag drains it and drainDiagnostics appends it as
  # append-only history.
  let diagSubjectStr = diagSubject(sessionId)
  var diagSub: ptr natsSubscription
  let dst = natsConnection_SubscribeSync(addr diagSub, nc.conn,
                                         diagSubjectStr.cstring)
  if not checkStatus(dst):
    stderr.writeLine("session: subscribe " & diagSubjectStr & ": " &
                     getErrorString(dst))
    quit(1)
  ct.diagStream.sub = diagSub
  # Durable-memory recall channel: the memory component publishes the rendered
  # block of facts this conversation should see unasked, once at the first turn
  # and again after a compaction. pumpMemory drains it and drainMemory appends
  # it as append-only history — never the frozen prefix (docs/research/MEMORY.md
  # §4). Its own lane, because the repo-map lane keeps only one message per
  # conversation and would starve this one.
  let memorySubjectStr = memorySubject(sessionId)
  var memorySub: ptr natsSubscription
  let mstMem = natsConnection_SubscribeSync(addr memorySub, nc.conn,
                                            memorySubjectStr.cstring)
  if not checkStatus(mstMem):
    stderr.writeLine("session: subscribe " & memorySubjectStr & ": " &
                     getErrorString(mstMem))
    quit(1)
  ct.memoryStream.sub = memorySub
  # Advisory channel: sync subscribe to svc.session.<id>.advise (docs/research/EXPERT.md).
  # pumpAdvise answers each turn-bound advisory request — accepted only while
  # that turn is live — from dispatch's idle slot during a turn and from the
  # main loop while idle, so late advice is rejected, never queued.
  let adviseSubjectStr = adviseSubject(sessionId)
  var adviseSub: ptr natsSubscription
  let ast = natsConnection_SubscribeSync(addr adviseSub, nc.conn,
                                         adviseSubjectStr.cstring)
  if not checkStatus(ast):
    stderr.writeLine("session: subscribe " & adviseSubjectStr & ": " &
                     getErrorString(ast))
    quit(1)
  ct.adviseStream.sub = adviseSub
  # The runner's own call surface, kept on CoreTools so dispatch's idle slots can
  # refuse a mid-turn call with "busy" instead of leaving it unanswered until the
  # turn ends (pumpBusyCall; a client's deadline would expire first).
  ct.callSub = sub
  # Nested-call proxy: sync subscribe to svc.session.<id>.tool. pumpNested
  # drains it from dispatch's idle slot while a session-context tool (fabric,
  # agent) is running, so a generated program's callTool requests re-enter
  # the normal dispatch gate (approval, schema check, timeout) mid-turn.
  let nestedSubjectStr = toolSubject(sessionId)
  var nestedSub: ptr natsSubscription
  let nst = natsConnection_SubscribeSync(addr nestedSub, nc.conn,
                                         nestedSubjectStr.cstring)
  if not checkStatus(nst):
    stderr.writeLine("session: subscribe " & nestedSubjectStr & ": " &
                     getErrorString(nst))
    quit(1)
  ct.nested = NestedState(sub: nestedSub,
                          leases: initTable[string, NestedLease]())
  # The approval gate must not stall the runner: while a human verdict is
  # pending (askHuman), the wait loop pumps the same idle surfaces a
  # dispatch wait does — session calls keep getting their instant "busy"
  # refusal (otherwise a client's call goes unanswered until the approval
  # times out), steering/advice/nested surfaces stay live, and a __cancel
  # control aborts the wait so the stop the human asked for lands instead
  # of queueing unread. cancelled reads the same flag runTurn checks
  # between rounds.
  approval.onIdle = proc() =
    ct.cat.pump()
    if ct.sup != nil: ct.sup.pump(ct.cat)
    pumpTokenStream(ct)
    pumpSteer(ct)
    pumpBusyCall(ct)
    pumpMap(ct)
    pumpDiag(ct)
    pumpMemory(ct)
    pumpAdvise(ct)
    pumpNested(ct)
  approval.cancelled = proc(): bool =
    # Stop controls belong to a live turn, not a later client tool control.
    ct.activeTurn != nil and ct.activeTurn.session.len > 0 and
      ct.steerStream != nil and ct.steerStream.cancelRequested
  # Readiness signal for the system's ensureRunner: presence in the catalog.
  let reg = %*{"name": name, "version": "0.1.0", "pid": getCurrentProcessId(),
               "tools": newJArray()}
  nc.publish("reg.publish", $reg)
  echo "session: serving " & subject & " (" & sessionId & ")"
  # Create the conversation header now so the session shows in the sidebar
  # the moment the runner is live, not only once the first message is sent.
  ensureConversationHeader(ct, sessionId)

  when defined(posix):
    discard signal(SIGTERM, onSig)
    discard signal(SIGINT, onSig)

  var sessions = initTable[string, Session]()
  # …and, in the same pump, APPLY the controls that are safe to apply to a
  # running conversation (docs/research/CONTROL-MIDTURN.md): switching model,
  # changing thinking effort, granting a root and the other controls that a
  # turn reads only when it starts. Without this a human had to stop the turn
  # to change anything. Nil-returning for anything else keeps the `busy`
  # contract for real turns, `cwd`, `isolation`, `sandbox`, compaction and
  # client invokes.
  #
  # Declared HERE rather than beside the subscription above because it needs
  # the live session table: the workspace a root grant is validated against is
  # the tree this conversation is running in, not a header field that does not
  # exist until the workspace was explicitly chosen.
  ct.liveControls = proc(args: JsonNode, caller: string): JsonNode =
    let target = args{"sessionId"}.getStr("")
    if not sessions.hasKey(target): return nil
    serveLiveControlMidTurn(ct, args, sessions[target].workspace, caller)
  # Idle retirement: a runner with no session call for NIF_RUNNER_IDLE_S
  # exits gracefully (reg.depart; the supervisor's restart-never policy drops
  # it). Conversations resume from the store, and the next session call
  # re-ensures the runner on demand — so idle subagent runners do not
  # accumulate for the harness's lifetime.
  var lastActivity = epochTime()
  let idleLimitSecs = block:
    try: parseFloat(getEnv("NIF_RUNNER_IDLE_S", "600"))
    except CatchableError: 600.0
  # Idle retirement DRAINS before it departs. `natsSubscription_Unsubscribe`
  # discards messages still queued on the subscription (natsnim detach(true)
  # clears the queue), so a call published in the instant the poll below timed
  # out — routed against our still-registered catalog entry — was dropped and
  # the caller was told "session runner exited before replying; turn outcome
  # unknown" (tests/t_agentfork, CI 2026-12-20). The runner now keeps serving
  # for a short grace window once the idle limit has passed, and only then
  # unsubscribes and announces reg.depart; a call that lands during the grace
  # is served normally and resets the idle clock (the runner is alive and a
  # client is talking to it). Departure stays LAST, so core never sees the
  # registration gone while this process still answers — one runner per
  # conversation, always.
  proc serveOne(msg: ptr natsMsg) =
    ## Handle one delivered session call: decode, run the handler, reply on
    ## the envelope's reply subject. Shared by the main loop and the
    ## retirement drain below.
    let data = $natsMsg_GetData(msg)
    let reply = $natsMsg_GetReply(msg)
    natsMsg_Destroy(msg)
    var env: Envelope
    try:
      env = decode(data)
    except CatchableError as e:
      # A malformed envelope still gets an answer: the caller is waiting on
      # this reply subject and a silent drop would leave it to time out (the
      # old code let the decode raise and killed the runner outright). The
      # id is salvaged leniently so the reply correlates, and is "" only when
      # the payload was not JSON at all.
      var salvageId = ""
      try:
        let raw = parseJson(data)
        if raw != nil and raw.kind == JObject: salvageId = raw{"id"}.getStr("")
      except CatchableError: discard
      if reply.len > 0:
        nc.publish(reply, errorEnvelope(salvageId, "bad-envelope",
          "invalid call envelope: " & e.msg).encode())
      return
    if reply.len == 0: return
    if env.kind != ekCall:
      nc.publish(reply, errorEnvelope(env.id, "bad-envelope",
        "expected a call envelope").encode())
      return
    var resp: Envelope
    try:
      case env.tool
      of "session":
        if env.args{"sessionId"}.getStr("") != sessionId:
          raise newException(ValueError,
            "runner serves only session " & sessionId)
        let r = handleSessionCall(ct, env.args, sessions, env.caller)
        if r{"error"} != nil:
          # A structured refusal keeps its own code (admission-conflict,
          # admission-busy, admission-unconfirmed): a driver/requester decides
          # what to do next from the code, and "boom" would flatten every
          # one of them into "the runner broke".
          let code = r{"code"}.getStr("")
          resp = errorEnvelope(env.id,
            (if code.len > 0: code else: "session"),
            r{"error"}.getStr("session error"))
        else:
          resp = resultEnvelope(env.id, r)
      else:
        resp = errorEnvelope(env.id, "no-tool",
          "session runner has no tool '" & env.tool & "'")
    except CatchableError as e:
      resp = errorEnvelope(env.id, "boom", e.msg)
    nc.publish(reply, resp.encode())
    # Stamp the idle clock at turn END, not message receipt: a long turn
    # (many LLM rounds, approval waits) is activity, and a runner that
    # retires right after finishing one surprises the next call.
    lastActivity = epochTime()

  let retireGraceSecs = min(idleLimitSecs, 0.5)
  var retiring = false
  var retireUntil = 0.0
  while not gStop:
    var msg: ptr natsMsg
    let ms = natsSubscription_NextMsg(addr msg, sub,
                                      (if retiring: 50 else: 200))
    if ms == NATS_TIMEOUT:
      # Keep the advisory + repo-map surfaces responsive while idle: a late
      # advise must get its rejection reply now, and an early map must not
      # wait for a turn that may never come.
      pumpAdvise(ct)
      pumpMap(ct)
      pumpDiag(ct)
      pumpMemory(ct)
      drainIdleCleanDiagnostics(ct, sessionId)
      if retiring and epochTime() >= retireUntil:
        # Grace over. Flush first so everything the server had sent for this
        # subscription is in our local queue, then serve it: anything found
        # means a client is talking to us, so stay for a full idle period
        # instead of departing. Only an empty drain goes on to unsub + depart
        # (natsnim's unsubscribe DISCARDS queued messages — that is what lost
        # a just-routed call and reported "session runner exited before
        # replying; turn outcome unknown", tests/t_agentfork, CI 2026-12-20).
        discard natsConnection_FlushTimeout(nc.conn, 1000)
        var served = 0
        while true:
          var m2: ptr natsMsg
          if natsSubscription_NextMsg(addr m2, sub, 1) != NATS_OK: break
          serveOne(m2)
          inc served
        if served > 0:
          retiring = false
          continue
        break
      if not retiring and epochTime() - lastActivity > idleLimitSecs:
        echo "session: retiring after " & $idleLimitSecs.int & "s idle"
        retiring = true
        retireUntil = epochTime() + retireGraceSecs
      continue
    if not checkStatus(ms): break
    lastActivity = epochTime()
    retiring = false            # a real call: stay for a full idle period
    serveOne(msg)

  # Depart in the order that keeps a caller from losing a turn: unsubscribe
  # (so the server stops routing to us) and flush that UNSUB through before
  # the departure is visible — a caller that still had the subject gets
  # NATS_NO_RESPONDERS and re-ensures, rather than a dead runner's error.
  echo "session: shutting down (" & sessionId & ")"
  discard natsSubscription_Unsubscribe(sub)
  discard natsConnection_FlushTimeout(nc.conn, 1000)
  nc.publish("reg.depart", $ %*{"name": name, "pid": getCurrentProcessId()})
  discard natsConnection_FlushTimeout(nc.conn, 1000)
  nc.close()

when isMainModule:
  main()
