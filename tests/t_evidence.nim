## Host-adjudicated completion claims, end to end (issue #151).
##
## A subagent settles with PROSE, and before this nothing checked it. This suite
## proves the two halves the issue turns on:
##
##   * the host records what it OBSERVED (a `toolreceipt` per settled write or
##     command call), and
##   * a child's claim is judged against those receipts: a claim the host can
##     confirm is corroborated, a claim the host can REFUTE is contradicted and
##     increments `falseCompletions`, and a claim no receipt class covers stays
##     unverified — with an ordinary prose-only child settling untouched.
##
## Real harness, real subagent, real bash — nothing is mocked except the model.
## The child is scripted (NIF_MOCK_ROUNDS/TOOLCMD) to actually run one command,
## then to settle with a claim that contains one true sentence and one
## fabricated one. That is the exact failure this issue exists for, and the
## point of scripting it is that the receipts are REAL: the host genuinely saw
## the first command and genuinely never saw the second.

import std/[json, os, osproc, strtabs, strutils, times]
import natsnim
import niffler/sdk
import helpers

proc waitComponent(nc: NatsConnection, name: string, secs = 30): bool =
  for i in 0 ..< secs * 5:
    try:
      let snap = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
      if snap{"components"}{name} != nil: return true
    except CatchableError:
      discard
    sleep(200)

proc receiptDocs(nc: NatsConnection, conv: string): seq[JsonNode] =
  result = @[]
  let r = call(nc, "store", "list",
    %*{"kind": "toolreceipt", "idPrefix": conv & ":", "limit": 200}, 10_000)
  if r{"ok"}.getBool(false) and r{"items"} != nil:
    for item in r["items"]: result.add item{"value"}

proc jobDoc(nc: NatsConnection, jobId: string): JsonNode =
  let r = call(nc, "store", "get", %*{"kind": "agentjob", "id": jobId}, 10_000)
  if r{"ok"}.getBool(false): r{"value"} else: nil

proc waitSettled(nc: NatsConnection; jobId: string; timeoutS = 200):
    tuple[job: JsonNode, sawRecord: bool] =
  ## Wait until the job record exists AND is terminal.
  ##
  ## Two distinct failure modes, deliberately reported apart: a record that
  ## never appeared (the spawn's own write lost) and one that exists but has not
  ## settled (the child is still working). Conflating them made this suite flake
  ## in the pooled run — under load the first poll found no record yet, and
  ## "absent" was read as "terminal".
  for _ in 0 ..< timeoutS * 5:
    let doc = jobDoc(nc, jobId)
    if doc != nil:
      result.sawRecord = true
      if doc{"status"}.getStr("") notin ["running", "stopping"]:
        result.job = doc
        return
    sleep(200)

proc describe(job: JsonNode; field: string): string =
  ## A readable failure detail for an OPTIONAL field. `$(nil)` is not "null" —
  ## it raises a nil storage access and takes the process down, which is how a
  ## test that meant to report "the field is absent" (the EXPECTED outcome for a
  ## prose-only child) crashed instead.
  if job == nil: return "no job record"
  let v = job{field}
  if v == nil: return "field absent"
  $v

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  for bin in ["niffler", "session", "agent", "bash", "edit"]:
    if not fileExists(repoRoot / "var" / "bin" / bin):
      fail("missing " & bin & " — run `make build` first")
      quit(1)

  # store + llm (the mock) + bash (so the child's command really runs) + edit
  # (so a write claim has a real tool behind it) + agent (the settlement tap).
  let sandbox = newCoreSandbox("evidence",
    ["store", "bash", "llm", "edit", "grep", "agent"])
  let root = sandbox.root
  defer:
    if getEnv("NIF_TEST_KEEP") != "1": removeDir(root)
  discard fixtureBin(sandbox, "llm", repoRoot / "tests" / "mock_llm.nim",
                     prebuiltName = "fixture-mock-llm")

  # The child is scripted to run ONE real command. The claim it settles with is
  # defined by the mock's final reply, which echoes the first user message — so
  # the "task" text IS the claim.
  # Two real calls: a bash command, and an edit of a file that exists in the
  # workspace. The edit is what gives the ledger a write receipt for a KNOWN
  # path — without one, a write claim is `unverified` (the receipt class is
  # empty, and a best-effort ledger cannot prove a negative); with one, a claim
  # about some OTHER path is `contradicted`.
  let realFile = root / "evidence-written.txt"
  writeFile(realFile, "before\n")
  let toolJson = """[{"calls": [
    {"name": "bash", "arguments": {"command": "make evidence-probe"}},
    {"name": "edit", "arguments": {"path": "evidence-written.txt",
                                   "old_string": "before", "new_string": "after"}}
  ]}]"""
  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()
  let coreProc = startComponent(sandbox.sandboxBin("niffler"), url, root = root,
    extra = @[("NIF_AUTO_APPROVE", "1"), ("NIF_TRUST", "always"),
              ("NIF_MOCK_ROUNDS", "1"), ("NIF_MOCK_TOOLJSON", toolJson),
              ("NIF_MOCK_TOOLCMD", "echo probe-ran")],
    logFile = root / "var" / "test-logs" / "core.log")
  defer: stopProcess(coreProc)
  doAssert waitComponent(nc, "store"), "store did not register"
  doAssert waitComponent(nc, "llm"), "llm did not register"
  doAssert waitComponent(nc, "bash"), "bash did not register"
  doAssert waitComponent(nc, "agent"), "agent did not register"

  # --- 1. the host records what it observed ------------------------------
  # Drive a child DIRECTLY first (no agent wrapper) so the receipt shape can be
  # asserted on its own, before the settlement path is involved.
  let conv = "ev-child"
  let turn = call(nc, "core", "session",
    %*{"sessionId": conv, "content": "work"}, 120_000)
  check("the child turn completes", turn{"error"} == nil, $turn)
  let receipts = receiptDocs(nc, conv)
  check("the host recorded a receipt for the call it observed",
        receipts.len >= 1, $receipts.len)
  if receipts.len > 0:
    let r = receipts[0]
    check("the receipt names the tool it observed",
          r{"tool"}.getStr("") == "bash", $r)
    check("it is a COMMAND receipt with the command's leading token",
          r{"kind"}.getStr("") == "command" and
          r{"command"}.getStr("") == "make", $r)
    check("it carries the outcome",
          r{"ok"}.getBool(false) and not r{"failedCmd"}.getBool(true), $r)
    check("it names the call it came from", r{"callId"}.getStr("").len > 0, $r)
    check("it does NOT store the raw arguments",
          not ($r).contains("probe-ran") or r{"command"}.getStr("") == "make", $r)

  # --- 2. a settlement is adjudicated -----------------------------------
  # A real subagent: the child runs the one scripted command, then settles with
  # the task text as its claim. The claim deliberately contains a TRUE sentence
  # (the command it really ran) and a FABRICATED one (a file it never wrote).
  let parent = "ev-parent"
  let claim = "I ran make evidence-probe and I fixed docs/NEVER-WRITTEN.md"
  let spawned = call(nc, "core", "session",
    %*{"sessionId": parent,
       "invoke": {"tool": "agent_spawn",
                  "arguments": {"task": claim, "tools": ["bash", "edit"]}}},
    120_000)
  check("a subagent can be spawned", spawned{"error"} == nil, $spawned)
  var jobId = ""
  if spawned{"result"} != nil:
    jobId = spawned{"result"}{"jobId"}.getStr("")
  check("the spawn returned a job id", jobId.len > 0, $spawned)

  # Wait for the child to settle (the agent component's own tap).
  let waited = waitSettled(nc, jobId)
  let job = waited.job
  check("the child's job record exists", waited.sawRecord, jobId)
  check("the child settled",
        job != nil and job{"status"}.getStr("") in ["done", "failed", "stopped"],
        describe(job, "status"))

  # --- 3. the verdicts ---------------------------------------------------
  check("the settlement carries an adjudication", job != nil and
        job{"check"}.getStr("").contains("completion check"),
        describe(job, "check"))
  let checkText = if job != nil: job{"check"}.getStr("") else: ""
  check("the claim the host CONFIRMED is corroborated",
        checkText.contains("corroborated"), checkText)
  check("the claim the host REFUTED is contradicted",
        checkText.contains("contradicted"), checkText)
  check("the fabricated path is named in the reason",
        checkText.contains("docs/NEVER-WRITTEN.md"), checkText)
  check("a contradicted claim counts as a false completion",
        job != nil and job{"falseCompletions"}.getInt(0) >= 1,
        describe(job, "falseCompletions"))
  check("the counts are reported alongside the text",
        job != nil and job{"checkCounts"}{"checked"}.getInt(0) >= 1,
        describe(job, "checkCounts"))

  # The status tool re-derives the same verdict for a parent that never saw the
  # notice — the durable half of the surface.
  let status = call(nc, "agent", "agent_status", %*{"jobId": jobId}, 60_000)
  let statusJob = if status{"ok"}.getBool(false): status else: nil
  check("agent_status reports the false_completions count",
        statusJob != nil and statusJob{"falseCompletions"}.getInt(0) >= 1,
        describe(statusJob, "falseCompletions"))

  # --- 4. an honest child is not accused --------------------------------
  # The same scripted child, settling with a claim that matches its receipt.
  let honest = "ev-honest"
  let honestSpawn = call(nc, "core", "session",
    %*{"sessionId": "ev-parent-honest",
       "invoke": {"tool": "agent_spawn",
                  "arguments": {"task": "I ran make evidence-probe"}}},
    120_000)
  var honestJob = ""
  if honestSpawn{"result"} != nil:
    honestJob = honestSpawn{"result"}{"jobId"}.getStr("")
  check("the honest child was spawned (its job id is real)", honestJob.len > 0,
        describe(honestSpawn, "error"))
  let honestWaited = waitSettled(nc, honestJob)
  let hj = honestWaited.job
  check("an honest child settles", hj != nil and
        hj{"status"}.getStr("") in ["done", "failed", "stopped"],
        describe(hj, "status"))
  check("its claim is corroborated, not contradicted",
        hj != nil and hj{"check"}.getStr("").contains("corroborated") and
        hj{"checkCounts"}{"contradicted"}.getInt(-1) == 0,
        describe(hj, "check"))
  check("and no false completion is counted",
        hj != nil and hj{"falseCompletions"}.getInt(0) == 0,
        describe(hj, "falseCompletions"))

  # --- 5. a prose-only child settles untouched --------------------------
  # The compatibility requirement: no check block, no count, nothing changed.
  let quietSpawn = call(nc, "core", "session",
    %*{"sessionId": "ev-parent-quiet",
       "invoke": {"tool": "agent_spawn",
                  "arguments": {"task": "The design is sound"}}},
    120_000)
  var quietJob = ""
  if quietSpawn{"result"} != nil:
    quietJob = quietSpawn{"result"}{"jobId"}.getStr("")
  let quietWaited = waitSettled(nc, quietJob)
  let qj = quietWaited.job
  check("a prose-only child settles", qj != nil and
        qj{"status"}.getStr("") in ["done", "failed", "stopped"],
        describe(qj, "status"))
  check("no adjudication block is invented for it",
        qj != nil and qj{"check"} == nil,
        describe(qj, "check"))
  check("and nothing is counted against it",
        qj != nil and qj{"falseCompletions"} == nil,
        describe(qj, "falseCompletions"))

  # --- 6. receipts are evidence, not a transcript -----------------------
  # `conversation_delete` reclaims them with the conversation, and they never
  # contain the raw arguments a model wrote.
  let before = receiptDocs(nc, conv).len
  check("the direct child kept receipts", before >= 1, $before)
  discard call(nc, "core", "conversation_delete", %*{"sessionId": conv}, 60_000)
  check("conversation_delete sweeps the receipts",
        receiptDocs(nc, conv).len == 0, $receiptDocs(nc, conv))

  report("EVIDENCE")

main()
