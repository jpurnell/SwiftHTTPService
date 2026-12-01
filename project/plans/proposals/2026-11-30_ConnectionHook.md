# Connection hook: failed TLS handshakes and connections closed early

Status: proposed and implemented on `feat/connection-hook`. Additive; implies a minor version bump.

## Purpose

`RefusalHooks` shows a server the refusals the transport makes after a request line was read. Two
connection-level events are invisible to it, and a server that keeps a request log with a `connection` kind
(the owner's remote door, `accessd`) wants to count them:

1. **A TLS handshake that failed**: junk on the TLS port, an untrusted or missing certificate, the wrong
   protocol, an ALPN mismatch, or a close or reset before the handshake finished (including `HandshakeDeadline`).
2. **A connection that closed early**: it was established (plaintext accepted, or TLS handshake completed) and
   ended before any request was read, as a port scanner or a connect-and-drop client does.

## Types

```swift
public enum ConnectionEvent: Sendable, Hashable, CaseIterable, CustomStringConvertible {
    case tlsHandshakeFailed   // "tls_handshake_failed"
    case closedEarly          // "closed_early"
}
public struct ConnectionRecord: Sendable, Hashable {
    public let kind: ConnectionEvent
    public let peerAddress: String?
    public let remoteAddress: String?
    public let httpVersion: HTTPProtocolVersion?
}
// RefusalHooks gains, as its LAST init parameter, defaulting to nil:
public let connection: (@Sendable (ConnectionRecord) -> Void)?
```

Called at most once per connection, on its event loop, quickly, never throwing. `peerAddress` and
`remoteAddress` follow the rules of `RefusalRecord` (socket peer; the client a PROXY header named, else the peer).
`httpVersion` is the version TLS negotiated when the handshake completed (`h2` -> HTTP/2, otherwise HTTP/1.1),
and nil when no handshake completed or the connection is plaintext.

## How

A small handler (`ConnectionWatch`) goes right after the TLS handler (first, for plaintext). It records
`TLSUserEvent.handshakeCompleted`, and on `channelInactive` emits once if no request was seen. "A request was
seen" is told to it through the connection's existing shared `ConnectionIdentity`: `ConnectionHandler` (HTTP/1.1)
and `StreamHandler` (HTTP/2) mark it when a request head arrives and when they refuse, so a connection that
completed a request, or was refused for one, emits nothing, for both versions and any PROXY-protocol ordering.
The busy-refusal pipelines do not install it: a `busy` connection emits nothing here. Hooks run in
`channelInactive`, which fires for a clean close, a reset and an error alike, so the order of `errorCaught` and
`channelInactive` does not matter.

## Not in scope

No new refusals or wire behavior; no per-reason failure codes (the kind is all a server is told); no
counting of busy connections here; no change to existing hooks or their call sites.

## Privacy

A record carries the kind and two addresses. No bytes, no error text, no SNI, no certificate, nothing the peer
sent. The error that ended the connection is not inspected.

## Tests

Real sockets (`RawClient`, `H2Client`, `TestTLS`), no mocks, in `ConnectionHookTests`: garbage to the TLS port;
connect-and-close on the TLS port; TLS client with a protocol the server did not offer; plaintext connect-and-close;
a completed TLS connection that then closes without a request; a completed HTTP/1.1 request; a completed HTTP/2
request; a refused request (HTTP/1.1 and HTTP/2); an idle keep-alive close after a request; exactly-once;
record contents; and the unchanged defaults (`RefusalHooks()` has no `connection`).
