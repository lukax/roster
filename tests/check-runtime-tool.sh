#!/bin/sh
# No model required. Serve controlled assets with the same pinned llama-server used for packaging.
set -eu
cd "$(dirname "$0")/.."
. ./packaging/runtime.sh
server=${1:-"$HOME/Library/Caches/LocalModels-build/$patched_runtime/llama-server"}
[ -x "$server" ] || { echo "Missing pinned server: $server" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/roster-runtime-check.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
work=$(cd "$work" && pwd -P)
tool="$work/runtime-tool"
sh packaging/build-runtime-tool.sh "$tool"
mkdir "$work/src" "$work/helpers" "$work/licenses" "$work/site"
unset CODESIGN_IDENTITY
export timestamp=--timestamp=none

# A portable distribution may not ship host search paths. Reuse mode must
# instead repair the staged copy, leaving the original untouched and re-signing the result.
printf '%s\n' 'int main(void) { return 0; }' > "$work/main.c"
/usr/bin/xcrun clang -target arm64-apple-macos14.0 -Wl,-rpath,/host-only-fixture "$work/main.c" -o "$work/src/original"
ln -s original "$work/src/image"
stage() { "$tool" stage "$work/src" "$work/helpers" "$work/licenses" "$1" image; }
if stage portable; then echo 'Accepted a host runpath for portable distribution' >&2; exit 1; fi
rm -f "$work/helpers/image"
printf 'unchanged\n' > "$work/sentinel"
ln -s "$work/sentinel" "$work/helpers/image"
stage host-only
[ ! -L "$work/helpers/image" ] && grep -qx unchanged "$work/sentinel" || exit 1
/usr/bin/codesign --verify --strict "$work/helpers/image"
/usr/bin/otool -l "$work/helpers/image" | grep -Fq 'path @loader_path (offset '
if /usr/bin/otool -l "$work/helpers/image" | grep -Fq '/host-only-fixture'; then exit 1; fi
/usr/bin/otool -l "$work/src/image" | grep -Fq '/host-only-fixture'
for target in arm64-apple-macos14.1 x86_64-apple-macos14.0; do
    /usr/bin/xcrun clang -target "$target" -Wl,-rpath,@loader_path "$work/main.c" -o "$work/src/original"
    if stage portable; then echo "Accepted incompatible target $target" >&2; exit 1; fi
done

case "$server" in /*) ;; *) server="$PWD/$server" ;; esac
ln -s "$server" "$work/real-server"
cat > "$work/serve" <<'SH'
#!/bin/sh
dir=${0%/*}
exec "$dir/real-server" "$@" --path "$dir/site"
SH
chmod 755 "$work/serve"
site="$work/site"
cat > "$site/index.html" <<'HTML'
<!doctype html><html><head><title>Llama Chat</title><link rel="stylesheet" href="style.css"></head>
<body><script type="module">import('./entry.js');</script></body></html>
HTML
printf '%s\n' 'import "./common.js"; const route = () => import("./route.js");' > "$site/entry.js"
printf '%s\n' 'export const common = 1;' > "$site/common.js"
printf '%s\n' 'export default 1;' > "$site/route.js"
printf '%s\n' '@import "theme.css";' > "$site/style.css"
printf '%s\n' 'body { color: inherit; }' > "$site/theme.css"
plist="$work/tool-versions.plist"
probe() { "$tool" probe "$work/serve" "$plist" "$work" "$release"; }
reject() {
    rm -f "$plist"
    if probe || [ -e "$plist" ]; then echo "Invalid UI passed inventory: $1" >&2; exit 1; fi
}
# Fallback identity binds the decompressed bytes *and path* of every bootstrap asset.
for path in / /common.js /entry.js /route.js /style.css /theme.css; do
    printf '%s\0' "$path"
    case "$path" in /) file=index.html;; *) file=${path#/};; esac
    /usr/bin/openssl dgst -sha256 -binary "$site/$file"
done > "$work/digests"
expected=$(/usr/bin/shasum -a 256 "$work/digests" | cut -d ' ' -f 1)
probe
[ "$(/usr/bin/plutil -extract webVersion raw -o - "$plist")" = "bootstrap SHA-256 $expected" ]
printf '%s\n' '{"version":"fixture-42"}' > "$site/version.json"
probe
[ "$(/usr/bin/plutil -extract webVersion raw -o - "$plist")" = 'build fixture-42' ]
mv "$site/route.js" "$work/route.js"
reject 'missing dynamically imported module'
mv "$work/route.js" "$site/route.js"
printf '%s\n' '<html><body>not a stylesheet</body></html>' > "$site/theme.css"
reject 'HTML substituted for a nested stylesheet'
printf '%s\n' '<html><body>Llama Chat<script src="http://127.0.0.1:1/outside.js"></script></body></html>' > "$site/index.html"
reject 'absolute bootstrap URL'
printf '%s\n' 'check-runtime-tool: OK'
