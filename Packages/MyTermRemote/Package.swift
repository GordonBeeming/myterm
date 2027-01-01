// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MyTermRemote",
    platforms: [.macOS(.v14), .iOS("26.0")],
    products: [.library(name: "MyTermRemote", targets: ["MyTermRemote"])],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.105.3"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.37.5"),
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.21.2"),
    ],
    targets: [
        .binaryTarget(name: "CMyTermApproval", path: ".approval/MyTermApproval.xcframework"),
        .target(name: "MyTermRemote", dependencies: [
            "CMyTermApproval",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOTLS", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
            .product(name: "X509", package: "swift-certificates"),
        ], linkerSettings: [.linkedLibrary("c++")]),
        .testTarget(name: "MyTermRemoteTests", dependencies: [
            "MyTermRemote",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOEmbedded", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
            .product(name: "X509", package: "swift-certificates"),
        ]),
    ]
)
