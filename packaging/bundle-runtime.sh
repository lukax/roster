#!/bin/sh
# Build-time only. $1 is the staging app; $2 is its private work directory.
set -eu
app=$1
work=$2
mode=${3:-online}
packaging=$(dirname "$0")
. "$packaging/runtime.sh"
cache="$HOME/Library/Caches/LocalModels-build"
patched="$cache/$patched_runtime"
resources="$app/Contents/Resources"
helpers="$app/Contents/Helpers"
licenses="$resources/Licenses"
mkdir -p "$helpers" "$licenses"
kind=portable
case "$mode" in
  host-only)
    if recognized_app "$installed_app"; then
      installed=$installed_app
      verify_app "$installed" "$work/existing-help"
      # If both names exist, don't lose the only capability-enabled runtime.
      if ! has_capabilities "$work/existing-help" && recognized_app "$legacy_app" &&
         installed_capabilities "$legacy_app" "$work/legacy-help"; then
        installed=$legacy_app
        verify_app "$installed" "$work/existing-help"
      fi
    else
      installed=$legacy_app
      verify_app "$installed" "$work/existing-help"
    fi
    src="$installed/Contents/Helpers"
    cp -R "$installed/Contents/Resources/Licenses/." "$licenses/"
    kind=host-only
    ;;
  offline|online)
    if [ "$mode" = online ] && [ ! -d "$patched" ]; then
      if ! "$packaging/build-llama-patched.sh" online >"$work/llama-build.log" 2>&1; then
        echo 'Patched build unavailable; using pinned upstream (no capability overrides):' >&2
        tail -n 8 "$work/llama-build.log" >&2
      fi
    fi
    if [ -d "$patched" ]; then
      src="$patched"
    else
      asset="llama-$release-bin-macos-arm64.tar.gz"
      sha=3eca6041c3a4e1a42c56136c34b88c55f5dc52028b8947f3e688548de1d7b1c9
      archive="$cache/$asset"
      verified() { printf '%s  %s\n' "$sha" "$1" | /usr/bin/shasum -a 256 -c - >/dev/null; }
      if [ ! -f "$archive" ] || ! verified "$archive"; then
        [ "$mode" = online ] || fail "Offline: missing or corrupt $archive. Restore a trusted Roster ZIP with --restore, or supply the pinned archive (SHA-256 $sha)."
        mkdir -p "$cache"
        /usr/bin/curl --disable --proto '=https' --proto-redir '=https' -fLSs \
          "https://github.com/ggml-org/llama.cpp/releases/download/$release/$asset" -o "$work/$asset"
        verified "$work/$asset" || fail 'Upstream llama.cpp archive failed SHA-256 verification.'
        mv -f "$work/$asset" "$archive"
      fi
      /usr/bin/tar -xzf "$archive" -C "$work"
      src="$work/llama-$release"
    fi
    cp "$src/LICENSE" "$licenses/llama.cpp-LICENSE.txt"
    cp "$packaging/Runtime-Notices.txt" "$licenses/"
    ;;
  *) fail "Unknown runtime packaging mode: $mode";;
esac
require_images "$src"
sh "$packaging/build-runtime-tool.sh" "$work/runtime-tool"
"$work/runtime-tool" stage "$src" "$helpers" "$licenses" "$kind" $runtime_images
server_help "$helpers" "$work/server-help"
# Inventory the served assets before the enclosing app's signature seals the plist.
"$work/runtime-tool" probe "$helpers/llama-server" "$resources/tool-versions.plist" "$work" "$release" || {
  if [ "$kind" = host-only ]; then
    echo 'To upgrade the installed runtime, run ./install.sh --no-open without --reuse-installed-runtime.' >&2
  fi
  exit 1
}
if grep -q -- '--warm-slots-on-sleep' "$work/server-help"; then
  printf '%s\n' "$release" >"$resources/llama-idle-cache"
elif [ "$src" = "$patched" ]; then
  fail "Patched cache $patched does not support idle slot checkpoints."
fi
if has_capabilities "$work/server-help"; then
  printf '%s\n' "$release" >"$resources/llama-capabilities"
elif [ "$src" = "$patched" ]; then
  fail "Patched cache $patched does not support --capabilities; move it aside and rebuild."
else
  echo 'Bundled upstream server: saved capability overrides will not be applied.' >&2
fi
printf '%s\n' "$kind $release" >"$resources/runtime-kind"
