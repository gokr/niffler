## Compactor prompt budgeting — pure contract, no bus.
##
## The compactor may not send one auxiliary request larger than the model it
## summarizes for. `components/compaction/pack.nim` is the pure half of that
## rule and is pinned here: pricing, tool-group boundaries, and the sequential
## chunking with its omission marker.
##
## Live case this guards (conv-1798508748574757888-1945044-80): the covered
## span priced at ~1.29M tokens against a 524288-token window, the compactor
## sent it as ONE request because the only guard was a total budget the runner
## set to `target * maxLlmCalls` (~1.8M), the provider refused it, and
## compaction could never commit on that conversation.

import std/[json, sequtils, strutils]
import helpers
import ../components/compaction/pack

proc msg(role: string, content: string): JsonNode =
  %*{"role": role, "content": content}

proc callMsg(callId: string, args = "{}"): JsonNode =
  %*{"role": "assistant", "content": newJNull(),
     "tool_calls": [{"id": callId, "type": "function",
                     "function": {"name": "bash", "arguments": args}}]}

proc toolMsg(callId, body: string): JsonNode =
  %*{"role": "tool", "tool_call_id": callId, "name": "bash", "content": body}

proc main() =
  # --- 1. pricing ----------------------------------------------------------
  block pricing:
    check("chars/4 plus the per-message overhead",
          approxTokens(msg("user", repeat("x", 400))) == 8 + 100,
          $approxTokens(msg("user", repeat("x", 400))))
    check("reasoning is priced",
          approxTokens(%*{"role": "assistant", "content": "",
                          "reasoning": repeat("r", 400)}) == 8 + 100)
    check("tool-call arguments are priced",
          approxTokens(callMsg("c1", repeat("a", 400))) >= 8 + 100)
    check("an image part costs the image proxy, not its payload",
          approxTokens(%*{"role": "user", "content": [
            {"type": "text", "text": repeat("t", 40)},
            {"type": "image_url", "image_url": {"url": "data:image/png;base64," & repeat("A", 100000)}}]}) ==
            8 + 10 + 1100,
          $approxTokens(%*{"role": "user", "content": [
            {"type": "text", "text": repeat("t", 40)},
            {"type": "image_url", "image_url": {"url": "data:image/png;base64," & repeat("A", 100000)}}]}))
    check("an empty span prices to zero", approxTokensOf(@[]) == 0)

  # --- 2. tool groups stay whole -------------------------------------------
  block toolGroups:
    # An assistant tool-call batch owns the tool results that answer it: a cut
    # between them describes a conversation the provider refuses.
    let rows = @[msg("user", "u"), callMsg("c1", "{}"), toolMsg("c1", "r1"),
                 toolMsg("c1", "r2"), msg("assistant", "done")]
    check("a tool group ends after its results",
          toolGroupEnd(rows, 1) == 4, $toolGroupEnd(rows, 1))
    check("a plain message is its own group",
          toolGroupEnd(rows, 0) == 1 and toolGroupEnd(rows, 4) == 5)
    let bounds = groupBounds(rows)
    check("groupBounds covers the span in whole groups",
          bounds.len == 3 and bounds[0] == (0, 1) and
          bounds[1] == (1, 4) and bounds[2] == (4, 5), $bounds)
    check("a tool group with no results is a single message",
          toolGroupEnd(@[callMsg("c1")], 0) == 1)

  # --- 3. chunking ---------------------------------------------------------
  block chunking:
    # 40 rows of ~100 tokens each: a 1000-token budget must produce a few
    # calls, none over budget, with every row present exactly once.
    var rows: seq[JsonNode] = @[]
    for i in 0 ..< 40:
      rows.add msg(if i mod 2 == 0: "user" else: "assistant", repeat("z", 400))
    let budget = 1000
    let calls = packChunks(rows, budget)
    check("the span is split into several calls", calls.len > 1, $calls.len)
    var pricedOk = true
    var total = 0
    for pc in calls:
      if approxTokensOf(pc.rows) > budget: pricedOk = false
      total += pc.rows.len
    check("no chunk exceeds the per-call budget", pricedOk,
          $calls.mapIt(approxTokensOf(it.rows)))
    check("every row is carried exactly once", total == rows.len, $total)

  block toolGroupBoundaryInChunks:
    # A budget that would land inside a tool group must move the WHOLE group to
    # the next chunk, never split it.
    var rows: seq[JsonNode] = @[]
    rows.add msg("user", repeat("u", 400))          # ~108 tokens
    rows.add callMsg("c1", "{}")                    # ~ 12
    rows.add toolMsg("c1", repeat("t", 1200))       # ~308
    # budget 400: the user row fits, but 108 + the 320-token group does not,
    # so the WHOLE group moves to the next chunk.
    let calls = packChunks(rows, 400)
    check("the tool group is never split across chunks",
          calls.len == 2 and calls[0].rows.len == 1 and
          calls[1].rows.len == 2, $(calls.mapIt(it.rows.len)))
    var sawCall = false
    var sawResult = false
    for r in calls[1].rows:
      if r{"role"}.getStr("") == "assistant" and r.hasKey("tool_calls"): sawCall = true
      if r{"role"}.getStr("") == "tool": sawResult = true
    check("the moved chunk carries the call AND its result", sawCall and sawResult)
    check("no chunk exceeds the budget after the move",
          approxTokensOf(calls[0].rows) <= 400 and
          approxTokensOf(calls[1].rows) <= 400,
          $(approxTokensOf(calls[0].rows)) & "/" &
          $(approxTokensOf(calls[1].rows)))

  block oversizedGroupIsReplacedNotSent:
    # One indivisible group larger than the whole budget cannot be sent and
    # must not be silently dropped: it becomes one omission marker.
    let huge = toolMsg("c1", repeat("x", 80000))    # ~20008 tokens
    let rows = @[msg("user", repeat("u", 400)), huge]
    let calls = packChunks(rows, 500)
    var over = false
    for pc in calls:
      if approxTokensOf(pc.rows) > 500: over = true
    check("an indivisible oversized group never yields an oversized call",
          not over, $(calls.mapIt(approxTokensOf(it.rows))))
    var markers = 0
    var omitted = 0
    for pc in calls:
      omitted += pc.omitted
      for r in pc.rows:
        if r{"role"}.getStr("") == "user" and
            r{"content"}.getStr("").contains("[compaction:"):
          inc markers
          check("the marker is a USER message, never a tool/assistant shape",
                not r.hasKey("tool_calls") and not r.hasKey("tool_call_id"),
                $r)
          check("the marker says what was omitted and how big",
                r{"content"}.getStr("").contains("omitted") and
                r{"content"}.getStr("").contains("chars omitted"),
                r{"content"}.getStr(""))
    check("the oversized group is replaced by exactly ONE marker",
          markers == 1 and omitted == 1, $markers & "/" & $omitted)

  block tinyBudgetDegradesToTheShortMarker:
    # A budget so small that even the verbose marker does not fit must not
    # produce an over-budget chunk — the short marker takes over.
    let rows = @[toolMsg("c1", repeat("x", 40000))]
    let calls = packChunks(rows, 40)
    check("an extreme budget still yields a fitting marker",
          calls.len == 1 and approxTokensOf(calls[0].rows) <= 40,
          $(calls.len) & " " & $approxTokensOf(calls[0].rows))
    check("the extreme-budget marker is the short one",
          calls[0].rows[0]{"content"}.getStr("").contains("oversized group"),
          calls[0].rows[0]{"content"}.getStr(""))

  block emptySpan:
    let calls = packChunks(@[], 1000)
    check("an empty span yields one uniform empty chunk",
          calls.len == 1 and calls[0].rows.len == 0)

  report("compaction pack")

when isMainModule:
  main()
