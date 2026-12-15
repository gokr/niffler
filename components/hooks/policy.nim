## Hooks policy: declarative preToolUse verdicts (issue #146).
##
## The observe-only `hooks` component runs shell commands when bus events fire.
## This module is the other half: a POLICY file of operator-declared hooks that
## can deny, ask or allow a tool call BEFORE it executes, asked by core's
## dispatch gate over one request/reply.
##
## Parsing, matching, static evaluation and the verdict FOLD live here, pure and
## separate from the component's process execution, so the rules that matter
## (fail-closed strictness, deny > ask > allow, first match) are testable
## without a harness or a shell.
##
## The trust model is the existing one: this file is operator configuration, the
## same trust level as the harness itself. A hook cannot widen permissions; it
## can only veto or route to the existing human gate.

import std/[json, tables]

type
  HookAction* = enum
    haAllow = "allow"
    haAsk = "ask"
    haDeny = "deny"

  HookVerdict* = enum
    hvAllow = "allow"
    hvAsk = "ask"
    hvDeny = "deny"

  HookMatch* = object
    tool*: string          ## glob over the tool name ("*" = any)
    effect*: string        ## "read" | "write" | "*"
    command*: string       ## glob over args.command ("" = any)
    paths*: seq[string]    ## globs over every argument value (any match)
    args*: JsonNode        ## {field: glob} over string argument values

  HookPolicy* = object
    id*: string
    event*: string         ## "preToolUse" (the only event this increment)
    match*: HookMatch
    action*: HookAction
    reason*: string
    strict*: bool
    timeoutMs*: int
    command*: string       ## shell hook; empty = static action only
    order*: int

  HookCall* = object
    tool*: string
    component*: string
    effect*: string
    args*: JsonNode
    writes*: seq[string]
    session*: string
    turnId*: string
    callId*: string

  HookOutcome* = object
    id*: string
    matched*: bool
    verdict*: HookVerdict
    reason*: string
    strict*: bool
    ranProcess*: bool
    ok*: bool
    error*: string
    durationMs*: int

proc globMatch*(pattern, value: string): bool =
  ## `*` matches any run, `?` one character, case-SENSITIVE (tool names and
  ## paths are). Iterative backtracking, no regex, so it is safe on tool
  ## arguments of any size.
  var p = 0
  var v = 0
  var star = -1
  var mark = 0
  while v < value.len:
    if p < pattern.len and (pattern[p] == '?' or pattern[p] == value[v]):
      inc p
      inc v
    elif p < pattern.len and pattern[p] == '*':
      star = p
      mark = v
      inc p
    elif star >= 0:
      p = star + 1
      inc mark
      v = mark
    else:
      return false
  while p < pattern.len and pattern[p] == '*': inc p
  p == pattern.len

proc firstStringArg(args: JsonNode; field: string): string =
  if args == nil or args.kind != JObject: return ""
  let v = args{field}
  if v == nil or v.kind != JString: return ""
  v.getStr("")

proc matches*(m: HookMatch; call: HookCall): bool =
  ## Does this hook apply? Every declared dimension must match; a missing field
  ## is a wildcard, so an empty match applies to everything.
  if m.tool.len > 0 and m.tool != "*" and
      not globMatch(m.tool, call.tool):
    return false
  if m.effect.len > 0 and m.effect != "*" and
      call.effect.len > 0 and m.effect != call.effect:
    return false
  if m.command.len > 0:
    let cmd = firstStringArg(call.args, "command")
    if not globMatch(m.command, cmd): return false
  if m.paths.len > 0:
    var any = false
    for pattern in m.paths:
      for w in call.writes:
        if globMatch(pattern, w): any = true
    if not any: return false
  if m.args != nil and m.args.kind == JObject:
    for field, pattern in m.args:
      if pattern.kind != JString: continue
      if not globMatch(pattern.getStr(""),
                       firstStringArg(call.args, field)):
        return false
  true

proc parseAction(s: string): HookAction =
  case s
  of "deny": haDeny
  of "ask": haAsk
  else: haAllow

proc parsePolicy*(node: JsonNode; orderBase = 0): seq[HookPolicy] =
  ## Parse the policy document. A malformed ENTRY raises — a policy that cannot
  ## be read must not silently become "allow everything", which is the failure
  ## mode that looks identical to a working gate.
  if node == nil or node.kind != JObject:
    raise newException(ValueError, "hook policy must be an object")
  let hooks = node{"hooks"}
  if hooks == nil:
    raise newException(ValueError, "hook policy needs a `hooks` array")
  if hooks.kind != JArray:
    raise newException(ValueError, "hook policy `hooks` must be an array")
  var order = orderBase
  for raw in hooks:
    if raw.kind != JObject:
      raise newException(ValueError, "hook entry must be an object")
    var p = HookPolicy(order: order)
    inc order
    p.id = raw{"id"}.getStr("hook-" & $p.order)
    p.event = raw{"event"}.getStr("preToolUse")
    if p.event != "preToolUse":
      raise newException(ValueError,
        "hook " & p.id & ": only event preToolUse is supported")
    p.action = parseAction(raw{"action"}.getStr("allow"))
    p.reason = raw{"reason"}.getStr("")
    p.strict = raw{"strict"}.getBool(false)
    p.timeoutMs = raw{"timeoutMs"}.getInt(0)
    p.command = raw{"command"}.getStr("")
    let m = raw{"match"}
    if m != nil:
      if m.kind != JObject:
        raise newException(ValueError, "hook " & p.id & ": match must be an object")
      p.match.tool = m{"tool"}.getStr("")
      p.match.effect = m{"effect"}.getStr("")
      p.match.command = m{"command"}.getStr("")
      let paths = m{"paths"}
      if paths != nil:
        if paths.kind != JArray:
          raise newException(ValueError,
            "hook " & p.id & ": match.paths must be an array")
        for x in paths:
          if x.kind != JString:
            raise newException(ValueError,
              "hook " & p.id & ": match.paths entries must be strings")
          p.match.paths.add x.getStr("")
      let args = m{"args"}
      if args != nil:
        if args.kind != JObject:
          raise newException(ValueError,
            "hook " & p.id & ": match.args must be an object")
        p.match.args = args
    for existing in result:
      if existing.id == p.id:
        raise newException(ValueError,
          "duplicate hook id '" & p.id & "'")
    result.add p

proc foldVerdicts*(outcomes: seq[HookOutcome]):
    tuple[verdict: HookVerdict, reason: string, hookId: string] =
  ## deny > ask > allow. Only MATCHED outcomes vote; an unmatched hook is
  ## silent, not an allow. The reason comes from the strongest voter, and the
  ## hook id travels with it so an operator can find the rule that fired.
  result.verdict = hvAllow
  var askReason = ""
  var askId = ""
  var denyReason = ""
  var denyId = ""
  for o in outcomes:
    if not o.matched: continue
    case o.verdict
    of hvDeny:
      if denyReason.len == 0:
        denyReason = o.reason
        denyId = o.id
    of hvAsk:
      if askReason.len == 0:
        askReason = o.reason
        askId = o.id
    else:
      discard
  if denyReason.len > 0 or denyId.len > 0:
    return (hvDeny, denyReason, denyId)
  if askReason.len > 0 or askId.len > 0:
    return (hvAsk, askReason, askId)
  (hvAllow, "", "")

proc staticOutcome*(p: HookPolicy; call: HookCall): HookOutcome =
  ## A hook with no command: the policy file IS the verdict.
  result.id = p.id
  result.matched = p.match.matches(call)
  result.strict = p.strict
  result.ok = true
  if not result.matched:
    result.verdict = hvAllow
    return
  result.verdict = case p.action
                   of haDeny: hvDeny
                   of haAsk: hvAsk
                   else: hvAllow
  result.reason = p.reason

proc verdictToJson*(o: HookOutcome): JsonNode =
  result = %*{"id": o.id, "matched": o.matched, "verdict": $o.verdict,
              "ok": o.ok, "strict": o.strict, "ranProcess": o.ranProcess,
              "durationMs": o.durationMs}
  if o.reason.len > 0: result["reason"] = %o.reason
  if o.error.len > 0: result["error"] = %o.error

proc truncateReason*(s: string; maxLen = 2000): string =
  ## A tool result should not carry a hook's whole stderr. The reason is
  ## evidence for the model/human; the full text belongs to the log.
  if s.len <= maxLen: return s
  s[0 ..< maxLen] & "… [truncated]"

proc matchingHooks*(hooks: seq[HookPolicy]; call: HookCall): seq[HookPolicy] =
  ## The hooks that apply to this call, in declaration order. An empty result
  ## means "no policy opinion", which is an allow — but the important property
  ## is that a hook that does not match is never executed: a policy file must
  ## not spawn a shell for every tool call the harness makes.
  for p in hooks:
    if p.event == "preToolUse" and p.match.matches(call):
      result.add p

proc evaluateStaticHooks*(hooks: seq[HookPolicy]; call: HookCall;
                          outcomes: seq[HookOutcome]): seq[HookOutcome] =
  ## Compose the static/declared results with the executed ones, in declaration
  ## order. `outcomes` holds one result per executed (matching) hook in the
  ## same order.
  var executed = 0
  for p in hooks:
    if p.event != "preToolUse": continue
    if p.match.matches(call):
      # Matching hooks are executed in declaration order, so consume their
      # outcomes in that order rather than keying by id: two hooks may share a
      # name only if the parser allowed it, and even then one hook's verdict
      # must not be attributed to another.
      if executed >= outcomes.len:
        raise newException(ValueError,
          "hook outcome count does not match the matching hooks")
      var o = outcomes[executed]
      inc executed
      o.id = p.id
      o.matched = true
      if o.ranProcess and not o.ok:
        # fail-closed only for explicitly strict hooks; the opposite default
        # of OpenHands' async hooks (docs/research/OPENHANDS.md §3.5).
        if p.strict:
          o.verdict = hvDeny
          o.reason = "hook " & p.id & " failed: " &
            (if o.error.len > 0: o.error else: "no verdict")
        else:
          o.verdict = hvAllow
          if o.reason.len == 0: o.reason = "hook failed open: " & o.error
      if (o.verdict == hvDeny or o.verdict == hvAsk) and o.reason.len == 0:
        o.reason = "blocked by hook " & p.id
      result.add o
    else:
      result.add HookOutcome(id: p.id, matched: false, verdict: hvAllow,
                             strict: p.strict, ok: true)
