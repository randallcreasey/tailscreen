// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TailScreen",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TailScreenCore", targets: ["TailScreenCore"]),
        .executable(name: "TailScreen", targets: ["TailScreen"])
    ],
    targets: [
        .target(
            name: "TailScreenCore",
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedFramework("Security"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Network"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "TailScreen",
            dependencies: ["TailScreenCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices")
            ]
        ),
        .testTarget(
            name: "TailScreenTests",
            dependencies: ["TailScreenCore"]
        )
    ]
)
