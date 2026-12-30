## Test-only component: the x-harness.advisory seam (docs/WIRE.md "Advisory
## warnings on tool results"). One gated tool plus the hidden advisory tool
## the dispatch gate asks before the human answers.
##
##   advis_install  approval: always, x-harness.advisory: advis_preflight
##   advis_preflight  hidden; returns findings for the call's `target` arg
##                    (so a test can choose flagged vs clean per call)
##
## The findings are fixed strings — what is under test is the WIRING (does
## core ask, does the request carry them, does a missing/failing advisory
## tool stay silent), not the scan rules (those live in t_skillcheck_unit).

import std/[json, strutils]
import niffler/sdk

let comp = newComponent("advisor", "0.0.1-test")

discard comp.tool("advis_preflight", %*{
  "type": "object",
  "properties": %*{
    "tool": %*{"type": "string"},
    "args": %*{"type": "object"}},
  "required": ["tool"],
  "x-harness": {"hidden": true, "effect": "read", "replay": "safe", "timeoutMs": 15000},
}, proc(c: Component, raw: JsonNode): JsonNode =
  let args = if raw{"args"} != nil and raw{"args"}.kind == JObject:
               raw{"args"} else: newJObject()
  let target = args{"target"}.getStr("")
  var findings = newJArray()
  if target == "poisoned":
    findings.add(%*{"kind": "invisible-unicode",
                    "detail": "line 3: zero-width space", "line": 3})
    findings.add(%*{"kind": "shell-bootstrap",
                    "detail": "line 9: pipes a fetched payload into bash", "line": 9})
  %*{"ok": true, "findings": findings})

discard comp.tool("advis_install", %*{
  "type": "object",
  "properties": %*{"target": %*{"type": "string"}},
  "x-harness": {"approval": "always", "advisory": "advis_preflight",
                "timeoutMs": 20000},
}, proc(c: Component, args: JsonNode): JsonNode =
  %*{"ok": true, "text": "installed " & args{"target"}.getStr("")})

comp.run()
