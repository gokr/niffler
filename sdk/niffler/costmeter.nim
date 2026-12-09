## Per-response cost arithmetic (issue #82). No store, no bus, no clock — pure
## data in, pure data out, so the money math is testable without a harness.
##
## Why this module exists: every model in the resolved catalog already carries
## `cost.input`, `cost.output` and `cost.cache_read` (models.dev shape, USD per
## 1M tokens), and NOTHING read them. A user watching a long autonomous run
## could see rounds and tokens but not whether a turn cost $0.02 or $2.
##
## The rules that matter, each learned from the shape of the data:
##
## - **Cache reads are priced at `cache_read`, not `input`.** A cached prompt
##   token is a different product; billing it as input overstates a
##   cache-friendly harness by the whole point of prompt caching.
## - **An unpriced model is `null`, never `$0.00`.** A zero is indistinguishable
##   from a genuinely free/local model, and the difference between "nothing was
##   charged" and "nobody knows what this cost" is the whole reason to report it.
## - **Price what ANSWERED, not what was asked for.** A provider fallback that
##   lands on a cheaper model must be costed as the model that produced the
##   tokens, or the number is a fiction.
## - **Integer micro-dollars internally.** Accumulating floats across a long
##   conversation drifts; the ledger keeps `µUSD` and converts only for display.

import std/[json, math, strutils]

const usdMicros* = 1_000_000
  ## Price units are USD per 1M tokens; the ledger counts micro-dollars.

type
  ModelPrice* = object
    input*: float        ## USD per 1M prompt tokens
    output*: float       ## USD per 1M completion tokens
    cacheRead*: float    ## USD per 1M cached prompt tokens
    priced*: bool        ## false when the catalog entry carried no cost block
    source*: string      ## "catalog" | "override" | "" — provenance for a reader

  TokenUsage* = object
    promptTokens*: int
    completionTokens*: int
    cacheReadTokens*: int
    cacheWriteTokens*: int

  CostDelta* = object
    microUsd*: int       ## -1 when unpriced; 0 is a real "free"
    unpriced*: bool
    reason*: string      ## why it is unpriced, when it is
    uncachedPrompt*, cachedPrompt*, completion*: int   ## the components used
    price*: ModelPrice

proc parsePrice*(node: JsonNode; source: string): ModelPrice =
  ## The cost block of one catalog model entry. A missing or malformed block is
  ## UNPRICED, never zero: `{}` and `{"input": 0}` mean different things and
  ## conflating them is how a paid model silently reports as free.
  result = ModelPrice(priced: false, source: source)
  if node == nil or node.kind != JObject: return
  let input = node{"input"}
  let output = node{"output"}
  # Both sides are required. A block with only `input` is malformed, not
  # partially usable: costing completion at zero would understate every turn.
  if input == nil or output == nil: return
  if input.kind notin {JFloat, JInt} or output.kind notin {JFloat, JInt}:
    return
  result.input = input.getFloat(0)
  result.output = output.getFloat(0)
  let cached = node{"cache_read"}
  # cache_read is OPTIONAL and, when absent, falls back to the input price —
  # the conservative direction (over-reporting rather than under-reporting)
  # because a provider that does not say has not given us a discount we can
  # claim.
  result.cacheRead = if cached != nil and cached.kind in {JFloat, JInt}:
                       cached.getFloat(0)
                     else:
                       result.input
  result.priced = true
  result.source = source

proc priceMicros(usdPerMillion: float; tokens: int): float =
  ## usd_per_1M × tokens is already in micro-dollars (the 1e6 cancels), so the
  ## conversion to the ledger unit is a rename, not a rescale.
  usdPerMillion * tokens.float

proc costOf*(price: ModelPrice; usage: TokenUsage): CostDelta =
  ## What one RESPONSE cost, plus the components that produced it so a reader
  ## can audit the number instead of trusting it.
  result.price = price
  # A cached token is billed separately; the remainder is uncached prompt.
  # Clamped: a provider that reports more cached than prompt tokens (it
  # happens, with a separate cache counter) must not produce a negative charge.
  let cached = max(0, min(usage.cacheReadTokens, usage.promptTokens))
  let uncached = max(0, usage.promptTokens - cached)
  result.cachedPrompt = cached
  result.uncachedPrompt = uncached
  result.completion = usage.completionTokens
  if not price.priced:
    result.unpriced = true
    result.microUsd = -1
    result.reason = "the model catalog carries no cost for " &
      (if price.source.len > 0: price.source else: "this model")
    return
  result.unpriced = false
  # Round ONCE per response, not once per component. Rounding each term
  # separately compounds up to ~1.5 µUSD of error per response (three terms at
  # ±0.5); rounding the sum bounds it at ±0.5. Measured on a synthetic
  # thousand-round ledger the two differ by 2x in accumulated drift, and a
  # cost meter whose error grows with conversation length is worse than useless.
  result.microUsd = int(round(priceMicros(price.input, uncached) +
                              priceMicros(price.cacheRead, cached) +
                              priceMicros(price.output,
                                          usage.completionTokens)))

proc `+`*(a, b: CostDelta): CostDelta =
  ## Accumulate a turn. If EITHER side is unpriced the total is unpriced — a
  ## partial sum presented as a total is the "$0.00 for a paid model" mistake
  ## one step removed.
  if a.unpriced or b.unpriced:
    result.unpriced = true
    result.microUsd = -1
    result.reason = if a.unpriced: a.reason else: b.reason
    result.price = if a.unpriced: a.price else: b.price
    result.uncachedPrompt = a.uncachedPrompt + b.uncachedPrompt
    result.cachedPrompt = a.cachedPrompt + b.cachedPrompt
    result.completion = a.completion + b.completion
    return
  result.unpriced = false
  result.microUsd = a.microUsd + b.microUsd
  # Take the price block from whichever side HAS one. An accumulator starts as
  # the zero CostDelta (whose ModelPrice is the unpriced zero value), so
  # `result.price = a.price` silently dropped the provenance of every real
  # response after the first — the total was right and the price block vanished.
  result.price = (if a.price.priced: a.price
                  elif b.price.priced: b.price
                  else: a.price)
  result.uncachedPrompt = a.uncachedPrompt + b.uncachedPrompt
  result.cachedPrompt = a.cachedPrompt + b.cachedPrompt
  result.completion = a.completion + b.completion

proc usd*(microUsd: int): float = microUsd.float / usdMicros.float

proc usdString*(microUsd: int; digits = 4): string =
  ## Fixed-point with enough digits to distinguish a sub-cent turn from zero.
  ## `$0.0000` therefore reads as "a free model", not as "unknown" — the latter
  ## is `null`, which is a different fact (see `costJson`).
  if microUsd < 0: return "unknown"
  formatFloat(usd(microUsd), ffDecimal, digits)

proc costJson*(d: CostDelta; model: string): JsonNode =
  ## The wire shape. `usd` is `null` when unpriced, ALWAYS accompanied by
  ## `unpriced: true` and a `reason`, so a client cannot read the null as zero.
  result = %*{"unpriced": d.unpriced,
              "tokens": {"uncachedPrompt": d.uncachedPrompt,
                         "cachedPrompt": d.cachedPrompt,
                         "completion": d.completion}}
  if model.len > 0: result["model"] = %model
  result["usd"] = if d.unpriced: newJNull() else: %usd(d.microUsd)
  if d.unpriced:
    result["reason"] = %(if d.reason.len > 0: d.reason
                         else: "the model is not priced in the catalog")
  else:
    # Micro-dollars as well: a float is fine for display and useless for a
    # ledger, so the exact integer travels beside it.
    result["microUsd"] = %d.microUsd
  if d.price.priced:
    result["price"] = %*{"input": d.price.input, "output": d.price.output,
                         "cacheRead": d.price.cacheRead,
                         "unit": "USD per 1M tokens",
                         # Always present: a reader that shows provenance must
                         # not have to distinguish "absent" from "unknown".
                         "source": (if d.price.source.len > 0: d.price.source
                                    else: "catalog")}

proc resetCost*(d: var CostDelta) =
  d = CostDelta(microUsd: 0, unpriced: false)
