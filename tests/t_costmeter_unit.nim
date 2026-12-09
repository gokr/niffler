## Per-response cost arithmetic — pure contract (issue #82).
##
## `sdk/niffler/costmeter.nim` decides the money math and nothing else, so it is
## tested directly rather than through a turn. Four rules are pinned here, each
## because the wrong version is a silent lie about money:
##
##  1. cache reads are billed at `cache_read`, not `input` (a cache-friendly
##     harness otherwise looks ~100x more expensive than it is);
##  2. an unpriced model is `null` + a reason, never `$0.00` (a zero is
##     indistinguishable from a genuinely free model);
##  3. price what ANSWERED, not what was requested;
##  4. accumulation stays exact — a partial sum must never be presented as a
##     total when one of its terms is unknown.

import std/[json, math, strutils]
import helpers
import niffler/costmeter

proc main() =
  # --- 1. parsing a catalog price --------------------------------------
  let ds = %*{"input": 0.14, "output": 0.28, "cache_read": 0.0028}
  let p = parsePrice(ds, "catalog")
  check("a priced model is priced", p.priced, $p)
  check("input/output/cache_read are read", p.input == 0.14 and
        p.output == 0.28 and p.cacheRead == 0.0028, $p)
  check("provenance is kept", p.source == "catalog", p.source)
  # A missing cache_read falls back to the INPUT price: conservative, because a
  # provider that does not report a discount has not granted one we can claim.
  let noCache = parsePrice(%*{"input": 1.0, "output": 2.0}, "catalog")
  check("a missing cache_read falls back to the input price",
        noCache.cacheRead == 1.0, $noCache)
  # Unpriced is NOT zero. These are the shapes that used to look free.
  for bad in [newJNull(), %*{}, %*{"input": 0.14},
              %*{"output": 0.28}, %*{"input": "cheap", "output": "cheaper"}]:
    let q = parsePrice(bad, "")
    check("a model with no usable cost block is UNPRICED: " & $bad,
          not q.priced, $q)

  # --- 2. the arithmetic -------------------------------------------------
  # 1000 uncached in, 200 cached, 500 out, at the DeepSeek-ish price above.
  # micros = 0.14*1000 + 0.0028*200 + 0.28*500 = 140 + 0.56 + 140 = 280.56,
  # rounded once for the response -> 281.
  let usage = TokenUsage(promptTokens: 1200, completionTokens: 500,
                         cacheReadTokens: 200)
  let d = costOf(p, usage)
  check("the cost is exact to the micro-dollar", d.microUsd == 281,
        $d.microUsd & " micros")
  check("cached and uncached prompt tokens are split",
        d.uncachedPrompt == 1000 and d.cachedPrompt == 200, $d)
  check("the completion count is carried", d.completion == 500, $d)
  check("the result is priced", not d.unpriced, $d)

  # --- 3. cache reads are cheaper than input, and it MATTERS ------------
  # The same 1200 prompt tokens, all cached vs none. A meter that billed the
  # cache at input price would report these as equal.
  let allCached = costOf(p, TokenUsage(promptTokens: 1200,
                                      cacheReadTokens: 1200))
  let noCached = costOf(p, TokenUsage(promptTokens: 1200))
  check("a fully cached prompt costs less than an uncached one",
        allCached.microUsd < noCached.microUsd,
        $allCached.microUsd & " vs " & $noCached.microUsd)
  check("the fully cached prompt is billed at cache_read",
        allCached.microUsd == int(round(0.0028 * 1200)),
        $allCached.microUsd)
  # A provider that reports MORE cached than prompt tokens (a separate cache
  # counter) must not produce a negative charge.
  let overCached = costOf(p, TokenUsage(promptTokens: 100,
                                       cacheReadTokens: 900,
                                       completionTokens: 10))
  check("more cached than prompt tokens does not go negative",
        overCached.microUsd >= 0 and overCached.uncachedPrompt == 0,
        $overCached)

  # --- 4. unpriced propagates as null, never as zero ---------------------
  let free = parsePrice(%*{"input": 0.0, "output": 0.0, "cache_read": 0.0},
                        "catalog")
  let freeCost = costOf(free, TokenUsage(promptTokens: 5000,
                                         completionTokens: 500))
  check("a genuinely free model costs exactly zero",
        freeCost.microUsd == 0 and not freeCost.unpriced, $freeCost)
  let unknown = costOf(parsePrice(newJNull(), ""),
                       TokenUsage(promptTokens: 5000, completionTokens: 500))
  check("an unpriced model is null, not zero", unknown.unpriced and
        unknown.microUsd == -1, $unknown)
  check("and it explains itself", unknown.reason.len > 0, unknown.reason)
  # The two must be DISTINGUISHABLE on the wire — that is the whole point.
  let freeJson = costJson(freeCost, "free-model")
  let unknownJson = costJson(unknown, "mystery-model")
  check("free serializes a number", freeJson{"usd"}.kind == JFloat and
        freeJson{"unpriced"}.getBool(true) == false, $freeJson)
  check("unpriced serializes null", unknownJson{"usd"}.kind == JNull, $unknownJson)
  check("unpriced carries an explicit flag", unknownJson{"unpriced"}.getBool(false),
        $unknownJson)
  check("unpriced carries a reason", unknownJson{"reason"}.getStr("").len > 0,
        $unknownJson)
  check("the two are not confusable", freeJson{"usd"} != unknownJson{"usd"},
        $freeJson & " vs " & $unknownJson)

  # --- 5. accumulation ---------------------------------------------------
  var total = d
  total = total + d
  check("two identical rounds double the charge", total.microUsd == 562,
        $total.microUsd)
  check("and the token components accumulate too",
        total.uncachedPrompt == 2000 and total.cachedPrompt == 400 and
        total.completion == 1000, $total)
  # A partial sum must never masquerade as a total.
  let mixed = d + unknown
  check("adding an unpriced response makes the total unpriced",
        mixed.unpriced and mixed.microUsd == -1, $mixed)
  check("but the known token counts are still reported",
        mixed.uncachedPrompt == d.uncachedPrompt + unknown.uncachedPrompt,
        $mixed)
  # Drift is BOUNDED, not absent: one rounding per response caps the error at
  # ±0.5 µUSD per round, so a thousand rounds cannot be off by more than 500
  # (the true value is 1000 × (1.4 + 0.28) = 1680).
  var acc = CostDelta(microUsd: 0, unpriced: false)
  for i in 0 ..< 1000:
    acc = acc + costOf(p, TokenUsage(promptTokens: 10, completionTokens: 1))
  check("a thousand accumulations stay within the rounding bound",
        abs(acc.microUsd - 1680) <= 500,
        $acc.microUsd & " (true 1680)")

  # --- 5b. the price block survives accumulation -------------------------
  # The zero CostDelta has an UNPRICED ModelPrice, so a naive `result.price =
  # a.price` dropped provenance for every response after the first: the total
  # was correct and the price block silently disappeared from the frame.
  var acc2 = CostDelta(microUsd: 0, unpriced: false)
  acc2 = acc2 + d
  check("an accumulator adopts the price of the response it absorbed",
        acc2.price.priced and acc2.price.input == p.input, $acc2.price)
  var acc3 = acc2 + d
  check("and keeps it when more responses land",
        acc3.price.priced and acc3.price.output == p.output, $acc3.price)
  check("the accumulated price reaches the wire",
        costJson(acc3, "m"){"price"}{"input"} != nil,
        $costJson(acc3, "m"))
  check("so does its provenance",
        costJson(acc3, "m"){"price"}{"source"}.getStr("").len > 0,
        $costJson(acc3, "m"))

  # --- 6. rendering ------------------------------------------------------
  check("a sub-cent amount keeps four decimal places",
        usdString(281) == "0.0003", usdString(281))
  check("a zero renders as zero, not unknown", usdString(0) == "0.0000",
        usdString(0))
  check("an unpriced amount renders as unknown, not zero",
        usdString(-1) == "unknown", usdString(-1))
  check("usd() converts from micros", abs(usd(1_500_000) - 1.5) < 1e-9,
        $usd(1_500_000))

  # --- 7. reset ----------------------------------------------------------
  var r = d
  resetCost(r)
  check("a reset zeroes the ledger without making it unpriced",
        r.microUsd == 0 and not r.unpriced, $r)

  report("COSTMETER UNIT")

main()
