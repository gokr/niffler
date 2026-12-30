## Shared test helpers — no framework, just small building blocks.
##
## Each test owns a NATS-assigned loopback port and a unique writable
## NIF_ROOT. Full-core tests snapshot only the shipped binaries they need,
## so tests may overlap each other and a live development harness.

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, times]
import natsnim
import envelope

type TestFailure* = object of CatchableError

var failures* = 0

const fixtureCompileTimeoutMs* = 600_000
  ## Tests compile their fixture components with `nim c` themselves. Under the
  ## pool (TEST_JOBS defaults to one job per core and every test also spawns
  ## core/store/llm children) a cold compile can take minutes of wall clock,
  ## so a 120 s budget read as "component failed to compile" on a loaded box —
  ## four tests failed a full-gate run that way while passing standalone. A
  ## genuine compile error still returns non-zero at once; only the
  ## slow-but-healthy case waits here.

proc fail*(msg: string) =
  echo "FAIL: ", msg
  inc failures

proc check*(name: string, cond: bool, detail: string = "") =
  if cond:
    echo "OK: ", name
  else:
    inc failures
    echo "FAIL: ", name, " — ", detail

proc report*(label: string) =
  if failures > 0:
    echo label, " FAILED: ", failures, " failure(s)"
    raise newException(TestFailure, label & " failed")
  echo label, " PASSED"

# --------------------------------------------------------------------------
# NATS

proc startNatsImpl(monitoring: bool): tuple[prc: Process, url, monitorUrl: string] =
  let portsDir = createTempDir("niffler-nats-", "")
  try:
    var args = @["-a", "127.0.0.1", "-p", "-1"]
    if monitoring:
      args.add(["-m", "-1"])
    args.add(["--ports_file_dir", portsDir])
    # Redirect the server's output to a file: with the default pipe, the
    # server's connection logs fill the 64KB buffer (reconnect storms make
    # this inevitable) and the blocked write freezes the whole bus.
    # Always OUR nats-server (the in-repo component in var/bin) — never a
    # PATH install. The harness spawns the bundled bus for real runs too, so
    # a test that quietly rode an external nats-server would be testing a
    # binary no user runs, and it failed confusingly ("did not publish a
    # client port") wherever PATH had none. NIF_REPO_ROOT is what the
    # Makefile sets; fall back to the binary beside the test binary, which is
    # var/bin, for a hand-run `nim c -r tests/t_*.nim`.
    var natsBin = getEnv("NIF_REPO_ROOT", "") / "var" / "bin" / "nats-server"
    if not fileExists(natsBin):
      let sibling = getAppDir() / "nats-server"
      if fileExists(sibling):
        natsBin = sibling
    doAssert fileExists(natsBin),
      "missing " & natsBin & " — run `make build` first"
    # the component build understands the harness's --max_payload flag
    args.add(["--max_payload", "8388608"])
    var cmd = "exec " & quoteShell(natsBin)
    for a in args:
      cmd.add(" " & quoteShell(a))
    cmd.add(" >> /tmp/niffler-test-nats.log 2>&1")
    result.prc = startProcess("/bin/sh", args = ["-c", cmd],
      options = {poUsePath})
    for i in 0 ..< 100:
      for path in walkFiles(portsDir / "*.ports"):
        try:
          let ports = parseFile(path)
          if ports{"nats"} != nil and ports{"nats"}.len > 0:
            result.url = ports{"nats"}[0].getStr("")
          if ports{"monitoring"} != nil and ports{"monitoring"}.len > 0:
            result.monitorUrl = ports{"monitoring"}[0].getStr("")
        except CatchableError:
          discard
      if result.url.len > 0 and (not monitoring or result.monitorUrl.len > 0):
        break
      if result.prc.peekExitCode() != -1:
        break
      sleep(20)
    if result.url.len == 0 or (monitoring and result.monitorUrl.len == 0):
      if result.prc.running():
        result.prc.terminate()
      result.prc.close()
      raise newException(IOError, "nats-server did not publish a client port")
  finally:
    removeDir(portsDir)

proc startNats*(): tuple[prc: Process, url: string] =
  ## Let NATS allocate its own loopback port, avoiding bind-close-start races.
  let started = startNatsImpl(false)
  (started.prc, started.url)

proc startNatsMonitoring*(): tuple[prc: Process, url, monitorUrl: string] =
  ## Start an isolated bus with NATS-assigned client and monitoring ports.
  startNatsImpl(true)

proc stopServer*(server: Process, waitMs = 800) =
  ## Terminate a test bus, wait, escalate to SIGKILL, then reap.
  if server == nil:
    return
  if server.running():
    server.terminate()
    let deadline = epochTime() + waitMs.float / 1000.0
    while server.running() and epochTime() < deadline:
      sleep(50)
    if server.running():
      server.kill()
      sleep(50)
  server.close()

proc stopProcess*(process: Process, waitMs = 800) =
  ## Terminate a test component, wait, escalate to SIGKILL, then reap.
  if process == nil:
    return
  if process.running():
    process.terminate()
    let deadline = epochTime() + waitMs.float / 1000.0
    while process.running() and epochTime() < deadline:
      sleep(50)
    if process.running():
      process.kill()
      sleep(50)
  process.close()

proc waitConnect*(url: string, tries = 40): NatsConnection =
  ## Connect with retry; quits the test on failure.
  for i in 0 ..< tries:
    try:
      return connect(url)
    except CatchableError:
      sleep(100)
  raise newException(IOError, "cannot connect to " & url)

proc waitRegisteredOn*(sub: ptr natsSubscription, comp: string,
                       secs = 15): bool =
  ## Watch an already-open reg.publish subscription until `comp` registers.
  ##
  ## Prefer this over `waitRegistered` when the component is started by the
  ## test: a startup announcement can precede a subscription opened after
  ## spawning. Subscribe and flush before spawning to avoid that race.
  let deadline = epochTime() + secs.float
  result = false
  while epochTime() < deadline:
    var msg: ptr natsMsg
    let r = natsSubscription_NextMsg(addr msg, sub, 200)
    if r == NATS_OK:
      let data = $natsMsg_GetData(msg)
      natsMsg_Destroy(msg)
      if data.contains("\"" & comp & "\""):
        result = true
        break

proc waitRegistered*(nc: NatsConnection, comp: string, secs = 15): bool =
  ## Watch future reg.publish announcements; earlier ones are not replayed.
  ## To observe startup reliably, subscribe and flush before spawning, then
  ## use `waitRegisteredOn`.
  var sub: ptr natsSubscription
  let st = natsConnection_SubscribeSync(addr sub, nc.conn, "reg.publish".cstring)
  if not checkStatus(st):
    fail("subscribe reg.publish: " & getErrorString(st))
    return false
  result = waitRegisteredOn(sub, comp, secs)
  natsSubscription_Destroy(sub)

proc callAsSession*(nc: NatsConnection, comp, tool: string, args: JsonNode,
                    session: string, timeoutMs = 15_000): JsonNode =
  ## Call a tool AS the given conversation. Core injects `__session.session`
  ## for `x-harness sessionId: true` tools (overwriting anything a caller
  ## sends); a test has no runner, so it reproduces that injection exactly.
  ## Going through the real path is the point: the component must read
  ## `c.sessionContext`, never a tool argument.
  var withSession = args
  withSession["__session"] = %*{"session": session}
  let data = callEnvelope(tool, withSession).encode()
  var msg: ptr natsMsg
  let st = natsConnection_Request(addr msg, nc.conn,
                                  ("svc." & comp & ".call").cstring,
                                  data.cstring, data.len.cint,
                                  timeoutMs.int64)
  if st == NATS_TIMEOUT:
    return %*{"error": "timeout"}
  if not checkStatus(st):
    return %*{"error": "nats " & $st}
  let r = decode($natsMsg_GetData(msg))
  natsMsg_Destroy(msg)
  if r.kind == ekError:
    return %*{"error": r.error{"message"}.getStr("component error")}
  r.args

proc callWithCaller*(nc: NatsConnection, comp, tool: string, args: JsonNode,
                     caller: string, timeoutMs = 10_000): JsonNode =
  ## `call` with an explicit envelope `caller` — the component name a client
  ## puts on its calls. Needed by anything whose behaviour depends on WHO is
  ## calling (a policy control that trusts a registered interactive client and
  ## asks a human for everyone else).
  let data = callEnvelope(tool, args, caller).encode()
  var msg: ptr natsMsg
  let st = natsConnection_Request(addr msg, nc.conn,
                                  ("svc." & comp & ".call").cstring,
                                  data.cstring, data.len.cint,
                                  timeoutMs.int64)
  if st == NATS_TIMEOUT:
    return %*{"error": "timeout"}
  if not checkStatus(st):
    return %*{"error": "nats " & $st}
  let r = decode($natsMsg_GetData(msg))
  natsMsg_Destroy(msg)
  if r.kind == ekError:
    return %*{"error": r.error{"message"}.getStr("component error")}
  r.args

proc registerFakeClient*(nc: NatsConnection, name: string) =
  ## Register as an INTERACTIVE FRONTEND (reg.publish "client": true), the way
  ## the TUI and the cli driver do. Core treats a call whose `caller` is a live
  ## client as a human at a terminal — that is what lets a policy control
  ## (a root grant) apply directly instead of asking for approval.
  nc.publish("reg.publish", $(%*{"name": name, "version": "0.0.0-test",
                                 "pid": getCurrentProcessId(),
                                 "tools": newJArray(), "client": true}))

proc call*(nc: NatsConnection, comp, tool: string, args: JsonNode,
           timeoutMs = 10_000): JsonNode =
  ## Request/reply envelope call; returns the result args, or an
  ## {"error": ...} object on failure.
  let data = callEnvelope(tool, args).encode()
  var msg: ptr natsMsg
  let st = natsConnection_Request(addr msg, nc.conn,
                                  ("svc." & comp & ".call").cstring,
                                  data.cstring, data.len.cint,
                                  timeoutMs.int64)
  if st == NATS_TIMEOUT:
    return %*{"error": "timeout"}
  if not checkStatus(st):
    return %*{"error": "nats " & $st}
  let r = decode($natsMsg_GetData(msg))
  natsMsg_Destroy(msg)
  if r.kind == ekError:
    return %*{"error": r.error{"message"}.getStr("component error")}
  return r.args

# --------------------------------------------------------------------------
# processes

proc waitCoreUp*(nc: NatsConnection, secs = 20): bool =
  ## Wait until CORE answers a call, before any test dispatches a real one.
  ##
  ## Waiting for a COMPONENT to register is not the same thing: component
  ## registration goes through core, but it does not prove core has finished
  ## subscribing to `svc.core.call`. A test whose readiness probe talks to
  ## `models` or `provider` and then calls `core session` is racing that
  ## subscription, and loses it under a loaded pool — the call fails with
  ## NATS_NO_RESPONDERS (`nats 23`), which reads like a broken feature rather
  ## than a race (t_attachments, t_llm_modelpin, t_provider_pin all hit it).
  ##
  ## Ask core itself, through the same subject a session turn uses.
  for _ in 0 ..< secs * 10:
    let r = call(nc, "core", "catalog", %*{"op": "list"}, 3_000)
    if r{"error"} == nil and r{"tools"} != nil:
      return true
    sleep(100)
  false

proc startComponent*(bin: string, url: string, root = "",
                     extra: openArray[(string, string)] = [],
                     args: openArray[string] = [],
                     logFile = ""): Process =
  ## Start a component (or core) with the standard NIF_* env. The
  ## environment REPLACES the inherited one (osproc), so seed it from the
  ## current env first — components spawn subprocesses (bash, nim, go,
  ## git) that need PATH etc.
  ## logFile: redirect stdout+stderr to a file (default: inherited streams).
  let root2 = if root.len > 0: root else: getEnv("NIF_ROOT", getAppDir().parentDir())
  var env = newStringTable(modeCaseSensitive)
  for (k, v) in envPairs():
    env[k] = v
  env["NIF_ROOT"] = root2
  # An EMPTY url means "this core owns its bus". osproc processes inherit the
  # parent's environment, so writing "" would leave the launching shell's real
  # NIF_NATS_URL in place for os getEnv (empty reads as unset) — a test run
  # from inside a harness would then attach to the developer's live bus instead
  # of spawning its own, and every call would go somewhere else. Delete it.
  if url.len == 0:
    env.del("NIF_NATS_URL")
  else:
    env["NIF_NATS_URL"] = url
  env["NIF_NATS_SPAWN"] = "0"
  # A test core is never UI-autostarted. Without this, running the suite
  # from inside a harness-spawned shell inherits NIF_AUTOSTART=1 and every
  # test core self-terminates after the boot grace — mid-suite, at
  # whatever check happens to land at second ~60.
  env["NIF_AUTOSTART"] = ""
  # A test sandbox is created BY this suite (its manifest and binaries are
  # ours), so it is trusted by construction — the boot trust gate
  # (core/niffler.nim HomeTrust) would otherwise strip every non-bootstrap
  # component from every test root. Mirrors the NIF_AUTOSTART scrub above;
  # t_core's own trust-gate block overrides it explicitly.
  env["NIF_TRUST"] = "always"
  env["NIF_MODELS_OFFLINE"] = "1"
  env["NIF_MODELS_CACHE_DIR"] = root2 / "var" / "models"
  env["NIF_LOGFILE_DIR"] = root2 / "var" / "logs"
  env["NIF_OBSERVE_CAPTURE_DIR"] = root2 / "var" / "captures"
  env["XDG_CONFIG_HOME"] = root2 / "var" / "xdg-config"
  env["XDG_CACHE_HOME"] = root2 / "var" / "xdg-cache"
  # Hermetic LLM credentials: the suite assumes no NIF_OPENAI_* in the test
  # env (t_provider's lifecycle checks assert the environment fallback is
  # ABSENT), but a developer shell — or a harness-spawned bash with the
  # repo's .env exported — carries them. Scrub before `extra` so a test
  # that deliberately sets its own credentials (compaction_live_smoke)
  # still wins.
  for k in ["NIF_OPENAI_API_KEY", "NIF_OPENAI_BASE_URL", "NIF_OPENAI_MODEL",
            "NIF_OPENAI_PROVIDER", "NIF_OPENAI_CONTEXT", "NIF_LLM_PROVIDERS"]:
    env[k] = ""
  # Same hazard, session side: `bash` on a SESSION-DISPATCHED call injects
  # NIF_SESSION_ID/NIF_MODEL/NIF_PROVIDER/NIF_REASONING_LEVEL from the runner's
  # resolved turn context (components/bash/main.nim:provenanceVars), and a
  # direct bus call must inject none of them (t_bash asserts exactly that). A
  # suite run from inside a harness session — a real case, since the agent's own
  # bash calls carry these — inherits them, and the child command inherits this
  # process's environment, so the "direct call gets no ambient session" check
  # read the harness's own values and failed on a correct component. Scrub
  # before `extra`, like the credentials above.
  for k in ["NIF_SESSION_ID", "NIF_MODEL", "NIF_PROVIDER",
            "NIF_REASONING_LEVEL"]:
    env[k] = ""
  # Same hazard, approval side: a resident instance (scripts/server.sh) exports
  # NIF_APPROVALS_DEFAULT=auto, and a harness-spawned shell inherits it. A test
  # that asserts the GATE refuses (t_core's "spawn denied without human",
  # t_discover's "invoke preserves target policy") would then see a grant it
  # never asked for and fail against correct behaviour. The gate must start
  # from its defaults unless the test sets the knob itself, so scrub before
  # `extra` — that ordering lets a test opt in deliberately.
  env["NIF_APPROVALS_DEFAULT"] = ""
  for (k, v) in extra:
    env[k] = v
  if logFile.len > 0:
    createDir(logFile.parentDir())
    # exec replaces bash, so the Process handle still tracks the component.
    # Args must ride along in the command string — startProcess's args only
    # reach the bash process itself, not the exec'd binary.
    var cmd = "exec " & quoteShell(bin)
    for a in args:
      cmd.add(" " & quoteShell(a))
    cmd.add(" > " & quoteShell(logFile) & " 2>&1")
    result = startProcess("bash", workingDir = root2, args = ["-c", cmd],
                          env = env, options = {poUsePath})
  else:
    result = startProcess(bin, workingDir = root2, args = @args, env = env,
                          options = {poUsePath})

proc runCli*(cliBin, url: string, args: openArray[string],
             timeoutMs = 60_000, root = ""): tuple[code: int, output: string] =
  ## Run var/bin/cli against a bus; returns exit code + combined output.
  let root2 = if root.len > 0: root else: getEnv("NIF_ROOT", getAppDir().parentDir())
  var env = newStringTable(modeCaseSensitive)
  for (k, v) in envPairs():
    env[k] = v
  env["NIF_ROOT"] = root2
  env["NIF_NATS_URL"] = url
  let p = startProcess(cliBin, args = @args, env = env,
                       options = {poUsePath, poStdErrToStdOut})
  # osproc's waitForExit(timeout) SIGKILLs the child itself and returns a
  # signal-derived code rather than -1 — poll peekExitCode and own the kill
  # (exit code 124 on timeout), like the builder's runCmd.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  result.code = -1
  while epochTime() < deadline:
    result.code = p.peekExitCode()
    if result.code != -1: break
    sleep(50)
  if result.code == -1:
    p.terminate()
    sleep(200)
    if p.running(): p.kill()
    result.code = 124
  result.output = p.outputStream.readAll()
  p.close()

proc drain*(nc: NatsConnection) =
  let env = Envelope(v: 1, id: newId(), kind: ekEvent, payload: newJObject())
  nc.publish("ev.sys.drain", env.encode())

proc processExists*(pattern: string): bool =
  ## True when a live process whose full command line matches `pattern`
  ## exists (pgrep -f). Used to prove cancellation/timeout kills the whole
  ## command tree instead of orphaning grandchildren.
  ## startProcess (not execCmdEx): a shell wrapper would put the pattern in
  ## its own cmdline and pgrep would match that shell.
  let p = startProcess("pgrep", args = ["-f", pattern],
                       options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  waitForExit(p, 5000) == 0

proc tempRoot*(tag: string): string =
  ## A unique scratch NIF_ROOT safe across agents and stale PID reuse.
  result = createTempDir("niffler-test-" & tag & "-", "")
  createDir(result / "var")

type TestSandbox* = object
  ## An immutable binary snapshot plus a writable, test-local NIF_ROOT.
  repoRoot*: string
  root*: string

proc resolveStoreBin*(root: string): string =
  ## The store binary the tests should exercise: NIF_STORE_BIN (an explicit
  ## binary path) wins, else NIF_STORE_BACKEND resolution mirroring core,
  ## else the shipped default engine (sqlite). Keeps `make test-store`
  ## testing the DEFAULT engine instead of a hardcoded old one.
  let override = getEnv("NIF_STORE_BIN", "")
  if override.len > 0:
    return (if override.isAbsolute(): override else: root / override)
  let requested = getEnv("NIF_STORE_BACKEND", "")
  let name = case requested
    of "tidb": "store-tidb"
    else: "store-sqlite"  # "", "sqlite", or anything else that boots
  result = root / "var" / "bin" / name

proc sandboxBin*(sandbox: TestSandbox, name: string): string =
  sandbox.root / "var" / "bin" / name

proc fixtureBin*(sandbox: TestSandbox, name: string, source: string,
                 prebuiltName = ""): string =
  ## Path of a test-only fixture binary inside the sandbox, compiled by
  ## `make test-server` once into `var/bin/<prebuiltName>` (defaults to
  ## `name`) and copied per sandbox.
  ##
  ## Compiling per sandbox made every pooled run start a dozen concurrent
  ## `nim c` processes, each with a cold cache; under load those died without
  ## emitting any compiler output, so the failure read as "component failed to
  ## compile" and cost a full gate run (issue #108 — deterministic in CI, at
  ## jobs=4). Pass `prebuiltName` when the sandbox name differs from the
  ## shipped name: t_compaction replaces the sandbox's `llm` with the mock,
  ## and `var/bin/llm` is the real component.
  ##
  ## The compile stays as a fallback for a hand-invoked single test, and now
  ## captures the compiler's output and reports its exit status, so a genuine
  ## compile error is diagnosable instead of being guessed at.
  let prebuilt = sandbox.repoRoot / "var" / "bin" /
                 (if prebuiltName.len > 0: prebuiltName else: name)
  result = sandbox.sandboxBin(name)
  createDir(sandbox.root / "var" / "bin")
  if fileExists(prebuilt):
    copyFileWithPermissions(prebuilt, result)
    return
  let log = sandbox.root / "var" / "test-logs" / (name & ".compile.log")
  createDir(log.parentDir())
  let cmd = "nim c --hints:off --warnings:off --path:" &
            quoteShell(sandbox.repoRoot / "sdk") & " -o:" & quoteShell(result) &
            " " & quoteShell(source) & " > " & quoteShell(log) & " 2>&1"
  let p = startProcess("/bin/sh", args = ["-c", cmd], options = {poUsePath})
  defer: p.close()
  let code = p.waitForExit(fixtureCompileTimeoutMs)
  if code != 0:
    let output = if fileExists(log): readFile(log) else: "(no compiler output)"
    fail("fixture " & name & " failed to compile (exit " & $code &
         "); compiler output in " & log & ":\n" & output)
    return sandbox.sandboxBin(name)

proc sandboxStoreBin*(sandbox: TestSandbox): string =
  ## The store binary the sandbox core will actually boot, mirroring core's
  ## NIF_STORE_BACKEND resolution (sqlite by default, tidb on request — the
  ## Nim/bitbarrel engine was removed in 0.4.0). A test that starts the store
  ## directly to seed or inspect records MUST use this: starting some other
  ## engine's binary writes to a different database than the harness reads,
  ## which looks exactly like a lost record.
  let requested = getEnv("NIF_STORE_BACKEND", "")
  let wanted = case requested
    of "tidb": "store-tidb"
    else: "store-sqlite"
  return sandbox.sandboxBin(wanted)

proc newCoreSandbox*(tag: string,
                     components: openArray[string]): TestSandbox =
  ## Create a minimal full-core root. Shipped binaries are copied rather than
  ## linked so a concurrent repository build cannot alter a running test.
  result.repoRoot = getEnv("NIF_REPO_ROOT",
    getEnv("NIF_ROOT", getAppDir().parentDir()))
  result.root = tempRoot(tag)
  createDir(result.root / "var" / "bin")
  createDir(result.root / "var" / "build")
  createDir(result.root / "var" / "nimcache")
  createSymlink(result.repoRoot / "sdk", result.root / "sdk")
  writeFile(result.root / "config.nims",
    readFile(result.repoRoot / "config.nims") &
    "\n# Keep agent-built component caches inside this test sandbox.\n" &
    "switch(\"nimcache\", thisDir() / \"var\" / \"nimcache\")\n")
  copyFile(result.repoRoot / "niffler.nimble", result.root / "niffler.nimble")

  var manifest = "components:\n"
  for name in components:
    # The store registers as component "store" whichever engine backs it: the
    # manifest names the default engine's binary and core resolves it through
    # NIF_STORE_BACKEND (sqlite default | tidb). There is no Nim/bitbarrel
    # engine to fall back to any more (removed in 0.4.0).
    let binaryName = if name == "store": "store-sqlite" else: name
    manifest.add("  - name: " & name & "\n")
    manifest.add("    binary: var/bin/" & binaryName & "\n")
    manifest.add("    autostart: true\n")
    manifest.add("    required: true\n")
    manifest.add("    restart: on-failure\n\n")
    copyFileWithPermissions(result.repoRoot / "var" / "bin" / binaryName,
                            result.sandboxBin(binaryName))
    # Copy every store engine the repo built, so a sandbox can exercise
    # whichever one NIF_STORE_BACKEND selects in the test's environment.
    if name == "store":
      let tidb = result.repoRoot / "var" / "bin" / "store-tidb"
      if fileExists(tidb):
        copyFileWithPermissions(tidb, result.sandboxBin("store-tidb"))
  writeFile(result.root / "manifest.yaml", manifest)
  for name in ["niffler", "session", "cli", "nats-server"]:
    copyFileWithPermissions(result.repoRoot / "var" / "bin" / name,
                            result.sandboxBin(name))
