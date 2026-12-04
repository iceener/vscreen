// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "vscreen",
    platforms: [.macOS("26.0")],
    targets: [
        .target(
            name: "CPrivate",
            path: "Sources/CPrivate",
            linkerSettings: [.linkedLibrary("bsm")]
        ),
        .executableTarget(
            name: "vscreen",
            dependencies: ["CPrivate", "ServiceCore"],
            path: "Sources/vscreen"
        ),
        .executableTarget(
            name: "vscreen-fixture",
            path: "Sources/vscreen-fixture"
        ),
        .target(
            name: "ServiceCore",
            dependencies: ["CPrivate"],
            path: "Sources/ServiceCore"
        ),
        .testTarget(
            name: "ServiceCoreTests",
            dependencies: ["ServiceCore"],
            path: "Tests/ServiceCoreTests"
        ),
    ]
)
