# SwiftHTTPService

A small, safe kit for serving a JSON API over HTTP/1.1 and TLS.

**Status:** 2.0.1 (2026-12-18; builds against swift-http-types 1.9.0, which added its own `HTTPVersion`; no API change), previously 2.0.0 (2026-12-08; SwiftTLSKit 2.0.0: a TLS server offers X25519MLKEM768 and secp384r1 only unless it names another list, which can refuse a client 1.2.0 served; no source change is needed to move, see "Which TLS clients can connect"), previously 1.2.0 (2026-11-30; adds `RefusalHooks.connection`) and 1.1.0 (2026-11-23), ~~private~~ (the GitHub repository is public, checked 2026-11-23), feature complete for the workspace's hand-rolled servers; the API was frozen for the 1.0 line, 2.0.0 removes and reshapes none of it,
and the package follows semantic versioning. How it got here (the API audit, an independent review, a multi-day soak, the beta in the consumers) is
in `SwiftHTTPService-project/master_plan.md`. The core (request, response, problem, middleware, router, conditional requests, health route,
validated configuration, forms, cookies, redirects, streaming) and the transport (HTTP/1.1, and HTTP/2 over TLS, with
trusted proxies, the PROXY protocol, refusal hooks and TLS reload) exist and are tested. `dashboard-server` has served on it
since 2026-10-28 (a production host). a push-notification service and a host application have been migrated onto it (merged 2026-10-29; their deploys
are the owner's, per each repository's runbook). macOS 14 or newer is what is run in production; Linux (Swift 6.2) builds and passes the full test suite in CI, run serially (see Continuous integration).
Design: `SwiftHTTPService-project/plans/proposals/DesignProposal_SwiftHTTPService.md`.

## What it is

- `Request`: a parsed request. The target is parsed strictly and once: origin-form only, split into segments
  before percent-decoding, and anything ambiguous (dot segments, empty segments, a fragment, a bad escape, a
  decoded NUL) is refused rather than normalised.
- `Response`, `Problem`: JSON with sorted keys (so bytes are stable), and RFC 9457 problems with a stable
  `code`. Two problems built from the same inputs are the same bytes.
- `Handler`, `Middleware`, `wrap(_:with:)`: a request becomes a response; middleware wrap handlers.
- `Router`: `/a/{name}/b` patterns, whole-segment matching, no regexes or wildcards. A literal beats a
  parameter, leftmost first, whatever the registration order. Duplicate shapes and malformed patterns are
  refused at registration. `404` and `405` (with `Allow`) are problem details and can be replaced so a server
  can make its refusals indistinguishable. `HEAD` is served by `GET`.
- `EntityTag`, `Conditional`: `If-None-Match` as RFC 9110 defines it (weak comparison, `*`, lists); a value
  that does not parse matches nothing, so the answer is a full response and never a wrong `304`.
- `Router.addHealth()`: `GET /health` with a constant body that reveals nothing.
- `requestID(...)`: an id on every request and response. An id the caller offers is used only if it is 1 to 64
  characters of `A-Z a-z 0-9 . _ -`; otherwise a generated one replaces it, whole.
- `accessLog(sink:)`: an `AccessLogEntry` per request (method, path without its query, status, bytes, duration,
  id, peer) and a one-line `key=value` form in which no value can end its field or start another line. The
  query, headers and body are never recorded.
- `Response.html/.text/.javascript/.css/.png`: the type (with a charset for text) and `nosniff`. `Response.redirect`: a
  path-absolute reference or a named origin matched whole, so a redirect built from input is never an open redirect.
  `Cookie`: validated against RFC 6265, `Secure`, `HttpOnly` and `SameSite=Lax` by default, and the `__Host-` and
  `__Secure-` rules enforced; `Request.cookies` reads leniently and never throws.
- `Request.form()`: `application/x-www-form-urlencoded`, strictly (a `%` needs two hex digits, a raw space or control
  byte is refused, bounded fields, duplicates kept in order).
- `Request.httpVersion` and `Request.peerAddress`: which version carried a request, and the socket's peer when a
  trusted proxy reported a different client in `remoteAddress`.
- `Response.streaming(status:headers:produce:)` and `Response.eventStream`: a body written while it is sent, with
  backpressure, and server-sent events written strictly (a name, id or comment with a line break is refused).
- `Router.add(..., maximumBodyBytes:, middleware:)`: a body bound and layers for one route.
- `RateLimiter`, `rateLimit(_:key:)`: a per-client limit (GCRA, integer nanoseconds, one number per client) with
  a bounded table, `429` as a problem with `Retry-After`. Behind a proxy, key on what the proxy reports.
  Order, outermost first: access log, request id, rate limiter, the rest.
- `RateLimiterGroup`, `RateBudget`, `RateClaim`: one request against **several budgets, all or nothing** (see below).
- `allowedHosts(_:)`: `421 Misdirected Request` unless `Host` (`:authority` over HTTP/2), port included, is on a list of
  exact, ASCII-case-insensitive `host` or `host:port` entries. It is the defence against DNS rebinding **on a loopback bind**;
  on a public bind the TLS name plus a `Host` check is the caller's decision. An empty list or a malformed entry throws.
- `cors(allowedOrigins:allowedMethods:allowedHeaders:)`: strict CORS. Entries are serialized origins compared byte for byte
  (`*`, `null`, paths and uppercase schemes are refused at construction); an origin not listed is `403`; a listed one is echoed
  (never a wildcard) on the response, streaming included, with `Vary: Origin`; a preflight is answered `204` by the middleware
  without calling the handler. Put it **before authentication** and after `allowedHosts`.

## The transport (`SwiftHTTPServiceNIO`)

```swift
let configuration = try ServiceConfiguration(port: 8443, tls: TLSFiles(certificateChainPath: "...", privateKeyPath: "..."))
let server = HTTPServer(configuration: configuration) { request in try .json(["hello": "world"]) }
let address = try await server.start()      // the port actually bound (port 0 asks the system for one)
await server.shutdown()                     // graceful: drains, then closes after the grace period
```

HTTP/1.1 over TCP, and over TLS (1.2 or newer) HTTP/2 as well, picked by ALPN (`ServiceConfiguration.protocols`
narrows it to HTTP/1.1; plaintext is always HTTP/1.1, with no `h2c`).

**Which TLS clients can connect.** Unless told otherwise the server agrees to two key-exchange groups and no others:
the post-quantum hybrid X25519MLKEM768, then secp384r1 (SwiftTLSKit's default, taken as it stands). **A client that
offers neither cannot connect, and nor can any TLS 1.2 client without secp384r1**; each is refused in the handshake, and
`RefusalHooks.connection` counts it as `tlsHandshakeFailed`. Through 1.2.0 such a client connected. A server with a
recorded need to serve one names the list where it is built, beside a comment saying which client:
`HTTPServer(configuration:router:keyExchangeGroups: .libraryDefault)` (or the `handler:` form), which is the TLS
library's own list, x25519 and secp256r1 included. `server.keyExchangeGroups` is what a start-up log prints. Under
TLS 1.2 the list is not the whole of it: a TLS 1.2 client without secp384r1 also needs the certificate to be on a
curve it offers. Measured on one machine on 2026-12-08 (macOS 27.2): URLSession, a default SwiftTLSKit client and a
swift-nio-ssl client with only secp384r1 connect to the default server, the first two on the hybrid; URLSession does
not report the group, which was read from the wire. Browsers, curl, other OS versions and third-party clients were
not tried: see the changelog for the table.

`ServiceConfiguration` holds the
certificate and key as **paths**; the identity is loaded, judged and reloaded by the owner's **SwiftTLSKit**:
a missing or unreadable file, a key others can read, a key that does not match, an empty or invalid chain
and an expired leaf each stop `start()` with `HTTPServerError.tlsIdentity(...)` carrying SwiftTLSKit's typed
error (it names the path, never the contents), and the server can be started again once they are fixed.
`server.reloadTLS()` takes a renewed certificate without a restart (new connections get it, open ones are
untouched; unfit files leave the old identity serving and say so). To reload on a signal or a timer, run
`server.reloadTLS(onEach: TLSReloadTrigger.hangup(), mode: .always, report: ...)` (or
`TLSReloadTrigger.every(...)` with `.ifChanged`) in a task; it survives a restart of the server. **Plaintext is for loopback**: the host
defaults to `127.0.0.1`, and a host SwiftTLSKit's `BindExposure` calls exposed (`0.0.0.0`, a name, a LAN
address) with no TLS identity is `HTTPServerError.exposedPlaintext`. Every limit in `Limits` is enforced, and
none is clamped; a value out of range makes `ServiceConfiguration` throw an error that names the field and
not the value.

| Limit | Default | Range | What happens when it is hit |
|---|---|---|---|
| `maximumHeaderBytes` | 16 KiB | 1 KiB to 1 MiB | `431`, close. Counted as the bytes arrive, request line included |
| `maximumHeaderCount` | 100 | 1 to 1000 | `431`, close |
| `maximumBodyBytes` | 1 MiB | 0 to 64 MiB | `413`, close. Checked against `Content-Length` before any body is read |
| `headerReadTimeout` | 10 s | up to 1 h | `408`, close. A deadline on the whole head from its first byte, so dripping bytes does not extend it |
| `bodyReadTimeout` | 30 s | up to 1 h | `408`, close |
| `idleTimeout` | 60 s | up to 1 h | between requests: close, nothing written. On a new connection that has sent nothing: `408`, close |
| `maximumConnections` | 256 | 1 to 100,000 | plaintext: `503` with `Retry-After`, close, without reading the request (at most 32 such refusals at once, each for at most 2 s; one past that is closed with nothing written). TLS: the same after the handshake, in HTTP/1.1 or as the first stream of an h2 connection (at most 8 at once). With the PROXY protocol over TLS: closed, nothing written |
| `busyRetryAfter` | 1 s | above 0, up to 1 h | the `Retry-After` of that `503`, rounded up to whole seconds |
| `shutdownGrace` | 10 s | 0 to 10 min | whatever is still open when it ends is closed |
| `maximumConcurrentStreams` | 100 | 1 to 1000 | HTTP/2 only. Advertised in SETTINGS and enforced; a stream past it is refused |
| `maximumStreamDuration` | 1 h | up to a day | a streaming response is cut off, whether its producer is writing or idle, and the producer is cancelled |
| `maximumStreamBytes` | 1 GiB | 1 to 1 TiB | the write that passes it is refused (`StreamError.byteLimit`) and the stream ends |
| `streamWriteTimeout` | 30 s | up to 1 h | one write that cannot finish (the peer does not read) ends the stream |

**Refused as ambiguous (`400`, close):** a `Content-Length` with a `Transfer-Encoding`; a duplicate, signed,
hexadecimal, listed or non-numeric `Content-Length`; any `Transfer-Encoding` other than exactly `chunked` (and
any on HTTP/1.0); a missing or duplicate `Host` on HTTP/1.1; a header value with CR, LF or NUL; folded lines and
bare line feeds (by NIO's parser); a target that is not strict origin-form (by the core's `Request`). A refusal
is a fixed `application/problem+json` body that never repeats anything the peer sent.

**Behind a proxy:** `ServiceConfiguration(trustedProxies:forwarding:)` names the proxies whose word is believed
(CIDR blocks, nothing trusted by default; the block of every address is refused) and how they speak:
`.xForwardedFor`, read from the right (the first address that is not itself a trusted proxy is the client), or
`.proxyProtocol` (version 1 or 2, read before TLS: required from a trusted peer, refused from anyone else who
begins with one). Forwarded information is believed only from a trusted peer. `ServiceConfiguration(connectionReuse:)`
can ask for `.closeAfterResponse`, for clients that cannot reuse a connection. `HTTPServer(refusals:)` gives the
transport's own refusals a body of the server's choosing (the status stays the transport's), and a record of each one (who
asked and, when it was read, the request line, escaped and cut short) for the log, and `RefusalHooks(connection:)` is told,
once per connection and with nothing the peer sent, of a TLS handshake that failed or a connection that closed before any
request was read, and
`HTTPServer(configuration:router:)` wires each route's own body bound to the transport.

**Not supported, on purpose:** pipelining (the first request is answered with `Connection: close` and the second
is never run), `Upgrade`, `h2c`, client trailers, server push and HTTP/2 priorities. **Not bounded here:** the time a handler takes. A handler that never
returns keeps its connection open until it returns, the peer leaves, or a shutdown's grace period ends.

## Response headers

Every response carries a small set of safe headers unless a handler set its own (`ResponseHeaderPolicy.secure`, applied where
every response is written, so refusals, errors and streams are covered too): `X-Content-Type-Options: nosniff`,
`Cache-Control: no-store`, `Referrer-Policy: no-referrer`, `X-Frame-Options: DENY`, a `Content-Security-Policy` of
`default-src 'none'; frame-ancestors 'none'` on JSON and empty responses only (never on a page), and, **only when the server
itself serves TLS**, `Strict-Transport-Security: max-age=604800`. HSTS is never inferred from a forwarded header. A handler's
own value for any of these wins. `ServiceConfiguration(responseHeaders:)` changes the policy (a longer HSTS, or
`.off`), and `ResponseHeaderPolicy.disabled(because:)` turns it all off by name, with a reason the server's owner is expected to
log from `HTTPServer.responseHeaderPolicy.optOutReason`. `ResponseHeaderPolicy.applying(to:overTLS:)` is the same logic as a pure
function for a server that does not use this transport. These headers harden browsers; they do nothing against a client that is not one.

## Dependencies

The core needs `swift-http-types` and nothing else. The transport adds Apple's `swift-nio` and
`swift-nio-extras` (for `ServerQuiescingHelper`, which does the graceful shutdown), `swift-nio-http2` and the owner's
**SwiftTLSKit** (`2.0.0`, by URL, up to the next minor; ~~private~~, the repository is public, checked 2026-11-23), of the transport target only. Its swift-crypto minimum is 5.1.2, which is therefore this package's. A package that names both this kit and SwiftTLSKit moves the two requirements together. `swift-nio-ssl` is named in the manifest for the tests alone.
Resolving `swift-nio-extras` also resolves its own dependencies, one of which, `swift-service-lifecycle`, is
the Swift Server Workgroup's and not Apple's; nothing in this package links it.

## Develop

```bash
./scripts/bootstrap.sh      # once per clone: enables the git hooks
swift test
quality-gate
```

## Continuous integration

`.github/workflows/ci.yml` builds and tests on Linux (a `swift:6.2` container) and on macOS. Since 2026-11-10 both
jobs run and pass. Linux runs the tests serially (`--no-parallel`): the suite's timing tests use 300 ms limits over real sockets, and on a
two-core runner in parallel they measure the runner's load. The Linux job also runs the PROXY protocol check against the
distribution's HAProxy (2.8). The first Linux run found two defects (a refused client that was still sending could lose its
answer to a reset; `SIGHUP` was not delivered), both fixed in the 0.8.1 changes. The one ~~private~~ dependency that CI reaches by SSH, SwiftTLSKit (an SSH URL in `Package.swift`; the repository is now public, so whether the key is still needed is not verified here and the workflow is unchanged), needed a read-only
**deploy key** on that repository and its private half as the Actions secret `SWIFTTLSKIT_DEPLOY_KEY` on this one; the
steps are in the workflow's header comment. Pull requests from forks have no secrets and cannot resolve it.

## Licence

Proprietary. See `LICENSE`.

## Several budgets at once

A request that must pass a per-client budget and a per-address budget should spend neither when either refuses.
`RateLimiterGroup` holds the budgets in one actor and checks every claim before it writes any, so a refusal costs nothing
and `Retry-After` is the longest wait among the budgets that refused:

```swift
let group = try RateLimiterGroup([
    RateBudget(RateLimit(requests: 2, per: .seconds(1), burst: 120)),   // budget 0: per app key
    RateBudget(RateLimit(requests: 30, per: .seconds(60))),             // budget 1: per address bucket
])
switch try await group.admit([RateClaim(budget: 0, key: appKey), RateClaim(budget: 1, key: bucket)]) {
case .allowed: break                                                    // both were spent
case .limited(let wait, let refusedBy): break                           // neither was; `refusedBy` says which refused
}
```

Each budget's table is bounded by its own `maximumKeys`. Keys that are not real (an unrecognised app key) should be mapped
by the caller to one fixed key before claiming, so they share one slot and one budget and cannot spend a real key's.
The clock is injectable: `now:` (synchronous) or `clock:` (asynchronous).
