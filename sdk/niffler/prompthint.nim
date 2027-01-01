## One static line into the frozen system prompt, registered by the component
## that owns the capability.
##
## The frozen-prefix invariant makes the system prompt the one place text
## cannot change per conversation, so a component announces itself ONCE, into
## the prompt TEMPLATE (systemprompt's `prompt_hint`), for conversations
## started after registration. Static capability text only — never volatile
## state: the goal record, memory recall block, repo map and context events
## enter as appended history, which is the legal lane for anything that moves.
##
## The helper exists so a component does not repeat the failure mode `memory`
## already hit: systemprompt is OPTIONAL, and `requestOk` RAISES
## "no responders" when it is absent (every contract test runs a component
## standalone). An uncaught raise there killed the component in a restart loop
## and silently cost the whole feature, so the caller retries from its idle
## seam and a systemprompt that starts later still receives the hint.

import std/json
import ./sdk

proc registerPromptHint*(c: Component, source, key, content: string,
                         slot = "after_instructions",
                         timeoutMs = 1000): bool =
  ## True once systemprompt has acknowledged the hint (so the caller can stop
  ## retrying); false while it is absent or refused. Never raises.
  if c == nil or content.len == 0: return false
  try:
    let r = c.requestOk("systemprompt", "prompt_hint", %*{
      "slot": slot, "source": source, "key": key,
      "mode": "aggregate", "content": content}, timeoutMs)
    result = r{"ok"}.getBool(false)
  except CatchableError:
    result = false
