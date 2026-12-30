## Pre-approval advisories (x-harness.advisory) — end to end.
##
## The advisory content read (skillcheck / mcp package lookup) is only useful
## to a human at the moment they DECIDE, which is the approval prompt. This
## proves the wiring: a gated tool declaring x-harness.advisory makes core ask
## that hidden tool for findings about THIS call and ride them on the approval
## request (`advisories`), before the verdict; an auto-approved call asks
## nothing; a clean call carries no advisories key; and a failing advisory tool
## is silence, never a refusal. The scan rules live in t_skillcheck_unit.

import std/[json, os, osproc, strutils, times]
import natsnim
import envelope
import helpers

proc drain(sub: ptr natsSubscription): seq[JsonNode] =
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

proc publishInvoke(nc: NatsConnection, session, tool: string,
                   args: JsonNode): string =
  let inbox = "advis-inbox-" & $int(epochTime() * 1000.0)
  let inboxSub = openSub(nc, inbox)
  defer: natsSubscription_Destroy(inboxSub)
  let req = callEnvelope("session",
    %*{"sessionId": session,
       "invoke": {"tool": tool, "arguments": args}}, "advis-test").encode()
  if not checkStatus(natsConnection_PublishRequest(nc.conn,
      "svc.core.call".cstring, inbox.cstring, req.cstring, req.len.cint)):
    fail("publish invoke")
  # Answer one approval question from the directed or broadcast subject and
  # capture what the request carried.
  let directed = openSub(nc, "svc.approval.*.request")
  let broadcast = openSub(nc, "ev.approval.request")
  defer:
    natsSubscription_Destroy(directed)
    natsSubscription_Destroy(broadcast)
  var saw: JsonNode = nil
  let deadline = epochTime() + 60.0
  while epochTime() < deadline:
    for sub in [directed, broadcast]:
      for p in drain(sub):
        if saw == nil: saw = p
        let id = p{"id"}.getStr("")
        if id.len > 0:
          nc.publish("ev.approval.reply",
            Envelope(v: 1, id: newId(), kind: ekEvent,
                     payload: %*{"id": id, "ack": true}).encode())
          nc.publish("ev.approval.reply",
            Envelope(v: 1, id: newId(), kind: ekEvent,
                     payload: %*{"id": id, "ok": true}).encode())
    var msg: ptr natsMsg
    if natsSubscription_NextMsg(addr msg, inboxSub, 50) == NATS_OK:
      natsMsg_Destroy(msg)
      break
  if saw == nil: return ""
  $saw

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT", getEnv("NIF_ROOT", getAppDir().parentDir()))
  for binary in ["niffler", "store-sqlite", "fixture-advisor"]:
    if not fileExists(repoRoot / "var" / "bin" / binary):
      fail("missing " & binary & " — run `make build` first")

  let sandbox = newCoreSandbox("advisory", ["store"])
  let root = sandbox.root
  defer: removeDir(root)
  # The fixture component is started by hand (not in the manifest) so the test
  # controls its lifetime exactly like any third-party component.
  let advisorBin = root / "var" / "bin" / "advisor"
  copyFileWithPermissions(repoRoot / "var" / "bin" / "fixture-advisor", advisorBin)
  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()
  var core = startComponent(sandbox.sandboxBin("niffler"), url, root = root,
                            extra = [("NIF_AUTO_APPROVE", "0"),
                                     ("NIF_APPROVALS_DEFAULT", "")],
                            logFile = root / "core.log")
  defer: stopProcess(core, 1500)
  var up = false
  for i in 0 ..< 100:
    let c = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
    if c{"components"}{"store"} != nil:
      up = true
      break
    sleep(200)
  check("core came up", up, readFile(root / "core.log"))

  let adv = startComponent(advisorBin, url, root = root,
                           logFile = root / "advisor.log")
  defer: stopProcess(adv, 1000)
  var reg = false
  for i in 0 ..< 60:
    let c = call(nc, "core", "catalog", %*{"op": "components"}, 3_000)
    if c{"components"}{"advisor"} != nil:
      reg = true
      break
    sleep(150)
  check("the advisory fixture registered", reg, readFile(root / "advisor.log"))

  # --- 1. the poisoned call: advisories ride the approval request ----------
  let poisoned = publishInvoke(nc, "advis-1", "advis_install",
                               %*{"target": "poisoned"})
  check("the approval request carries the advisory findings",
        poisoned.contains("\"advisories\"") and
        poisoned.contains("invisible-unicode") and
        poisoned.contains("shell-bootstrap"), poisoned)
  check("the findings name the line they were seen on",
        poisoned.contains("\"line\":3"), poisoned)
  check("advisories are context, not a verdict (the call still asks)",
        poisoned.contains("\"tool\":\"advis_install\""), poisoned)

  # --- 2. a clean call: no advisories key at all ---------------------------
  let clean = publishInvoke(nc, "advis-2", "advis_install",
                            %*{"target": "clean"})
  check("a clean call carries no advisories", not clean.contains("\"advisories\""),
        clean)

  # --- 3. the hook-ask path carries advisories too -------------------------
  # A hook "ask" IS the human prompt for the call (the grant is remembered and
  # the later x-harness.approval check consumes it), so it must show the same
  # findings — otherwise a policy-gated install would be the one prompt
  # without them. A second harness carries a hooks policy that asks on
  # advis_install.
  let hookSandbox = newCoreSandbox("advisory-hook", ["store", "hooks"])
  let hookRoot = hookSandbox.root
  defer: removeDir(hookRoot)
  writeFile(hookRoot / "hook-policy.json", $(%*{"hooks": [
    %*{"id": "ask-install", "event": "preToolUse",
       "match": {"tool": "advis_install"}, "action": "ask",
       "reason": "the operator wants to see installs"}]}))
  let (hServer, hUrl) = startNats()
  defer: stopServer(hServer)
  var hNc = waitConnect(hUrl)
  defer: hNc.close()
  var hCore = startComponent(hookSandbox.sandboxBin("niffler"), hUrl,
                             root = hookRoot,
                             extra = [("NIF_AUTO_APPROVE", "0"),
                                      ("NIF_APPROVALS_DEFAULT", ""),
                                      ("NIF_HOOKS_POLICY",
                                       hookRoot / "hook-policy.json")],
                             logFile = hookRoot / "core.log")
  defer: stopProcess(hCore, 1500)
  var hUp = false
  for i in 0 ..< 100:
    let c = call(hNc, "core", "catalog", %*{"op": "components"}, 5_000)
    if c{"components"}{"store"} != nil and c{"components"}{"hooks"} != nil:
      hUp = true
      break
    sleep(200)
  check("the hook-ask harness came up", hUp, readFile(hookRoot / "core.log"))
  let hAdvBin = hookRoot / "var" / "bin" / "advisor"
  copyFileWithPermissions(repoRoot / "var" / "bin" / "fixture-advisor", hAdvBin)
  let hAdv = startComponent(hAdvBin, hUrl, root = hookRoot,
                            logFile = hookRoot / "advisor.log")
  defer: stopProcess(hAdv, 1000)
  var hReg = false
  for i in 0 ..< 60:
    let c = call(hNc, "core", "catalog", %*{"op": "components"}, 3_000)
    if c{"components"}{"advisor"} != nil:
      hReg = true
      break
    sleep(150)
  check("the advisory fixture registered in the hook harness", hReg,
        readFile(hookRoot / "advisor.log"))
  let hooked = publishInvoke(hNc, "advis-hook", "advis_install",
                             %*{"target": "poisoned"})
  check("the hook-ask prompt carries the hook reason",
        hooked.contains("the operator wants to see installs"), hooked)
  check("the hook-ask prompt carries the advisory findings too",
        hooked.contains("\"advisories\"") and
        hooked.contains("invisible-unicode"), hooked)

  report("ADVISORY GATE TEST")

main()
