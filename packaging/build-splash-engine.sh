#!/bin/sh
# Rebuild the release commit's native target only, not its installer or server.
set -eu
[ "$#" = 2 ] || { echo 'usage: build-splash-engine.sh online|offline RESOURCES_DIRECTORY' >&2; exit 2; }
mode=$1
case "$mode" in online|offline) ;; *) exit 2;; esac
commit=5c70870d77156074615081e173eecc09db3fee31
sha=44c7e2dc70b8a12f345a1996097f2df1af9cb6588d196f5f5a538abb2e365899
cache="$HOME/Library/Caches/LocalModels-build"
mkdir -p "$cache"
work=$(mktemp -d "$cache/.splash-build.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
# Never compile a mutable checkout, cached binary, or unverified archive.
. "$(dirname "$0")/build-inputs.sh"
archive="splash-src-$commit.tar.gz"
asset "$archive" "$sha" "https://codeload.github.com/incoai/splash/tar.gz/$commit"
/usr/bin/tar -xzf "$cache/$archive" --strip-components 1 -C "$work"
/usr/bin/patch -F0 -p1 -d "$work" < "$(dirname "$0")/splash-live-timings.patch"
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-version)
/usr/bin/perl -Mversion -e 'exit !(version->parse("v".$ARGV[0]) >= version->parse("v26.4"))' "$sdk" &&
  /usr/bin/xcrun -sdk macosx metal --version >/dev/null || {
  echo 'Building the portable app requires Xcode with macOS SDK 26.4+ and its Metal Toolchain. To run Roster without Xcode, use the release DMG.' >&2
  exit 1
}
# The upstream build uses Xcode's Python for build identities; no Python files,
# site packages, interpreter or shell launcher are installed in the application.
/usr/bin/env -i HOME="$work" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="${TMPDIR:-/tmp}" \
  DEVELOPER_DIR="${DEVELOPER_DIR:-$(/usr/bin/xcode-select -p)}" PYTHONNOUSERSITE=1 \
  /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' \
  /usr/bin/make -C "$work" -j"${CMAKE_BUILD_PARALLEL_LEVEL:-8}" BUILD_ID_PYTHON=/usr/bin/python3 platform-check all
out="$2/splash-engine"
mkdir "$out"
/usr/bin/install -m 755 "$work/build/splash" "$out/splash"
/usr/bin/install -m 644 "$work/build/splash.metallib" "$work/build/host-step.metallib" "$work/LICENSE" "$work/THIRD_PARTY_NOTICES" "$out/"
printf '\nRoster builds Splash 1.7.8 (%s) with a local wire protocol modification to report native decode timing with each token batch.\n' "$commit" >> "$out/THIRD_PARTY_NOTICES"
