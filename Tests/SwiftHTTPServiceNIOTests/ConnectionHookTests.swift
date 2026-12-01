import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import SwiftHTTPService
import SwiftTLSKit
import Testing
@testable import SwiftHTTPServiceNIO

/// The connection hook tells a server about a TLS handshake that failed and a connection that closed before any
/// request was read, once each, and about nothing else. Every test uses real sockets.
@Suite("Connection hook", .serialized)
struct ConnectionHookTests {

    /// A server with the hook installed, and the records it was given.
    private struct Rig {
        let running: Running
        let records: NIOLockedValueBox<[ConnectionRecord]>
        var seen: [ConnectionRecord] { records.withLockedValue { $0 } }

        /// Waits for `count` records, up to `timeout`.
        func waitFor(_ count: Int, timeout: Duration = .seconds(5)) async throws {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline, seen.count < count { try await Task.sleep(for: .milliseconds(5)) }
        }

        /// Gives a connection that should emit nothing time to prove it, then returns what was seen.
        func settled() async throws -> [ConnectionRecord] {
            try await Task.sleep(for: .milliseconds(400))
            return seen
        }
    }

    private static func start(
        tls: TLSFiles? = nil, limits: Limits = Limits(), protocols: ServiceConfiguration.Protocols = .http1AndHTTP2
    ) async throws -> Rig {
        let records = NIOLockedValueBox<[ConnectionRecord]>([])
        let server = HTTPServer(
            configuration: try ServiceConfiguration(port: 0, tls: tls, limits: limits, protocols: protocols), handler: ok(),
            refusals: RefusalHooks(connection: { record in records.withLockedValue { $0.append(record) } }))
        let address = try await server.start()
        return Rig(running: Running(server: server, address: address), records: records)
    }

    // MARK: The types

    @Test("The kinds have stable codes, and RefusalHooks without the new parameter has no connection hook")
    func types() {
        #expect(ConnectionEvent.allCases.count == 2)
        #expect(ConnectionEvent.tlsHandshakeFailed.description == "tls_handshake_failed")
        #expect(ConnectionEvent.closedEarly.description == "closed_early")
        #expect(RefusalHooks().connection == nil)
        #expect(RefusalHooks(observe: { _ in }).connection == nil)
        let record = ConnectionRecord(kind: .closedEarly, peerAddress: "a", remoteAddress: "b", httpVersion: .http2)
        #expect(record == ConnectionRecord(kind: .closedEarly, peerAddress: "a", remoteAddress: "b", httpVersion: .http2))
    }

    // MARK: TLS handshakes that fail

    @Test("Garbage sent to the TLS port is a failed handshake, once, with the addresses and nothing else")
    func garbageToTLSPort() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(tls: material.files)
        try await withClientGroup { group in
            let client = try await RawClient.connect(to: rig.running.address, group: group)
            try await client.send("GET / HTTP/1.1\r\nHost: h\r\n\r\n")        // plaintext to a TLS port
            try await rig.waitFor(1)
            #expect(try await client.waitUntilClosed())
            await client.close()
        }
        let seen = try await rig.settled()
        await rig.running.server.shutdown()
        #expect(seen == [ConnectionRecord(kind: .tlsHandshakeFailed, peerAddress: "127.0.0.1", remoteAddress: "127.0.0.1", httpVersion: nil)])
    }

    @Test("Connecting to the TLS port and closing before the handshake is a failed handshake")
    func connectAndCloseOnTLSPort() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(tls: material.files)
        try await withClientGroup { group in
            let client = try await RawClient.connect(to: rig.running.address, group: group)
            await client.close()
        }
        try await rig.waitFor(1)
        let seen = try await rig.settled()
        await rig.running.server.shutdown()
        #expect(seen.map(\.kind) == [.tlsHandshakeFailed])
        #expect(seen.first?.httpVersion == nil)
    }

    @Test("A handshake that does not finish by the idle timeout is a failed handshake")
    func handshakeDeadline() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        var limits = Limits()
        limits.idleTimeout = .milliseconds(200)
        let rig = try await Self.start(tls: material.files, limits: limits)
        try await withClientGroup { group in
            let client = try await RawClient.connect(to: rig.running.address, group: group)      // says nothing
            try await rig.waitFor(1)
            #expect(try await client.waitUntilClosed())
            await client.close()
        }
        let seen = try await rig.settled()
        await rig.running.server.shutdown()
        #expect(seen.map(\.kind) == [.tlsHandshakeFailed])
    }

    // MARK: Connections that close early

    @Test("A plaintext connection that closes without a request is closed early, once")
    func plaintextConnectAndClose() async throws {
        let rig = try await Self.start()
        try await withClientGroup { group in
            let client = try await RawClient.connect(to: rig.running.address, group: group)
            await client.close()
        }
        try await rig.waitFor(1)
        let seen = try await rig.settled()
        await rig.running.server.shutdown()
        #expect(seen == [ConnectionRecord(kind: .closedEarly, peerAddress: "127.0.0.1", remoteAddress: "127.0.0.1", httpVersion: nil)])
    }

    @Test("A plaintext connection that sent part of a head and then left is closed early")
    func plaintextPartialHead() async throws {
        let rig = try await Self.start()
        try await withClientGroup { group in
            let client = try await RawClient.connect(to: rig.running.address, group: group)
            try await client.send("GET /x HTTP/1.1\r\nHo")
            await client.close()
        }
        try await rig.waitFor(1)
        let seen = try await rig.settled()
        await rig.running.server.shutdown()
        #expect(seen.map(\.kind) == [.closedEarly])
    }

    @Test("A TLS connection that completes its handshake and then closes is closed early, with the negotiated version")
    func tlsHandshakeThenClose() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(tls: material.files)
        try await withClientGroup { group in
            let h1 = try await RawClient.connect(to: rig.running.address, group: group, tls: try material.clientContext())
            #expect(h1.negotiatedProtocol == "http/1.1" || h1.negotiatedProtocol == nil)
            while !h1.handshakeCompleted { try await Task.sleep(for: .milliseconds(5)) }
            await h1.close()
            let h2 = try await H2Client.connect(
                to: rig.running.address, group: group, tls: try material.clientContext(applicationProtocols: ["h2"]))
            while h2.negotiatedProtocol == nil { try await Task.sleep(for: .milliseconds(5)) }
            await h2.close()
        }
        try await rig.waitFor(2)
        let seen = try await rig.settled()
        await rig.running.server.shutdown()
        #expect(seen.map(\.kind) == [.closedEarly, .closedEarly])
        #expect(Set(seen.map(\.httpVersion)) == [.http1_1, .http2])
    }

    @Test("A TLS record that opens a handshake and then turns to junk is a failed handshake")
    func malformedHello() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(tls: material.files)
        try await withClientGroup { group in
            let client = try await RawClient.connect(to: rig.running.address, group: group)
            // A handshake record header, a ClientHello type, and a body that is not one.
            try await client.channel.writeAndFlush(ByteBuffer(bytes: [0x16, 0x03, 0x01, 0x00, 0x10, 0x01] + [UInt8](repeating: 0xFF, count: 15))).get()
            try await rig.waitFor(1)
            #expect(try await client.waitUntilClosed())
            await client.close()
        }
        let seen = try await rig.settled()
        await rig.running.server.shutdown()
        #expect(seen.map(\.kind) == [.tlsHandshakeFailed])
        #expect(seen.first?.httpVersion == nil)
    }

    @Test("A client whose protocol list the server does not share is served as HTTP/1.1, so it is not an event")
    func unsharedProtocolIsServed() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(tls: material.files, protocols: .http1)
        try await withClientGroup { group in
            let client = try await RawClient.connect(
                to: rig.running.address, group: group, tls: try material.clientContext(applicationProtocols: ["h2"]))
            try await client.send("GET / HTTP/1.1\r\nHost: h\r\n\r\n")
            #expect(try await client.response()?.status == 200)
            await client.close()
        }
        let seen = try await rig.settled()
        await rig.running.server.shutdown()
        #expect(seen.isEmpty)
    }

    // MARK: Connections that completed a request emit nothing

    @Test("An HTTP/1.1 connection that completed requests, then closed, emits nothing: plaintext and TLS")
    func http1CompletedRequest() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let plain = try await Self.start()
        let secure = try await Self.start(tls: material.files)
        try await withClientGroup { group in
            for (rig, tls) in [(plain, nil), (secure, try material.clientContext())] as [(Rig, ClientTLSContext?)] {
                let client = try await RawClient.connect(to: rig.running.address, group: group, tls: tls)
                try await client.send("GET /x HTTP/1.1\r\nHost: h\r\n\r\n")
                #expect(try await client.response()?.status == 200)
                await client.close()                                                  // idle after one request
            }
        }
        let a = try await plain.settled()
        let b = try await secure.settled()
        await plain.running.server.shutdown()
        await secure.running.server.shutdown()
        #expect(a.isEmpty)
        #expect(b.isEmpty)
    }

    @Test("An HTTP/2 connection that completed a request, then closed, emits nothing")
    func http2CompletedRequest() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(tls: material.files)
        try await withClientGroup { group in
            let client = try await H2Client.connect(
                to: rig.running.address, group: group, tls: try material.clientContext(applicationProtocols: ["h2"]))
            let response = try await client.request("GET", "/x")
            #expect(response.status == 200)
            await client.close()
        }
        let seen = try await rig.settled()
        await rig.running.server.shutdown()
        #expect(seen.isEmpty)
    }

    @Test("A request the transport refused is a request: nothing here, over HTTP/1.1 and HTTP/2")
    func refusedRequests() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let plain = try await Self.start()
        let secure = try await Self.start(tls: material.files)
        try await withClientGroup { group in
            let client = try await RawClient.connect(to: plain.running.address, group: group)
            try await client.send("GET /x HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n")
            #expect(try await client.response()?.status == 400)
            await client.close()
            let tooBig = try await RawClient.connect(to: plain.running.address, group: group)
            try await tooBig.send("GET /x HTTP/1.1\r\nHost: h\r\nX-Big: \(String(repeating: "a", count: 70_000))\r\n\r\n")
            _ = try await tooBig.response()
            await tooBig.close()
            let h2 = try await H2Client.connect(
                to: secure.running.address, group: group, tls: try material.clientContext(applicationProtocols: ["h2"]), lenient: true)
            let refused = try await h2.request("GET", "/x", headers: [("host", "elsewhere")])
            #expect(refused.status == 400)
            await h2.close()
        }
        let a = try await plain.settled()
        let b = try await secure.settled()
        await plain.running.server.shutdown()
        await secure.running.server.shutdown()
        #expect(a.isEmpty)
        #expect(b.isEmpty)
    }

    @Test("A connection refused as busy emits nothing here; the held one that closes early is the only event")
    func busyEmitsNothing() async throws {
        let rig = try await Self.start(limits: Limits(maximumConnections: 1))
        try await withClientGroup { group in
            let held = try await RawClient.connect(to: rig.running.address, group: group)
            try await Task.sleep(for: .milliseconds(100))
            let refused = try await RawClient.connect(to: rig.running.address, group: group)
            #expect(try await refused.response()?.status == 503)
            await refused.close()
            let before = try await rig.settled()
            #expect(before.isEmpty)
            await held.close()
        }
        try await rig.waitFor(1)
        let seen = try await rig.settled()
        await rig.running.server.shutdown()
        #expect(seen.map(\.kind) == [.closedEarly])
    }

    // MARK: Behind the PROXY protocol

    @Test("Behind the PROXY protocol, the record names the client the header named, plaintext and TLS, and a served request emits nothing")
    func proxyProtocol() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let records = NIOLockedValueBox<[ConnectionRecord]>([])
        let hooks = RefusalHooks(connection: { record in records.withLockedValue { $0.append(record) } })
        let header = Array("PROXY TCP4 203.0.113.9 192.0.2.1 5555 443\r\n".utf8)
        let plain = HTTPServer(
            configuration: try ServiceConfiguration(port: 0, trustedProxies: ["127.0.0.0/8"], forwarding: .proxyProtocol),
            handler: ok(), refusals: hooks)
        let secure = HTTPServer(
            configuration: try ServiceConfiguration(port: 0, tls: material.files, trustedProxies: ["127.0.0.0/8"], forwarding: .proxyProtocol),
            handler: ok(), refusals: hooks)
        let plainAddress = try await plain.start()
        let secureAddress = try await secure.start()
        try await withClientGroup { group in
            // Plaintext: the header and a request, which is served (nothing); then the header alone (closed early).
            let served = try await RawClient.connect(to: plainAddress, group: group)
            try await served.channel.writeAndFlush(ByteBuffer(bytes: header + Array("GET /x HTTP/1.1\r\nHost: h\r\n\r\n".utf8))).get()
            #expect(try await served.response()?.status == 200)
            await served.close()
            let dropped = try await RawClient.connect(to: plainAddress, group: group)
            try await dropped.channel.writeAndFlush(ByteBuffer(bytes: header)).get()
            try await Task.sleep(for: .milliseconds(100))
            await dropped.close()
            // TLS: the header, then the TLS handshake never starts.
            let failed = try await RawClient.connect(to: secureAddress, group: group)
            try await failed.channel.writeAndFlush(ByteBuffer(bytes: header)).get()
            try await Task.sleep(for: .milliseconds(100))
            await failed.close()
        }
        try await Task.sleep(for: .milliseconds(600))
        await plain.shutdown()
        await secure.shutdown()
        let seen = records.withLockedValue { $0 }
        #expect(Set(seen.map(\.kind)) == [.closedEarly, .tlsHandshakeFailed])
        #expect(seen.count == 2)
        #expect(seen.allSatisfy { $0.remoteAddress == "203.0.113.9" && $0.peerAddress == "127.0.0.1" })
    }
}
