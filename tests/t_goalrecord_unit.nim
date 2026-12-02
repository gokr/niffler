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

  report("GOAL RECORD UNIT")

main()
