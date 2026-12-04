// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "JoyConBridge",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "JoyConBridge",
            path: "Sources/JoyConBridge"
        )
    ]
)
