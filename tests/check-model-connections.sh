#!/bin/sh
# Exercise the production router, then any locally installed client CLIs.
# No model, running Roster app or existing client configuration is required.
set -eu
cd "$(dirname "$0")/.."
. ./scripts/sources.sh
out=$(mktemp -d "${TMPDIR:-/tmp}/roster-connections.XXXXXXXX")
trap 'rm -rf "$out"' EXIT
export PYTHONDONTWRITEBYTECODE=1
xcrun swiftc $(inference_sources) src/Inference/LoopbackHTTP.swift src/Inference/AutopilotRouter.swift src/Inference/LocalModelRouter.swift src/Inference/RouterToolLoop.swift \
    src/Inference/ModelCapabilities.swift src/Integrations/ClientSnippets.swift src/Integrations/OpenCodeSetup.swift tests/test_local_model_router.swift -o "$out/router"
xcrun swiftc src/Integrations/OmpPluginSetup.swift tests/test_omp_setup.swift -o "$out/setup"
"$out/setup"
xcrun swiftc src/Integrations/OpenCodeSetup.swift tests/test_opencode_setup.swift -o "$out/opencode-setup"
"$out/opencode-setup"
set -- "$out/router"
if command -v opencode >/dev/null; then
    set -- "$@" --opencode "$(command -v opencode)"
else
    echo 'SKIP: opencode not installed; router HTTP tests still run.'
fi
if command -v omp >/dev/null; then
    set -- "$@" --omp "$(command -v omp)"
fi
python3 tests/test_local_model_router.py "$@"
if command -v omp >/dev/null; then
    sh tests/check-omp-link.sh "$out/setup"
    python3 tests/test_omp_provider.py
else
    echo 'SKIP: omp not installed; real plugin link and provider tests not run.'
fi
