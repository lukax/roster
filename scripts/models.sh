#!/bin/sh
# Interactive controls for this user's launchd-managed inference servers.
set -u
root="$HOME/Models"
scripts=$(dirname "$(/usr/bin/realpath "$0")")
qjob=local.doorman-training.qwen
djob=local.doorman-training.deepseek-flash
qdir="$root/Qwen3.6-35B-A3B"
ddir="$root/DeepSeek-V4-Flash-0731"
weights="$qdir/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf"
registered() { launchctl list "$1" >/dev/null 2>&1; }
status() {
  info=$(launchctl list "$1" 2>/dev/null) || { printf 'stopped'; return; }
  if ! printf '%s\n' "$info" | grep -q '"PID"'; then printf 'not running (check log)'; return; fi
  if curl -fsS --max-time 1 "http://127.0.0.1:$2/health" >/dev/null 2>&1; then printf 'ready'; else printf 'queued/loading (see server.log)'; fi
}
choose() {
  printf '  1) Qwen3.6-35B-A3B\n  2) DeepSeek V4 Flash\n  Enter) Back\nModel: '
  IFS= read -r choice || exit 0
  select_model "$choice"
}
select_model() {
  case "$1" in
    1|qwen) job=$qjob; name=Qwen; dir=$qdir; port=8089;;
    2|deepseek) job=$djob; name=DeepSeek; dir=$ddir; port=8088;;
    hub-*) key=${1#hub-}; case "$key" in ''|*[!a-zA-Z0-9_-]*) return 1;; esac
      job="local.doorman-training.hub-$key"; dir="$root/LocalModels/installed"; name="$1"; port=8090
      record="$dir/$key.json"; [ -f "$record" ] || return 1;;
    *) return 1;;
  esac
}
stop_job() {
  if registered "$1"; then launchctl remove "$1" || return 1; fi
}
start_model() {
  if registered "$job"; then printf '%s already registered.\n' "$name"; return; fi
  case "$scripts" in
    */Contents/Resources/scripts)
      server="${scripts%/Resources/scripts}/Helpers/llama-server"
      [ -x "$server" ] || { echo 'Bundled llama-server is missing. Reinstall the complete app.'; return 1; };;
    *) server=$(command -v llama-server) || { echo 'llama-server is missing from PATH.'; return 1; };;
  esac
  if [ "$job" = "$qjob" ] && [ ! -s "$weights" ]; then echo 'Qwen weights are not downloaded yet.'; return 1; fi
  if [ "$port" = 8090 ]; then
    weights=$(/usr/bin/plutil -extract path raw "$record") || return 1
    case "$weights" in "$root"/Hub/*.[gG][gG][uU][fF]) ;; *) echo 'Invalid model location.'; return 1;; esac
    [ -s "$weights" ] || { echo 'Installed weights are missing.'; return 1; }
  fi
  others=$(launchctl list | awk -v own="$job" '$3 ~ /^local\.doorman-training\.(hub-[A-Za-z0-9_-]+|qwen|deepseek-flash)$/ && $3 != own {print $3}')
  if [ -n "$others" ]; then
    othername=${others#local.doorman-training.}
    case "${1:-prompt}" in
      switch) ;;
      start) echo "$othername is active. Use Switch instead."; return 1;;
      *) printf 'Stop %s and start %s instead? [y/N] ' "$othername" "$name"
         IFS= read -r answer || exit 0
         case "$answer" in y|Y|yes|YES) :;; *) echo 'No changes.'; return;; esac;;
    esac
    for other in $others; do stop_job "$other" || return 1; done
  fi
  if [ "$job" != "$djob" ]; then
    alias_name=$name; logfile="$dir/$job.log"
    if [ "$job" = "$qjob" ]; then alias_name=qwen; logfile="$dir/server.log"; fi
    launchctl submit -l "$job" -o "$logfile" -e "$logfile" -- "$server" --model "$weights" --alias "$alias_name" --host 127.0.0.1 --port "$port" --ctx-size 8192 --parallel 1 --gpu-layers all || return 1
  else
    # The worker waits for shards and launches inference. GPU memory limits
    # belong to the user's settings and are never changed as a side effect.
    launchctl submit -l "$job" -o "$dir/server.log" -e "$dir/server.log" -- /bin/sh "$scripts/deepseek/run.sh" "$server" "$dir" || return 1
  fi
  printf '%s submitted: http://127.0.0.1:%s/v1\n' "$name" "$port"
}
if [ "$#" -gt 0 ]; then
  [ "$#" -eq 2 ] && select_model "$2" || exit 2
  case "$1" in
    state) status "$job" "$port";;
    start|switch) start_model "$1";;
    stop) stop_job "$job";;
    *) exit 2;;
  esac
  exit $?
fi
while :; do
  printf '\nLocal models\n  Qwen     : %s\n  DeepSeek : %s\n\n  1) Start / switch\n  2) Stop\n  3) Refresh status\n  4) Quit (leave jobs alone)\nAction: ' "$(status "$qjob" 8089)" "$(status "$djob" 8088)"
  IFS= read -r action || exit 0
  case "$action" in
    1) choose && start_model;;
    2) if choose && stop_job "$job"; then printf '%s stopped.\n' "$name"; fi;;
    3) :;;
    4|q|Q) exit 0;;
    *) echo 'Choose 1–4.';;
  esac
done
