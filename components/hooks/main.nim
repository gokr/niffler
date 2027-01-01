## hooks component — run shell commands when selected bus events fire
## (CodeWhale borrow, docs/research/CODEWHALE.md; user-facing docs:
## docs/MANUAL.md, "Hooks" — observe-only subset). A hook is a plain
## process: the event payload arrives as
## JSON on stdin, timeout enforced, failures logged to stderr and never
## fatal — hooks must never break the harness.
##
## This file also carries the STEERING half (issue #146): the same component
## declares an operator policy of `preToolUse` hooks that core asks once per
## dispatch, and whose verdicts are folded `deny > ask > allow`:
##
##   NIF_HOOKS_POLICY        path to a JSON policy file (unset = no gate)
##
## A hook entry is {id, event: "preToolUse", match, action, reason, strict,
## timeoutMs, command?}. `match` narrows by tool/effect/command/paths/args;
## `action` is the verdict when there is no command, and with `command` the
## hook runs as a shell process that receives the call payload on stdin and
## prints `{"verdict":"deny|ask|allow","reason":"..."}`. A `strict` hook
## that fails or times out FAILS CLOSED; a non-strict one fails open.
##
## The verdict is a VETO, never a grant: core still re-validates the schema and
## still asks its own approval gate afterwards. Execution lives here; the
## enforcement point (and the single enforcer) stays in core dispatch.
##
## Configuration (env, read at boot — config changes are core.kill +
## core.spawn, the harness's hot-change idiom):
##   NIF_HOOKS_EVENTS      comma-separated subjects to watch, default
##                         "ev.session.*.turn" (one per finished user turn,
##                         any conversation). Wildcards follow NATS: '*' is
##                         one token, a trailing '>' is the rest, so
##                         ev.session.*.toolcall works too.
##   NIF_HOOKS_<SUBJECT>   the command to run for that subject, dots and
##                         wildcards mapped to underscores ('*.' and '>.'
##                         collapse, so the default still reads
##                         NIF_HOOKS_EV_SESSION_TURN):
##                         ev.session.*.turn → NIF_HOOKS_EV_SESSION_TURN
##                         ev.log.>           → NIF_HOOKS_EV_LOG_
##   NIF_HOOKS_TIMEOUT_MS  per-hook timeout, default 10000, max 60000.
##
## The hook command runs through `sh -c` (operator-provided, same trust
## level as the harness itself); the decoded event payload is piped to the
## command's stdin as pretty JSON — never interpolated into the command
## line. Worked examples (desktop notification, sound, email, webhook)
## live in components/hooks/README.md.

import std/[envvars, json, os, osproc, sequtils, strutils, times]
import niffler/sdk
import policy
  # re-exports sdk/procutil: runCmd (temp-file capture, timeout kill)

const maxPayloadBytes = 256_000
  ## payload cap: an event payload is a summary, not a transcript.

proc hookEnvFor(subject: string): string =
  ## ev.session.*.turn → NIF_HOOKS_EV_SESSION_TURN ('*.' collapses, so the
  ## per-session event namespace keeps its canonical env name);
  ## ev.log.> → NIF_HOOKS_EV_LOG_ (trailing wildcards collapse to '_').
  "NIF_HOOKS_" & subject.toUpperAscii().multiReplace(("*.", ""),
                                                      (">.", ""),
                                                      (".", "_"),
                                                      ("*", "_"),
                                                      (">", "_"))

var hookCounter = 0
  ## Payload temp files are serialized (single-threaded SDK poll loop), so
  ## a plain counter keeps names unique across hook runs.

const firedRing = 256
  ## Recently fired (envelope id, command) pairs kept for dedup — a message
  ## matching TWO tap bindings (one message, multiple deliveries) must run
  ## the same first-match command ONCE (A664: the SDK dispatches per
  ## binding). Bounded ring; serialized poll loop = no races.

var firedRingSeq: seq[string] = @[]

proc alreadyFired(envelopeId, command: string): bool =
  ## True when this (message, command) pair already ran a hook. The
  ## envelope id is unique per message; a garbage delivery (decode falls
  ## back to a fresh id) may miss the ring — dedup is best-effort
  ## transport hygiene, never correctness (a replayed event SHOULD run).
  let key = envelopeId & ":" & command
  if key in firedRingSeq: return true
  firedRingSeq.add(key)
  if firedRingSeq.len > firedRing:
    firedRingSeq.delete(0 .. firedRingSeq.len - firedRing - 1)
  return false

type
  Hook = tuple[subject, command: string]

proc matchHook(hooks: seq[Hook], subject: string): string =
  ## First matching spec wins, with NATS wildcard semantics: '*' matches
  ## exactly one token, a trailing '>' matches the rest
  ## (ev.session.*.turn = every conversation's turn, ev.log.> = all log
  ## events). A spec is therefore also a valid NATS subscription pattern.
  let tokens = subject.split('.')
  for (s, cmd) in hooks:
    if s == subject: return cmd
    let pattern = s.split('.')
    var ok = true
    for i, tok in pattern:
      if i >= tokens.len:
        ok = false
        break
      if tok == ">":
        # '>' consumes the remainder; terminal by construction
        if i == pattern.high: break
        ok = false
        break
      if tok == "*": continue
      if tok != tokens[i]:
        ok = false
        break
    if ok and (pattern.len == tokens.len or pattern[^1] == ">"):
      return cmd
  return ""

proc runHook(command, subject, payload: string, timeoutMs: int) =
  var body = payload
  var envelopeId = ""
  try:
    let env = decode(payload)
    envelopeId = env.id
    if env.payload != nil:
      body = env.payload.pretty
  except CatchableError:
    discard  # not an envelope — pass raw bytes through
  if alreadyFired(envelopeId, command):
    stderr.writeLine("hooks: duplicate delivery on " & subject &
                     " (message matches multiple specs) — fired once")
    return
  if body.len > maxPayloadBytes:
    body = body[0 ..< maxPayloadBytes] & "\n...[truncated]"
  # The command comes from the operator's own env (same trust level as
  # the harness itself); the payload travels through a temp file piped
  # to stdin by the subshell — never interpolated into the command line.
  # sdk/procutil.runCmd captures output through a temp file (pipes
  # deadlock chatty children) and owns the timeout kill (exit 124).
  inc hookCounter
  let payloadPath = getTempDir() /
    ("niffler-hook-" & $getCurrentProcessId() & "-" & $hookCounter & ".json")
  try:
    writeFile(payloadPath, body)
    let wrapped = "cat " & quoteShell(payloadPath) & " | " & command
    let r = runCmd(wrapped, timeoutMs)
    if r.code != 0:
      stderr.writeLine("hooks: exit " & $r.code & " on " & subject &
                       (if r.output.strip.len > 0: "\n" & r.output.strip else: ""))
  except CatchableError as e:
    stderr.writeLine("hooks: failed on " & subject & ": " & e.msg)
  finally:
    try: removeFile(payloadPath)
    except CatchableError: discard


proc policyPath(): string =
  getEnv("NIF_HOOKS_POLICY", "").strip()

proc loadPolicy(path: string): tuple[hooks: seq[HookPolicy], err: string] =
  ## A policy that cannot be read is a CONFIG ERROR, not an open gate: the
  ## caller keeps the error and reports it, while dispatch treats the gate as
  ## failing closed for strict hooks. Silence here would look exactly like a
  ## working policy that allows everything.
  result.hooks = @[]
  result.err = ""
  if path.len == 0: return
  if not fileExists(path):
    result.err = "policy file not found: " & path
    return
  try:
    let node = parseJson(readFile(path))
    result.hooks = parsePolicy(node)
    if result.hooks.len == 0:
      result.err = "policy has no hooks: " & path
  except CatchableError as e:
    result.err = "policy invalid: " & e.msg

proc hookPayload(call: HookCall): JsonNode =
  ## The call as a hook sees it. Arguments are passed through (they are what a
  ## policy matches on) and the canonical write paths are named separately so a
  ## hook need not re-derive them from the argument shapes.
  %*{"version": 1, "event": "preToolUse", "tool": call.tool,
     "component": call.component, "effect": call.effect,
     "args": (if call.args == nil: newJObject() else: call.args),
     "writes": call.writes, "sessionId": call.session,
     "turnId": call.turnId, "callId": call.callId,
     "ts": epochTime()}

proc parseHookVerdict(output, hookId, action: string): HookOutcome =
  ## A command hook's stdout. The verdict must be a JSON object; anything else
  ## is a failure, because a shell script that prints prose must not be read as
  ## a decision.
  result.id = hookId
  result.ranProcess = true
  result.ok = false
  var node: JsonNode
  try:
    node = parseJson(output.strip())
  except CatchableError:
    result.error = "hook output is not JSON"
    return
  if node.kind != JObject:
    result.error = "hook output is not an object"
    return
  let v = node{"verdict"}.getStr("")
  case v
  of "deny": result.verdict = hvDeny
  of "ask": result.verdict = hvAsk
  of "allow": result.verdict = hvAllow
  else:
    result.error = "hook verdict must be deny|ask|allow"
    return
  result.reason = truncateReason(node{"reason"}.getStr(""))
  result.ok = true

proc runPolicyHook(p: HookPolicy; call: HookCall; fallbackTimeoutMs: int;
                   defaultStrict: bool): HookOutcome =
  ## Execute one matching hook: a static action, or a shell process.
  if p.command.len == 0:
    return staticOutcome(p, call)
  result.id = p.id
  result.matched = true
  result.strict = p.strict
  result.ranProcess = true
  let timeoutMs = if p.timeoutMs > 0:
                    clamp(p.timeoutMs, 100, 60_000)
                  else:
                    fallbackTimeoutMs
  let payload = $hookPayload(call)
  inc hookCounter
  let payloadPath = getTempDir() /
    ("niffler-hook-pre-" & $getCurrentProcessId() & "-" & $hookCounter & ".json")
  let t0 = epochTime()
  try:
    writeFile(payloadPath, payload)
    let r = runCmd("cat " & quoteShell(payloadPath) & " | " & p.command,
                   timeoutMs)
    result.durationMs = int((epochTime() - t0) * 1000)
    if r.code != 0:
      result.error = "hook exited " & $r.code &
        (if r.output.len > 0: ": " & truncateReason(r.output.strip(), 400) else: "")
      return
    result = parseHookVerdict(r.output, p.id, p.command)
    result.durationMs = int((epochTime() - t0) * 1000)
  except CatchableError as e:
    result.error = e.msg
  finally:
    try: removeFile(payloadPath)
    except CatchableError: discard
  if result.error.len == 0: result.ok = true

var gPolicyHooks: seq[HookPolicy] = @[]
  ## Component-local policy (single-threaded SDK pump, so no lock): loaded at
  ## boot from NIF_HOOKS_POLICY and read by the preflight handler.
var gPolicyErr = ""
var gHookTimeoutMs = 10_000

proc preflightHandler(c: Component, a: JsonNode): JsonNode =
  ## Core's dispatch gate asks this once per tool call. It never grants:
  ## "allow" means "let the call reach core's own approval gate".
  var writePaths: seq[string] = @[]
  if a{"writes"} != nil and a{"writes"}.kind == JArray:
    for x in a{"writes"}:
      writePaths.add x.getStr("")
  let call = HookCall(
    tool: a{"tool"}.getStr(""),
    component: a{"component"}.getStr(""),
    effect: a{"effect"}.getStr(""),
    args: (if a{"args"} == nil: newJObject() else: a{"args"}),
    writes: writePaths,
    session: a{"session"}.getStr(""),
    turnId: a{"turnId"}.getStr(""),
    callId: a{"callId"}.getStr(""))
  var executed: seq[HookOutcome] = @[]
  for p in matchingHooks(gPolicyHooks, call):
    executed.add runPolicyHook(p, call, gHookTimeoutMs,
                               defaultStrict = p.strict)
  let outcomes = evaluateStaticHooks(gPolicyHooks, call, executed)
  let (verdict, reason, hookId) = foldVerdicts(outcomes)
  var hookViews = newJArray()
  for o in outcomes:
    hookViews.add verdictToJson(o)
    # Append-only audit, NEVER the frozen prefix (issue #146, OPENHANDS §3.5):
    # one event per evaluated hook, including a hook that did not match, so
    # "why did this call wait?" is answerable from the log alone.
    c.emit("ev.hook.execution", %*{"hookId": o.id, "event": "preToolUse",
      "tool": call.tool, "component": call.component,
      "sessionId": call.session, "turnId": call.turnId,
      "callId": call.callId, "matched": o.matched,
      "verdict": $o.verdict, "reason": o.reason, "ok": o.ok,
      "ranProcess": o.ranProcess, "strict": o.strict,
      "durationMs": o.durationMs, "ts": epochTime()})
  var reply = %*{"verdict": $verdict, "reason": truncateReason(reason),
                 "hookId": hookId, "hooks": hookViews,
                 "evaluated": outcomes.len,
                 "policyLoaded": gPolicyHooks.len,
                 "policyError": gPolicyErr}
  if gPolicyErr.len > 0:
    reply["policyError"] = %gPolicyErr
  reply

proc main() =
  let comp = newComponent("hooks", "0.1.0", "Run operator shell commands when selected bus events fire (JSON on stdin).")
  loadDotEnv(harnessRoot() / ".env")

  let timeoutMs = block:
    try:
      clamp(parseInt(getEnv("NIF_HOOKS_TIMEOUT_MS", "10000")), 100, 60_000)
    except CatchableError:
      10_000

  gHookTimeoutMs = timeoutMs
  let (loadedPolicy, policyErr) = loadPolicy(policyPath())
  gPolicyHooks = loadedPolicy
  gPolicyErr = policyErr
  if policyErr.len > 0:
    echo "hooks: " & policyErr
  elif gPolicyHooks.len > 0:
    echo "hooks: " & $gPolicyHooks.len & " preToolUse polic" &
         (if gPolicyHooks.len == 1: "y" else: "ies") & " loaded"

  var hooks: seq[Hook] = @[]
  for subject in getEnv("NIF_HOOKS_EVENTS", "ev.session.*.turn").split(','):
    let s = subject.strip()
    if s.len == 0: continue
    let cmd = getEnv(hookEnvFor(s))
    if cmd.len > 0:
      hooks.add((s, cmd))

  if hooks.len == 0:
    echo "hooks: no hooks configured (set NIF_HOOKS_<EVENT>, see " &
         "components/hooks/README.md) — watching nothing, staying up"
  else:
    for (s, _) in hooks:
      echo "hooks: watching " & s

  if hooks.len > 0:
    let subjects = hooks.mapIt(it.subject)
    discard comp.tap("ev.session.>", proc(c: Component, subject: string,
                                          data: string) =
      # Single tap on the session namespace plus per-spec direct matches:
      # env-configured subjects outside ev.session.* (e.g. ev.log.>) get
      # their own tap below; matching is by spec, the tap is just transport.
      let cmd = matchHook(hooks, subject)
      if cmd.len > 0:
        runHook(cmd, subject, data, timeoutMs))
    for s in subjects:
      if not s.startsWith("ev.session."):
        let cmd = matchHook(hooks, s)
        discard comp.tap(s, proc(c: Component, subject: string,
                                 data: string) =
          # The tap pattern already narrows; still match in case the spec
          # used a wider wildcard than the tap (e.g. spec ev.log.>).
          let chosen = matchHook(hooks, subject)
          if chosen.len > 0:
            runHook(chosen, subject, data, timeoutMs))

  # --- steering: the dispatch gate's preflight ---------------------------
  # One request/reply, asked by core before a call executes. It is hidden from
  # the model (the gate asks, never the model), and it is the ONLY steering
  # surface: the observe-only taps above remain exactly as they were.
  # Register the preflight tool ONLY when there is a policy (or a policy
  # ERROR). With no policy configured the tool does not exist, so core's gate
  # finds nothing in the catalog and returns before any bus call: the
  # no-config path is not merely fast, it is absent — no probe, no timeout,
  # exactly the "unchanged dispatch" the acceptance criteria require.
  if gPolicyHooks.len > 0 or gPolicyErr.len > 0:
    let preflightProps = %*{
        "tool": {"type": "string",
                 "description": "The tool about to be dispatched"},
        "component": {"type": "string", "description": "Component that owns it"},
        "effect": {"type": "string", "description": "read or write"},
        "args": {"type": "object", "description": "Resolved call arguments"},
        "writes": {"type": "array", "items": {"type": "string"},
                   "description": "Workspace paths the call will change"},
        "session": {"type": "string"},
        "turnId": {"type": "string"},
        "callId": {"type": "string"}}
    let preflightSchema = toolSchema(preflightProps, @["tool"],
      "Harness machinery: the policy verdict for a call that is ABOUT to run. " &
      "Core's dispatch gate asks this once per dispatch and folds the answer " &
      "with its own approval. deny blocks; ask routes to the human; allow lets " &
      "the call proceed to the gate. This can never grant anything — it can " &
      "only veto or defer. A strict hook that times out or fails returns deny; " &
      "a non-strict one returns allow.")
    # Low-level registration, not the `comp.tool:` macro: the macro only takes
    # a proc definition, and this handler is a closure-free top-level proc by
    # design (all policy state is component-local in the pump's single thread).
    #
    # `strict` is advertised so the GATE knows the posture when it cannot ask
    # the component at all (a crash between dispatches): a gate that declared
    # strict hooks must fail closed, because otherwise killing the policy
    # component would be a way to disable it. A policy that will not parse is
    # strict for the same reason — unreadable policy must never become
    # "allow all".
    var anyStrict = gPolicyErr.len > 0
    for p in gPolicyHooks:
      if p.strict: anyStrict = true
    # `writes` is what a policy's `paths` globs match, so the gate passes them
    # along (core computes them for the request); the schema declares the
    # array so a client can see the shape.
    discard comp.tool("hooks_preflight", preflightSchema,
                      preflightHandler,
                      %*{"hidden": true, "runner": true, "effect": "read",
                         "replay": "safe", "timeoutMs": 15000,
                         "strict": anyStrict})

  # Self test (docs/WIRE.md): quick validates the env configuration without
  # running anything; deep executes the hook CONTRACT once through the real
  # pipe path (the temp-file stdin hand-off runHook uses) with a benign
  # command — proving the transport, not the operator's command.
  discard comp.selfTest(proc(c: Component, args: JsonNode): JsonNode =
    let deep = args{"deep"}.getBool(false)
    let t0 = epochTime()
    var checks = newJArray()
    var allOk = true

    proc check(name: string, ok: bool, detail: string) =
      if not ok: allOk = false
      checks.add(%*{"name": name, "ok": ok, "detail": detail,
                    "ms": int((epochTime() - t0) * 1000)})

    block quick:
      check("hooks configured", hooks.len > 0,
            (if hooks.len > 0: $hooks.len & " spec(s) (off-by-default component)"
             else: "no NIF_HOOKS_<EVENT> set — watching nothing, staying up"))
      check("timeout clamp bounded",
            timeoutMs >= 100 and timeoutMs <= 60_000,
            "NIF_HOOKS_TIMEOUT_MS=" & $timeoutMs)

    if deep:
      # The contract: JSON payload on stdin through the temp-file pipe —
      # exactly the construction runHook uses (cat <tempfile> | command). A
      # jq roundtrip proves the pipe end-to-end without touching the
      # operator's configured command.
      let probe = %*{"level": "info", "msg": "niffler-hooks-selftest"}
      inc hookCounter
      let payloadPath = getTempDir() /
        ("niffler-hook-selftest-" & $getCurrentProcessId() & "-" &
         $hookCounter & ".json")
      try:
        writeFile(payloadPath, $probe)
        let r = runCmd("cat " & quoteShell(payloadPath) & " | jq -r .msg",
                       5_000)
        check("deep pipe roundtrip", r.code == 0 and
              r.output.strip() == probe{"msg"}.getStr(""),
              (if r.code == 0: "payload arrived unwrapped on stdin"
               else: "exit " & $r.code & ": " & r.output.strip()))
      except CatchableError as e:
        check("deep pipe roundtrip", false, e.msg)
      finally:
        try: removeFile(payloadPath)
        except CatchableError: discard

    return %*{"ok": allOk,
              "summary": (if allOk: "hooks contract ok" else: "hooks contract FAILED"),
              "checks": checks})

  comp.run()

when isMainModule:
  main()
