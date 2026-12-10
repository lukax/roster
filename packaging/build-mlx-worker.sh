#!/bin/sh
# Build the optional native mlx-swift worker helper (ADR-0002) using Xcode's Metal toolchain.
set -eu
cd "$(dirname "$0")/.."

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

xcrun metal --version >/dev/null 2>&1 || {
  echo "Metal Toolchain is required to compile MLX shaders. Run: DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -downloadComponent MetalToolchain" >&2
  exit 1
}

cache="$HOME/Library/Caches/LocalModels-build/mlx-worker-arm64"
derived="$HOME/Library/Caches/LocalModels-build/mlx-derived-data"
if [ "${1:-}" = "--clean" ]; then
  rm -rf "$derived"
fi
mkdir -p "$HOME/Library/Caches/LocalModels-build"

cd workers/mlx-worker
xcodebuild -scheme mlx-worker -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$derived" \
  -skipPackagePluginValidation \
  build

products="$derived/Build/Products/Release"
[ -x "$products/mlx-worker" ] || { echo "Build did not produce mlx-worker binary." >&2; exit 1; }

stage=$(mktemp -d "$HOME/Library/Caches/LocalModels-build/.mlx-stage.XXXXXXXX")
cp "$products/mlx-worker" "$stage/mlx-worker"
if [ -d "$products/mlx-swift_Cmlx.bundle" ]; then
  cp -R "$products/mlx-swift_Cmlx.bundle" "$stage/mlx-swift_Cmlx.bundle"
fi
rm -rf "$cache"
mv "$stage" "$cache"
echo "Staged native mlx-worker at $cache"
