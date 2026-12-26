// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DiskTools",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "DiskTools",
            path: "Sources/DiskTools"
        )
    ]
)
