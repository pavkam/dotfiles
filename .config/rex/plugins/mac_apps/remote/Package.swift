// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RexDesktop",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/kitknox/rootshell-vnc.git",
                 revision: "d92ebd12b8c68cc24ac29361a0e60b5236758dae"),
    ],
    targets: [
        .executableTarget(name: "RexDesktop", dependencies: [
            .product(name: "RFBProtocol", package: "rootshell-vnc"),
            .product(name: "RFBTransport", package: "rootshell-vnc"),
            .product(name: "RFBRendering", package: "rootshell-vnc"),
        ], path: "Sources", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "DesktopChecks", dependencies: ["RexDesktop"], path: "Tests",
                    swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
