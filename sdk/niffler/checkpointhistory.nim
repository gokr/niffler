## Bounded per-session archive. The generation inside each slot is authoritative;
## the extra slot lets a failed projection CAS leave the visible window intact.
const checkpointDepth* = 8
const checkpointKind* = "checkpoint_history"

func checkpointSlot*(session: string, generation: int): string =
  session & ":" & $(generation mod (checkpointDepth + 1))
