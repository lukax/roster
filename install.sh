#!/bin/sh
set -eu
usage() { echo "Usage: $0 [--spotlight] [--offline] [--reuse-installed-runtime] [--package-only|--no-open] [--allow-upstream]
       $0 --restore /path/to/trusted.zip [--no-open] [--allow-upstream]" >&2; exit 2; }
mode=install
network=online
reuse=no
downgrade=no
spotlight=no
restore=
while [ "$#" -gt 0 ]; do
  case "$1" in
    install) ;;
    --package-only|--no-open) [ "$mode" = install ] || usage; mode=$1;;
    --offline) network=offline;;
    --spotlight) spotlight=yes;;
    --reuse-installed-runtime) reuse=yes;;
    --allow-upstream) downgrade=yes;;
    --restore) [ "$#" -ge 2 ] && [ -z "$restore" ] && [ -n "$2" ] || usage
      shift; case "$1" in /*) restore=$1;; *) restore="$PWD/$1";; esac;;
    *) usage;;
  esac
  shift
done
[ -z "$restore" ] || { [ "$reuse" = no ] && [ "$spotlight" = no ] && [ "$mode" != --package-only ]; } || usage
cd "$(dirname "$0")"
. ./packaging/runtime.sh
# Never silently install an ad-hoc build when native Spotlight actions were requested.
if [ "$spotlight" = yes ]; then
  if [ -z "${CODESIGN_IDENTITY:-}" ]; then
    identities=$(/usr/bin/security find-identity -v -p codesigning |
      awk '/"(Apple Development|Developer ID Application): / {print $2}')
    case "$identities" in
      '') fail 'Spotlight actions need an Apple signing identity. In Xcode → Settings → Accounts → Manage Certificates, add Apple Development. Run ./install.sh without --spotlight for Services only.';;
      *'
'*) fail 'Multiple signing identities. Choose one from security find-identity -v -p codesigning and run CODESIGN_IDENTITY="<identity hash>" ./install.sh --spotlight.';;
    esac
    export CODESIGN_IDENTITY="$identities"
  fi
  [ "$CODESIGN_IDENTITY" != - ] || fail 'Spotlight actions require an Apple Team ID, not an ad-hoc signature.'
fi
dist="$(pwd -P)/dist"
destination=$installed_app
if [ -n "$restore" ]; then
  [ -f "$restore" ] || fail "No such recovery ZIP: $restore"
  work=$(mktemp -d "${TMPDIR:-/tmp}/local-models-restore.XXXXXXXX")
else
  mkdir -p "$dist"
  work=$(mktemp -d "$dist/.package.XXXXXXXX")
fi
trap 'rm -rf "$work"' EXIT
app="$work/$bundle_name"

build_app() {
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
assets="$app/Contents/Resources/RecoveryKit"
mkdir -p "$assets/packaging"
cp install.sh packaging/restore.command "$assets/"
cp packaging/runtime.sh "$assets/packaging/"
cp -R scripts "$app/Contents/Resources/"
mkdir -p "$app/Contents/Resources/omp-roster"
cp plugins/omp-roster/package.json plugins/omp-roster/index.ts "$app/Contents/Resources/omp-roster/"
cp WebChat.html "$app/Contents/Resources/"
cp AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp packaging/MenuBarRooster.png "$app/Contents/Resources/MenuBarLlama.png" # Existing offline recovery kits verify this resource name.
if [ "$reuse" = yes ]; then
  runtime=host-only
  minimum=$(/usr/bin/sw_vers -productVersion)
  archive="$dist/Local Models-this-Mac.zip"
else
  runtime=$network
  minimum=14.0
  archive="$dist/Local Models-macOS-arm64.zip"
fi
/bin/sh packaging/bundle-runtime.sh "$app" "$work" "$runtime"
cp LICENSE.md "$app/Contents/Resources/Licenses/LocalModels-LICENSE.txt"
xcrun clang -target "arm64-apple-macosx$minimum" -std=c11 -O2 -Wall -Wextra packaging/recovery-kit.c -o "$app/Contents/Helpers/recovery-kit"
/usr/bin/codesign --force --options runtime $timestamp --sign "${CODESIGN_IDENTITY:--}" "$app/Contents/Helpers/recovery-kit"
. ./scripts/sources.sh
xcrun swiftc -target "arm64-apple-macosx$minimum" -swift-version 5 -O $(admission_sources) -o "$app/Contents/Helpers/model-admission"
/usr/bin/codesign --force --options runtime $timestamp --sign "${CODESIGN_IDENTITY:--}" "$app/Contents/Helpers/model-admission"
mlx_cache="$HOME/Library/Caches/LocalModels-build/mlx-worker-arm64"
if [ -x "$mlx_cache/mlx-worker" ]; then
  cp "$mlx_cache/mlx-worker" "$app/Contents/Helpers/mlx-worker"
  if [ -d "$mlx_cache/mlx-swift_Cmlx.bundle" ]; then
    cp -R "$mlx_cache/mlx-swift_Cmlx.bundle" "$app/Contents/Helpers/mlx-swift_Cmlx.bundle"
    /usr/bin/codesign --force $timestamp --sign "${CODESIGN_IDENTITY:--}" "$app/Contents/Helpers/mlx-swift_Cmlx.bundle"
  fi
  /usr/bin/codesign --force --options runtime $timestamp --sign "${CODESIGN_IDENTITY:--}" "$app/Contents/Helpers/mlx-worker"
fi
if [ "$reuse" = no ]; then
  /bin/sh packaging/bundle-splash.sh "$app" "$work" "$network"
fi
app_srcs=$(app_sources)
/bin/sh packaging/build-app.sh "$app" "$work" "$minimum" $app_srcs
/usr/bin/plutil -create xml1 "$app/Contents/Info.plist"
p="$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string local.roster.model-controls "$p"
/usr/bin/plutil -insert CFBundleExecutable -string LocalModels "$p"
/usr/bin/plutil -insert CFBundleName -string Roster "$p"
/usr/bin/plutil -insert CFBundleDisplayName -string Roster "$p"
# The sealed installer and recovery helper must agree on the archive's root.
/usr/bin/plutil -insert RosterRecoveryBundle -string "$bundle_name" "$p"
if [ "$reuse" = no ]; then
  splash_hash=$(/usr/bin/codesign -dvvv "$app/Contents/Helpers/splash-worker" 2>&1 | /usr/bin/sed -n 's/^CDHash=//p')
  printf '%s\n' "$splash_hash" | /usr/bin/grep -Eq '^[0-9a-f]{40}$' || fail 'Cannot identify the signed Splash worker.'
  /usr/bin/plutil -insert RosterSplashWorkerCDHash -string "$splash_hash" "$p"
fi
/usr/bin/plutil -insert CFBundlePackageType -string APPL "$p"
/usr/bin/plutil -insert LSUIElement -bool YES "$p"
/usr/bin/plutil -insert NSServices -json '[{
  "NSMenuItem":{"default":"Open Quick Ask in Roster"}, "NSMessage":"rosterQuickAsk",
  "NSPortName":"Roster", "NSRequiredContext":{}
}]' "$p"
for action in Ask Explain Summarize Translate Rewrite; do
  key=$(printf '%s' "$action" | tr '[:upper:]' '[:lower:]')
  title="$action Text"
  if [ "$action" = Ask ]; then title="Ask Roster"; fi
  /usr/bin/plutil -insert NSServices.0 -json "{
    \"NSMenuItem\":{\"default\":\"Roster/$title\"}, \"NSMessage\":\"rosterSelection\",
    \"NSPortName\":\"Roster\", \"NSUserData\":\"$key\",
    \"NSSendTypes\":[\"public.utf8-plain-text\"], \"NSRequiredContext\":{}
  }" "$p"
done
/usr/bin/plutil -insert LSMinimumSystemVersion -string "$minimum" "$p"
# Source checkouts compare against their nearest shipped release rather than a fixed 1.0.
version=${APP_VERSION:-}
if [ -z "$version" ]; then
  tag=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null) || tag=v1.0
  version=${tag#v}
fi
/usr/bin/plutil -insert CFBundleShortVersionString -string "$version" "$p"
/usr/bin/plutil -insert CFBundleVersion -string "$version" "$p"
/usr/bin/plutil -insert CFBundleIconFile -string AppIcon "$p"
for location in DesktopFolder DocumentsFolder DownloadsFolder RemovableVolumes; do
  /usr/bin/plutil -insert "NS${location}UsageDescription" -string 'Roster needs access to the location you selected for local files or model scanning.' "$p"
done
/usr/bin/codesign --force --options runtime $timestamp --sign "${CODESIGN_IDENTITY:--}" "$app"
if [ "${CODESIGN_IDENTITY:--}" != - ]; then
  /usr/bin/codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] exists' "$app" &&
    /usr/bin/codesign -dv "$app" 2>&1 | /usr/bin/grep -Eq '^TeamIdentifier=[A-Z0-9]{10}$' ||
    fail 'The signed app has no verified Apple Team ID for Spotlight actions.'
else
  echo 'Ad-hoc build: use Services → Open Quick Ask in Roster. For native Spotlight and Shortcuts actions, build with --spotlight.'
fi
# Verify the ZIP after extraction, not just the bundle before compression.
/usr/bin/ditto -c -k --norsrc --keepParent "$app" "$work/archive.zip"
rm -rf "$app"
}

# During installation both replacements are staged beside their destinations.
# Keep both previous versions until both new directories have been published.
rename_item() { /usr/bin/perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename $ARGV[0] to $ARGV[1]: $!";' "$@"; }
publish() {
  if [ -e "$2" ] || [ -L "$2" ]; then rename_item "$2" "$1/previous"; fi
  rename_item "$1/new/${2##*/}" "$2"
}
finish_stage() {
  [ -n "$1" ] || return 0
  if [ "$publishing" = yes ] && [ "$committed" = no ]; then
    # Use the staged item's presence so interruption immediately after a rename
    # (before the shell could record the change) also rolls back correctly.
    if [ ! -e "$1/new/${2##*/}" ]; then
      rename_item "$2" "$1/new/${2##*/}" || { echo "Preserved installation stage: $1" >&2; return 1; }
    fi
    if [ -e "$1/previous" ] || [ -L "$1/previous" ]; then
      rename_item "$1/previous" "$2" || { echo "Preserved previous installation: $1/previous" >&2; return 1; }
    fi
    if [ "$1" = "$app_stage" ] && [ -d "$1/legacy" ]; then
      if [ -e "$legacy_app" ] || [ -L "$legacy_app" ] || ! rename_item "$1/legacy" "$legacy_app"; then
        echo "Preserved previous Local Models installation: $1/legacy" >&2
        return 1
      fi
    fi
  fi
  rm -rf "$1"
}
app_stage= kit_stage= publishing=no committed=no
recovery="$HOME/Library/Application Support/Local Models/Recovery"
cleanup() {
  finish_stage "$kit_stage" "$recovery" || :
  finish_stage "$app_stage" "$destination" || :
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

if [ -z "$restore" ]; then
  timestamp=
  if [ "$network" = offline ] || [ "$reuse" = yes ]; then timestamp=--timestamp=none; fi
  export timestamp
  build_app
  input="$work/archive.zip"
else
  input=$restore
fi
if [ "$mode" = --package-only ]; then
  zip=$input
  unpack="$work/unpacked"
else
  mkdir -p "${destination%/*}" "${recovery%/*}"
  app_stage=$(mktemp -d "${destination%/*}/.local-models.XXXXXXXX")
  kit_stage=$(mktemp -d "${recovery%/*}/.recovery.XXXXXXXX")
  kit="$kit_stage/new/Recovery"
  mkdir -p "$kit/packaging"
  zip="$kit/recovery.zip"
  cp "$input" "$zip"
  unpack="$app_stage/new"
fi
# Only restore archives from a trusted source: ad-hoc signatures verify
# integrity and completeness, not the publisher's identity. Check the exact
# private ZIP that will become the kit, including when replacing the same kit.
mkdir -p "$unpack"
/usr/bin/ditto -x -k "$zip" "$unpack"
legacy_archive() { fail 'Legacy Local Models archive: use the restore.command from its matching old recovery kit instead.'; }
if [ -e "$unpack/Local Models.app" ] || [ -L "$unpack/Local Models.app" ]; then legacy_archive; fi
app="$unpack/$bundle_name"
[ -d "$app" ] && [ ! -L "$app" ] || fail "Archive does not contain $bundle_name."
case "$(cat "$app/Contents/Resources/runtime-kind")" in "portable $release"|"host-only $release") ;;
  *) fail 'Not a supported self-contained Roster recovery archive.';; esac
minimum=$(/usr/bin/plutil -extract LSMinimumSystemVersion raw -o - "$app/Contents/Info.plist")
/usr/bin/perl -Mversion -e 'exit !(version->parse("v".$ARGV[0]) >= version->parse("v".$ARGV[1]))' \
  "$(/usr/bin/sw_vers -productVersion)" "$minimum" || fail "Archive requires macOS $minimum or newer."
verify_app "$app" "$work/verified-help"
[ "$(/usr/bin/plutil -extract RosterRecoveryBundle raw -o - "$app/Contents/Info.plist" 2>/dev/null)" = "$bundle_name" ] || legacy_archive
if has_capabilities "$work/verified-help"; then
  [ -f "$app/Contents/Resources/llama-capabilities" ] || fail 'Archive lacks its capability marker.'
else
  [ ! -e "$app/Contents/Resources/llama-capabilities" ] || fail 'Archive has an incorrect capability marker.'
fi
if [ -z "$restore" ]; then
  mv -f "$input" "$archive"
  printf '%s recovery archive: %s (Apple Silicon, macOS %s+)\n' "$runtime" "$archive" "$minimum"
fi
[ "$mode" != --package-only ] || exit 0
# Bind the archive we just extracted and verified to this installation.
assets="$app/Contents/Resources/RecoveryKit"
cp "$assets/install.sh" "$assets/restore.command" "$kit/"
cp "$assets/packaging/runtime.sh" "$kit/packaging/"
"$app/Contents/Helpers/recovery-kit" --record-verified "$(cd "$app" && pwd -P)" "$(cd "$kit" && pwd -P)"
chmod 755 "$kit/restore.command"
if [ -e "$destination" ] || [ -L "$destination" ]; then
  recognized_app "$destination" ||
    fail "Refusing to replace an unrecognized item: $destination. Move it aside before restoring."
fi
if [ "$downgrade" = no ] && ! has_capabilities "$work/verified-help"; then
  for previous in "$destination" "$legacy_app"; do
    if recognized_app "$previous" && installed_capabilities "$previous" "$work/previous-help"; then
      fail "$previous supports capability overrides; not replacing it with upstream. Use --reuse-installed-runtime to keep support, or --allow-upstream to accept losing overrides."
    fi
  done
fi
if [ -e "$recovery" ] || [ -L "$recovery" ]; then
  [ -d "$recovery" ] && [ ! -L "$recovery" ] || fail "Move the unrecognized item aside: $recovery"
  unknown=$(cd "$recovery" && /usr/bin/find . ! -path . ! -path ./recovery.zip ! -path ./restore.command \
    ! -path ./install.sh ! -path ./packaging ! -path ./packaging/runtime.sh ! -name .DS_Store -print)
  [ -z "$unknown" ] || fail "Move unrelated files out of $recovery before replacing it: $unknown"
fi
publishing=yes
# Retire only our previous bundle, retaining it in the same rollback transaction.
if recognized_app "$legacy_app"; then rename_item "$legacy_app" "$app_stage/legacy"; fi
publish "$app_stage" "$destination"
publish "$kit_stage" "$recovery"
committed=yes
printf 'Installed: %s\nVerified offline archive: %s/recovery.zip\nOffline reinstall (stop models and quit Roster first): "%s/restore.command"\n' \
  "$destination" "$recovery" "$recovery"
if [ "$mode" = install ]; then /usr/bin/open "$destination"; fi
