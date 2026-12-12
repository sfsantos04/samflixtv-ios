// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SamflixCore",
    platforms: [.iOS(.v16), .tvOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "SamflixCore", targets: ["SamflixCore"])
    ],
    targets: [
        .target(
            name: "SamflixCore",
            path: "Sources/SamflixCore",
            swiftSettings: [.unsafeFlags(["-warn-concurrency"], .when(platforms: [.iOS, .macOS]))]
        ),
        .testTarget(
            name: "SamflixCoreTests",
            dependencies: ["SamflixCore"],
            path: "Tests/SamflixCoreTests"
        )
    ]
)
