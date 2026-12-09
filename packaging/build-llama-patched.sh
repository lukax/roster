#!/bin/sh
# Build a relocatable copy of the pinned server with the capability patch.
set -eu
mode=${1:-online}
case "$mode" in offline|online) ;; *) exit 2;; esac
. "$(dirname "$0")/runtime.sh"
cache="$HOME/Library/Caches/LocalModels-build"
out="$cache/$patched_runtime"
mkdir -p "$cache"
[ ! -e "$out" ] || { printf '%s\n' "$out"; exit 0; }
# Publish verified inputs and the complete output by rename, never into a live cache entry.
work=$(mktemp -d "$cache/.llama-build.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
asset() { # filename sha256 url
  dest="$cache/$1"
  if [ -f "$dest" ] && printf '%s  %s\n' "$2" "$dest" | /usr/bin/shasum -a 256 -c - >/dev/null; then return; fi
  [ "$mode" = online ] || { echo "Offline: missing or corrupt $dest" >&2; exit 1; }
  /usr/bin/curl --disable --proto '=https' --proto-redir '=https' -fLsS "$3" -o "$work/$1"
  printf '%s  %s\n' "$2" "$work/$1" | /usr/bin/shasum -a 256 -c - >/dev/null
  mv -f "$work/$1" "$dest"
}
src_tar="llamacpp-src-$release.tar.gz"
asset "$src_tar" 1c4ba891dd2411e1f09cf1b3c914439a272a0aaffd13f7314a1e1aea1b1e2f8d \
    "https://github.com/ggml-org/llama.cpp/archive/refs/tags/$release.tar.gz"
cmake_tar=cmake-3.31.6-macos-universal.tar.gz
asset "$cmake_tar" 330b9514f5112e5ed4fb08b8b05803b776fd9b539a6ae12927d14dcc0ee2ba8d \
    "https://github.com/Kitware/CMake/releases/download/v3.31.6/$cmake_tar"
/usr/bin/tar -xzf "$cache/$src_tar" -C "$work"
/usr/bin/tar -xzf "$cache/$cmake_tar" -C "$work"
cmake="$work/cmake-3.31.6-macos-universal/CMake.app/Contents/bin/cmake"
src="$work/llama.cpp-$release"
/usr/bin/patch -F0 -p1 -d "$src" < "$(dirname "$0")/llama-capabilities.patch"
/usr/bin/patch -F0 -p1 -d "$src" < "$(dirname "$0")/llama-idle.patch"
/usr/bin/patch -F0 -p1 -d "$src" < "$(dirname "$0")/llama-idle-switch.patch"

# Use the matching upstream distribution: the source archive alone does not
# contain the chat frontend. Never fetch a floating UI during the CMake build.
ui_tar="llama-$release-ui.tar.gz"
asset "$ui_tar" 5808e23802e2933cee37d8ac9a38acf1c6d1163620bb254b33df088af5956bf9 \
    "https://github.com/ggml-org/llama.cpp/releases/download/$release/$ui_tar"
mkdir -p "$src/ui/apps/chat/dist"
/usr/bin/tar -xzf "$cache/$ui_tar" --strip-components 1 -C "$src/ui/apps/chat/dist"
build_command() {
  if [ "$mode" = offline ]; then
    /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$@"
  else
    "$@"
  fi
}
build_command "$cmake" -S "$src" -B "$work/build" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON -DCMAKE_INSTALL_RPATH=@loader_path \
    -DGGML_NATIVE=OFF -DGGML_METAL=ON -DLLAMA_OPENSSL=OFF -DBUILD_SHARED_LIBS=ON \
    -DLLAMA_BUILD_NUMBER="${release#b}" -DLLAMA_BUILD_COMMIT=1579b0254 \
    -DLLAMA_BUILD_UI=ON -DLLAMA_USE_PREBUILT_UI=OFF \
    -DFETCHCONTENT_FULLY_DISCONNECTED=ON -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF
build_command "$cmake" --build "$work/build" --target llama-ui-assets
ui_header="$work/build/ui/apps/chat/ui.h"
[ -f "$ui_header" ] && grep -q '^#define LLAMA_UI_HAS_ASSETS 1' "$ui_header" || {
  echo 'The pinned Web chat distribution was not embedded in the runtime.' >&2; exit 1;
}
build_command "$cmake" --build "$work/build" --target llama-server --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-8}"
mkdir "$work/output"
for image in $runtime_images; do
  /usr/bin/install -m 755 "$work/build/bin/$image" "$work/output/"
done
/usr/bin/install -m 644 "$src/LICENSE" "$work/output/LICENSE"
# mv into an existing directory would nest the second concurrent build in the first.
/usr/bin/perl -e 'rename($ARGV[0], $ARGV[1]) || -d $ARGV[1] || die "publish runtime: $!";' "$work/output" "$out"
printf '%s\n' "$out"