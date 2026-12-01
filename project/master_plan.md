# SwiftHTTPService Master Plan

**Purpose:** Source of truth for project vision, architecture, and goals.

---

## Project Overview

### Mission
A small, safe kit for serving a JSON API over HTTP/1.1 and TLS: routing, middleware, problem details,
conditional requests, validated configuration and a bounded transport. It closes the Stack Map's
`http-service` gap. The design is `project/plans/proposals/DesignProposal_SwiftHTTPService.md`.

### Target Users
- `ijs-dashboard-server` (first consumer): 19 routes, bearer auth, ETag/304, problem+json, TLS, graceful shutdown.
- Later servers, so they are routes and handlers and not sockets.

### Key Differentiators
- The core has no NIO: routing and middleware are pure and tested without a network.
- Apple-vended dependencies only (`swift-http-types`; the transport adds `swift-nio` and `swift-nio-ssl`).
- Strict by default: an ambiguous request target is refused, not normalised; a configuration that
  contradicts itself refuses to start; an error's text is never sent to a client.

---

## Architecture

### Technology Stack
- **Language:** Swift 6.2+ (manifest 6.2 on purpose)
- **Build System:** Swift Package Manager, macOS 14. Nothing Apple-only; Linux builds and passes the suite in CI (2026-11-10), serially.
- **Testing:** Swift Testing
- **Concurrency:** Swift 6 strict concurrency throughout
- **Dependencies:** `swift-http-types` (core); the transport adds `swift-nio`, `swift-nio-ssl` and `swift-nio-extras`.

### Module Structure

```
Sources/SwiftHTTPService/            the core, no NIO
├── Request.swift                    strict target parsing, path segments, query
├── Context.swift                    typed values middleware attach
├── Response.swift                   json, empty, notModified, problem
├── Problem.swift                    RFC 9457
├── Middleware.swift                 Handler, Middleware, wrap(_:with:)
├── Router.swift                     patterns, specificity, 404/405, HEAD
├── Conditional.swift                EntityTag, If-None-Match, 304
├── Health.swift                     Router.addHealth()
└── ServiceConfiguration.swift       validated configuration and Limits
Sources/SwiftHTTPServiceNIO/         the transport: HTTPServer, HeadGuard, ConnectionHandler, PipelineBuilder, ConnectionRegistry
```

---

## Current Status

### What's Working
- [x] `RefusalHooks.connection` (unreleased, implies 1.2.0): failed TLS handshakes and connections closed before any request, once per connection, nothing the peer sent in the record; 14 tests over real sockets. Design: `project/plans/proposals/2026-11-30_ConnectionHook.md`. Added at the request of a consumer (the owner's remote door) rather than from this plan's roadmap.
- [x] Package scaffold, guidelines vendored, design proposal written.
- [x] `Request`: strict origin-form parsing (22 refused targets), segments split before decoding, query.
- [x] `Context`, `Response`, `Problem`, `Handler`, `Middleware`, `wrap`. 33 tests; hand mutations caught.
- [x] `RateLimiterGroup` (0.8.0): several rate budgets checked all or nothing in one actor; 18 tests, atomicity mutation caught.

### Transport (~~branch `transport`~~ merged into `main`, `20ab1b8`, 2026-10-27)
- [x] `ServiceConfiguration`, `Limits`, `TLSFiles`: validated, nothing clamped, errors never carry a value.
- [x] `SwiftHTTPServiceNIO`: `HTTPServer` (start, reload, graceful shutdown), every limit enforced,
  request-smuggling hygiene, fixed refusals, connection cap, real timers. 91 tests; hand mutations of every
  limit and rule, the survivors turned into tests or the redundant code removed.
- [x] TLS is the owner's SwiftTLSKit (URL dependency, now pinned exactly to `1.0.0-beta.1`, transport target only; was `.upToNextMinor(from: "0.2.1")`): typed
  identity errors, reload without a restart, `BindExposure` refusing exposed plaintext.
- [x] Evaluated `swift-nio-extras`: adopted `ServerQuiescingHelper`; not `NIOHTTPTypesHTTP1` (it rewrites
  absolute-form targets and consumes `Host`) and not `NIOCertificateReloading` (links a non-Apple package;
  SwiftTLSKit does reload). Reasons are in `CHANGELOG.md` and pinned by tests.
- [x] ~~A reload trigger (SIGHUP or a timer) is the executable's: `reloadTLS()` is the hook.~~ Shipped in 0.3.0 as
  `TLSReloadTrigger` and `HTTPServer.reloadTLS(onEach:)`, though the plan had left it to the executable: every
  executable would have written the same two.
- [x] ~~`../SwiftTLSKit` is a sibling path dependency~~ now a URL dependency, pinned to `0.2.1` (no new SwiftTLSKit tag was needed).
- [x] ~~HTTP/2, only if a consumer needs it.~~ Done 2026-10-28 at the owner's request, before any consumer asked: it shipped
  despite the stated bar. `DesignProposal_HTTP2.md`; 137 transport tests; 27 hand mutations, all caught or removed.

- [x] 0.5.0 (2026-10-30): idle-handler cancellation proved by real-socket tests (no transport change), `allowedHosts`, `cors`.
  196 core and 268 transport tests; 48 hand mutants of the new code.

- [x] 0.6.0 (2026-10-30): the regression SwiftMoE found (a connection past the cap is answered `503` with `Retry-After` in
  plaintext, bounded; closed before the handshake over TLS), `408` for a silent first connection, `505` for another HTTP major
  version, the RFC 9110 phrases for 413/416/422, and the public API audit (`connections` renamed `connectionReuse`, with a
  one-release shim). `DesignProposal_0.6.0.md`.

### What's Next
- [x] `Router`, `Conditional`, `Router.addHealth()`: 66 tests, mutations caught.
- [x] `ServiceConfiguration` and the transport: HTTP/1.1, limits, timeouts, connection cap, graceful shutdown, TLS through SwiftTLSKit.
- [x] ~~Rate limiter, request id, access log middleware.~~ Shipped in 0.3.0: `DesignProposal_Middleware.md`; 27 mutations.
- [x] **Order (owner, 2026-10-28):** v0.1.0 is a milestone, not the finish. Get the kit feature complete first, then
  migrate the services that can use it. Feature complete as of 0.3.0 (HTTP/2, the middleware, reload
  triggers, the shutdown fix); a consumer's findings then added the 0.4.0 items under "Next release" below, which
  come before migration. Migration's own decisions (below) are the owner's.
- [ ] Migrate the other hand-rolled servers (SwiftPushHub and FleetWatch merged to `main` 2026-10-29, deploys pending the owner's runbooks; VaultMCP not started; SwiftMCPServer: see the adoption status under "Deferred on purpose" below), after the 0.4.0 items below, and once the kit has served real traffic: `project/plans/proposals/MigrationPlan_HandRolledServers.md`.
  **Gate A was waived by the owner on 2026-10-29** (the dashboard server moved to 0.4.0 on Teletran 2 that day; one consumer
  on one golden path is too weak a soak to wait for): each migration carries its own recorded-exchange replay, a run beside
  the old server and a rollback binary instead. SwiftPushHub, first in line, turned out to be live (v1.0.1, running), not
  "nothing runs yet" as the plan assumed; see the migration plan section 4.1.
  **Real traffic began 2026-10-28:** `ijs-dashboard-server`, deployed on Teletran 2 (port 9140), runs on this kit. The
  plan's decisions are all still open: D1 (how long it must run cleanly before anything migrates, so the clock
  has started but its length is not set), D2 (streaming responses), D3 (tail wildcards) and D4 (whether FleetWatch
  migrates at all).
- [x] ~~**A release.**~~ `v0.1.0` tagged 2026-10-28. `ijs-dashboard-server` still names the package by path (`../SwiftHTTPService`); moving it to the tag is its own change.
- [x] ~~The test run prints "Cannot schedule tasks on an EventLoop that has already shut down".~~ Fixed in 0.3.0: three causes,
  two of them real shutdown bugs (see the CHANGELOG), and a test that watches standard error.
- [x] A GitHub remote: `jpurnell/SwiftHTTPService` (~~private~~ public, checked 2026-11-23).

---

## Quality Standards

### Code Quality
- All code follows `coding_rules.md`
- TDD: failing tests before implementation
- Documentation for all public APIs
- No warnings in build output
- Quality gate: 0 errors, 0 warnings before every commit

### Documentation Quality
- DocC comments for all public functions
- Usage examples in documentation
- Articles for complex topics

---

## Collaboration Principles

### AI as Sparring Partner, Not Oracle

AI proposes; the human interrogates. High AI confidence triggers harder questions, not faster acceptance.

- **Interrogate confident outputs.** When the AI states something with certainty, ask for the counterargument before accepting.
- **Demand counterarguments.** Before locking in an approach, require an explicit case for the strongest alternative.
- **Sit with discomfort.** Resist the pull to take the first plausible answer.

This principle is operationalized in the **Adversarial Review** step of `design_proposal.md`.

---

## Roadmap

### Phase 1: The core
- [x] Request, Context, Response, Problem, Middleware
- [x] Router, Conditional, health route
- [x] ServiceConfiguration (the box had been left open after it shipped)

### Phase 2: The transport
- [x] HTTP/1.1, limits, graceful shutdown, then TLS (merged 2026-10-27; in service under `ijs-dashboard-server`
  from 2026-10-28)

### Phase 3: Release
- [x] ~~0.1.0: SwiftTLSKit by URL, then the tag, then `ijs-dashboard-server` names it by version~~ Done 2026-10-28 (v0.1.0); the dashboard server has named the kit by tag since v0.4.0.

### Released: 0.4.0 (2026-10-29), before migration begins
Scope widened by the owner's migration decisions (2026-10-29: D2 streaming, D4 full FleetWatch migration): see
`DesignProposal_0.4.0.md`, which is also the build order. The list below is the consumer's findings; the proposal
adds the gaps D4 turns into requirements (forms, assets, redirects and cookies, close-after-response mode).
Candidates from a consumer's findings (a worker building on the kit, relayed by the owner 2026-10-29). The owner's
decision (2026-10-29): these go into a 0.3.1 or a 0.4.0 before migration starts. They add public API, and before 1.0
this package signals a source break with the minor version, so the working assumption is 0.4.0. Each wants a design
note before code.
- [x] ~~`Request` has no HTTP version~~, so a handler cannot tell which one carried it. The design said a handler should
  not need to, and it may still not; the question is what a consumer needed it for.
- [x] ~~Trusted proxy and the PROXY protocol~~. `remoteAddress` is the socket address only, so behind a proxy every
  client is the proxy: the rate limiter's default key (documented), and the access log's `remote`. Needs a decision
  on whom to trust, which is a security decision before it is a feature.
- [x] ~~A transport refusal hook~~: the transport's own refusals (`400`, `408`, `413`, `431`) are fixed bodies, and a
  server that wants them in its own shape or counted has no way in. Also the means to make them indistinguishable
  from the server's other refusals, as the `404`/`405` replacement already allows.
- [x] ~~Response streaming.~~ This is migration decision D2.
- [x] ~~Per-route limits~~ (a larger body bound for one upload route, a tighter rate for a login route).
- **All of the above, and the gaps migration decision D4 turned into requirements (forms, assets, redirects and cookies,
  close-after-response), shipped in 0.4.0 on 2026-10-29.** Migration began the same day: Gate A was waived by the owner, and
  0.4.1 (refusal records, a shared SIGHUP source) came out of the SwiftPushHub migration. See "Toward 1.0.0" below.
- Already answered by 0.3.0: the shutdown error (fixed), and an unlogged failed reload (`reloadTLS(onEach:report:)`
  hands the caller every outcome, `.failed` included, with `suggestedLogLevel`).

- ~~HTTP/2, only if a consumer needs it.~~ Shipped ahead of any consumer (2026-10-28); see Current Status.

### Released: 0.5.0 (2026-10-30), for the SwiftMoE migration
Asked for by `DesignProposal_HTTPServerOnSwiftHTTPService.md` (SwiftMoE's repository), which is the first consumer to need
the kit to cancel idle work and to guard a loopback bind. All three items shipped together.
- [x] **K4 / spike S1: an idle handler is cancelled promptly when the client leaves.** Proved, not assumed: 7 real-socket tests
  (HTTP/1.1 keep-alive, `.closeAfterResponse`, a half-close, an idle streaming producer; HTTP/2 stream reset, connection
  close, an idle producer), all green on the 0.4.1 transport, so **no transport change**; deleting the `inFlight?.cancel()`
  in either `channelInactive` turns five of them red.
- [x] **K1 `allowedHosts(_:)`** (`421 misdirected_request`), the rule SwiftPushHub hand-wrote, for a loopback bind.
- [x] **K2 `cors(allowedOrigins:allowedMethods:allowedHeaders:)`**, strict, the rule SwiftMoE has today.
- Naming: the brief called them `Middleware.allowedHosts` and `Middleware.cors`, but `Middleware` is a typealias of a function
  type and cannot hold static members; they are free functions like `requestID`, `accessLog` and `rateLimit`.

### Released: 0.6.0 (2026-10-30), the SwiftMoE regression, the other wire differences, the audit
- [x] **A connection past `maximumConnections` is told, not dropped** (owner priority; SwiftMoE's replay found the kit had lost the
  old server's `503` with `Retry-After`). Plaintext: `503` problem+json (`service_unavailable`), `Retry-After` from the new
  `Limits.busyRetryAfter`, written without reading the request, at most 32 such refusals at once and 2 s each. TLS (and so HTTP/2):
  closed before the handshake, decided on a measured ~7.5x CPU cost of the handshake against a plaintext refusal.
  New `TransportRefusal.busy`, through `RefusalHooks`.
- [x] A silent first connection gets `408`; `HTTP/2.0` in HTTP/1.1 framing gets `505`; `413` reads "Content Too Large".
  A body that stalls was already answered `408` (SwiftMoE's observation was of a peer that had gone).
- [x] The public API audit; see the 1.0.0 list.
- Not done in 0.6.0, recorded: the new `TransportRefusal` cases break an exhaustive `switch` (SwiftMoE has one); an h2 mini-server to answer
  `busy` after the TLS handshake. ~~The h2 mini-server~~ shipped in 0.7.0 at the owner's request, **against the 0.6.0 decision (A)**, with
  a tighter bound (8 slots) for the handshake's cost. The exhaustive `switch` stays a consumer-side `default`: it cannot be fixed in the kit.

### Released: 0.7.0 (2026-11-09), the shim removed, busy over TLS, the rig merged
- [x] `connections` shim removed (FleetWatch still names it). [x] `busy` over TLS, HTTP/1.1 and h2. [x] The rig: timeouts, fuzz, floods, soak,
  TLS reload under traffic, the PROXY protocol (emulated; HAProxy run afterwards, 2026-11-10: all checks passed), Linux CI workflow (run 2026-11-10; green on Linux and macOS from ee380fd).

### Released: 0.8.1 (2026-11-10), the first Linux CI run's fixes
- [x] A refusal could be lost to a reset when the client was still sending: output half-closed, bounded linger (`RefusalIsReadTests`). [x] `SIGHUP` delivered on Linux (self-pipe). [x] CI green on Linux and macOS; the PROXY protocol check passed against HAProxy 3.4.7 and 2.8, and runs in CI.

### Released: 0.8.0 (2026-11-09), atomic rate limiting
- [x] `RateLimiterGroup`: several budgets checked all or nothing, Retry-After the longest refusal, an async clock seam, bounded tables.
  `AtomicRateLimiting.md`. Additive; `RateLimiter` unchanged (its algorithm now lives in an internal `RateTable` both share).
  Lets SwiftDiagnosticsHub retire its own limiter; moving it, and the other portfolio limiters, is each consumer's change.

### Toward 1.0.0 (written 2026-10-29)
The code is feature complete; what is left is evidence and a promise not to break the API.
- [x] ~~Soak: SwiftPushHub and FleetWatch deployed on 0.4.1 for about a week, no transport fault~~ Owner confirmed both working well, 2026-11-09.
- [x] ~~Exercise the paths never run in anger~~ in 0.7.0 on loopback: HTTP/2, TLS reload under traffic, timeouts, a 60 s soak. ~~**Still unrun:** the PROXY protocol behind real HAProxy~~ (run 2026-11-10 against HAProxy 3.4.7: v1 and v2, IPv4 and IPv6, nothing leaking between connections, a header-less peer refused; now a CI step), and ~~**still unrun:** memory and descriptor growth over days (the soak was 60 s).~~ A multi-day soak was started Sat 2026-11-14 10:29 EST on Chromedome at `v1.0.0-beta.4` (`SOAK_SECONDS=248439`, due to end about 2026-11-17 07:30); **its result is not recorded** in this repository, its git log or the corpus (the session summary `project/summaries/2026-11-14_beta3-beta4-consumers-soak.md` lists it as open, with the log at `~/soak/soak.log` and `~/soak/footprint.csv` on that host). Do not read this as a pass. The summary records that the test's own resident figure is the peak (`ru_maxrss`) and misleading; judge by `footprint_MB`.
- [x] ~~Linux CI~~ run 2026-11-10 (deploy key in place): macOS and Linux green. Linux tests run serially; it found two real defects (a refusal lost to a reset for a client still sending; `SIGHUP` not delivered on Linux), fixed for 0.8.1. HAProxy check added to the Linux job and passed against 2.8 (CI) and 3.4.7 (local). **Still open:** timing-sensitive tests flake on the macOS runner about one run in three (each a test race, none a server defect so far); a second green run is the stability bar.
- [x] ~~Public API audit (`Limits`, `RefusalHooks`, `ResponseStream`, `TLSReloadTrigger`, `ServiceConfiguration`), then freeze.~~ Done in
  0.6.0 (moved there from 0.5.0, which was spent on the three items SwiftMoE needed): `DesignProposal_0.6.0.md` section 3 has the
  table. One rename (`connections` to `connectionReuse`) with a deprecated shim that **must be removed in the next minor or at
  1.0.0, whichever comes first**; the freeze itself waits on the soak and the outside review below.
- [x] ~~Fuzz the request-target, PROXY-header and form parsers; load-test the connection cap and the HTTP/2 flood defences.~~ 0.7.0: no defect found.
- [x] ~~An outside review of the trusted-proxy, `X-Forwarded-For`, redirect and cookie rules.~~ Done 2026-11-11 by a reviewer given only the code and no part in writing it (an AI reviewer, **not a human outside the project**; if a person's review is still wanted, it is open). No blocker. Fixed: more than 20 `X-Forwarded-For` entries attributed a client to the proxy; XFF addresses not canonical; cookie prefixes case-sensitive. The first beta left four as designed; beta.2 (2026-11-11) fixed them: ports and brackets in XFF are read, `origins` entries are validated (`RedirectError.origin`), empty `Domain` labels are refused, `Request.cookies(named:)` added for duplicate names.
- [x] ~~A week of the beta in the consumers~~ **Waived by the owner, 2026-11-23**, as it was for beta.4. Beta.5, the one behavior change since, had been in all
  four consumers since 2026-11-22 and checked from outside: SwiftPenTest's `HeadersChecker` passed against all four live services the same day. The
  `OAuthHTTP` proposal needs no kit API (read 2026-11-23), so nothing waits on the freeze.
- [x] **1.0.0 tagged 2026-11-23**, with no source change since beta.5; the API-freeze baseline in CI is `v1.0.0`.
- [x] Multi-day soak, run 2026-11-14 10:29 to 2026-11-17 07:30 on Chromedome at beta.4: 41.6 million sessions, 49,322 cycles. **The test failed its own
  assertion on a bad metric, and the result was not recorded until 2026-11-23:** it asserted growth of the peak resident size (`ru_maxrss`), which never
  falls (807%). The independent sampler (786 samples, every 5 minutes): footprint 17 MB at the start and 19 to 20 MB at the end, descriptors flat (23 after
  every drain, 55 to 104 in flight). The owner judged 3 MB over 69 hours not a concern. The soak now asserts the live heap (`ProcessMeter.heap()`); a
  5-minute local run showed it rise about 340 KiB in its first 15 cycles and then stay level, with over 100 MB of freed memory retained by the allocator
  (the reason resident size never looks flushed). Not re-run for 69 hours with the new meter.
- [x] ~~API audit and freeze~~ 2026-11-11: two transport-only symbols made `package`; documentation on every public declaration; enums and the SwiftTLSKit leak recorded as decisions in the 1.0.0-beta.1 changelog. **Before 1.0.0:** ~~SwiftTLSKit 1.0 (or this kit's own reload types)~~ done 2026-11-14 (SwiftTLSKit 1.0.0 tagged; this kit points at it), the multi-day soak, a week of the beta in the consumers, a green GitHub CI run (billing blocked beta.3's).
- [x] ~~After tagging the beta: add `swift package diagnose-api-breaking-changes v1.0.0-beta.2` to CI, so the freeze is enforced and not only declared.~~ Done in the macOS job (baseline in `API_BASELINE`); verified to pass against beta.2 and to flag the beta.1→beta.2 enum case.
- [x] Secure-by-default response headers (`project/plans/proposals/SecurityHeaders.md`, approved 2026-11-21): one policy applied in `ResponseRules.prepare`, HSTS only when the kit serves TLS itself. ~~An explicit TLS-upstream mode~~ dropped by the owner: no service is behind a terminator. A behavior change inside the beta, source-compatible (digester clean against beta.4). Shipped in 1.0.0-beta.5 (2026-11-21); consumers bump per the proposal's Staging order, Diagnostics Hub first. SwiftPenTest's `HeadersChecker` expectations are in the proposal's section 9.
- ~~Deferred on purpose: VaultMCP and SwiftMCPServer migrations~~, h2c, WebSockets. **Revisited 2026-11-22.** The SwiftMCPServer migration shipped as a plan despite the "not wholesale ... may never pay" verdict recorded in `MigrationPlan_HandRolledServers.md` section 4.4 (struck through there): `SwiftMCPServer/project/plans/proposals/AdoptSwiftHTTPService.md` adopts the kit's transport after streaming shipped (0.4.0), and the owner has decided to adopt. Status as reported by the adoption work on 2026-11-23 (not re-verified from this repository, except that SwiftMCPServer's `Package.swift` declares a `KitTransport` trait and its `main` log carries the K0b results and the K1+K2 commit): K0b spike done (go, with changes); K1 and K2 merged to SwiftMCPServer `main` behind the `KitTransport` SwiftPM trait; K3 in progress; nothing released; the default transport is unchanged. Gaps found in this kit by the spike (`Access-Control-Expose-Headers`, preflight `Access-Control-Max-Age`, a clean end at the duration cap) are recorded in that proposal's Appendix B.7 and not yet filed here. VaultMCP is still deferred, h2c and WebSockets too.

---

**Last Updated:** 2026-11-30 (1.2.0 released: the connection hook. Earlier that day: connection hook: Current Status, changelog and README reconciled. Before that: 2026-11-24 (doc reconciliation (Appendix A of SwiftMCPServer's adoption plan), rechecked against 1.1.0: SwiftMCPServer adoption recorded and the "deferred" line struck through; "private" struck where the repositories are public; README SwiftTLSKit pin and the Linux comment matched to evidence; an earlier draft's claim that the 2026-11-14 soak had no recorded result is withdrawn, since this plan records it. Before that: 2026-11-23 (1.1.0: SwiftTLSKit 1.1.0, hence swift-crypto 5.1.2 across the stack, by the owner's decision; no source change; the API-freeze baseline stays v1.0.0, so CI checks 1.1.0 against the stable release. Earlier: 2026-11-23 (1.0.0 tagged, no source change since beta.5: the consumer week waived, the 2026-11-14 soak recorded and its test now asserting the live heap, the OAuthHTTP proposal read for kit API and needing none; before that 2026-11-21 (1.0.0-beta.5: secure-by-default response headers, `ResponseHeaderPolicy`, proposal approved and its stale proxy text reconciled, the TLS-upstream mode dropped; before that 2026-11-14 (1.0.0-beta.4: SwiftTLSKit 1.0.0 stable, tests and freeze check clean; before that 2026-11-13, 1.0.0-beta.3: SwiftTLSKit pin moved to 1.0.0-beta.1, tests and freeze check clean; API-freeze CI step added; before that 2026-11-11, 1.0.0-beta.2: review nits closed, XFF ports and brackets read; before that 1.0.0-beta.1: API audit, independent rules review, plan and changelog reconciled; before that, 2026-11-10: Linux CI run and green, HAProxy run, README and workflow header no longer say untested/unrun, 0.8.1 fixes recorded; before that, 2026-11-09, reconciled for v0.8.0: atomic rate limiting, `RateLimiterGroup`, proposal and tests, README status, changelog links; Hub migration and other limiters are the consumers' work; before that, reconciled for v0.7.0: the shim removed, busy over TLS, the rig merged, the soak item ticked on the owner's word, Linux CI and HAProxy still unrun; before that, 2026-10-30, reconciled again for v0.6.0: the busy refusal, the wire differences and the API audit shipped, the audit item struck through, the shim's removal deadline recorded, README limits table; before that, v0.5.0 released: spike S1 proved idle cancellation with no transport change, `allowedHosts`, `cors`; the API-audit item moved to 0.6.0; README status; before that, 2026-10-29: v0.4.1 released; SwiftPushHub and FleetWatch migrations merged; the 0.1.0 and migration boxes updated; the road to 1.0.0 added; README status rewritten; earlier the same day, Gate A waived by the owner; SwiftPushHub found to be live, not unbuilt; `ijs-dashboard-server` deployed on v0.4.0; v0.4.0 released: streaming, trusted proxies and the PROXY protocol, refusal hooks, per-route limits, forms, typed responses, redirects and cookies, close-after-response, `Request.httpVersion`; the migration gaps are closed; migration decisions D1 to D4 made by the owner and recorded; 0.4.0 scope widened; a consumer's findings recorded under Future; v0.3.0: the middleware, reload triggers and the stopped-loop fix shipped, the roadmap items struck through, the kit feature complete; before that, 2026-10-28: v0.2.0 released with HTTP/2; HTTP/2 built and recorded: design, changelog, README, roadmap items struck through; v0.1.0 tagged; SwiftTLSKit path dependency became a URL pin at 0.2.1; roadmap ordered feature-complete before migration. Earlier that day, reconciled: the transport merged, Phase 1 and 2 boxes ticked, the first real
traffic (the deployed `ijs-dashboard-server`) and the migration plan's open decisions recorded, the missing release
added as Phase 3; README status and CHANGELOG link. Earlier, 2026-10-27: router, conditional requests and health
route added to the core))
