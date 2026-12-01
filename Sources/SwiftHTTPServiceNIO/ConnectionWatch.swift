// ConnectionWatch.swift
// SwiftHTTPServiceNIO
//
// Telling the server about a connection that ended without a request: a failed handshake, or an early close.

import NIOCore
import NIOTLS
import SwiftHTTPService

/// Watches one connection from its first handler after TLS (or its first, for plaintext), and tells
/// ``RefusalHooks/connection`` once if the connection ends without a request having reached a handler.
///
/// It reads nothing the peer sent: only the TLS handshake's completion and negotiated protocol (to name the HTTP
/// version), and the end of the connection. The error that ended it is passed on and not looked at. The request
/// side is told by the handlers through the connection's shared ``ConnectionIdentity``, which is what makes this
/// right for HTTP/1.1, HTTP/2 and the PROXY protocol alike: a refused request counts as a request.
///
/// The connection ends in `channelInactive` whether it closed cleanly, was reset or failed, so the order in which an
/// error and the close arrive does not matter.
// Justification: a channel handler is confined to its event loop; its state is touched only there.
final class ConnectionWatch: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = NIOAny

    private let server: ServerContext
    private let identity: ConnectionIdentity
    private var handshakeVersion: HTTPProtocolVersion?
    private var handshakeCompleted = false
    private var told = false

    init(server: ServerContext, identity: ConnectionIdentity) {
        self.server = server
        self.identity = identity
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case TLSUserEvent.handshakeCompleted(let negotiated) = event {
            handshakeCompleted = true
            handshakeVersion = negotiated == "h2" ? .http2 : .http1_1
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        tell(context: context)
        context.fireChannelInactive()
    }

    private func tell(context: ChannelHandlerContext) {
        guard !told else { return }
        told = true
        guard !identity.sawRequest, let hook = server.refusals.connection else { return }
        let peer = context.remoteAddress?.ipAddress
        // No request was read, so there is no X-Forwarded-For: the client is the PROXY header's, or the peer.
        let remote = ClientAddress.resolve(peer: peer, proxied: identity.client, forwardedFor: [], configuration: server.configuration)
        let kind: ConnectionEvent = server.overTLS && !handshakeCompleted ? .tlsHandshakeFailed : .closedEarly
        hook(ConnectionRecord(kind: kind, peerAddress: peer, remoteAddress: remote, httpVersion: handshakeVersion))
    }
}
