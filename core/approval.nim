## Approval interceptor — the human gate for x-harness.approval.
##
## Tools whose schema carries x-harness.approval: "always" (bash, builder,
## core.spawn/kill/remove) are held here until a human says yes:
## - terminal harness (tty): a y/N prompt on stdin with the call details
## - interactive clients: the request is routed to the component that drove
##   the current turn (svc.approval.<name>.request, derived from the call
##   envelope's self-declared caller — core never hardcodes component names).
##   The driver answers on ev.approval.reply: {id, ack: true} when it takes
##   responsibility (modal shown), then {id, ok} with the decision. When the
##   driver does not ack (crashed, or not interactive) the request is
##   rebroadcast on ev.approval.request {fallback: true} so any attached
##   interactive client can step in. Direct (non-session) calls broadcast
##   immediately; ev.approval.resolved {id, ok} tells every client the gate
##   outcome so stale modals can be dismissed.
## If no human is reachable the call is DENIED — never silently approved.
## NIF_AUTO_APPROVE=1 bypasses the gate entirely (headless automation,
## explicit opt-in; see docs/MANUAL.md).

import std/[algorithm, json, os, posix, strutils, times]
{.push warning[Deprecated]: off.}
import std/sha1
{.pop.}
import natsnim
import ../sdk/envelope
import catalog
import taskpolicy

type
  Approval* = ref object
    nc*: NatsConnection
    cat*: Catalog
    tty*: bool             ## terminal prompt instead of UI dialog
    replySub*: ptr natsSubscription  ## ev.approval.reply (id-matched)
    timeoutMs*: int        ## how long to wait for a UI answer
    session*: string       ## active conversation for the current call (set
                           ## around a turn; "" = direct harness call)
    caller*: string        ## component name driving the current turn (set
                           ## around a turn; "" = unknown, direct call)
    checkAuto*: proc(session, tool: string): bool
      ## Persisted per-conversation auto-approve lookup (set by the harness
      ## after CoreTools exists; queries the store). When it returns true the
      ## gate grants without asking any client — no dialog flashes anywhere.
    hookNote*: string
      ## A pre-tool hook's reason, shown to the human beside the ordinary
      ## approval question when the hook's verdict was "ask". Set by the
      ## dispatch gate around the call and cleared after: the approval
      ## transport is the same, so a hook ask does not get a second prompt
      ## mechanism (issue #146).
    advisory*: JsonNode
      ## Optional pre-approval advisories for the call on the gate: a JSON
      ## array of {kind, detail, line} that the tool's component produced for
      ## THIS call (x-harness.advisory: the name of a hidden tool on the same
      ## component). Set around the call by the dispatch gate exactly like
      ## hookNote, so the human sees what was found BEFORE they approve
      ## instead of only in the transcript afterwards — the point is the
      ## decision, and a warning that arrives after it changes nothing.
      ## Advisory only: it rides the request, it can never grant or refuse.
    taskPolicy*: JsonNode
      ## The conversation's effective unattended task policy (docs/FLEET.md
      ## §5), set around a turn exactly like approvalMode. Task-scoped auto
      ## approval is a DIFFERENT grant from "this conversation is in auto
      ## mode": it names the tools the requesters' and operator's decisions
      ## intersected to, so the gate can grant only those and refuse the rest
      ## (which ends the task as blocked rather than stalling on a human who
      ## was never going to answer).
    approvalMode*: string
      ## The conversation's gate mode, set around a turn (like session/
      ## caller): "" or "ask" = gate every x-harness.approval tool, "auto" =
      ## this conversation auto-grants them. Chosen by the human through the
      ## session control op, never by the model.
    onIdle*: proc() {.closure.}
      ## Optional idle hook, called on every wait-loop iteration while a
      ## human verdict is pending. The harness wires it to its own pump set
      ## (core's svc.core.call surface, a runner's busy/cancel surfaces) so
      ## waiting for a human never stalls the rest of the system: without
      ## it, a session call arriving during an approval wait went unanswered
      ## (not even a "busy" refusal) and a stop/cancel control queued
      ## unread until the approval timed out.
    cancelled*: proc(): bool {.closure.}
      ## Optional cancel predicate (a session runner wires it to the steer
      ## stream's cancelRequested flag): when it turns true, the wait aborts
      ## as a denial so the turn can end as cancelled instead of waiting out
      ## the whole approval timeout.
    waiting*: bool
      ## Re-entrancy guard: the idle hook can service nested calls (a core
      ## pump answers svc.core.call, a runner pump answers nested/advise
      ## surfaces), and a nested approval question must not open a second
      ## blocking wait inside the first — the human can only answer one
      ## modal at a time anyway. Nested asks are denied immediately; the
      ## model retries the tool next round against a free gate.


const ackTimeoutSecs = 1.5  ## how long the driver has to ack a directed request
const continueTimeoutMs = 120_000
  ## how long a turn-limit question ("keep going?") waits for its human

proc newApproval*(nc: NatsConnection, cat: Catalog, tty: bool,
                  timeoutMs = 300000): Approval =
  result = Approval(nc: nc, cat: cat, tty: tty, timeoutMs: timeoutMs)
  let st = natsConnection_SubscribeSync(addr result.replySub, nc.conn,
                                        "ev.approval.reply".cstring)
  if not checkStatus(st):
    raise newException(IOError,
      "subscribe ev.approval.reply: " & getErrorString(st))

proc describe(tool: string, args: JsonNode): string =
  ## One-line summary of what the human is approving.
  var a = $args
  if a.len > 400: a = a[0 .. 399] & "…"
  return tool & " " & a

proc programDigest*(args: JsonNode): string =
  ## Identity of a program-shaped approval (any args carrying a string `code`):
  ## the digest covers the source plus every dimension the human approved —
  ## selected tools and the call budget — so a changed program or capability
  ## set is a different approval. Empty for ordinary (non-program) calls.
  if args == nil: return ""
  if args{"code"} == nil or args{"code"}.kind != JString: return ""
  var material = %*{"code": args{"code"}}
  let tools = args{"tools"}
  if tools != nil and tools.kind == JArray:
    var names: seq[string]
    for t in tools: names.add(t.getStr(""))
    names.sort()
    material["tools"] = %names
  if args{"maxCalls"} != nil and args{"maxCalls"}.kind != JNull:
    material["maxCalls"] = args{"maxCalls"}
  result = $secureHash(canonicalJson(material))

proc sourceArtifact*(digest, code: string): string =
  ## The full program source at a stable digest-keyed path (mode 0600), so
  ## the approver can read everything, not a prompt-truncated excerpt.
  let dir = getEnv("NIF_ROOT", ".") / "var" / "approval-sources"
  try:
    createDir(dir)
  except CatchableError: discard
  let path = dir / (digest & ".nim")
  if not fileExists(path):
    let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_EXCL,
                        Mode(0o600))
    if fd >= 0:
      var written = 0
      while written < code.len:
        let count = posix.write(fd, unsafeAddr code[written],
                                code.len - written)
        if count <= 0: break
        written += count
      discard posix.close(fd)
      if written < code.len:
        try: removeFile(path)
        except CatchableError: discard
  return path

proc approvalManifest*(args: JsonNode): JsonNode =
  ## Extra view data for program-shaped approvals (nil otherwise): digest,
  ## viewable full source, selected tools, and declared budgets.
  let digest = programDigest(args)
  if digest.len == 0: return nil
  let code = args{"code"}.getStr("")
  result = %*{"digest": digest}
  if code.len > 0:
    result["source"] = %sourceArtifact(digest, code)
  if args{"tools"} != nil: result["tools"] = args{"tools"}
  if args{"maxCalls"} != nil: result["maxCalls"] = args{"maxCalls"}
  if args{"timeoutMs"} != nil: result["timeoutMs"] = args{"timeoutMs"}

proc autoKey*(tool: string, args: JsonNode): string =
  ## Persisted auto-approval key: program-shaped calls are keyed by manifest
  ## digest, never by tool name alone (a blanket "always approve fabric"
  ## would approve arbitrary source).
  let digest = programDigest(args)
  if digest.len > 0: tool & ":" & digest else: tool

proc describeApproval(tool: string, args: JsonNode, manifest: JsonNode): string =
  ## What the human sees at a tty gate: the manifest for program approvals,
  ## the classic one-line summary otherwise.
  if manifest == nil: return describe(tool, args)
  result = "program " & manifest{"digest"}.getStr("")
  let tools = manifest{"tools"}
  if tools != nil and tools.kind == JArray and tools.len > 0:
    var names: seq[string]
    for t in tools: names.add(t.getStr(""))
    result.add("\n  selected tools: " & names.join(", "))
  if manifest{"maxCalls"} != nil:
    result.add("\n  maxCalls: " & $manifest{"maxCalls"}.getInt(0))
  if manifest{"timeoutMs"} != nil:
    result.add("\n  timeoutMs: " & $manifest{"timeoutMs"}.getInt(0))
  let source = manifest{"source"}.getStr("")
  if source.len > 0:
    result.add("\n  full source: " & source)
  let code = args{"code"}.getStr("")
  var head = code.split('\n')[0]
  if head.len > 120: head = head[0 ..< 120] & "…"
  result.add("\n  code begins: " & head)

proc advisoryLines(advisory: JsonNode): seq[string] =
  ## One printable line per advisory finding ({kind, detail, line}).
  if advisory == nil or advisory.kind != JArray: return
  for item in advisory:
    if item == nil or item.kind != JObject: continue
    let kind = item{"kind"}.getStr("")
    let detail = item{"detail"}.getStr("")
    if kind.len == 0 and detail.len == 0: continue
    result.add("  ! advisory: " & kind & (if detail.len > 0: " — " & detail else: ""))

proc askTty(a: Approval, tool: string, args: JsonNode): bool =
  echo ""
  echo "[approval] this tool call needs your ok:"
  echo "  " & describeApproval(tool, args, approvalManifest(args))
  if a.hookNote.len > 0:
    echo "  ! hook: " & a.hookNote
  for line in advisoryLines(a.advisory): echo line
  stdout.write("Approve? [y/N] ")
  stdout.flushFile()
  try:
    result = stdin.readLine().strip().toLowerAscii() in ["y", "yes"]
  except EOFError:
    result = false   # stdin closed — deny

proc askHuman*(a: Approval, payload: JsonNode, timeoutMs: int): bool =
  ## Put one question to a human over the approval transport and wait for the
  ## verdict. Routing, no hardcoded component names:
  ## 1. turn driven by a known caller → private subject of that caller
  ##    (svc.approval.<caller>.request), ack-gated;
  ## 2. no ack within ackTimeoutSecs → broadcast fallback, any client;
  ## 3. no caller (direct call) → broadcast immediately, any client;
  ## 4. no interactive client reachable → DENY.
  ## `payload` carries id/tool/args (plus optional manifest/purpose/
  ## dimension) and is completed in place with the caller when routing there:
  ## JsonNode is a ref, so a parameter (not a var parameter) is both mutable
  ## here and visible to the caller — and only a ref can be captured by the
  ## publish closures below (a `var JsonNode` cannot be, by memory-safety).
  let id = payload{"id"}.getStr("")
  let tool = payload{"tool"}.getStr("")
  if a.waiting:
    # A nested approval question (see Approval.waiting): deny immediately,
    # before publishing anything — the human can only answer one modal at a
    # time, and blocking inside the outer wait's idle hook would deadlock
    # the outer wait itself. The model retries the tool next round against
    # a free gate.
    echo "core: approval for " & tool & " nested inside a pending " &
         "approval — denying (retry the tool when the gate is free)"
    return false
  a.waiting = true
  defer: a.waiting = false
  var directed = a.caller.len > 0
  if directed:
    payload["caller"] = %a.caller

  proc publishRequest(subject: string, announce: string) =
    let req = Envelope(v: 1, id: newId(), kind: ekEvent, payload: payload)
    a.nc.publish(subject, req.encode())
    echo announce

  proc publishResolved(ok: bool) =
    let env = Envelope(v: 1, id: newId(), kind: ekEvent,
                       payload: %*{"id": id, "ok": ok})
    a.nc.publish("ev.approval.resolved", env.encode())

  if directed:
    publishRequest("svc.approval." & a.caller & ".request",
      "core: approval requested for " & tool & " (" & id & ") from " & a.caller)
  else:
    if a.cat.clientCount() == 0:
      echo "core: " & tool & " needs a human" &
           " but no interactive client is attached — denying"
      return false
    publishRequest("ev.approval.request",
      "core: approval requested for " & tool & " (" & id & ") — waiting for a UI")

  var acked = not directed
  let deadline = epochTime() + timeoutMs.float / 1000.0
  let ackDeadline = epochTime() + ackTimeoutSecs
  while epochTime() < deadline:
    if a.onIdle != nil: a.onIdle()
    if a.cancelled != nil and a.cancelled():
      echo "core: approval for " & tool & " cancelled by request — denying"
      publishResolved(false)
      return false
    if directed and not acked and epochTime() > ackDeadline:
      # The driver did not take the request (gone or not interactive):
      # offer it to every attached interactive client instead.
      if a.cat.clientCount() == 0:
        echo "core: approval for " & tool & " has no reachable client — denying"
        publishResolved(false)
        return false
      payload["fallback"] = %true
      publishRequest("ev.approval.request",
        "core: approval for " & tool & " (" & id & ") unanswered by " &
        a.caller & " — offered to all interactive clients")
      directed = false
      acked = true
      continue
    var msg: ptr natsMsg
    let st = natsSubscription_NextMsg(addr msg, a.replySub, 100)
    if st != NATS_OK:
      continue
    let data = $natsMsg_GetData(msg)
    natsMsg_Destroy(msg)
    var node: JsonNode
    try:
      node = data.parseJson()
    except CatchableError:
      continue
    let p = node{"payload"}
    if p{"id"}.getStr("") != id: continue
    if p{"ack"}.getBool(false):
      acked = true
      continue
    if p.hasKey("ok"):
      let ok = p{"ok"}.getBool(false)
      echo "core: approval " & (if ok: "GRANTED" else: "DENIED") & " for " & tool
      publishResolved(ok)
      return ok
  echo "core: approval for " & tool & " timed out after " &
       $(timeoutMs div 1000) & "s — denying"
  publishResolved(false)
  return false

proc askUi*(a: Approval, tool: string, args: JsonNode): bool =
  ## The gate's interactive question (see askHuman for routing).
  var payload = %*{"id": newId(), "tool": tool, "args": args,
                   "sessionId": a.session}
  let manifest = approvalManifest(args)
  if manifest != nil:
    payload["manifest"] = manifest
  if a.hookNote.len > 0:
    # A hook asked for a human too; its reason rides the same request so the
    # client can show WHY the gate fired, not just the tool and its arguments.
    payload["hookReason"] = %a.hookNote
  if a.advisory != nil and a.advisory.kind == JArray and a.advisory.len > 0:
    # Pre-approval advisory findings from the tool's own component (the
    # x-harness.advisory read): the human sees them BEFORE the verdict, in
    # the same request — a warning shown only in the transcript arrives after
    # the decision it was meant to inform. Never a verdict: the client shows
    # them, the gate is unchanged.
    payload["advisories"] = a.advisory
  askHuman(a, payload, a.timeoutMs)

proc askContinue*(a: Approval, dimension, detail: string): bool =
  ## A turn hit a human-set budget (rounds/tokens/seconds, see /limit): ask
  ## whether it may keep going, over the same transport, on the same routing.
  ## Denied, unanswered or unreachable → false, and the turn ends as budget
  ## exhausted exactly as it would have without the question. Job-scoped
  ## budgets (subagent scoping) never reach here — see runTurn.
  if getEnv("NIF_AUTO_APPROVE") == "1" or getEnv("NIF_AUTO_CONTINUE") == "1":
    return true
  var payload = %*{"id": newId(), "tool": "turn-limit",
                   "purpose": "continue", "sessionId": a.session,
                   "args": %*{"dimension": dimension, "detail": detail}}
  askHuman(a, payload, continueTimeoutMs)

proc askRoots*(a: Approval, sessionId: string, add, remove: seq[string],
               current: seq[string]): bool =
  ## Ask the human to allow a ROOT GRANT the model asked for. A granted root
  ## widens the conversation's write fence, so it is a policy change and not
  ## a tool call: the model may propose it (`session {roots: ...}`), but a
  ## human answers. Same transport, same routing and same key answers as a
  ## tool approval — one modal mechanism, no second prompt path.
  ##
  ## `tool` is `roots` so a client can tell this from a tool gate; `purpose`
  ## names the operation, and `args` carries the paths under the names they
  ## were asked for so the human sees exactly what would be added or removed.
  ## Denied, unanswered or unreachable → false: the previous set stays.
  if a == nil: return false
  if getEnv("NIF_AUTO_APPROVE") == "1": return true
  # A human who pressed "always" on a roots prompt recorded it per conversation
  # under the tool name "roots" (the same record any tool gate consults), so honor
  # it here. This is an EXPLICIT human decision about root changes, never the
  # conversation's blanket /approvals auto: a fence widening is not a tool call.
  if a.checkAuto != nil and sessionId.len > 0 and
      a.checkAuto(sessionId, "roots"):
    return true
  var args = %*{}
  if add.len > 0: args["add"] = %add
  if remove.len > 0: args["remove"] = %remove
  var payload = %*{"id": newId(), "tool": "roots",
                   "purpose": "roots", "sessionId": sessionId,
                   "args": args,
                   "roots": %*{"add": %add, "remove": %remove,
                                "current": %current}}
  askHuman(a, payload, a.timeoutMs)

proc defaultApprovalMode*(): string =
  ## The instance's DEFAULT gate mode (NIF_APPROVALS_DEFAULT): "auto" for a
  ## resident instance nobody watches (a remote harness reached over
  ## cli/relay), "" for the ordinary per-call configuration. Deliberately a
  ## FALLBACK, not a bypass: a conversation's own mode always wins when it
  ## carries one, so the human can still switch a single conversation back to
  ## asking. That is the whole difference from NIF_AUTO_APPROVE, which is
  ## consulted first in ask() and therefore makes /approvals ask a no-op.
  let mode = getEnv("NIF_APPROVALS_DEFAULT", "").strip().toLowerAscii()
  if mode == "auto": "auto" else: ""

proc willConsultHuman*(a: Approval, tool: string, args: JsonNode): bool =
  ## Whether `ask` will actually put this call in front of a human. The same
  ## conditions `ask` short-circuits on, checked BEFORE the pre-approval
  ## advisory read so an auto-approved call pays no advisory round trip (and
  ## nobody is told about a finding they will never be asked about).
  if a == nil: return false
  if getEnv("NIF_AUTO_APPROVE") == "1": return false
  if a.taskPolicy != nil: return false
  if a.approvalMode == "auto": return false
  if a.session.len == 0 and a.approvalMode.len == 0 and
      defaultApprovalMode() == "auto": return false
  if a.checkAuto != nil and a.session.len > 0 and
      a.checkAuto(a.session, autoKey(tool, args)):
    return false
  true

proc ask*(a: Approval, tool: string, args: JsonNode): bool =
  ## Returns true when the call may proceed.
  if getEnv("NIF_AUTO_APPROVE") == "1":
    return true
  # Task-scoped unattended authority (docs/FLEET.md §5, F2). Checked BEFORE
  # the conversation's generic auto mode and never widened by it: a task grants
  # exactly the tools its effective policy names, and its mode is "auto" only
  # because that policy exists. Reaching here with a tool the policy does not
  # name means the task left its authority — refuse, so the turn ends as an
  # explicit refusal instead of an approval wait nobody will answer. The
  # allowlist normally stops such a call earlier; this is the second gate for
  # paths that reach a tool without traversing the allowlist check.
  if a.taskPolicy != nil:
    if policyAllowsTool(a.taskPolicy, tool):
      echo "core: approval stage for " & tool &
           " (unattended task policy " & a.taskPolicy{"profile"}.getStr("") & ")"
      return true
    echo "core: refusing " & tool & " — the unattended task policy does not" &
         " grant it (a human is not attached to answer)"
    return false
  # The conversation's own mode (/approvals auto): the human opted this
  # conversation out of the gate. Grant loudly — a silent grant is what the
  # gate exists to prevent.
  if a.approvalMode == "auto":
    echo "core: approval auto-granted for " & tool &
         " (this conversation is in approval mode: auto)"
    return true
  # A DIRECT, context-free call — no conversation and no gate mode: this is
  # core's own gate answering core's own destructive tools, as when
  # `plugin_install` calls `core.spawn` (the plugins component is not a
  # conversation, so nothing above can speak for it). The conversation's mode
  # is not merely empty here, it does not EXIST, so the instance default is
  # the only authority left — the same fallback rule a conversation nobody
  # decided about gets, which is what makes a detached resident instance
  # operable at all. Without it every plugin install on such an instance dies
  # with "spawn needs a human but no interactive client is attached" and the
  # instance can never extend itself (see docs/PLAN.md, background approvals).
  if a.session.len == 0 and a.approvalMode.len == 0 and
      defaultApprovalMode() == "auto":
    echo "core: approval auto-granted for " & tool &
         " (instance default: NIF_APPROVALS_DEFAULT=auto, no conversation)"
    return true
  # Persisted per-conversation auto-approve (set by a client's "auto
  # approve" action): grant without asking any client, so no dialog is
  # shown at all — not even a flash. Program-shaped calls are keyed by
  # manifest digest (autoKey), so a blanket tool-name record never covers
  # unreviewed source.
  if a.checkAuto != nil and a.session.len > 0:
    let key = autoKey(tool, args)
    if a.checkAuto(a.session, key):
      return true
  # Fall back to the tty prompt only when core is on a terminal AND no
  # interactive client is attached (classic terminal-harness usage). The
  # tty fallback never applies to session turns — runners always have
  # tty = false and route through askUi.
  if a.cat.clientCount() == 0 and a.tty:
    return askTty(a, tool, args)
  return askUi(a, tool, args)
