## Niffler component SDK (Nim)
##
## The core component surface lives here; companion modules keep concerns
## separable and core-importable:
##   sdk/envelope.nim     pure wire codec (imported by core directly)
##   sdk/subjects.nim     pure wire helpers: session subjects, bus discovery,
##                        root paths (imported by core directly)
##   sdk/procutil.nim     shell-out + output capping utilities (components)
## Ports in other languages (sdk/go, sdk/ts) mirror this surface 1:1 —
## the envelope (sdk/envelope.nim + docs/WIRE.md) is the artifact, SDKs follow.
##
## Surface:
##   let comp = newComponent("greet", "0.1.0")
##   comp.tool:
##     proc greet(name: string, count: int = 1): JsonNode =
##       ## Greet someone
##       ## - name: the name to greet
##       %*{"greeting": "Hello, " & name}
##   comp.tool(%*{"onDemand": true}):               # x-harness schema ext
##     proc discover(): JsonNode = newJArray()
##   comp.run()                     # register, serve calls, drain on signal
##   inside a handler: c.emit("ev.x", %*{}), c.request("llm-openai", "chat", ...)
##   result conventions: okResult(extra), errResult(msg, code, extra),
##   c.requestOk(...) raises on {"ok": false} replies; c.onDrain(h) cleanup;
##   shell-outs: runCmd/runArgv, output caps capBytes/capLines/tailBytes;
##   paths: rootDir()/rootVarDir(name).
##
## Implementation notes:
## - No cdecl callbacks, no threads: subscriptions are polled with
##   natsSubscription_NextMsg, so handlers always run on the main thread,
##   serialized, with normal GC. Porting this to another language is
##   mechanical (Go port uses nats.go callbacks + a mutex instead).
## - Teardown = exit; the OS is the disposer. On SIGTERM/SIGINT/ev.sys.drain
##   we announce reg.depart, finish the current message, then quit.

import std/[json, monotimes, os, osproc, strutils, strtabs, tables, times]
import std/macros
when defined(linux):
  import std/posix
import natsnim
import ../envelope
import ../dotenv
import ../subjects
import ../checkout
import procutil
import jsonx

export envelope
export subjects  # session subject builders (wire spec, docs/WIRE.md)
export checkout  # git checkout shape (worktree/submodule), local only
export jsonx     # nil-safe JsonNode helpers (kind/iterate/$ on nil)
export procutil  # runCmd/runArgv/capBytes/capLines/tailBytes
export dotenv    # standalone clients (cli, console) import niffler/sdk only
export json  # components write %*{"..."} and JsonNode without their own import

type
  ToolHandler* = proc(c: Component, args: JsonNode): JsonNode
  EventHandler* = proc(c: Component, subject: string, payload: JsonNode)
  TapHandler* = proc(c: Component, subject: string, data: string)
    ## Raw wire tap: receives the full envelope bytes for every matching
    ## subject (all kinds: call/result/event/error), for bus observation.

  Tool* = object
    name*: string
    schema*: JsonNode
    handler*: ToolHandler

  SubscriptionKind = enum
    skCall, skEvent, skTap

  SubscriptionBinding = object
    sub: ptr natsSubscription
    pattern: string  ## subject this binding serves; a re-attach rebuilds it
    kind: SubscriptionKind
    eventHandler: EventHandler
    tapHandler: TapHandler

  ReattachedHandler* = proc(c: Component)
    ## Callback for a successful re-attach after a bus outage (issue #3):
    ## the connection was re-dialed, subscriptions rebuilt and reg.publish
    ## re-sent. Deferred-announce components re-announce here (their
    ## contract may have drifted while disconnected).

  Component* = ref object
    name*: string
    version*: string
    description*: string  ## one sentence: what this component is for. Travels
                          ## in reg.publish so `discover` and the expert peer
                          ## know what a component offers without reading a
                          ## manual; absent means "no declared description".
    client*: bool  ## interactive frontend (reg.publish carries "client": true)
    tools*: seq[Tool]
    slashCommands*: seq[JsonNode]  ## declared slash command specs (docs/WIRE.md)
    eventHandlers*: seq[tuple[pattern: string, handler: EventHandler]]
    taps*: seq[tuple[pattern: string, handler: TapHandler]]
    drainHandlers: seq[DrainHandler]
    idleHandler: IdleHandler
    idleEveryMs: int
    nc*: NatsConnection
    sessionContext*: string  ## calling conversation when the runner injects
                             ## {__session: {session}} private context
                             ## (x-harness sessionId: true); "" otherwise.
                             ## Set by every tool wrapper before the handler
                             ## runs — block-form tools read it to match
                             ## cancel.<component> without raw-args access.
    bindings: seq[SubscriptionBinding]
    reattachedHandlers: seq[ReattachedHandler]
    shuttingDown*: bool
    handlerDepth*: int  ## how many tool handlers are stacked on this thread;
                        ## 1 = the ordinary pump loop, >1 = a nested handler
                        ## served re-entrantly from inside a blocking one
                        ## (pumpCallsReentrant). The pump is single-threaded,
                        ## so this is the ONLY concurrency bound there is:
                        ## every wait below is capped by it.
    exclusiveDepth: int ## >0 while a handler is inside a critical section
                        ## that must not be re-entered (withExclusive):
                        ## a waiting handler then pumps taps only, never a
                        ## queued call — see withExclusive.

  DrainHandler* = proc(c: Component)
    ## Cleanup callback registered with onDrain; invoked (on the main
    ## thread, like every handler) when the component shuts down.

  IdleHandler* = proc(c: Component)
    ## Periodic callback registered with onIdle; invoked on the main thread
    ## (like every handler) from the pump loop, at most once per registered
    ## interval. For work with no request to ride on: reaping background
    ## children (components/processes), health probes, cache refreshes.
    ## Never runs while a handler executes — the loop is serialized, so a
    ## long tool call delays it rather than interleaving.

var libOpened = false

proc ensureLib() =
  if not libOpened:
    let st = nats_Open(-1)
    if not checkStatus(st):
      raise newException(IOError, "nats_Open: " & getErrorString(st))
    libOpened = true

proc newComponent*(name, version: string, description = ""): Component =
  ensureLib()
  result = Component(name: name, version: version, description: description)

proc tool*(c: Component, name: string, schema: JsonNode,
           handler: ToolHandler, xharness: JsonNode = nil): Component =
  ## Low-level registration (the `comp.tool:` macro wraps this). xharness
  ## is the optional x-harness schema extension (docs/WIRE.md).
  var s = schema
  if xharness != nil:
    s = schema.copy()
    s["x-harness"] = xharness
  c.tools.add(Tool(name: name, schema: s, handler: handler))
  return c

proc registerTool*(c: Component, name: string, schemaJson: string,
                   handler: ToolHandler): Component =
  ## Internal: called by the tool macro. Not for direct use.
  result = c.tool(name, schemaJson.parseJson(), handler)

proc toolSchema*(props: JsonNode, required: seq[string] = @[],
                 description = ""): JsonNode =
  ## Convenience: OpenAI tool-calling schema from a properties object.
  ## Extend with x-harness (approval, timeoutMs, hidden, onDemand) as needed.
  result = %*{"type": "object", "properties": props}
  if required.len > 0: result["required"] = %required
  if description.len > 0: result["description"] = %description

proc on*(c: Component, pattern: string, handler: EventHandler): Component =
  c.eventHandlers.add((pattern: pattern, handler: handler))
  return c

proc slashCommand*(c: Component, name, description: string,
                   params: JsonNode = nil, tool = ""): Component =
  ## Declare a slash command interactive UIs expose to users (docs/WIRE.md).
  ## params is an array of {name, kind?, source?, description?, default?}
  ## (kind: string|bool|int|enum); tool defaults to name and must be a tool
  ## registered by this same component. Chainable like tool/on/tap.
  var cmd = %*{"name": name, "description": description}
  if tool.len > 0: cmd["tool"] = %tool
  if params != nil: cmd["params"] = params
  c.slashCommands.add(cmd)
  return c

proc selfTest*(c: Component, handler: ToolHandler): Component =
  ## Register the standard hidden `selftest` tool (docs/WIRE.md, "Self
  ## tests"): input {deep: bool, default false}, result {ok, summary,
  ## checks: [{name, ok, detail, ms}]}. Quick mode must stay cheap (no
  ## spawns, < ~10s); deep may run real end-to-end probes and take
  ## correspondingly longer — callers pick the timeout. /doctor fans out to
  ## every component that registers one and lists the rest under
  ## `selftestMissing` (coverage information, never a failed check).
  let schema = toolSchema(
    %*{"deep": {"type": "boolean",
                "description": "Thorough mode: live end-to-end probes (may spawn processes)"}},
    description = "Component self test (hidden — used by /doctor): check the component's own wiring and report per-check results")
  c.tool("selftest", schema, handler, %*{"hidden": true})

proc tap*(c: Component, pattern: string, handler: TapHandler): Component =
  ## Raw wire tap (see TapHandler): receives full envelope bytes for every
  ## matching subject. Subscriptions join the same serialized pump loop.
  c.taps.add((pattern: pattern, handler: handler))
  return c

proc emit*(c: Component, subject: string, payload: JsonNode) =
  let env = Envelope(v: 1, id: newId(), kind: ekEvent, payload: payload)
  c.nc.publish(subject, env.encode())

# ---------------------------------------------------------------------------
# Result conventions — the {ok, error} shape of tool results.
#
# Tools that report success/failure inside the result JSON (rather than
# raising, which becomes a bus-level error envelope) use one canonical
# shape so the LLM and component callers never hand-roll it:
#   success → {"ok": true, ...extra}
#   failure → {"ok": false, "error": msg, "code": code?, ...extra}

proc mergeExtra(result: JsonNode, extra: JsonNode) =
  if extra != nil and extra.kind == JObject:
    for key, val in extra:
      result[key] = val

proc okResult*(extra: JsonNode = nil): JsonNode =
  ## Canonical success tool result: {"ok": true} merged with extra fields.
  result = %*{"ok": true}
  mergeExtra(result, extra)

proc errResult*(msg: string, code = "", extra: JsonNode = nil): JsonNode =
  ## Canonical failure tool result: {"ok": false, "error": msg}, plus the
  ## optional machine-readable code (e.g. "not-found", "rev-conflict")
  ## and extra fields.
  result = %*{"ok": false, "error": msg}
  if code.len > 0: result["code"] = %code
  mergeExtra(result, extra)

# ---------------------------------------------------------------------------
# Tool-produced images
#
# A tool result may carry an `images` array beside its `text` (docs/WIRE.md
# "Tool results"): the one channel by which a component returns something the
# model SEES rather than reads — a screenshot, a rendered chart, an image the
# agent was asked to inspect. `text` stays the model's only text channel, so
# use it as the caption (what the image is, and the facts a later request
# cannot recover from the pixels alone).
#
# Core, not the component, owns the bound, so a component cannot widen it:
#   * the image is validated against a byte-sniffed MIME allowlist
#     (png/jpeg/gif/webp/bmp) — `mimeType` is a hint and the BYTES decide, so
#     a wrong (but allowlisted) claim is corrected rather than honored;
#   * at most 4 images per result, 4 MB each, 4.5 MB per result;
#   * a refusal never fails the turn: the reason is appended to the tool's
#     text (`[images from this result were not attached: ...]`), which still
#     answers the call;
#   * core never re-encodes. An oversized capture is reported, not silently
#     resized — shrink it in the component (or return the path and let the
#     model `read` it) rather than shipping something unsendable.
#
# `data` is the RAW base64 of the file, with no `data:...;base64,` prefix: the
# prefix belongs to the provider projection core builds, not to this field.

proc resultImage*(data: string, mimeType: string, name = "",
                  width = 0, height = 0): JsonNode =
  ## One entry for a result's `images` array. `mimeType` must name an
  ## allowlisted image type; `name`, `width` and `height` are advisory
  ## (they caption the image and feed the token estimate).
  result = %*{"type": "image", "data": data, "mimeType": mimeType}
  if name.len > 0: result["name"] = %name
  if width > 0: result["width"] = %width
  if height > 0: result["height"] = %height

proc withImages*(value: JsonNode,
                 images: openArray[JsonNode]): JsonNode =
  ## Attach images to a result object. The result's `text` is what the model
  ## reads, so a result carrying images should still describe them there.
  result = if value != nil and value.kind == JObject: value else: newJObject()
  var arr = newJArray()
  for image in images: arr.add(image)
  result["images"] = arr

proc messageData(msg: ptr natsMsg): string =
  let data = natsMsg_GetData(msg)
  let length = natsMsg_GetDataLength(msg).int
  if data != nil and length > 0:
    result = newString(length)
    copyMem(addr result[0], data, length)

# --- config helpers ---------------------------------------------------------

proc configStr*(name: string, default = ""): string =
  ## Environment config with a default. Component configuration comes from
  ## the process env (docs/MANUAL.md); one helper per SDK keeps parsing
  ## uniform instead of every component hand-rolling getEnv + clamps.
  let v = getEnv(name)
  if v.len == 0: return default
  return v

proc configBool*(name: string, default = false): bool =
  ## Boolean env config: 1/true/yes/on (case-insensitive) read true,
  ## 0/false/no/off read false; anything else (including unset) reads as
  ## the default.
  case getEnv(name).toLowerAscii()
  of "1", "true", "yes", "on": return true
  of "0", "false", "no", "off": return false
  else: return default

proc configInt*(name: string, default, minimum, maximum: int): int =
  ## Integer env config. Unparsable or outside [minimum, maximum] raises
  ## ValueError — a misconfigured component should fail loudly at boot
  ## (the convention every component's local copy followed); unset reads
  ## as the default.
  let raw = getEnv(name, $default)
  try:
    result = raw.parseInt()
  except ValueError:
    raise newException(ValueError,
      name & " must be an integer, got '" & raw & "'")
  if result < minimum or result > maximum:
    raise newException(ValueError, name & " must be in " & $minimum & ".." &
      $maximum & ", got " & $result)

# --- store client -----------------------------------------------------------
#
# Typed access to the store component's document contract (put/get/list/del,
# docs/WIRE.md). One layer instead of per-component "store unreachable"
# boilerplate; error codes become first-class error types so call sites
# read as intent (fail closed vs best effort) rather than JSON poking.

type
  StoreConflictError* = object of CatchableError
    ## put with expectRev lost an optimistic-concurrency race.
  StoreNotFoundError* = object of CatchableError
    ## get target does not exist.
  StoreItem* = object
    id*: string
    rev*: int
    value*: JsonNode

proc storeErr(tool, kind, id: string, r: JsonNode) =
  ## Turn the store tool's {ok:false, code, ...} result into a typed error.
  ## An unreachable store arrives as an IOError from request() itself.
  let what = tool & " " & kind & ":" & id
  case r{"code"}.getStr("")
  of "rev-conflict":
    raise newException(StoreConflictError,
      what & ": revision conflict (current rev " &
      $r{"currentRev"}.getInt(-1) & ")")
  of "not-found":
    raise newException(StoreNotFoundError, what & ": not found")
  else:
    raise newException(IOError, what & ": " &
      r{"error"}.getStr("store call failed"))

proc requestEnvelope*(c: Component, subject: string, env: Envelope,
                      timeoutMs: int = 5000): Envelope

proc pumpCallsReentrant*(c: Component, maxMessages: int): int
proc pumpTaps*(c: Component, maxMessages: int): int
proc pumpEvents*(c: Component, maxMessages: int): int
proc pumpObservers(c: Component, maxMessages: int): int
proc tick*(c: Component)
const maxReentrantDepth* = 8

proc request*(c: Component, componentName, toolName: string, args: JsonNode,
              timeoutMs: int = 5000): JsonNode =
  ## Polls the reply inbox via requestEnvelope (no natsConnection_Request).
  let subject = "svc." & componentName & ".call"
  let env = callEnvelope(toolName, args, c.name)
  let reply = c.requestEnvelope(subject, env, timeoutMs)
  if reply.kind == ekError:
    raise newException(IOError, reply.error{"message"}.getStr("component error"))
  if reply.kind != ekResult:
    raise newException(IOError, "request " & subject & ": expected result envelope")
  return reply.args

proc requestOk*(c: Component, componentName, toolName: string, args: JsonNode,
                timeoutMs: int = 5000): JsonNode =
  ## request() plus the {ok, error} result convention: raises when the
  ## reply carries ok:false (its "error" field becomes the message), so
  ## callers stop writing `if r{"ok"}.getBool()` chains. Replies without
  ## an "ok" field pass through unchanged.
  result = c.request(componentName, toolName, args, timeoutMs)
  if result.hasKey("ok") and not result{"ok"}.getBool(false):
    raise newException(IOError,
      result{"error"}.getStr("tool call failed"))

proc storeCall(c: Component, tool, kind, id: string, args: JsonNode,
               timeoutMs: int): JsonNode =
  ## request() plus the store's ok-check with typed error mapping.
  result = c.request("store", tool, args, timeoutMs)
  if result.hasKey("ok") and not result{"ok"}.getBool(false):
    storeErr(tool, kind, id, result)

proc storePut*(c: Component, kind, id: string, value: JsonNode,
               expectRev = 0, timeoutMs = 5000): int =
  ## Upsert a document (kind/id) into the store, returning its new revision.
  ## expectRev > 0 → StoreConflictError when the current revision differs
  ## (optimistic concurrency); an unreachable store raises IOError.
  let r = storeCall(c, "put", kind, id, %*{"kind": kind, "id": id,
                    "value": value, "expectRev": expectRev}, timeoutMs)
  return r{"rev"}.getInt(-1)

proc storePutMany*(c: Component, kind: string;
                   docs: seq[tuple[id: string, value: JsonNode,
                                   expectRev: int]],
                   timeoutMs = 30_000): int =
  ## Write many documents of one kind in ONE store transaction (all or
  ## nothing), returning how many were written. Each entry has put's
  ## semantics (expectRev 0 upsert, >0 compare-and-set, -1 create-only).
  ##
  ## One call instead of N: a fork copying a 3355-message transcript paid
  ## 3355 round trips (~90 s) and outran the client's 10 s control budget.
  ## Chunk the batch so one request stays far under the 8 MiB bus
  ## payload — a long transcript's messages can each be hundreds of KB.
  var entries = newJArray()
  for doc in docs:
    entries.add(%*{"id": doc.id, "value": doc.value,
                   "expectRev": doc.expectRev})
  let r = storeCall(c, "put_many", kind, "", %*{"kind": kind, "docs": entries},
                    timeoutMs)
  return r{"written"}.getInt(0)

proc storeGet*(c: Component, kind, id: string,
               timeoutMs = 5000): StoreItem =
  ## Fetch a document by kind and id; StoreNotFoundError when absent.
  let r = storeCall(c, "get", kind, id,
                    %*{"kind": kind, "id": id}, timeoutMs)
  result = StoreItem(id: id, rev: r{"rev"}.getInt(0), value: r{"value"})

proc storeList*(c: Component, kind: string, idPrefix = "", limit = 100,
                timeoutMs = 5000): seq[StoreItem] =
  ## List documents of a kind, ordered by id, optionally filtered by an id
  ## prefix. limit is capped by the store itself (1000).
  ##
  ## A single call is a PAGE, not a complete view: for anything that must
  ## see the whole kind (a transcript, a migration, an audit) use
  ## storeListAll, which pages the cursor to exhaustion.
  let r = storeCall(c, "list", kind, idPrefix, %*{"kind": kind,
                    "idPrefix": idPrefix, "limit": limit}, timeoutMs)
  let items = r{"items"}
  if items != nil and items.kind == JArray:
    for item in items:
      result.add(StoreItem(id: item{"id"}.getStr(""),
                           rev: item{"rev"}.getInt(0),
                           value: item{"value"}))

proc storeListAll*(c: Component, kind: string, idPrefix = "",
                   pageLimit = 1000, timeoutMs = 5000): seq[StoreItem] =
  ## List EVERY document of a kind by paging the store's `after` cursor to
  ## exhaustion. Prefer this over storeList whenever completeness matters.
  ##
  ## A single list call is capped at 1000 items, so callers that assumed a
  ## full view silently saw only the first page (this is how a long
  ## transcript resumed truncated and how conversation_delete left messages
  ## behind). The loop stops on no-more-pages, a missing cursor, or a
  ## cursor that failed to advance — it can neither truncate nor spin.
  var after = ""
  var pages = 0
  while true:
    var args = %*{"kind": kind, "idPrefix": idPrefix, "limit": pageLimit}
    if after.len > 0:
      args["after"] = %after
    let r = storeCall(c, "list", kind, idPrefix, args, timeoutMs)
    let items = r{"items"}
    if items != nil and items.kind == JArray:
      for item in items:
        result.add(StoreItem(id: item{"id"}.getStr(""),
                             rev: item{"rev"}.getInt(0),
                             value: item{"value"}))
    let nextAfter = r{"nextAfter"}.getStr("")
    if not r{"hasMore"}.getBool(false) or nextAfter.len == 0 or
        nextAfter == after:
      break
    after = nextAfter
    inc pages
    if pages > 10_000:
      raise newException(IOError,
        "storeListAll page limit exhausted for kind " & kind)

proc storeDel*(c: Component, kind, id: string, timeoutMs = 5000) =
  ## Delete a document; idempotent (missing target is not an error).
  discard storeCall(c, "del", kind, id,
                    %*{"kind": kind, "id": id}, timeoutMs)

proc onDrain*(c: Component, handler: DrainHandler): Component =
  ## Register a cleanup callback (e.g. close a database) invoked when the
  ## component receives ev.sys.drain — its authorized orderly shutdown
  ## event. Chainable like tool/on/tap.
  c.drainHandlers.add(handler)
  return c

proc onIdle*(c: Component, intervalMs: int, handler: IdleHandler): Component =
  ## Run `handler` from the pump loop when the component has no message to
  ## serve, at most once per `intervalMs` (floored at 10ms). Chainable like
  ## tool/onDrain/tap.
  ##
  ## One handler per component: a second registration replaces the first. That
  ## is deliberate (periodic work must not stack), but it is NOT silent any
  ## more: replacing an existing handler warns, because the failure mode is
  ## invisible — a component that registered its reaper first simply stops
  ## reaping, and nothing in the log says why. (This cost a debugging session:
  ## a settings declaration registered from its own onIdle() disabled
  ## processes' child reaper, so background exits went unannounced.)
  ##
  ## Fold extra periodic work into the ONE handler instead of adding another.
  ## Runs on the main thread with the shared connection — never block in it.
  if c.idleHandler != nil:
    stderr.writeLine("sdk: " & c.name & ": onIdle replaces an existing idle " &
      "handler — the earlier one will never run again; fold periodic work " &
      "into a single handler")
  c.idleEveryMs = max(intervalMs, 10)
  c.idleHandler = handler
  return c

when defined(posix):
  import std/posix

var gShutdown = false

proc onSignal(sig: cint) {.noconv.} =
  gShutdown = true

proc installSignals() =
  when defined(posix):
    discard signal(SIGTERM, onSignal)
    discard signal(SIGINT, onSignal)

proc publishEnvelope*(c: Component, subject: string, env: Envelope) =
  ## Publish any pre-built envelope to any subject (fire-and-forget).
  c.nc.publish(subject, env.encode())

proc publishCall*(c: Component, subject: string, env: Envelope) =
  ## Publish a CALL envelope and forget it: the reply goes to a private
  ## drop inbox nobody reads, so a request/reply service that may take
  ## minutes (e.g. a session turn woken for a background settlement) never
  ## blocks the caller's serialized pump. For callers that must stay
  ## responsive — a component serving other tools cannot wait out a turn.
  ## Raises only when the publish itself fails; the outcome is unknowable
  ## by design (best-effort wake semantics).
  let data = env.encode()
  let inbox = "_INBOX.niffler.drop." & newId()
  let st = natsConnection_PublishRequest(c.nc.conn, subject.cstring,
    inbox.cstring, data.cstring, data.len.cint)
  if not checkStatus(st):
    raise newException(IOError,
      "publishCall " & subject & ": " & getErrorString(st))
  # Flush so the kick-off is on the wire before the handler returns; the
  # reply is discarded intentionally.
  discard natsConnection_FlushTimeout(c.nc.conn, 1000)

proc requestEnvelope*(c: Component, subject: string, env: Envelope,
                      timeoutMs: int = 5000): Envelope =
  ## Request/reply with a pre-built envelope on an arbitrary subject;
  ## returns the full reply envelope (result or error). Uses an explicit inbox
  ## poll so timeout behavior is identical to the SDK's serialized pump loop.
  let data = env.encode()
  let inbox = "_INBOX.niffler." & newId()
  var subscription: ptr natsSubscription
  let subscribeStatus = natsConnection_SubscribeSync(addr subscription,
    c.nc.conn, inbox.cstring)
  if not checkStatus(subscribeStatus):
    raise newException(IOError,
      "subscribe request inbox: " & getErrorString(subscribeStatus))
  defer: natsSubscription_Destroy(subscription)

  let publishStatus = natsConnection_PublishRequest(c.nc.conn, subject.cstring,
    inbox.cstring, data.cstring, data.len.cint)
  if not checkStatus(publishStatus):
    raise newException(IOError,
      "request " & subject & ": " & getErrorString(publishStatus))
  let flushStatus = natsConnection_FlushTimeout(c.nc.conn,
    min(timeoutMs, 1000).int64)
  if not checkStatus(flushStatus):
    raise newException(IOError,
      "request " & subject & " flush: " & getErrorString(flushStatus))

  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs.int64)
  var msg: ptr natsMsg
  while true:
    # A handler may issue this request while the component's normal pump is
    # paused: keep the observation surfaces (taps AND events) current AND
    # serve queued calls, or another session's call waits out this request's
    # whole timeout (tick is exactly that pass).
    tick(c)
    # A POSITIVE poll budget, not 0: natsnim's nextMsg(0) "never waits" and
    # does not read the socket, so the reply only landed when some other
    # subscription's poll happened to drive the read — which is why this
    # worked for components with taps and failed silently for a store read
    # issued from inside a handler (t_evidence: adjudicateSettlement's
    # storeListAll timed out and the adjudication block went missing).
    let st = natsSubscription_NextMsg(addr msg, subscription, 20)
    if st == NATS_OK:
      break
    if st != NATS_TIMEOUT:
      raise newException(IOError,
        "request " & subject & ": " & getErrorString(st))
    if getMonoTime() >= deadline:
      raise newException(IOError,
        "request " & subject & " timed out after " & $timeoutMs & "ms")
  discard c.pumpObservers(100)
  defer: natsMsg_Destroy(msg)
  result = decode(messageData(msg))
  if result.id != env.id:
    raise newException(IOError, "request " & subject & ": reply id mismatch")
  if result.kind notin {ekResult, ekError}:
    raise newException(IOError, "request " & subject & ": expected result or error envelope")

const LogLevels = ["debug", "info", "warn", "error"]

proc logLevelIndex(level: string): int =
  result = -1
  for i, candidate in LogLevels:
    if level == candidate:
      return i

proc log*(c: Component, level, msg: string, ctx: JsonNode = nil) =
  ## Standard structured logging: publishes ev.log.<component> with
  ## {component, level, msg, ctx, at}. NIF_LOG_LEVEL (default "info")
  ## suppresses lower levels before publishing.
  let lIdx = logLevelIndex(level)
  if lIdx < 0:
    raise newException(ValueError,
      "invalid log level '" & level & "' (debug|info|warn|error)")
  let threshold = getEnv("NIF_LOG_LEVEL", "info")
  var tIdx = logLevelIndex(threshold)
  if tIdx < 0:
    tIdx = logLevelIndex("info")
  if lIdx < tIdx: return
  var payload = %*{"component": c.name, "level": level,
                   "msg": msg, "at": epochTime()}
  if ctx != nil:
    payload["ctx"] = ctx
  c.emit("ev.log." & c.name, payload)

proc regPayload(c: Component): JsonNode =
  var toolsJson = newJArray()
  for t in c.tools:
    toolsJson.add(%*{"name": t.name, "schema": t.schema})
  result = %*{"name": c.name, "version": c.version,
              "pid": getCurrentProcessId(), "tools": toolsJson}
  if c.description.len > 0:
    result["description"] = %c.description
  # The root this component serves. Core refuses a registration whose root is
  # not its own: such a process subscribed to its component-name queue group
  # on this bus and would answer a slice of THIS harness's calls from another
  # database (see the reg.publish guard in core/catalog.nim).
  result["root"] = %harnessRoot()
  if c.slashCommands.len > 0:
    result["slash"] = %c.slashCommands
  if c.client:
    result["client"] = %true

proc announce(c: Component, subject: string) =
  c.nc.publish(subject, $c.regPayload())

# ---------------------------------------------------------------------------
# Harness discovery + ensure — for interactive clients (UIs, terminal
# frontends) that should "just work": attach to the running harness, or
# start one. A core spawned this way runs UI-owned (NIF_AUTOSTART=1): it
# exits when the last interactive client (interactive() marker) departs.

proc interactive*(c: Component): Component =
  ## Mark this component as an interactive frontend: registrations carry
  ## "client": true and an autostarted core stays alive while at least one
  ## interactive client is registered (and exits when the last one departs).
  c.client = true
  return c

proc dieWithParent*() =
  ## Kernel-enforced cleanup (Linux): ask the kernel to SIGTERM this process
  ## the moment the parent dies — even on SIGKILL — so a crashed test or core
  ## can never leave components behind. The ppid re-check closes the fork
  ## race: if the parent died between fork and this call, we were re-parented
  ## and exit immediately. Other platforms: no-op (Unix orphans children).
  when defined(linux):
    proc prctl(option: cint): cint {.varargs, importc,
                                     header: "<sys/prctl.h>".}
    const prSetPdeathsig = 1.cint   # PR_SET_PDEATHSIG (<sys/prctl.h>)
    const sigTerm = 15.cint
    let ppid = getppid()
    discard prctl(prSetPdeathsig, sigTerm)
    if getppid() != ppid:
      quit(1)                       # parent already died while starting up

proc coreRoot*(url: string, timeoutMs = 500): string =
  ## The harness root of the core answering svc.core.call on this bus ("")
  ## when none answers). Identity probe: the clone is the home of an
  ## instance — clients attach only to a bus whose core serves their own
  ## root, so two clones can never mix.
  ensureLib()
  try:
    var nc = natsnim.connect(url)
    defer: nc.close()
    let data = callEnvelope("catalog", %*{"op": "list"}).encode()
    var msg: ptr natsMsg
    let st = natsConnection_Request(addr msg, nc.conn, "svc.core.call".cstring,
                                    data.cstring, data.len.cint, timeoutMs.int64)
    if st != NATS_OK: return ""
    defer: natsMsg_Destroy(msg)
    let r = decode(messageData(msg))
    if r.kind != ekResult: return ""
    return r.args{"root"}.getStr("")
  except CatchableError:
    return ""

proc coreAnswers*(url: string, timeoutMs = 500): bool =
  ## Is a live core answering svc.core.call on this bus?
  ensureLib()
  try:
    var nc = natsnim.connect(url)
    defer: nc.close()
    let data = callEnvelope("catalog", %*{"op": "list"}).encode()
    var msg: ptr natsMsg
    let st = natsConnection_Request(addr msg, nc.conn, "svc.core.call".cstring,
                                    data.cstring, data.len.cint, timeoutMs.int64)
    if st != NATS_OK: return false
    defer: natsMsg_Destroy(msg)
    return decode(messageData(msg)).kind == ekResult
  except CatchableError:
    return false

var lastSpawnedCore: Process  # daemon child; reaped on the next ensure

proc reapSpawnedCore() =
  if lastSpawnedCore != nil and lastSpawnedCore.peekExitCode() != -1:
    discard lastSpawnedCore.waitForExit(100)
    lastSpawnedCore.close()
  lastSpawnedCore = nil

proc candidateUrls(r: string): seq[string] =
  ## Discovery file first (core's actual bus), then the well-known port.
  let disc = r / "var" / "nats-url"
  if fileExists(disc):
    let u = readFile(disc).strip()
    if u.len > 0:
      result.add(u)
  result.add("nats://127.0.0.1:4222")

proc ensureHarness*(root = ""): string =
  ## Attach to the running harness, or start one for this root. Probe order:
  ## NIF_NATS_URL (explicit always wins — nothing is spawned), core's
  ## discovery file, the well-known port. If no core answers anywhere, spawn
  ## <root>/var/bin/niffler detached with NIF_AUTOSTART=1; that core exits
  ## when the last interactive client departs. Returns the bus URL (also
  ## exported as NIF_NATS_URL so run()/Connect picks it up).
  let explicit = getEnv("NIF_NATS_URL")
  if explicit.len > 0:
    return explicit
  # The clone is the home of the instance: root from the argument, the
  # environment, or this binary's own location (see subjects.harnessRoot).
  let r = if root.len > 0: root else: harnessRoot()
  reapSpawnedCore()
  # Probe for ~10s (NIF_ENSURE_ATTACH=0 skips attach entirely — tests):
  # covers an already-running core, a stale discovery file, and a sibling UI
  # that is spawning core right now.
  if getEnv("NIF_ENSURE_ATTACH", "1") != "0":
    let probeUntil = epochTime() + 10.0
    while true:
      for url in candidateUrls(r):
        # Attach only to a core serving OUR root — a foreign harness on the
        # well-known port must never be adopted.
        if coreRoot(url) == r:
          os.putEnv("NIF_NATS_URL", url)
          return url
      if epochTime() >= probeUntil:
        break
      sleep(200)
  let coreBin = r / "var" / "bin" / "niffler"
  if not fileExists(coreBin):
    raise newException(IOError, "no harness running and core binary missing: " &
      coreBin & " — run `make build`")
  var env = newStringTable(modeCaseSensitive)
  for (k, v) in envPairs():
    env[k] = v
  env["NIF_ROOT"] = r
  env["NIF_AUTOSTART"] = "1"
  lastSpawnedCore = startProcess(coreBin, workingDir = r, env = env,
                                 options = {poUsePath, poDaemon})
  # Trust only OUR core now: another harness may be live on the well-known
  # port — attaching to it would orphan the child we just spawned.
  let spawnUntil = epochTime() + 20.0
  while epochTime() < spawnUntil:
    let code = lastSpawnedCore.peekExitCode()
    if code != -1:
      raise newException(IOError,
        "spawned core exited immediately (code " & $code & ")")
    let disc = r / "var" / "nats-url"
    if fileExists(disc):
      let u = readFile(disc).strip()
      if u.len > 0 and coreAnswers(u):
        os.putEnv("NIF_NATS_URL", u)
        return u
    sleep(200)
  raise newException(IOError,
    "spawned core did not answer within 20s — check " & r)

proc handleMsg(c: Component, binding: SubscriptionBinding,
               msg: ptr natsMsg) =
  let subject = $natsMsg_GetSubject(msg)
  let data = messageData(msg)
  let reply = $natsMsg_GetReply(msg)
  natsMsg_Destroy(msg)

  case binding.kind
  of skTap:
    # Count toward handlerDepth like a tool call: a tap handler can block too
    # (hooks runs its command with runCmd, whose wait loop pumps), and an
    # uncounted frame would nest past maxReentrantDepth.
    inc c.handlerDepth
    try:
      binding.tapHandler(c, subject, data)
    except CatchableError as e:
      stderr.writeLine(c.name & ": tap handler failed: " & e.msg)
    finally:
      dec c.handlerDepth
  of skEvent:
    # Same accounting for a subscription event handler: it is code that may
    # block (lsp warmup starts servers and issues requests), and nesting it
    # uncounted would blow past the one stack bound there is.
    inc c.handlerDepth
    try:
      let env = decode(data)
      binding.eventHandler(c, subject, env.payload)
    except CatchableError as e:
      stderr.writeLine(c.name & ": event handler failed: " & e.msg)
    finally:
      dec c.handlerDepth
  of skCall:
    var env: Envelope
    try:
      env = decode(data)
    except CatchableError as e:
      stderr.writeLine(c.name & ": invalid call envelope: " & e.msg)
      return
    if reply.len == 0:
      return
    if env.kind != ekCall:
      try:
        c.nc.publish(reply, errorEnvelope(env.id, "bad-envelope",
          "expected call envelope").encode())
      except CatchableError as e:
        stderr.writeLine(c.name & ": reply publish failed: " & e.msg)
      return
    # tool call: find handler, answer on the reply subject
    for t in c.tools:
      if t.name == env.tool:
        var resp: Envelope
        inc c.handlerDepth
        # sessionContext is one field on the Component, and handlers can now be
        # RE-ENTERED from inside a blocking one (tick/pumpCallsReentrant, the
        # procutil onWait hook). A nested handler's wrapper assigns it, so the
        # outer handler would read the NESTED call's conversation after the
        # nesting returns. Save and restore it around every dispatch: the
        # field belongs to the frame, not to the process.
        let savedContext = c.sessionContext
        try:
          resp = resultEnvelope(env.id, t.handler(c, env.args))
        except CatchableError as e:
          resp = errorEnvelope(env.id, "boom", e.msg)
        finally:
          c.sessionContext = savedContext
          dec c.handlerDepth
        try:
          c.nc.publish(reply, resp.encode())
        except CatchableError as e:
          stderr.writeLine(c.name & ": reply publish failed: " & e.msg)
        return
    try:
      c.nc.publish(reply, errorEnvelope(env.id, "no-tool",
        "component " & c.name & " has no tool '" & env.tool & "'").encode())
    except CatchableError as e:
      stderr.writeLine(c.name & ": reply publish failed: " & e.msg)

# (maxReentrantDepth is declared above, beside the forward declarations.)
# How deep nested handlers may stack inside one pump thread. A re-entered
  ## handler is a frame on the SAME stack, not a worker: without a ceiling a
  ## burst of queued calls served from a long handler would nest without bound
  ## (deep stacks, and a long call could drag an unbounded queue with it).
  ## Past the cap the call simply waits in the NATS queue for the next pass,
  ## which is where it would have waited anyway.

proc pumpCallsReentrant*(c: Component, maxMessages: int): int =
  ## Serve QUEUED tool calls re-entrantly, from inside a handler. The normal
  ## pump loop handles calls one at a time; a blocking handler therefore
  ## starves every call queued behind it — a long `bash` command made another
  ## session's `echo` wait its whole runtime (measured: 2.86s behind a
  ## `sleep 3`), and a nested agent_run deadlocked the same way.
  ##
  ## Bounded by maxReentrantDepth: each nested handler is another frame on
  ## this thread. Callers that block on work which can itself enqueue calls
  ## (a subprocess wait, a cross-component request, a child session) pump
  ## from their wait loop — see tick().
  if c.handlerDepth >= maxReentrantDepth or c.exclusiveDepth > 0:
    return 0
  for binding in c.bindings:
    if binding.kind != skCall:
      continue
    while result < maxMessages:
      var msg: ptr natsMsg
      # bounded wait, like pumpTaps: a blocking NextMsg here would stall the
      # caller's own wait loop when the queue is empty
      let st = natsSubscription_NextMsg(addr msg, binding.sub, 1)
      if st != NATS_OK:
        break
      inc result
      c.handleMsg(binding, msg)

proc pumpObservers(c: Component, maxMessages: int): int =
  ## The observation surfaces only: raw taps always, and subscription event
  ## handlers unless a withExclusive section is on the stack (an event handler
  ## is code with the same right to shared state as a queued call, so a
  ## critical section keeps it out too — taps are exempt because cancellation
  ## and turn bookkeeping ride them and they are observation-only by contract).
  if c.handlerDepth >= maxReentrantDepth:
    return 0
  result = c.pumpTaps(maxMessages)
  if c.exclusiveDepth == 0:
    result += c.pumpEvents(maxMessages)

proc tick*(c: Component) =
  ## One bounded pass of "keep this component alive while a handler blocks".
  ## A blocking handler (a subprocess, an HTTP call, a cross-component
  ## request) must call this from its wait loop: the pump is single-threaded,
  ## so the only way another session's call gets an answer is for the blocked
  ## handler to serve it. Keeps raw taps and event handlers current and serves
  ## queued calls re-entrantly (bounded by maxReentrantDepth, and by
  ## pumpCallsReentrant's own per-pass cap). Inside withExclusive only the
  ## taps are pumped.
  discard c.pumpObservers(100)
  discard c.pumpCallsReentrant(4)

proc sleepPumping*(c: Component, ms: int) =
  ## Sleep for `ms` while keeping the component answerable: tick() every
  ## ~25ms slice, so a queued call, a tap or an event is served during the
  ## wait instead of after it. Use this in a HANDLER for a short bounded wait
  ## where `sleep` used to be (a grace period after a kill, a server settle
  ## pause); a long wait belongs in a real poll loop with its own deadline so
  ## the caller can see progress and cancellation.
  let deadline = getMonoTime() + initDuration(milliseconds = ms.int64)
  while true:
    tick(c)
    let left = (deadline - getMonoTime()).inMilliseconds.int
    if left <= 0: break
    sleep(min(left, 25))

template withExclusive*(c: Component, body: untyped) =
  ## Run `body` as a critical section: while it executes, a wait inside it
  ## pumps taps but serves NO queued call re-entrantly.
  ##
  ## Re-entrancy is what makes a blocking handler answerable, but it also
  ## means a nested handler runs on the same thread in the middle of the
  ## outer one. That is fatal for check-then-act state: `locks` decides a
  ## claim from its lease table and then persists it (a store write, which
  ## pumps) — a nested `lock_acquire` between the check and the table update
  ## would read a table that does not hold the claim yet and grant the same
  ## path twice. Wrap such a sequence instead of reasoning about frames.
  ##
  ## Not for long waits: nothing queued is served while it runs, so keep it to
  ## the in-memory decision plus its persistence, never a child process.
  inc c.exclusiveDepth
  try:
    body
  finally:
    dec c.exclusiveDepth

proc pumpTaps*(c: Component, maxMessages: int): int =
  for binding in c.bindings:
    if binding.kind != skTap:
      continue
    while result < maxMessages and c.handlerDepth < maxReentrantDepth:
      var msg: ptr natsMsg
      # A NON-BLOCKING poll (1ms, the same bound the main loop uses), not a
      # comfortable 25ms wait. pumpTaps runs at the top of every pumped wait
      # — each requestEnvelope iteration, each tick() in a sleep loop — and a
      # tap subscription with nothing queued sleeps the caller for the whole
      # budget per binding. Measured with 25ms on `agent` (two taps): every
      # comp.request paid ~100ms of pure sleep, so a parent turn's chain of
      # store reads and session probes stretched past the child runner's idle
      # retirement and lost the queued continuation of a settled job
      # (t_agentcont, t_agentwake). Nothing is lost by polling briefly: a tap
      # is a queue, and the next iteration reads whatever arrived meanwhile.
      let st = natsSubscription_NextMsg(addr msg, binding.sub, 1)
      if st != NATS_OK:
        break
      inc result
      c.handleMsg(binding, msg)
    if result >= maxMessages:
      break

proc pumpEvents*(c: Component, maxMessages: int): int =
  ## (bounded like pumpTaps: a handler entered from here counts toward
  ## handlerDepth, so the loop stops at maxReentrantDepth.)
  ## Serve queued SUBSCRIPTION event handlers (comp.on) from inside a
  ## blocking handler — the event sibling of pumpTaps. They used to be
  ## main-loop only, so an event like ev.workspace.opened (lsp warmup, memory
  ## birth recall, repomap auto-map) or memory's post-compaction recall
  ## waited out every other conversation's long handler. Same bounded 1ms
  ## poll as pumpTaps, for the same reason.
  ##
  ## ev.sys.drain is DELIBERATELY left to the main loop: it is the shutdown
  ## barrier, and running onDrain handlers (closing a database, killing
  ## children) in the middle of a re-entered handler on the stack is a
  ## different thing from serving an event.
  for binding in c.bindings:
    if binding.kind != skEvent or binding.pattern == "ev.sys.drain":
      continue
    while result < maxMessages and c.handlerDepth < maxReentrantDepth:
      var msg: ptr natsMsg
      let st = natsSubscription_NextMsg(addr msg, binding.sub, 1)
      if st != NATS_OK:
        break
      inc result
      c.handleMsg(binding, msg)
    if result >= maxMessages:
      break

proc drainHandler(c: Component, subject: string, payload: JsonNode) =
  for h in c.drainHandlers:
    try:
      h(c)
    except CatchableError as e:
      stderr.writeLine(c.name & ": drain handler failed: " & e.msg)
  gShutdown = true

proc subscribeSurface(c: Component) =
  ## Subscribe the queue-grouped call subject, the event handlers and the raw
  ## taps on the CURRENT connection. Extracted from run() so a re-attach can
  ## rebuild the surface on a fresh connection: natsnim subscriptions belong
  ## to their connection and do not survive a redial. The drain handler is
  ## registered in run() — exactly once per process, never per attach.
  var sub: ptr natsSubscription
  let callSubject = "svc." & c.name & ".call"
  let st = natsConnection_QueueSubscribeSync(addr sub, c.nc.conn,
                                             callSubject.cstring, c.name.cstring)
  if not checkStatus(st):
    raise newException(IOError, "subscribe " & callSubject & ": " & getErrorString(st))
  c.bindings.add(SubscriptionBinding(sub: sub, pattern: callSubject, kind: skCall))

  for e in c.eventHandlers:
    var s: ptr natsSubscription
    let es = natsConnection_SubscribeSync(addr s, c.nc.conn, e.pattern.cstring)
    if not checkStatus(es):
      raise newException(IOError, "subscribe " & e.pattern & ": " & getErrorString(es))
    c.bindings.add(SubscriptionBinding(sub: s, pattern: e.pattern, kind: skEvent,
                                      eventHandler: e.handler))

  for t in c.taps:
    var s: ptr natsSubscription
    let ts = natsConnection_SubscribeSync(addr s, c.nc.conn, t.pattern.cstring)
    if not checkStatus(ts):
      raise newException(IOError, "subscribe " & t.pattern & ": " & getErrorString(ts))
    c.bindings.add(SubscriptionBinding(sub: s, pattern: t.pattern, kind: skTap,
                                      tapHandler: t.handler))

proc onReattached*(c: Component, handler: ReattachedHandler): Component =
  ## Register a callback for a successful re-attach after a bus outage
  ## (issue #3). Deferred-announce components re-announce here; ordinary
  ## components need no hook — the re-attach already re-announced the
  ## frozen contract.
  c.reattachedHandlers.add(handler)
  return c

proc enforceBusRoot(url: string)

proc reattachCandidates(c: Component): seq[string] =
  ## Bus URLs to try when re-attaching, most likely first: the env URL (the
  ## same bus may simply have returned), then the harness root's discovery
  ## file (a restarted core usually binds a new port). Components never
  ## guess a well-known bus, including during recovery.
  let explicit = getEnv("NIF_NATS_URL")
  if explicit.len > 0: result.add(explicit)
  let r = harnessRoot()
  let disc = r / "var" / "nats-url"
  if fileExists(disc):
    let u = readFile(disc).strip()
    if u.len > 0 and u != explicit: result.add(u)

proc reattach(c: Component) =
  ## The connection is dead beyond the client's own reconnect budget (issue
  ## #3): the client reconnects transparently for about two minutes, but an
  ## outage past that leaves the component alive but deaf — subscriptions
  ## never deliver again, no reg.depart was sent, and the catalog keeps
  ## advertising a component nothing can reach. Re-resolve the bus (the port
  ## can change across harness restarts), redial, rebuild every subscription
  ## and re-announce, all without a process restart. Runs on the main thread
  ## from the pump loop — the same serialization every handler has.
  stderr.writeLine(c.name & ": bus connection lost beyond the reconnect " &
                   "budget — re-attaching")
  for binding in c.bindings:
    try: natsSubscription_Destroy(binding.sub)
    except CatchableError: discard
  c.bindings.setLen(0)
  try: c.nc.close()
  except CatchableError: discard
  var backoffMs = 500
  while not gShutdown:
    for url in reattachCandidates(c):
      try:
        enforceBusRoot(url)
        c.nc = connect(url)
        subscribeSurface(c)
        c.announce("reg.publish")
        stderr.writeLine(c.name & ": reattached to " & url &
                         " after the outage — resubscribed and re-announced")
        for h in c.reattachedHandlers:
          try: h(c)
          except CatchableError as e:
            stderr.writeLine(c.name & ": reattached handler failed: " & e.msg)
        return
      except CatchableError as e:
        try: c.nc.close()
        except CatchableError: discard
        if backoffMs == 500:
          stderr.writeLine(c.name & ": re-attach to " & url & " failed: " &
                           e.msg & " — retrying with backoff")
    sleep(backoffMs)
    backoffMs = min(backoffMs * 2, 10_000)
  # A drain/teardown arrived during the outage: leave like the normal path.
  quit(0)

proc enforceBusRoot(url: string) =
  ## Refuse to serve a bus whose core answers for a DIFFERENT harness root.
  ##
  ## Registering is not the danger — subscribing is. A component joins
  ## `svc.<name>.call` with queue group == its name, so the moment it connects
  ## it takes its share of THIS bus's calls, long before any registration could
  ## be refused. Measured on a live harness: with a foreign-root store merely
  ## connected, the favorites list came back EMPTY on half the calls
  ## (alternating full/empty) and provider lookups failed at the same rate —
  ## i.e. exactly the incident shape, with the database intact.
  ##
  ## Only POSITIVE proof refuses (a core answered and named another root). A
  ## bus with no core yet — boot, a bare nats-server, a unit-test bus — is
  ## accepted, because those are legitimate and a false refusal would be worse.
  ##
  ## The refusal is deliberately not overridable: an escape hatch would be
  ## found by exactly the stray process this protects against, and core always
  ## exports NIF_NATS_URL to its own children, so a legitimate child never
  ## needs one.
  let mine = harnessRoot()
  if mine.len == 0: return
  let answered = coreRoot(url)
  if answered.len == 0: return
  if cmpIgnoreCase(normalizedPath(answered), normalizedPath(mine)) == 0: return
  raise newException(IOError, "refusing bus " & url & ": the core there serves " &
    answered & ", not this root (" & mine & "). A component subscribes to " &
    "its component-name queue group, so staying would answer ANOTHER " &
    "harness's calls from this root's database — give this root its own bus " &
    "(unset NIF_NATS_URL, or point it at this root's var/nats-url)")

proc run*(c: Component) =
  dieWithParent()
  installSignals()
  # Keep the component answerable while a handler blocks on a child process:
  # procutil.runCmd's wait loop calls this every 50ms. The pump is
  # single-threaded, so this hook IS the concurrency (see tick/). One process
  # serves one component, so a process-global hook is exact.
  procutil.onWait = proc() =
    if c.handlerDepth < maxReentrantDepth:
      tick(c)
  # .env from the harness root only — never the cwd (existing env always wins)
  loadDotEnv(harnessRoot() / ".env")
  # Refuse to GUESS the bus. Resolving NIF_NATS_URL → this root's
  # var/nats-url → the well-known port is right for a CLIENT looking for its
  # harness (ensureHarness probes and then checks the answering core's root).
  # It is wrong for a component, which SUBSCRIBES to a component-name queue
  # group: a bare `nats://127.0.0.1:4222` default put a test/dev-root store on
  # whatever harness happened to own that port, and it then answered a slice
  # of that harness's `svc.store.call` requests from another database —
  # intermittent not-founds for rows that exist (favorites, provider
  # nicknames, transcripts). Use the same explicit/discovery candidates on
  # initial connection and recovery; validate identity before subscribing.
  let candidates = reattachCandidates(c)
  if candidates.len == 0:
    raise newException(IOError, c.name & ": no bus to connect to — NIF_NATS_URL " &
      "is unset, " & harnessRoot() & "/var/nats-url is missing, and no core " &
      "serving that root answers the well-known port. Refusing to guess: a " &
      "component attaches by subscription, so the wrong bus means silently " &
      "answering another harness's calls")
  let url = candidates[0]
  try:
    enforceBusRoot(url)
  except CatchableError as e:
    raise newException(IOError, c.name & ": " & e.msg)
  # Bounded initial-connect retry. Components are started alongside the bus
  # — at boot the supervisor spawns them while NATS is still binding, and at
  # every stack restart dieWithParent tears them down and `restart:` brings
  # them back while the old bus is already gone. A one-shot connect turned
  # each of those windows into a crash-restart cycle (observed on prod:
  # 25 components logging `connect: 111` per transition). The TS/Go SDKs
  # ride their clients' reconnect options; here the retry is explicit and
  # bounded — 60s of patience, then fail loudly into the supervisor's own
  # backoff. gShutdown is honored so a teardown SIGTERM ends the wait.
  var connected = false
  for attempt in 0 ..< 60:
    try:
      c.nc = connect(url)
      connected = true
      break
    except CatchableError as e:
      if gShutdown or attempt == 59:
        raise
      if attempt == 0:
        stderr.writeLine(c.name & ": bus not accepting yet (" & e.msg &
                         ") — retrying for up to 60s")
      sleep(1000)
  if not connected:
    raise newException(IOError, "connect " & url & ": gave up after 60s")

  # The drain subject registration happens exactly once per process; the
  # subscriptions themselves are rebuilt by subscribeSurface on re-attach.
  c.eventHandlers.add((pattern: "ev.sys.drain",
                       handler: EventHandler(drainHandler)))
  subscribeSurface(c)

  c.announce("reg.publish")
  echo c.name & " v" & c.version & " online on " & url &
       " (" & $c.tools.len & " tools)"

  # main loop: drain subscriptions, dispatch on the main thread.
  # Drain instead of one-message-per-pass: a fully-idle sibling sub would
  # otherwise cost the pass a whole 50ms timeout, and a ">" tap (which sees
  # every message on the bus) backs up for seconds (t_observe). Bounded per
  # pass so a hammered call subject can't starve the rest.
  var idleDueAt = epochTime() + c.idleEveryMs.float / 1000.0
  let reconnectGraceSecs = block:
    try: parseFloat(getEnv("NIF_RECONNECT_GRACE_S", "180"))
    except CatchableError: 180.0
  var healthDueAt = epochTime() + 2.0
  var unhealthySince = 0.0
  while not gShutdown:
    var gotOne = false
    for binding in c.bindings:
      var drained = 0
      while drained < 100:
        var msg: ptr natsMsg
        let st = natsSubscription_NextMsg(addr msg, binding.sub, 1)
        if st != NATS_OK: break
        inc drained
        gotOne = true
        c.handleMsg(binding, msg)
    # Periodic work between passes (onIdle): the one place a component acts
    # without a request to ride on. Checked after the drain, so a busy
    # component never runs it more often than its interval, and a long
    # handler (which blocks this loop) delays it rather than interleaving.
    if c.idleHandler != nil and epochTime() >= idleDueAt:
      idleDueAt = epochTime() + c.idleEveryMs.float / 1000.0
      c.idleHandler(c)
    # Health watch (issue #3): the client below us reconnects transparently
    # for about two minutes; past that budget the connection is dead for
    # good and this loop would spin on it forever — subscriptions never
    # deliver, no reg.depart was sent, and the catalog keeps advertising a
    # component nothing can reach. A periodic PING/PONG flush measures the
    # truth: a timeout means the client's own reconnect may still recover
    # the connection; a failure persisting past NIF_RECONNECT_GRACE_S
    # (default 180s — deliberately above the client's budget) triggers the
    # re-attach, which re-resolves the bus, resubscribes and re-announces.
    if epochTime() >= healthDueAt:
      healthDueAt = epochTime() + 2.0
      let hst = natsConnection_FlushTimeout(c.nc.conn, 500)
      if hst == NATS_OK:
        unhealthySince = 0.0
      else:
        if unhealthySince == 0.0:
          unhealthySince = epochTime()
        elif epochTime() - unhealthySince >= reconnectGraceSecs:
          c.reattach()
          unhealthySince = 0.0
          healthDueAt = epochTime() + 2.0
    if not gotOne:
      sleep(5)

  # graceful: announce departure, finish, exit
  c.announce("reg.depart")
  sleep(200)
  for binding in c.bindings:
    natsSubscription_Destroy(binding.sub)
  c.nc.close()
  quit(0)

# ---------------------------------------------------------------------------
# Typed tool definitions (nimcp-inspired: schema + handler from a proc)
#
#   comp.tool:
#     proc greet(name: string, count: int = 1): JsonNode =
#       ## Greet someone
#       ## - name: the name to greet
#       %*{"greeting": "Hello, " & name}
#
# An optional xharness argument carries the schema's x-harness
# extension (docs/WIRE.md) — no post-registration schema poking:
#
#   comp.tool(%*{"approval": "always", "timeoutMs": 60000}):
#     proc bash(command: string): JsonNode = ...
#
# Doc comments: first line = tool description, "- param: text" = parameter
# descriptions. Params without defaults are required. Supported types:
# string, int, float, bool, JsonNode, seq[string]. Return type JsonNode
# (other types are wrapped with %). Handlers run through the same
# error-envelope path as manual ones.

proc nimTypeToSchema(t: NimNode): JsonNode =
  # handles both nnkIdent (raw) and nnkSym (semchecked) type nodes
  case t.kind
  of nnkIdent, nnkSym:
    case $t
    of "int", "int8", "int16", "int32", "int64",
       "uint", "uint8", "uint16", "uint32", "uint64":
      %*{"type": "integer"}
    of "float", "float32", "float64":
      %*{"type": "number"}
    of "string":
      %*{"type": "string"}
    of "bool":
      %*{"type": "boolean"}
    of "JsonNode":
      %*{"type": "object"}
    else:
      %*{"type": "string"}
  of nnkBracketExpr:
    if $t[0] == "seq":
      %*{"type": "array", "items": nimTypeToSchema(t[1])}
    else:
      %*{"type": "string"}
  else:
    %*{"type": "string"}

proc procBody(procDef: NimNode): NimNode =
  ## The body is the nnkStmtList child (semchecked ProcDefs carry extra
  ## hidden children, so position-based access is unreliable)
  for i in 0 ..< procDef.len:
    if procDef[i].kind == nnkStmtList: return procDef[i]
  return procDef[^1]

proc extractToolDocs(procDef: NimNode): tuple[description: string,
                                              paramDocs: Table[string, string]] =
  ## Doc comments become the tool schema: all prose lines of the first
  ## comment block join into the description (so authors can write a full
  ## paragraph, not just one line), "- param: text" lines become
  ## per-parameter descriptions.
  let body = procBody(procDef)
  for stmt in body:
    if stmt.kind == nnkCommentStmt:
      var desc: seq[string] = @[]
      for line in stmt.strVal.splitLines():
        let clean = line.strip()
        if clean.startsWith("- "):
          let parts = clean[2 .. ^1].split(":", 1)
          if parts.len == 2:
            result.paramDocs[parts[0].strip()] = parts[1].strip()
        elif clean.len > 0:
          desc.add(clean)
      result.description = desc.join(" ")
      break

# arg helpers: required vs defaulted, with clear errors for the LLM
proc argString*(args: JsonNode, name: string): string =
  let v = args{name}
  if v == nil or v.kind == JNull:
    raise newException(ValueError, "missing required argument '" & name & "'")
  v.getStr()

proc argStringD*(args: JsonNode, name, default: string): string =
  let v = args{name}
  if v == nil or v.kind == JNull: return default
  v.getStr()

proc argInt*(args: JsonNode, name: string): int =
  let v = args{name}
  if v == nil or v.kind == JNull:
    raise newException(ValueError, "missing required argument '" & name & "'")
  v.getInt()

proc argIntD*(args: JsonNode, name: string, default: int): int =
  let v = args{name}
  if v == nil or v.kind == JNull: return default
  v.getInt()

proc argFloat*(args: JsonNode, name: string): float =
  let v = args{name}
  if v == nil or v.kind == JNull:
    raise newException(ValueError, "missing required argument '" & name & "'")
  v.getFloat()

proc argFloatD*(args: JsonNode, name: string, default: float): float =
  let v = args{name}
  if v == nil or v.kind == JNull: return default
  v.getFloat()

proc argBool*(args: JsonNode, name: string): bool =
  let v = args{name}
  if v == nil or v.kind == JNull:
    raise newException(ValueError, "missing required argument '" & name & "'")
  v.getBool()

proc argBoolD*(args: JsonNode, name: string, default: bool): bool =
  let v = args{name}
  if v == nil or v.kind == JNull: return default
  v.getBool()

proc argStrSeq*(args: JsonNode, name: string): seq[string] =
  let v = args{name}
  if v == nil or v.kind == JNull:
    raise newException(ValueError, "missing required argument '" & name & "'")
  result = @[]
  for item in v:
    result.add(item.getStr())

proc argStrSeqD*(args: JsonNode, name: string, default: seq[string]): seq[string] =
  let v = args{name}
  if v == nil or v.kind == JNull: return default
  result = @[]
  for item in v:
    result.add(item.getStr())

proc argJson*(args: JsonNode, name: string): JsonNode =
  let v = args{name}
  if v == nil or v.kind == JNull:
    raise newException(ValueError, "missing required argument '" & name & "'")
  v

proc argJsonD*(args: JsonNode, name: string, default: JsonNode): JsonNode =
  let v = args{name}
  if v == nil or v.kind == JNull: return default
  v

proc toolImpl(c, procDefArg, xharness: NimNode): NimNode =
  ## Shared body of the two `tool` macro overloads (block form and
  ## x-harness form). All nodes are untyped macro AST.
  var procDef = procDefArg
  if procDef.kind == nnkStmtList:
    # `comp.tool:` block form — the proc def sits inside the statement list
    for stmt in procDef:
      if stmt.kind == nnkProcDef:
        procDef = stmt
        break
  procDef.expectKind(nnkProcDef)
  let procName = $procDef[0]
  let formalParams = procDef[3]

  # --- schema from the signature + doc comments ---
  var properties = newJObject()
  var required = newJArray()
  var bindings = newSeq[tuple[name: string, typ: NimNode, hasDefault: bool, default: NimNode]]()

  for i in 1 ..< formalParams.len:
    let idDefs = formalParams[i]
    if idDefs.kind != nnkIdentDefs: continue
    let pname = $idDefs[0]
    let hasDefault = idDefs.len >= 3 and idDefs[2].kind != nnkEmpty
    bindings.add((name: pname, typ: idDefs[1], hasDefault: hasDefault,
                  default: (if hasDefault: idDefs[2] else: nil)))
    properties[pname] = nimTypeToSchema(idDefs[1])
    if not hasDefault:
      required.add(%pname)

  let (description, paramDocs) = extractToolDocs(procDef)
  for b in bindings:
    if paramDocs.hasKey(b.name):
      properties[b.name]["description"] = %paramDocs[b.name]

  let schema = newJObject()
  schema["type"] = %"object"
  schema["properties"] = properties
  if required.len > 0:
    schema["required"] = required
  if description.len > 0:
    schema["description"] = %description

  # --- handler body: decode args, call the proc ---
  var argExprs = newSeq[NimNode]()
  var body = newStmtList()
  let handlerComp = genSym(nskParam, "component")
  let handlerArgs = genSym(nskParam, "toolArgs")
  # Publish the calling conversation to the component (private context,
  # x-harness sessionId: true): the wrapper is the only site with raw-args
  # access, and block-form handlers need the session for cancel matching
  # (bash/builder side-channels). Reads args{"__session"}{"session"}; "" for
  # direct callers. Session-context leases live in core/dispatch, never here.
  proc jsonIndex(node: NimNode, key: string): NimNode =
    ## node{"key"} — the []-index overload on std/json, nil-guarded so a
    ## caller without private context reads as "" (direct bus calls carry
    ## no __session; a raised KeyError there would fail the whole call).
    newCall(bindSym("getOrDefault"), node, newLit(key))
  body.add(newStmtList(newAssignment(
    newDotExpr(handlerComp, ident("sessionContext")),
    newCall(ident("getStr"),
      jsonIndex(jsonIndex(handlerArgs, "__session"), "session"),
      newLit("")))))
  for b in bindings:
    let name = ident(b.name)
    let extractCall =
      # seq[T] parameters (nnkBracketExpr) decode through the str-seq
      # helpers below; `$` on a bracket node is invalid, so branch on the
      # node kind before the type-name case.
      if b.typ.kind == nnkBracketExpr:
        if b.hasDefault:
          newCall(ident("argStrSeqD"), handlerArgs, newLit(b.name), b.default)
        else:
          newCall(ident("argStrSeq"), handlerArgs, newLit(b.name))
      else:
        case $b.typ
        of "string":
          if b.hasDefault:
            newCall(ident("argStringD"), handlerArgs, newLit(b.name), b.default)
          else:
            newCall(ident("argString"), handlerArgs, newLit(b.name))
        of "int", "int8", "int16", "int32", "int64",
           "uint", "uint8", "uint16", "uint32", "uint64":
          if b.hasDefault:
            newCall(ident("argIntD"), handlerArgs, newLit(b.name), b.default)
          else:
            newCall(ident("argInt"), handlerArgs, newLit(b.name))
        of "float", "float32", "float64":
          if b.hasDefault:
            newCall(ident("argFloatD"), handlerArgs, newLit(b.name), b.default)
          else:
            newCall(ident("argFloat"), handlerArgs, newLit(b.name))
        of "bool":
          if b.hasDefault:
            newCall(ident("argBoolD"), handlerArgs, newLit(b.name), b.default)
          else:
            newCall(ident("argBool"), handlerArgs, newLit(b.name))
        of "JsonNode":
          if b.hasDefault:
            newCall(ident("argJsonD"), handlerArgs, newLit(b.name), b.default)
          else:
            newCall(ident("argJson"), handlerArgs, newLit(b.name))
        else:
          if b.hasDefault:
            newCall(ident("argStrSeqD"), handlerArgs, newLit(b.name), b.default)
          else:
            newCall(ident("argStrSeq"), handlerArgs, newLit(b.name))
    body.add(newLetStmt(name, extractCall))
    argExprs.add(name)

  let retType = formalParams[0]
  let call = newCall(ident(procName), argExprs)
  let retExpr =
    if retType.kind == nnkIdent and $retType == "JsonNode": call
    else: newCall(ident("%"), call)
  body.add(newStmtList(newAssignment(ident("result"), retExpr)))

  # --- register: handler as a top-level proc (nimcp pattern: emit the
  # original procDef, then the wrapper, then the register call) ---
  let handlerName = genSym(nskProc, "handler")
  let handler = newProc(
    handlerName,
    [bindSym("JsonNode"),
     newIdentDefs(handlerComp, bindSym("Component")),
     newIdentDefs(handlerArgs, bindSym("JsonNode"))],
    body,
    nnkProcDef)
  var registerStmt: NimNode
  if xharness.kind == nnkNilLit:
    registerStmt = nnkDiscardStmt.newTree(
      newCall(ident("registerTool"), c, newLit(procName),
              newLit($schema), handlerName))
  else:
    # x-harness extension (docs/WIRE.md): evaluate the caller's JsonNode
    # expression at runtime and merge it into the schema before registering
    let schemaSym = genSym(nskLet, "toolSchema")
    registerStmt = newStmtList(
      newLetStmt(schemaSym, newCall(ident("parseJson"), newLit($schema))),
      newAssignment(
        nnkBracketExpr.newTree(schemaSym, newLit("x-harness")),
        xharness),
      nnkDiscardStmt.newTree(
        newCall(ident("registerTool"), c, newLit(procName),
                newCall(ident("$"), schemaSym), handlerName)))
  result = newStmtList(procDef, handler, registerStmt)

macro tool*(c: untyped, procDef: untyped): untyped =
  ## Register a tool from a proc definition (block form):
  ##   comp.tool:
  ##     proc greet(name: string): JsonNode = %*{"greeting": "Hi " & name}
  toolImpl(c, procDef, newNilLit())

macro tool*(c: untyped, xharness: untyped, procDef: untyped): untyped =
  ## Register a tool from a proc definition, with the schema's x-harness
  ## extension (docs/WIRE.md) given as a JsonNode expression:
  ##   comp.tool(%*{"approval": "always", "timeoutMs": 60000}):
  ##     proc bash(command: string): JsonNode = ...
  toolImpl(c, procDef, xharness)
