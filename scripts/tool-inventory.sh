#!/bin/sh
# Read-only, offline inventory for Settings and `repair.sh doctor`.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
app=${1:?Expected an app bundle path}
c="$app/Contents"; r="$c/Resources"; mode=${2:-doctor}
field() { /usr/bin/plutil -extract "$1" raw -o - "$2" 2>/dev/null; }
case "$mode" in doctor|--verified-records) ;; *) exit 2;; esac
bad=0
record() {
  # Stable component ID, human-readable CLI label, outcome, single-line detail.
  if [ "$mode" = --verified-records ]; then
    printf '%s\t%s\t%s\n' "$1" "$3" "$4"
  else
    printf '%s [%s]: %s\n' "$2" "$3" "$4"
  fi
  if [ "$3" = failed ]; then bad=1; fi
}
if [ "$mode" = doctor ]; then
  app_version=$(field CFBundleShortVersionString "$c/Info.plist") || app_version=Unknown
  printf 'Local Models: %s\n' "$app_version"
  if ! /usr/bin/codesign --verify --strict --deep "$app"; then
    record signature 'App signature' failed 'Installation incomplete or signature invalid. No bundled tools were run. Restore the complete app from a trusted backup.'
    exit 1
  fi
  record signature 'App signature' ready 'The signed app and its bundled files passed verification.'
fi
# Settings verifies the enclosing signature before it ever invokes this script.
if [ ! -f "$c/Helpers/llama-server" ] || [ ! -x "$c/Helpers/llama-server" ]; then
  record server 'llama.cpp server' failed 'llama-server is missing or not executable.'
elif version=$(/usr/bin/env -i PATH="$PATH" HOME="$HOME" LC_ALL=C "$c/Helpers/llama-server" --version 2>&1); then
  version=$(printf '%s\n' "$version" | /usr/bin/awk '/^version:/{sub(/^version: */, ""); gsub(/[[:cntrl:]]/, " "); print substr($0,1,160); exit}')
  record server 'llama.cpp server' ready "${version:-Bundled server loaded; version not reported.}"
else
  status=$?
  reason=$(printf '%s\n' "$version" | /usr/bin/awk 'NF {gsub(/[[:cntrl:]]/, " "); print substr($0,1,240); exit}')
  record server 'llama.cpp server' failed "The bundled server could not load (--version exited $status).${reason:+ $reason}"
fi
kind=
if [ -f "$r/runtime-kind" ]; then IFS= read -r kind <"$r/runtime-kind" || :; fi
case "$kind" in
  'portable b'[0-9]*|'host-only b'[0-9]*) record package 'Runtime package' ready "$kind";;
  *) record package 'Runtime package' failed 'The runtime package identifier is missing or unrecognized.';;
esac
if ui=$(field webVersion "$r/tool-versions.plist") && [ -n "$ui" ]; then
  record chat 'Llama Chat (embedded Web UI)' ready "$ui"
else record chat 'Llama Chat (embedded Web UI)' failed 'The signed inventory is missing the embedded web assets version.'; fi
if [ -f "$r/scripts/models.sh" ] && [ -x "$r/scripts/models.sh" ] && [ -f "$r/scripts/deepseek/run.sh" ] && [ -r "$r/scripts/deepseek/run.sh" ]; then
  record controls 'Model controls' ready 'Bundled model control and launch scripts are installed.'
else record controls 'Model controls' failed 'A bundled model control or launch script is missing or inaccessible.'; fi
if [ -f "$c/Helpers/model-admission" ] && [ -x "$c/Helpers/model-admission" ]; then
  record admission 'Memory admission helper' ready 'The helper that checks whether a model fits in memory is installed.'
else record admission 'Memory admission helper' failed 'model-admission is missing or not executable.'; fi
if [ -f "$r/WebChat.html" ] && [ -r "$r/WebChat.html" ] && [ -s "$r/WebChat.html" ]; then
  record browser 'Browser continuation' ready 'The bundled page for continuing a chat in your browser is installed.'
else record browser 'Browser continuation' failed 'WebChat.html is missing, empty, or unreadable.'; fi
if [ "$mode" = doctor ] && [ "$bad" != 0 ]; then
  printf 'Stop models and quit Local Models, then reinstall the complete app from a trusted offline copy.\n'
fi
exit "$bad"
