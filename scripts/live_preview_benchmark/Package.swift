// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RetraceLivePreviewValidation",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "RetraceLivePreviewBenchmark", targets: ["LivePreviewBenchmark"])],
    dependencies: [.package(name: "Retrace", path: "../..")],
    targets: [.executableTarget(name: "LivePreviewBenchmark", dependencies: [
        .product(name: "App", package: "Retrace"), .product(name: "Processing", package: "Retrace"),
        .product(name: "Shared", package: "Retrace"), .product(name: "Database", package: "Retrace"),
        .product(name: "Storage", package: "Retrace")
    ]), .testTarget(name: "LivePreviewBenchmarkTests", dependencies: [
        "LivePreviewBenchmark", .product(name: "Shared", package: "Retrace")
    ])]
)
