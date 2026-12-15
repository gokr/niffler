## session_branch — branch a conversation at a completed-turn boundary (#67).
##
## The derived conversation is a NEW root whose history is the balanced
## replay-valid prefix of the source up to a completed turn: no model call, no
## token spend, exact prefix equality, and the same fork cut the agent's
## `agent_spawn {fork}`/`agent_fork` use (sdk/niffler/forkcut — one
## implementation).
##
## What this proves:
## - prefix equality: the derived transcript IS the source's prefix, byte for
##   byte up to the cut, with no usage meters and no summary/error records;
## - the cut is the fork cut: a boundary inside the in-flight/unbalanced turn
##   is REFUSED with branch-boundary-invalid, never clamped;
## - a source whose tail is mid-turn or interrupted still branches at its last
##   COMPLETED turn;
## - an empty selection fails closed (no-completed-turn), never an empty
##   derived conversation reported as success;
## - provenance is durable (sessionmeta.origin + .branch) and reported by
##   session_info;
## - the derived conversation is a first-class root: it resumes from the store,
##   serves a turn, and can itself be branched;
## - the source's frozen prefix is untouched (nothing volatile spliced in).

import std/[json, os, strutils]
import natsnim
import envelope
import helpers

proc describe(node: JsonNode): string =
  if node == nil: "<missing>" else: $node

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  if not fileExists(repoRoot / "var" / "bin" / "niffler"):
    fail("missing niffler binary — run `make build` first"); quit(1)
  let sandbox = newCoreSandbox("branch", ["store", "bash", "llm"])
  let root = sandbox.root
  defer:
    if getEnv("NIF_TEST_KEEP") != "1": removeDir(root)
  let mockBin = repoRoot / "var" / "bin" / "fixture-mock-llm"
  if not fileExists(mockBin):
    fail("missing fixture-mock-llm — run `make build` first"); quit(1)
  copyFileWithPermissions(mockBin, sandbox.sandboxBin("llm"))

  let started = startNats()
  defer: stopServer(started.prc)
  var nc = waitConnect(started.url)
  defer: nc.close()
  let coreProc = startComponent(sandbox.sandboxBin("niffler"), started.url,
    root = root, extra = @[("NIF_AUTO_APPROVE", "1")],
    logFile = root / "core.log")
  defer: stopProcess(coreProc)
  var up = false
  for i in 0 ..< 150:
    let c = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
    if c{"components"}{"store"} != nil and c{"components"}{"llm"} != nil:
      up = true
      break
    sleep(200)
  check("the harness came up", up)

  proc branch(args: JsonNode, timeoutMs = 60_000): JsonNode =
    ## Call the core tool directly and keep the envelope's refusal CODE: the
    ## shared helpers' `call` collapses an error to {"error": message}, and
    ## "a named error code" is exactly what this test must see.
    let data = callEnvelope("session_branch", args).encode()
    var msg: ptr natsMsg
    let st = natsConnection_Request(addr msg, nc.conn, "svc.core.call".cstring,
                                    data.cstring, data.len.cint,
                                    timeoutMs.int64)
    if not checkStatus(st): return %*{"error": "nats " & $st}
    let reply = decode($natsMsg_GetData(msg))
    natsMsg_Destroy(msg)
    if reply.kind == ekError:
      return %*{"error": reply.error{"message"}.getStr("component error"),
                "code": reply.error{"code"}.getStr("")}
    reply.args

  proc msgs(session: string): seq[JsonNode] =
    let r = call(nc, "store", "list",
      %*{"kind": "message", "idPrefix": session & ":", "limit": 1000}, 10_000)
    if r{"items"} != nil:
      for it in r{"items"}: result.add it

  proc seed(session: string; records: seq[JsonNode]) =
    for i, rec in records:
      var r = rec.copy()
      r["conversationId"] = %session
      discard call(nc, "store", "put", %*{"kind": "message",
        "id": session & ":" & align($(i + 1), 6, '0'), "value": r}, 10_000)

  proc header(session: string): JsonNode =
    call(nc, "store", "get", %*{"kind": "conversation", "id": session},
         10_000){"value"}

  proc meta(session: string): JsonNode =
    call(nc, "store", "get", %*{"kind": "sessionmeta", "id": session},
         10_000){"value"}

  # --- 1. a source with two completed turns --------------------------------
  let src = "br-src"
  seed(src, @[
    %*{"role": "user", "content": "first ask"},
    %*{"role": "assistant", "turnId": "t1", "content": "first answer",
       "usage": {"prompt_tokens": 100, "completion_tokens": 5,
                 "total_tokens": 105}},
    %*{"role": "user", "content": "second ask"},
    %*{"role": "assistant", "turnId": "t2", "content": "second answer",
       "usage": {"prompt_tokens": 200, "completion_tokens": 5,
                 "total_tokens": 205}},
    # an in-flight tail: a call with no result, and no closing answer
    %*{"role": "user", "content": "third ask"},
    %*{"role": "assistant", "turnId": "t3", "content": "",
       "tool_calls": %*[{"id": "c9", "type": "function",
                          "function": {"name": "bash",
                                       "arguments": "{\"command\":\"true\"}"}}]}
  ])
  let srcMsgs = msgs(src)
  check("the source has six records", srcMsgs.len == 6, $srcMsgs.len)

  # The newest completed turn is turn 2 (records 1..4); the in-flight tail is
  # excluded.
  let work = root / "work"
  createDir(work)
  for doc in [%*{"kind": "conversation", "id": src,
                "value": {"createdAt": 1, "cwd": work, "systemPrompt": "original"}},
              %*{"kind": "session", "id": src & ":tools", "value": {"sourceOnly": true}},
              %*{"kind": "toolset", "id": "branch-test", "value": {"tools": ["bash"]}}]:
    doAssert call(nc, "store", "put", doc){"ok"}.getBool(false)
  let b1 = branch(%*{"sessionId": src, "profile": "branch-test", "thinking": "low",
                     "title": "retry", "provider": "mock-provider", "model": "model-b"})
  let b1id = b1{"sessionId"}.getStr("")
  check("a branch returns a fresh conv- session",
        b1id.startsWith("conv-") and b1{"ok"}.getBool(false), describe(b1))
  check("provenance names the source and the cut",
        b1{"provenance"}{"source"}.getStr("") == src and
        b1{"provenance"}{"copiedTurns"}.getInt(-1) == 2 and
        b1{"provenance"}{"copiedMessages"}.getInt(-1) == 4, describe(b1))
  let derived = msgs(b1id)
  check("the derived transcript IS the source prefix",
        derived.len == 4, $derived.len)
  var prefixEqual = derived.len == 4
  for i in 0 ..< min(4, min(srcMsgs.len, derived.len)):
    # compare everything the copy preserves except conversationId/usage
    var a = derived[i]{"value"}.copy()
    var b = srcMsgs[i]{"value"}.copy()
    for d in [a, b]:
      d["conversationId"] = %""
      if d.hasKey("usage"): d.delete("usage")
    if a != b: prefixEqual = false
  check("copied records match the source prefix exactly", prefixEqual)
  var usageLeaks = 0
  for m in derived:
    if m{"value"}{"usage"} != nil: inc usageLeaks
  check("no usage meters copied", usageLeaks == 0, $usageLeaks)
  check("ids are dense from :000001",
        derived.len > 0 and derived[0]{"id"}.getStr("").endsWith(":000001"))

  # provenance durable + visible
  let m1 = meta(b1id)
  check("sessionmeta carries origin with reason branch",
        m1{"origin"}{"session"}.getStr("") == src and
        m1{"origin"}{"reason"}.getStr("") == "branch", describe(m1))
  check("sessionmeta carries branch counts",
        m1{"branch"}{"copied"}.getInt(-1) == 4, describe(m1))
  let info = call(nc, "core", "session_info", %*{"sessionId": b1id}, 10_000)
  check("session_info reports the branch provenance",
        info{"branch"}{"source"}.getStr("") == src and
        info{"origin"}{"reason"}.getStr("") == "branch", describe(info))

  let initial = header(b1id)
  check("workspace and explicit controls survive birth",
        initial{"cwd"}.getStr == work and initial{"title"}.getStr == "retry" and
        initial{"modelOverride"}.getStr == "model-b" and
        initial{"thinkingEffort"}.getStr == "low" and initial{"systemPrompt"} == nil,
        describe(initial))
  check("no supervision or source toolset", m1{"parent"} == nil and
        call(nc, "store", "get", %*{"kind": "session", "id": b1id & ":tools"}){"value"} == nil)
  let listed = call(nc, "core", "conversation_list", %*{"workspace": work})
  check("branch is listed", describe(listed).contains(b1id))
  check("cross-workspace cuts are refused",
        branch(%*{"sessionId": src, "cwd": root}){"code"}.getStr == "bad-request")

  # --- 1b. session_branch is HIDDEN: the model must not reach it ----------
  let inv = call(nc, "core", "invoke",
                 %*{"tool": "session_branch", "arguments": %*{"sessionId": src}},
                 30_000)
  check("a hidden tool is refused through discover/invoke",
        inv{"error"} != nil, describe(inv))
  let disc = call(nc, "core", "discover", %*{"tools": ["session_branch"]}, 10_000)
  let found = disc{"tools"}
  var visible = false
  if found != nil and found.kind == JArray and found.len > 0: visible = true
  check("discover does not surface the branch tool to the model",
        not visible, describe(disc))

  # --- 2. the cut is the fork cut: a mid-turn boundary is REFUSED ----------
  let midId = src & ":000006"   # inside the in-flight turn
  let bad = branch(%*{"sessionId": src, "from": midId}, 30_000)
  check("a mid-turn boundary is refused with branch-boundary-invalid",
        bad{"code"}.getStr("") == "branch-boundary-invalid", describe(bad))
  let badTurn = branch(%*{"sessionId": src, "from": 99}, 30_000)
  check("an out-of-range turn ordinal is refused",
        badTurn{"code"}.getStr("") == "branch-boundary-invalid", describe(badTurn))

  # --- 3. an explicit boundary cuts EARLIER (turn 1) -----------------------
  let b2 = branch(%*{"sessionId": src, "from": 1})
  let b2id = b2{"sessionId"}.getStr("")
  check("branching at turn 1 copies one turn",
        b2{"provenance"}{"copiedTurns"}.getInt(-1) == 1 and
        msgs(b2id).len == 2, describe(b2))
  let b3 = branch(%*{"sessionId": src, "from": src & ":000002"})
  check("a message id that ends turn 1 is the same cut",
        b3{"provenance"}{"copiedMessages"}.getInt(-1) == 2 and
        msgs(b3{"sessionId"}.getStr("")).len == 2, describe(b3))
  let b4 = branch(%*{"sessionId": src, "from": src & ":000001"}, 30_000)
  check("a message INSIDE a turn is not a legal boundary",
        b4{"code"}.getStr("") == "branch-boundary-invalid", describe(b4))

  # --- 4. empty / absent selections fail closed ----------------------------
  let empty = branch(%*{"sessionId": "br-nothing-here"}, 30_000)
  check("branching an unknown conversation fails closed",
        empty{"code"}.getStr("") == "no-such-conversation", describe(empty))
  seed("br-unfinished", @[
    %*{"role": "user", "content": "only a question"}])
  let unfinished = branch(%*{"sessionId": "br-unfinished"}, 30_000)
  check("a conversation with no completed turn fails closed",
        unfinished{"code"}.getStr("") == "no-completed-turn", describe(unfinished))

  if srcMsgs.len != 6: report("BRANCH"); return
  let mixed = "br-mixed"
  seed(mixed, @[%*{"role": "user", "content": "before"},
    %*{"role": "assistant", "content": "ok"},
    %*{"role": "error", "content": "audit"},
    %*{"role": "user", "content": "lost"},
    srcMsgs[^1]{"value"}, %*{"role": "tool", "tool_call_id": "wrong"},
    %*{"role": "user", "content": "resume"},
    %*{"role": "summary", "content": "derived"},
    srcMsgs[^1]{"value"}, %*{"role": "tool", "tool_call_id": "c9", "content": "ok"},
    %*{"role": "assistant", "content": "recovered"}])
  let recovered = branch(%*{"sessionId": mixed, "from": 2})
  let kept = msgs(recovered{"sessionId"}.getStr)
  check("wrong-id block excluded, later balanced tool round preserved",
        kept.len == 6 and kept[2]{"value"}{"content"}.getStr == "resume" and
        kept[4]{"value"}{"tool_call_id"}.getStr == "c9" and
        recovered{"provenance"}{"skipped"}.getInt == 3, describe(recovered))

  # --- 5. the derived conversation is a first-class root --------------------
  # (a) its own frozen prefix is the same system prompt as any conversation
  #     (nothing volatile spliced), and (b) it can itself be branched.
  let b1branch = branch(%*{"sessionId": b1id})
  check("a branch can itself be branched",
        b1branch{"ok"}.getBool(false) and
        b1branch{"provenance"}{"source"}.getStr("") == b1id, describe(b1branch))
  # Branching the derived conversation copies its own (identical) prefix.
  let derived2 = msgs(b1branch{"sessionId"}.getStr(""))
  check("a branch of a branch carries the same prefix",
        derived2.len == 4, $derived2.len)
  let lineage = call(nc, "core", "session_info", %*{"sessionId": b1id})
  check("origin and immediate unsupervised descendant preserve the chain",
        lineage{"origin"}{"session"}.getStr == src and
        lineage{"descendants"}{0}{"branch", "source"}.getStr == b1id and
        not lineage{"descendants"}{0}{"supervised"}.getBool(true), describe(lineage))
  # The source is untouched.
  check("the source keeps its own transcript",
        msgs(src) == srcMsgs and header(src){"systemPrompt"}.getStr == "original")

  # --- 6. the derived conversation serves a real turn -----------------------
  let turn = call(nc, "core", "session",
                  %*{"sessionId": b1id, "content": "continue from here"},
                  180_000)
  check("the derived conversation runs a turn",
        turn{"ok"}.getBool(false) and turn{"turnError"}.getStr("").len == 0, describe(turn))
  let afterTurn = msgs(b1id)
  check("the turn appended after the copied prefix",
        afterTurn.len > 4, $afterTurn.len)
  check("the copied prefix is still byte-stable after a turn",
        afterTurn.len >= 4 and afterTurn[0 ..< 4] == derived)
  # The frozen prompt exists for the derived conversation.
  let h = header(b1id)
  check("toolset chosen at branch birth wins", h{"toolset"}.getStr == "branch-test", describe(h))
  check("the derived conversation has a frozen system prompt",
        h{"systemPrompt"}.getStr("").len > 0, describe(h))
  check("its toolset snapshot was frozen at its first turn",
        call(nc, "store", "get",
             %*{"kind": "session", "id": b1id & ":tools"}, 10_000){"ok"}.getBool(false))

  report("BRANCH")

main()
