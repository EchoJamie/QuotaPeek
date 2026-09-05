// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "QuotaPeek",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "QuotaPeek", targets: ["QuotaPeek"])],
    targets: [
        .target(name: "QuotaPeekCore", resources: [.process("Resources")]),
        .executableTarget(name: "QuotaPeek", dependencies: ["QuotaPeekCore"], resources: [.process("Resources")]),
        .testTarget(name: "QuotaPeekCoreTests", dependencies: ["QuotaPeekCore"]),
        .testTarget(name: "QuotaPeekTests", dependencies: ["QuotaPeek"])
    ]
)
