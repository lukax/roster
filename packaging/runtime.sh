# Shared by build-time staging and local restore. The optional RPC backend exists
# in the upstream archive but not in our patched build; dependency checks still
# require it whenever any shipped image links it.
release=b12977
patched_runtime="llama-patched-$release-portable-v3"
bundle_name=Roster.app
installed_app="$HOME/Applications/$bundle_name"
legacy_app="$HOME/Applications/Local Models.app"
runtime_images='llama-server libllama-server-impl.dylib libllama-common.1.dylib libmtmd.1.dylib libllama.1.dylib libggml.1.dylib libggml-base.1.dylib libggml-cpu.1.dylib libggml-blas.1.dylib libggml-metal.1.dylib'
fail() { printf '%s\n' "$*" >&2; exit 1; }
require_images() {
  for image in $runtime_images; do
    [ -s "$1/$image" ] || fail "Incomplete llama.cpp runtime: missing or empty $1/$image"
  done
}
server_help() {
  /usr/bin/env -i PATH=/usr/bin:/bin HOME="$HOME" LC_ALL=C "$1/llama-server" --help >"$2" || fail "Cannot load $1/llama-server on this Mac."
  grep -q -- '--model' "$2" || fail 'Bundled server did not report its expected CLI.'
}
has_capabilities() { grep -Eq -- '(^|[[:space:],])--capabilities([[:space:],=]|$)' "$1"; }
recognized_app() {
  [ -d "$1" ] && [ ! -L "$1" ] &&
    [ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist" 2>/dev/null)" = local.roster.model-controls ] &&
    [ "$(/usr/bin/plutil -extract CFBundleExecutable raw -o - "$1/Contents/Info.plist" 2>/dev/null)" = LocalModels ]
}
# For read-only checkout diagnostics and repair controls: never follow a
# substituted helper directory or execute a probe to establish the seal.
intact_app() {
  [ -d "$1" ] && [ ! -L "$1" ] && [ ! -L "$1/Contents" ] &&
    [ -f "$1/Contents/Info.plist" ] && [ ! -L "$1/Contents/Info.plist" ] &&
    [ ! -L "$1/Contents/Helpers" ] && [ ! -L "$1/Contents/Resources" ] &&
    /usr/bin/codesign --verify --strict --deep "$1" && recognized_app "$1"
}
installed_capabilities() {
  [ -f "$1/Contents/Resources/llama-capabilities" ] ||
    { /usr/bin/codesign --verify --deep --strict "$1" 2>/dev/null &&
      /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin "$1/Contents/Helpers/llama-server" --help >"$2" 2>/dev/null &&
      has_capabilities "$2"; }
}
verify_app() {
  recognized_app "$1" || fail "Not a recognized Roster or Local Models app: $1"
  /usr/bin/codesign --verify --deep --strict "$1" || fail 'App signature or sealed resources failed verification.'
  require_images "$1/Contents/Helpers"
  for entry in MacOS/LocalModels Helpers/model-admission Resources/scripts/models.sh Resources/scripts/deepseek/run.sh; do
    [ -x "$1/Contents/$entry" ] || fail "Missing executable: $entry"
  done
  for entry in WebChat.html AppIcon.icns MenuBarLlama.png Licenses/llama.cpp-LICENSE.txt Licenses/Runtime-Notices.txt; do
    [ -s "$1/Contents/Resources/$entry" ] || fail "Missing resource: $entry"
  done
  server_help "$1/Contents/Helpers" "$2"
}
