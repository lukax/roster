#!/bin/sh
# Isolate the target controller. Only --computer-use sends requests to a live local operator.
set -eu
cd "$(dirname "$0")/.."
: "${1:?Usage: sh tests/check-inference-settings.sh SCREENSHOT.png | --computer-use PORT splash|llama [PAIRS]}"
work=$(mktemp -d "$HOME/roster-settings.XXXXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/scripts" "$work/home" "$work/control"
cat > "$work/scripts/models.sh" <<'FIXTURE'
#!/bin/sh
set -eu
if [ "$2" = hub-blocked ] && [ -f "$INFERENCE_FIXTURE_ROOT/ctx/$2" ]; then
    echo 'blocked Profile cannot fit the current context.'; exit 1
fi
if [ "$2" = hub-draft ] && [ -f "$INFERENCE_FIXTURE_ROOT/draft/$2" ]; then
    echo 'blocked Choose another draft.'; exit 1
fi
case "$1" in
    splash-available) exit 0;;
    speculation-options)
        printf '{"path":"%s/%s","targetModes":["auto","off","ngram-only"],"drafts":{}}\n' "$INFERENCE_FIXTURE_ROOT" "$2";;
    sampling-defaults) echo '0.75 0.92 0.00 1.00';;
    context-info)
        if [ "$2" = hub-splash ]; then
            budget=$(cat "$INFERENCE_FIXTURE_ROOT/splash-budget")
            echo "65536 4096 0 25 $budget 0 fixed"
        else echo '65536 8192 131072 6 16 0 adjustable'; fi;;
    next-profile)
        case "$2" in
            hub-metal) echo '8192 metal 32768 2 q8 none none mtp-k1';;
            hub-blocked|hub-draft|hub-vision) echo '7168 metal 8192 1 q8 none none';;
            hub-splash)
                budget=$(cat "$INFERENCE_FIXTURE_ROOT/splash-budget"); tokens=4096; lanes=2
                if [ -f "$INFERENCE_FIXTURE_ROOT/parallel/$2" ]; then lanes=$(cat "$INFERENCE_FIXTURE_ROOT/parallel/$2"); fi
                charge() {
                    states=$lanes
                    if [ "$states" = 8 ]; then states=32; fi
                    echo $(((23234 + ($1 * 165 + 8191) / 8192 + 825 + 512 + (states - 1) * 320 + 512 + 1023) / 1024 * 1024))
                }
                for t in 8192 16384 32768 65536; do [ "$(charge $t)" -le $((budget * 1024)) ] && tokens=$t; done
                if [ -f "$INFERENCE_FIXTURE_ROOT/splash-ctx/$2" ]; then tokens=$(cat "$INFERENCE_FIXTURE_ROOT/splash-ctx/$2"); fi
                if [ ! -f "$INFERENCE_FIXTURE_ROOT/parallel/$2" ]; then
                    lanes=8
                    if [ "$(charge "$tokens")" -gt $((budget * 1024)) ]; then lanes=2; fi
                fi
                charge=$(charge "$tokens")
                echo "$charge splash $tokens $lanes bf16 none none";;
            hub-mlx) echo '6144 mlx 8192 1 q4 none none';;
            *) exit 2;;
        esac
        if [ "$2" = hub-splash ]; then cat "$INFERENCE_FIXTURE_ROOT/splash-path"
        else printf '%s\n' "$INFERENCE_FIXTURE_ROOT/$2"; fi
        if [ "$2" = hub-vision ]; then
            projector="$INFERENCE_FIXTURE_ROOT/mmproj.gguf"
            if [ -f "$INFERENCE_FIXTURE_ROOT/vision/$2" ]; then projector=off; fi
            printf '%s\n' - "$projector"
        else printf '%s\n' - -; fi
        if [ "$2" = hub-splash ]; then printf '%s.splash\n' "$(cat "$INFERENCE_FIXTURE_ROOT/splash-path")"; fi;;
    *) exit 2;;
esac
FIXTURE
chmod +x "$work/scripts/models.sh"
. ./scripts/sources.sh
if [ "$1" = --computer-use ]; then
    shift
    mkdir "$work/target"
    xcrun swiftc -j 8 -parse-as-library -import-objc-header tests/PanelAccessibility.h \
        $(app_library_sources) tests/test_computer_use.swift -o "$work/check"
    HOME="$work/home" CFFIXED_USER_HOME="$work/home" INFERENCE_FIXTURE_ROOT="$work/control" "$work/check" "$@"
    exit
fi
xcrun swiftc -D INFERENCE_SETTINGS_TEST $(app_library_sources) tests/test_web_chat.swift tests/test_panel.swift -o "$work/check"
HOME="$work/home" CFFIXED_USER_HOME="$work/home" INFERENCE_FIXTURE_ROOT="$work/control" INFERENCE_SCREENSHOT="$1" "$work/check"
