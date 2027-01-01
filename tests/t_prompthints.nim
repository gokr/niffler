## t_prompthints — the frozen prompt names the context components.
##
## `goal`, `recall`, `repomap` (and `memory`) are all on-demand: without a line
## in the system prompt the model meets them only through a lucky `discover`,
## which is why a working component (the objective record) looked unused. Each
## registers ONE static sentence into the `after_instructions` slot through
## `systemprompt`'s prompt_hint tool, from its idle seam.
##
## Pins, through a real core:
##   * a new conversation's composed system prompt carries the hints;
##   * the hint is static capability text — no volatile state in the prefix.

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

proc main() =
  let repoRoot = getEnv("NIF_REPO_ROOT",
                        getEnv("NIF_ROOT", getAppDir().parentDir()))
  if not fileExists(resolveStoreBin(repoRoot)):
    fail("missing store binary — run `make build` first")
    quit(1)
  let sandbox2 = newCoreSandbox("ctxxprompt", ["store", "goal", "recall",
                                               "repomap", "memory",
                                               "systemprompt", "config"])
  let (server2, url2) = startNats()
  defer: stopServer(server2)
  var nc2 = waitConnect(url2)
  defer: nc2.close()
  var core2 = startComponent(sandbox2.sandboxBin("niffler"), url2,
    root = sandbox2.root,
    extra = @[("NIF_AUTO_APPROVE", "1")],
    logFile = sandbox2.root / "var" / "test-logs" / "core-hints.log")
  defer: core2.stopHard()
  doAssert waitComponent(nc2, "systemprompt"), "systemprompt did not register"
  doAssert waitComponent(nc2, "goal"), "goal did not register"
  doAssert waitComponent(nc2, "recall"), "recall did not register"
  # The idle seam registers the hints; give it a couple of ticks.
  var prompt = ""
  for i in 0 ..< 30:
    sleep(500)
    prompt = call(nc2, "systemprompt", "systemprompt",
      %*{"cwd": sandbox2.root}){"systemPrompt"}.getStr("")
    if prompt.contains("goal_set") and prompt.contains("context_recall") and
        prompt.contains("repo_map"):
      break
  check("goal announces itself in the frozen prompt",
        prompt.contains("goal_set") and prompt.contains("goal_status"),
        prompt[0 ..< min(400, prompt.len)])
  check("recall announces itself (recovery and release)",
        prompt.contains("context_recall") and prompt.contains("context_release"),
        prompt[0 ..< min(400, prompt.len)])
  check("repomap announces itself", prompt.contains("repo_map"),
        prompt[0 ..< min(400, prompt.len)])
  check("the hint is static capability text, not state",
        not prompt.contains("This conversation's objective is"),
        "volatile state leaked into the frozen prompt")

  report("PROMPT HINTS TEST")

main()
