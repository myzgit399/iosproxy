// swift-tools-version:5.9
import PackageDescription

// The proxy core is pure Foundation + Network.framework, so it also builds and
// runs on macOS. That lets CI execute real HTTP / CONNECT tests against it
// with `swift test`, instead of only compiling the iOS app.
let package = Package(
    name: "ProxyCore",
    platforms: [.macOS(.v12)],
    products: [
        .library(name: "ProxyCore", targets: ["ProxyCore"])
    ],
    targets: [
        .target(
            name: "ProxyCore",
            path: "ProxyServer/ProxyServer",
            sources: [
                "HTTPProxyServer.swift",
                "ConnectionReader.swift",
                "HeaderBag.swift",
                "HTTPBytes.swift",
                "ProxyError.swift",
                "ProxyState.swift",
                "NetUtils.swift"
            ]
        ),
        .testTarget(
            name: "ProxyCoreTests",
            dependencies: ["ProxyCore"],
            path: "Tests/ProxyCoreTests"
        )
    ]
)
