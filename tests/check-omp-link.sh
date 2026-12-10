#!/bin/sh
# Run with the compiled test_omp_setup.swift executable and a real omp CLI.
set -eu
binary=$(realpath "${1:?usage: check-omp-link.sh SETUP_EXECUTABLE}")
omp=$(command -v omp) || { echo 'check-omp-link requires omp on PATH' >&2; exit 1; }
plugin=$(cd "$(dirname "$0")/../plugins/omp-roster" && pwd -P)
# Keep Bundle.main and Foundation's home on the same canonical path (not /var).
root=$(mktemp -d "$(cd "$HOME" && pwd -P)/.roster-link-XXXXXXXX")
trap 'rm -rf "$root"' EXIT
bundle=$root/Applications/Roster.app/Contents
app=$bundle/MacOS/RosterLinkTest
mkdir -p "$bundle/MacOS" "$bundle/Resources"
cp "$binary" "$app"
cp -R "$plugin" "$bundle/Resources/omp-roster"
plist=$bundle/Info.plist
plutil -create binary1 "$plist"
plutil -insert CFBundleIdentifier -string "local.roster.test.link.$(uuidgen)" "$plist"
plutil -insert CFBundleName -string Roster "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
plutil -insert CFBundleExecutable -string RosterLinkTest "$plist"
cd "$root"
run() {
    env -i HOME="$root" CFFIXED_USER_HOME="$root" PATH="$PATH" PI_CODING_AGENT_DIR="$root/.omp/agent" \
        XDG_CONFIG_HOME="$root/config" XDG_CACHE_HOME="$root/cache" XDG_DATA_HOME="$root/data" \
        /usr/bin/perl -e 'alarm 30; exec @ARGV or die "exec: $!"' -- "$@" </dev/null
}
expect() {
    expected=$1; shift
    actual=$("$@")
    [ "$actual" = "$expected" ] || { printf '%s: expected %s, got %s\n' "$*" "$expected" "$actual" >&2; exit 1; }
}
linked() {
    run "$omp" plugin list --json > inventory.json || return 1
    /usr/bin/jq -r 'if (.npm | type) == "array" and (.marketplace | type) == "array" then any(.npm[], .marketplace[]; .name == "omp-roster") else error("invalid omp inventory") end' inventory.json
}
expect false linked
expect notInstalledHere run "$binary" auto
expect linked run "$app" auto
expect true linked
expect existing run "$app" manual
run "$omp" plugin uninstall omp-roster
expect false linked
expect skipped run "$app" auto
expect false linked
expect linked run "$app" manual
expect true linked
echo 'Verified real omp auto-link, existing link, uninstall, relaunch and explicit re-link.'
