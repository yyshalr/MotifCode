// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MotifCode",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "MotifCore", targets: ["MotifCore"]),
        .executable(name: "MotifCode", targets: ["MotifCodeApp"])
    ],
    targets: [
        .target(
            name: "MotifCore",
            path: "Sources/MotifCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "MotifCodeApp",
            dependencies: ["MotifCore"],
            path: "Sources/MotifCodeApp",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "MotifCoreTests",
            dependencies: ["MotifCore"],
            path: "Tests/MotifCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
