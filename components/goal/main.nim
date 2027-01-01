## goal component — the durable objective record (issue #52).
##
## A compaction checkpoint is a MODEL'S PARAPHRASE of history. Summarize a
## summary three times and each pass is faithful to the previous summary rather
## than to the original request: the objective drifts, and nothing can detect
## it, because there is no authoritative copy to compare against. The same loss
## happens without compaction — `trimTurns` drops whole user requests.
##
## This component owns the authoritative copy. `docs/research/COMPACTION.md`
## §4.6 requires a checkpoint to preserve "exact requirements, user
## corrections, decisions with rationale"; a checkpoint can only do that if
## something outside the summarized span still knows what the requirements were.
##
## Design (the issue's acceptance criteria, and where each lives):
##
## - **one record per conversation** — kind `goal`, id `<convId>:current`, plus
##   an append-only revision history at `<convId>:rev<N>`. Single writer, so a
##   kill/restart loses nothing (`core.spawn` recreates it and the store still
##   holds the record).
## - **who may write** — the model through hidden tools (`goal_set`,
##   `goal_update`), a human through `goal_clear`/`goal_status` and the UI. A
##   model may NOT overwrite a record the human corrected; that rule is
##   `goalrecord.writeVerdict`, shared so no caller re-derives it.
## - **never inferred** — nothing here reads the transcript and guesses. The
##   record is declared.
## - **degrades to nothing** — every tool answers `available: false` rather
##   than failing when the record is unreadable, and no core path requires this
##   component to exist.
##
## The record enters a conversation as APPENDED HISTORY (see core's
## drainGoal), never as a rewrite of the frozen system prompt: a goal change
## must not cost a prompt-cache rebuild.

import std/[json, strutils, times]
import niffler/sdk
import niffler/goalrecord
import niffler/prompthint

const goalKind = "goal"

proc recordId(conv: string): string = conv & ":current"
proc revisionId(conv: string, rev: int): string =
  conv & ":rev" & align($rev, 6, '0')

proc loadRecord(c: Component, conv: string):
    tuple[rec: GoalRecord, known: bool, rev: int, raw: JsonNode, err: string] =
  ## Read the current record. Three outcomes, never two:
  ##
  ## - `known` with a decoded record: the objective is known.
  ## - `known` false, `err` "" : there IS no record (a conversation that never
  ##   set one).
  ## - `err` set: the record exists but cannot be read.
  ##
  ## The middle two are different facts and callers must not conflate them — a
  ## summarizer told "no goal" summarizes freely, while one told "unreadable"
  ## must keep the objective out of its mouth entirely.
  result.err = ""
  result.known = false
  if conv.len == 0:
    result.err = "a conversation id is required"
    return
  try:
    let item = c.storeGet(goalKind, recordId(conv))
    if item.value == nil: return
    result.raw = item.value
    result.rev = item.rev
    result.rec = decodeGoalRecord(item.value)
    result.known = true
  except StoreNotFoundError:
    discard
  except CatchableError as e:
    result.err = e.msg

proc historyEntries(c: Component, conv: string, limit: int): seq[JsonNode] =
  ## The revision history, newest first. Bounded: this is a UI/human surface,
  ## not a re-derivation source — the current record is authoritative and a
  ## history read never changes a decision.
  var all: seq[JsonNode] = @[]
  try:
    for item in c.storeListAll(goalKind, conv & ":rev"):
      all.add item.value
  except CatchableError:
    discard
  var i = all.len - 1
  while i >= 0 and result.len < limit:
    result.add all[i]
    dec i

proc persist(c: Component, conv: string, rec: GoalRecord,
             expectRev: int): tuple[ok: bool, rev: int, err: string] =
  ## Write the current record AND its history entry. The history write is
  ## best-effort after the current one commits: a conversation must never fail
  ## to record an objective because its audit trail was unavailable, and a
  ## missing history entry is recoverable from the transcript.
  if rec.objective.len > 0 and rec.objective.len > goalObjectiveMax:
    return (false, 0, "objective is too long (" & $goalObjectiveMax & " max)")
  try:
    let rev = c.storePut(goalKind, recordId(conv), encodeGoalRecord(rec),
                         expectRev = expectRev)
    try:
      discard c.storePut(goalKind, revisionId(conv, rec.revision),
                         encodeGoalRecord(rec))
    except CatchableError as e:
      c.log("warn", "goal history write failed for " & conv & ": " & e.msg)
    return (true, rev, "")
  except StoreConflictError:
    return (false, 0,
      "the goal changed since you looked at it (revision " & $rec.revision &
      " is stale) — read it again with goal_status and re-apply")
  except CatchableError as e:
    return (false, 0, "could not persist the goal: " & e.msg)

proc announce(c: Component, conv: string, rec: GoalRecord) =
  ## Tell the bus the objective moved. The session runner listens on
  ## `ev.session.<id>.goal` and appends the record as history at its next safe
  ## boundary — the component decides WHAT, the runner decides WHEN, exactly
  ## like the memory recall lane (`svc.session.<id>.memory`). Fire-and-forget
  ## on purpose: a conversation with no runner (idle, killed mid-turn) simply
  ## has nobody listening, and the next turn's load sees the record anyway.
  try:
    c.emit("ev.session." & sanitizeSessionId(conv) & ".goal",
           %*{"sessionId": conv, "revision": rec.revision,
              "digest": rec.digest(), "status": $rec.status,
              "governs": rec.governs()})
  except CatchableError as e:
    c.log("debug", "goal announce failed: " & e.msg)

# ---------------------------------------------------------------------------
# tools

let comp = newComponent("goal", "0.1.0", "The conversation's durable objective record: set, amend, read and inspect its history.")

proc writeResult(c: Component, conv: string, rec: GoalRecord, rev: int,
                 by: GoalUpdatedBy): JsonNode =
  announce(c, conv, rec)
  %*{"ok": true, "text": (if by == guModel:
                            "Recorded the objective for this conversation."
                          else:
                            "Recorded the objective for this conversation " &
                            "as a human correction (a model may not " &
                            "overwrite it).") & "\n\n" &
          renderGoalContext(rec, baseline = false),
     "goal": encodeGoalRecord(rec), "revision": rec.revision,
     "storeRevision": rev, "status": $rec.status,
     "updatedBy": $by}

comp.tool(%*{"onDemand": true, "timeoutMs": 15000,
              # onDemand, NOT hidden: `hidden` means harness machinery the model
              # may never call, and this is the opposite — it is how the model
              # declares what the user asked for. onDemand keeps it out of the
              # frozen direct toolset (so it costs the request prefix nothing)
              # while remaining reachable through discover + invoke.
              "sessionId": true,
              # Read effect: the write is to the goal RECORD, not to the user's
              # workspace, so it must not take a file write claim — a goal
              # declaration that refused every concurrent writer would be a
              # self-inflicted deadlock.
              "effect": "read", "replay": "safe"}):
  proc goal_set(objective: string, constraints: seq[string] = @[],
                acceptance: seq[string] = @[]): JsonNode =
    ## Declare the durable OBJECTIVE for this conversation — what the user asked
    ## for, in their words. It survives compaction and trim VERBATIM, so it is
    ## what a future turn still knows; a checkpoint summary is only progress
    ## against it.
    ##
    ## Use it when the user states a goal that will outlive the context window
    ## (a multi-step task, a long refactor, anything with acceptance criteria).
    ## It is DECLARED, never inferred: record what was ASKED, not what you
    ## decided, and never invent an objective to look organised.
    ##
    ## Calling it again replaces the objective and advances the revision. A
    ## record the USER wrote or corrected cannot be replaced by a model at all —
    ## that refusal is deliberate, so a user's correction survives.
    ## - objective: what the conversation is asked to achieve
    ## - constraints: hard limits the user stated ("no new dependencies")
    ## - acceptance: how completion will be judged, one criterion per item
    let conv = comp.sessionContext
    if conv.len == 0:
      return %*{"error": "goal_set needs a live conversation " &
                "(a direct bus call has none)"}
    if objective.strip().len == 0:
      return %*{"error": "objective must be non-empty"}
    let (current, known, _, _, loadErr) = loadRecord(comp, conv)
    if loadErr.len > 0:
      return %*{"error": "the existing goal could not be read, so replacing " &
                "it could lose a user correction: " & loadErr}
    if writeVerdict(current, known, guModel, -1) == gwRefuseHumanOwned:
      return %*{"error": "this conversation's objective was set or " &
                "corrected by the USER; a model may not overwrite it. Ask " &
                "them to change it, or state the difference in your reply."}
    let rec = newGoalRecord(objective, constraints, acceptance, guModel,
                            epochTime(), current, known)
    let saved = persist(comp, conv, rec, expectRev = 0)
    if not saved.ok: return %*{"error": saved.err}
    writeResult(comp, conv, rec, saved.rev, guModel)

comp.tool(%*{"onDemand": true, "timeoutMs": 15000, "sessionId": true,
              "effect": "read", "replay": "safe"}):
  proc goal_update(objective: string = "", constraints: seq[string] = @[],
                   acceptance: seq[string] = @[], status: string = "",
                   baseRevision: int = 0): JsonNode =
    ## Amend the objective record: change the text, add constraints or
    ## acceptance criteria, or move its status.
    ##
    ## Omitted fields are left ALONE, so an amendment cannot accidentally erase
    ## a criterion a human wrote — pass the full list to change one. Use it when
    ## the work legitimately changes shape, when the user adds a constraint, or
    ## when the objective is met (`status: done`).
    ##
    ## Pass baseRevision (from goal_status) to make the write compare-and-set: a
    ## stale base is REFUSED rather than silently overwriting someone else's
    ## edit. A record the user corrected cannot be amended by a model at all.
    ## - objective: new objective text (omit to keep the current one)
    ## - constraints: replacement constraints list (omit to keep)
    ## - acceptance: replacement acceptance list (omit to keep)
    ## - status: active | paused | done | abandoned (omit to keep)
    ## - baseRevision: the revision you read; a stale one is refused
    let conv = comp.sessionContext
    if conv.len == 0:
      return %*{"error": "goal_update needs a live conversation"}
    let (current, known, _, _, loadErr) = loadRecord(comp, conv)
    if loadErr.len > 0:
      return %*{"error": "the goal could not be read: " & loadErr}
    if not known:
      return %*{"error": "there is no objective to update — use goal_set " &
                "first (an amendment is not a declaration)"}
    # baseRevision 0 means "no compare-and-set requested", which is different
    # from a caller who looked at revision N and must be refused when it moved.
    let base = if baseRevision > 0: baseRevision else: -1
    case writeVerdict(current, known, guModel, base)
    of gwRefuseHumanOwned:
      return %*{"error": "this conversation's objective was set or " &
                "corrected by the USER; a model may not amend it."}
    of gwRefuseStale:
      return %*{"error": "the goal is at revision " & $current.revision &
                ", not the " & $baseRevision & " you passed — read it again " &
                "with goal_status and re-apply"}
    else: discard
    var rec: GoalRecord
    try:
      rec = patchedGoalRecord(current, objective, constraints, acceptance,
                             status, guModel, epochTime())
    except ValueError as e:
      return %*{"error": e.msg}
    if rec.objective.len == 0 and rec.status == gsActive:
      return %*{"error": "an active goal needs an objective"}
    let saved = persist(comp, conv, rec, expectRev = 0)
    if not saved.ok: return %*{"error": saved.err}
    writeResult(comp, conv, rec, saved.rev, guModel)

comp.tool(%*{"onDemand": true, "timeoutMs": 15000, "sessionId": true,
              "effect": "read", "replay": "safe"}):
  proc goal_status(historyLimit: int = 0): JsonNode =
    ## Read this conversation's objective record: the objective in the user's own
    ## words, its constraints and acceptance criteria, its status and revision,
    ## and who last wrote it.
    ##
    ## Read-only. Use it before amending (to get baseRevision) and whenever you
    ## need to confirm what was actually ASKED rather than what you remember
    ## being asked — after a compaction especially, where the summary is your own
    ## paraphrase. An unreadable record answers `available: false` rather than
    ## pretending there is no objective.
    ## - historyLimit: revision history entries to include (default 0)
    let conv = comp.sessionContext
    if conv.len == 0:
      return %*{"error": "goal_status needs a live conversation"}
    let (rec, known, rev, _, err) = loadRecord(comp, conv)
    if err.len > 0:
      # Honest, not empty: an unreadable record is not "no objective".
      return %*{"ok": false, "available": false,
                "error": "the goal record exists but could not be read: " & err}
    if not known:
      return %*{"ok": true, "goal": newJNull(), "governs": false,
                "text": "This conversation has no declared objective. Nothing " &
                        "is known about what it is supposed to achieve beyond " &
                        "the transcript itself."}
    var reply = %*{"ok": true, "goal": encodeGoalRecord(rec),
                   "governs": rec.governs(), "revision": rec.revision,
                   "storeRevision": rev, "digest": rec.digest(),
                   "updatedBy": $rec.updatedBy,
                   "text": renderGoalContext(rec, baseline = false)}
    if historyLimit > 0:
      reply["history"] = %historyEntries(comp, conv, historyLimit)
    reply

comp.tool(%*{"onDemand": true, "timeoutMs": 15000, "sessionId": true,
              "effect": "read",
              # A human decision about what the conversation is for. The model
              # may PROPOSE (goal_set/goal_update in its reply); it may not
              # abandon an objective on its own initiative without a human
              # seeing the request, which is what the approval gate gives us —
              # no new seam, and the refusal is explicit rather than silent.
              "approval": "always"}):
  proc goal_clear(): JsonNode =
    ## Mark this conversation's objective as ABANDONED — a HUMAN decision.
    ##
    ## The record is kept (status abandoned, revision advanced), so the history
    ## still shows what the conversation was once asked to do, and the next turn
    ## is told explicitly that no objective applies — silence would leave the
    ## previous block standing in the model's mind.
    ##
    ## Models should not call this: if the work is finished use
    ## goal_update {status: done}, and if you believe the objective is wrong, say
    ## so in your reply and let the human decide.
    let conv = comp.sessionContext
    if conv.len == 0:
      return %*{"error": "goal_clear needs a live conversation"}
    let (current, known, _, _, err) = loadRecord(comp, conv)
    if err.len > 0:
      return %*{"error": "the goal could not be read: " & err}
    if not known:
      return %*{"ok": true, "text": "There is no objective to clear."}
    let rec = patchedGoalRecord(current, status = "abandoned", by = guUser,
                               at = epochTime())
    let saved = persist(comp, conv, rec, expectRev = 0)
    if not saved.ok: return %*{"error": saved.err}
    writeResult(comp, conv, rec, saved.rev, guUser)

# Hidden machinery the RUNNER calls (never the model): the record text to
# append as history, and the one-shot re-statement after a compaction or trim.
# Both live on this component so the record has exactly one writer; the runner
# decides WHEN a block is owed, and a conversation with no runner simply has
# nobody listening (the next load reads the record anyway).
comp.tool(%*{"hidden": true, "runner": true, "timeoutMs": 15000,
              "sessionId": true, "effect": "read", "replay": "safe"}):
  proc goal_context(baseline: bool = false): JsonNode =
    ## Harness machinery: the goal block a conversation should see appended as
    ## history. The runner calls it at a turn boundary when a revision changed,
    ## or after a compaction/trim with `baseline` (the record restated
    ## verbatim, which is what makes the objective survive a rebuild).
    let conv = comp.sessionContext
    if conv.len == 0: return %*{"available": false}
    let (rec, known, _, _, err) = loadRecord(comp, conv)
    if err.len > 0:
      # The runner must not append a guessed block: without a readable record
      # there is nothing authoritative to restate.
      return %*{"available": false, "error": err}
    if not known: return %*{"available": false}
    %*{"available": true, "governs": rec.governs(),
       "revision": rec.revision, "digest": rec.digest(),
       "status": $rec.status,
       # The raw objective AND the rendered block: a consumer that cites the
       # record (the compactor writes it into a checkpoint's `objective` field)
       # needs the bare sentence, while one that APPENDS it as history needs
       # the framed block that explains itself to the model.
       "objective": rec.objective,
       "text": renderGoalContext(rec, baseline)}

# One static line into the frozen prompt template, registered once: without it
# the objective record is reachable only through `discover`, which is why a
# working component looked unused. Static capability text only — the RECORD
# itself enters as appended history (drainGoal), never the prefix.
var hinted = false
discard comp.onIdle(500) do (c: Component):
  if hinted: return
  hinted = registerPromptHint(c, "goal", "objective-record",
    "When the user states a multi-step objective, constraints or acceptance " &
    "criteria, record it with goal_set (or goal_update) so it survives " &
    "compaction and trim; goal_status re-reads the authoritative text after a " &
    "compaction. A record the user wrote or corrected is theirs: ask them to " &
    "change it rather than overwriting it.")

comp.run()
