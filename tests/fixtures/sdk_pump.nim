## sdk_pump fixture — the Nim pump's two concurrency seams, as a component.
##
## - `slowpump {ms}`: a blocking handler that calls tick() while it waits —
##   the shape bash/agent/fetch/processes use. A queued call must be served
##   while it runs.
## - `slowexclusive {ms}`: the same wait inside withExclusive — the shape
##   `locks` uses for check-then-act state. A queued call must NOT be served
##   until it returns, because a nested handler would read a half-updated
##   table.
## - `echo {}`: the queued call the test measures.
##
## `ms` is a poll loop (not one sleep) so the tick() cadence is real.

import std/[json, os, times]
import niffler/sdk

let comp = newComponent("sdkpump", "0.1.0")

proc waitMs(c: Component, ms: int) =
  let deadline = epochTime() + ms.float / 1000.0
  while epochTime() < deadline:
    tick(c)
    sleep(20)

comp.tool(%*{"timeoutMs": 30000}):
  proc slowpump(ms: int = 1500): JsonNode =
    ## Block for ms while pumping queued calls (the bash/agent shape).
    waitMs(comp, ms)
    %*{"ok": true, "done": "pump", "ms": ms}

comp.tool(%*{"timeoutMs": 30000}):
  proc slowexclusive(ms: int = 1500): JsonNode =
    ## Block for ms inside withExclusive (the locks check-then-act shape).
    comp.withExclusive:
      waitMs(comp, ms)
    %*{"ok": true, "done": "exclusive", "ms": ms}

comp.tool:
  proc echo_marker(tag: string = ""): JsonNode =
    ## Answer immediately.
    %*{"ok": true, "tag": tag}

# An event handler (comp.on, skEvent) that re-announces what it saw. Used to
# be main-loop only, so a subscription event waited out any long handler;
# tick() must serve it while a handler blocks, but NOT inside a withExclusive
# section. The acknowledgement rides another event, so the test needs no
# store component to observe it.
proc onPing(c: Component, subject: string, payload: JsonNode) =
  let tag = if payload != nil: payload{"tag"}.getStr("") else: ""
  c.emit("ev.sdkpump.seen", %*{"tag": tag})

discard comp.on("ev.sdkpump.ping", onPing)

comp.run()
