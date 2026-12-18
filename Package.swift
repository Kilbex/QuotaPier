// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuotaPier",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "QuotaPierKit", targets: ["QuotaPierKit"]),
        .executable(name: "quotapier", targets: ["QuotaPierCLI"]),
    ],
    targets: [
        .target(
            name: "QuotaPierKit",
            path: "Sources/QuotaPierKit"
        ),
        .executableTarget(
            name: "QuotaPierCLI",
            dependencies: ["QuotaPierKit"],
            path: "Sources/QuotaPierCLI"
        ),
        .testTarget(
            name: "QuotaPierTests",
            dependencies: ["QuotaPierKit"],
            path: "Tests/QuotaPierTests"
        ),
    ]
)
