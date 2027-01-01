## fabric component — programmable tool calling.
## LLM/guest reference: components/fabric/docs/REFERENCE.md (read-tested
## by t_fabric; examples in components/fabric/examples/).
##
## One tool, `fabric`: the LLM writes a Nim program (guest) that orchestrates
## tool calls; only the program's finish() value enters the conversation.
## This component owns the bus side: it spawns the fabric-exec child per
## program, serves the child's bridge requests over framed stdio, and routes
## every nested call through the session proxy (svc.session.<id>.tool) so
## approval, budgets and audit apply exactly as for direct tool calls.
## The child holds no credentials and no NATS connection.

import std/[algorithm, json, monotimes, os, osproc, posix, selectors, streams,
            strtabs, strutils, tables, tempfiles, times]
import std/sequtils
import natsnim
import niffler/sdk
import framing

let comp = newComponent("fabric", "0.1.0", "Programmable tool calling: the model writes a Nim program that orchestrates tool calls and returns only its result.")

const
  maxResultChars = 50_000
  ## the conversation sees at most this many chars of the program's value;
  ## oversized results land in var/fabric-artifacts/<run>.json (mode 0600)
  ## and the path is returned instead.
  maxCodeBytes = 256_000
  maxStringsEntries = 128
  maxStringsBytes = 2_000_000
  maxCallsLimit = 1_000
  maxTimeoutMs = 300_000
  maxLogEvents = 1_000
  maxLogBytes = 1_000_000
  maxArtifactFiles = 100
  maxArtifactBytes = 100_000_000'i64
  artifactMaxAgeSeconds = 7 * 24 * 60 * 60
  maxSelectedTools = 16
  forbiddenSelectedTools = ["fabric", "agent", "chat", "session", "invoke",
                            "session_prepare"]

# --- cancellation side-channel ----------------------------------------------
# The session runner publishes cancel.<component> {sessionId, tool, ts} when a
# turn is stopped while one of its tool dispatches is in flight
# (core/dispatch.nim, docs/WIRE.md "Cancellation"): the runner stops waiting
# for the reply and asks the callee to abandon the in-flight work. This
# component's pump is blocked inside the guest run for the whole program, so
# the run loop polls the subscription itself (the same pattern as bash). We
# subscribe to cancel.> rather than only cancel.fabric: a fabric program's
# bridge calls are dispatched for us by the session runner, so a stop that
# lands while a NESTED call (bash/agent/...) is in flight is published on
# that call's component subject, and the fabric run must still end its guest.
# Matching by sessionId scopes the stop to that session's run — other
# sessions' runs are untouched, and cancels for sessions whose request is
# still queued behind this run are stashed for the queued-run pre-check.
const cancelFreshSeconds = 30.0
var cancelSub: ptr natsSubscription
var cancelledSessions: seq[tuple[sessionId: string, at: float]]

proc drainCancels(mySession: string): bool =
  ## Poll the cancel side-channel (non-blocking). Returns true when a fresh
  ## cancel targets mySession — the caller terminates its guest run.
  ##
  ## The STASH is checked for mySession first: handlers are re-entered from
  ## this component's own wait loop (sdk/niffler/sdk.nim tick, bounded by
  ## maxReentrantDepth), so a nested fabric handler can drain this
  ## subscription while the OUTER session's cancel arrives and get stashed
  ## for a "queued call" — the outer run is already going and would never
  ## look at the stash. Consuming it here keeps cancellation honest.
  if mySession.len > 0:
    cancelledSessions.keepItIf(epochTime() - it.at <= cancelFreshSeconds)
    for i in 0 ..< cancelledSessions.len:
      if cancelledSessions[i].sessionId == mySession:
        cancelledSessions.delete(i)
        return true
  if cancelSub == nil:
    let st = natsConnection_SubscribeSync(addr cancelSub, comp.nc.conn,
                                          "cancel.>")
    if not checkStatus(st): return false
  var cancelled = false
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, cancelSub, 0)
    if not checkStatus(st): break  # NATS_TIMEOUT = drained
    var payload = newJObject()
    try:
      let env = decode($natsMsg_GetData(msg))
      if env.kind == ekEvent and env.payload != nil: payload = env.payload
    except CatchableError:
      discard
    natsMsg_Destroy(msg)
    let sid = payload{"sessionId"}.getStr("")
    let ts = payload{"ts"}.getFloat(0.0)
    if sid.len == 0 or epochTime() - ts > cancelFreshSeconds: continue
    if mySession.len > 0 and sid == mySession: cancelled = true
    else: cancelledSessions.add((sessionId: sid, at: ts))
  cancelledSessions.keepItIf(epochTime() - it.at <= cancelFreshSeconds)
  cancelled

proc wasCancelled(sessionId: string): bool =
  ## True when a fresh cancel for sessionId arrived earlier while this
  ## component was busy running another session's program — the request was
  ## queued behind that run, so the work must be skipped, not started. The
  ## matched entry is consumed: a later, genuinely new turn of the same
  ## session must not be skipped by the stale notice.
  cancelledSessions.keepItIf(epochTime() - it.at <= cancelFreshSeconds)
  for i in 0 ..< cancelledSessions.len:
    if cancelledSessions[i].sessionId == sessionId:
      cancelledSessions.delete(i)
      return true
  false

proc writeLineTo(p: Process, line: string) =
  p.inputStream.write(line & "\n")
  p.inputStream.flush()

proc runExecutor(subject, lease, code: string, strings: JsonNode,
                 schemas: JsonNode, maxCalls, timeoutMs: int,
                 runId, sessionId: string): JsonNode =
  ## Spawn the executor, serve its bridge, return the tool result.
  ## runId/sessionId correlate the ev.fabric.* lifecycle events.
  let bin = getAppDir() / "fabric-exec"
  if not fileExists(bin):
    return %*{"error": "fabric-exec binary missing — run `make build`"}
  let buildDir = createTempDir("fabric-" & runId & "-", "")
  setFilePermissions(buildDir, {fpUserRead, fpUserWrite, fpUserExec})
  defer:
    try: removeDir(buildDir)
    except CatchableError: discard
  let errFile = buildDir / "executor.err"
  let cacheDir = rootVarDir("fabric-cache")
  try: createDir(cacheDir)
  except CatchableError: discard
  var env = newStringTable(modeCaseSensitive)
  env["PATH"] = getEnv("PATH")
  env["FABRIC_CACHE_DIR"] = cacheDir
    # deliberately no NIF_* vars: the child has no bus and no credentials
  env["HOME"] = buildDir
  env["TMPDIR"] = buildDir
  # stdout stays the framing pipe; native guest stdout is redirected to
  # stderr by the executor so ordinary echo cannot corrupt the protocol.
  let sh = "exec " & quoteShell(bin) & " 2> " & quoteShell(errFile)
  # keep fabric-exec lean: without the sweep it inherits every fd this
  # component holds (supervisor-inherited pipes, NATS socket, ...)
  cloexecInheritedFds()
  let p = startProcess("/bin/sh", args = ["-c", sh], env = env,
                       options = {poUsePath})
  var sel = newSelector[cint]()
  var selectorRegistered = false
  proc stopChild() =
    try:
      # Executor creates its own process group before compiling. Signal the
      # group even if its leader already exited (descendants can retain pipes).
      discard posix.kill(-Pid(p.processID), SIGTERM)
      if p.running():
        p.terminate() # also covers cancellation before setsid completed
        discard p.waitForExit(1000)
      discard posix.kill(-Pid(p.processID), SIGKILL)
      if p.running():
        p.kill()
        discard p.waitForExit(1000)
    except CatchableError:
      discard
  defer:
    if selectorRegistered:
      try: sel.unregister(p.outputHandle)
      except CatchableError: discard
    try: sel.close()
    except CatchableError: discard
    stopChild()
    try: p.close()
    except CatchableError: discard
    if fileExists(errFile):
      try: removeFile(errFile)
      except CatchableError: discard
  var calls = 0
  var executionPhase = "compile"
  var compileMs = 0'i64

  proc diag(msg: string): JsonNode =
    ## Failure result with the guest's compiler/quit output as diagnostics.
    let e = if fileExists(errFile): readFile(errFile).strip()
            else: ""
    result = %*{"error": msg, "calls": calls, "phase": executionPhase,
                "compileMs": compileMs}
    if e.len > 0:
      let capped = if e.len > 4000: e[e.len - 4000 .. ^1] else: e
      result["diagnostics"] = %capped
      # Surface the actionable first line — bench evidence (t13): the agent
      # retried an identical guest twice because "closed its output" carried
      # no signal and the compiler error sat buried in the tail.
      for line in capped.splitLines():
        if line.contains("Error:"):
          result["firstError"] = %line.strip()
          break
  sel.registerHandle(p.outputHandle.SocketHandle, {Read}, p.outputHandle.cint)
  selectorRegistered = true
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  var resultJ = JsonNode(nil)
  var reader: FrameReader
  let selectedMode = schemas != nil
  var selected = initTable[string, JsonNode]()
  if selectedMode:
    for entry in schemas:
      selected[entry{"name"}.getStr("")] = entry
  var logEvents = 0
  var logBytes = 0
  type CancelledRun = object of CatchableError
    ## Raised from a wait loop when a stop for this run's session lands —
    ## the guest is terminated and the run reports a cancelled outcome,
    ## distinct from success and from genuine failure/timeout.

  proc checkCancel() =
    ## Poll the cancel side-channel: end the run promptly when the session
    ## that launched it was stopped (the runner stops waiting for the tool
    ## result and publishes cancel.<component>, see core/dispatch.nim).
    if drainCancels(sessionId):
      raise newException(CancelledRun, "cancelled by request")
  const maxBatchInflight = 4
    ## Explicit concurrency cap (bounded concurrent batch): at most this many
    ## nested calls are on the bus at once; the rest queue in launch
    ## order. Sequential callTool never queues more than one.
  type Pending = object
    id: string
    tool: string
    isWrite: bool
    sub: ptr natsSubscription
    launchedAt: float
  var inFlight: seq[Pending]
  var queued: seq[JsonNode]   ## admitted req frames waiting for a slot
  var effectCache = initTable[string, string]()
    ## tool -> "read" | "write" (x-harness.effect; anything unclassified or
    ## unresolvable counts as write — conservative by default)

  proc effectOf(tool: string): string =
    ## Effect classification for batch scheduling. Selected mode reads it
    ## from the pinned snapshot; raw mode lazily pins the one tool's schema
    ## from the catalog (once per run; failure counts as write).
    if effectCache.hasKey(tool): return effectCache[tool]
    var effect = "write"
    if selectedMode and selected.hasKey(tool):
      effect = selected[tool]{"schema"}{"x-harness"}{"effect"}.getStr("write")
    else:
      try:
        let remainingMs = (deadline - getMonoTime()).inMilliseconds.int
        if remainingMs > 0:
          let snap = comp.request("core", "catalog",
            %*{"op": "schemas", "tools": [%tool]}, min(10_000, remainingMs))
          let tools = snap{"tools"}
          if tools != nil and tools.kind == JArray and tools.len > 0:
            effect = tools[0]{"schema"}{"x-harness"}{"effect"}.getStr("write")
      except CatchableError:
        effect = "write"
    effectCache[tool] = effect
    return effect

  proc finishPending() =
    ## Destroy every in-flight inbox subscription (error/timeout paths).
    for pending in inFlight:
      natsSubscription_Destroy(pending.sub)
    inFlight.setLen(0)

  proc admit(frame: JsonNode): JsonNode =
    ## Checks that reject without a bus call: budget, allowlist, args.
    ## Returns an immediate resp node, or nil when the call may launch.
    inc calls
    let tool = frame{"tool"}.getStr("")
    if calls > maxCalls:
      return %*{"t": "resp", "id": frame{"id"}.getStr(""), "ok": false,
                "error": "maxCalls budget exceeded (" & $maxCalls & ")"}
    if selectedMode and not selected.hasKey(tool):
      return %*{"t": "resp", "id": frame{"id"}.getStr(""), "ok": false,
                "error": "tool '" & tool &
                         "' is not selected for this Fabric run"}
    try:
      let toolArgs = parseJson(frame{"argsJson"}.getStr(""))
      if toolArgs.kind != JObject:
        raise newException(ValueError, "tool arguments must be a JSON object")
      frame["_args"] = toolArgs
      return nil
    except CatchableError as e:
      return %*{"t": "resp", "id": frame{"id"}.getStr(""), "ok": false,
                "error": "invalid argsJson: " & e.msg}

  proc launch(frame: JsonNode) =
    ## Publish one admitted request with its own inbox and its own slice
    ## of the remaining program time.
    let tool = frame{"tool"}.getStr("")
    let remainingMs = (deadline - getMonoTime()).inMilliseconds.int
    if remainingMs <= 0:
      raise newException(CatchableError, "fabric-exec timed out")
    let toolArgs = frame["_args"]
    toolArgs["__session"] = %*{"lease": lease,
                                "remainingMs": remainingMs}
    if selectedMode:
      let pin = selected[tool]
      toolArgs["__session"]["catalog"] = %*{
        "component": pin{"component"}.getStr(""),
        "version": pin{"version"}.getStr(""),
        "fingerprint": pin{"fingerprint"}.getStr("")}
    var startedEv = %*{"runId": runId,
              "sessionId": sessionId, "seq": frame{"id"}.getStr(""),
              "tool": tool, "at": epochTime()}
    if selectedMode:
      startedEv["component"] = %selected[tool]{"component"}.getStr("")
    comp.emit("ev.fabric.call.started", startedEv)
    let env = callEnvelope(tool, toolArgs, "fabric")
    let data = env.encode()
    let inbox = "_INBOX.fabric." & newId()
    var sub: ptr natsSubscription
    let st = natsConnection_SubscribeSync(addr sub, comp.nc.conn,
                                          inbox.cstring)
    if not checkStatus(st):
      raise newException(CatchableError,
        "subscribe nested inbox: " & getErrorString(st))
    let pst = natsConnection_PublishRequest(comp.nc.conn, subject.cstring,
      inbox.cstring, data.cstring, data.len.cint)
    if not checkStatus(pst):
      natsSubscription_Destroy(sub)
      raise newException(CatchableError,
        "publish nested request: " & getErrorString(pst))
    inFlight.add(Pending(id: frame{"id"}.getStr(""), tool: tool,
                         isWrite: effectOf(tool) == "write", sub: sub,
                         launchedAt: epochTime()))

  proc topUp() =
    ## Launch queued calls within the concurrency cap. Reads (declared
    ## non-mutating) fill the cap together and may also overlap a write —
    ## same-component interleaving is the component's own serialization,
    ## and cross-component read/write races only ever yield a stale or
    ## partial READ, never corruption. Writes are mutually exclusive with
    ## other writes GLOBALLY, not per target: bash is a universal writer,
    ## so two writes to different components can still race the same
    ## files. Resource-scoped declarations would be needed to relax that.
    while inFlight.len < maxBatchInflight and queued.len > 0:
      var writeInFlight = false
      for pending in inFlight:
        if pending.isWrite: writeInFlight = true
      var pick = -1
      for i in 0 ..< queued.len:
        let isWrite = effectOf(queued[i]{"tool"}.getStr("")) == "write"
        if isWrite:
          if not writeInFlight:
            pick = i
            break
        else:
          pick = i
          break
      if pick < 0: break
      let frame = queued[pick]
      queued.delete(pick)
      launch(frame)

  proc writeResp(id: string, resp: JsonNode) =
    let line = $resp
    if line.len > maxFrameBytes:
      p.writeLineTo($(%*{"t": "resp", "id": id, "ok": false,
                          "error": "tool response exceeds frame budget"}))
    else:
      p.writeLineTo(line)

  proc handleFrame(frame: JsonNode): bool =
    ## One guest frame; true when the program's result arrived.
    case frame{"t"}.getStr("")
    of "phase":
      executionPhase = frame{"phase"}.getStr("execute")
      compileMs = frame{"compileMs"}.getBiggestInt(0)
      comp.emit("ev.fabric.phase", %*{"runId": runId, "sessionId": sessionId,
        "phase": executionPhase, "compileMs": compileMs})
    of "log":
      let message = frame{"s"}.getStr("")
      inc logEvents
      logBytes += message.len
      if logEvents > maxLogEvents or logBytes > maxLogBytes:
        raise newException(CatchableError, "fabric log budget exceeded")
      comp.emit("ev.fabric.log", %*{"s": message})
    of "req":
      let resp = admit(frame)
      if resp != nil:
        let id = frame{"id"}.getStr("")
        writeResp(id, resp)
        comp.emit("ev.fabric.call.done", %*{"runId": runId,
                  "sessionId": sessionId, "seq": id, "ok": false,
                  "tool": frame{"tool"}.getStr(""),
                  "durationMs": 0,
                  "error": resp{"error"}.getStr("")})
      else:
        queued.add(frame)
        topUp()
    of "result":
      resultJ = frame
      return true
    else:
      discard  # unknown frame: ignore, keep pumping
    return false

  proc drainPipeFrames() =
    ## Harvest bytes that are ready right now and handle their complete
    ## frames: a batch guest emits follow-up requests while earlier calls
    ## are still on the bus, and they must launch as slots free up.
    ## Serve the reader's buffer BEFORE consulting the selector: a coalesced
    ## burst read by readFrame leaves complete frames buffered with no new
    ## bytes arriving, and selector-gated draining would starve them until
    ## an unrelated reply happened to wake the pump.
    while resultJ == nil:
      checkCancel()
      let buffered = reader.takeFrame()
      if buffered.available:
        if handleFrame(parseJson(buffered.line)): break
        continue
      if not reader.readReady(p.outputHandle.cint, sel): break

  proc pumpInFlight() =
    ## Collect replies from in-flight nested calls, writing resp frames
    ## as they land and topping up slots from the queue (bounded
    ## concurrency). Returns when every slot is free or the deadline hits.
    while inFlight.len > 0 and resultJ == nil:
      checkCancel()
      # The pump is single-threaded: while this handler waits on the guest or
      # its nested calls, it is the only thing that can serve another
      # session's queued fabric call. tick() serves it re-entrantly (bounded
      # by maxReentrantDepth) and keeps taps current.
      tick(comp)
      drainPipeFrames()
      if resultJ != nil: break
      var progressed = false
      var i = 0
      while i < inFlight.len:
        var msg: ptr natsMsg
        let st = natsSubscription_NextMsg(addr msg, inFlight[i].sub, 50)
        if st == NATS_OK:
          let r = decode($natsMsg_GetData(msg))
          natsMsg_Destroy(msg)
          let id = inFlight[i].id
          let launchedAt = inFlight[i].launchedAt
          let frameTool = inFlight[i].tool
          natsSubscription_Destroy(inFlight[i].sub)
          inFlight.delete(i)
          var callOk = false
          var callError = ""
          var resultBytes = 0
          if r.kind == ekResult:
            callOk = true
            resultBytes = ($r.args).len
            writeResp(id, %*{"t": "resp", "id": id, "ok": true,
                             "result": $r.args})
          else:
            callError = r.error{"message"}.getStr("call failed")
            writeResp(id, %*{"t": "resp", "id": id, "ok": false,
                             "error": callError})
          comp.emit("ev.fabric.call.done", %*{"runId": runId,
                    "sessionId": sessionId, "seq": id, "ok": callOk,
                    "tool": frameTool, "at": epochTime(),
                    "durationMs": ((epochTime() - launchedAt) *
                        1000.0).int,
                    "resultBytes": resultBytes,
                    "error": callError})
          progressed = true
        else:
          inc i
      if progressed:
        topUp()
      if (deadline - getMonoTime()).inMilliseconds.int <= 0:
        raise newException(CatchableError, "fabric-exec timed out")

  try:
    var context = %*{"code": code, "strings": strings, "buildDir": buildDir}
    if selectedMode: context["schemas"] = schemas
    p.inputStream.write($context & "\n")
    p.inputStream.flush()
    while resultJ == nil:
      checkCancel()
      # Same reason as in pumpInFlight: a 5-minute guest run must not hold
      # every other session's fabric call in the NATS queue. tick() serves
      # queued calls re-entrantly and keeps taps current.
      tick(comp)
      drainPipeFrames()
      if resultJ != nil: break
      if inFlight.len > 0:
        pumpInFlight()
      else:
        # nothing in flight: wait for the next frame — bounded, so a session
        # cancellation is noticed promptly even while the guest is silent. A
        # compiled guest can compute for a long stretch without a frame (the
        # VM-era executor emitted them often enough to hide this), and the
        # blocking readFrame would swallow the whole deadline.
        let framed = reader.readFrameWithin(p.outputHandle.cint, 200, sel)
        if (deadline - getMonoTime()).inMilliseconds.int <= 0:
          raise newException(CatchableError, "fabric-exec timed out")
        if not framed.got:
          continue
        if handleFrame(parseJson(framed.line)):
          break
  except CancelledRun:
    # Session-turn cancellation: terminate the guest promptly, abandon the
    # bridge (in-flight inbox subscriptions destroyed; queued calls are
    # never dispatched — a stopped run dispatches nothing further), and
    # report the cancelled outcome. The defer's stopChild already reaps
    # the child on the way out; the explicit call keeps the window minimal.
    stopChild()
    for pending in inFlight:
      comp.emit("ev.fabric.call.done", %*{"runId": runId,
                "sessionId": sessionId, "seq": pending.id,
                "ok": false, "tool": pending.tool, "at": epochTime(),
                "durationMs": ((epochTime() - pending.launchedAt) *
                    1000.0).int, "error": "cancelled by request"})
    finishPending()
    return %*{"error": "fabric program cancelled by request",
              "cancelled": true, "calls": calls}
  except CatchableError as e:
    finishPending()
    if resultJ == nil:
      stopChild()
      return diag(e.msg)
  finishPending()
  if resultJ == nil:
    stopChild()
    return diag("fabric program timed out after " & $timeoutMs & "ms")
  # every terminal path reports the real call count (lifecycle events and
  # budget accounting read it)
  resultJ["_calls"] = %calls
  if resultJ{"compileMs"} == nil: resultJ["compileMs"] = %compileMs
  return resultJ

proc cleanupArtifacts(dir: string, incomingBytes: int64) =
  ## Expire old files, then evict oldest entries until the retained set fits.
  var files: seq[tuple[path: string, modified: times.Time, size: int64]]
  let cutoff = getTime() - initDuration(seconds = artifactMaxAgeSeconds)
  for kind, path in walkDir(dir):
    if kind != pcFile: continue
    try:
      let modified = getLastModificationTime(path)
      if modified < cutoff:
        removeFile(path)
      else:
        files.add((path, modified, getFileSize(path)))
    except CatchableError:
      discard
  files.sort(proc(a, b: auto): int = cmp(a.modified, b.modified))
  var retainedBytes = incomingBytes
  var retainedFiles = files.len
  for file in files: retainedBytes += file.size
  var first = 0
  while first < files.len and
      (retainedFiles >= maxArtifactFiles or
       retainedBytes > maxArtifactBytes):
    try:
      removeFile(files[first].path)
      retainedBytes -= files[first].size
      dec retainedFiles
    except CatchableError:
      discard
    inc first
  if retainedFiles >= maxArtifactFiles or retainedBytes > maxArtifactBytes:
    raise newException(ValueError, "fabric artifact quota cannot be reclaimed")

const
  maxCacheEntries = 64
  maxCacheBytes = 128 * 1024 * 1024

proc cleanupCache(dir: string) =
  ## Bound the compiled-guest cache: evict least-recently-stored entries until
  ## the retained set fits, but never touch an entry that is in use (a running
  ## guest binary is mmap/file-backed; removal only breaks future cache hits).
  if not dirExists(dir): return
  var entries: seq[tuple[dir: string, modified: times.Time, size: int64]]
  for kind, path in walkDir(dir):
    if kind != pcDir: continue
    try:
      var size = 0'i64
      for fKind, f in walkDir(path):
        if fKind == pcFile: inc(size, getFileSize(f))
      entries.add((path, getLastModificationTime(path), size))
    except CatchableError:
      discard
  entries.sort(proc(a, b: auto): int = cmp(a.modified, b.modified))
  var retainedBytes = 0'i64
  for e in entries: retainedBytes += e.size
  var first = 0
  while first < entries.len and
      (entries.len - first >= maxCacheEntries or retainedBytes > maxCacheBytes):
    try:
      removeDir(entries[first].dir)
      retainedBytes -= entries[first].size
    except CatchableError:
      discard
    inc first

proc writePrivateFile(path, value: string) =
  ## O_EXCL plus mode 0600 avoids a world-readable creation window.
  let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_EXCL,
                      Mode(0o600))
  if fd < 0:
    raiseOSError(osLastError(), path)
  var complete = false
  defer:
    discard posix.close(fd)
    if not complete:
      try: removeFile(path)
      except CatchableError: discard
  var written = 0
  while written < value.len:
    let count = posix.write(fd, unsafeAddr value[written], value.len - written)
    if count <= 0:
      raiseOSError(osLastError(), path)
    written += count
  complete = true

proc storeArtifact(runId: string, value: string): string =
  ## Oversized results: mode-0600 file under var/fabric-artifacts (the one
  ## documented trusted-host exception — everything else crosses the bridge).
  let dir = rootVarDir("fabric-artifacts")
  try:
    createDir(dir)
  except CatchableError: discard
  if value.len.int64 > maxArtifactBytes:
    raise newException(ValueError, "fabric result exceeds artifact quota")
  cleanupArtifacts(dir, value.len.int64)
  let path = dir / (runId & ".json")
  writePrivateFile(path, value)
  return path

# low-level registration: the handler needs the raw __session injection
let fabSchema = toolSchema(%*{
  "code": {"type": "string",
           "maxLength": maxCodeBytes,
           "description": "A complete Nim program importing fabricguest. Orchestrate tool calls (callTool), compute on the results, and return ONE value with finish(...). Only the finish value reaches this conversation; everything else stays in the trusted guest process. Give either code or name, not both."},
  "name": {"type": "string",
           "description": "Run a stored program from the model-curated library (store kind 'fabricprog') instead of passing code. Save programs with the store's put tool; list what exists with store list. A stored program that stabilizes should graduate into a real component via builder + core spawn."},
  "strings": {"type": "object",
              "maxProperties": maxStringsEntries,
              "additionalProperties": {"type": "string"},
              "description": "Optional key/value entries readable via stringArg(key) — pass big payloads (file contents, long prompts) here instead of inside code"},
  "tools": {"type": "array", "items": {"type": "string"},
            "maxItems": maxSelectedTools,
            "description": "Optional exact tool allowlist for pinned typed mode. callTool rejects names outside this set."},
  "timeoutMs": {"type": "integer",
                "minimum": 1, "maximum": maxTimeoutMs,
                "description": "Kill the program after this many ms (default 240000)"},
  "maxCalls": {"type": "integer",
               "minimum": 1, "maximum": maxCallsLimit,
               "description": "Budget: reject tool calls beyond this count (default 200)"}
}, required = @[],
   description = "Write and run a Nim program that drives Niffler tools itself — for complex programmatic tool calling: " &
                 "many calls whose inputs depend on earlier results, fan-out over items, or big intermediate data " &
                 "that must never enter the conversation. Reach for it when the work is multi-step and mechanical " &
                 "and one command cannot express it (sequential fan-out, search-then-read distillation, " &
                 "edit-then-verify in one program, polling loops); a single shell one-liner, one direct tool call, " &
                 "or work needing per-step judgment (agent_run) is better served by those. " &
                 "HOW: read fabric_help (empty topic) for the reference and example index; " &
                 "callTool(tool, jobj(jpair(name, value))) with jesc/jnum/jbool; pass tools to pin an allowlist; " &
                 "give code or name; only finish()'s value reaches this conversation; every call crosses the " &
                 "approval gate and counts against maxCalls." )
fabSchema["x-harness"] = %*{"approval": "always", "timeoutMs": 300_000,
                            "sessionContext": true, "onDemand": true,
                            # Opaque writer: a guest program can reach anything
                            # the workspace allows (WRITE-ARBITRATION).
                            "writes": %*{"root": true},
                            "hint": "Not for ordinary local loops or computation — keep those in bash. Program multi-tool workflows whose calls depend on earlier results or need intermediate-data distillation."}

const helpDir = currentSourcePath().parentDir()
proc exampleIndex(): string =
  var all: seq[string] = @[]
  try:
    for kind, path in walkDir(helpDir / "examples"):
      if kind == pcFile and path.endsWith(".nim"):
        all.add(path.extractFilename().splitFile.name)
  except CatchableError: discard
  all.sort()
  all.mapIt("\n- `" & it & "`").join()

proc fabricHelpContent(topic: string): string =
  ## Component-local help, readable without guessing the harness root.
  ## `topic` is empty (overview + reference) or one of the example names.
  if topic.len == 0:
    let refPath = helpDir / "docs" / "REFERENCE.md"
    if fileExists(refPath):
      return readFile(refPath) & "\n\n# Worked examples\n" & exampleIndex()
    return "fabric: no REFERENCE.md bundled with this build"
  let fx = helpDir / "examples" / (topic & ".nim")
  if not fileExists(fx):
    return "unknown example '" & topic & "' — try 'all'"
  readFile(fx)

let helpSchema = toolSchema(%*{
  "topic": {"type": "string", "description": "One example name (e.g. fanout), or empty for the reference plus the example index"}},
  required = @[],
  description = "Read the Fabric guest reference and worked examples without locating component files. Empty topic returns the full reference plus the index; a topic returns that example's source. Read this before writing a fabric program.")
helpSchema["x-harness"] = %*{"onDemand": true}
discard comp.tool("fabric_help", helpSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode =
    let topic = toolArgs{"topic"}.getStr("")
    let content = fabricHelpContent(topic)
    return %*{"content": content, "text": content})
discard comp.tool("fabric", fabSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode =
    let sess = toolArgs{"__session"}{"session"}.getStr("")
    let lease = toolArgs{"__session"}{"lease"}.getStr("")
    if sess.len == 0 or lease.len == 0:
      return %*{"error": "fabric needs a live session context"}
    if wasCancelled(sess):
      # A stop for this session landed while its request was queued behind
      # another fabric run: the launching turn is gone, so the program must
      # never run (same queued-request semantics as bash's wasCancelled).
      return %*{"error": "fabric program cancelled by request",
                "cancelled": true}
    var code = toolArgs{"code"}.getStr("")
    let name = toolArgs{"name"}.getStr("")
    if code.len > 0 and name.len > 0:
      return %*{"error": "fabric takes either code or name, not both"}
    if code.len == 0:
      if name.len == 0:
        return %*{"error": "fabric needs arguments.code (a fabricguest program) " &
          "or arguments.name (a stored program) — neither was present"}
      # program library: fetch the stored source (the model curates it
      # via the store's put/get/list — fabric only runs it)
      var stored: StoreItem
      try:
        stored = comp.storeGet("fabricprog", name, 10_000)
      except StoreNotFoundError:
        discard  # falls through to the not-found path below
      except CatchableError:
        discard  # store unreachable — degrade as before
      if stored.value == nil or stored.value{"code"}.getStr("").len == 0:
        var known: seq[string] = @[]
        try:
          for it in comp.storeList("fabricprog", "", 50, 10_000):
            known.add(it.id)
        except CatchableError: discard
        var hint = ""
        if known.len > 0: hint = " Known programs: " & known.join(", ")
        return %*{"error": "no stored program named '" & name & "'." & hint}
      code = stored.value{"code"}.getStr("")
    if code.len > maxCodeBytes:
      return %*{"error": "fabric code exceeds " & $maxCodeBytes & " bytes"}
    let subject = sessionToolSubject(sess)
    let runId = newId()
    # never embed a possibly-nil JsonNode in %* (SIGSEGVs at toUgly)
    let selectedJ = if toolArgs{"tools"} != nil: toolArgs{"tools"}
                    else: newJArray()
    let maxCalls = toolArgs{"maxCalls"}.getInt(200)
    if maxCalls <= 0 or maxCalls > maxCallsLimit:
      return %*{"error": "maxCalls must be in 1.." & $maxCallsLimit}
    let outerRemainingMs = toolArgs{"__session"}{"remainingMs"}.getInt(0)
    let requestedTimeoutMs = toolArgs{"timeoutMs"}.getInt(240_000)
    if requestedTimeoutMs <= 0 or requestedTimeoutMs > maxTimeoutMs:
      return %*{"error": "timeoutMs must be in 1.." & $maxTimeoutMs}
    if outerRemainingMs <= 0:
      return %*{"error": "fabric execution deadline expired"}
    let timeoutMs = min(requestedTimeoutMs, outerRemainingMs)
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    let stringsArg = toolArgs{"strings"}
    let stringsJ = if stringsArg != nil and stringsArg.kind != JNull: stringsArg
                   else: newJObject()
      # nil JsonNode in %* SIGSEGVs at toUgly (AGENTS.md: never assume keys);
      # an explicit JSON null for an optional object means "absent" (models
      # habitually fill unused fields with null — bench evidence: t28-high's
      # first fabric call was rejected for `strings: null`).
    if stringsJ.kind != JObject:
      return %*{"error": "strings must be an object, not " &
                         $stringsJ.kind}
    if stringsJ.len > maxStringsEntries:
      return %*{"error": "strings exceeds " & $maxStringsEntries & " entries"}
    var stringsBytes = 0
    for key, value in stringsJ:
      if value.kind == JNull: continue
      if value.kind != JString:
        return %*{"error": "strings." & key & " must be a string, not " &
                           $value.kind}
      stringsBytes += key.len + value.getStr().len
      if stringsBytes > maxStringsBytes:
        return %*{"error": "strings exceeds " & $maxStringsBytes & " bytes"}
    var schemas: JsonNode
    let toolsArg = toolArgs{"tools"}
    let requestedTools = if toolsArg != nil and toolsArg.kind != JNull: toolsArg
                         else: nil
    if requestedTools != nil:
      if requestedTools.kind != JArray or requestedTools.len == 0 or
          requestedTools.len > maxSelectedTools:
        return %*{"error": "tools must contain 1.." & $maxSelectedTools &
                           " tool names"}
      for node in requestedTools:
        let name = node.getStr("")
        if node.kind != JString or name.len == 0:
          return %*{"error": "tools entries must be non-empty strings"}
        if name in forbiddenSelectedTools:
          return %*{"error": "tool '" & name &
                             "' is not reachable from Fabric"}
      let snapshotMs = (deadline - getMonoTime()).inMilliseconds.int
      if snapshotMs <= 0:
        return %*{"error": "fabric execution deadline expired"}
      try:
        let snapshot = c.request("core", "catalog",
          %*{"op": "schemas", "tools": requestedTools},
          min(10_000, snapshotMs))
        schemas = snapshot{"tools"}
        if schemas == nil or schemas.kind != JArray:
          return %*{"error": "catalog returned an invalid schema snapshot"}
      except CatchableError as e:
        return %*{"error": "cannot pin Fabric tool schemas: " & e.msg}
    let executionMs = (deadline - getMonoTime()).inMilliseconds.int
    if executionMs <= 0:
      return %*{"error": "fabric execution deadline expired"}
    # started only fires once every admission check passed: a rejected
    # program never ran, so it must not announce a run (or orphan the
    # correlated ev.fabric.done)
    comp.emit("ev.fabric.started", %*{"runId": runId, "sessionId": sess,
              "selected": selectedJ,
              "maxCalls": maxCalls, "timeoutMs": executionMs})
    # opportunistic retention sweep: expired artifacts are normally reaped
    # when another oversized result is stored; running the expiry pass at
    # the start of every run keeps the directory bounded even when no
    # oversized result ever lands again
    try:
      cleanupArtifacts(rootVarDir("fabric-artifacts"), 0)
      cleanupCache(rootVarDir("fabric-cache"))
    except CatchableError: discard
    let fabricStart = epochTime()
    let r = runExecutor(subject, lease, code, stringsJ, schemas, maxCalls,
                        executionMs, runId, sess)
    proc emitDone(status: string, extra: JsonNode = nil) =
      ## Correlated terminal lifecycle event (bounded metadata). Success
      ## results carry `_calls`; failure diagnostics carry `calls`.
      var ev = %*{"runId": runId, "sessionId": sess, "status": status,
                  "durationMs": ((epochTime() - fabricStart) * 1000.0).int,
                  "calls": r{"_calls"}.getInt(r{"calls"}.getInt(0)),
                  "maxCalls": maxCalls,
                  "compileMs": r{"compileMs"}.getBiggestInt(0)}
      if extra != nil:
        for key, val in extra: ev[key] = val
      comp.emit("ev.fabric.done", ev)
    if r{"error"} != nil:
      let msg = r{"error"}.getStr("")
      let status =
        if r{"cancelled"}.getBool(false): "cancelled"
        elif msg.contains("timed out"): "timeout"
        else: "failed"
      emitDone(status,
               %*{"error": msg[0 ..< min(msg.len, 200)]})
      return r
    if r{"ok"}.getBool(false):
      let value = r{"value"}.getStr("")
      var parsed: JsonNode
      try:
        parsed = parseJson(value)
      except CatchableError:
        parsed = %value
      let rendered = $parsed
      if rendered.len > maxResultChars:
        var path: string
        try:
          path = storeArtifact(runId, rendered)
        except CatchableError as e:
          emitDone("failed", %*{"error": "cannot retain Fabric result: " &
                                            e.msg})
          return %*{"error": "cannot retain Fabric result: " & e.msg}
        emitDone("done", %*{"resultSize": rendered.len, "artifact": path})
        return %*{"ok": true,
                  "value": rendered[0 ..< maxResultChars] &
                    "\n[... truncated — full result at " & path & " ...]",
                  "artifactPath": path}
      emitDone("done", %*{"resultSize": rendered.len})
      return %*{"ok": true, "value": parsed}
    emitDone("failed")
    return %*{"ok": false, "diagnostics": r{"diagnostics"}.getStr("failed")})

# boot-time retention sweep: artifacts expire after artifactMaxAgeSeconds,
# but the expiry pass used to run only when another oversized result was
# stored — a quiet system never cleaned up. Sweep once at boot too (the
# per-run sweep below keeps it bounded afterwards).
try:
  cleanupArtifacts(rootVarDir("fabric-artifacts"), 0)
  cleanupCache(rootVarDir("fabric-cache"))
except CatchableError: discard
comp.run()
