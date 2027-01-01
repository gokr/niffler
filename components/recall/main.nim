## context_recall — tool resolving the replaced-content reference space
## (docs/research/COMPACTION.md §5.3).
##
## Content leaves the model's context in two ways — execution-time spills
## and compaction-time prunes/checkpoints — and both must stay retrievable.
## Every prune/spill notice names a ref; this tool resolves it:
##
##   {"source": "canonical",  "id": "conv-…:000090"}  → store message body
##   {"source": "spill",      "id": "conv-…:000090"}  → full original capture
##   {"source": "checkpoint", "id": "conv-…#ck3"}     → projection checkpoint
##
## mode:search answers the question a ref cannot: "which messages mentioned
## X?" — it greps the conversation's whole canonical history, including the
## span a trim or compaction removed from the projection, and returns bounded
## one-line hits whose ids are then fetchable as refs. That is the only way
## back into history that no notice points at (a trim drops 845 messages and
## names just the range).
##
## Failure is never worse than the status quo: an unresolvable ref returns a
## clear error naming what is unavailable — and the runner only ever prunes
## content whose original it first durably kept (canonical body or spill
## document), so a broken spill doc can never cost the last copy.

import std/[json, sets, strutils]
import niffler/[sdk, checkpointhistory, prompthint]

const
  recallMaxBytes = 262_144     ## hard byte ceiling per recalled document
  recallDefaultLines = 2000    ## mirrors read's default line cap
  matchDefaultLines = 50
  searchDefaultMatches = 20    ## one-line hits per search; the body is a ref away

proc paged(s: string, offset, limit: int): tuple[text: string, totalLines: int,
                                                 truncated: bool] =
  ## Line paging with a hard byte ceiling (capBytes keeps head+tail and says
  ## exactly what was cut — the model can narrow with mode:match instead of
  ## re-paging blindly).
  var lines = s.split('\n')
  if lines.len > 0 and lines[^1].len == 0: lines.setLen(lines.len - 1)
  result.totalLines = lines.len
  let start = max(offset - 1, 0)
  if start >= lines.len:
    result.text = ""
    return
  let stop = min(start + max(limit, 1), lines.len)
  result.text = lines[start ..< stop].join("\n")
  result.truncated = stop < lines.len or result.text.len > recallMaxBytes
  if result.text.len > recallMaxBytes:
    result.text = capBytes(result.text, recallMaxBytes,
      "page with offset/limit or narrow with mode:match")

proc matchLines(s, query: string, limit: int): string =
  ## Cheap grep over the recalled document: the lines containing query,
  ## capped, so "which of the 400 error lines was the timeout one" costs
  ## one call instead of paging the whole capture through context.
  var count = 0
  for line in s.split('\n'):
    if line.contains(query):
      result.add(line & "\n")
      inc count
      if count >= limit:
        result.add("[context_recall: match list capped at " & $limit &
                   " lines — narrow the query]\n")
        break

proc searchSnippet(m: JsonNode, query: string, maxBytes: int): string =
  ## One line that shows why a message matched: the first content line holding
  ## the query, else a window into the raw record (a hit inside tool_call
  ## arguments — the command a message ran — has no content line of its own).
  let needle = query.toLowerAscii()
  let content = m{"content"}.getStr("")
  if content.toLowerAscii().contains(needle):
    for line in content.split('\n'):
      if line.toLowerAscii().contains(needle):
        var s = line.strip()
        if s.len > maxBytes: s = s[0 ..< maxBytes] & " …"
        return s
  let raw = $m
  let at = raw.toLowerAscii().find(needle)
  if at < 0: return ""
  let startAt = max(at - 60, 0)
  let endAt = min(at + maxBytes, raw.len)
  (if startAt > 0: "…" else: "") & raw[startAt ..< endAt] &
    (if endAt < raw.len: "…" else: "")

func convOf*(id: string): string =
  ## "conv-…:000090" / "conv-…:#ck3" → the conversation id part.
  for i, c in id:
    if c == ':' or c == '#': return id[0 ..< i]
  id

proc conversationsOf(matches: JsonNode): JsonNode =
  ## The distinct conversation ids a hit list came from, in first-seen order.
  ## A cross-conversation search is a disclosure, and a disclosure the caller
  ## cannot SEE is one it cannot judge — so the ids travel with the result
  ## instead of being implied by `"*"`. Bounded by the hit count, so this
  ## cannot grow the reply.
  result = newJArray()
  var seen = initHashSet[string]()
  if matches == nil: return
  for m in matches:
    let conv = convOf(m{"id"}.getStr(""))
    if conv.len == 0 or conv in seen: continue
    seen.incl conv
    result.add(%conv)

proc searchGrep(c: Component, conv, query, roleFilter, scope: string,
                limit: int): JsonNode =
  ## Substring fallback lane — used only when the store cannot search
  ## (issue #51's degraded path). Greps the conversation's canonical
  ## history — including every message a trim or compaction removed from
  ## the projection, which no ref points at — returning bounded one-line
  ## hits whose ids are fetchable as refs.
  let prefix = if scope == "session": conv & ":" else: ""
  var matches = newJArray()
  var scanned = 0
  var capped = false
  for item in c.storeListAll("message", prefix):
    let m = item.value
    if m == nil or m.kind != JObject: continue
    let role = m{"role"}.getStr("")
    if roleFilter.len > 0 and role != roleFilter: continue
    inc scanned
    if not ($m).toLowerAscii().contains(query.toLowerAscii()): continue
    let seqNo = block:
      let colon = item.id.rfind(':')
      var n = -1
      if colon >= 0:
        try: n = parseInt(item.id[colon + 1 .. ^1])
        except CatchableError: discard
      n
    matches.add(%*{"id": item.id, "role": role, "seq": seqNo,
                   "snippet": searchSnippet(m, query, 200)})
    if matches.len >= limit:
      capped = true
      break
  %*{"conversation": (if scope == "session": conv else: "*"), "query": query,
     "mode": "search", "scope": scope, "via": "grep", "ranked": false,
     "scanned": scanned, "count": matches.len, "matches": matches,
     "capped": capped}

proc searchViaStore(c: Component, conv, query, roleFilter, scope: string,
                    limit: int): JsonNode =
  ## Ranked search over the store's server-side index (issue #51): FTS
  ## relevance on the sqlite engine, an unranked scan on engines without
  ## one — the reply's `ranked` flag says which, never silently. Over-
  ## fetches when a role filter applies (ranking happens before the
  ## filter). Raises on any store failure: searchConversation then falls
  ## back to the grep lane.
  var ask = limit
  if roleFilter.len > 0:
    ask = min(limit * 3, 1000)
  var args = %*{"kind": "message", "query": query,
                "rank": true, "snippet": true, "limit": ask}
  if scope == "session":
    args["idPrefix"] = %(conv & ":")
  let r = c.requestOk("store", "search", args, 10_000)
  let ranked = r{"ranked"}.getBool(false)
  var matches = newJArray()
  var capped = false
  for item in r{"items"}:
    let m = item{"value"}
    if m == nil or m.kind != JObject: continue
    let role = m{"role"}.getStr("")
    if roleFilter.len > 0 and role != roleFilter: continue
    let id = item{"id"}.getStr("")
    let seqNo = block:
      let colon = id.rfind(':')
      var n = -1
      if colon >= 0:
        try: n = parseInt(id[colon + 1 .. ^1])
        except CatchableError: discard
      n
    var snip = item{"snippet"}.getStr("")
    if snip.len == 0:
      snip = searchSnippet(m, query, 200)
    matches.add(%*{"id": id, "role": role, "seq": seqNo, "snippet": snip})
    if matches.len >= limit:
      capped = true
      break
  %*{"conversation": (if scope == "session": conv else: "*"), "query": query,
     "mode": "search", "scope": scope, "via": "store.search",
     "ranked": ranked, "count": matches.len, "matches": matches,
     "capped": capped,
     # Which conversations these hits came from. A cross-conversation search
     # is a disclosure, and a disclosure the caller cannot SEE is one it cannot
     # judge — so the ids travel with the result instead of being implied by
     # `"*"`. Empty for a single-conversation search, where the answer is the
     # one id the caller already named.
     "conversations": conversationsOf(matches)}

proc searchConversation(c: Component, conv, query, roleFilter, scope: string,
                        limit: int): JsonNode =
  ## The search lane: ranked store search first (issue #51), the
  ## substring grep only when the store cannot search. Matches are
  ## bounded one-liners: recognize the hit here, then fetch the body by
  ## ref (mode:full) only if it matters.
  if scope == "session" and conv.len == 0:
    raise newException(ValueError,
      "search needs a conversation: pass \"session\" (the runner injects " &
      "it for session calls; a direct bus call must name one)")
  if query.len == 0:
    raise newException(ValueError,
      "search needs \"query\" (words to find — matched as token prefixes)")
  try:
    return searchViaStore(c, conv, query, roleFilter, scope, limit)
  except CatchableError:
    return searchGrep(c, conv, query, roleFilter, scope, limit)

func excerpt(s: string, cap: int): string =
  if s.len <= cap: return s
  var stop = cap
  while stop > 0 and (ord(s[stop]) and 0xc0) == 0x80: dec stop
  s[0 ..< stop] & "…"

proc exchange(c: Component, conv: string, anchor: JsonNode, choice: string): JsonNode =
  ## Walk only the adjacent tool group. Never pair by position or cross a
  ## missing record: providers may reuse call ids in subsequent groups.
  let id = anchor{"id"}.getStr("")
  let prefix = conv & ":"
  if anchor{"source"}.getStr("") != "canonical" or not id.startsWith(prefix):
    raise newException(ValueError, "exchange requires a canonical ref in this session")
  let n = parseInt(id[prefix.len .. ^1])
  func key(i: int): string = prefix & align($i, 6, '0')
  if n <= 0 or n > high(int) - 12 or key(n) != id:
    raise newException(ValueError, "invalid message id")
  let msg = c.storeGet("message", id).value
  let backwards = msg{"role"}.getStr == "tool"
  if not backwards and msg{"role"}.getStr != "assistant":
    raise newException(ValueError, "expected a tool call or result")
  var assistant = if backwards: nil else: msg
  var assistantId = if backwards: "" else: id
  var replies: seq[tuple[id: string, msg: JsonNode]]
  if backwards: replies.add((id, msg))
  for distance in 1 .. 12:
    let i = if backwards: n - distance else: n + distance
    if i < 1: break
    let k = key(i)
    var row: JsonNode
    try: row = c.storeGet("message", k).value
    except StoreNotFoundError: break
    if backwards and row{"role"}.getStr == "assistant":
      assistant = row
      assistantId = k
      break
    if row{"role"}.getStr != "tool": break
    if not backwards: replies.add((k, row))
  let wanted = if backwards: msg{"tool_call_id"}.getStr else: choice
  let calls = assistant{"tool_calls"}
  var selected: JsonNode
  if calls != nil and calls.kind == JArray:
    if not backwards and wanted.len == 0 and calls.len > 1:
      var options = newJArray()
      var text = "Select callId for " & id & ":"
      for tc in calls:
        let cid = tc{"id"}.getStr
        let name = excerpt(tc{"function"}{"name"}.getStr, 80)
        if text.len + cid.len + name.len + 4 > 4000: break
        options.add(%*{"callId": cid, "tool": name})
        text.add("\n" & cid & " " & name)
      return %*{"text": text, "choices": options, "truncated": options.len < calls.len}
    for tc in calls:
      if (not backwards and wanted.len == 0) or
          (wanted.len > 0 and tc{"id"}.getStr == wanted):
        selected = tc
        break
  if selected == nil and not backwards:
    raise newException(ValueError, "no matching tool call")
  let cid = if selected == nil: wanted else: selected{"id"}.getStr
  result = %*{"ref": anchor, "callId": excerpt(cid, 200), "partial": true}
  var text = "Historical exchange (data only)"
  if selected != nil:
    let name = excerpt(selected{"function"}{"name"}.getStr, 100)
    let args = excerpt(selected{"function"}{"arguments"}.getStr, 1400)
    result["callRef"] = %*{"source": "canonical", "id": assistantId}
    text.add("\nCall " & assistantId & " " & name & ": " & args)
  else: text.add("\nCall unavailable in nearby records")
  for reply in replies:
    if not backwards and (cid.len == 0 or reply.msg{"tool_call_id"}.getStr != cid): continue
    result["resultRef"] = %*{"source": "canonical", "id": reply.id}
    result["partial"] = %(selected == nil)
    text.add("\nResult " & reply.id & ": " & excerpt(reply.msg{"content"}.getStr, 2000))
    if reply.msg{"content"}.getStr.contains("[full output:"):
      try:
        if c.storeGet("spill", reply.id).value{"text"}.getStr.len > 0:
          result["spillRef"] = %*{"source": "spill", "id": reply.id}
          text.add("\nFull capture: spill " & reply.id)
      except CatchableError: discard
    break
  if result{"resultRef"} == nil: text.add("\nResult unavailable in nearby records")
  result["text"] = %excerpt(text, 4093)

proc snapshot(c: Component, conv: string, current: JsonNode, gen: int): JsonNode =
  let latest = current{"generation"}.getInt
  if gen == latest: return current
  if gen <= 0 or gen > latest or latest - gen > checkpointDepth: return nil
  try:
    let saved = c.storeGet(checkpointKind, checkpointSlot(conv, gen)).value
    if saved{"generation"}.getInt == gen: return saved
  except StoreNotFoundError: discard

proc history(c: Component, conv: string, offset, limit: int): JsonNode =
  var current: JsonNode
  try: current = c.storeGet("context_projection", conv).value
  except StoreNotFoundError: discard
  let latest = current{"generation"}.getInt
  let total = min(latest, checkpointDepth + 1)
  let start = clamp(offset, 1, total + 1) - 1
  let stop = min(total, start + clamp(limit, 1, checkpointDepth + 1))
  var items = newJArray()
  for i in start ..< stop:
    let gen = latest - i
    let row = snapshot(c, conv, current, gen)
    var item = %*{"generation": gen, "available": row != nil}
    if row != nil:
      let cp = row{"checkpoint"}
      item["ref"] = %*{"source": "checkpoint", "id": conv & "#ck" & $gen}
      item["covered"] = row{"covered"}
      item["preview"] = %excerpt(cp{"completedWork"}{0}.getStr(cp{"objective"}.getStr), 240)
    items.add(item)
  result = %*{"items": items, "latest": latest, "hasMore": stop < total}
  if stop < total: result["nextOffset"] = %(stop + 1)

proc resolveRef(c: Component, refNode: JsonNode, mode, query: string,
                offset, limit: int): JsonNode =
  ## Resolve one reference to text (+ provenance). Errors raise ValueError —
  ## the caller converts to a per-ref error entry so an array of refs
  ## degrades independently.
  let source = refNode{"source"}.getStr("")
  let id = refNode{"id"}.getStr("")
  if id.len == 0:
    raise newException(ValueError, "ref is missing its id")
  case source
  of "canonical":
    # The stored message body — never edited after the fact, so this is the
    # un-pruned original whenever canonical is the full copy.
    let item = c.storeGet("message", id)
    if item.value == nil or item.value.kind == JNull:
      raise newException(ValueError,
        "canonical message " & id & " not found — it may predate this store")
    let text = item.value{"content"}.getStr("")
    if mode == "match":
      if query.len == 0:
        raise newException(ValueError, "mode:match needs query")
      result = %*{"ref": refNode, "text": matchLines(text, query, limit),
                  "bytes": text.len, "matches": true}
    else:
      let pg = paged(text, offset, limit)
      result = %*{"ref": refNode, "text": pg.text, "bytes": text.len,
                  "totalLines": pg.totalLines}
      if pg.truncated: result["truncated"] = %true
  of "spill":
    # The full original capture (execution-time spill, promoted to the store
    # by the runner at append time) — byte-identical to what the tool
    # produced, bounded by the same paging discipline as read.
    let item = c.storeGet("spill", id)
    if item.value == nil or item.value.kind == JNull:
      raise newException(ValueError,
        "spill document " & id & " not found — it may have been swept or " &
        "this result predates spill promotion; the canonical transcript " &
        "still holds what entered context")
    let text = item.value{"text"}.getStr("")
    if text.len == 0:
      # A malformed/empty document must never masquerade as a successful
      # recall of nothing — the runner's prune gate treats this the same as
      # a missing document and keeps the original un-pruned.
      raise newException(ValueError,
        "spill document " & id & " is empty or malformed (no text field)")
    if mode == "match":
      if query.len == 0:
        raise newException(ValueError, "mode:match needs query")
      result = %*{"ref": refNode, "text": matchLines(text, query, limit),
                  "bytes": text.len, "matches": true}
    else:
      let pg = paged(text, offset, limit)
      result = %*{"ref": refNode, "text": pg.text, "bytes": text.len,
                  "totalLines": pg.totalLines}
      if pg.truncated: result["truncated"] = %true
  of "checkpoint":
    # The projection record's checkpoint (§6.2) — the model can re-read what
    # a compaction summarized, including the files list. Populated from
    # step 4 on; until then the store has no projection record, and the
    # error says exactly that.
    let conv = convOf(id)
    var item: StoreItem
    try:
      item = c.storeGet("context_projection", conv)
    except StoreNotFoundError:
      raise newException(ValueError,
        "no projection record for " & conv & " — nothing has been compacted yet")
    if item.value == nil or item.value.kind == JNull:
      raise newException(ValueError,
        "no projection record for " & conv & " — nothing has been compacted yet")
    let prefix = conv & "#ck"
    if not id.startsWith(prefix): raise newException(ValueError, "invalid checkpoint ref")
    let gen = parseInt(id[prefix.len .. ^1])
    if gen <= 0 or prefix & $gen != id: raise newException(ValueError, "invalid checkpoint generation")
    let row = snapshot(c, conv, item.value, gen)
    if row == nil:
      raise newException(ValueError, "checkpoint " & id & " superseded or unavailable")
    result = %*{"ref": refNode, "checkpoint": row{"checkpoint"}, "generation": gen,
                "archived": gen != item.value{"generation"}.getInt}

  else:
    raise newException(ValueError,
      "unknown ref source \"" & source & "\" — expected canonical, spill or checkpoint")

proc main() =
  let comp = newComponent("recall", "0.1.0", "Retrieve content that left the context: canonical messages, spills, checkpoints, history search and release hints.")

  let schema = toolSchema(%*{
    "ref": {"description": "One reference ({source, id}) or an array of them — every notice in the conversation names its ref verbatim; mode:search instead returns ids you can pass here as {source: \"canonical\", id: <hit id>}",
            "oneOf": [{"type": "object"}, {"type": "array", "items": {"type": "object"}}]},
    "callId": {"type": "string", "description": "exchange: select a parallel call by id"},
    "mode": {"type": "string", "enum": ["full", "match", "search", "exchange", "history"],
             "description": "exchange opens a canonical call/result pair in this session; history lists checkpoint snapshots newest first (offset/limit); full (default) returns the paged document for a ref; match greps ONE document's lines; search finds messages across the conversation history, ranked by relevance through the store's search index (falling back to a substring grep when the store cannot search)"},
    "query": {"type": "string",
              "description": "match: return only the lines containing this. search: the words to find, matched as case-insensitive token prefixes, across every message — including messages a trim or compaction removed from your context. The index covers message text, reasoning, and tool-call names/arguments (the paths, patterns and commands a session touched), so searching a filename or a pattern reaches the call that used it"},
    "session": {"type": "string",
                "description": "search: which conversation to search (defaults to this one)"},
    "scope": {"type": "string", "enum": ["session", "all"],
              "description": "search: \"session\" (default) searches this conversation; \"all\" searches every stored conversation on this harness. Use \"all\" when the answer is not in this thread — \"where did we work out the retry policy?\" — and note that the reply names the conversations it read (`conversations`) so you can cite where a hit came from"},
    "role": {"type": "string",
             "description": "search: only messages with this role (user, assistant, tool, system, error)"},
    "offset": {"type": "integer", "minimum": 1,
               "description": "full mode: start line (default 1)"},
    "limit": {"type": "integer", "minimum": 1,
              "description": "full mode: max lines (default 2000, read's cap); match/search mode: max results (default 50 / 20)"}
  }, description = "Retrieve original content that was replaced in this conversation's context (pruned tool results, spilled command output, compaction checkpoints). Every notice naming replaced content carries its ref verbatim — pass it back here unchanged. mode:search finds messages across the conversation's ENTIRE history — including the span a trim or compaction dropped, where no notice names individual refs — ranked by relevance through the store's search index, returning bounded one-line hits you can then read in full by ref. Reach for it when exact wording or the full body of a large result matters and the ref is unknown (which messages discussed X?), or when a summary lost a detail you need back. Searching scope: \"all\" also finds what OTHER conversations established (a decision, a command that worked, a gotcha) — the durable memory component holds the distilled facts, while this holds what was actually said; try memory_search first for a fact, this for the discussion around it.")
  schema["x-harness"] = %*{"onDemand": true, "runner": true, "sessionId": true,
                           "timeoutMs": 15_000, "effect": "read"}

  discard comp.tool("context_recall", schema,
    proc(c: Component, args: JsonNode): JsonNode =
      let mode = args{"mode"}.getStr("full")
      if mode notin ["full", "match", "search", "exchange", "history"]:
        return errResult("unknown recall mode", "bad-request")
      if mode in ["exchange", "history"]:
        let injected = args{"__session"}{"session"}.getStr
        let conv = args{"session"}.getStr(injected)
        if conv.len == 0 or (injected.len > 0 and conv != injected) or
            args{"scope"}.getStr("session") != "session":
          return errResult("this mode requires the current session", "forbidden")
        try:
          if mode == "history":
            return okResult(history(c, conv, args{"offset"}.getInt(1), args{"limit"}.getInt(9)))
          return okResult(exchange(c, conv, args{"ref"}, args{"callId"}.getStr))
        except CatchableError as e:
          return errResult("context_recall: " & e.msg, "unresolvable")
      let query = args{"query"}.getStr("")
      let offset = args{"offset"}.getInt(1)
      let limit = args{"limit"}.getInt(
        if mode == "match": matchDefaultLines
        elif mode == "search": searchDefaultMatches
        else: recallDefaultLines)
      if mode == "search":
        # The conversation's whole canonical history, projection or not. The
        # runner injects __session for session calls (x-harness.sessionId);
        # direct bus callers (tests, cli) carry no lease and name the target
        # with an explicit "session".
        #
        # CROSS-CONVERSATION SEARCH IS ALLOWED (it used to be refused here). It
        # was refused as a "disclosure decision" (#51 acceptance 4), but the
        # boundary was incoherent: `session_info` already reads ANY
        # conversation's header by id with no ownership check at all, and a
        # conversation's title is the first line of its first user message — so
        # the disclosure the guard prevented already happened, more coarsely,
        # through a different tool. A rule that one tool honours and its
        # neighbour ignores is not a boundary; it is an accident of which tool
        # got the check.
        #
        # What replaces it is AUDIT, not refusal: the reply names the
        # conversations it read (`conversations`), so a disclosure is visible to
        # the caller instead of implied by a "*". That is the same instinct the
        # rest of this harness follows (sandbox `seams`, cost `unpriced`,
        # `false_completions`): state the truth rather than imply it.
        #
        # One refusal remains, and it is about PROVENANCE rather than privacy: a
        # conversation may not claim to be searching its own history while
        # naming somebody else's as `session`. That would mislabel where the
        # text came from, which no reader can recover from afterwards.
        let scope = args{"scope"}.getStr("session")
        if scope notin ["session", "all"]:
          return errResult(
            "context_recall: scope must be \"session\" or \"all\"",
            "bad-request")
        let explicit = args{"session"}.getStr("")
        let injected = args{"__session"}{"session"}.getStr("")
        if injected.len > 0 and explicit.len > 0 and explicit != injected:
          return errResult(
            "context_recall: a session call may not name another " &
            "conversation as its own — " & explicit & " is not this " &
            "conversation. Use scope: \"all\" to search other conversations.",
            "forbidden")
        let conv = if explicit.len > 0: explicit
                   else: injected
        try:
          return okResult(searchConversation(c, conv, query,
                                            args{"role"}.getStr(""),
                                            scope, limit))
        except CatchableError as e:
          return errResult("context_recall: " & e.msg, "bad-request")
      let refArg = args{"ref"}
      if refArg == nil:
        return errResult("context_recall needs ref", "bad-request")

      if refArg.kind == JArray:
        # An array of refs degrades independently: one broken reference must
        # not hide the others' content.
        var refs = newJArray()
        for r in refArg:
          try:
            refs.add(resolveRef(c, r, mode, query, offset, limit))
          except CatchableError as e:
            refs.add(%*{"ref": r, "error": e.msg})
        return okResult(%*{"refs": refs})

      try:
        let r = resolveRef(c, refArg, mode, query, offset, limit)
        return okResult(r)
      except StoreNotFoundError as e:
        return errResult("context_recall: " & e.msg, "unresolvable")
      except CatchableError as e:
        return errResult("context_recall: " & e.msg, "unresolvable"))

  # The model's own statement that a result is no longer needed. Its reply is
  # ordinary appended history; the runner reads the hints back out of the
  # projection's canonical tool calls when it reduces context (no store kind,
  # survives a restart). A preference, never an instruction: the runner
  # re-validates every id before eliding anything.
  let releaseSchema = toolSchema(%*{
    "callIds": {"type": "array", "items": {"type": "string"},
      "description": "The tool_call_id of each tool result you no longer expect to need — the id in the tool_call you issued (the same id the result carries back)."},
    "refs": {"type": "array", "items": {"oneOf": [
        {"type": "string"}, {"type": "object"}]},
      "description": "Alternative handle: canonical message ids or {source: \"canonical\", id} refs, for callers that hold them directly. Either field may be used; the runner accepts any result these name."},
    "reason": {"type": "string", "description": "Optional short note on why they are no longer needed"},
    "session": {"type": "string", "description": "Direct bus callers only: the conversation id (a session call has it injected)"}
  }, required = @[],
  description = "Tell the context manager which earlier tool results you no longer expect to need, so it may elide them when the context window fills. Name them by the tool_call_id of the call you issued (callIds). This records a PREFERENCE and changes nothing now: results stay in your context until the runner reduces it, and the original content stays recoverable through context_recall. Use it when you have extracted what you need from a large output and will not read it again — do not release your own reasoning or anything you still rely on.")
  releaseSchema["x-harness"] = %*{"onDemand": true, "sessionId": true,
    "timeoutMs": 10_000, "effect": "read",
    "releaseHints": {"field": "refs", "callIds": "callIds"}}

  discard comp.tool("context_release", releaseSchema,
    proc(c: Component, args: JsonNode): JsonNode =
      let injected = args{"__session"}{"session"}.getStr("")
      let explicit = args{"session"}.getStr("")
      if injected.len > 0 and explicit.len > 0 and explicit != injected:
        return errResult("context_release: session must be this conversation", "forbidden")
      let conv = if injected.len > 0: injected else: explicit
      if conv.len == 0:
        return errResult("context_release needs a live conversation", "forbidden")
      let refsArg = args{"refs"}
      let callsArg = args{"callIds"}
      var entries: seq[JsonNode] = @[]
      if refsArg != nil and refsArg.kind == JArray:
        for r in refsArg: entries.add r
      if callsArg != nil and callsArg.kind == JArray:
        for r in callsArg:
          if r.kind != JString or r.getStr("").len == 0:
            return errResult("callIds must be non-empty strings", "bad-request")
          entries.add %*{"id": r.getStr(""), "call": true}
      if refsArg != nil and refsArg.kind != JArray:
        return errResult("refs must be an array of canonical ids or refs", "bad-request")
      if callsArg != nil and callsArg.kind != JArray:
        return errResult("callIds must be an array of strings", "bad-request")
      if entries.len == 0 or entries.len > 64:
        return errResult("name 1..64 results via callIds and/or refs", "bad-request")
      let prefix = conv & ":"
      var accepted = newJArray()
      var acceptedIds = initHashSet[string]()
      var refused = newJArray()
      for r in entries:
        if r.kind == JObject and r{"call"}.getBool(false):
          # A tool_call_id cannot be looked up by key; the runner resolves it
          # against the projection's own tool calls when it reduces context.
          let id = r{"id"}.getStr("")
          if id in acceptedIds: continue
          acceptedIds.incl id
          accepted.add(%id)
          continue
        var id = ""
        var source = "canonical"
        if r.kind == JString: id = r.getStr("")
        elif r.kind == JObject:
          id = r{"id"}.getStr("")
          source = r{"source"}.getStr("canonical")
        else:
          refused.add(%*{"id": "", "reason": "not a string or ref"}); continue
        if source != "canonical":
          refused.add(%*{"id": id, "reason": "only canonical message ids"}); continue
        if not id.startsWith(prefix):
          refused.add(%*{"id": id, "reason": "not a message in this conversation"}); continue
        var msg: JsonNode
        try: msg = c.storeGet("message", id).value
        except StoreNotFoundError: msg = nil
        if msg == nil or msg.kind != JObject:
          refused.add(%*{"id": id, "reason": "unknown message"}); continue
        if msg{"role"}.getStr("") != "tool":
          refused.add(%*{"id": id, "reason": "only tool results can be released"}); continue
        if id in acceptedIds: continue
        acceptedIds.incl id
        accepted.add(%id)
      okResult(%*{"accepted": accepted, "refused": refused,
        "note": "preferences recorded; results are elided only when context is reduced and still qualify (tool result, outside the most recent messages)",
        "applies": "the next context reduction"}))

  # One static line into the frozen prompt template, so the recovery and
  # release levers exist before the model needs them. Static capability text
  # only; nothing volatile is put in the prefix.
  var hinted = false
  discard comp.onIdle(500) do (c: Component):
    if hinted: return
    hinted = registerPromptHint(c, "recall", "recovery-and-release",
      "Before re-running a command or re-reading a file that compaction may " &
      "have dropped, use context_recall: mode search finds messages, exchange " &
      "opens a tool call with its result, history lists earlier checkpoints; " &
      "every prune or stub notice names its ref. context_release records tool " &
      "results you no longer need, so they may be elided when the context " &
      "fills.")

  comp.run()

when isMainModule:
  main()
