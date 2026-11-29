#!/bin/sh
# Run from Terminal as the signed-in user. The menu-bar app need not be open.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
repo=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
ctl="$repo/scripts/models.sh"
usage() {
  cat <<'EOF'
Usage: ./repair.sh list
       ./repair.sh doctor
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
    [ "$#" = 1 ] || { usage >&2; exit 2; }
    exec /bin/sh "$repo/scripts/tool-inventory.sh" "$HOME/Applications/Local Models.app";;
  list)
    [ "$#" = 1 ] || { usage >&2; exit 2; }
    jobs=$(sh "$ctl" registered) || exit 1
    {
      printf '%s\n' qwen deepseek41-coder
      helper="$HOME/Applications/Local Models.app/Contents/Helpers/model-admission"
      if launchctl list local.doorman-training.deepseek-flash >/dev/null 2>&1 ||
         { [ -x "$helper" ] && [ "$("$helper" --check-files deepseek)" = ok ]; }; then echo deepseek; fi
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
    exec /bin/sh "$ctl" "$action" "$2";;
  restore)
    [ "$#" = 2 ] || { usage >&2; exit 2; }
    exec /bin/sh "$repo/install.sh" --restore "$2" --no-open;;
  *) usage >&2; exit 2;;
esac
