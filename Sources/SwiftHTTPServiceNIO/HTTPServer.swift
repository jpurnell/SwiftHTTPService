// HTTPServer.swift
// SwiftHTTPServiceNIO
//
// The server: start it, let it serve, shut it down gracefully.

import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOExtras
import NIOPosix
import SwiftHTTPService
import SwiftTLSKit

/// Why a server did not start. None carries a file's contents or a peer's bytes.
public enum HTTPServerError: Error, Equatable, Sendable {
    /// ``HTTPServer/start()`` was called on a server that has been started before.
    case alreadyStarted
    /// The TLS identity is unfit to serve: a file is missing, unreadable or too open, the chain holds no
    /// certificate, the key does not belong to the certificate, or the leaf has expired. SwiftTLSKit's typed
    /// error says which, and names the path (never the contents). The server can be started again once the
    /// files are fixed.
    case tlsIdentity(ServerIdentityError)
    /// The host is not loopback and no TLS identity is configured, so the server would serve plaintext to
    /// the network. The server can be started again with a loopback host or with TLS.
    case exposedPlaintext(host: String)
    /// The listening socket could not be opened: the address is in use, not available, or not permitted.
    case bindFailed
}

/// The address a server is listening on.
public struct BoundAddress: Sendable, Hashable {
    /// The IP address, as text.
    public let host: String
    /// The port. With a configured port of zero, the one the system chose.
    public let port: Int

    /// Creates an address.
    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }
}

/// An HTTP/1.1 server over TCP, with TLS if configured.
///
/// ```swift
/// import SwiftHTTPService
/// import SwiftHTTPServiceNIO
///
/// let server = HTTPServer(configuration: try ServiceConfiguration(port: 8080)) { request in
///     try .json(["hello": "world"])
/// }
/// let address = try await server.start()
/// // ... later
/// await server.shutdown()
/// ```
///
/// Every limit in ``Limits`` is enforced: the request line and headers are bounded as they arrive, a body
/// is bounded by its declared or counted size, a header, a body and a keep-alive wait each have a deadline,
/// and the number of open connections is capped (a connection past the cap is answered `503` in plaintext, closed
/// unanswered over TLS; see ``Limits/maximumConnections``). Requests that could be read two ways (a `Content-Length`
/// with a `Transfer-Encoding`, a duplicate or malformed `Content-Length`, folded or malformed headers) are
/// refused. See ``ConnectionHandler`` for what is deliberately not supported.
///
/// ## Which TLS clients can connect
///
/// Over TLS the server speaks TLS 1.2 and 1.3 and, unless it is told otherwise, agrees to two key-exchange groups
/// and no others: the post-quantum hybrid X25519MLKEM768, then secp384r1. That is SwiftTLSKit's default
/// (`KeyExchangeGroups.postQuantumHybridAndP384`), taken as it stands. **Two kinds of client can therefore not
/// connect to a server that names no list:**
///
/// - a client that offers neither X25519MLKEM768 nor secp384r1, for example one that has only x25519 and secp256r1;
/// - any TLS 1.2 client that does not offer secp384r1. TLS 1.2 has no hybrid, so there it is secp384r1 or nothing.
///
/// Each is refused in the handshake with a `handshake_failure` alert, before any request is read, and
/// ``RefusalHooks/connection`` is told of a ``ConnectionEvent/tlsHandshakeFailed``. Through 1.2.0 the server offered
/// the TLS library's own list, which also has x25519 and secp256r1, and such a client connected.
///
/// A server with a recorded need to serve such a client names the list where it is built, with
/// ``init(configuration:handler:refusals:keyExchangeGroups:)`` or
/// ``init(configuration:router:middleware:refusals:keyExchangeGroups:)``:
///
/// ```swift
/// import SwiftHTTPService
/// import SwiftHTTPServiceNIO
/// import SwiftTLSKit
///
/// let tls = TLSFiles(certificateChainPath: "/etc/service/chain.pem", privateKeyPath: "/etc/service/key.pem")
/// // Recorded need: the 2019 kiosk firmware offers x25519 and secp256r1 only.
/// let server = HTTPServer(
///     configuration: try ServiceConfiguration(host: "0.0.0.0", port: 8443, tls: tls),
///     handler: { _ in try .json(["hello": "world"]) },
///     keyExchangeGroups: .libraryDefault)
/// print(server.keyExchangeGroups?.description ?? "plaintext")
/// // Prints "the TLS library's default groups"
/// ```
///
/// Under TLS 1.2 the list is not the whole of it: there a client's group list is also the list of curves it accepts
/// a certificate on (RFC 8422, section 5.1.1). A TLS 1.2 client without secp384r1 cannot be served a certificate
/// whose key is on P-384 whatever list the server names, and needs a leaf on a curve it does offer. Under TLS 1.3 the
/// certificate's curve and the key-exchange group are independent.
public final class HTTPServer: Sendable {
    private struct Running {
        let group: MultiThreadedEventLoopGroup
        let channel: any Channel
        let registry: ConnectionRegistry
        /// Taken out of the box by the shutdown, which must let go of it before the loops stop.
        let quiescing: NIOLockedValueBox<ServerQuiescingHelper?>
        let tls: ReloadableServerTLS?
    }

    private enum Lifecycle {
        case new
        case starting
        case running(Running)
        case stopping(Task<Void, Never>)
        case stopped
    }

    private let context: ServerContext
    /// The list a host named, or nil for SwiftTLSKit's default, whatever that is in the version resolved.
    private let namedKeyExchangeGroups: KeyExchangeGroups?
    private let lifecycle = NIOLockedValueBox<Lifecycle>(.new)

    /// Creates a server. Nothing is opened until ``start()``.
    ///
    /// - Parameters:
    ///   - configuration: The validated configuration.
    ///   - handler: Called once per request, after the request has been read and validated.
    ///   - refusals: What to do about the transport's own refusals: give them the server's body, and count them.
    ///     By default nothing, and the fixed bodies stand.
    public init(configuration: ServiceConfiguration, handler: @escaping Handler, refusals: RefusalHooks = RefusalHooks()) {
        self.context = ServerContext(configuration: configuration, handler: handler, refusals: refusals)
        self.namedKeyExchangeGroups = nil
    }

    /// Creates a server that names the key-exchange groups it agrees to over TLS. Nothing is opened until ``start()``.
    ///
    /// ``init(configuration:handler:refusals:)`` is the same server with SwiftTLSKit's default list, which is
    /// X25519MLKEM768 then secp384r1. Name `.libraryDefault` here only for a recorded client that has neither, and
    /// say which client beside it: see "Which TLS clients can connect" on ``HTTPServer``.
    ///
    /// - Parameters:
    ///   - configuration: The validated configuration.
    ///   - handler: Called once per request, after the request has been read and validated.
    ///   - refusals: What to do about the transport's own refusals. By default nothing.
    ///   - keyExchangeGroups: The groups offered over TLS, kept across ``reloadTLS(_:)``. It has no effect on a
    ///     server whose configuration has no TLS identity.
    public init(
        configuration: ServiceConfiguration, handler: @escaping Handler, refusals: RefusalHooks = RefusalHooks(),
        keyExchangeGroups: KeyExchangeGroups
    ) {
        self.context = ServerContext(configuration: configuration, handler: handler, refusals: refusals)
        self.namedKeyExchangeGroups = keyExchangeGroups
    }

    /// Creates a server for a ``Router``, wiring its per-route body bounds to the transport.
    ///
    /// The router is wrapped in `middleware`, the first outermost, and each route's own bound
    /// (``Router/add(_:_:maximumBodyBytes:middleware:_:)``) replaces the server's global one for that route,
    /// checked after the head and before any body is read. Prefer this to passing `router.handler`, which would
    /// serve the routes but leave their bounds unknown to the transport.
    ///
    /// - Parameters:
    ///   - configuration: The validated configuration.
    ///   - router: The routes.
    ///   - middleware: Layers around the whole router, the first outermost.
    ///   - refusals: What to do about the transport's own refusals. By default nothing.
    public init(configuration: ServiceConfiguration, router: Router, middleware: [Middleware] = [], refusals: RefusalHooks = RefusalHooks()) {
        self.context = ServerContext(
            configuration: configuration, handler: wrap(router.handler, with: middleware), refusals: refusals,
            routeBodyLimit: { method, target in router.maximumBodyBytes(for: method, target: target) })
        self.namedKeyExchangeGroups = nil
    }

    /// Creates a server for a ``Router`` that names the key-exchange groups it agrees to over TLS.
    ///
    /// ``init(configuration:router:middleware:refusals:)`` is the same server with SwiftTLSKit's default list, which
    /// is X25519MLKEM768 then secp384r1. Name `.libraryDefault` here only for a recorded client that has neither, and
    /// say which client beside it: see "Which TLS clients can connect" on ``HTTPServer``.
    ///
    /// - Parameters:
    ///   - configuration: The validated configuration.
    ///   - router: The routes.
    ///   - middleware: Layers around the whole router, the first outermost.
    ///   - refusals: What to do about the transport's own refusals. By default nothing.
    ///   - keyExchangeGroups: The groups offered over TLS, kept across ``reloadTLS(_:)``. It has no effect on a
    ///     server whose configuration has no TLS identity.
    public init(
        configuration: ServiceConfiguration, router: Router, middleware: [Middleware] = [], refusals: RefusalHooks = RefusalHooks(),
        keyExchangeGroups: KeyExchangeGroups
    ) {
        self.context = ServerContext(
            configuration: configuration, handler: wrap(router.handler, with: middleware), refusals: refusals,
            routeBodyLimit: { method, target in router.maximumBodyBytes(for: method, target: target) })
        self.namedKeyExchangeGroups = keyExchangeGroups
    }

    /// The policy that decides which safe headers every response carries (see ``ResponseHeaderPolicy``).
    ///
    /// The kit has no logger of its own, so a server whose owner turned the policy off says so here: print
    /// ``ResponseHeaderPolicy/optOutReason`` at start, when it is not nil.
    public var responseHeaderPolicy: ResponseHeaderPolicy { context.configuration.responseHeaders }

    /// The key-exchange groups this server agrees to over TLS, most preferred first, or nil if it serves plaintext.
    ///
    /// The list named when the server was made, or SwiftTLSKit's default. The kit has no logger of its own, so a
    /// server prints this at start: its `description` is the groups by name. A client that offers none of them is
    /// refused in the handshake (see "Which TLS clients can connect" on ``HTTPServer``).
    public var keyExchangeGroups: KeyExchangeGroups? {
        guard context.overTLS else { return nil }
        return tlsOptions.keyExchangeGroups
    }

    /// How the TLS context is configured, apart from its identity. The group list is SwiftTLSKit's own default unless
    /// the host named one: the default is inherited, not copied, so it is whatever the resolved SwiftTLSKit says.
    private var tlsOptions: ServerTLSOptions {
        var options = ServerTLSOptions(
            minimumVersion: .tls12, applicationProtocols: ProtocolNegotiation.offer(for: context.configuration.protocols))
        if let namedKeyExchangeGroups { options.keyExchangeGroups = namedKeyExchangeGroups }
        return options
    }

    /// Opens the listening socket and starts serving.
    ///
    /// - Returns: The address actually bound (useful with port zero).
    /// - Throws: ``HTTPServerError``. A server can be started once.
    public func start() async throws -> BoundAddress {
        let mayStart = lifecycle.withLockedValue { state -> Bool in
            guard case .new = state else { return false }
            state = .starting
            return true
        }
        guard mayStart else { throw HTTPServerError.alreadyStarted }
        let configuration = context.configuration
        let tls: ReloadableServerTLS?
        if let files = configuration.tls {
            do throws(ServerIdentityError) {
                tls = try ReloadableServerTLS(
                    identity: ServerIdentity(certificateChainPath: files.certificateChainPath, privateKeyPath: files.privateKeyPath),
                    options: tlsOptions,
                    now: { Date() })
            } catch {
                lifecycle.withLockedValue { $0 = .new }
                throw HTTPServerError.tlsIdentity(error)
            }
        } else {
            tls = nil
        }
        // Plaintext is for loopback. SwiftTLSKit decides what counts as exposed, so every server of the
        // owner's means the same by it.
        if BindExposure.classify(host: configuration.host, tlsConfigured: tls != nil).isExposedPlaintext {
            lifecycle.withLockedValue { $0 = .new }
            throw HTTPServerError.exposedPlaintext(host: configuration.host)
        }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: max(1, min(System.coreCount, 4)))
        let registry = ConnectionRegistry(
            maximum: configuration.limits.maximumConnections,
            refusalSlots: tls == nil ? ConnectionRegistry.defaultRefusalSlots : ConnectionRegistry.defaultTLSRefusalSlots)
        // Behind the PROXY protocol over TLS the balancer's header comes before the handshake, and a refusal reads nothing:
        // there a connection past the cap is closed unanswered.
        let canAnswerBusy = !(tls != nil && configuration.forwarding == .proxyProtocol)
        // In a box so that whoever stops the server can let go of it before the loops stop (see performShutdown).
        let quiescing = NIOLockedValueBox<ServerQuiescingHelper?>(ServerQuiescingHelper(group: group))
        let context = self.context
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    guard let helper = quiescing.withLockedValue({ $0 }) else { throw ChannelError.ioOnClosedChannel }
                    try channel.pipeline.syncOperations.addHandler(helper.makeServerChannelHandler(channel: channel))
                }
            }
            .serverChannelOption(.backlog, value: 256)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                // Past the cap a connection is told, with as little work as the server can manage: in plaintext at once and
                // unread (BusyRefusalHandler); over TLS after the handshake, in HTTP/1.1 or h2 as negotiated, from a smaller set of
                // slots because the handshake is the expensive part (PipelineBuilder.installBusyFuture).
                switch registry.admit(channel, mayRefuse: canAnswerBusy) {
                case .admitted:
                    channel.closeFuture.whenComplete { _ in registry.remove(channel) }
                    return PipelineBuilder.installFuture(on: channel, context: context, tls: tls)
                case .refuse:
                    channel.closeFuture.whenComplete { _ in registry.endRefusal() }
                    return PipelineBuilder.installBusyFuture(on: channel, context: context, tls: tls)
                case .drop:
                    return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
                }
            }
        let channel: any Channel
        do {
            channel = try await bootstrap.bind(host: configuration.host, port: Int(configuration.port)).get()
        } catch {
            quiescing.withLockedValue { $0 = nil }      // before the loops stop, as in performShutdown
            await Self.shutDown(group)
            lifecycle.withLockedValue { $0 = .stopped }
            throw HTTPServerError.bindFailed
        }
        lifecycle.withLockedValue { $0 = .running(Running(group: group, channel: channel, registry: registry, quiescing: quiescing, tls: tls)) }
        let local = channel.localAddress
        return BoundAddress(host: local?.ipAddress ?? configuration.host, port: local?.port ?? Int(configuration.port))
    }

    /// Takes a renewed certificate and key from the configured files, without a restart.
    ///
    /// New connections are served with the new identity; connections already open are not touched. The new
    /// files are validated completely first, and if they are unfit the old identity keeps being served and
    /// the outcome says so. Wire this to whatever signals a renewal (a hangup, a timer, an admin call); see
    /// SwiftTLSKit's `ReloadableServerTLS.reloadOnEach`.
    ///
    /// - Returns: What happened, or nil if the server is not running or serves no TLS.
    @discardableResult
    public func reloadTLS(_ mode: ReloadMode = .always) -> ReloadOutcome? {
        let tls: ReloadableServerTLS? = lifecycle.withLockedValue { state in
            guard case .running(let running) = state else { return nil }
            return running.tls
        }
        return tls?.reload(mode)
    }

    /// Stops serving, gracefully.
    ///
    /// The listening socket closes first, so no new connection is accepted. A connection with no request
    /// in progress closes at once; one in the middle of a request finishes it, answers with
    /// `Connection: close` and closes. After ``Limits/shutdownGrace``, anything still open is closed.
    /// Returns when every connection has ended and the server's threads are gone. Safe to call more than
    /// once, and from several tasks: all of them return when shutdown is complete.
    public func shutdown() async {
        let pending: Task<Void, Never>? = lifecycle.withLockedValue { state in
            switch state {
            case .running(let running):
                let task = Task { await self.performShutdown(running) }
                state = .stopping(task)
                return task
            case .stopping(let task):
                return task
            case .new, .starting, .stopped:
                return nil
            }
        }
        await pending?.value
    }

    private func performShutdown(_ running: Running) async {
        // Closes the listening socket, tells every open connection to quiesce, and completes when the last
        // of them has closed. The grace period is ours: when it ends, whatever is left is closed.
        let finished = running.group.next().makePromise(of: Void.self)
        var helper = running.quiescing.withLockedValue { box -> ServerQuiescingHelper? in
            defer { box = nil }
            return box
        }
        helper?.initiateShutdown(promise: finished)
        let grace = context.configuration.limits.shutdownGrace.timeAmount
        let deadline = running.group.next().scheduleTask(in: grace) { running.registry.closeAll() }
        await withCheckedContinuation { continuation in
            finished.futureResult.whenComplete { _ in continuation.resume() }
        }
        deadline.cancel()
        // The helper's `deinit` completes a promise on one of the group's loops, so it has to be gone before
        // the loops are. It would otherwise be released when this task ends, after they had stopped, and NIO
        // reports that (and says it will one day crash).
        helper = nil
        await Self.shutDown(running.group)
        lifecycle.withLockedValue { $0 = .stopped }
    }

    private static func shutDown(_ group: MultiThreadedEventLoopGroup) async {
        await withCheckedContinuation { continuation in
            group.shutdownGracefully { _ in continuation.resume() }
        }
    }
}
