#!/bin/sh
# Default: inspect a ready model. PANEL_TEST_LIFECYCLE=1 tests start/chat/stop on a stopped one.
# PANEL_TEST_QUANT_REPO=owner/repo checks the live catalog and review without installing or starting a model.
set -eu
: "${1:?Usage: tests/check-panel.sh MODEL_ID PORT OUTPUT_DIRECTORY}"
: "${2:?Missing live endpoint port}"; : "${3:?Missing screenshot output directory}"
mkdir -p "$3"
work=$(mktemp -d "${TMPDIR:-/tmp}/local-models-panel.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Panel Check.app"
/usr/bin/ditto "${PANEL_TEST_APP:-$HOME/Applications/Roster.app}" "$app"
/usr/bin/plutil -replace CFBundleIdentifier -string local.models.panel-check "$app/Contents/Info.plist"
app_srcs=$(. ./scripts/sources.sh; app_sources | tr '\n' ' ')
xcrun swiftc -D PANEL_TEST $app_srcs tests/test_web_chat.swift tests/test_panel.swift -o "$app/Contents/MacOS/LocalModels"
if [ "${PANEL_TEST_TOOLS:-}" = missing ]; then rm "$app/Contents/Helpers/model-admission"; fi
/usr/bin/codesign -fs - "$app"
PANEL_TEST_MODEL="$1" PANEL_TEST_PORT="$2" PANEL_TEST_OUTPUT="$3/dashboard.png" /usr/bin/python3 - "$app/Contents/MacOS/LocalModels" <<'PY'
import os, pathlib, socket, subprocess, sys
# Cap the whole run independently of the per-turn deadline in the live checks.
args = [sys.argv[1], '--panel']
if os.environ.get('PANEL_TEST_OPENCODE') == '1':
    directory = pathlib.Path(sys.argv[1]).resolve().parents[3] / 'opencode-test-config'
    directory.mkdir()
    config = directory / 'opencode.json'
    config.write_text('{"autoupdate":false}')
    os.environ['OPENCODE_CONFIG'] = str(config)
    os.environ['XDG_CONFIG_HOME'] = str(directory)
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        port = s.getsockname()[1]
    args.extend(['-unifiedRouterEnabled', 'YES', '-unifiedRouterPort', str(port)])
sys.exit(subprocess.run(args, timeout=360).returncode)
PY
