#!/bin/bash
# Package the portable ZIP produced by install.sh --package-only; never a host recovery kit.
# Notarization credentials: NOTARY_PROFILE (a `notarytool store-credentials` keychain profile)
# or NOTARY_KEY + APPLE_API_KEY_ID + APPLE_API_ISSUER (App Store Connect API key). Both need CODESIGN_IDENTITY.
set -euo pipefail
version=${1:?expected x.y.z}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
cd "$(dirname "$0")/.."
zip='dist/Local Models-macOS-arm64.zip'
image="dist/Roster-$version-macOS-arm64.dmg"
volname=Roster
work=$(mktemp -d)
device=
cleanup() {
  if [[ -n $device ]]; then hdiutil detach "$device" -force -quiet || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
mkdir "$work/volume"
ditto -x -k "$zip" "$work/volume"
app="$work/volume/Roster.app"
grep -q '^portable ' "$app/Contents/Resources/runtime-kind"
codesign --verify --deep --strict "$app"
. ./packaging/runtime.sh
[[ $(/usr/bin/plutil -extract LSMinimumSystemVersion raw -o - "$app/Contents/Info.plist") = 14.0 ]] ||
  fail 'The portable app must still run on macOS 14.'
splash_component_intact "$app" || fail 'Release DMGs require the signed Splash worker, engine, shaders and notices.'
# A plist alone cannot lower a miscompiled binary's actual deployment target.
check_target() {
  local target
  target=$(/usr/bin/xcrun vtool -arch arm64 -show-build "$app/Contents/$1" | awk '$1 == "minos" {print $2}')
  [[ $target = "$2" ]] || fail "$1 has arm64 deployment target '$target', expected '$2'."
}
for entry in MacOS/LocalModels Helpers/model-admission Helpers/recovery-kit; do check_target "$entry" 14.0; done
for entry in Helpers/splash-worker Resources/splash-engine/splash; do check_target "$entry" 26.4; done
server_help "$app/Contents/Helpers" "$work/server-help"
has_capabilities "$work/server-help" && [[ $(cat "$app/Contents/Resources/llama-capabilities") == "$release" ]] ||
  fail 'Release DMGs require a capability-enabled llama-server and matching capability marker.'

notarizing=
if [[ -n ${NOTARY_PROFILE:-} ]]; then
  : "${CODESIGN_IDENTITY:?notarization needs a Developer ID}"
  notarizing=yes
  notarize() { xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait; }
elif [[ -n ${NOTARY_KEY:-} ]]; then
  : "${CODESIGN_IDENTITY:?notarization needs a Developer ID}" "${APPLE_API_KEY_ID:?}" "${APPLE_API_ISSUER:?}"
  notarizing=yes
  notarize() { xcrun notarytool submit "$1" --key "$NOTARY_KEY" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER" --wait; }
fi
# notarytool --wait exits 0 for an Invalid submission, so require Accepted explicitly.
notarize_checked() {
  local log="$work/notary.log"
  notarize "$1" | tee "$log"
  grep -q 'status: Accepted' "$log" || { echo "Notarization was not accepted for $1; inspect with: xcrun notarytool log <id>" >&2; exit 1; }
}
if [[ -n $notarizing ]]; then
  notarize_checked "$zip"
  xcrun stapler staple "$app"
  spctl --assess --type execute "$app"
fi

# Drag-and-drop layout: the app, an Applications link and a background showing the gesture.
ln -s /Applications "$work/volume/Applications"
mkdir "$work/volume/.background"
xcrun swiftc -O packaging/dmg-background.swift -o "$work/dmg-background"
"$work/dmg-background" "$work/background.png" 1
"$work/dmg-background" "$work/background@2x.png" 2
tiffutil -cathidpicheck "$work/background.png" "$work/background@2x.png" -out "$work/volume/.background/background.tiff" >/dev/null
cp AppIcon.icns "$work/volume/.VolumeIcon.icns"

if [[ -e /Volumes/$volname ]]; then echo "Eject the mounted /Volumes/$volname first." >&2; exit 1; fi
megabytes=$(( $(du -sm "$work/volume" | cut -f1) + 64 ))
hdiutil create -quiet -ov -format UDRW -fs HFS+ -volname "$volname" -size "${megabytes}m" -srcfolder "$work/volume" "$work/layout.dmg"
device=$(hdiutil attach -readwrite -noverify -noautoopen "$work/layout.dmg" | awk '/Apple_HFS/ {print $1; exit}')
mount="/Volumes/$volname"
SetFile -a V "$mount/.background" "$mount/.VolumeIcon.icns"
SetFile -a C "$mount"
# Finder writes the window layout to .DS_Store. A headless runner without Automation
# access still ships a working drag target (the Applications link), just unstyled.
if ! osascript - "$volname" <<'APPLESCRIPT'
on run argv
  tell application "Finder"
    tell disk (item 1 of argv)
      open
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      set bounds of container window to {200, 120, 840, 448}
      set options to icon view options of container window
      set arrangement of options to not arranged
      set icon size of options to 112
      set text size of options to 13
      set background picture of options to file ".background:background.tiff"
      set position of item "Roster.app" of container window to {160, 80}
      set position of item "Applications" of container window to {480, 80}
      set position of item ".background" of container window to {160, 600}
      update without registering applications
      delay 1
      close
      -- Finder only persists the window bounds after a close and reopen.
      open
      set bounds of container window to {200, 120, 840, 448}
      update without registering applications
      delay 2
      close
    end tell
  end tell
end run
APPLESCRIPT
then
  echo 'warning: Finder layout unavailable; the DMG keeps the Applications link without the styled window.' >&2
fi
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s $mount/.DS_Store ]] && break; sleep 1; done
rm -rf "$mount/.fseventsd" "$mount/.Trashes"
sync
hdiutil detach "$device" -quiet
device=
hdiutil convert -quiet -ov "$work/layout.dmg" -format UDZO -imagekey zlib-level=9 -o "$image"

if [[ -n ${CODESIGN_IDENTITY:-} ]]; then codesign --timestamp --sign "$CODESIGN_IDENTITY" "$image"; fi
if [[ -n $notarizing ]]; then
  notarize_checked "$image"
  xcrun stapler staple "$image"
  xcrun stapler validate "$image"
  spctl --assess --type open --context context:primary-signature "$image"
fi
hdiutil verify "$image"
echo "$image"
