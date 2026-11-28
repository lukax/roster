#!/bin/sh
# Build the patched llama-server bundled with the app: the only change vs the
# pinned upstream release (b12785) is /v1/models capabilities, which upstream
# hardcodes to ["completion"] even for tool-capable chat models. Installing the
# app ships llama-server built from this script when its output is present;
# bundle-runtime.sh falls back to the pinned upstream prebuilt otherwise.
# Build-time only. Caches live in $HOME/Library/Caches/LocalModels-build.
set -eu
cache="$HOME/Library/Caches/LocalModels-build"
mkdir -p "$cache"
src_tar="$cache/llamacpp-src-b12785.tar.gz"
src_sha=6db4f1ca51e35f023da0740a9c58d8a5c08482a2bb37b1058a518bd936819790
cmake_tar="$cache/cmake-3.31.6-macos-universal.tar.gz"
cmake_sha=330b9514f5112e5ed4fb08b8b05803b776fd9b539a6ae12927d14dcc0ee2ba8d
out="$cache/llama-patched-b12785"
verified() { printf '%s  %s\n' "$2" "$1" | /usr/bin/shasum -a 256 -c - >/dev/null; }
fetch() { # url dest sha
  /usr/bin/curl --proto '=https' --proto-redir '=https' -fLsS "$1" -o "$2"
  verified "$2" "$3" || { echo "SHA-256 mismatch for $1" >&2; exit 1; }
}
if [ ! -f "$cmake_tar" ]; then fetch "https://github.com/Kitware/CMake/releases/download/v3.31.6/cmake-3.31.6-macos-universal.tar.gz" "$cmake_tar" "$cmake_sha"; fi
cmake_root="$cache/cmake-3.31.6-macos-universal"
if [ ! -d "$cmake_root/CMake.app" ]; then /usr/bin/tar -xzf "$cmake_tar" -C "$cache"; fi
cmake="$cmake_root/CMake.app/Contents/bin/cmake"
if [ ! -f "$src_tar" ]; then fetch "https://github.com/ggml-org/llama.cpp/archive/refs/tags/b12785.tar.gz" "$src_tar" "$src_sha"; fi
if [ ! -d "$out" ]; then
  work=$(mktemp -d "$TMPDIR/llama-patched.XXXXXXXX")
  trap 'rm -rf "$work"' EXIT
  /usr/bin/tar -xzf "$src_tar" -C "$work"
  src="$work/llama.cpp-b12785"
  /usr/bin/patch -p1 -d "$src" < "$(dirname "$0")/llama-capabilities.patch" >/dev/null
  "$cmake" -S "$src" -B "$work/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
      -DGGML_METAL=ON -DLLAMA_CURL=OFF -DBUILD_SHARED_LIBS=ON
  "$cmake" --build "$work/build" --config Release --target llama-server -j
  mkdir -p "$out"
  # Flat layout with a single @loader_path rpath, mirroring the upstream release.
  for image in "$work/build"/bin/llama-server "$work/build"/bin/*.dylib; do
    [ -f "$image" ] && /usr/bin/install -m 755 "$image" "$out/"
  done
  /usr/bin/install -m 644 "$src/LICENSE" "$out/LICENSE"
fi
# The build tree's rpath is gone once the images sit flat in the app. The
# @loader_path runpath is idempotent; the final ad-hoc signature must come last.
for image in "$out"/*; do
  /usr/bin/install_name_tool -add_rpath @loader_path "$image" 2>/dev/null || true
  /usr/bin/codesign --force --sign - "$image"
done
echo "$out"