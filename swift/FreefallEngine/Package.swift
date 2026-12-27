// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "FreefallEngine",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "FreefallCore", targets: ["FreefallCore"]),
        .executable(name: "freefall-engine", targets: ["FreefallEngine"]),
        .executable(name: "freefall-app", targets: ["FreefallApp"]),
        .executable(name: "freefall-core-tests", targets: ["FreefallCoreTests"])
    ],
    targets: [
        .target(
            name: "FreefallCore",
            path: "Sources/FreefallCore"
        ),
        .executableTarget(
            name: "FreefallEngine",
            dependencies: ["FreefallCore"],
            path: "Sources/FreefallEngine",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .executableTarget(
            name: "FreefallApp",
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
