// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EdgeDock",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "EdgeDock", targets: ["EdgeDock"])
    ],
    targets: [
        .executableTarget(
            name: "EdgeDock",
            path: "Sources/EdgeDock"
        )
    ]
)
