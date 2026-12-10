// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "mlx-worker",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "mlx-worker", targets: ["MLXWorker"])
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", revision: "2c84bb2bc07407503ed805578b3b47e311875483", traits: []),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0")
    ],
    targets: [
        .executableTarget(
            name: "MLXWorker",
            dependencies: [
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers")
            ]
        )
    ]
)
