import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSL
import SwiftHTTPService
import SwiftTLSKit
import SwiftTLSKitTestSupport
import Testing
@testable import SwiftHTTPServiceNIO

/// Which key-exchange groups the server agrees to, asked of real handshakes on loopback.
///
/// A server that names no list takes SwiftTLSKit's: X25519MLKEM768, then secp384r1, and nothing else. What is
/// expected of a refusal is stated from RFC 8446 and BoringSSL's source and not from a run of these tests: a server
/// with no group in common sends a `handshake_failure` alert (RFC 8446 §4.1.1), which BoringSSL names
/// `SSLV3_ALERT_HANDSHAKE_FAILURE` at the client that receives it. The group a handshake settled on is read from the
/// server's hello on the wire, because swift-nio-ssl does not report it.
@Suite("Key-exchange groups", .serialized, .timeLimit(.minutes(1)))
struct KeyExchangeGroupTests {

    /// The alert a refused client is sent, as BoringSSL words it.
    private static let handshakeFailureAlert = "SSLV3_ALERT_HANDSHAKE_FAILURE"
    private static let request = "GET /x HTTP/1.1\r\nHost: localhost\r\n\r\n"

    /// A TLS server with the connection hook installed, and the records it was given.
    private struct Rig {
        let running: Running
        let records: NIOLockedValueBox<[ConnectionRecord]>

        /// Waits for the hook to have been told of `count` connections that never read a request.
        func events(_ count: Int, timeout: Duration = .seconds(5)) async throws -> [ConnectionEvent] {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline, records.withLockedValue({ $0.count }) < count {
                try await Task.sleep(for: .milliseconds(5))
            }
            return records.withLockedValue { $0.map(\.kind) }
        }
    }

    /// Starts a server over `material`. With `groups` nil the server is made by the initializer that names no list,
    /// which is the case most of these tests are about.
    private static func start(_ material: TestTLS, groups: KeyExchangeGroups? = nil) async throws -> Rig {
        let records = NIOLockedValueBox<[ConnectionRecord]>([])
        let configuration = try ServiceConfiguration(port: 0, tls: material.files)
        let hooks = RefusalHooks(connection: { record in records.withLockedValue { $0.append(record) } })
        let server: HTTPServer
        if let groups {
            server = HTTPServer(configuration: configuration, handler: ok("served"), refusals: hooks, keyExchangeGroups: groups)
        } else {
            server = HTTPServer(configuration: configuration, handler: ok("served"), refusals: hooks)
        }
        return Rig(running: Running(server: server, address: try await server.start()), records: records)
    }

    /// One request over a connection whose handshake is expected to succeed: the response's status and what the
    /// server's first flight settled.
    private static func served(_ client: RawClient, _ recording: WireRecording) async throws -> (status: Int?, flight: TLSWire.ServerFlight?) {
        try await client.send(request)
        let response = try await client.response()
        let flight = try await recording.serverFlight()
        await client.close()
        return (response?.status, flight)
    }

    /// Whether a connection was refused in the handshake with the alert a server sends for want of a shared group.
    private static func refused(_ client: RawClient) async throws -> Bool {
        do {
            try await client.send(request)
        } catch {
            // The handshake has already failed and closed the connection, which is what is being asked about.
        }
        guard try await client.waitUntilClosed() else { return false }
        let alerted = client.firstError?.contains(handshakeFailureAlert) == true
        await client.close()
        return alerted && !client.handshakeCompleted && client.received.isEmpty
    }

    // MARK: - What the server says it offers

    @Test("A server that names no list offers SwiftTLSKit's default, which is the hybrid and secp384r1; one that names a list offers that; a plaintext server offers none")
    func whatTheServerOffers() throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let overTLS = try ServiceConfiguration(port: 0, tls: material.files)

        let unnamed = HTTPServer(configuration: overTLS, handler: ok())
        #expect(unnamed.keyExchangeGroups == ServerTLSOptions().keyExchangeGroups)
        #expect(unnamed.keyExchangeGroups == .postQuantumHybridAndP384)
        #expect(unnamed.keyExchangeGroups?.description == "X25519MLKEM768, secp384r1")

        #expect(HTTPServer(configuration: overTLS, handler: ok(), keyExchangeGroups: .libraryDefault).keyExchangeGroups == .libraryDefault)
        #expect(
            HTTPServer(configuration: overTLS, handler: ok(), keyExchangeGroups: .postQuantumHybridAndP384).keyExchangeGroups
                == .postQuantumHybridAndP384)
        #expect(HTTPServer(configuration: overTLS, router: Router(), keyExchangeGroups: .libraryDefault).keyExchangeGroups == .libraryDefault)
        #expect(HTTPServer(configuration: overTLS, router: Router()).keyExchangeGroups == .postQuantumHybridAndP384)

        let plaintext = try ServiceConfiguration(port: 0)
        #expect(HTTPServer(configuration: plaintext, handler: ok()).keyExchangeGroups == nil)
        #expect(HTTPServer(configuration: plaintext, handler: ok(), keyExchangeGroups: .libraryDefault).keyExchangeGroups == nil)
    }

    // MARK: - Both ends on the default

    @Test("A default SwiftTLSKit client and a default server settle on X25519MLKEM768 under TLS 1.3")
    func defaultToDefaultIsTheHybrid() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(material)
        try await withClientGroup { group in
            let recording = WireRecording()
            let client = try await RawClient.connect(
                to: rig.running.address, group: group, tls: try material.clientContext(), recording: recording)
            let (status, flight) = try await Self.served(client, recording)
            #expect(status == 200)
            #expect(flight?.version == TLSWire.Version.tls13)
            #expect(flight?.group == TLSWire.Group.x25519MLKEM768)
            // Both ends prefer the hybrid, so the client's first hello already carries a share for it.
            #expect(flight?.isRetryRequest == false)
        }
        await rig.running.server.shutdown()
    }

    @Test("A client with only secp384r1 is served by the default server, on that curve, under TLS 1.3")
    func classicalFallbackIsP384() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(material)
        try await withClientGroup { group in
            let recording = WireRecording()
            let offer = try material.authority.bareClientConfiguration(offering: [TLSWire.Group.secp384r1])
            let client = try await RawClient.connect(to: rig.running.address, group: group, offering: offer, recording: recording)
            let (status, flight) = try await Self.served(client, recording)
            #expect(status == 200)
            #expect(flight?.version == TLSWire.Version.tls13)
            #expect(flight?.group == TLSWire.Group.secp384r1)
        }
        await rig.running.server.shutdown()
    }

    // MARK: - A client with only the 256-bit curves

    @Test("A client offering only x25519 and secp256r1 is refused by the default server, and the connection hook counts it as a failed handshake")
    func onlyTheSmallCurvesIsRefusedByDefault() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(material)
        try await withClientGroup { group in
            let offer = try material.authority.bareClientConfiguration(offering: [TLSWire.Group.x25519, TLSWire.Group.secp256r1])
            let client = try await RawClient.connect(to: rig.running.address, group: group, offering: offer, recording: WireRecording())
            #expect(try await Self.refused(client))
        }
        #expect(try await rig.events(1) == [.tlsHandshakeFailed])
        await rig.running.server.shutdown()
    }

    @Test("The same client is served by a server that names the TLS library's list, on one of the two curves it offered")
    func onlyTheSmallCurvesIsServedByTheLibraryList() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(material, groups: .libraryDefault)
        try await withClientGroup { group in
            let recording = WireRecording()
            let offered = [TLSWire.Group.x25519, TLSWire.Group.secp256r1]
            let offer = try material.authority.bareClientConfiguration(offering: offered)
            let client = try await RawClient.connect(to: rig.running.address, group: group, offering: offer, recording: recording)
            let (status, flight) = try await Self.served(client, recording)
            #expect(status == 200)
            #expect(flight?.version == TLSWire.Version.tls13)
            // Which of the two is the library's preference and moves with the library; that it is one of them is not.
            #expect(flight?.group.map(offered.contains) == true)
        }
        await rig.running.server.shutdown()
    }

    @Test("Naming the restricted list is the same as naming none: the small-curve client is refused")
    func namingTheRestrictedListRefusesToo() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(material, groups: .postQuantumHybridAndP384)
        try await withClientGroup { group in
            let offer = try material.authority.bareClientConfiguration(offering: [TLSWire.Group.x25519, TLSWire.Group.secp256r1])
            let client = try await RawClient.connect(to: rig.running.address, group: group, offering: offer, recording: WireRecording())
            #expect(try await Self.refused(client))
        }
        await rig.running.server.shutdown()
    }

    // MARK: - TLS 1.2, where the list also judges the certificate

    @Test("A client capped at TLS 1.2 that offers secp384r1 is served by the default server, on secp384r1")
    func tls12WithP384IsServed() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(material)
        try await withClientGroup { group in
            let recording = WireRecording()
            let offer = try material.authority.bareClientConfiguration(
                offering: [TLSWire.Group.x25519, TLSWire.Group.secp256r1, TLSWire.Group.secp384r1], maximumVersion: .tlsv12)
            let client = try await RawClient.connect(to: rig.running.address, group: group, offering: offer, recording: recording)
            let (status, flight) = try await Self.served(client, recording)
            #expect(status == 200)
            #expect(flight?.version == TLSWire.Version.tls12)
            #expect(flight?.group == TLSWire.Group.secp384r1)
        }
        await rig.running.server.shutdown()
    }

    @Test("A client capped at TLS 1.2 without secp384r1 is refused by the default server")
    func tls12WithoutP384IsRefusedByDefault() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(material)
        try await withClientGroup { group in
            let offer = try material.authority.bareClientConfiguration(
                offering: [TLSWire.Group.x25519, TLSWire.Group.secp256r1], maximumVersion: .tlsv12)
            let client = try await RawClient.connect(to: rig.running.address, group: group, offering: offer, recording: WireRecording())
            #expect(try await Self.refused(client))
        }
        #expect(try await rig.events(1) == [.tlsHandshakeFailed])
        await rig.running.server.shutdown()
    }

    /// Under TLS 1.2 the client's group list is also the list of curves it accepts a certificate on (RFC 8422
    /// §5.1.1), so widening the server's list does not help a client without secp384r1 while the leaf is on P-384:
    /// the leaf has to be on a curve the client listed. This test is about a P-256 leaf, and asks for one by name.
    @Test("For a TLS 1.2 client without secp384r1 the library's list is not enough while the leaf is on P-384; with a P-256 leaf as well, it is served")
    func tls12WithoutP384NeedsTheListAndAP256Leaf() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let rig = try await Self.start(material, groups: .libraryDefault)
        let offered = [TLSWire.Group.x25519, TLSWire.Group.secp256r1]
        let offer = try material.authority.bareClientConfiguration(offering: offered, maximumVersion: .tlsv12)
        try await withClientGroup { group in
            let refused = try await RawClient.connect(to: rig.running.address, group: group, offering: offer, recording: WireRecording())
            #expect(try await Self.refused(refused))

            let p256Leaf = try material.authority.issueLeaf(keyCurve: .p256, dnsNames: ["localhost"], ipv4Addresses: [[127, 0, 0, 1]])
            #expect(p256Leaf.keyCurve == .p256)
            try material.write(p256Leaf)
            // The reload has to have put the P-256 leaf in service, or what follows would be asking about the old one.
            var nowServing: String?
            if case .reloaded(let serving, _)? = rig.running.server.reloadTLS() { nowServing = serving.certificateSHA256 }
            #expect(nowServing == p256Leaf.certificateSHA256)
            // The list is the server's and not the certificate's: it is the same after a reload.
            #expect(rig.running.server.keyExchangeGroups == .libraryDefault)

            let recording = WireRecording()
            let served = try await RawClient.connect(to: rig.running.address, group: group, offering: offer, recording: recording)
            let (status, flight) = try await Self.served(served, recording)
            #expect(status == 200)
            #expect(flight?.version == TLSWire.Version.tls12)
            #expect(flight?.group.map(offered.contains) == true)
        }
        await rig.running.server.shutdown()
    }

    // MARK: - The wire reader itself

    @Test("The wire reader gives nothing for bytes that are not a hello, and knows a GREASE value from a group")
    func wireReaderRefusesWhatIsNotAHello() {
        #expect(TLSWire.serverFlight(in: []) == nil)
        #expect(TLSWire.clientOffer(in: []) == nil)
        // A fatal handshake_failure alert: record type 21, TLS 1.2, two bytes.
        #expect(TLSWire.serverFlight(in: [21, 3, 3, 0, 2, 2, 40]) == nil)
        // A handshake record that ends before its ServerHello does.
        #expect(TLSWire.serverFlight(in: [22, 3, 3, 0, 4, 2, 0, 0, 70]) == nil)
        #expect(TLSWire.isGrease(0x0A0A) && TLSWire.isGrease(0xFAFA))
        #expect(!TLSWire.isGrease(TLSWire.Group.x25519MLKEM768) && !TLSWire.isGrease(TLSWire.Group.secp384r1) && !TLSWire.isGrease(0x0A1A))
    }
}

#if canImport(Security)
import Security

/// Trusts one authority and nothing else for a URLSession, and keeps what each transaction negotiated.
///
/// The server's chain is evaluated by Security.framework with the test authority as its only anchor, so nothing is
/// waved through: a certificate from another authority, or for another name, is cancelled.
private final class AnchoredSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    /// What URLSession's metrics say a transaction negotiated. The key-exchange group is not among them.
    struct Negotiated: Sendable, Equatable {
        let tlsVersion: UInt16?
        let cipherSuite: UInt16?
        let applicationProtocol: String?
    }

    private let anchorDER: Data
    private let transactions = NIOLockedValueBox<[Negotiated]>([])

    init(trusting authority: TestAuthority) {
        let base64 = authority.certificatePEM.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        anchorDER = Data(base64Encoded: base64) ?? Data()
    }

    var negotiated: [Negotiated] { transactions.withLockedValue { $0 } }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            let trust = challenge.protectionSpace.serverTrust,
            let anchor = SecCertificateCreateWithData(nil, anchorDER as CFData),
            SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
            SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
            SecTrustEvaluateWithError(trust, nil)
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let seen = metrics.transactionMetrics.map {
            Negotiated(
                tlsVersion: $0.negotiatedTLSProtocolVersion?.rawValue, cipherSuite: $0.negotiatedTLSCipherSuite?.rawValue,
                applicationProtocol: $0.networkProtocolName)
        }
        transactions.withLockedValue { $0.append(contentsOf: seen) }
    }
}

/// URLSession, the client the owner's Apple applications use, against the default server.
///
/// URLSession reports the TLS version and the cipher suite and not the key-exchange group, so the group is read from
/// the hellos as they pass through a relay that changes nothing. Apple platforms only: Security.framework is how the
/// test authority is trusted.
@Suite("Key-exchange groups: URLSession", .serialized, .timeLimit(.minutes(1)))
struct URLSessionKeyExchangeTests {

    @Test("URLSession connects to the default server under TLS 1.3, on a group the server offers, and on the hybrid if it offered it")
    func urlSessionConnectsToTheDefaultServer() async throws {
        let material = try TestTLS()
        defer { material.cleanUp() }
        let server = HTTPServer(configuration: try ServiceConfiguration(port: 0, tls: material.files), handler: ok("served"))
        let address = try await server.start()
        #expect(server.keyExchangeGroups == .postQuantumHybridAndP384)

        let (observed, offer, flight) = try await withClientGroup { group in
            let relay = try await WireRelay.start(inFrontOf: address, group: group)
            let delegate = AnchoredSessionDelegate(trusting: material.authority)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            let url = try #require(URL(string: "https://127.0.0.1:\(relay.address.port)/x"))
            let (data, response) = try await session.data(from: url)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self) == "served")
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline, delegate.negotiated.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            session.invalidateAndCancel()
            let flight = try await relay.fromServer.serverFlight()
            let offer = TLSWire.clientOffer(in: relay.fromClient.bytes)
            await relay.stop()
            return (delegate.negotiated, offer, flight)
        }
        await server.shutdown()

        let metrics = try #require(observed.first)
        let hello = try #require(offer)
        let settled = try #require(flight)
        let group = try #require(settled.group)

        // What URLSession reports, and the same two facts read from the wire: two sources that must agree.
        #expect(metrics.tlsVersion == TLSWire.Version.tls13)
        #expect(metrics.tlsVersion == settled.version)
        #expect(metrics.cipherSuite == settled.cipherSuite)
        // What it does not report. The server has two groups; it prefers the hybrid, so a client that offered the
        // hybrid got it, and one that did not got secp384r1.
        #expect([TLSWire.Group.x25519MLKEM768, TLSWire.Group.secp384r1].contains(group))
        #expect(hello.groups.contains(group))
        #expect((group == TLSWire.Group.x25519MLKEM768) == hello.groups.contains(TLSWire.Group.x25519MLKEM768))

        let record = """
            URLSession against the default server (X25519MLKEM768, secp384r1)
            negotiated TLS version (URLSessionTaskMetrics): 0x\(String(metrics.tlsVersion ?? 0, radix: 16))
            negotiated cipher suite (URLSessionTaskMetrics): 0x\(String(metrics.cipherSuite ?? 0, radix: 16))
            application protocol (URLSessionTaskMetrics): \(metrics.applicationProtocol ?? "none")
            key-exchange group (ServerHello on the wire; URLSession does not report it): \(TLSWire.Group.name(group))
            server answered with a HelloRetryRequest: \(settled.isRetryRequest)
            groups the ClientHello offered: \(hello.groups.map(TLSWire.Group.name).joined(separator: ", "))
            groups it sent a share for: \(hello.keyShares.map(TLSWire.Group.name).joined(separator: ", "))
            versions it offered: \(hello.versions.map { "0x" + String($0, radix: 16) }.joined(separator: ", "))
            """
        Attachment.record(record, named: "urlsession-negotiated.txt")
    }
}
#endif
