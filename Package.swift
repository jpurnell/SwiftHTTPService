// swift-tools-version: 6.2
// legibility:description: A small, safe kit for serving a JSON API over HTTP/1.1 — routing, middleware, problem details, conditional requests, validated configuration, and a bounded transport.
//
// 6.2 rather than the toolchain that happens to be installed: consumers build in CI and deploy to hosts
// that may be a release behind, and a manifest newer than the compiler fails at resolution.

import PackageDescription

let package = Package(
    name: "SwiftHTTPService",
    // Nothing here is Apple-only. CI builds and runs the tests on Linux (a swift:6.2 container); the 0.8.1 changelog records it green on 2026-11-10.
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        // The core: no sockets, no NIO. Routing and middleware are pure and tested without a network.
        .library(
            name: "SwiftHTTPService",
            targets: ["SwiftHTTPService"]
        ),
        // The transport: HTTP/1.1 over TCP and TLS, with the limits and the lifecycle. Kept a separate
        // product so a consumer that brings its own transport links no NIO.
        .library(
            name: "SwiftHTTPServiceNIO",
            targets: ["SwiftHTTPServiceNIO"]
        ),
    ],
    dependencies: [
        // Apple's: the core takes swift-http-types; the transport target adds swift-nio and swift-nio-extras.
        // The core stays free of NIO.
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.3.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.102.0"),
        .package(url: "https://github.com/apple/swift-nio-extras.git", from: "1.35.0"),
        // The transport's HTTP/2: frames, streams and flow control. Transport target only.
        .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.46.0"),
        // The owner's own, and only the transport target's: it loads and judges the server's TLS identity,
        // reloads a renewed certificate, and classifies a bind as exposed plaintext. Up to the next minor only: this kit's
        // API exposes its `ReloadMode` and `ReloadOutcome`, so a new SwiftTLSKit minor is moved to with a release of this kit.
        .package(url: "git@github.com:jpurnell/SwiftTLSKit.git", .upToNextMinor(from: "2.0.0")),
        // Test target only, and already in the graph through SwiftTLSKit: the key-exchange tests need a client that is not
        // SwiftTLSKit's, offering groups SwiftTLSKit will not, to ask what the server refuses. The floor is SwiftTLSKit's.
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.6"),
        .package(url: "https://github.com/swiftlang/swift-docc-plugin", from: "1.4.3"),
    ],
    targets: [
        .target(
            name: "SwiftHTTPService",
            dependencies: [
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ]
        ),
        .target(
            name: "SwiftHTTPServiceNIO",
            dependencies: [
                "SwiftHTTPService",
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOExtras", package: "swift-nio-extras"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "NIOHPACK", package: "swift-nio-http2"),
                .product(name: "SwiftTLSKit", package: "SwiftTLSKit"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ]
        ),
        .testTarget(
            name: "SwiftHTTPServiceNIOTests",
            dependencies: [
                "SwiftHTTPServiceNIO",
                "SwiftHTTPService",
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "NIOHPACK", package: "swift-nio-http2"),
                .product(name: "NIOExtras", package: "swift-nio-extras"),
                .product(name: "SwiftTLSKit", package: "SwiftTLSKit"),
                // Test targets only: certificates generated when the tests run, so no key is checked in.
                .product(name: "SwiftTLSKitTestSupport", package: "SwiftTLSKit"),
                // Only for the bare client in the key-exchange tests (KeyExchangeGroupTests); never linked into the library.
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                // Only to pin down why the bridge is not used (ExtrasBridgeAssumptionTests); never linked into the library.
                .product(name: "NIOHTTPTypesHTTP1", package: "swift-nio-extras"),
                .product(name: "NIOHTTPTypes", package: "swift-nio-extras"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ]
        ),
        .testTarget(
            name: "SwiftHTTPServiceTests",
            dependencies: ["SwiftHTTPService"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ]
        ),
    ]
)
