#!/bin/sh
# Compile the menu-bar app and extract its Shortcuts metadata before signing.
set -eu
app=$1 work=$2 minimum=$3
shift 3
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
target=arm64-apple-macosx$minimum
binary="$app/Contents/MacOS/LocalModels"
# linkd rejects an ad-hoc process even when its action metadata indexed successfully.
# Don't advertise actions macOS can't run. AppKit Services work in either build.
if [ "${CODESIGN_IDENTITY:--}" = - ]; then
  exec xcrun swiftc -target "$target" -swift-version 5 -O -module-name LocalModels -D ROSTER_ADHOC "$@" -o "$binary"
fi
processor=$(xcrun --find appintentsmetadataprocessor) || {
  echo 'Packaging Roster shortcuts requires full Xcode. Set DEVELOPER_DIR to its Contents/Developer directory.' >&2
  exit 1
}
toolchain=${processor%/usr/bin/appintentsmetadataprocessor}
build=$(xcrun xcodebuild -version | awk '/Build version/ {print $3}')
resources="$app/Contents/Resources"

# A multi-file swiftc invocation discards per-file constants unless the output
# map names their destination. Keep the source path identical in both lists.
source=src/Integrations/RosterIntents.swift
values="$work/RosterIntents.swiftconstvalues"
printf '%s\n' "$source" >"$work/intent-sources"
printf '%s\n' "$values" >"$work/intent-values"
printf '%s\n' '["AppIntent","AppShortcutsProvider"]' >"$work/intent-protocols.json"
/usr/bin/perl -CA -MJSON::PP -e 'print encode_json({$ARGV[0] => {"const-values" => $ARGV[1]}})' \
  "$source" "$values" >"$work/intent-outputs.json"
xcrun swiftc -target "$target" -swift-version 5 -O -module-name LocalModels \
  -Xfrontend -const-gather-protocols-file -Xfrontend "$work/intent-protocols.json" \
  -emit-const-values -output-file-map "$work/intent-outputs.json" "$@" -o "$binary"

# Xcode 26 takes the linked binary as well as the Swift compiler's constants.
set --
case "$("$processor" --help 2>&1 || :)" in
  *--binary-file*) set -- --binary-file "$binary" --bundle-identifier local.roster.model-controls --compile-time-extraction ;;
esac
"$processor" --toolchain-dir "$toolchain" --module-name LocalModels --sdk-root "$(xcrun --show-sdk-path)" \
  --xcode-version "$build" --platform-family macOS --deployment-target "$minimum" --target-triple "$target" \
  --output "$resources" --source-file-list "$work/intent-sources" --swift-const-vals-list "$work/intent-values" \
  --deployment-aware-processing --no-app-shortcuts-localization "$@"
metadata="$resources/Metadata.appintents/extract.actionsdata"
for action in OpenQuickAskIntent DraftQuestionIntent AskRosterIntent SummarizeTextIntent ListRunningModelsIntent OpenModelLibraryIntent; do
  [ "$(/usr/bin/plutil -extract "actions.$action.isDiscoverable" raw -o - "$metadata")" = true ] ||
    { echo "Missing discoverable action: $action" >&2; exit 1; }
done
