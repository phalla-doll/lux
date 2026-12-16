// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Lux",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "LuxCore", targets: ["LuxCore"]),
        .executable(name: "Lux", targets: ["Lux"])
    ],
    targets: [
        .target(
            name: "LuxCore",
            path: "Sources/LuxCore"
        ),
        .executableTarget(
            name: "Lux",
            dependencies: ["LuxCore"],
            path: "Sources/Lux",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "LuxTests",
            dependencies: ["LuxCore"],
            path: "Tests/LuxTests"
        )
    ]
)
