#!/bin/sh
# Compile and run the standalone Swift harness tests that check-panel.sh does not
# cover (download resume, local imports, streaming, markdown, ranges, component
# states, external writers). Each is a self-contained @main executable; they cannot link against
# main.swift, so they build into their own binary per test.
# Run from the repo root after ./install.sh --no-open. Needs only swiftc + python3.
set -eu
cd "$(dirname "$0")/.."
app_srcs=$(. ./scripts/sources.sh; app_library_sources)
out=$(mktemp -d "$HOME/harness-build.XXXXXXXX")
qhome=$(mktemp -d "$HOME/queue-test.XXXXXXXX")
trap 'rm -rf "$out" "$qhome"' EXIT
for t in test_queue test_local_import test_chat_stream test_model_benchmark test_hotkeys test_ranges test_external test_markdown test_components test_catalog_search test_catalog_navigation test_fetch_gate test_activity test_automatic_app_installer test_app_update_download test_app_update_install test_model_delete test_autopilot; do
    echo "compiling ${t}…"
    xcrun swiftc -o "$out/$t" $app_srcs "tests/$t.swift"
done
xcrun swiftc -o "$out/test-hosted-repair" src/Repair/HostedRepair.swift tests/test_hosted_repair.swift
xcrun swiftc -o "$out/test-runtime-updates" src/Updates/RuntimeUpdates.swift src/Updates/AppRelease.swift tests/test_runtime_updates.swift
xcrun swiftc -o "$out/test-app-release" src/Updates/RuntimeUpdates.swift src/Updates/AppRelease.swift tests/test_app_release.swift
xcrun swiftc -o "$out/test-worker-framing" workers/mlx-worker/Sources/MLXWorker/WorkerHTTPFramer.swift tests/test_worker_http_framing.swift
xcrun swiftc -o "$out/test-splash-chat" workers/splash-worker/SplashChat.swift workers/splash-worker/SplashGeneration.swift tests/test_splash_chat.swift
xcrun swiftc -o "$out/test-splash-agent-api" workers/splash-worker/SplashChat.swift workers/splash-worker/SplashAgentAPI.swift tests/test_splash_agent_api.swift
xcrun swiftc -o "$out/test-splash-link" workers/splash-worker/EngineLink.swift tests/test_splash_link.swift
xcrun swiftc -o "$out/test-splash-lanes" src/Inference/SplashCapacity.swift workers/splash-worker/SplashChat.swift workers/splash-worker/SplashLifecycle.swift tests/test_splash_lanes.swift
echo "--- running ---"
"$out/test-hosted-repair"
"$out/test-runtime-updates"
"$out/test-app-release"
"$out/test-worker-framing"
"$out/test-splash-chat"
"$out/test-splash-agent-api"
"$out/test-splash-link"
"$out/test-splash-lanes"
"$out/test_automatic_app_installer"
"$out/test_app_update_download"
"$out/test_app_update_install"
sh tests/check-model-connections.sh
python3 tests/test_recovery_repair.py
python3 tests/test_doctor.py
"$out/test_activity"
"$out/test_fetch_gate"
"$out/test_autopilot"
"$out/test_hotkeys"
"$out/test_markdown"
"$out/test_components"
"$out/test_catalog_search"
mkdir "$out/catalog-home"
HOME="$out/catalog-home" CFFIXED_USER_HOME="$out/catalog-home" "$out/test_catalog_navigation"
"$out/test_ranges"
"$out/test_external"
# Download resume/restore writes an isolated home that must not sit under /var.
CFFIXED_USER_HOME="$qhome" "$out/test_queue"
mkdir "$out/import-home"
HOME="$out/import-home" CFFIXED_USER_HOME="$out/import-home" "$out/test_local_import"
mkdir "$out/delete-home"
HOME="$out/delete-home" CFFIXED_USER_HOME="$out/delete-home" "$out/test_model_delete"
# Streaming + tool calls run against an in-process mock OpenAI server (its own temp home).
python3 tests/test_chat_stream.py "$out/test_chat_stream"
python3 tests/test_model_benchmark.py "$out/test_model_benchmark"
sh tests/check-launch-contracts.sh "$out/test_local_import"
python3 tests/test_roster_cli.py
sh scripts/check-architecture.sh
echo "harness-tests: all green"