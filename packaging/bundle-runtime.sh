#!/bin/sh
# Build-time only. $1 is the empty staging .app; $2 is a private temporary directory.
set -eu
app=$1
work=$2
release=b12785
cache="$HOME/Library/Caches/LocalModels-build"
patched="$cache/llama-patched-$release"
if [ ! -d "$patched" ]; then
  # The app ships the patched llama-server (truthful /v1/models capabilities),
  # built on demand; fall back to the pinned upstream prebuilt only if this
  # machine cannot build it (no network, no toolchain).
  if ! "$(dirname "$0")/build-llama-patched.sh" >"$work/llama-build.log" 2>&1; then
    asset="llama-$release-bin-macos-arm64.tar.gz"
    sha=4ff7518d0482f73d1568e3a527c26be0197c282836f9e2363b621febe7af34e2
    mkdir -p "$cache"
    archive="$cache/$asset"
    verified() { printf '%s  %s\n' "$sha" "$1" | /usr/bin/shasum -a 256 -c - >/dev/null; }
    if [ ! -f "$archive" ] || ! verified "$archive"; then
      /usr/bin/curl --proto '=https' --proto-redir '=https' -fLSs \
        "https://github.com/ggml-org/llama.cpp/releases/download/$release/$asset" -o "$work/$asset"
      verified "$work/$asset" || { echo 'Upstream llama.cpp archive failed SHA-256 verification.' >&2; exit 1; }
      mv -f "$work/$asset" "$archive"
    fi
    /usr/bin/tar -xzf "$archive" -C "$work"
    src="$work/llama-$release"
  fi
fi
if [ -d "$patched" ]; then src="$patched"; fi
helpers="$app/Contents/Helpers"
licenses="$app/Contents/Resources/Licenses"
mkdir -p "$helpers" "$licenses"
# Every image in the flat layout uses @rpath names with an @loader_path runpath
# (the patched local build gets the runpath from build-llama-patched.sh; the
# upstream release ships with it). Copy only the server dependency closure
# (including the Metal backend with its embedded Metal library).
for image in llama-server libllama-server-impl.dylib libllama-common.1.dylib libmtmd.1.dylib libllama.1.dylib \
    libggml.1.dylib libggml-base.1.dylib libggml-cpu.1.dylib libggml-blas.1.dylib libggml-metal.1.dylib libggml-rpc.1.dylib; do
  [ -f "$src/$image" ] || { echo "skipping missing $image" >&2; continue; }
  /usr/bin/install -m 755 "$src/$image" "$helpers/$image"
  if [ "${CODESIGN_IDENTITY:--}" = - ]; then
    # Ad-hoc signatures have no shared Team ID for hardened library validation.
    /usr/bin/codesign --force --sign - "$helpers/$image"
  else
    /usr/bin/codesign --force --options runtime --sign "$CODESIGN_IDENTITY" "$helpers/$image"
  fi
done
cp "$src/LICENSE" "$licenses/llama.cpp-LICENSE.txt"
cp "$(dirname "$0")/Runtime-Notices.txt" "$licenses/"
