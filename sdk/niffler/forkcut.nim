## Fork/branch cut — the replayable-prefix rules shared by the agent
## component's forks (`agent_spawn {fork}`, `agent_fork`) and core's
## `session_branch` (issue #67).
##
## ONE implementation, pure: both callers feed it the same `seq[JsonNode]`
## message values and get back the same block spans. A branch that computed a
## different cut from a fork would be two answers to "where may a history be
## copied safely?" — the class of bug where a copy silently ends mid-tool-round
## and the derived conversation's first request is refused by a strict backend.
##
## The rules (each learned from a measured failure):
##
## - A TURN BLOCK is a half-open [start, stop) range of transcript indices
##   that opens at a user message and closes at an assistant message with no
##   tool_calls. A trailing assistant-with-tool_calls (or a dangling user
##   message) never closes, so an in-flight turn is excluded and the copy never
##   carries a dangling tool_call_id.
## - An INTERRUPTED block does not hide later turns: the scan resynchronizes at
##   a user record without inventing a result for the lost call.
## - A TURN BOUNDARY IS NOT A REASON TO DROP WHAT FOLLOWS IT: a turn that ended
##   without a closing assistant record (all rounds cancelled) must not poison
##   the rest of the transcript (the "cancelled turn made everything
##   unforkable" incident — one cancelled turn in a 244-record conversation
##   yielded ZERO blocks).
## - A SELECTION THAT DROPS EVERYTHING FAILS CLOSED — never an empty child.

import std/[json, sets]

type
  TurnBlock* = tuple[start, stop: int]
    ## A half-open [start, stop) range of transcript indices forming one
    ## COMPLETED turn.

  CutSelection* = object
    ok*: bool
    error*: string
    keep*: seq[TurnBlock]

proc forkBlocks*(msgs: openArray[JsonNode]): seq[TurnBlock] =
  ## Every replayable completed turn, in transcript order. See the module
  ## comment for why the scan looks the way it does.
  var cur = -1
  var turnId = ""
  var pending = initHashSet[string]()
  var lastUser = -1
  for i, msg in msgs:
    if msg == nil or msg.kind != JObject:
      cur = -1
      pending.clear()
      turnId = ""
      lastUser = -1
      continue
    let role = msg{"role"}.getStr("")
    if role == "summary": continue
    let id = msg{"turnId"}.getStr("")
    if role == "error" or (role == "user" and pending.len > 0):
      cur = -1
      turnId = ""
      pending.clear()
      lastUser = -1
    elif id.len > 0 and turnId.len > 0 and id != turnId:
      if pending.len == 0 and lastUser > cur:
        cur = lastUser   # a new turn opened before the last block closed
        turnId = ""
      else:
        cur = -1         # mid-tool-round corruption: exclude it entirely
        turnId = ""
        pending.clear()
        lastUser = -1
    if role == "user" and cur < 0: cur = i
    if cur < 0: continue
    if id.len > 0: turnId = id
    if role == "user": lastUser = i
    case role
    of "assistant":
      let tc = msg{"tool_calls"}
      if pending.len > 0:
        cur = -1
      elif tc == nil or tc.kind == JNull or (tc.kind == JArray and tc.len == 0):
        result.add((cur, i + 1))
        cur = -1
      elif tc.kind == JArray:
        for call in tc:
          let callId = call{"id"}.getStr("")
          if callId.len == 0 or callId in pending:
            cur = -1
            break
          pending.incl(callId)
      else:
        cur = -1
    of "tool":
      let callId = msg{"tool_call_id"}.getStr("")
      if callId notin pending: cur = -1
      else: pending.excl(callId)
    of "user": discard
    else: cur = -1
    if cur < 0:
      turnId = ""
      pending.clear()
      lastUser = -1

proc blockChars(msgs: openArray[JsonNode]; b: TurnBlock): int =
  for j in b.start ..< b.stop:
    let content = msgs[j]{"content"}
    if content != nil: result += ($content).len

proc selectBlocks*(blocks: seq[TurnBlock]; msgs: openArray[JsonNode];
                   mode: string; lastK, maxChars: int): CutSelection =
  ## Choose which completed turns to copy, by the fork budget (or all of them).
  ## The cut ALWAYS lands on block boundaries; a selection that drops
  ## everything fails closed.
  if blocks.len == 0:
    result = CutSelection(ok: false,
      error: "nothing to fork: this conversation has no completed turn yet")
    return
  case mode
  of "all":
    result = CutSelection(ok: true, keep: blocks)
  of "lastK":
    result = CutSelection(ok: true,
      keep: blocks[^min(lastK, blocks.len) .. ^1])
  of "maxChars":
    var total = 0
    var i = blocks.len - 1
    while i >= 0:
      let bc = blockChars(msgs, blocks[i])
      if total + bc > maxChars: break
      total += bc
      dec i
    if i + 1 > blocks.len - 1:
      result = CutSelection(ok: false,
        error: "fork.maxChars " & $maxChars & " is smaller than the " &
               "last completed turn — nothing fits")
      return
    result = CutSelection(ok: true, keep: blocks[i + 1 .. ^1])
  else:
    result = CutSelection(ok: false, error: "unknown fork mode")

proc copyPlan*(msgs: openArray[JsonNode]; keep: seq[TurnBlock];
               child: string; countLeadingGap = true): tuple[records: seq[JsonNode], skipped: int] =
  ## The message records a fork or a branch COPIES, in order: every record of
  ## every kept block, under the child's conversationId, with per-message
  ## `usage` dropped (the child's token accounting is its own; copying the
  ## parent's meters would lie twice) and `summary`/`error` roles skipped (a
  ## summary is a derivation of records also being copied; error records are
  ## the parent's turn audit).
  ##
  ## ONE copy rule for both callers, so a branch and a fork never disagree
  ## about what "copied history" means. The caller writes the records under
  ## dense child ids; this only decides WHICH records and what they say.
  ##
  ## `skipped` counts records the selection excluded that were not
  ## summary/error (the interrupted turns between kept blocks).
  if keep.len == 0: return
  # A budgeted fork intentionally drops its prefix; that is not corruption.
  var next = if countLeadingGap: 0 else: keep[0].start
  for b in keep:
    for j in next ..< b.start:
      let role = msgs[j]{"role"}.getStr("")
      if role notin ["summary", "error"]: inc result.skipped
    next = b.stop
    for j in b.start ..< b.stop:
      let src = msgs[j]
      let role = src{"role"}.getStr("")
      if role in ["summary", "error"]: continue
      var rec = src.copy()
      # json.delete raises KeyError on an absent key — user/tool messages
      # carry no usage at all
      if rec.hasKey("usage"): rec.delete("usage")
      rec["conversationId"] = %child
      result.records.add rec
