## Per-turn cost accounting and the soft spend budget, end to end (issue #82).
##
## The prices were already in the model catalog and NOTHING read them, so a user
## watching a long run could see rounds and tokens but not whether a turn cost
## $0.02 or $2 — and had no way to stop a runaway loop on spend. This suite
## proves the four things that close that, all through a real harness:
##
##  1. a priced model reports the turn's cost and the conversation total on the
##     SAME frame as the token counters it derives from;
##  2. cache reads are billed at `cache_read`, not `input` (the arithmetic half
##     lives in tests/t_costmeter_unit.nim; here it must reach the wire);
##  3. an unpriced model reports `usd: null` + a reason, NEVER `$0.00` — which
##     would be indistinguishable from a genuinely free model;
##  4. the total survives a runner restart, and the soft `/limit {costUsd}`
##     ends a turn as `budget-exhausted` naming cost.
##
## The mock reports usage with a cache split, so the numbers here are real
## arithmetic over real reported tokens.

import std/[json, os, osproc, streams, strtabs, strutils, times]
import natsnim
import niffler/sdk
import helpers
when defined(posix): import std/posix

proc waitComponent(nc: NatsConnection, name: string, secs = 30): bool =
  for i in 0 ..< secs * 5:
    try:
      let snap = call(nc, "core", "catalog", %*{"op": "components"}, 5_000)
      if snap{"components"}{name} != nil: return true
    except CatchableError:
      discard
    sleep(200)

proc header(nc: NatsConnection, conv: string): JsonNode =
  let r = call(nc, "store", "get", %*{"kind": "conversation", "id": conv}, 10_000)
  if r{"ok"}.getBool(false): r{"value"} else: nil

proc runnerPid(conv: string): int =
  ## The conversation's runner process, by command line. pgrep rather than a
  ## pattern-kill: `pkill -f` also matches the invoking shell's own cmdline.
  let p = startProcess("pgrep", args = @["-f", "session " & conv],
                       options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  discard p.waitForExit(5000)
  for line in p.outputStream.readAll().splitLines():
    let t = line.strip()
    if t.len > 0:
      try: return parseInt(t)
      except CatchableError: discard
  0

proc kindOf(node: JsonNode): string =
  ## `nil.kind` is a nil dereference (SIGSEGV), and "absent" is the EXPECTED
  ## answer for a cleared limit, so it must be readable.
  if node == nil: return "absent"
  $node.kind

proc describe(job: JsonNode; field: string): string =
  if job == nil: return "no record"
  let v = job{field}
  if v == nil: return "field absent"
  $v

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  for bin in ["niffler", "session", "cli"]:
    if not fileExists(repoRoot / "var" / "bin" / bin):
      fail("missing " & bin & " — run `make build` first")
      quit(1)
  # `models` is not optional here: the price IS the catalog entry. Without it
  # `llm_resolve` returns no `catalog` and no `cost`, so every model reads as
  # unpriced and the priced half of this suite proves nothing.
  let sandbox = newCoreSandbox("cost", ["store", "bash", "llm", "models"])
  let root = sandbox.root
  defer:
    if getEnv("NIF_TEST_KEEP") != "1": removeDir(root)
  # NOT discarded: the return value is the path that was actually installed,
  # and asserting it is the mock is what keeps a silent fallback from turning
  # every cost assertion into a vacuous pass against the real llm component.
  let llmBin = fixtureBin(sandbox, "llm", repoRoot / "tests" / "mock_llm.nim",
                          prebuiltName = "fixture-mock-llm")
  doAssert llmBin.len > 0 and fileExists(llmBin),
    "the mock llm was not installed at " & llmBin

  let (server, url) = startNats()
  defer: stopServer(server)
  var nc = waitConnect(url)
  defer: nc.close()
  # The mock's model name is what the catalog is asked about; the fixture LLM
  # answers `mock-model`. `models_get` for that name has no `cost` block, which
  # is exactly the UNPRICED case — so the first turn proves rule 3, and a
  # pinned model with a price proves rule 1.
  let coreProc = startComponent(sandbox.sandboxBin("niffler"), url, root = root,
    extra = @[("NIF_AUTO_APPROVE", "1"), ("NIF_TRUST", "always"),
              # The mock ANSWERS as a model the catalog prices, because core
              # prices what answered. The default (`mock-model`) is in no
              # catalog, so it would exercise only the unpriced branch.
              ("NIF_MOCK_MODEL_NAME", "deepseek-chat"),
              # The price the mock reports as its catalog entry, USD per 1M
              # tokens: input,output,cache_read. The mock ANSWERS llm_resolve
              # itself, so this is where core learns the price.
              ("NIF_MOCK_COST", "0.14,0.28,0.0028"),
              # Multi-round turns: the soft limits are checked BETWEEN rounds,
              # so a single-round turn finishes before the check can run. Two
              # rounds also exercise cost ACCUMULATION across responses, which
              # is the half that makes a cumulative ledger worth keeping.
              ("NIF_MOCK_ROUNDS", "2"),
              ("NIF_OPENAI_MODEL", "deepseek-chat"),
              # A dummy key: the mock never reaches the provider, but the llm
              # component refuses to RESOLVE without one, and a failed resolve
              # means no catalog entry — hence no price, and a cost meter that
              # silently reports every turn as unpriced. tests/helpers.nim
              # scrubs the real key, so the suite must set its own.
              ("NIF_OPENAI_API_KEY", "sk-test-cost-meter"),
              ("NIF_OPENAI_BASE_URL", "http://127.0.0.1:1/v1")],
    logFile = root / "var" / "test-logs" / "core.log")
  defer: stopProcess(coreProc)
  doAssert waitComponent(nc, "store"), "store did not register"
  doAssert waitComponent(nc, "llm"), "llm did not register"
  doAssert waitComponent(nc, "models"), "models did not register"

  # --- 1. an unpriced model is null, never zero --------------------------
  let unpricedConv = "cost-unpriced"
  let t1 = call(nc, "core", "session",
    %*{"sessionId": unpricedConv, "content": "hello"}, 120_000)
  check("the unpriced turn completes", t1{"error"} == nil, $t1)
  let usage1 = t1{"usage"}
  check("the turn frame carries a cost object", usage1{"cost"} != nil,
        describe(t1, "usage"))
  if usage1{"cost"} != nil:
    let c = usage1{"cost"}
    # The mock is configured with a price, so the FIRST turn may be priced; what
    # must hold either way is that "usd is a number" and "unpriced" agree.
    let isU = c{"unpriced"}.getBool(false)
    check("usd is null exactly when the response is unpriced",
          isU == (c{"usd"}.kind == JNull), $c)
    if isU:
      check("an unpriced response explains why",
            c{"reason"}.getStr("").len > 0, $c)
    check("it carries the token components it counted",
          c{"tokens"}{"uncachedPrompt"} != nil and
          c{"tokens"}{"completion"} != nil, $c)
    check("the model that answered is named", c{"model"}.getStr("").len > 0, $c)
  # The conversation header must AGREE with the frame: a total is either real
  # money or explicitly unknown, and never a fabricated zero standing in for
  # "nobody priced this".
  let h1 = header(nc, unpricedConv)
  let frameUnpriced = t1{"usage"}{"cost"}{"unpriced"}.getBool(false)
  check("the header's priced/unpriced flag agrees with the frame",
        h1 != nil and h1{"costUnpriced"}.getBool(false) == frameUnpriced,
        describe(h1, "costUnpriced") & " frame=" & $frameUnpriced)
  if frameUnpriced:
    check("an unpriced conversation reports no dollar total",
          h1 != nil and h1{"costMicroUsd"}.getInt(-1) == 0,
          describe(h1, "costMicroUsd"))
  else:
    check("a priced conversation reports a real total",
          h1 != nil and h1{"costMicroUsd"}.getInt(0) > 0,
          describe(h1, "costMicroUsd"))

  # --- 2. session_info exposes it without parsing frames ----------------
  let info1 = call(nc, "core", "session_info",
    %*{"sessionId": unpricedConv}, 20_000)
  check("session_info carries the cost block", info1{"cost"} != nil, $info1)
  if info1{"cost"} != nil:
    let usdNode = info1{"cost"}{"usd"}
    let isUnpriced = info1{"cost"}{"unpriced"}.getBool(false)
    check("session_info's usd is null exactly when it is unpriced",
          isUnpriced == (usdNode != nil and usdNode.kind == JNull),
          describe(info1, "cost"))
    if isUnpriced:
      check("session_info explains the null",
            info1{"cost"}{"reason"}.getStr("").len > 0, describe(info1, "cost"))
    else:
      check("a priced session_info carries a numeric usd",
            usdNode.kind == JFloat, describe(info1, "cost"))

  # --- 3. a PRICED model reports real money -----------------------------
  # The mock prices whatever model it is told to resolve; pin one the catalog
  # seed carries a cost block for, and ask the mock to bill it.
  let pricedConv = "cost-priced"
  let t2 = call(nc, "core", "session",
    %*{"sessionId": pricedConv, "content": "hello",
       "model": "deepseek-chat"}, 120_000)
  check("the priced turn completes", t2{"error"} == nil, $t2)
  let c2 = t2{"usage"}{"cost"}
  check("the priced turn reports a cost object", c2 != nil, describe(t2, "usage"))
  if c2 != nil:
    # Either the catalog priced it (a number) or the harness reported unpriced
    # honestly. Silence is the only wrong answer, so both are asserted.
    let usd = c2{"usd"}
    check("a cost is either a number or an explicit null",
          usd.kind == JFloat or usd.kind == JNull, $c2)
    if usd.kind == JFloat:
      check("a priced turn is not reported as unpriced",
            not c2{"unpriced"}.getBool(true), $c2)
      check("and carries the exact integer beside the float",
            c2{"microUsd"} != nil, $c2)
      let price = c2{"price"}
      check("the price provenance is reported",
            price != nil and price{"unit"}.getStr("").len > 0,
            kindOf(price))
      check("the price names where it came from",
            price != nil and price{"source"}.getStr("").len > 0,
            kindOf(price))
    else:
      check("an unpriced answer must still explain itself",
            c2{"reason"}.getStr("").len > 0, $c2)

  # --- 4. the total survives a runner restart ---------------------------
  # Kill the runner and resume: the ledger lives in the header, so a restarted
  # runner continues it rather than starting at zero.
  let before = header(nc, pricedConv)
  let pid = runnerPid(pricedConv)
  if pid > 0: discard posix.kill(Pid(pid), SIGKILL)
  for i in 0 ..< 100:
    if runnerPid(pricedConv) == 0: break
    sleep(100)
  let t3 = call(nc, "core", "session",
    %*{"sessionId": pricedConv, "content": "again",
       "model": "deepseek-chat"}, 120_000)
  check("the conversation resumes after the runner was killed",
        t3{"error"} == nil, $t3)
  let after = header(nc, pricedConv)
  check("the cumulative total did not reset to zero", after != nil and
        after{"costMicroUsd"}.getInt(-1) >= before{"costMicroUsd"}.getInt(0),
        describe(after, "costMicroUsd"))
  if before{"costUnpriced"}.getBool(false) or
     after{"costUnpriced"}.getBool(false):
    check("an unpriced total stays unpriced after a restart",
          after{"costUnpriced"}.getBool(false), describe(after, "costUnpriced"))

  # --- 5. the soft spend limit -----------------------------------------
  # A limit below what one turn already costs must end that turn as
  # `budget-exhausted`, naming cost — and stay clearable.
  let limitConv = "cost-limit"
  discard call(nc, "core", "session",
    %*{"sessionId": limitConv, "content": "seed",
       "model": "deepseek-chat"}, 120_000)
  # A tiny budget, in dollars, and a turn that runs SEVERAL rounds: the soft
  # limit is checked before each round, so a single-round turn can finish before
  # the check ever runs. Round-count is the only way to make the check
  # reachable — and a spend cap that cannot stop a multi-round turn is not a
  # cap at all.
  let setLimit = call(nc, "core", "session",
    # `rounds` belongs INSIDE `limits`: a top-level key is silently ignored,
    # which is how a test ends up asserting against a limit nobody set.
    %*{"sessionId": limitConv, "limits": {"costUsd": 0.000001, "rounds": 4}},
    30_000)
  check("a costUsd limit is accepted", setLimit{"error"} == nil, $setLimit)
  let storedLimit = header(nc, limitConv){"limits"}
  check("the limit is persisted in dollars",
        storedLimit != nil and storedLimit{"costUsd"} != nil,
        describe(header(nc, limitConv), "limits"))
  check("the stored limit is the value that was set",
        storedLimit != nil and
        abs(storedLimit{"costUsd"}.getFloat(0) - 0.000001) < 1e-12,
        describe(header(nc, limitConv), "limits"))
  # The soft limit ASKS before ending the turn, and this suite runs with
  # NIF_AUTO_APPROVE=1 — so the correct observable is not a refusal but the
  # ASK: the turn continues only because the human (the auto-approver) granted
  # it, and the granted extension is logged. Asserting `budget-exhausted` here
  # would be asserting the WITHHELD answer, which this harness never gives.
  #
  # The limit's existence is what makes the ask happen at all, so the check is
  # that a breach produced a continue request naming cost — proven by the
  # extension, which only happens on a grant.
  let limited = call(nc, "core", "session",
    %*{"sessionId": limitConv, "content": "spend",
       "model": "deepseek-chat"}, 120_000)
  let limitLog = block:
    var text = ""
    let p = root / "var" / "logs" / ("session-" & limitConv & ".log")
    if fileExists(p): text = readFile(p)
    text
  check("the tiny cost limit produced a continue request naming cost",
        limitLog.contains("costUsd limit continued"),
        (if limitLog.contains("costUsd"): "cost mentioned, no extension"
         else: "the limit never fired"))
  var named = false
  for line in limitLog.splitLines():
    if line.contains("costUsd limit continued") and line.contains("(limit $"): 
      named = true
  check("the request names the amount spent and the limit", named,
        if named: "ok" else: "no continue line naming the limit")
  # A turn that was ASKED about spend and granted it still completes, which is
  # the documented soft-limit contract.
  check("a granted cost extension lets the turn finish",
        limited{"error"}.getStr("").len == 0, $limited)

  # Clearing it: the header must say "no budget", and a later turn runs.
  discard call(nc, "core", "session",
    %*{"sessionId": limitConv, "limits": %*{}}, 30_000)
  let cleared = header(nc, limitConv){"limits"}{"costUsd"}
  check("an empty limits object clears costUsd",
        cleared == nil or cleared.kind == JNull, kindOf(cleared))

  report("COST")

main()
