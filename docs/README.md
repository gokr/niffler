# Documentation

Start with the [project README](../README.md) for installation and quick start.
Each document below has one job; follow links rather than duplicating reference
material across them.

| Question | Read |
|---|---|
| How do I operate, configure, test or recover it? | [MANUAL.md](MANUAL.md) |
| What is the exact bus/tool contract? | [WIRE.md](WIRE.md) |
| Why is something core rather than a component? | [ARCHITECTURE.md](ARCHITECTURE.md) |
| What capabilities exist? | [FEATURES.md](FEATURES.md) — index, not reference |
| What should we build next? | [PLAN.md](PLAN.md) — current status and acceptance work |
| How do we finish remote task delegation? | [FLEET.md](FLEET.md) — active plan, authority, receipts, notices and artifacts |
| How do I orchestrate tools and subagents? | [FABRIC_GUIDE.md](FABRIC_GUIDE.md) |
| How do I work in a git worktree? | [WORKTREES-TUTORIAL.md](WORKTREES-TUTORIAL.md) — both parts document shipped behaviour |
| How does the context projection work? | [COMPACTION.md](COMPACTION.md) — conceptual model; operating knobs stay in the manual |
| How do I extend the model catalog? | [MODEL_SOURCES.md](MODEL_SOURCES.md) |
| Why was a design chosen? | [research/README.md](research/README.md) |
| What ideas are deliberately unscheduled? | [research/BACKLOG.md](research/BACKLOG.md) |

## Status-sensitive reading

- **Write arbitration:** [design and implementation record](research/WRITE-ARBITRATION.md).
  Coordination is not filesystem authorization or OS fencing.
- **Sandboxing:** [current experimental behavior](research/SANDBOX-BASH-STATUS.md)
  versus [agreed conversation-policy target](research/SANDBOX-CONVERSATION-POLICY.md).
  Persisted conversation policy, uniform dispatch propagation, strict Linux
  `bash` reach and the in-process file tools that enforce it are implemented; a
  readback still says `enforced: false` for the conversation as a whole and
  names the `{filesystem, shell}` seams. Other readers (`git`, `lsp`, `repomap`,
  MCP servers, the builder) keep their existing reach until they declare
  `x-harness.sandbox`. The older sandbox notes retain superseded proposals, not
  current promises.
- **Memory:** [long-term memory chapter](MANUAL.md#long-term-memory), the
  [design record](research/MEMORY.md) and the
  [milestone status](MEMORY-MILESTONE.md). Text recall, semantic retrieval,
  visible activity and the settings domain are implemented and merged; what is
  open is real-use validation, threshold calibration and a released client
  renderer.
- **Fleet:** [manual](MANUAL.md#ssh-and-lima-provisioning),
  [component reference](../components/fleet/README.md) and
  [active delivery plan](FLEET.md).
  Provisioning, goal delegation with durable admission, the paged report, the
  continuation verb and the human inbox are implemented; what remains is live
  acceptance against a real worker (including remote cancellation and the
  blocked/approval interaction).

## Maintenance

Keep runtime defaults and commands in the manual, protocol fields in WIRE, and
active priorities in PLAN. A feature-index entry should link to those authorities,
not copy their parameter tables. Research is retained evidence: add a status
banner and a successor link when a decision is superseded.

Localized READMEs/manuals are AI translations of English. Refresh affected
sections after changing the source; retain English headings for stable anchors.
A partial refresh is not a claim that the entire translation is synchronized.
Client keybindings/help and UI implementation belong to the client repository,
not a second independently maintained table here.
