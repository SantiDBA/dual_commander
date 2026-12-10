// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "DualCommander",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "DualCommander",
            path: "Sources/DualCommander"
        ),
        .testTarget(
            name: "DualCommanderTests",
            dependencies: ["DualCommander"],
            path: "Tests/DualCommanderTests"
        ),
    ]
)
