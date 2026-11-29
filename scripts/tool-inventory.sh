#!/bin/sh
# The Settings panel and repair CLI use the same read-only, offline diagnostic.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
app=${1:?Expected an app bundle path}
c="$app/Contents"; r="$c/Resources"
field() { /usr/bin/plutil -extract "$1" raw -o - "$2" 2>/dev/null; }
bad=0
app_version=$(field CFBundleShortVersionString "$c/Info.plist") || app_version=Unknown
printf 'Local Models: %s\n' "$app_version"
if [ "${2:-}" != --already-verified ] && ! /usr/bin/codesign --verify --strict --deep "$app" 2>/dev/null; then
  printf 'Installation incomplete or signature invalid. Restore the complete app before using its tools.\n'; exit 1
fi
if version=$(/usr/bin/env -i PATH="$PATH" HOME="$HOME" LC_ALL=C "$c/Helpers/llama-server" --version 2>&1); then
  printf '%s\n' "$version" | /usr/bin/awk '/^version:/{sub(/^version: */, "");print "llama.cpp: " $0;seen=1;exit} END {if(!seen) print "llama.cpp: installed (version not reported)"}'
else printf 'llama.cpp: cannot load the bundled server\n'; bad=1; fi
if [ -s "$r/runtime-kind" ]; then printf 'Runtime package: %s\n' "$(cat "$r/runtime-kind")"; fi
if ui=$(field webVersion "$r/tool-versions.plist") && [ -n "$ui" ]; then printf 'Llama Chat (embedded Web UI): %s\n' "$ui"
else printf 'Llama Chat (embedded Web UI): no verified asset inventory in this build\n'; bad=1; fi
if [ -x "$c/Helpers/model-admission" ] && [ -x "$r/scripts/models.sh" ]; then printf 'Model controls and memory checks: bundled with Local Models %s\n' "$app_version"
else printf 'Model controls or admission helper missing\n'; bad=1; fi
if [ -s "$r/WebChat.html" ]; then printf 'Browser continuation: bundled with Local Models %s\n' "$app_version"
else printf 'Browser continuation page missing\n'; bad=1; fi
exit "$bad"
