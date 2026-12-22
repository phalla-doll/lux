// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Lux",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "LuxCore", targets: ["LuxCore"]),
        .executable(name: "Lux", targets: ["Lux"]),
        .executable(name: "LuxHiDPIHelper", targets: ["LuxHiDPIHelper"])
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
        .executableTarget(
            name: "LuxHiDPIHelper",
            dependencies: ["LuxCore"],
            path: "Sources/LuxHiDPIHelper",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .testTarget(
            name: "LuxTests",
            dependencies: ["LuxCore", "Lux"],
            path: "Tests/LuxTests"
        )
    ]
)
