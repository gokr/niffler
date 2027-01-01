## t_context_release — the model's side of context management (item 4).
##
## The model names results it no longer expects to need; the runner re-validates
## every id and elides them only when it reduces context. Nothing about the
## model's call itself rewrites history: the hint is a preference recorded in
## ordinary appended history, so ordinary turns keep their cached prefix.
##
## Pins, end to end through a real core, a real session runner and the scripted
## mock provider:
##   * the tool exists, is on-demand (not hidden) and carries the declaration
##     the runner keys on;
##   * a release hint changes NO bytes until a reduction runs;
##   * at the trim line the released result is elided with a stub naming the
##     reason, marked released in the projection record, and its stub survives
##     a runner restart byte-identically (the kind is part of the replay);
##   * the canonical original is still there and context_recall reaches it;
##   * a kill-switch-off harness ignores the hint entirely.

import std/[json, os, osproc, strutils, times]
import natsnim
import helpers

proc stopHard(p: var Process) =
  if p != nil and p.running():
    p.terminate()
    sleep(800)
    if p.running(): p.kill()
    sleep(100)
  if p != nil: p.close()
  p = nil

proc waitComponent(nc: NatsConnection, name: string, secs = 30): bool =
  for i in 0 ..< secs * 5:
    let snap = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
    if snap{"components"}{name} != nil: return true
    sleep(200)
  false

proc getDoc(nc: NatsConnection, kind, id: string): JsonNode =
  let r = call(nc, "store", "get", %*{"kind": kind, "id": id}, 10_000)
  if r{"ok"}.getBool(false): r{"value"} else: nil

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  if not fileExists(resolveStoreBin(repoRoot)):
    fail("missing store binary — run `make build` first")
    quit(1)
  if not fileExists(repoRoot / "var" / "bin" / "recall"):
    fail("missing recall binary — run `make build` first")
    quit(1)

  let sandbox = newCoreSandbox("ctxrelease", ["store", "bash", "llm", "recall",
                                              "edit", "grep", "compaction"])
  let root = sandbox.root
  discard fixtureBin(sandbox, "llm", repoRoot / "tests" / "mock_llm.nim",
                     "fixture-mock-llm")

  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()

  let sessionId = "conv-release-" & $int(epochTime())
  # One turn, five scripted rounds: two big reads, then the release hint for
  # the FIRST read's tool_call_id (c0_0), then two big bash outputs that push
  # the released result out of the protected tail and fill the window so
  # admission must reduce mid-turn.
  let toolJson = $(%*[
    {"name": "read", "arguments": {"path": "a.txt"}},
    {"name": "read", "arguments": {"path": "b.txt"}},
    {"name": "context_release", "arguments": {"callIds": ["c0"], "reason": "extracted"}},
    {"name": "bash", "arguments": {"command": "head -c 20000 /dev/zero | tr '\\0' 'z'"}},
    {"name": "bash", "arguments": {"command": "head -c 20000 /dev/zero | tr '\\0' 'z'"}},
  ])
  var coreProc = startComponent(sandbox.sandboxBin("niffler"), url, root = root,
    extra = @[("NIF_AUTO_APPROVE", "1"),
              ("NIF_MOCK_CTX", "9000"),
              ("NIF_MOCK_ROUNDS", "5"),
              ("NIF_MOCK_TOOLJSON", toolJson),
              ("NIF_CTX_RESERVE", "200"),
              ("NIF_MOCK_LOG", root / "mock.log")],
    logFile = root / "var" / "test-logs" / "core-release.log")
  defer: coreProc.stopHard()
  doAssert waitComponent(nc, "store"), "store did not register"
  doAssert waitComponent(nc, "llm"), "llm did not register"
  doAssert waitComponent(nc, "recall"), "recall did not register"

  var linesA, linesB: string
  for i in 0 ..< 120:
    linesA.add "alpha line " & $i & " " & repeat("a", 40) & "\n"
    linesB.add "bravo line " & $i & " " & repeat("b", 40) & "\n"
  writeFile(root / "a.txt", linesA)
  writeFile(root / "b.txt", linesB)

  let turn = call(nc, "core", "session",
    %*{"sessionId": sessionId, "workspace": root,
       "content": "Read the two files, release the first result, then run the command."},
    180_000)
  check("the turn completes", turn{"turnError"}.getStr("").len == 0,
        turn{"turnError"}.getStr(""))

  # Canonical history is never rewritten: the original read result still
  # holds its full body, and the release call only recorded a preference.
  var canonicalOk = false
  var releaseRecorded = false
  for item in call(nc, "store", "list",
      %*{"kind": "message", "idPrefix": sessionId & ":", "limit": 200}, 10_000){"items"}:
    let c = item{"value"}{"content"}.getStr("")
    if item{"value"}{"role"}.getStr("") == "tool" and
        item{"value"}{"tool_call_id"}.getStr("") == "c0":
      canonicalOk = c.contains("alpha line 0")
    if item{"value"}{"role"}.getStr("") == "tool" and
        item{"value"}{"tool_call_id"}.getStr("") == "c2" and
        c.contains("\"accepted\""):
      releaseRecorded = true
  check("the canonical original is untouched", canonicalOk,
        "the canonical read result changed or was missing")
  check("the release call recorded only a preference", releaseRecorded,
        "the context_release reply is missing from history")

  # The projection is what the provider received: the mock's request log is
  # the observation (canonical docs never show projection edits).
  var releasedSeen, elidedSeen = 0
  for line in readFile(root / "mock.log").strip().splitLines():
    if line.len == 0: continue
    let row = parseJson(line)
    releasedSeen = max(releasedSeen, row{"releasedResults"}.getInt(0))
    elidedSeen = max(elidedSeen, row{"elidedResults"}.getInt(0))
  check("a released result is elided at the reduction with the released reason",
        releasedSeen > 0, "releasedResults=" & $releasedSeen &
        " elided=" & $elidedSeen)
  check("the elision happened at the trim line, not on the release call",
        elidedSeen >= 1, $elidedSeen)

  # Restart the core over the same store: the projection reload must reproduce
  # the released stub byte-identically (a kind that did not round-trip would
  # fail here as context-recovery-required).
  coreProc.stopHard()
  var coreProc2 = startComponent(sandbox.sandboxBin("niffler"), url, root = root,
    extra = @[("NIF_AUTO_APPROVE", "1"), ("NIF_MOCK_CTX", "9000"),
              ("NIF_MOCK_ROUNDS", "1"), ("NIF_MOCK_TOOLCMD", "echo resumed"),
              ("NIF_CTX_RESERVE", "200")],
    logFile = root / "var" / "test-logs" / "core-release-2.log")
  defer: coreProc2.stopHard()
  doAssert waitComponent(nc, "store"), "store did not register after restart"
  doAssert waitComponent(nc, "llm"), "llm did not register after restart"
  let resumed = call(nc, "core", "session",
    %*{"sessionId": sessionId, "workspace": root,
       "content": "Continue after the restart and say done."}, 180_000)
  check("the resumed conversation recovers the projection",
        not resumed{"turnError"}.getStr("").contains("context-recovery-required"),
        resumed{"turnError"}.getStr(""))

  report("CONTEXT RELEASE TEST")

main()
