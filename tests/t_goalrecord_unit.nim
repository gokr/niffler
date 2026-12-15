## The objective record — pure contract, no bus (issue #52).
##
## `sdk/niffler/goalrecord.nim` decides everything that can be decided without
## a harness: what a valid record is, who may write it, and what the appended
## context block says. Tested directly (like t_sandboxpolicy does for the policy
## codec) because the failure that matters is a DECISION — "a model may not
## overwrite a human" and "an unreadable record is not an absent one" are the
## rules the whole feature rests on, and they are cheaper to pin here than to
## infer from a conversation round trip.
##
## The end-to-end half (record survives compaction, appended as history, no
## cache rebuild) is tests/t_goal.nim.

import std/[json, strutils]
import helpers
import niffler/goalrecord

proc main() =
  # --- 1. a fresh record ---------------------------------------------------
  var g = newGoalRecord("ship the release", @["no new deps"],
                        @["tests pass", "changelog written"], guModel,
                        1000.0, GoalRecord(), false)
  check("a first record starts at revision 1", g.revision == 1)
  check("a declared objective governs", g.governs())
  check("the objective is stored verbatim", g.objective == "ship the release")
  check("the writer is recorded", g.updatedBy == guModel)
  let encoded = encodeGoalRecord(g)
  check("the record round-trips byte-stably",
        $encodeGoalRecord(decodeGoalRecord(encoded)) == $encoded, $encoded)

  # --- 2. strict decoding ---------------------------------------------------
  # A record that cannot be read MUST NOT become "no objective": a summarizer
  # told "no goal" summarizes freely, while one told "unreadable" must keep the
  # objective out of its mouth. So every malformed shape raises.
  for field in ["version", "objective", "status", "revision", "updatedAt",
                "updatedBy"]:
    var broken = encoded.copy()
    broken.delete(field)
    var refused = false
    try: discard decodeGoalRecord(broken)
    except ValueError: refused = true
    check("a record missing " & field & " is refused", refused)
  for bad in [%*{"version": 99}, %*{"status": "in-progress"},
              %*{"updatedBy": "robot"}, %*{"revision": 0},
              %*{"revision": -3}, %*{"status": ["active"]},
              %*{"unexpectedField": true},
              %*{"objective": repeat('x', goalObjectiveMax + 1)}]:
    var broken = encoded.copy()
    for k, v in bad: broken[k] = v
    var refused = false
    try: discard decodeGoalRecord(broken)
    except ValueError: refused = true
    check("a malformed record is refused: " & $bad, refused)
  # An ACTIVE goal must say what it is; a cleared one legitimately may not.
  var noObjective = encoded.copy()
  noObjective["objective"] = %""
  var refused = false
  try: discard decodeGoalRecord(noObjective)
  except ValueError: refused = true
  check("an active goal with no objective is refused", refused)
  noObjective["status"] = %"abandoned"
  check("a cleared goal may carry no objective",
        decodeGoalRecord(noObjective).status == gsAbandoned)

  # --- 3. governs ------------------------------------------------------------
  check("paused still governs (the objective stands)",
        patchedGoalRecord(g, status = "paused", by = guModel,
                          at = 2000.0).governs())
  check("done releases the conversation",
        not patchedGoalRecord(g, status = "done", by = guModel,
                              at = 2000.0).governs())
  check("abandoned releases it too",
        not patchedGoalRecord(g, status = "abandoned", by = guModel,
                              at = 2000.0).governs())

  # --- 4. who may write -----------------------------------------------------
  # The rule the feature turns on: a user correction is never silently
  # overwritten by the next model turn.
  let human = patchedGoalRecord(g, objective = "actually ship 0.7",
                                by = guUser, at = 3000.0)
  check("the human correction advances the revision and is attributed",
        human.revision == 2 and human.updatedBy == guUser)
  check("a model may not overwrite a human-owned record",
        writeVerdict(human, true, guModel, -1) == gwRefuseHumanOwned)
  check("a human may still write it",
        writeVerdict(human, true, guUser, -1) == gwOk)
  check("a model may write a model-owned record",
        writeVerdict(g, true, guModel, -1) == gwOk)
  check("a stale compare-and-set base is refused",
        writeVerdict(human, true, guUser, 1) == gwRefuseStale)
  check("the current base is accepted",
        writeVerdict(human, true, guUser, 2) == gwOk)
  # Compare-and-set is not a human privilege: a MODEL writing against a base
  # that moved must be refused too. Written for humans only it silently allowed
  # the lost update this check exists to prevent.
  check("a model's stale base is refused as well",
        writeVerdict(human, true, guModel, 1) == gwRefuseStale)
  check("no record at all permits a first write",
        writeVerdict(GoalRecord(), false, guModel, -1) == gwOk)

  # --- 5. amendments do not erase -------------------------------------------
  # Omitted fields are UNCHANGED, so a model adding a constraint cannot
  # accidentally drop an acceptance criterion the human wrote.
  let amended = patchedGoalRecord(human, constraints = @["no new deps",
                                                        "keep the API stable"],
                                  by = guModel, at = 4000.0)
  check("an amendment keeps the objective", amended.objective == "actually ship 0.7")
  check("an amendment keeps the acceptance criteria",
        amended.acceptance == human.acceptance)
  check("an amendment replaces the list it was given",
        amended.constraints.len == 2)
  check("an amendment advances the revision", amended.revision == 3)
  check("an amendment may change only the status",
        patchedGoalRecord(human, status = "done", by = guUser,
                          at = 5000.0).constraints == human.constraints)

  # --- 6. rendering ---------------------------------------------------------
  let changed = renderGoalContext(g, baseline = false)
  check("a changed block names its revision",
        changed.contains("revision=\"1\""), changed)
  check("a changed block carries the objective verbatim",
        changed.contains("ship the release"), changed)
  check("a changed block lists constraints and acceptance",
        changed.contains("no new deps") and changed.contains("tests pass"), changed)
  let restated = renderGoalContext(g, baseline = true)
  check("a baseline block says the objective is authoritative",
        restated.contains("authoritative objective") and
        restated.contains("restated verbatim"), restated)
  check("the two shapes are genuinely different", changed != restated)
  check("both are closed tags",
        changed.endsWith("</conversation_objective_changed>") and
        restated.endsWith("</conversation_objective_restated>"),
        changed & " | " & restated)
  # A record that no longer governs renders as an explicit CLEARED notice:
  # silence would leave the previous block standing in the model's mind.
  let cleared = renderGoalContext(
    patchedGoalRecord(g, status = "abandoned", by = guUser, at = 6000.0),
    baseline = false)
  check("a cleared record is announced, not omitted",
        cleared.contains("CLEARED") and
        cleared.contains("no longer applies"), cleared)
  check("a cleared block does not restate the old objective",
        not cleared.contains("ship the release"), cleared)
  check("a paused record says so",
        renderGoalContext(patchedGoalRecord(g, status = "paused",
                                            by = guUser, at = 7000.0),
                          baseline = false).contains("PAUSED"))

  # --- 7. the digest is semantic -------------------------------------------
  # `updatedAt` is excluded on purpose: a clock-only touch must not look like a
  # semantic change to a caller comparing digests (the runner uses exactly this
  # to decide whether a block is owed).
  var touched = g
  touched.updatedAt = 9999.0
  check("a clock-only change keeps the digest", touched.digest() == g.digest())
  var reworded = g
  reworded.objective = "ship the other release"
  check("a semantic change moves the digest",
        reworded.digest() != g.digest())
  var reordered = g
  reordered.constraints = @["no new deps"]
  check("an unchanged list keeps the digest",
        reordered.digest() == g.digest())

  # --- 8. bounds ------------------------------------------------------------
  check("the objective bound is enforced at construction time",
        (newGoalRecord(repeat('y', goalObjectiveMax + 1), @[], @[],
                       guModel, 1.0, GoalRecord(), false).objective.len >
         goalObjectiveMax))
  var tooMany = newJArray()
  for i in 0 .. goalMaxItems: tooMany.add(%("criterion " & $i))
  var manyBroken = encoded.copy()
  manyBroken["acceptance"] = tooMany
  refused = false
  try: discard decodeGoalRecord(manyBroken)
  except ValueError: refused = true
  check("too many acceptance criteria are refused", refused)
  var longItem = encoded.copy()
  longItem["constraints"] = %*[repeat('z', goalItemMax + 1)]
  refused = false
  try: discard decodeGoalRecord(longItem)
  except ValueError: refused = true
  check("an over-long list item is refused", refused)


  # --- 9. the "is a block owed" sequence across trims and compactions -----
  # The case the end-to-end suite cannot reach deterministically: a trim firing
  # BETWEEN two compactions in one turn. The rule that must hold is "exactly one
  # block per objective", no matter how many times the projection loses it.
  proc marker(rev: int; digest, kind: string): JsonNode =
    %*{"role": "user", "content": "block rev " & $rev,
       "goal": {"revision": rev, "digest": digest, "baseline": kind == "base"}}

  # Nothing seen yet, nothing lost: first appearance, not a restatement.
  var d = goalBlockDecision([], false, "A")
  check("an untouched projection gets a changed block",
        d.owed and not d.baseline, $d)
  # The block is now in the projection and nothing was lost.
  var msgs = @[marker(1, "A", "changed")]
  d = goalBlockDecision(msgs, false, "A")
  check("a block already delivered is not repeated",
        not d.owed and not d.baseline, $d)
  # A TRIM that leaves the block in place: still nothing owed.
  d = goalBlockDecision(msgs, true, "A")
  check("a trim that keeps the block does not restate it",
        not d.owed and not d.baseline, $d)
  # A COMPACTION that replaces the block with a checkpoint: restate verbatim.
  let afterCompact: seq[JsonNode] = @[]
  d = goalBlockDecision(afterCompact, true, "A")
  check("losing the block to a checkpoint owes a BASELINE restatement",
        d.owed and d.baseline, $d)
  # Deliver the baseline, then a SECOND trim in the same turn.
  var msgs2 = @[marker(1, "A", "base")]
  d = goalBlockDecision(msgs2, true, "A")
  check("a second trim after the restatement does not repeat it",
        not d.owed and not d.baseline, $d)
  # The objective changes after the loss: one CHANGED block, not a baseline.
  d = goalBlockDecision(msgs2, true, "B")
  check("a changed objective after a trim is appended as changed",
        d.owed and not d.baseline, $d)
  # A compaction that DROPS both blocks (the harness models the loss by passing
  # the reduced projection) owes one baseline, not two.
  var reducedAfterTwo: seq[JsonNode] = @[]
  d = goalBlockDecision(reducedAfterTwo, true, "B")
  check("a compaction dropping both blocks owes one baseline",
        d.owed and d.baseline, $d)
  # The newest marker decides, not the oldest: no resurrection of A.
  let both = @[marker(1, "A", "base"), marker(2, "B", "changed")]
  check("the newest marker is what a resumed runner sees",
        latestGoalMarker(both).digest == "B" and
        latestGoalMarker(both).revision == 2, $latestGoalMarker(both))
  check("an empty projection has no marker",
        not latestGoalMarker(@[]).seen)
  # Full sequence in one turn, counted step by step. The rule being pinned is
  # "a trim never costs a block; every compaction that drops the block costs
  # exactly one baseline" — the case the e2e suite cannot reach deterministically.
  var projection: seq[JsonNode] = @[]
  var appends = 0
  var baselineCount = 0

  # 1. first appearance, no history reduced
  var d1 = goalBlockDecision(projection, false, "A")
  if d1.owed:
    projection.add marker(1, "A", "changed")
    inc appends

  # 2. trim: canonical history survives, so the block is still there
  let d2 = goalBlockDecision(projection, true, "A")
  check("a trim that keeps the block appends nothing", not d2.owed, $d2)

  # 3. compaction: the lossy span (block included) is replaced by a checkpoint
  projection.setLen(0)
  var d3 = goalBlockDecision(projection, true, "A")
  check("the first compaction after a trim owes one baseline",
        d3.owed and d3.baseline, $d3)
  if d3.owed:
    projection.add marker(1, "A", "base")
    inc appends
    inc baselineCount

  # 4. a second trim in the SAME turn
  let d4 = goalBlockDecision(projection, true, "A")
  check("the trim after that compaction adds nothing", not d4.owed, $d4)

  # 5. a second compaction in the same turn drops the block again
  projection.setLen(0)
  var d5 = goalBlockDecision(projection, true, "A")
  check("the second compaction owes exactly one more baseline",
        d5.owed and d5.baseline, $d5)
  if d5.owed:
    projection.add marker(1, "A", "base")
    inc appends
    inc baselineCount

  check("a trim never adds a block", appends == 1 + baselineCount,
        "appends=" & $appends & " baselines=" & $baselineCount)
  check("two compactions produced two baselines and no duplicate block",
        baselineCount == 2 and projection.len == 1, "projection=" & $projection)

  report("GOAL RECORD UNIT")

main()
