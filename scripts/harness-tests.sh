#!/bin/sh
# Compile and run the standalone Swift harness tests that check-panel.sh does not
# cover (download resume, streaming, markdown, ranges, component states, external
# writers). Each is a self-contained @main executable; they cannot link against
# main.swift, so they build into their own binary per test.
# Run from the repo root after ./install.sh --no-open. Needs only swiftc + python3.
set -eu
cd "$(dirname "$0")/.."
SRC="Dashboard.swift DesignSystem.swift PanelRoutes.swift PanelPreferences.swift DownloadQueue.swift Downloads.swift ExternalTransfer.swift StarterModels.swift CatalogUI.swift Hub.swift ChatMarkdown.swift WorkspaceChat.swift WorkspaceFolder.swift SharedWebChat.swift WebChatHTTP.swift"
out=$(mktemp -d "$HOME/harness-build.XXXXXXXX")
qhome=$(mktemp -d "$HOME/queue-test.XXXXXXXX")
trap 'rm -rf "$out" "$qhome"' EXIT
for t in test_queue test_chat_stream test_ranges test_external test_markdown test_components; do
    echo "compiling $t…"
    xcrun swiftc -o "$out/$t" $SRC "tests/$t.swift"
done
echo "--- running ---"
"$out/test_markdown"
"$out/test_components"
"$out/test_ranges"
"$out/test_external"
# Download resume/restore writes an isolated home that must not sit under /var.
CFFIXED_USER_HOME="$qhome" "$out/test_queue"
# Streaming + tool calls run against an in-process mock OpenAI server (its own temp home).
python3 tests/test_chat_stream.py "$out/test_chat_stream"
sh scripts/check-architecture.sh
echo "harness-tests: all green"