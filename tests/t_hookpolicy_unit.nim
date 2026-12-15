## Hook policy — pure contract, no bus (issue #146).
##
## The steering half of the hooks component is a DECISION problem: which hooks
## apply, how their verdicts fold, and what a failed hook means. Those are the
## rules that must not be wrong, so they live in `policy.nim` and are tested
## here without a harness or a shell. The wire/gate behaviour is t_hooks_veto.

import std/[json, strutils]
import helpers
import ../components/hooks/policy

proc call(tool = "bash", effect = "write", command = "",
          paths: seq[string] = @[], args: JsonNode = nil): HookCall =
  var a = if args == nil: newJObject() else: args
  if command.len > 0: a["command"] = %command
  HookCall(tool: tool, component: "bash", effect: effect, args: a,
           writes: paths, session: "s", turnId: "t", callId: "c")

proc hook(id, action: string, match: JsonNode = nil, strict = false,
          reason = ""): HookPolicy =
  var node = %*{"id": id, "event": "preToolUse", "action": action,
                "reason": reason, "strict": strict}
  if match != nil: node["match"] = match
  parsePolicy(%*{"hooks": [node]})[0]

proc main() =
  # --- 1. matching ---------------------------------------------------------
  check("an empty match applies to everything",
        hook("h", "allow").match.matches(call()))
  check("tool glob matches",
        hook("h", "deny", %*{"tool": "ba*"}).match.matches(call(tool = "bash")))
  check("tool glob rejects a different tool",
        not hook("h", "deny", %*{"tool": "ba*"}).match.matches(call(tool = "edit")))
  check("effect narrows",
        hook("h", "ask", %*{"tool": "*", "effect": "read"})
          .match.matches(call(effect = "read")))
  check("effect mismatch does not apply",
        not hook("h", "ask", %*{"tool": "*", "effect": "read"})
          .match.matches(call(effect = "write")))
  check("command glob matches the shell command",
        hook("h", "deny", %*{"tool": "bash", "command": "*rm -rf*"})
          .match.matches(call(command = "rm -rf /tmp/x")))
  check("command glob rejects another command",
        not hook("h", "deny", %*{"tool": "bash", "command": "*rm -rf*"})
          .match.matches(call(command = "ls -la")))
  check("paths matches a declared write path",
        hook("h", "ask", %*{"tool": "edit", "paths": ["vendor/*"]})
          .match.matches(call(tool = "edit", paths = @["vendor/lib.nim"])))
  check("paths does not match outside the pattern",
        not hook("h", "ask", %*{"tool": "edit", "paths": ["vendor/*"]})
          .match.matches(call(tool = "edit", paths = @["src/lib.nim"])))
  check("args matches a named string field",
        hook("h", "deny", %*{"tool": "bash", "args": {"cwd": "/etc/*"}})
          .match.matches(call(args = %*{"cwd": "/etc/nginx"})))
  check("args rejects a different value",
        not hook("h", "deny", %*{"tool": "bash", "args": {"cwd": "/etc/*"}})
          .match.matches(call(args = %*{"cwd": "/home/x"})))
  check("a one-character wildcard",
        globMatch("a?c", "abc") and not globMatch("a?c", "ac"))
  check("glob star can match empty",
        globMatch("a*c", "ac") and globMatch("*", ""))
  check("no glob is a literal match",
        globMatch("bash", "bash") and not globMatch("bash", "bashful"))

  # --- 2. parsing ----------------------------------------------------------
  let parsed = parsePolicy(%*{"hooks": [
    %*{"id": "a", "event": "preToolUse", "action": "deny",
       "match": {"tool": "bash", "command": "*rm*"}, "strict": true,
       "reason": "no rm"},
    %*{"id": "b", "event": "preToolUse", "action": "ask"},
    %*{"id": "c", "event": "preToolUse", "action": "allow"}]})
  check("policy entries parse in order",
        parsed.len == 3 and parsed[0].id == "a" and parsed[2].action == haAllow)
  check("strict and reason survive",
        parsed[0].strict and parsed[0].reason == "no rm")
  check("the matcher is parsed",
        parsed[0].match.command == "*rm*")
  var refused = false
  try: discard parsePolicy(%*{"hooks": [%*{"event": "postToolUse"}]})
  except ValueError: refused = true
  check("an unsupported event is refused, not silently accepted", refused)
  refused = false
  try: discard parsePolicy(%*{"hooks": "nope"})
  except ValueError: refused = true
  check("a non-array hooks field is refused", refused)
  refused = false
  try: discard parsePolicy(%*{})
  except ValueError: refused = true
  check("a missing hooks field is refused", refused)
  refused = false
  try: discard parsePolicy(%*{"hooks": [42]})
  except ValueError: refused = true
  check("a non-object entry is refused", refused)
  refused = false
  try:
    discard parsePolicy(%*{"hooks": [
      %*{"id": "same", "event": "preToolUse"},
      %*{"id": "same", "event": "preToolUse"}]})
  except ValueError: refused = true
  check("duplicate hook ids are refused", refused)
  refused = false
  try:
    let both = parsePolicy(%*{"hooks": [
      %*{"id": "m", "event": "preToolUse", "match": {"tool": "bash"},
         "action": "deny", "reason": "no"}]})
    let outcomes = @[staticOutcome(both[0], call(tool = "bash"))]
    let composed = evaluateStaticHooks(both, call(tool = "bash"), outcomes)
    check("an executed outcome belongs to its own declaration",
          composed.len == 1 and composed[0].matched and
          composed[0].verdict == hvDeny, $composed)
  except ValueError:
    refused = true
  check("an executed hook composes without an id collision", not refused)
  refused = false
  try:
    discard parsePolicy(%*{"hooks": [
      %*{"event": "preToolUse", "match": {"paths": "not-an-array"}}]})
  except ValueError: refused = true
  check("a malformed match is refused", refused)

  # --- 3. the fold ---------------------------------------------------------
  proc outcome(id: string, verdict: HookVerdict, reason = "",
               matched = true): HookOutcome =
    HookOutcome(id: id, matched: matched, verdict: verdict, reason: reason,
                ok: true)

  var fold = foldVerdicts(@[outcome("a", hvAllow), outcome("b", hvDeny, "no")])
  check("allow + deny folds to deny", fold.verdict == hvDeny and fold.hookId == "b")
  fold = foldVerdicts(@[outcome("a", hvAllow), outcome("b", hvAsk, "sure?")])
  check("ask + allow folds to ask", fold.verdict == hvAsk and fold.hookId == "b")
  fold = foldVerdicts(@[outcome("a", hvDeny, "first"),
                        outcome("b", hvDeny, "second")])
  check("the first deny supplies the reason (deterministic)",
        fold.verdict == hvDeny and fold.reason == "first" and
        fold.hookId == "a")
  fold = foldVerdicts(@[outcome("a", hvAllow), outcome("b", hvAllow)])
  check("all allow stays allow", fold.verdict == hvAllow)
  fold = foldVerdicts(@[outcome("a", hvDeny, "no", matched = false),
                        outcome("b", hvAllow)])
  check("an unmatched deny does not vote", fold.verdict == hvAllow)
  fold = foldVerdicts(@[])
  check("no hooks is allow", fold.verdict == hvAllow)

  # --- 3b. a command hook that does not match must not run -----------------
  let narrow = hook("narrow", "allow", %*{"tool": "bash"})
  let broad = hook("broad", "allow", %*{"tool": "*"})
  let selected = matchingHooks(@[narrow, broad], call(tool = "edit"))
  check("only the matching hook is selected",
        selected.len == 1 and selected[0].id == "broad", $selected)
  check("a narrower tool glob is not selected for another tool",
        matchingHooks(@[narrow], call(tool = "edit")).len == 0)

  # --- 3c. recursion is the GATE's problem, not the policy's ---------------
  # A hook command that calls a harness tool makes a NEW dispatch, which runs
  # the same policy again: the hook tree is unbounded by construction, so the
  # only bound is the gate budget (NIF_HOOKS_GATE_TIMEOUT_MS) and the per-hook
  # timeout. The policy is NOT responsible for detecting it; these checks pin
  # that matching itself is pure and terminates for any input, which is what
  # makes the bounded dispatch the only recursion.
  check("glob matching is total on a deep pattern",
        globMatch("*a*a*a*a*a*a*a*a*a*c", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaac"))
  check("glob matching is total on an empty value",
        globMatch("*", "") and not globMatch("?", ""))
  let selfHook = hook("self", "ask", %*{"tool": "*"})
  check("a wildcard hook matches every tool it is asked about",
        selfHook.match.matches(call(tool = "invoke")) and
        selfHook.match.matches(call(tool = "hooks_preflight")))

  # --- 4. static outcomes and failure posture ------------------------------
  let denyHook = hook("d", "deny", %*{"tool": "bash"}, reason = "no bash")
  var o = staticOutcome(denyHook, call(tool = "bash"))
  check("a static deny applies",
        o.matched and o.verdict == hvDeny and o.reason == "no bash")
  o = staticOutcome(denyHook, call(tool = "edit"))
  check("a static deny does not apply to other tools",
        not o.matched and o.verdict == hvAllow)
  let failing = HookOutcome(id: "x", matched: true, verdict: hvDeny,
                            strict: true, ranProcess: true, ok: false,
                            error: "timed out")
  check("failure serialization names the error",
        verdictToJson(failing)["error"].getStr("") == "timed out")
  check("long reasons are truncated",
        truncateReason(repeat("x", 5000)).len < 2100)
  check("short reasons are untouched",
        truncateReason("short") == "short")

  report("HOOK POLICY UNIT")

main()