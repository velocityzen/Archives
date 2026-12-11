// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "ArchiveKit",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "ArchiveKit", targets: ["ArchiveKit"]),
        // libarchive's C API, for the benchmarks in Benchmarks/, which write their archives with
        // it and extract them with libarchive alone to compare.
        .library(name: "CArchive", targets: ["CArchive"]),
    ],
    dependencies: [
        .package(url: "https://github.com/velocityzen/fp-swift.git", from: "4.9.0"),
        .package(url: "https://github.com/velocityzen/fp-swift-bracket.git", from: "3.0.3"),
        .package(url: "https://github.com/velocityzen/hegel-swift.git", from: "0.53.0"),
    ],
    targets: [
        .systemLibrary(name: "CArchive"),
        .target(
            name: "ArchiveKit",
            dependencies: [
                "CArchive",
                .product(name: "FP", package: "fp-swift"),
                .product(name: "FPBracket", package: "fp-swift-bracket"),
            ]
        ),
        // The tests' helper, which extracts in a process of its own, as the app does.
        .executableTarget(
            name: "ArchiveKitHelper",
            dependencies: ["ArchiveKit"]
        ),
        .testTarget(
            name: "ArchiveKitTests",
            dependencies: [
                "ArchiveKit",
                "ArchiveKitHelper",
                "CArchive",
                .product(name: "FP", package: "fp-swift"),
                .product(name: "FPBracket", package: "fp-swift-bracket"),
                .product(name: "HegelTesting", package: "hegel-swift"),
            ],
            resources: [.copy("Fixtures")]
        ),
    ]
)
