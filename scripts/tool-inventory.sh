#!/bin/sh
# Read-only, offline inventory for Settings and `repair.sh doctor`.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin; LC_ALL=C; export PATH LC_ALL
app=${1:?Expected an app bundle path}
c="$app/Contents"; r="$c/Resources"; mode=${2:-doctor}
case "$mode" in doctor|--verified-records) ;; *) exit 2;; esac
# Use the inventory tool's own packaging contract, never the inspected app's
# copy. Settings verifies its enclosing bundle before invoking its signed tool.
tools=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
case "$tools" in
  */Contents/Resources/scripts) contract="$tools/../RecoveryKit/packaging/runtime.sh";;
  *) contract="$tools/../packaging/runtime.sh";;
esac
. "$contract"
bad=0
record() {
  if [ "$mode" = --verified-records ]; then
    printf '%s\t%s\t%s\n' "$1" "$3" "$4"
  else
    printf '%s [%s]: %s\n' "$2" "$3" "$4"
  fi
  if [ "$3" = failed ]; then bad=1; fi
}
advice() {
  printf '%s\n' 'Stop your models and quit Roster before reinstalling from a trusted offline copy: ./repair.sh restore /path/to/trusted-recovery.zip. Keep your model weights in place.'
  if [ "$app" != "$HOME/Applications/Roster.app" ]; then
    printf '%s\n' 'The offline restore installs into ~/Applications. To replace a copy elsewhere, reinstall at that location from the trusted original.'
  fi
}
readable() { [ ! -L "$1" ] && [ -f "$1" ] && [ -r "$1" ] && [ -s "$1" ]; }
runnable() { readable "$1" && [ -x "$1" ]; }
# Keep plutil errors and multiline or control-character metadata out of the
# inventory's line protocol. plutil appends a newline even for raw strings.
field() {
  /usr/bin/plutil -extract "$1" raw -expect string -o - "$2" 2>/dev/null |
    /usr/bin/awk 'NR == 1 && length <= 160 && /^[[:print:]]+$/ {s=$0} END {if (NR!=1 || !length(s)) exit 1; print s}'
}
build_number() {
  printf '%s\n' "$1" | /usr/bin/awk '
    /^[0-9][[:print:]]*$/ && match($0, /\(build [0-9]+, commit [^()]+\)$/) {
      v=substr($0,RSTART+7); sub(/,.*/, "", v); print v; next
    }
    /^[0-9]+ \([^()]+\)$/ {print $1}'
}
sealed=yes
if [ "$mode" = doctor ]; then
  if [ ! -e "$app" ] && [ ! -L "$app" ]; then
    record signature 'Roster installation' failed "Roster.app was not found at $app. No bundled tools were run."
    advice; exit 1
  fi
  if ! intact_app "$app"; then
    record signature 'App signature' failed 'Not an intact, signed Roster installation. No bundled tools were run.'
    printf '%s\n' 'If damaged Info.plist metadata prevents the installer from recognizing this app, quit Roster, move the existing bundle aside in Finder without deleting it, then reinstall.'
    sealed=no
  else
    record signature 'App signature' ready 'The signed app and its bundled files passed verification.'
    app_version=$(field CFBundleShortVersionString "$c/Info.plist") || app_version=Unknown
    printf 'Roster: %s\n' "$app_version"
  fi
fi
# Missing files commonly break the seal too. Name the damaged component, but
# never read its metadata or execute a probe to diagnose an unverified app.
missing=
for image in $runtime_images; do
  if ! readable "$c/Helpers/$image"; then missing="${missing:+$missing, }$image"; fi
done
if [ -n "$missing" ]; then
  record server 'llama.cpp server' failed "Missing, empty, linked or unreadable runtime files: $missing."
elif ! runnable "$c/Helpers/llama-server"; then
  record server 'llama.cpp server' failed 'llama-server is not executable.'
elif [ "$sealed" = yes ]; then
  if output=$(/usr/bin/env -i PATH="$PATH" HOME="$HOME" LC_ALL=C GGML_METAL_DEVICES=0 /usr/bin/perl -e 'alarm 15; exec @ARGV or die "exec: $!"' "$c/Helpers/llama-server" --version </dev/null 2>&1); then
    version=$(printf '%s\n' "$output" | /usr/bin/awk '/^version: / {sub(/^version: /, ""); n++; v=$0} END {if (n!=1 || length(v)>160 || v !~ /^[0-9][[:print:]]*$/) exit 1; print v}') || version=
    build=$(build_number "$version")
    if [ -n "$build" ]; then record server 'llama.cpp server' ready "$version"
    else record server 'llama.cpp server' failed 'The server ran but did not report a recognized llama.cpp version.'; fi
  else
    status=$?
    reason=$(printf '%s\n' "$output" | /usr/bin/awk 'NF {gsub(/[^[:print:]]/, " "); print substr($0,1,240); exit}')
    record server 'llama.cpp server' failed "The bundled server could not load (--version exited $status).${reason:+ $reason}"
  fi
fi
if [ "$sealed" = yes ]; then
  kind=
  if readable "$r/runtime-kind"; then
    kind=$(/usr/bin/awk 'NR==1 && /^(portable|host-only) b[0-9]+$/ && length<=80 {v=$0} END {if (NR!=1 || !v) exit 1; print v}' "$r/runtime-kind") || kind=
  fi
  manifest="$r/tool-versions.plist"; reported=
  if readable "$manifest"; then reported=$(field llamaVersion "$manifest") || reported=; fi
  recorded_build=$(build_number "$reported")
  if [ -z "$kind" ] || [ -z "$recorded_build" ]; then
    record package 'Runtime package' failed 'The signed runtime package identifier or version inventory is missing or invalid.'
  elif [ "${kind##* b}" != "$recorded_build" ] || { [ -n "${build:-}" ] && [ "$reported" != "$version" ]; }; then
    record package 'Runtime package' failed 'The signed runtime inventory does not match the loaded server version.'
  elif /usr/bin/plutil -extract RosterSplashWorkerCDHash raw -o /dev/null "$c/Info.plist" 2>/dev/null; then
    if splash_component_intact "$app"; then record package 'Runtime package' ready "$kind + signed Qwen4 Splash worker"
    else record package 'Runtime package' failed 'The optional Splash worker, engine or shaders failed verification.'; fi
  else record package 'Runtime package' ready "$kind"; fi
  if readable "$manifest" && ui=$(field webVersion "$manifest") &&
      printf '%s\n' "$ui" | /usr/bin/grep -Eq '^(build [A-Za-z0-9][A-Za-z0-9._+:-]{0,127}|bootstrap SHA-256 [0-9a-f]{64})$'; then
    record chat 'Llama Chat (embedded Web UI)' ready "$ui"
  else record chat 'Llama Chat (embedded Web UI)' failed 'The signed inventory is missing a valid embedded web assets version.'; fi
fi
if [ -L "$r/scripts" ] || [ -L "$r/scripts/deepseek" ] || ! runnable "$r/scripts/models.sh" || ! runnable "$r/scripts/deepseek/run.sh"; then
  record controls 'Model controls' failed 'scripts/models.sh or scripts/deepseek/run.sh is missing, linked or inaccessible.'
elif [ "$sealed" = yes ]; then record controls 'Model controls' ready 'Bundled model control and launch scripts are installed.'; fi
if ! runnable "$c/Helpers/model-admission"; then
  record admission 'Memory admission helper' failed 'model-admission is missing, linked or inaccessible.'
elif [ "$sealed" = yes ]; then record admission 'Memory admission helper' ready 'The memory admission helper is installed.'; fi
if ! readable "$r/WebChat.html"; then
  record browser 'Browser continuation' failed 'WebChat.html is missing, linked, empty or unreadable.'
elif [ "$sealed" = yes ]; then record browser 'Browser continuation' ready 'The bundled browser continuation page is installed.'; fi
if [ "$mode" = doctor ] && [ "$bad" != 0 ]; then advice; fi
exit "$bad"
