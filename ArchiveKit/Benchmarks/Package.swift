// swift-tools-version: 6.4

import PackageDescription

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
            ]
        ),
        // The helper ProcessBenchmarks extracts in, as the app extracts in itself.
        .executableTarget(
            name: "ExtractionHelper",
            dependencies: [.product(name: "ArchiveKit", package: "ArchiveKit")]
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
            plugins: [
                .plugin(name: "BenchmarkPlugin", package: "benchmark")
            ]
        )
    )
}
