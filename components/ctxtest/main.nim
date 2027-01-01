## ctxtest — test-only component for the nested-call proxy (tests/t_nested.nim).
##
## Not in the manifest; compiled and started by the test itself. Provides:
## - a stub `chat` LLM: turn 1 returns one tool call to `ctxecho`, turn 2
##   finishes the turn — so a conversation runs without a real LLM;
## - `ctxecho` (x-harness.sessionContext): from inside the live turn it
##   exercises the nested-call proxy on svc.session.<id>.tool — one call with
##   the live lease (must succeed through to the bash component), one with a
##   bogus lease, and one targeting a hidden core tool. The evidence comes
##   back in the tool result so the test can assert on all three.

import std/[json, os, osproc, sequtils, strutils, tables, times]
import natsnim
import niffler/sdk

let comp = newComponent("ctxtest", "0.1.0", "Test fixture component for context-management contract tests.")

var chatStage = initTable[string, int]()
  ## sessionId -> chat calls served (single-threaded SDK poll loop)
var cntChild = ""
  ## The subagent child a `cnt-*` parent started, remembered across the
  ## parent's turns so the continuation script can name it (the stub reads
  ## the agent_run/agent_spawn RESULT from the parent transcript the same
  ## way the tests do — see rememberCnt below).

proc lastChildSession(messages: JsonNode): string =
  ## The most recent `agent-…` session id in a parent transcript — the stub's
  ## way of remembering which child a `cnt-*` parent started (the parent's
  ## agent_run/agent_spawn tool RESULT carries it; the tests read the same
  ## field from the store). Tool results are JSON strings INSIDE the message
  ## list, so their quotes are escaped in ($messages) — flatten first.
  if messages == nil: return ""
  let text = ($messages).replace("\\", "")
  var at = 0
  while true:
    let marker = text.find("\"sessionId\":\"agent-", at)
    if marker < 0: break
    let start = marker + "\"sessionId\":\"".len
    var stop = start
    while stop < text.len and text[stop] != '"': inc stop
    result = text[start ..< stop]
    at = stop

proc toolCall(id, name: string, args: JsonNode): JsonNode =
  ## One assistant tool-call turn for the stub LLM.
  %*{"content": "",
     "tool_calls": %*[{"id": id, "type": "function",
                       "function": {"name": name,
                                    "arguments": $args}}]}

comp.tool(%*{"hidden": true}):
  proc chat(messages: JsonNode = nil, tools: JsonNode = nil,
            sessionId: string = "", stream: bool = false,
            reasoning_effort: string = ""): JsonNode =
    ## Stub LLM surface for the session runner. Scripted per session kind:
    ## - agent-* sessions (real subagent children): depth-guard attempt,
    ##   then bash work, then final reply.
    ## - "agt-parent": agent_run tool call, then final reply. Responses
    ##   carry a model ECHO ("echo-model") like a real provider's reply
    ##   names what served (DeepSeek echoes "deepseek-flash"): tests assert
    ##   the echo never becomes a child's explicit model pin.
    ## - "agt-inherit": same, for the explicit-pin inheritance test.
    ## - "sp-*": echo the conversation's system message (messages[0]) as the
    ##   final reply — t_systemprompt asserts on what the LLM actually saw.
    ## - anything else (t_nested): ctxecho probe, then final reply.
    let stage = chatStage.mgetOrPut(sessionId, 0)
    chatStage[sessionId] = stage + 1
    if sessionId == "process-direct-owner":
      if stage == 0:
        return toolCall("start-owned", "invoke", %*{"tool": "process_start",
          "arguments": {"command": "sleep 1; echo owned-completion"}})
      if stage == 1:
        sleep(2000) # completion arrives while the LLM's final reply is pending
        return %*{"content": "process-first-reply"}
      return %*{"content": "process-notice-folded"}
    if sessionId == "hb-busy":
      sleep(8000)
      return %*{"content": "human-turn-done"}
    if sessionId.startsWith("agent-"):
      # hook steering (t_hooks_veto): a child whose task carries the marker
      # runs the command the operator's policy forbids, so the test can prove
      # a delegated child meets the SAME gate as its parent.
      if messages != nil and ($messages).contains("HOOK_RM"):
        case stage
        of 0: return toolCall("hookrm", "bash",
                    %*{"command": "rm -rf /tmp/hook-child-target"})
        else: return %*{"content": "hook-child-done"}
      # forced LLM failure: a task carrying the marker makes the child's
      # chat raise — the runner turns that into a turnError, and agent_run
      # must report it as a failure, not a successful text reply
      if messages != nil and ($messages).contains("FORCE_LLM_FAILURE"):
        raise newException(CatchableError, "llm exploded")
      # reasoning-effort passthrough: echo what the runner forwarded
      if messages != nil and ($messages).contains("ECHO_THINKING"):
        return %*{"content": "thinking:" & reasoning_effort}
      # token-budget scripting: every reply reports 10100 total tokens, so
      # a maxTokens 15000 cap allows exactly two rounds (10100 < 15000,
      # 20200 >= 15000) and the third round must be refused before the LLM
      # call — proving the budget is enforced on provider-reported usage
      let bigTokens = messages != nil and ($messages).contains("BIG_TOKENS")
      proc withUsage(r: JsonNode): JsonNode =
        if bigTokens:
          r["usage"] = %*{"prompt_tokens": 10000,
                           "completion_tokens": 100,
                           "total_tokens": 10100}
        r
      # hybrid example child (t_fabric): the fabric program delegates the
      # judgment part here — run the mechanical probe in this session, then
      # reply; proves the child ran tools in its own conversation
      if messages != nil and ($messages).contains("bridge frame types"):
        if stage == 0:
          return withUsage(toolCall("t1", "bash",
                          %*{"command": "echo agent-ok"}))
        return withUsage(%*{"content": "subagent-done"})
      # slow child for the stop test: the stub chat itself sleeps — the
      # stop must land while this LLM round is in flight (between-rounds
      # cancel checks at the next round top and at the would-stop point)
      # continuation child (tests/t_agentcont.nim): prove the follow-up
      # reached the SAME conversation. CNT_IGNORED is checked FIRST: both
      # markers persist in the transcript, and the LATER turn's task must
      # win (the CNT_IGNORED turn still contains turn 2's CNT_FOLLOWUP).
      if messages != nil and ($messages).contains("CNT_IGNORED"):
        return %*{"content": "cnt-final"}
      if messages != nil and ($messages).contains("CNT_FOLLOWUP"):
        return %*{"content": "cnt-saw-followup"}
      # busy-test child (tests/t_agentcont.nim): the slowness must NOT live
      # in this chat handler — the stub LLM is single-threaded, so a sleeping
      # chat would block the PARENT's next chat round and the parent's
      # agent_run could not dispatch until the child was already done. A long
      # TOOL round keeps the child mid-turn while this handler returns at
      # once, leaving the stub free to serve the parent.
      if messages != nil and ($messages).contains("CNT_SLOW_BASH"):
        if stage == 0:
          return toolCall("t1", "bash", %*{"command": "sleep 8"})
        return %*{"content": "cnt-slow-bash-done"}
      if messages != nil and ($messages).contains("SLOW_CHILD"):
        if stage == 0:
          sleep(8000)
          return %*{"content": "slow-done"}
        return %*{"content": "slow-done"}
      # wake-budget children (tests/t_agentwake.nim): the TEST decides when
      # each child settles, through a marker FILE named in the task.
      #
      # The wait is a sequence of SHORT tool rounds, not one blocking bash
      # command. A command that waits for the gate (`while [ ! -e gate ]`)
      # holds the bash component's handler for as long as the gate stays
      # shut, and the SDK pump serves a queued command re-entrantly inside
      # it: three children waiting that way NEST, the youngest wait sits on
      # top of the stack and blocks the other two until its own 120s timeout
      # — the opposite of the one-at-a-time order the budget counts. A short
      # `sleep 0.4` round returns at once, so every child's gate check runs
      # promptly and the test's ordering is the ordering that happens.
      if messages != nil and ($messages).contains("WAKE_STAGGER"):
        var gate = ""
        block:
          let text = ($messages)
          let at = text.find("WAKE_STAGGER ")
          if at >= 0:
            let start = at + "WAKE_STAGGER ".len
            var stop = start
            while stop < text.len and text[stop] notin {' ', '"', '\n', '\\'}: inc stop
            if stop > start: gate = text[start ..< stop]
        if gate.startsWith("/"):
          if fileExists(gate) or stage >= 200:
            return %*{"content": "wake-stagger-done"}
          return toolCall("g" & $stage, "bash", %*{"command": "sleep 0.4"})
        # legacy numeric form (seconds): one sleep, then done
        if stage == 0:
          return toolCall("t1", "bash",
            %*{"command": "sleep " & (if gate.len > 0: gate else: "2")})
        return %*{"content": "wake-stagger-done"}
      # slow child whose delay is a TOOL call (bash sleep 30 + a marker
      # touch): the stop must abandon the in-flight dispatch immediately
      # AND the bash side-channel must kill the command's process group —
      # an orphaned sleep would still touch the marker and still be found
      # by pgrep long after the job terminalized
      if messages != nil and ($messages).contains("SLOW_BASH"):
        if stage == 0:
          let marker = getEnv("NIF_ROOT", getCurrentDir()) / "var" /
                       "slowbash-marker"
          return toolCall("t1", "bash",
                          %*{"command": "sleep 30 && touch " &
                              quoteShell(marker)})
        return withUsage(%*{"content": "slow-bash-done"})
      # fabric-cancellation scripts (t_fabric_cancel): the child turn runs
      # a fabric program that loops forever (FAB_BUSY, logg proves
      # liveness), finishes immediately (FAB_QUICK), or blocks inside a
      # nested bash sleep (FAB_SLOWBASH). The test stops the job mid-run
      # and asserts the guest — and any nested process tree — ends.
      if messages != nil and ($messages).contains("FAB_BUSY"):
        if stage == 0:
          let busy = "import fabricguest\n" &
            "var i = 0\nvar logs = 0\n" &
            "while true:\n" &
            "  inc i\n" &
            "  if i mod 2000000 == 0 and logs < 50:\n" &
            "    inc logs\n" &
            "    logg(\"fab-busy \" & $logs)\n"
          return toolCall("t1", "fabric",
                          %*{"code": busy, "timeoutMs": 60000})
        return %*{"content": "fab-busy-done"}
      if messages != nil and ($messages).contains("FAB_QUICK"):
        if stage == 0:
          return toolCall("t1", "fabric",
            %*{"code": "import fabricguest\n" &
                "finish(jobj(jpair(\"quick\", jesc(\"fab-quick-ok\"))))\n"})
        return %*{"content": "fab-quick-done"}
      if messages != nil and ($messages).contains("FAB_SLOWBASH"):
        if stage == 0:
          let marker = getEnv("NIF_ROOT", getCurrentDir()) / "var" /
                       "fab-slowbash-marker"
          let prog = "import fabricguest\n" &
            "let r = callTool(\"bash\", jobj(jpair(\"command\", jesc(\"" &
            "sleep 30 && touch " & quoteShell(marker) & "\"))))\n" &
            "finish(jesc(r))\n"
          return toolCall("t1", "fabric",
                          %*{"code": prog, "timeoutMs": 60000})
        return %*{"content": "fab-slowbash-done"}
      case stage
      of 0: return withUsage(toolCall("t1", "agent_run",
                                    %*{"task": "try to spawn"}))
      of 1: return withUsage(toolCall("t2", "bash",
                                    %*{"command": "echo agent-ok"}))
      else: return withUsage(%*{"content": "subagent-done"})
    if sessionId == "agt-parent":
      var r: JsonNode
      if stage == 0:
        r = toolCall("t1", "agent_run",
                     %*{"task": "echo agent-ok via a subagent"})
      else:
        r = %*{"content": "agent-turn-done"}
      r["model"] = %"echo-model"
      return r
    if sessionId == "agt-hookparent":
      # t_hooks_veto: delegate a child that runs the forbidden command.
      if stage == 0:
        return toolCall("t1", "agent_run",
                        %*{"task": "HOOK_RM then report"})
      return %*{"content": "hook-parent-done"}
    if sessionId == "agt-inherit" or sessionId == "agt-inherit-grant":
      # Each of these parents spawns a child on its FIRST turn only. A test that
      # wants a second spawn uses a second session id rather than a second turn:
      # the stage counter is per conversation, so "turn 2 spawns again" would
      # have to be scripted separately and adds nothing.
      var r: JsonNode
      if stage == 0:
        # No `cwd`: the child must INHERIT this conversation's workspace. That
        # is the whole point — before inheritance existed core fell back to the
        # harness root, which is a property of the machine, not of the work.
        r = toolCall("t1", "agent_run",
                     %*{"task": "echo agent-ok via an inheriting subagent"})
      else:
        r = %*{"content": "agent-turn-done"}
      r["model"] = %"echo-model"
      return r
    if sessionId == "agt-inherit-cwd":
      # An EXPLICIT cwd must beat inheritance, so a parent can place a child in
      # a worktree. The path is baked at compile time from the test's env (the
      # sandbox root differs per run).
      var r: JsonNode
      if stage == 0:
        let target = getEnv("CTXTEST_EXPLICIT_CWD", "")
        var args = %*{"task": "echo agent-ok in an explicit tree"}
        if target.len > 0: args["cwd"] = %target
        r = toolCall("t1", "agent_run", args)
      else:
        r = %*{"content": "agent-turn-done"}
      r["model"] = %"echo-model"
      return r
    if sessionId == "agt-llmfail":
      if stage == 0:
        return toolCall("t1", "agent_run",
                        %*{"task": "FORCE_LLM_FAILURE then report"})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-tier":
      if stage == 0:
        return toolCall("t1", "agent_run",
                        %*{"task": "echo tiered agent-ok", "modelTier": "strong"})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-spawn":
      if stage == 0:
        return toolCall("t1", "agent_spawn",
                        %*{"task": "echo agent-ok via a background subagent"})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-spawnfail":
      if stage == 0:
        return toolCall("t1", "agent_spawn",
                        %*{"task": "FORCE_LLM_FAILURE then report"})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-stop":
      if stage == 0:
        # spawn a child whose turn takes a deliberate tool round: the stop
        # test cancels it while that round runs (between-rounds cancel)
        return toolCall("t1", "agent_spawn",
                        %*{"task": "SLOW_CHILD take your time"})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-think":
      if stage == 0:
        return toolCall("t1", "agent_run",
                        %*{"task": "ECHO_THINKING and report",
                           "thinking": "high"})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-budget":
      if stage == 0:
        return toolCall("t1", "agent_spawn",
                        %*{"task": "SLOW_CHILD take your time",
                           "timeoutMs": 2000})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-midtool":
      if stage == 0:
        # spawn a child whose turn is blocked in a long bash command when
        # the stop lands: the runner must stop WAITING for the tool
        # (TurnCancelled) instead of running out the tool's duration
        return toolCall("t1", "agent_spawn",
                        %*{"task": "SLOW_BASH take your time"})
      return %*{"content": "agent-turn-done"}
    if sessionId == "fcs-busy":
      # fabric-cancellation parent: spawn a child whose turn runs a fabric
      # program that loops forever; the test stops the child job mid-run
      if stage == 0:
        return toolCall("t1", "agent_spawn",
                        %*{"task": "FAB_BUSY loop forever"})
      return %*{"content": "fcs-parent-done"}
    if sessionId == "fcs-quick":
      # queued-run isolation: a second child whose fabric program finishes
      # immediately — it must still run to completion after the busy run
      # of fcs-busy is cancelled, and must not be cancelled itself
      if stage == 0:
        return toolCall("t1", "agent_spawn",
                        %*{"task": "FAB_QUICK finish immediately"})
      return %*{"content": "fcs-parent-done"}
    if sessionId == "fcs-slowbash":
      # nested-bridge cancellation: the child's fabric program blocks
      # inside a nested bash sleep 30; stopping the job must kill the
      # guest AND the nested bash process tree (no marker, no orphan)
      if stage == 0:
        return toolCall("t1", "agent_spawn",
                        %*{"task": "FAB_SLOWBASH sleep via the bridge"})
      return %*{"content": "fcs-parent-done"}
    if sessionId in ["agt-defined-run", "agt-defined-spawn"]:
      if stage == 0:
        return toolCall("t1", (if sessionId.endsWith("spawn"): "agent_spawn" else: "agent_run"),
                        %*{"agent": "reviewer", "task": "review this", "thinking": "low"})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-allow":
      if stage == 0:
        # allowlist scoping: the child may dispatch only session_info, so
        # its scripted bash call must be rejected at the dispatch gate
        return toolCall("t1", "agent_run",
                        %*{"task": "try bash then report",
                           "tools": ["session_info"]})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-rounds":
      if stage == 0:
        # round budget: the child's scripted loop wants 3 rounds; with
        # maxRounds 2 the third round never happens
        return toolCall("t1", "agent_run",
                        %*{"task": "echo agent-ok via a subagent",
                           "maxRounds": 2})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-calls":
      if stage == 0:
        # call budget: the child's scripted loop wants 2 dispatches (depth
        # guard, bash); with maxCalls 1 the bash dispatch must be refused
        return toolCall("t1", "agent_run",
                        %*{"task": "run bash then report",
                           "maxCalls": 1})
      return %*{"content": "agent-turn-done"}
    if sessionId == "agt-tokens":
      if stage == 0:
        # token budget: the stub reports 10100 total tokens per round;
        # maxTokens 15000 allows two rounds, the third must be refused
        return toolCall("t1", "agent_run",
                        %*{"task": "BIG_TOKENS report",
                           "maxTokens": 15000})
      return %*{"content": "agent-turn-done"}
    if sessionId.startsWith("cnt-main"):
      # continuation parent (tests/t_agentcont.nim): two stub stages per
      # parent turn — even = the agent tool call, odd = the closing content.
      # The parent drives one child across three turns: fresh, continuation,
      # continuation-with-ignored-overrides + close.
      cntChild = lastChildSession(messages)
      if stage == 0:
        return toolCall("t1", "agent_run",
                        %*{"task": "echo agent-ok via a subagent",
                           "model": "mock-model"})
      if stage == 2:
        return toolCall("t2", "agent_run",
                        %*{"task": "CNT_FOLLOWUP report what you were told",
                           "session": cntChild})
      if stage == 4:
        return toolCall("t3", "agent_run",
                        %*{"task": "CNT_IGNORED final report",
                           "session": cntChild, "model": "other-model",
                           "maxRounds": 1, "close": true})
      return %*{"content": "cont-parent-done"}
    if sessionId == "cnt-busy":
      # busy refusal: turn 1 spawns a SLOW child in the background; turn 2
      # tries to continue it while it is mid-turn and must get `busy`.
      cntChild = lastChildSession(messages)
      if stage == 0:
        return toolCall("t1", "agent_spawn",
                        %*{"task": "CNT_SLOW_BASH run the slow thing"})
      if stage == 2:
        return toolCall("t2", "agent_run",
                        %*{"task": "CNT_FOLLOWUP nudge",
                           "session": cntChild})
      return %*{"content": "busy-parent-done"}
    if sessionId == "cnt-fail":
      # fail-closed authorizations, one per turn: unknown session, self, a
      # lineage record with no parent (root), then a fresh spawn whose child
      # gets closed and whose further continuation must refuse.
      cntChild = lastChildSession(messages)
      if stage == 0:
        return toolCall("t1", "agent_run",
                        %*{"task": "CNT_FOLLOWUP x",
                           "session": "agent-does-not-exist"})
      if stage == 2:
        return toolCall("t2", "agent_run",
                        %*{"task": "CNT_FOLLOWUP x",
                           "session": "cnt-fail"})
      if stage == 4:
        return toolCall("t3", "agent_run",
                        %*{"task": "CNT_FOLLOWUP x",
                           "session": "cnt-fake-root"})
      if stage == 6:
        return toolCall("t4", "agent_spawn",
                        %*{"task": "echo agent-ok via a background subagent"})
      if stage == 8:
        return toolCall("t5", "agent_run",
                        %*{"task": "CNT_FOLLOWUP close it",
                           "session": cntChild, "close": true})
      if stage == 10:
        return toolCall("t6", "agent_run",
                        %*{"task": "CNT_FOLLOWUP again",
                           "session": cntChild})
      return %*{"content": "fail-parent-done"}
    if sessionId.startsWith("cnt-spawn"):
      # background continuation: turn 1 spawns fresh; turn 2 QUEUES another
      # turn for the same child via agent_spawn {session}; turn 3 queues a
      # turn AND closes the child (applied after the turn settles); turn 4
      # runs a FRESH one-shot child with close (synchronous close).
      cntChild = lastChildSession(messages)
      if stage == 0:
        return toolCall("t1", "agent_spawn",
                        %*{"task": "echo agent-ok via a background subagent"})
      if stage == 2:
        return toolCall("t2", "agent_spawn",
                        %*{"task": "CNT_FOLLOWUP background nudge",
                           "session": cntChild})
      if stage == 4:
        return toolCall("t3", "agent_spawn",
                        %*{"task": "CNT_FOLLOWUP last one",
                           "session": cntChild, "close": true})
      if stage == 6:
        return toolCall("t4", "agent_run",
                        %*{"task": "echo agent-ok via a subagent",
                           "close": true})
      return %*{"content": "spawncont-parent-done"}
    if sessionId == "frk-cut":
      # dedicated balanced-cut parent (tests/t_agentfork.nim): stage 0 is a
      # plain completed turn; stage 2 forks lastK(1) — the test plants a
      # dangling in-flight turn in between.
      if stage == 0:
        return toolCall("t1", "agent_run",
                        %*{"task": "FRKCUT a plain completed turn"})
      if stage == 2:
        return toolCall("t2", "agent_run",
                        %*{"task": "FRKCUT fork the last completed turn",
                           "fork": {"lastK": 1}})
      return %*{"content": "cut-done"}
    if sessionId == "frk-cut2":
      # a fresh parent whose transcript STARTS with planted dangling
      # records (the test writes them): its fork must fail closed
      if stage == 0:
        return toolCall("t1", "agent_run",
                        %*{"task": "FRKCUT2 plain completed turn"})
      if stage == 2:
        return toolCall("t2", "agent_run",
                        %*{"task": "FRKCUT2 fork the corrupted history",
                           "fork": {"lastK": 1}})
      return %*{"content": "cut2-done"}
    if sessionId.startsWith("frk-"):
      # fork parents (tests/t_agentfork.nim). Turn 1 builds history: the
      # marker task gives the transcript a known needle; the reply proves the
      # turn completed. Later turns fork per the script.
      cntChild = lastChildSession(messages)
      if stage == 0:
        return toolCall("t1", "agent_run",
                        %*{"task": "FRKORIGIN the lighthouse burns amber " &
                                        "and the ledger disagrees " &
                                        "with the tide table"})
      if stage == 2:
        # turn 2: a SECOND completed turn, so lastK/maxChars have something
        # to cut against; its task carries a second needle.
        return toolCall("t2", "agent_run",
                        %*{"task": "FRKSECOND recount the harbor fees " &
                                        "against the manifest"})
      if stage == 4:
        # turn 3: the fork itself — full history
        return toolCall("t3", "agent_run",
                        %*{"task": "FRKFORKED summarize what you inherited",
                           "fork": true})
      if stage == 6:
        return toolCall("t4", "agent_run",
                        %*{"task": "FRKLASTK report the last two turns only",
                           "fork": {"lastK": 1}})
      if stage == 8:
        # maxChars too small for even one turn → fail closed
        return toolCall("t5", "agent_run",
                        %*{"task": "FRKTINY try a tiny fork",
                           "fork": {"maxChars": 10}})
      if stage == 10:
        # fork + session → refused (a fork is a birth, not a continuation);
        # frkChild is the forked child from stage 4
        return toolCall("t6", "agent_run",
                        %*{"task": "FRKCONT try continuing with a fork",
                           "session": cntChild, "fork": true})
      if stage == 12:
        # forked child with a scoped toolset: the allowlist must come from
        # THIS call, not from the parent conversation
        return toolCall("t7", "agent_run",
                        %*{"task": "FRKTOOLS run with a scoped toolset",
                           "fork": true, "tools": ["bash"]})
      return %*{"content": "fork-parent-done"}
    if sessionId.startsWith("ntc-"):
      # settlement-notice parents (tests/t_agentnotice.nim): spawn a
      # background child, then finish the turn. The child settles after the
      # parent's turn is over, so the notice takes the pull lane.
      # ntc-fail spawns a child whose LLM explodes: a job with NO reply, so
      # its notice must carry no fabricated summary.
      # ntc-hold (tests/t_agentwake.nim) is deterministic, not a race: the
      # stub itself injects a notice onto the parent's steer channel DURING
      # its (final) response, so the would-stop drain must find it and hold
      # the turn open for one more round — which is this line's stage 1.
      if sessionId == "ntc-hold":
        if stage == 0:
          # The record exists BEFORE the steer publish (the producer's own
          # order), so the drain can retire it by id after it folds the
          # notice — and it is written here, at stage 0, so the turn's opening
          # pull drain has already run and cannot fold it early.
          let holdId = "ntc-hold:000001"
          try:
            discard comp.storePut("agentnotice", holdId,
              %*{"v": 1, "parent": "ntc-hold", "jobId": "hold-job",
                 "child": "hold-child", "status": "done", "replyBytes": 11,
                 "fullReplyIn": "agent_status", "createdAt": epochTime(),
                 "summary": "hold notice"}, timeoutMs = 10_000)
          except CatchableError:
            discard
          comp.emit("svc.session.ntc-hold.steer",
                    %*{"notice": {"kind": "subagent-settled",
                                   "jobId": "hold-job",
                                   "child": "hold-child",
                                   "status": "done",
                                   "noticeId": holdId,
                                   "summary": "hold notice"}})
          sleep(300)          # let the steer publish land before we return
          return %*{"content": "hold-first"}
        return %*{"content": "notice-parent-done"}
      if sessionId == "ntc-budget":
        # wake-budget parent (tests/t_agentwake.nim): three children, each
        # waiting on its own marker file so the TEST staggers the settlements
        # (0=no gate → legacy sleep form). One wake turn then drains exactly
        # one notice before the next child settles.
        if stage < 3:
          let gate = getEnv("NIF_WAKE_GATE_" & $stage, "")
          let task = if gate.len > 0: "WAKE_STAGGER " & gate & " take your time"
                     else: "WAKE_STAGGER " & $(2 + stage * 3) & " take your time"
          return toolCall("t" & $stage, "agent_spawn", %*{"task": task})
        return %*{"content": "notice-parent-done"}
      if stage == 0:
        let task = if sessionId == "ntc-fail":
                     "FORCE_LLM_FAILURE then report"
                   else: "echo agent-ok via a background subagent"
        return toolCall("t1", "agent_spawn", %*{"task": task})
      return %*{"content": "notice-parent-done"}
    if sessionId == "lst-multi":
      # roster parent (tests/t_agentnotice.nim): three children so the
      # listing has a running one and two finished ones; the last stage
      # calls agent_list from INSIDE the turn, which is the only context
      # that has __session injected.
      case stage
      of 0: return toolCall("t1", "agent_spawn",
                            %*{"task": "SLOW_CHILD take your time"})
      of 1: return toolCall("t2", "agent_spawn",
                            %*{"task": "echo agent-ok via a background subagent"})
      of 2: return toolCall("t3", "agent_spawn",
                            %*{"task": "echo agent-ok via a background subagent"})
      of 3: return toolCall("t4", "agent_list", %*{})
      of 4: return toolCall("t5", "agent_list", %*{"scope": "descendants"})
      of 5: return %*{"content": "list-parent-done"}
      # listing again in a LATER turn (the test's second session call) is
      # round 6+: by then the children have settled and their runners retired,
      # so the roster must report them as ready (storage only), not running.
      of 6: return toolCall("t6", "agent_list", %*{})
      else: return %*{"content": "list-settled-done"}
    if sessionId == "si-live":
      if stage == 0:
        # current-session introspection: no sessionId arg — the runner must
        # inject its own id (t_core asserts the tool result carries it)
        return toolCall("t1", "session_info", %*{})
      return %*{"content": "introspect-done"}
    if sessionId == "ws-lost":
      # A workspace whose directory was deleted under the conversation: the
      # runner must still be able to run turns there, and the model must read the
      # relocation notice rather than infer it from a failing tool. One bash
      # round BEFORE the directory is removed (stage 0), then the done reply, then
      # another bash round AFTER it in the next turn (stage 2) — the stage index
      # is cumulative across the conversation's turns, not per turn.
      case stage
      of 0: return toolCall("t1", "bash", %*{"command": "pwd"})
      of 1: return %*{"content": "ws-lost-done"}
      of 2: return toolCall("t3", "bash", %*{"command": "pwd"})
      else: return %*{"content": "ws-lost-done"}
    if sessionId == "ws-test":
      if stage == 0:
        # workspace injection: bash gets cwd=<conversation workspace>
        # injected by the runner (t_core asserts the tool ran there)
        return toolCall("t1", "bash", %*{"command": "pwd"})
      return %*{"content": "workspace-done"}
    if sessionId == "ws-read":
      if stage == 0:
        # core must rewrite reads[].path against the conversation
        # workspace too (t_core asserts the read hit the workspace file)
        return toolCall("t1", "read", %*{"reads": [{"path": "wsfile.txt"}]})
      if stage == 1:
        # parallel-wave tools must still see the live session: a complete
        # re-read has to come back as an [unchanged] stub
        return toolCall("t2", "read", %*{"path": "wsfile.txt"})
      return %*{"content": "ws-read-done"}
    if sessionId == "fab-test":
      case stage
      of 0:
        # Happy path plus framing regression: several adjacent log frames must
        # survive when one pipe read receives them together with the result.
        let prog = "import fabricguest\n" &
          "let r = callTool(\"bash\", jobj(jpair(\"command\", jesc(\"echo fabric-ok\"))))\n" &
          "logg(\"ran bash 1\")\n" &
          "logg(\"ran bash 2\")\n" &
          "logg(\"ran bash 3\")\n" &
          "finish(jobj(jpair(\"bashResult\", jesc(r))))\n"
        return toolCall("t1", "fabric", %*{"code": prog})
      of 1:
        # compile-error path: real Nim diagnostics come back
        let bad = "import fabricguest\nfinish(jobj(jpair(\"x\" jnum(1))))\n"
        return toolCall("t2", "fabric", %*{"code": bad})
      of 2:
        # budget path: an infinite call loop must die at maxCalls
        let loop = "import fabricguest\n" &
          "var i = 0\n" &
          "while true:\n" &
          "  inc i\n" &
          "  discard callTool(\"bash\", jobj(jpair(\"command\", jesc(\"echo x\"))))\n"
        return toolCall("t3", "fabric", %*{"code": loop, "maxCalls": 5})
      of 3:
        # Hybrid plus lease restoration: after the nested session-context
        # agent_run returns, the outer Fabric lease must still admit calls.
        let example = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "hybrid.nim")
        return toolCall("t4", "fabric", %*{
          "tools": ["bash", "agent_run"], "code": example,
          "strings": {"scope": ".", "question": "echo agent-ok and report"}})
      of 4:
        # Forced termination path: the parent must reap and close the guest.
        let loop = "import fabricguest\nvar i = 0\nwhile true:\n  inc i\n"
        return toolCall("t5", "fabric", %*{"code": loop, "timeoutMs": 100})
      of 5:
        # Malformed bridge arguments must be rejected, never changed to {}.
        let malformed = "import fabricguest\n" &
          "discard callTool(\"bash\", \"{\")\n" &
          "finish(\"{}\")\n"
        return toolCall("t6", "fabric", %*{"code": malformed})
      of 6:
        let tiny = "import fabricguest\nfinish(\"{}\")\n"
        return toolCall("t7", "fabric", %*{"code": tiny, "maxCalls": 0})
      of 7:
        let tiny = "import fabricguest\nfinish(\"{}\")\n"
        return toolCall("t8", "fabric",
                        %*{"code": tiny, "timeoutMs": 300_001})
      of 8:
        let large = "import fabricguest\n" &
          "var s = \"\"\n" &
          "for i in 0 ..< 60000:\n  s.add(\"x\")\n" &
          "finish(jesc(s))\n"
        return toolCall("t9", "fabric", %*{"code": large})
      of 9:
        let selected = "import fabricguest\n" &
          "let r = tools.bash(command = \"echo selected-ok\")\n" &
          "finish($r)\n"
        return toolCall("t10", "fabric",
                        %*{"tools": ["bash"], "code": selected})
      of 10:
        let denied = "import fabricguest\n" &
          "discard callTool(\"get\", jobj(jpair(\"kind\", jesc(\"message\")), jpair(\"id\", jesc(\"x\"))))\n" &
          "finish(\"{}\")\n"
        return toolCall("t11", "fabric",
                        %*{"tools": ["bash"], "code": denied})
      of 11:
        let typed = "import fabricguest\n" &
          "let explicit = tools.ctx_options(requiredValue = \"yes\", optionalString = \"\", optionalInt = 0, optionalBool = false, ratio = 1.5, tags = @[\"a\", \"b\"], payload = %*{\"x\": 1}, dash_value = \"dash\", method_value = \"keyword\", mode = \"safe\")\n" &
          "let omitted = tools.ctx_options(requiredValue = \"only\")\n" &
          "finish($( %*{\"explicit\": explicit, \"omitted\": omitted} ))\n"
        return toolCall("t12", "fabric",
                        %*{"tools": ["ctx_options"], "code": typed})
      of 12:
        let wrongType = "import fabricguest\n" &
          "discard tools.ctx_options(requiredValue = 123)\n" &
          "finish(\"{}\")\n"
        return toolCall("t13", "fabric",
                        %*{"tools": ["ctx_options"], "code": wrongType})
      of 13:
        let badEnum = "import fabricguest\n" &
          "discard tools.ctx_options(requiredValue = \"yes\", mode = \"invalid\")\n" &
          "finish(\"{}\")\n"
        return toolCall("t14", "fabric",
                        %*{"tools": ["ctx_options"], "code": badEnum})
      of 14:
        let collisionFallback = "import fabricguest\n" &
          "let r = callTool(\"ctx_collision\", jobj(jpair(\"foo_bar\", jesc(\"one\")), jpair(\"fooBar\", jesc(\"two\"))))\n" &
          "finish(jesc(r))\n"
        return toolCall("t15", "fabric",
                        %*{"tools": ["ctx_collision"],
                           "code": collisionFallback})
      of 15:
        let collisionWrapper = "import fabricguest\n" &
          "discard tools.ctx_collision(foo_bar = \"one\")\n" &
          "finish(\"{}\")\n"
        return toolCall("t16", "fabric",
                        %*{"tools": ["ctx_collision"],
                           "code": collisionWrapper})
      of 16:
        let churn = "import fabricguest\n" &
          "discard tools.ctx_republish()\n" &
          "discard tools.ctx_republish()\n" &
          "finish(\"{}\")\n"
        return toolCall("t17", "fabric",
                        %*{"tools": ["ctx_republish"], "code": churn})
      of 17:
        let example = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "pipeline.nim")
        return toolCall("t18", "fabric", %*{
          "tools": ["grep", "get"], "code": example,
          "strings": {"symbol": "ensureRunner"}})
      of 18:
        let example = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "fanout.nim")
        return toolCall("t19", "fabric", %*{
          "tools": ["bash"], "code": example, "strings": {"dirs": "."}})
      of 19:
        # Native approved code can import normal stdlib modules. This is a
        # trust-class change, not an OS sandbox claim or lint exception.
        let native = "import fabricguest\nimport std/os\n" &
          "finish(%*{\"nativeStdlib\": getCurrentDir().len > 0})\n"
        return toolCall("t20", "fabric", %*{"code": native})
      of 20:
        # example fanout.nim: pinned typed bash + stringArg, aggregates
        let code = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "fanout.nim")
        return toolCall("t21", "fabric",
                        %*{"tools": ["bash"], "code": code,
                           "strings": {"dirs": "core,components"}})
      of 21:
        # example pipeline.nim: search-then-read distillation (grep + store)
        let code = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "pipeline.nim")
        return toolCall("t22", "fabric",
                        %*{"tools": ["grep", "get"], "code": code,
                           "strings": {"symbol": "ensureRunner"}})
      of 22:
        # example retry-loop.nim: mechanical retry until green
        let code = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "retry-loop.nim")
        return toolCall("t23", "fabric",
                        %*{"code": code, "strings": {"suite": "echo suite-ok"}})
      of 23:
        # example hybrid.nim: mechanical program + exploratory subagent
        let code = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "hybrid.nim")
        return toolCall("t24", "fabric",
                        %*{"tools": ["bash", "agent_run"], "code": code,
                           "strings": {"scope": "components/fabric",
                                       "question": "Which bridge frame types does the executor emit?"}})
      of 24:
        # example bench-selfreview.nim: walker distills fake bench cells
        let code = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "bench-selfreview.nim")
        return toolCall("t25", "fabric",
                        %*{"tools": ["bash"], "code": code,
                           "strings": {"run": "fake-run"}})
      of 25:
        # example advisory-ranking.nim (ranked path): the stub advisor
        # suggests grep, the program verifies it with live discovery
        let code = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "advisory-ranking.nim")
        return toolCall("t26", "fabric",
                        %*{"tools": ["jev_recommend", "discover"], "code": code,
                           "strings": {"task": "find a way to search file contents",
                                       "query": "grep"}})
      of 26:
        # the same example with the advisor returning NO MATCH: ordinary
        # discovery must still run (query bash matches lexically)
        let code = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "advisory-ranking.nim")
        return toolCall("t27", "fabric",
                        %*{"tools": ["jev_recommend", "discover"], "code": code,
                           "strings": {"task": "advisor-no-match",
                                       "query": "bash"}})
      of 27:
        # ...and with the advisor UNAVAILABLE (tool-level failure, the
        # stock no-Von state): the fallback must be identical
        let code = readFile(getEnv("NIF_REPO_ROOT") /
          "components" / "fabric" / "examples" / "advisory-ranking.nim")
        return toolCall("t28", "fabric",
                        %*{"tools": ["jev_recommend", "discover"], "code": code,
                           "strings": {"task": "advisor-unavailable",
                                       "query": "bash"}})
      else:
        return %*{"content": "fabric-turn-done"}
    if sessionId == "fab-lib":
      if stage == 0:
        # program library: run the stored program by name
        return toolCall("t1", "fabric", %*{"name": "fab-lib-test"})
      return %*{"content": "lib-turn-done"}
    if sessionId == "fab-curate":
      if stage == 0:
        # session-side curation: a live session may populate the library
        # via invoke put (kind fabricprog) — the store's put tool is
        # onDemand and kind-scoped for sessions.
        return toolCall("t1", "invoke", %*{
          "tool": "put",
          "arguments": %*{"kind": "fabricprog",
                           "id": "fab-lib-curated",
                           "value": %*{"code":
                             "import fabricguest\n" &
                             "finish(jobj(jpair(\"curated\", " &
                             "jesc(\"curated-ok\"))))"}}})
      if stage == 1:
        # the kind gate: harness-managed kinds are rejected from sessions
        return toolCall("t2", "invoke", %*{
          "tool": "put",
          "arguments": %*{"kind": "message",
                           "id": "fab-curate:000999",
                           "value": %*{"role": "tamper"}}})
      if stage == 2:
        # run the program the session just curated, by name
        return toolCall("t3", "fabric", %*{"name": "fab-lib-curated"})
      return %*{"content": "curate-done"}
    if sessionId == "fab-batch":
      if stage == 0:
        # bounded batch with effect declarations: the two ctx_sleep items
        # are declared reads and overlap; the two bash items are writes
        # (unclassified = conservative) and run exclusively — never
        # overlapping anything. The guest measures the wall clocks itself.
        let batched = "import fabricguest\n" &
          "import std/json\nimport std/strutils\n" &
          "let r = batch(jarr(\n" &
          "  jobj(jpair(\"tool\", jesc(\"ctx_sleep\")), jpair(\"args\", jobj(jpair(\"ms\", jnum(1200)), jpair(\"say\", jesc(\"r1\"))))),\n" &
          "  jobj(jpair(\"tool\", jesc(\"ctx_sleep\")), jpair(\"args\", jobj(jpair(\"ms\", jnum(1200)), jpair(\"say\", jesc(\"r2\"))))),\n" &
          "  jobj(jpair(\"tool\", jesc(\"nope\")), jpair(\"args\", jobj())),\n" &
          "  jobj(jpair(\"tool\", jesc(\"bash\")), jpair(\"args\", jobj(jpair(\"command\", jesc(\"echo b3 && date +%s.%N\"))))),\n" &
          "  jobj(jpair(\"tool\", jesc(\"bash\")), jpair(\"args\", jobj(jpair(\"command\", jesc(\"echo b4 && date +%s.%N\")))))))\n" &
          "let outcomes = parseJson(r)\n" &
          "let b3Out = parseJson(outcomes[3]{\"result\"}.getStr(\"\"))\n" &
          "let b4Out = parseJson(outcomes[4]{\"result\"}.getStr(\"\"))\n" &
          "let b3Date = b3Out{\"text\"}.getStr(\"\").splitLines()[2].parseFloat()\n" &
          "let b4Date = b4Out{\"text\"}.getStr(\"\").splitLines()[2].parseFloat()\n" &
          "finish($(%*{\"items\": outcomes.len,\n" &
          "  \"writesSerialized\": b4Date > b3Date,\n" &
          "  \"nope\": outcomes[2]{\"error\"}.getStr(\"\"),\n" &
          "  \"b3\": outcomes[3]{\"ok\"}.getBool(false),\n" &
          "  \"b4\": outcomes[4]{\"ok\"}.getBool(false)}))\n"
        return toolCall("t1", "fabric", %*{"code": batched})
      return %*{"content": "batch-turn-done"}
    if sessionId == "fab-out":
      if stage == 0:
        # output schema: the wrapper's return type is `string` (declared
        # via outputSchema); a compile-fails if typing regressed
        let prog = "import fabricguest\n" &
          "let s: string = tools.ctx_out(say = \"typed-ok\")\n" &
          "finish(jesc(s))\n"
        return toolCall("t1", "fabric", %*{
          "tools": ["ctx_out"], "code": prog})
      if stage == 1:
        # invalid budget: rejected before admission, so this run must not
        # announce ev.fabric.started
        return toolCall("t2", "fabric", %*{
          "code": "import fabricguest\nfinish(\"x\")\n", "maxCalls": 0})
      return %*{"content": "out-turn-done"}
    if sessionId.startsWith("sp-"):
      # every turn: echo the conversation's system message (messages[0])
      # so the test asserts on what the LLM actually saw, on turn 1 AND on
      # a resumed turn after the runner died
      var sys = ""
      if messages != nil:
        for m in messages:
          if m{"role"}.getStr("") == "system":
            sys = m{"content"}.getStr("")
            break
      return %*{"content": "sys-echo<<<" & sys & ">>>end"}
    if stage == 0:
      return toolCall("t1", "ctxecho", %*{"msg": "hi"})
    return %*{"content": "nested-turn-done"}

let optionsSchema = toolSchema(%*{
  "optionalString": {"type": "string"},
  "requiredValue": {"type": "string"},
  "optionalInt": {"type": "integer"},
  "optionalBool": {"type": "boolean"},
  "ratio": {"type": "number"},
  "tags": {"type": "array", "items": {"type": "string"}},
  "payload": {"type": "object"},
  "dash-value": {"type": "string"},
  "method": {"type": "string"},
  "mode": {"type": "string", "enum": ["safe", "fast"]}
}, required = @["requiredValue"])
optionsSchema["additionalProperties"] = %false
discard comp.tool("ctx_options", optionsSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode = toolArgs.copy())

let collisionSchema = toolSchema(%*{
  "foo_bar": {"type": "string"},
  "fooBar": {"type": "string"}
})
collisionSchema["additionalProperties"] = %false
discard comp.tool("ctx_collision", collisionSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode = toolArgs.copy())

let republishSchema = toolSchema(%*{})
discard comp.tool("ctx_republish", republishSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode =
    var registeredTools = newJArray()
    for tool in c.tools:
      registeredTools.add(%*{"name": tool.name, "schema": tool.schema})
    c.nc.publish("reg.publish", $(%*{
      "name": c.name, "version": "9.9.9", "pid": getCurrentProcessId(),
      "tools": registeredTools}))
    sleep(250)
    %*{"republished": true})

let sleepSchema = toolSchema(%*{
  "ms": {"type": "integer", "minimum": 0},
  "say": {"type": "string"}
}, required = @["ms"])
sleepSchema["x-harness"] = %*{"effect": "read"}
discard comp.tool("ctx_sleep", sleepSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode =
    let started = epochTime()
    sleep(toolArgs{"ms"}.getInt(0))
    %*{"said": toolArgs{"say"}.getStr(""),
        "started": started, "ended": epochTime()})

# output-schema fixture: the tool declares a scalar outputSchema, so the
# generated wrapper's return type is `string` instead of JsonNode
let echoOutSchema = toolSchema(%*{
  "say": {"type": "string"}
}, required = @["say"])
echoOutSchema["outputSchema"] = %*{"type": "string"}
echoOutSchema["x-harness"] = %*{"effect": "read"}
discard comp.tool("ctx_out", echoOutSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode =
    %toolArgs{"say"}.getStr(""))

# stub advisor for the advisory-ranking example (t_fabric): jev's tool
# shape, deterministic answers. The task text selects the outcome so the
# example's ranked / no-match / unavailable branches each run in-suite.
let jevSchema = toolSchema(%*{
  "task": {"type": "string"},
  "query": {"type": "string"},
  "kind": {"type": "string"}
}, required = @["task"])
jevSchema["x-harness"] = %*{"effect": "read"}
discard comp.tool("jev_recommend", jevSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode =
    let task = toolArgs{"task"}.getStr("")
    if task.contains("advisor-unavailable"):
      return %*{"ok": false, "error": "decision backend unavailable (stub)"}
    if task.contains("advisor-no-match"):
      return %*{"ok": true, "suggestion": "", "needsCapability": 0.1,
                "candidates": []}
    %*{"ok": true, "suggestion": "grep", "needsCapability": 0.9,
       "kind": toolArgs{"kind"}.getStr("tools"),
       "query": toolArgs{"query"}.getStr(""), "candidates": []})

proc nestedCall(subject, tool: string, args: JsonNode, lease: string,
                timeoutMs: int, catalog: JsonNode = nil): Envelope =
  ## One request over the nested-call proxy with an explicit lease value.
  let env = callEnvelope(tool, args, "ctxtest")
  env.args["__session"] = %*{"lease": lease}
  if catalog != nil:
    env.args["__session"]["catalog"] = catalog
  comp.requestEnvelope(subject, env, timeoutMs)

# low-level registration: the handler needs the raw args (__session)
let ctxSchema = toolSchema(
  %*{"msg": {"type": "string", "description": "Ignored marker"}},
  description = "Test tool gated on a live session; probes the nested-call proxy.")
ctxSchema["x-harness"] = %*{"sessionContext": true}
discard comp.tool("ctxecho", ctxSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode =
    let sess = toolArgs{"__session"}{"session"}.getStr("")
    let lease = toolArgs{"__session"}{"lease"}.getStr("")
    if sess.len == 0 or lease.len == 0:
      return %*{"error": "no session context injected"}
    let subject = "svc.session." & sess & ".tool"
    # 1. valid lease -> dispatch reaches the bash component and returns
    let good = nestedCall(subject, "bash", %*{"command": "echo nested-ok"},
                          lease, 30_000)
    # 2. bogus lease -> denied before dispatch
    let bad = nestedCall(subject, "bash", %*{"command": "echo nope"},
                         "bogus-lease", 10_000)
    # 3. hidden core tool (session is x-harness.hidden) -> denied by admission
    let hidden = nestedCall(subject, "session",
                            %*{"sessionId": sess, "content": "nope"},
                            lease, 10_000)
    # 4. name-based rejection: chat and invoke are internal surfaces
    let chatDeny = nestedCall(subject, "chat", %*{"sessionId": sess}, lease, 10_000)
    let invokeDeny = nestedCall(subject, "invoke",
                            %*{"tool": "bash", "arguments": {}}, lease, 10_000)
    # 5. required-args validation: bash without "command" -> bad-args
    let badArgs = nestedCall(subject, "bash", %*{"timeoutMs": 5}, lease, 10_000)
    # 6. valid call context is stripped before the target sees its arguments
    let inspect = nestedCall(subject, "ctxinspect", %*{"value": "clean"},
                             lease, 10_000)
    # 7. stale selected-schema metadata fails before target dispatch
    let stale = nestedCall(subject, "bash", %*{"command": "echo stale"},
      lease, 10_000, %*{"component": "bash", "version": "wrong",
                         "fingerprint": "wrong"})
    return %*{
      "goodKind": $good.kind,
      "goodOutput": good.args{"text"}.getStr(""),
      "badCode": bad.error{"code"}.getStr(""),
      "hiddenCode": hidden.error{"code"}.getStr(""),
      "chatCode": chatDeny.error{"code"}.getStr(""),
      "invokeCode": invokeDeny.error{"code"}.getStr(""),
      "badArgsCode": badArgs.error{"code"}.getStr(""),
      "badArgsMsg": badArgs.error{"message"}.getStr(""),
      "targetSawSession": inspect.args{"sawSession"}.getBool(true),
      "staleCode": stale.error{"code"}.getStr(""),
    })

# ---------------------------------------------------------------------------
# Sandbox policy propagation recorder (docs/research/SANDBOX-NEXT-SLICE.md
# stage B). A component's job here is to say exactly what it RECEIVED: whether
# the private context arrived, and what it contained. Enforcement is stage C;
# this only proves the decision reaches every dispatch path.

proc sandboxProbeSchema(): JsonNode =
  result = toolSchema(%*{})
  # Opt in as DATA. Core keeps no component-name list for this, so a new
  # consumer needs no core edit — the AGENTS.md language-agnostic rule.
  result["x-harness"] = %*{"sandbox": true, "effect": "read"}

discard comp.tool("sandbox_probe", sandboxProbeSchema(),
  proc(c: Component, toolArgs: JsonNode): JsonNode =
    ## Report the private policy context verbatim, or its absence. Also reports
    ## any caller-supplied lookalike, so a test can prove core OVERWRITES
    ## rather than merges: an argument a model can write is not a policy.
    let ctx = toolArgs{"__sandbox"}
    result = %*{
      "present": ctx != nil,
      "policy": (if ctx == nil: newJNull() else: ctx),
      "keys": (if toolArgs.kind == JObject:
                 %(toolArgs.keys.toSeq) else: newJArray()),
    })

# A tool that does NOT declare x-harness.sandbox: it must never be handed the
# document, and a smuggled `__sandbox` argument must be dropped rather than
# passed through to a component that did not ask for it.
let noSandboxSchema = toolSchema(%*{})
noSandboxSchema["x-harness"] = %*{"effect": "read"}
discard comp.tool("sandbox_not_opted_in", noSandboxSchema,
  proc(c: Component, toolArgs: JsonNode): JsonNode =
    %*{"present": toolArgs{"__sandbox"} != nil,
       "keys": %(toolArgs.keys.toSeq)})

comp.run()
