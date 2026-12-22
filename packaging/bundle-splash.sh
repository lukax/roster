#!/bin/sh
# Stage the standard portable worker against the exact bundled llama ABI.
set -eu
[ "$#" = 3 ] || exit 2
app=$1
work=$2/splash-worker-build
mode=$3
case "$mode" in offline|online) ;; *) exit 2;; esac
repo=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
. "$repo/packaging/runtime.sh"
helpers="$app/Contents/Helpers"
src="$repo/workers/splash-worker"
cache="$HOME/Library/Caches/LocalModels-build"
. "$repo/packaging/build-inputs.sh"
mkdir "$work"
llama_source
/usr/bin/tar -xzf "$cache/$src_tar" -C "$work"
llama="$work/llama.cpp-$release"
# Keep the bridge's struct layouts in lockstep with the patched runtime too.
if [ -f "$app/Contents/Resources/llama-idle-cache" ]; then
  for patch in llama-capabilities llama-idle llama-idle-switch llama-dflash2-tap llama-metal-k512; do
    /usr/bin/patch -F0 -p1 -d "$llama" < "$repo/packaging/$patch.patch"
  done
fi
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
resources="$app/Contents/Resources"
"$repo/packaging/build-splash-engine.sh" "$mode" "$resources"
/usr/bin/xcrun clang++ -std=c++17 -O2 -arch arm64 -mmacosx-version-min=26.4 -I"$llama/include" -I"$llama/ggml/include" -I"$llama/common" -I"$llama/src" -I"$llama/vendor" -c "$src/EngineBridge.cpp" -o "$work/EngineBridge.o"
/usr/bin/xcrun swiftc -parse-as-library -O -target arm64-apple-macos26.4 -import-objc-header "$src/EngineBridge.h" "$src"/*.swift "$repo/src/Inference/SplashCapacity.swift" "$repo/src/Inference/SplashPackage.swift" "$repo/workers/mlx-worker/Sources/MLXWorker/WorkerHTTPFramer.swift" "$work/EngineBridge.o" "$helpers/libllama.1.dylib" "$helpers/libllama-common.1.dylib" -lc++ -Xlinker -rpath -Xlinker @loader_path -o "$helpers/splash-worker"
identity=${CODESIGN_IDENTITY:--}
/usr/bin/codesign --force --options runtime ${timestamp:-} --sign "$identity" "$resources/splash-engine/splash"
# Ad-hoc binaries have no Team ID; macOS hardened library validation rejects
# even the app's own ad-hoc llama dylibs. Match llama-server on local builds,
# keep hardened library validation on Developer ID builds, and seal both.
if [ "$identity" = - ]; then set --
else set -- --options runtime; fi
/usr/bin/codesign --force "$@" ${timestamp:-} --sign "$identity" "$helpers/splash-worker"
