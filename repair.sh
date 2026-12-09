#!/bin/sh
# Run from Terminal as the signed-in user. The menu-bar app need not be open.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
repo=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
ctl="$repo/scripts/models.sh"
inventory="$repo/scripts/tool-inventory.sh"
app="$HOME/Applications/Roster.app"
# Diagnose the user copy first, even if it is broken; a healthy second copy
# must not mask it. The release DMG normally installs into /Applications.
if [ ! -e "$app" ] && [ ! -L "$app" ] && { [ -e /Applications/Roster.app ] || [ -L /Applications/Roster.app ]; }; then
  app=/Applications/Roster.app
fi
preflight() {
  report=$(/bin/sh "$inventory" "$app") || { printf '%s\n' "$report" >&2; return 1; }
}
usage() {
  cat <<'EOF'
Usage: ./repair.sh list
       ./repair.sh doctor [PATH_TO_ROSTER_APP]
       ./repair.sh status|plan|start|stop|restart MODEL_ID
       ./repair.sh restore /path/to/trusted-recovery.zip

list shows starter IDs, local Hub records and registered Hub jobs (even if a
record was lost). A listed ID need not have all its weights: check with plan.
start submits the model; use status to check readiness. No automatic switch.
restore replaces the app and runtime, not weights. Stop models and quit the app first.
Run as the signed-in macOS user, not with sudo. No internet is needed.
EOF
}
case "${1:-}" in
  help|-h|--help|'') usage; exit 0;;
esac
if [ "$(id -u)" = 0 ]; then echo 'Run repair.sh as the signed-in user, without sudo.' >&2; exit 1; fi
case "$1" in
  doctor)
    [ "$#" -le 2 ] || { usage >&2; exit 2; }
    exec /bin/sh "$inventory" "${2:-$app}";;
  list)
    [ "$#" = 1 ] || { usage >&2; exit 2; }
    . "$repo/packaging/runtime.sh"
    jobs=$(sh "$ctl" registered) || exit 1
    {
      printf '%s\n' qwen deepseek41-coder
      helper="$app/Contents/Helpers/model-admission"
      if launchctl list local.roster.deepseek-flash >/dev/null 2>&1; then
        echo deepseek
      elif [ -f "$helper" ] && [ ! -L "$helper" ] && [ -r "$helper" ] && [ -x "$helper" ]; then
        if intact_app "$app"; then
          if [ "$("$helper" --check-files deepseek)" = ok ]; then echo deepseek; fi
        else
          echo 'Skipped the unverified model-admission helper. Run ./repair.sh doctor.' >&2
        fi
      fi
      for record in "$HOME/Models/LocalModels/installed/"*.json; do
        [ -f "$record" ] && [ ! -L "$record" ] || continue
        key=${record##*/}; key=${key%.json}
        case "$key" in *[!a-zA-Z0-9_-]*) continue;; [[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]]*) printf 'hub-%s\n' "$key";; esac
      done
      [ -z "$jobs" ] || printf '%s\n' "$jobs"
    } | LC_ALL=C sort -u;;
  status|plan|start|stop|restart)
    [ "$#" = 2 ] || { usage >&2; exit 2; }
    action=$1; [ "$action" != status ] || action=state
    # Status and stop use the checkout controller and launchd alone. They
    # remain available even when the installed runtime cannot be trusted.
    case "$action" in
      plan|start|restart) preflight || exit 1; ROSTER_REPAIR_APP=$app; export ROSTER_REPAIR_APP;;
    esac
    exec /bin/sh "$ctl" "$action" "$2";;
  restore)
    [ "$#" = 2 ] || { usage >&2; exit 2; }
    exec /bin/sh "$repo/install.sh" --restore "$2" --no-open;;
  *) usage >&2; exit 2;;
esac
