// swift-tools-version: 6.4

import PackageDescription

/// Built as ArchiveKit is: in Swift 6, with a nonisolated async function running on its
/// caller's actor.
let swiftSettings: [SwiftSetting] = [.enableUpcomingFeature("NonisolatedNonsendingByDefault")]

// A separate package, so ArchiveKit itself never depends on the benchmark package: run
// `swift package benchmark` from this directory.
let package = Package(
    name: "ArchiveKitBenchmarks",
    // ArchiveKit's minimum.
    platforms: [.macOS("27.0")],
    dependencies: [
        .package(name: "ArchiveKit", path: ".."),
        .package(url: "https://github.com/ordo-one/benchmark", .upToNextMajor(from: "1.38.1")),
    ],
    targets: [
        .target(
            name: "BenchmarkSupport",
            dependencies: [
                .product(name: "ArchiveKit", package: "ArchiveKit"),
                .product(name: "CArchive", package: "ArchiveKit"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            swiftSettings: swiftSettings
        ),
        // The helper ProcessBenchmarks extracts in, as the app extracts in itself.
        .executableTarget(
            name: "ExtractionHelper",
            dependencies: [.product(name: "ArchiveKit", package: "ArchiveKit")],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)

// Each suite is its own executable under Benchmarks/, which is where the benchmark plugin finds
// them.
for suite in ["ShapeBenchmarks", "FormatBenchmarks", "ProcessBenchmarks"] {
    package.targets.append(
        .executableTarget(
            name: suite,
            dependencies: [
                "BenchmarkSupport",
                .product(name: "ArchiveKit", package: "ArchiveKit"),
                .product(name: "Benchmark", package: "benchmark"),
            ]
                + (suite == "ProcessBenchmarks" ? ["ExtractionHelper"] : []),
            path: "Benchmarks/\(suite)",
            swiftSettings: swiftSettings,
            plugins: [
                .plugin(name: "BenchmarkPlugin", package: "benchmark")
            ]
        )
    )
}
