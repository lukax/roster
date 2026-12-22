#!/bin/sh
# Reuse the Release modules and Metal library built by packaging/build-mlx-worker.sh.
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
derived="$HOME/Library/Caches/LocalModels-build/mlx-derived-data"
products="$derived/Build/Products/Release"
sources="$derived/SourcePackages/checkouts"
if [ ! -d "$products/mlx-swift_Cmlx.bundle" ]; then
    echo 'Run sh packaging/build-mlx-worker.sh first.' >&2
    exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ln -s "$products/mlx-swift_Cmlx.bundle" "$work/"
xcrun swiftc -O -parse-as-library -I "$products" \
    -I "$sources/mlx-swift/Source/Cmlx/include" \
    -I "$sources/swift-numerics/Sources/_NumericsShims/include" \
    -framework Metal -framework Accelerate -lc++ \
    "$products"/Cmlx.o "$products"/MLX.o "$products"/MLXNN.o \
    "$products"/ComplexModule.o "$products"/RealModule.o "$products"/Numerics.o \
    "$products"/_NumericsShims.o workers/mlx-worker/Sources/MLXWorker/Qwen4Fast.swift \
    workers/mlx-worker/Sources/MLXWorker/Qwen4HCMix.swift tests/bench_mlx_qwen4.swift -o "$work/bench"
"$work/bench"
