#!/bin/sh
# Run from the repo after ./install.sh --no-open, with a ready model's id and port.
set -eu
: "${1:?Usage: tests/check-panel.sh MODEL_ID PORT OUTPUT_DIRECTORY}"
: "${2:?Missing live endpoint port}"; : "${3:?Missing screenshot output directory}"
mkdir -p "$3"
work=$(mktemp -d "${TMPDIR:-/tmp}/local-models-panel.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Panel Check.app"
/usr/bin/ditto "$HOME/Applications/Local Models.app" "$app"
/usr/bin/plutil -replace CFBundleIdentifier -string local.models.panel-check "$app/Contents/Info.plist"
xcrun swiftc -D PANEL_TEST main.swift Dashboard.swift DesignSystem.swift PanelRoutes.swift PanelPreferences.swift DownloadQueue.swift Downloads.swift ExternalTransfer.swift StarterModels.swift CatalogUI.swift Hub.swift ChatMarkdown.swift WorkspaceChat.swift WorkspaceFolder.swift SharedWebChat.swift WebChatHTTP.swift tests/test_web_chat.swift tests/test_panel.swift -o "$app/Contents/MacOS/LocalModels"
/usr/bin/codesign -fs - "$app"
PANEL_TEST_MODEL="$1" PANEL_TEST_PORT="$2" PANEL_TEST_OUTPUT="$3/dashboard.png" /usr/bin/python3 - "$app/Contents/MacOS/LocalModels" <<'PY'
import subprocess, sys
sys.exit(subprocess.run([sys.argv[1], '--panel'], timeout=70).returncode)
PY
