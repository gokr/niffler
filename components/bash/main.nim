## bash component — the classic first tool. Bootstrap-shipped with the harness.
##
## The agent's normal path to self-extension: write source files with bash,
## compile with builder, spawn with core.

import std/[json, os, osproc, sequtils, strutils, times, tempfiles]
import natsnim
import niffler/sdk
import guard

let comp = newComponent("bash", "0.1.0", "Shell commands with timeout, output cap and process-group kill; right for builds, tests and pipelines.")

const maxCaptureBytes = 2_000_000
  ## Hard bound on what one command's output may produce. The capture is
  ## spilled to a temp file (never an envelope); beyond this even the
  ## spill is cut (head + tail with a marker).
const transcriptCapBytes = 12_000
  ## Transcript cap: what rides the conversation history. When output
  ## exceeds this, the full capture is spilled to a temp file and the
  ## transcript gets head+tail plus the spill path — the model can page
  ## through the full output with the read tool (offset/limit) instead of
  ## paying for it up front, and the transcript stays append-only.

var spillCounter = 0
  ## Serialized by the single-threaded poll loop; keeps spill file names
  ## unique per process.

proc spillOutput(output: string, sessionId: string): string =
  ## Write the full capture to var/toolout/<session>/ so the model can
  ## page through it with the read tool. Ephemeral: files older than one
  ## hour are swept on each spill; var/ is disposable runtime state.
  let root = getEnv("NIF_ROOT")
  let base = if root.len > 0: root / "var" else: getTempDir()
  var safe = ""
  for c in (if sessionId.len > 0: sessionId else: "direct"):
    safe.add((if c in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_'}: c else: '_'))
  let dir = base / "toolout" / safe
  try:
    createDir(dir)
    # sweep: a one-hour TTL keeps the dir bounded across long sessions
    for kind, path in walkDir(dir):
      if kind == pcFile:
        try:
          if epochTime() - getLastModificationTime(path).toUnixFloat() > 3600.0:
            removeFile(path)
        except CatchableError:
          discard
    inc spillCounter
    let path = dir / ($getCurrentProcessId() & "-" & $epochTime().int &
                      "-" & $spillCounter & ".out")
    writeFile(path, output)
    result = path
  except CatchableError:
    result = ""

# --- cancellation side-channel ----------------------------------------------
# When a session turn is cancelled while its bash command runs, the runner
# publishes cancel.bash {sessionId, tool, ts} (core/dispatch.nim). The pump
# is blocked inside the handler while a command runs (it serves queued calls
# re-entrantly from that same wait loop), so the kill decision happens here:
# the handler polls this subscription from runCmd's wait loop via the
# `cancelled` probe. A fresh
# cancel for another session is stashed, not dropped — that session's
# request may still be queued behind the running command, and when it is
# picked up the handler skips it instead of executing a dead turn's work.

const cancelFreshSeconds = 30.0
var cancelSub: ptr natsSubscription
var cancelledSessions: seq[tuple[sessionId: string, at: float]]

proc drainCancels(mySession: string): bool =
  ## Poll the cancel.bash subscription (non-blocking). Returns true when a
  ## fresh cancel targets mySession — the caller kills its command group.
  ##
  ## The STASH is checked for mySession first: handlers are re-entered from
  ## this component's own wait loop (sdk/niffler/sdk.nim tick -> runCmd's onWait
  ## hook, bounded by maxReentrantDepth), so a nested handler can drain this
  ## subscription while the OUTER session's cancel arrives and get stashed for
  ## a "queued call" — the outer command is already running and would never
  ## look at the stash. Consuming it here keeps cancellation honest.
  if mySession.len > 0:
    cancelledSessions.keepItIf(epochTime() - it.at <= cancelFreshSeconds)
    for i in 0 ..< cancelledSessions.len:
      if cancelledSessions[i].sessionId == mySession:
        cancelledSessions.delete(i)
        return true
  if cancelSub == nil:
    let st = natsConnection_SubscribeSync(addr cancelSub, comp.nc.conn,
                                          "cancel.bash")
    if not checkStatus(st): return false
  var cancelled = false
  while true:
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, cancelSub, 0)
    if not checkStatus(st): break  # NATS_TIMEOUT = no message: done draining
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

const provenanceVars = [("model", "NIF_MODEL"),
                        ("provider", "NIF_PROVIDER"),
                        ("reasoning", "NIF_REASONING_LEVEL")]
  ## Provenance a session-dispatched command may report about itself (issue
  ## #101). Names mirror Pi's, so a script that works there works here.

proc provenanceEnv(toolArgs: JsonNode): seq[(string, string)] =
  ## Build the child-environment provenance for one command.
  ##
  ## Harness-owned by construction: these come from the runner's RESOLVED turn
  ## identity (`__session.provenance`), never from this component's inherited
  ## environment — so a parent-process value for the same name cannot spoof
  ## them, and the child's own shell cannot be handed one.
  ##
  ## Only a session-dispatched call carries `__session` at all; a direct
  ## `cli call bash ...` has none and therefore gets nothing, which is the
  ## documented scope. A value the runner did not resolve is ABSENT rather than
  ## exported empty, so `env | grep NIF_` never shows a variable whose value is
  ## really "unknown".
  if toolArgs == nil: return
  let prov = toolArgs{"__session"}{"provenance"}
  if prov == nil or prov.kind != JObject: return
  let sid = toolArgs{"__session"}{"session"}.getStr("")
  if sid.len > 0: result.add(("NIF_SESSION_ID", sid))
  for (field, varName) in provenanceVars:
    let v = prov{field}.getStr("")
    if v.len > 0: result.add((varName, v))

proc wasCancelled(sessionId: string): bool =
  ## True when a fresh cancel for sessionId was stashed earlier — its
  ## request was queued behind another session's command when the cancel
  ## arrived, so the work must be skipped, not run.
  cancelledSessions.keepItIf(epochTime() - it.at <= cancelFreshSeconds)
  for it in cancelledSessions:
    if it.sessionId == sessionId: return true
  false

# Low-level registration (not the `comp.tool:` macro): the handler needs the
# raw args — x-harness "sessionId" makes the runner inject
# {__session: {session}} as private context so cancels can be matched.
# Budgets, in one place. Three different clocks are in play: the component's
# own kill timer (timeoutMs, reported as exit 124 with the output captured so
# far), the caller's parameter, and core's wait for this call
# (x-harness.timeoutMs). They must not race: the inner timer is capped below
# core's wait so a slow command reports itself instead of core giving up on it
# (a core-side timeout throws the captured output away).
const
  BASH_DEFAULT_TIMEOUT_MS = 120_000  # a plain `make`/`cargo build` must fit
  BASH_MAX_TIMEOUT_MS = 570_000      # inner cap: 30s under core's wait below
  BASH_CALL_TIMEOUT_MS = 600_000     # core waits this long for a bash call

let bashSchema = toolSchema(%*{
  "command": {"type": "string",
              "description": "The command line to run"},
  "timeoutMs": {"type": "integer",
                "description": "Kill after this many ms; default 120000, max 570000."},
  "run_in_background": {"type": "boolean",
    "description": "Return a process id at once; no timeout (default false). The owning session is told when it finishes — do not poll to wait."},
  "cwd": {"type": "string",
          "description": "Working directory; default workspace"}
}, required = @["command"],
  description = "Run builds, tests or computation with bash -c. Each call is a fresh shell; cd does not persist; use cwd to work elsewhere.")
bashSchema["x-harness"] = %*{"approval": "always",
                             "timeoutMs": BASH_CALL_TIMEOUT_MS,
                             "sessionId": true,
                             "sandbox": true,
                             # §6.3 tier 2: a command's output is reproducible
                             # by re-running it, so an old result may be
                             # elided when the window is tight. This is the
                             # case `effect` cannot express: bash is a WRITE
                             # effect (it can mutate anything), yet `git log`
                             # output is trivially re-obtainable. Declared
                             # here so an operator can revoke it per tool
                             # (docs/WIRE.md x-harness.derivable).
                             "derivable": true,
                             # Opaque writer: a command can touch anything under
                             # the workspace, so it claims the root and excludes
                             # any path-bound writer inside it (WRITE-ARBITRATION).
                             "writes": %*{"root": true},
                             "workspace": %*{"cwdField": "cwd"}}
discard comp.tool("bash", bashSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode =
    let sessionId = toolArgs{"__session"}{"session"}.getStr("")
    if sessionId.len > 0 and wasCancelled(sessionId):
      return %*{"text": "(exit 130 — cancelled by request)",
                "exit_code": 130, "cancelled": true}
    # netScoped: NIF_BASH_SANDBOX_MAP runs every command inside its task's
    # prepared container image (no network, workspace-only filesystem) and
    # NIF_BASH_NET=off the lightweight netns variant (procutil docs).
    var guarded: GuardedCommand
    var statusFile = ""
    var statusDir = ""
    defer:
      if statusDir.len > 0: removeDir(statusDir)
    # The launcher's evidence file is needed whenever a launch will be guarded,
    # from EITHER source: the operator's env or this conversation's policy.
    # Keying it on the env alone meant a policy-driven launch ran with no
    # status file and reported "requested" forever — evidence missing, not
    # evidence absent, and a human reads those differently.
    let policyWantsGuard = toolArgs{"__sandbox"} != nil and
      toolArgs{"__sandbox"}.kind == JObject and
      toolArgs{"__sandbox"}{"enabled"}.getBool(false)
    if getEnv("NIF_BASH_SANDBOX", "off") == "on" or policyWantsGuard:
      # Private random directory avoids predictable filenames, stale records
      # and pre-planted symlinks in the shared temp directory.
      statusDir = createTempDir("niffler-sbx-", "")
      statusFile = statusDir / "status.json"
    try:
      guarded = guardCommand(toolArgs, toolArgs{"command"}.getStr(""), statusFile)
    except CatchableError as e:
      return %*{"exit_code": 125, "text": "[E_SANDBOX] refused: " & e.msg,
        "sandbox": {"state": "refused", "scope": "shell"}}
    let command = if guarded.enabled: guarded.command else:
      netScoped(toolArgs{"command"}.getStr(""), toolArgs{"cwd"}.getStr(""))
    # The caller's budget, clamped: an absurd value must not outlive core's
    # wait for this call (the component's exit-124 report carries the output;
    # a core-side timeout would not).
    let timeoutMs = min(max(toolArgs{"timeoutMs"}.getInt(BASH_DEFAULT_TIMEOUT_MS), 1000),
                        BASH_MAX_TIMEOUT_MS)
    let cwd = toolArgs{"cwd"}.getStr("")
    if toolArgs{"run_in_background"}.getBool(false):
      # thin producer: the processes component spawns, owns, drains and
      # reaps — bash never blocks on (or orphans) a long-running child.
      try:
        var startArgs = %*{"command": command}
        if cwd.len > 0: startArgs["workdir"] = %cwd
        # Hand the owning conversation to the registry: processes publishes
        # the exit notice there, so a finished background job reaches the
        # conversation instead of waiting to be polled (it owns the child,
        # so it is the only one that can notice).
        if sessionId.len > 0: startArgs["session"] = %sessionId
        let resp = c.request("processes", "process_start", startArgs, 15000)
        return resp
      except CatchableError as e:
        return %*{"error": "[E_BACKGROUND] could not start the background " &
          "process (is the processes component running?): " & e.msg &
          " — run the command synchronously instead."}
    let scoped = if cwd.len > 0:
                   "cd -- " & quoteShell(cwd) & " || exit $?\n" & command
                 else: command
    # runCmd's wait loop pumps the component (sdk/procutil's onWait hook), so
    # a queued call is answered while this command runs — the pump is
    # single-threaded, and a handler blocked on its child shell was holding
    # every other session's bash call for the command's whole runtime.
    let (code, captured) = runCmd(scoped, timeoutMs,
      proc(): bool = drainCancels(sessionId),
      env = provenanceEnv(toolArgs))
    var full = captured
    # hard capture bound: beyond this even the spill file is cut
    if full.len > maxCaptureBytes:
      full = capBytes(full, maxCaptureBytes,
        "re-run a narrower command (grep/head/tail/wc) for the missing part")
    var payload = %*{"exit_code": code, "cancelled": code == 130}
    if guarded.enabled:
      # The verdict is the LAUNCHER's, read from its own file after the command
      # exited — never inferred from the exit code, which the command controls
      # (a command can itself exit 125). An absent file means the launcher
      # produced no evidence, so we report requested rather than claim applied.
      var sandbox = %*{"state": "requested", "scope": "shell"}
      try:
        if fileExists(statusFile):
          let j = parseJson(readFile(statusFile))
          sandbox = %*{"state": (if j{"applied"}.getBool(false): "applied"
                                   else: "failed"),
                       "scope": "shell",
                       "backend": j{"backend"}.getStr(""),
                       # "strict" = the host root is not mounted (reads confined
                       # too); "compat" = writes confined, host readable. A
                       # result must never be read as stricter than it was.
                       "reach": j{"reach"}.getStr("compat")}
          if j{"masksInWorkspace"}.getInt(0) > 0:
            sandbox["inWorkspaceMasks"] = %true
            sandbox["note"] = %"this mask applies only to commands launched through the guard; other tools, other components and unguarded launches still see the path"
      except CatchableError:
        discard
      finally:
        removeFile(statusFile)
      payload["sandbox"] = sandbox
    var status = "(exit " & $code
    if code == 124: status.add(" — timed out after " & $timeoutMs &
      "ms; raise timeoutMs for a slow build, or use run_in_background for work that outlives a call")
    elif code == 130: status.add(" — cancelled by request")
    elif code == 126: status.add(" — found but not executable; run it via an interpreter, e.g. bash ./script.sh")
    status.add(")")
    var text = status & "\n"
    if guarded.enabled:
      # State the reach in the words that matter: a "sandboxed" command whose
      # host is still readable must not look like one whose host is not.
      let reach = payload{"sandbox"}{"reach"}.getStr("unknown")
      let reachNote = case reach
        of "strict": "reads and writes confined to approved trees"
        of "compat": "writes confined; the host filesystem is still readable"
        else: "reach unrecorded"
      let proxied = payload{"sandbox"}
      # Say which promise was made, in words a human acts on. "compat" leaves
      # the whole host readable, so a line that only said "sandbox: applied"
      # would overstate it — and this text is the model's only window into what
      # the command ran under.
      text.add("[sandbox: " & proxied{"state"}.getStr("requested") &
        "; backend: " & proxied{"backend"}.getStr("unknown") &
        "; reach: " & proxied{"reach"}.getStr("unknown") &
        (if proxied{"reach"}.getStr("") == "compat":
           " (writes confined; the host filesystem is still readable)"
         else: "") &
        "; startup acknowledgement precedes user exec]\n")
    # transcript cap: spill the full capture and keep only head+tail in
    # the conversation; the model pages the rest with read (offset/limit).
    if full.len > transcriptCapBytes:
      let spillPath = spillOutput(full, sessionId)
      if spillPath.len > 0:
        payload["spill"] = %*{"path": spillPath,
                             "bytes": full.len,
                             "lines": full.countLines()}
        text.add("[full output: " & $full.len & " bytes, " &
                 $full.countLines() & " lines → " & spillPath &
                 " — page through it with read (offset/limit)]\n")
        text.add(capBytes(full, transcriptCapBytes,
          "full output saved to " & spillPath &
          " — page through it with read (offset/limit)"))
      else:
        text.add(capBytes(full, transcriptCapBytes,
          "re-run a narrower command (grep/head/tail/wc) for the missing part"))
    else:
      text.add(full)
    payload["text"] = %text
    return payload)

let sandboxStatusSchema = toolSchema(%*{}, @[],
  description = "Inspect shell guard configuration and backend availability before a guarded command. Availability is not proof of enforcement for a particular launch.")
sandboxStatusSchema["x-harness"] = %*{"effect": "read", "onDemand": true, "timeoutMs": 15000}
discard comp.tool("bash_sandbox_status", sandboxStatusSchema,
  proc(c: Component, args: JsonNode): JsonNode =
    let enabled = getEnv("NIF_BASH_SANDBOX", "off") == "on"
    let helper = getAppDir() / "niffler-sandbox"
    var availability = %*{"usable": false, "detail": "launcher missing; run make build"}
    if fileExists(helper):
      let (code, output) = runCmd(quoteShell(helper) & " probe", 7000)
      try:
        availability = parseJson(output)
      except CatchableError:
        availability = %*{"usable": false, "detail": "probe did not return JSON", "exit_code": code}
    return %*{"ok": true, "enabled": enabled,
      "state": (if enabled: "configured" else: "off"),
      "availability": availability, "backgroundSupported": false,
      "text": "Shell guard " & (if enabled: "configured" else: "off") &
        ". Backend availability: " & $availability &
        ". Per-call policy checks are separate from actual-launch attestation; " &
        "host reads remain possible except explicitly masked paths."})

discard comp.selfTest(proc(c: Component, args: JsonNode): JsonNode =
  ## Self test (docs/WIRE.md): exercise the component's real exec path
  ## (process-group leader, temp-file capture, timeout kill) on a trivial
  ## command, plus the timeout machinery at a 1s budget. `deep` accepted,
  ## same probes — there is nothing deeper to run.
  var checks = newJArray()
  var allOk = true
  let t0 = epochTime()

  proc check(name: string, ok: bool, detail: string, t1: float) =
    if not ok: allOk = false
    checks.add(%*{"name": name, "ok": ok, "detail": detail,
                  "ms": int((epochTime() - t1) * 1000)})

  block execPath:
    let t1 = epochTime()
    let (code, outp) = runCmd("echo doctor-ok", 10_000)
    check("exec", code == 0 and "doctor-ok" in outp,
          (if code == 0: "echo answered via the real runCmd path (exit 0)" else:
            "exit " & $code & ": " & outp[0 ..< min(outp.len, 80)]), t1)
  block timeout:
    let t1 = epochTime()
    let (code, _) = runCmd("sleep 30", 1_000)
    check("timeout kill", code == 124,
          (if code == 124: "1s budget killed a 30s sleep (exit 124, tree reaped)" else:
            "expected exit 124, got " & $code), t1)
  return %*{"ok": allOk,
            "summary": (if allOk: "exec + timeout-kill paths green" else: "failures above"),
            "checks": checks})

comp.run()
