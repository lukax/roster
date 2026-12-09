// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "mlx-worker",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "mlx-worker", targets: ["MLXWorker"])
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", from: "2.25.0")
    ],
    targets: [
        .executableTarget(
            name: "MLXWorker",
            dependencies: [
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm")
            ]
        )
    ]
)
