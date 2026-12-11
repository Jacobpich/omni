// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "OmniConnect",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "OmniConnect",
            path: "Sources/OmniConnect"
        )
    ]
)
