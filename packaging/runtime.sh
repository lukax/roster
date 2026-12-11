# Shared by build-time staging and local restore. The optional RPC backend exists
# in the upstream archive but not in our patched build; dependency checks still
# require it whenever any shipped image links it.
release=b12977
patched_runtime="llama-patched-$release-portable-v5"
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
# Older recovery archives may lack Splash; never accept a partial component.
splash_files='Helpers/splash-worker Resources/splash-engine/splash Resources/splash-engine/splash.metallib Resources/splash-engine/host-step.metallib Resources/splash-engine/LICENSE Resources/splash-engine/THIRD_PARTY_NOTICES'
splash_component_intact() (
  c=$1/Contents
  [ ! -L "$c/Helpers" ] && [ ! -L "$c/Resources" ] && [ ! -L "$c/Resources/splash-engine" ] || exit 1
  for name in $splash_files; do
    [ ! -L "$c/$name" ] && [ -f "$c/$name" ] && [ -s "$c/$name" ] || exit 1
  done
  [ -x "$c/Helpers/splash-worker" ] && [ -x "$c/Resources/splash-engine/splash" ] || exit 1
  pin=$(/usr/bin/plutil -extract RosterSplashWorkerCDHash raw -expect string -o - "$c/Info.plist") || exit 1
  actual=$(/usr/bin/codesign -dvvv "$c/Helpers/splash-worker" 2>&1 | /usr/bin/sed -n 's/^CDHash=//p')
  [ -n "$actual" ] && [ "$actual" = "$pin" ] &&
    /usr/bin/codesign --verify --strict "$c/Resources/splash-engine/splash" &&
    /usr/bin/codesign --verify --strict "$c/Helpers/splash-worker"
)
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
  if /usr/bin/plutil -extract RosterSplashWorkerCDHash raw -o /dev/null "$1/Contents/Info.plist" 2>/dev/null ||
     [ -e "$1/Contents/Helpers/splash-worker" ] || [ -L "$1/Contents/Helpers/splash-worker" ] ||
     [ -e "$1/Contents/Resources/splash-engine" ] || [ -L "$1/Contents/Resources/splash-engine" ]; then
    splash_component_intact "$1" || fail 'Incomplete or unverified Splash backend.'
    # The seal can be checked on Sonoma; the isolated helper itself targets 26.4.
    if /usr/bin/perl -Mversion -e 'exit !(version->parse("v".$ARGV[0]) >= version->parse("v26.4"))' "$(/usr/bin/sw_vers -productVersion)"; then
      /usr/bin/env -i PATH=/usr/bin:/bin HOME="$HOME" "$1/Contents/Helpers/splash-worker" --help >/dev/null ||
        fail 'The signed Splash worker cannot load its bundled libraries.'
    fi
  fi
  server_help "$1/Contents/Helpers" "$2"
}
