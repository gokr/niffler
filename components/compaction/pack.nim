## Prompt budgeting for the default compactor (contract v1, §5 step 5).
##
## The compactor may not send ONE auxiliary request bigger than the model it
## summarizes for. This module is the pure half of that rule: it prices the
## covered span, keeps a tool group whole, and packs the span into the fewest
## sequential calls that each fit the per-call budget. Nothing here talks to
## the bus, so `tests/t_compaction_pack.nim` pins the arithmetic without a
## provider.
##
## Why it exists (live case: conv-1798508748574757888-1945044-80): the covered
## span of a 3500-message conversation priced at ~1.29M tokens, and the only
## guard was a TOTAL input budget the runner set to `target * maxLlmCalls`
## (~1.8M) — many times the 524288-token window the model actually enforces.
## One request went out anyway, the provider refused it, the compactor raised,
## and compaction could never commit on that conversation. The per-call cap is
## the number that was missing.

import std/[json, strutils]

const compactorMessageOverhead = 8
  ## role/formatting tokens per message, mirroring core's `estimateTokens`.

proc approxTokens*(node: JsonNode): int =
  ## chars/4 proxy for one message — the same estimate core uses, so a call
  ## this module budgets is a call core's admission would call fitting.
  result = compactorMessageOverhead
  if node == nil or node.kind != JObject: return
  let content = node{"content"}
  if content != nil and content.kind == JString:
    result += content.getStr("").len div 4
  elif content != nil and content.kind == JArray:
    for part in content:
      if part{"type"}.getStr("") == "text":
        result += part{"text"}.getStr("").len div 4
      else:
        result += 1100    # one image part, as core prices it
  let reasoning = node{"reasoning"}
  if reasoning != nil and reasoning.kind == JString:
    result += reasoning.getStr("").len div 4
  let calls = node{"tool_calls"}
  if calls != nil:
    for tc in calls:
      let fn = tc{"function"}
      result += fn{"name"}.getStr("").len div 4
      result += fn{"arguments"}.getStr("").len div 4 + 4

proc approxTokensOf*(nodes: openArray[JsonNode]): int =
  ## Total priced cost of a message list.
  for node in nodes:
    result += approxTokens(node)

proc toolGroupEnd*(rows: openArray[JsonNode], start: int): int =
  ## Index one past the last row of the group beginning at `start`. An
  ## assistant message carrying `tool_calls` owns the `tool` results that
  ## answer it: a slice at any other boundary describes a conversation the
  ## provider refuses ("An assistant message with 'tool_calls' must be
  ## followed by tool messages responding to each 'tool_call_id'").
  result = start + 1
  if start < 0 or start >= rows.len: return max(result, start)
  let m = rows[start]
  if m == nil or m.kind != JObject or m{"role"}.getStr("") != "assistant":
    return
  let calls = m{"tool_calls"}
  if calls == nil or calls.kind != JArray or calls.len == 0: return
  while result < rows.len and rows[result] != nil and
      rows[result].kind == JObject and
      rows[result]{"role"}.getStr("") == "tool":
    inc result

proc groupBounds*(rows: openArray[JsonNode]): seq[tuple[first, stop: int]] =
  ## Every whole-message/tool-group span of the covered rows, in order.
  var i = 0
  while i < rows.len:
    let stop = toolGroupEnd(rows, i)
    result.add((first: i, stop: max(stop, i + 1)))
    i = max(stop, i + 1)

proc omissionMarker(group: openArray[JsonNode], chars: int): JsonNode =
  ## One user-role message standing in for a group too large to send. User
  ## role on purpose: the group may have been an assistant tool-call batch,
  ## and emitting that shape with its results removed is what a strict
  ## provider rejects. The summarizer is told what was omitted so it can say
  ## "content omitted" instead of inventing it (contract §5 step 4).
  var names: seq[string]
  for m in group:
    let n = m{"name"}.getStr("")
    if n.len > 0 and n notin names: names.add n
  var body = "[compaction: " & $group.len & " message(s) of this span were too " &
    "large to include in the summarization request (" & $chars &
    " chars omitted"
  if names.len > 0:
    body.add "; tools: " & names.join(", ")
  body.add "). Treat their content as unavailable rather than guessing it."
  result = %*{"role": "user", "content": body}

type PackedCall* = object
  ## One auxiliary request's worth of covered rows.
  rows*: seq[JsonNode]
  ## Rows the budget forced us to omit (count), never silent: the marker that
  ## replaced them is in `rows`.
  omitted*: int

proc packChunks*(rows: seq[JsonNode], budget: int): seq[PackedCall] =
  ## Pack the covered rows into sequential chunks that each price at or below
  ## `budget` tokens, at whole-message/tool-group boundaries. A single group
  ## larger than the whole budget is replaced by one omission marker (never a
  ## silent drop, never an over-budget call). Returns one empty chunk for an
  ## empty span so the caller's loop is uniform.
  if rows.len == 0:
    return @[PackedCall(rows: @[], omitted: 0)]
  for (first, stop) in groupBounds(rows):
    var group: seq[JsonNode]
    var cost = 0
    for i in first ..< stop:
      group.add rows[i]
      cost += approxTokens(rows[i])
    if cost > budget:
      let chars = ($group).len
      var marker = omissionMarker(group, chars)
      if budget > 0 and approxTokens(marker) > budget:
        marker = %*{"role": "user", "content":
          "[compaction: one oversized group omitted from the summarization request]"}
      if result.len == 0 or
          approxTokensOf(result[^1].rows) + approxTokens(marker) > budget:
        result.add(PackedCall(rows: @[marker], omitted: group.len))
      else:
        result[^1].rows.add marker
        result[^1].omitted += group.len
      continue
    if result.len == 0 or
        approxTokensOf(result[^1].rows) + cost > budget:
      result.add(PackedCall(rows: @[], omitted: 0))
    result[^1].rows.add group
