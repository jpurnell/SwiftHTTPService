import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSL
import SwiftTLSKit
import SwiftTLSKitTestSupport
@testable import SwiftHTTPServiceNIO

/// The bytes one side of a connection sent, as they came off the socket and before TLS read them.
///
/// swift-nio-ssl does not report which key-exchange group a handshake settled on, and URLSession does not either. Both
/// hellos say so in the clear, so a test that wants to know reads it there.
final class WireRecording: Sendable {
    /// More than a hello carrying an X25519MLKEM768 share and a certificate chain, and far less than a test could fill
    /// by accident.
    static let maximumBytes = 32_768

    private let storage = NIOLockedValueBox<[UInt8]>([])

    var bytes: [UInt8] { storage.withLockedValue { $0 } }

    func append(_ more: some Sequence<UInt8>) {
        storage.withLockedValue { bytes in
            bytes.append(contentsOf: more.prefix(max(0, Self.maximumBytes - bytes.count)))
        }
    }

    /// What the server's first flight says, once enough of it has arrived to say it.
    func serverFlight(timeout: Duration = .seconds(5)) async throws -> TLSWire.ServerFlight? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let flight = TLSWire.serverFlight(in: bytes) { return flight }
            try await Task.sleep(for: .milliseconds(5))
        }
        return TLSWire.serverFlight(in: bytes)
    }
}

/// Copies every inbound byte into a ``WireRecording`` and passes it on untouched. It belongs at the very front of a
/// pipeline, ahead of the TLS handler.
final class WireTap: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private let recording: WireRecording

    init(_ recording: WireRecording) { self.recording = recording }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        recording.append(unwrapInboundIn(data).readableBytesView)
        context.fireChannelRead(data)
    }
}

/// Reads the few clear-text fields of a TLS handshake that these tests ask about.
enum TLSWire {
    /// IANA "TLS Supported Groups" code points, written here from the registry and not taken from swift-nio-ssl's
    /// constants, so that a test comparing the two is comparing two sources.
    enum Group {
        static let secp256r1: UInt16 = 0x0017
        static let secp384r1: UInt16 = 0x0018
        static let x25519: UInt16 = 0x001D
        static let x25519MLKEM768: UInt16 = 0x11EC

        static func name(_ group: UInt16) -> String {
            switch group {
            case secp256r1: return "secp256r1"
            case secp384r1: return "secp384r1"
            case x25519: return "x25519"
            case x25519MLKEM768: return "X25519MLKEM768"
            default: return "0x" + String(group, radix: 16, uppercase: true)
            }
        }
    }

    /// ProtocolVersion values (RFC 8446 §4.1.2, RFC 5246 §6.2.1).
    enum Version {
        static let tls12: UInt16 = 0x0303
        static let tls13: UInt16 = 0x0304
    }

    /// What a server's first flight settled.
    struct ServerFlight: Sendable, Equatable {
        /// The version selected: the `supported_versions` extension's, or without one the ServerHello's own field.
        let version: UInt16
        let cipherSuite: UInt16
        /// The group selected: the `key_share` extension's in TLS 1.3, the ServerKeyExchange's named curve in TLS 1.2.
        let group: UInt16?
        /// Whether the hello was a HelloRetryRequest: the server chose a group the client had sent no share for.
        let isRetryRequest: Bool
    }

    /// What a ClientHello offered, with the reserved GREASE values (RFC 8701) left out.
    struct ClientOffer: Sendable, Equatable {
        let versions: [UInt16]
        let groups: [UInt16]
        /// The groups the client sent a share for in its first hello.
        let keyShares: [UInt16]
    }

    private static let handshakeRecord: UInt8 = 22
    private static let clientHello: UInt8 = 1
    private static let serverHello: UInt8 = 2
    private static let serverKeyExchange: UInt8 = 12
    private static let supportedGroupsExtension: UInt16 = 10
    private static let supportedVersionsExtension: UInt16 = 43
    private static let keyShareExtension: UInt16 = 51
    private static let namedCurve: UInt8 = 3
    private static let randomBytes = 32
    /// The `random` a HelloRetryRequest carries in place of one: SHA-256 of "HelloRetryRequest" (RFC 8446 §4.1.3).
    private static let retryRequestRandom: [UInt8] = [
        0xCF, 0x21, 0xAD, 0x74, 0xE5, 0x9A, 0x61, 0x11, 0xBE, 0x1D, 0x8C, 0x02, 0x1E, 0x65, 0xB8, 0x91,
        0xC2, 0xA2, 0x11, 0x16, 0x7A, 0xBB, 0x8C, 0x5E, 0x07, 0x9E, 0x09, 0xE2, 0xC8, 0xA8, 0x33, 0x9C,
    ]

    /// The handshake messages `bytes` begins with, up to the first record that is not a handshake record. In TLS 1.3
    /// that is the ServerHello alone (the rest is encrypted); in TLS 1.2 it is the whole flight to ServerHelloDone.
    /// Bytes that run out are not read past.
    static func handshakeMessages(in bytes: [UInt8]) -> [(type: UInt8, body: ByteBuffer)] {
        var wire = ByteBuffer(bytes: bytes)
        var stream = ByteBuffer()
        while let type = wire.readInteger(as: UInt8.self), type == handshakeRecord,
            wire.readInteger(as: UInt16.self) != nil,
            let length = wire.readInteger(as: UInt16.self),
            var payload = wire.readSlice(length: Int(length))
        {
            stream.writeBuffer(&payload)
        }
        var messages: [(type: UInt8, body: ByteBuffer)] = []
        while let type = stream.readInteger(as: UInt8.self),
            let high = stream.readInteger(as: UInt8.self),
            let low = stream.readInteger(as: UInt16.self),
            let body = stream.readSlice(length: Int(high) << 16 | Int(low))
        {
            messages.append((type, body))
        }
        return messages
    }

    /// The extensions of a hello, by type, from a buffer positioned at their two-byte length.
    private static func extensions(in hello: inout ByteBuffer) -> [UInt16: ByteBuffer] {
        guard let length = hello.readInteger(as: UInt16.self), var block = hello.readSlice(length: Int(length)) else { return [:] }
        var found: [UInt16: ByteBuffer] = [:]
        while let type = block.readInteger(as: UInt16.self),
            let size = block.readInteger(as: UInt16.self),
            let body = block.readSlice(length: Int(size))
        {
            found[type] = body
        }
        return found
    }

    /// What the server's first flight in `bytes` settled, or nil if it does not begin with a complete ServerHello (an
    /// alert is not a handshake record) or, under TLS 1.2, has not yet reached its ServerKeyExchange.
    static func serverFlight(in bytes: [UInt8]) -> ServerFlight? {
        let messages = handshakeMessages(in: bytes)
        guard var hello = messages.first(where: { $0.type == serverHello })?.body,
            let legacyVersion = hello.readInteger(as: UInt16.self),
            let random = hello.readBytes(length: randomBytes),
            let sessionIDLength = hello.readInteger(as: UInt8.self),
            hello.readSlice(length: Int(sessionIDLength)) != nil,
            let cipherSuite = hello.readInteger(as: UInt16.self),
            hello.readInteger(as: UInt8.self) != nil
        else { return nil }
        let extensions = extensions(in: &hello)
        var selectedVersion = extensions[supportedVersionsExtension]
        let version = selectedVersion?.readInteger(as: UInt16.self) ?? legacyVersion
        if version == Version.tls13 {
            var share = extensions[keyShareExtension]
            return ServerFlight(
                version: version, cipherSuite: cipherSuite, group: share?.readInteger(as: UInt16.self),
                isRetryRequest: random == retryRequestRandom)
        }
        guard var exchange = messages.first(where: { $0.type == serverKeyExchange })?.body,
            exchange.readInteger(as: UInt8.self) == namedCurve,
            let curve = exchange.readInteger(as: UInt16.self)
        else { return nil }
        return ServerFlight(version: version, cipherSuite: cipherSuite, group: curve, isRetryRequest: false)
    }

    /// What the ClientHello that `bytes` begins with offered, or nil if they do not begin with a complete one.
    static func clientOffer(in bytes: [UInt8]) -> ClientOffer? {
        guard var hello = handshakeMessages(in: bytes).first(where: { $0.type == clientHello })?.body,
            hello.readInteger(as: UInt16.self) != nil,
            hello.readSlice(length: randomBytes) != nil,
            let sessionIDLength = hello.readInteger(as: UInt8.self),
            hello.readSlice(length: Int(sessionIDLength)) != nil,
            let suitesLength = hello.readInteger(as: UInt16.self),
            hello.readSlice(length: Int(suitesLength)) != nil,
            let compressionLength = hello.readInteger(as: UInt8.self),
            hello.readSlice(length: Int(compressionLength)) != nil
        else { return nil }
        let extensions = extensions(in: &hello)

        var versions: [UInt16] = []
        if var body = extensions[supportedVersionsExtension], let length = body.readInteger(as: UInt8.self),
            var list = body.readSlice(length: Int(length))
        {
            while let version = list.readInteger(as: UInt16.self) { versions.append(version) }
        }
        var groups: [UInt16] = []
        if var body = extensions[supportedGroupsExtension], let length = body.readInteger(as: UInt16.self),
            var list = body.readSlice(length: Int(length))
        {
            while let group = list.readInteger(as: UInt16.self) { groups.append(group) }
        }
        var shares: [UInt16] = []
        if var body = extensions[keyShareExtension], let length = body.readInteger(as: UInt16.self),
            var list = body.readSlice(length: Int(length))
        {
            while let group = list.readInteger(as: UInt16.self), let size = list.readInteger(as: UInt16.self),
                list.readSlice(length: Int(size)) != nil
            {
                shares.append(group)
            }
        }
        return ClientOffer(
            versions: versions.filter { !isGrease($0) }, groups: groups.filter { !isGrease($0) },
            keyShares: shares.filter { !isGrease($0) })
    }

    /// The sixteen reserved values a client may sprinkle into its lists (RFC 8701): 0x0A0A, 0x1A1A, ... 0xFAFA.
    static func isGrease(_ value: UInt16) -> Bool {
        value & 0x0F0F == 0x0A0A && value >> 8 == value & 0xFF
    }
}

extension TestAuthority {
    /// A bare swift-nio-ssl client configuration that trusts this authority and offers exactly `groups`: a client that
    /// is not SwiftTLSKit's, for asking what a server refuses.
    func bareClientConfiguration(offering groups: [UInt16], maximumVersion: TLSVersion? = nil) throws -> TLSConfiguration {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.trustRoots = .certificates(try NIOSSLCertificate.fromPEMBytes(Array(certificatePEM.utf8)))
        configuration.curves = groups.map { NIOTLSCurve(rawValue: $0) }
        configuration.maximumTLSVersion = maximumVersion
        configuration.applicationProtocols = ["http/1.1"]
        return configuration
    }
}

extension RawClient {
    /// Connects with a bare swift-nio-ssl configuration, naming the server `localhost` and recording what the server
    /// sends before TLS reads it.
    static func connect(
        to address: BoundAddress, group: MultiThreadedEventLoopGroup, offering configuration: TLSConfiguration, recording: WireRecording
    ) async throws -> RawClient {
        let context = try NIOSSLContext(configuration: configuration)
        return try await connect(to: address, group: group, recording: recording) { pipeline in
            try pipeline.addHandler(try NIOSSLClientHandler(context: context, serverHostname: "localhost"), position: .first)
        }
    }

    /// Connects with a SwiftTLSKit client context, recording what the server sends before TLS reads it.
    static func connect(
        to address: BoundAddress, group: MultiThreadedEventLoopGroup, tls: ClientTLSContext, recording: WireRecording
    ) async throws -> RawClient {
        try await connect(to: address, group: group, recording: recording) { pipeline in
            try tls.addHandlers(to: pipeline, serverHostname: "localhost")
        }
    }

    private static func connect(
        to address: BoundAddress, group: MultiThreadedEventLoopGroup, recording: WireRecording,
        addingTLS: @escaping @Sendable (ChannelPipeline.SynchronousOperations) throws -> Void
    ) async throws -> RawClient {
        let collector = Collector()
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try addingTLS(channel.pipeline.syncOperations)
                    try channel.pipeline.syncOperations.addHandler(collector)
                    // TLS puts its handlers at the front, so the tap goes in after it, at the front, to be ahead of it.
                    try channel.pipeline.syncOperations.addHandler(WireTap(recording), position: .first)
                }
            }
            .connect(host: address.host, port: address.port)
            .get()
        return RawClient(channel: channel, collector: collector)
    }
}

/// Passes every byte it reads to another channel, keeping a copy. Two of these, back to back, are a relay.
final class WireForwarder: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    private let peer: any Channel
    private let recording: WireRecording

    init(to peer: any Channel, recording: WireRecording) {
        self.peer = peer
        self.recording = recording
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        recording.append(buffer.readableBytesView)
        peer.writeAndFlush(buffer, promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        peer.close(promise: nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }
}

/// A loopback TCP relay in front of a server, which changes nothing and keeps what each side sent.
///
/// It is how a test reads the hellos of a client it cannot put a handler into, which is what URLSession is.
struct WireRelay: Sendable {
    let channel: any Channel
    let address: BoundAddress
    let fromClient: WireRecording
    let fromServer: WireRecording

    static func start(inFrontOf target: BoundAddress, group: MultiThreadedEventLoopGroup) async throws -> WireRelay {
        let fromClient = WireRecording()
        let fromServer = WireRecording()
        let channel = try await ServerBootstrap(group: group)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { inbound in
                // The onward connection is made on the inbound connection's own loop, and nothing is read from the client
                // until it is up, so neither side's bytes need holding.
                ClientBootstrap(group: inbound.eventLoop)
                    .channelInitializer { outbound in
                        outbound.eventLoop.makeCompletedFuture {
                            try outbound.pipeline.syncOperations.addHandler(WireForwarder(to: inbound, recording: fromServer))
                        }
                    }
                    .connect(host: target.host, port: target.port)
                    .flatMapThrowing { outbound in
                        try inbound.pipeline.syncOperations.addHandler(WireForwarder(to: outbound, recording: fromClient))
                    }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        return WireRelay(
            channel: channel, address: BoundAddress(host: "127.0.0.1", port: channel.localAddress?.port ?? 0),
            fromClient: fromClient, fromServer: fromServer)
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            channel.close().whenComplete { _ in continuation.resume() }
        }
    }
}
