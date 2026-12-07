#!/bin/sh
# Architecture lint: machine-enforceable engineering standards (governance/ADR-0001).
# Run it directly, or as the last stage of scripts/harness-tests.sh (the verify chain).
set -u
cd "$(dirname "$0")/.."
fail=0
violation() { echo "architecture: $1"; fail=1; }

. ./scripts/sources.sh
app_srcs=$(app_sources)

# 1. No raw @State in Swift views: the project rule is @StateObject classes.
if grep -nE '@State[ (]' $app_srcs; then violation "raw @State found (project rule: @StateObject with private ObservableObject)"; fi

# 2. No temporary markers in application and script sources (mktemp's XXXXXX
#    placeholders are templates, not markers — exclude runs of four or more X).
#    The lint script's own pattern literals are not scanned.
sources="$app_srcs $(printf '%s\n' *.sh scripts/*.sh | grep -v '^scripts/check-architecture.sh$')"
if grep -nE 'TODO|FIXME|HACK' $sources 2>/dev/null; then violation "temporary markers (TODO/FIXME/HACK) found"; fi
if grep -n 'XXX' $sources 2>/dev/null | grep -vE 'X{4,}'; then violation "temporary marker 'XXX' found"; fi

# 3. Every app source lives under src/ and appears exactly once in the build.
declared=$(printf '%s\n' "$app_srcs" | LC_ALL=C sort)
actual=$(find src -type f -name '*.swift' | LC_ALL=C sort)
[ "$declared" = "$actual" ] || violation "src/ and scripts/sources.sh disagree"
for src in ./*.swift; do [ ! -f "$src" ] || violation "move $src under src/"; done

# 4. Governance artifacts must exist.
for f in governance/PROGRESS.md governance/ADR-0001.md governance/TASKPOOL.md; do
    [ -f "$f" ] || violation "missing $f"
done

if [ "$fail" -eq 0 ]; then echo "architecture: clean"; else echo "architecture: FAILED"; exit 1; fi