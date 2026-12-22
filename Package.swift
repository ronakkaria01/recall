// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Recall",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1")],
    targets: [
        .target(name: "RecallCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(name: "RecallRunner", dependencies: ["RecallCore"]),
        .executableTarget(name: "RecallMCP", dependencies: ["RecallCore"]),
        .executableTarget(name: "RecallApp", dependencies: ["RecallCore"]),
        .testTarget(name: "RecallTests", dependencies: ["RecallCore", "RecallMCP"]),
    ]
)
