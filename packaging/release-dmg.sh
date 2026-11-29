#!/bin/bash
# Package the portable ZIP produced by install.sh --package-only; never a host recovery kit.
set -euo pipefail
version=${1:?expected x.y.z}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
zip='dist/Local Models-macOS-arm64.zip'
image="dist/Local-Models-$version-macOS-arm64.dmg"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/volume"
ditto -x -k "$zip" "$work/volume"
app="$work/volume/Local Models.app"
grep -q '^portable ' "$app/Contents/Resources/runtime-kind"
codesign --verify --deep --strict "$app"
if [[ -n ${NOTARY_KEY:-} ]]; then
  : "${CODESIGN_IDENTITY:?}" "${APPLE_API_KEY_ID:?}" "${APPLE_API_ISSUER:?}"
  notarize() { xcrun notarytool submit "$1" --key "$NOTARY_KEY" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER" --wait; }
  notarize "$zip"
  xcrun stapler staple "$app"
  spctl --assess --type execute "$app"
fi
hdiutil create -ov -format UDZO -fs HFS+ -volname 'Local Models' -srcfolder "$work/volume" "$image"
if [[ -n ${CODESIGN_IDENTITY:-} ]]; then codesign --timestamp --sign "$CODESIGN_IDENTITY" "$image"; fi
if [[ -n ${NOTARY_KEY:-} ]]; then
  notarize "$image"
  xcrun stapler staple "$image"
  xcrun stapler validate "$image"
fi
hdiutil verify "$image"
