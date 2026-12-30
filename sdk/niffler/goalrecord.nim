## Versioned conversation OBJECTIVE record. No enforcement, no environment
## reads, no component names: a caller persists a validated record and cites it.
##
## Why this exists (issue #52, docs/research/COMPACTION.md §4.6/§11): a
## compaction checkpoint is a MODEL'S PARAPHRASE of history. Across three or
## four generations of summarize-summarize-summarize each pass is faithful to
## the previous summary rather than to the original request, so the objective
## drifts — and nothing in the transcript can detect it, because there is no
## authoritative copy to compare a summary against. The same loss happens
## without compaction: `trimTurns` drops whole user requests.
##
## This module is deliberately PURE, like `sandboxpolicy.nim` and
## `compaction.nim`: no store, no bus, no clock beyond the caller's. That is
## what lets core validate a record it received and lets a test pin the rules
## without a harness.
##
## Two rules the whole design rests on:
##
## - **The record is DECLARED, never inferred.** No code promotes a sentence
##   from the transcript into an objective; a model may propose one and a human
##   may correct it, and nothing else.
## - **A model may not overwrite a human.** `updatedBy` records who last wrote
##   it, so a model proposal is refused (not silently applied) when the current
##   revision came from a human — `mayWrite` is the one place that rule lives.

import std/[json, strutils]

const GoalRecordVersion* = 1

const goalObjectiveMax* = 4000
  ## An objective longer than this is a transcript, not an objective. The bound
  ## is what keeps the appended context message cheap enough to re-append on
  ## every revision change without the cache cost being the whole point.

const goalItemMax* = 500
const goalMaxItems* = 20

type
  GoalStatus* = enum
    gsActive = "active"
    gsPaused = "paused"
    gsDone = "done"
    gsAbandoned = "abandoned"
      ## `abandoned` is also how a goal is CLEARED: a record that stops
      ## governing is a status change, not a deletion, so the history keeps
      ## what the conversation was once asked to do.

  GoalUpdatedBy* = enum
    guModel = "model"
    guUser = "user"

  GoalRecord* = object
    objective*: string
    constraints*, acceptance*: seq[string]
    status*: GoalStatus
    revision*: int
    updatedAt*: float
    updatedBy*: GoalUpdatedBy

proc parseStatus*(s: string): GoalStatus =
  ## Strict: an unknown status is a malformed record, never a default. A
  ## record whose state cannot be read must not be presented as active.
  case s
  of "active": gsActive
  of "paused": gsPaused
  of "done": gsDone
  of "abandoned": gsAbandoned
  else: raise newException(ValueError, "unknown goal status: " & s)

proc parseUpdatedBy*(s: string): GoalUpdatedBy =
  case s
  of "model": guModel
  of "user": guUser
  else: raise newException(ValueError, "unknown goal updatedBy: " & s)

proc validateItems(node: JsonNode, field: string): seq[string] =
  ## Absent is fine (a goal with no recorded acceptance criteria); present and
  ## wrong is a refusal, never a silently empty list.
  if node == nil or node.kind == JNull: return
  if node.kind != JArray:
    raise newException(ValueError, field & " must be an array")
  for item in node:
    if item.kind != JString:
      raise newException(ValueError, field & " entries must be strings")
    let s = item.getStr()
    if s.strip().len == 0:
      raise newException(ValueError, field & " entries must be non-empty")
    if s.len > goalItemMax:
      raise newException(ValueError,
        field & " entries must be at most " & $goalItemMax & " characters")
    if s notin result: result.add s
  if result.len > goalMaxItems:
    raise newException(ValueError,
      field & " holds at most " & $goalMaxItems & " entries")

proc decodeGoalRecord*(node: JsonNode): GoalRecord =
  ## Strict decoding: unsupported versions or malformed records raise rather
  ## than yielding a half-valid goal. A caller that cannot read the record must
  ## treat the objective as UNKNOWN — never as "none" — because a forgotten
  ## objective and an absent one are different facts.
  if node == nil or node.kind != JObject:
    raise newException(ValueError, "goal record must be an object")
  for key, _ in node:
    if key notin ["version", "objective", "constraints", "acceptance",
                  "status", "revision", "updatedAt", "updatedBy"]:
      raise newException(ValueError, "unknown goal record field: " & key)
  if node{"version"} == nil or node{"version"}.kind != JInt or
      node{"version"}.getInt() != GoalRecordVersion:
    raise newException(ValueError, "unsupported goal record version")
  let obj = node{"objective"}
  if obj == nil or obj.kind != JString:
    raise newException(ValueError, "objective must be a string")
  result.objective = obj.getStr().strip()
  if result.objective.len > goalObjectiveMax:
    raise newException(ValueError,
      "objective must be at most " & $goalObjectiveMax & " characters")
  result.constraints = validateItems(node{"constraints"}, "constraints")
  result.acceptance = validateItems(node{"acceptance"}, "acceptance")
  let st = node{"status"}
  if st == nil or st.kind != JString:
    raise newException(ValueError, "status must be a string")
  result.status = parseStatus(st.getStr())
  let rev = node{"revision"}
  if rev == nil or rev.kind != JInt or rev.getInt() < 1:
    raise newException(ValueError, "revision must be a positive integer")
  result.revision = rev.getInt()
  let at = node{"updatedAt"}
  if at == nil or (at.kind != JFloat and at.kind != JInt) or
      at.getFloat() <= 0:
    raise newException(ValueError, "updatedAt must be a positive timestamp")
  result.updatedAt = at.getFloat()
  let by = node{"updatedBy"}
  if by == nil or by.kind != JString:
    raise newException(ValueError, "updatedBy must be a string")
  result.updatedBy = parseUpdatedBy(by.getStr())
  # An ACTIVE goal must say what the objective is. The other statuses may carry
  # an empty objective (a conversation cleared before it set one), which is why
  # this is a status-conditional rule rather than a blanket one.
  if result.status == gsActive and result.objective.len == 0:
    raise newException(ValueError, "an active goal requires a non-empty objective")

proc encodeGoalRecord*(rec: GoalRecord): JsonNode =
  %*{"version": GoalRecordVersion, "objective": rec.objective,
     "constraints": rec.constraints, "acceptance": rec.acceptance,
     "status": $rec.status, "revision": rec.revision,
     "updatedAt": rec.updatedAt, "updatedBy": $rec.updatedBy}

proc governs*(rec: GoalRecord): bool =
  ## Does this record still constrain the conversation? `paused` does: the
  ## objective is still the objective, work just is not proceeding. Only a
  ## terminal status releases it.
  rec.status in {gsActive, gsPaused} and rec.objective.len > 0

proc digest*(rec: GoalRecord): string =
  ## A stable fingerprint of the parts that MATTER to a model reading the
  ## record — deliberately excluding `updatedAt`, so a clock-only touch does not
  ## look like a semantic change to a caller comparing digests.
  var h = 0
  let basis = rec.objective & "\x1f" & rec.constraints.join("\x1e") &
              "\x1f" & rec.acceptance.join("\x1e") & "\x1f" & $rec.status
  for ch in basis:
    h = (h * 31 + ord(ch)) and 0x7FFFFFFF
  $h

type
  GoalWriteVerdict* = enum
    gwOk
    gwRefuseHumanOwned   ## a model may not overwrite a human's correction
    gwRefuseStale        ## the caller's base revision is not current

proc writeVerdict*(current: GoalRecord; currentKnown: bool;
                   by: GoalUpdatedBy; baseRevision: int): GoalWriteVerdict =
  ## May this write proceed? The one place the "a model never overwrites a
  ## human" rule lives, so both the tool and the human control consult the same
  ## decision instead of each re-deriving it.
  ##
  ## `baseRevision` < 0 means "no compare-and-set" (a deliberate overwrite by
  ## the entity that owns the record). Anything else must match the current
  ## revision: a stale base is a refusal, not a silent last-writer-wins merge.
  # Compare-and-set applies to EVERY writer. Writing this check for humans only
  # was a real bug: a model that read revision 2 and wrote against it after
  # someone else advanced the record silently overwrote that edit — the exact
  # lost update the base revision exists to prevent.
  if currentKnown and baseRevision >= 0 and baseRevision != current.revision:
    return gwRefuseStale
  if currentKnown and current.updatedBy == guUser and by == guModel:
    # The human's objective stands until the human changes it. A model may
    # still PROPOSE one in its own reply; it may not silently replace the
    # record the human corrected.
    return gwRefuseHumanOwned
  gwOk

proc newGoalRecord*(objective: string; constraints, acceptance: seq[string];
                    by: GoalUpdatedBy; at: float; previous: GoalRecord;
                    previousKnown: bool): GoalRecord =
  ## Build the next revision. `revision` advances monotonically from the
  ## previous record (or starts at 1), and the status resets to active because
  ## setting an objective is an intention to work on it.
  result.objective = objective.strip()
  result.constraints = constraints
  result.acceptance = acceptance
  result.status = gsActive
  result.revision = (if previousKnown: previous.revision + 1 else: 1)
  result.updatedAt = at
  result.updatedBy = by

proc patchedGoalRecord*(base: GoalRecord; objective = "";
                        constraints: seq[string] = @[];
                        acceptance: seq[string] = @[];
                        status = ""; by: GoalUpdatedBy; at: float): GoalRecord =
  ## Apply a partial update. Empty strings and empty seqs mean "unchanged" —
  ## a caller that wants to CLEAR a list says so with `status`, not by sending
  ## an empty list, so a typo'd field cannot silently erase an acceptance
  ## criterion the human wrote.
  result = base
  if objective.len > 0: result.objective = objective.strip()
  if constraints.len > 0: result.constraints = constraints
  if acceptance.len > 0: result.acceptance = acceptance
  if status.len > 0: result.status = parseStatus(status)
  result.revision = base.revision + 1
  result.updatedAt = at
  result.updatedBy = by

proc renderGoalContext*(rec: GoalRecord, baseline: bool): string =
  ## The appended context message. Two shapes:
  ##
  ## - `baseline`: the record re-stated VERBATIM after a compaction or trim, so
  ##   the objective survives a rebuild by being restated rather than
  ##   paraphrased. This is the whole point of the issue.
  ## - otherwise: a revision CHANGED, which is the "self-superseding runtime
  ##   context" shape — the model learns the objective moved, and the new text
  ##   supersedes whatever an earlier block said.
  ##
  ## Both are plain history at the tail of the request, never a rewrite of the
  ## frozen prefix: a goal change must not emit a `reset:*` rebuild (issue #52
  ## criterion 5, AGENTS.md "Prompt-cache discipline").
  ##
  ## A record that no longer governs renders as an explicit CLEARED notice —
  ## silence would leave the previous block standing in the model's mind.
  let head = if baseline: "<conversation_objective_restated"
             else: "<conversation_objective_changed"
  result = head & " revision=\"" & $rec.revision & "\">\n"
  if not rec.governs():
    result &= "CLEARED: the objective for this conversation no longer applies " &
      "(status: " & $rec.status & "). Do not treat any earlier objective " &
      "statement as current.\n"
    result &= "</" & head[1 .. ^1] & ">"
    return
  result &= "Objective: " & rec.objective & "\n"
  if rec.status == gsPaused:
    result &= "Status: PAUSED — the objective stands; work is not proceeding " &
      "until a human resumes it.\n"
  if rec.constraints.len > 0:
    result &= "Constraints:\n"
    for c in rec.constraints: result &= "- " & c & "\n"
  if rec.acceptance.len > 0:
    result &= "Acceptance (how completion is judged):\n"
    for a in rec.acceptance: result &= "- " & a & "\n"
  if baseline:
    result &= "This is the authoritative objective, restated verbatim because " &
      "earlier history was summarized or trimmed. Progress reported below may " &
      "be a summary; THIS text is not.\n"
  result &= "</" & head[1 .. ^1] & ">"

const goalMarkerKey* = "goal"
  ## The message key that marks an injected goal block: `{revision, digest,
  ## baseline, status}`. It is how a resumed runner derives which revision the
  ## conversation already saw WITHOUT persisting extra state — the history is
  ## the record (the same rule compaction and the tool-pair repair follow).

proc latestGoalMarker*(messages: openArray[JsonNode]):
    tuple[seen: bool, digest: string, revision: int] =
  ## The newest injected goal block in a projection, if any.
  ##
  ## The marker IS the record of what the model has already been told, so this
  ## is how a restarted runner re-derives the answer without persisting any
  ## extra state (the same rule as the compaction ledger and the tool-pair
  ## repair): read history, never a side channel.
  for i in countdown(messages.high, 0):
    let marker = messages[i]{"goal"}
    if marker != nil and marker.kind == JObject:
      return (seen: true, digest: marker{"digest"}.getStr(""),
              revision: marker{"revision"}.getInt(0))
  (seen: false, digest: "", revision: 0)

proc goalBlockDecision*(messages: openArray[JsonNode]; historyReduced: bool;
                        currentDigest: string): tuple[owed: bool,
                                                      baseline: bool] =
  ## Is a goal block owed for this projection, and in which shape?
  ##
  ## PURE, and separated from the I/O (asking the `goal` component for the
  ## current record, and the compiler's checkpoint/omission node table) so the
  ## interesting part — "is this a new objective or a re-statement after a
  ## loss?" — can be exercised as a sequence without a harness.
  ##
  ## - the newest block the conversation already holds matches the current
  ##   record → nothing is owed. No token tax on every turn.
  ## - it matches a DIFFERENT revision → the objective moved, append the change.
  ## - no block survives AND history was reduced (a checkpoint or omission
  ##   notice is in the projection) → restate the record VERBATIM. This is the
  ##   property the feature exists for: a summary cannot drift an objective that
  ##   is restored from its own record.
  ## - no block and nothing reduced → first appearance.
  ##
  ## The sequence that matters, and the reason this is a pure function:
  ## trim → compact → trim in one turn must still yield exactly ONE baseline
  ## block, and a later change of objective yields exactly one changed block.
  ## A projection that lost the block twice must not be re-appended twice.
  let seen = latestGoalMarker(messages)
  if seen.seen and seen.digest == currentDigest:
    return (owed: false, baseline: false)
  result.owed = true
  # The record is absent from a projection that HAS been reduced: restate it.
  # A `changed` block would also be correct, but "restated because history was
  # summarized or trimmed" tells the model exactly why it is seeing the
  # objective again — the difference between a reminder and a correction.
  result.baseline = (not seen.seen) and historyReduced
