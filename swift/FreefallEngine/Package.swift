// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "FreefallEngine",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "FreefallCore", targets: ["FreefallCore"]),
        .library(name: "FreefallEngineRuntime", targets: ["FreefallEngineRuntime"]),
        .executable(name: "freefall-engine", targets: ["FreefallEngine"]),
        .executable(name: "freefall-app", targets: ["FreefallApp"]),
        .executable(name: "freefall-core-tests", targets: ["FreefallCoreTests"])
    ],
    targets: [
        .target(
            name: "FreefallCore",
            path: "Sources/FreefallCore"
        ),
        .target(
            name: "FreefallEngineRuntime",
            dependencies: ["FreefallCore"],
            path: "Sources/FreefallEngineRuntime",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .executableTarget(
            name: "FreefallEngine",
            dependencies: ["FreefallCore", "FreefallEngineRuntime"],
            path: "Sources/FreefallEngine"
        ),
        .executableTarget(
            name: "FreefallApp",
            dependencies: ["FreefallEngineRuntime"],
            path: "Sources/FreefallApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .executableTarget(
            name: "FreefallCoreTests",
            dependencies: ["FreefallCore"],
            path: "Tests/FreefallCoreTests"
        )
    ]
)
