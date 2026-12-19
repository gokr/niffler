## Pumped HTTP for component handlers (Nim).
##
## `std/httpclient` blocks the calling thread for the whole request, and the
## Nim SDK pump is single-threaded: a handler that does a GitHub or registry
## lookup holds every other session's call to that component until it returns.
## The SDK's `procutil.onWait` hook only fires from `runCmd`/`runArgv`'s wait
## loop, so an HTTP call made through `curl` (which every Niffler install
## already has — docs/MANUAL.md names it a runtime dependency) pumps the
## component while it waits, exactly like a child shell does.
##
## The contract is deliberately tiny: one request, explicit deadline, explicit
## redirect policy, a body cap, and a structured outcome instead of a raise —
## callers here already decide their own failure text (a registry outage is a
## tool result, never a crashed handler).

import std/[os, strutils, tempfiles]
import ./procutil

const
  defaultMaxBodyBytes* = 8_000_000   ## one JSON reply; answers are paged

type
  HttpOutcome* = object
    ok*: bool          ## the request completed (any HTTP status)
    status*: int       ## 0 when no HTTP reply was received
    body*: string
    error*: string     ## transport error when ok is false (curl's message)
    truncated*: bool   ## the body exceeded maxBodyBytes

proc httpRequire*(verb, url: string,
                  headers: seq[(string, string)] = @[],
                  body = "", timeoutMs = 30_000,
                  maxRedirects = 5,
                  maxBodyBytes = defaultMaxBodyBytes,
                  contentType = ""): HttpOutcome =
  ## One HTTP request through `curl`, pumping the component while it waits.
  ##
  ## `method` is GET/POST/PUT/PATCH/DELETE/HEAD. Redirects follow up to
  ## `maxRedirects` (0 = none: a redirect is reported as its 3xx status).
  ## Never raises for a transport failure — check `ok`.
  if findExe("curl").len == 0:
    result.error = "curl is not installed — it is a Niffler runtime dependency (make setup)"
    return
  let dir = createTempDir("niffler-http-", "")
  defer:
    try: removeDir(dir)
    except CatchableError: discard
  let bodyPath = dir / "body"
  let inputPath = dir / "input"
  var args = @["--disable", "--silent", "--show-error", "--globoff",
               "--proto", "=http,https",
               "--max-time", $(max(1, (timeoutMs + 999) div 1000)),
               "--connect-timeout", $(max(1, (timeoutMs + 999) div 1000)),
               "--output", bodyPath,
               "--write-out", "%{http_code}"]
  if maxRedirects <= 0:
    args.add "--max-redirs"; args.add "0"
  else:
    args.add "--location"
    args.add "--max-redirs"; args.add $maxRedirects
  if maxBodyBytes > 0:
    args.add "--max-filesize"; args.add $maxBodyBytes
  let m = verb.toUpperAscii()
  if m == "HEAD":
    args.add "--head"
  else:
    args.add ["--request", m]
  if body.len > 0:
    writeFile(inputPath, body)
    args.add ["--data-binary", "@" & inputPath]
  if contentType.len > 0:
    args.add ["--header", "Content-Type: " & contentType]
  for (k, v) in headers:
    args.add ["--header", k & ": " & v]
  args.add ["--", url]
  let (code, output) = runArgv("curl", args, timeoutMs + 1000)
  if code != 0:
    result.ok = false
    result.status = 0
    let snippet = output.strip()
    result.error = "curl exit " & $code & ": " &
      snippet[0 ..< min(snippet.len, 300)]
    return
  var status = 0
  try: status = parseInt(output.strip())
  except ValueError: status = 0
  result.ok = status > 0
  result.status = status
  if status <= 0:
    result.error = "no HTTP status from curl"
    return
  if fileExists(bodyPath):
    result.body = readFile(bodyPath)
    if maxBodyBytes > 0 and result.body.len > maxBodyBytes:
      result.body.setLen(maxBodyBytes)
      result.truncated = true

proc httpGetJson*(url: string, timeoutMs = 30_000,
                  headers: seq[(string, string)] = @[],
                  maxRedirects = 5): HttpOutcome =
  ## httpRequire with the GitHub-style JSON Accept header defaulted in.
  var hs = headers
  if hs.len == 0:
    hs = @[("Accept", "application/vnd.github+json")]
  httpRequire("GET", url, hs, timeoutMs = timeoutMs,
              maxRedirects = maxRedirects)
