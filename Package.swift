// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Lux",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Lux", targets: ["Lux"])
    ],
    targets: [
        .executableTarget(
            name: "Lux",
            path: "Sources/Lux",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
