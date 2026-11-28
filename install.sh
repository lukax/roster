#!/bin/sh
set -eu
cd "$(dirname "$0")"
mode=${1:-install}
if [ "$#" -gt 1 ]; then echo "Usage: $0 [--package-only|--no-open]" >&2; exit 2; fi
case "$mode" in install|--package-only|--no-open) ;; *) echo "Usage: $0 [--package-only|--no-open]" >&2; exit 2;; esac
dist="$(pwd -P)/dist"
mkdir -p "$dist"
work=$(mktemp -d "$dist/.package.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Local Models.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp -R scripts "$app/Contents/Resources/"
cp WebChat.html "$app/Contents/Resources/"
cp AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp packaging/MenuBarLlama.png "$app/Contents/Resources/MenuBarLlama.png"
/bin/sh packaging/bundle-runtime.sh "$app" "$work"
minimum=14.0
xcrun swiftc -target "arm64-apple-macosx$minimum" -swift-version 5 -O packaging/admission.swift -o "$app/Contents/Helpers/model-admission"
/usr/bin/codesign --force --options runtime --sign "${CODESIGN_IDENTITY:--}" "$app/Contents/Helpers/model-admission"
xcrun swiftc -target "arm64-apple-macosx$minimum" -swift-version 5 -O main.swift Dashboard.swift DesignSystem.swift PanelRoutes.swift PanelPreferences.swift DownloadQueue.swift Downloads.swift ExternalTransfer.swift StarterModels.swift CatalogUI.swift Hub.swift ChatMarkdown.swift WorkspaceChat.swift WorkspaceFolder.swift SharedWebChat.swift WebChatHTTP.swift -o "$app/Contents/MacOS/LocalModels"
/usr/bin/plutil -create xml1 "$app/Contents/Info.plist"
p="$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string local.doorman-training.model-controls "$p"
/usr/bin/plutil -insert CFBundleExecutable -string LocalModels "$p"
/usr/bin/plutil -insert CFBundleName -string 'Local Models' "$p"
/usr/bin/plutil -insert CFBundlePackageType -string APPL "$p"
/usr/bin/plutil -insert LSUIElement -bool YES "$p"
/usr/bin/plutil -insert LSMinimumSystemVersion -string "$minimum" "$p"
/usr/bin/plutil -insert CFBundleShortVersionString -string '1.0' "$p"
/usr/bin/plutil -insert CFBundleVersion -string '1' "$p"
/usr/bin/plutil -insert CFBundleIconFile -string AppIcon "$p"
/usr/bin/codesign --force --options runtime --sign "${CODESIGN_IDENTITY:--}" "$app"
archive="$dist/Local Models-macOS-arm64.zip"
/usr/bin/ditto -c -k --norsrc --keepParent "$app" "$work/archive.zip"
mv -f "$work/archive.zip" "$archive"
printf 'Portable app: %s (Apple Silicon, macOS %s+)\n' "$archive" "$minimum"
[ "$mode" != --package-only ] || exit 0
mkdir -p "$HOME/Applications"
destination="$HOME/Applications/Local Models.app"
# Replace the complete bundle; never merge old scripts or dylibs into signed code.
stage=$(mktemp -d "$HOME/Applications/.local-models.XXXXXXXX")
trap 'rm -rf "$work"; rmdir "$stage" 2>/dev/null || :' EXIT
/usr/bin/ditto "$app" "$stage/Local Models.app"
if [ -e "$destination" ]; then mv "$destination" "$stage/previous.app"; fi
if ! mv "$stage/Local Models.app" "$destination"; then
  if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" "$destination"; fi
  exit 1
fi
rm -rf "$stage/previous.app"
if [ "$mode" = install ]; then /usr/bin/open "$destination"; fi
