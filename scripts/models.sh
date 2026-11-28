#!/bin/sh
# Controls for this user's launchd-managed inference servers.
set -u
root="$HOME/Models"
control="$root/LocalModels"
scripts=$(/bin/zsh -fc 'print -r -- ${1:A:h}' _ "$0") || exit 1
prefix=local.doorman-training.
case "$scripts" in
  */Contents/Resources/scripts) helpers="${scripts%/Resources/scripts}/Helpers"; bundled=yes;;
  *) helpers="$HOME/Applications/Local Models.app/Contents/Helpers"; bundled=no;;
esac

select_model() {
  id=$1
  case "$id" in
    qwen) label=${prefix}qwen; port=8089; dir="$root/Qwen3.6-35B-A3B"
      weights="$dir/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf"; log="$dir/server.log";;
    deepseek) label=${prefix}deepseek-flash; port=8088; dir="$root/DeepSeek-V4-Flash-0731"; log="$dir/server.log";;
    hub-*)
      key=${id#hub-}
      case "$key" in *[!a-zA-Z0-9_-]*) return 1;; esac
      case "$key" in [[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]]*) ;; *) return 1;; esac
      first=${key%"${key#????}"}; port=$((8091 + 0x$first % 20000))
      label=$prefix$id; dir="$control/installed"; record="$dir/$key.json"; log="$dir/$label.log";;
    *) return 1;;
  esac
}

# A registered service reserves its entire working set, even with no PID yet
# or while its worker waits for shards. A failed listing is not an empty one.
snapshot() {
  listing=$(launchctl list) || return 1
  jobs=$(printf '%s\n' "$listing" | awk '
    NR == 1 { if ($1 != "PID" || $2 != "Status" || $3 != "Label") exit 1; next }
    $3 ~ /^local\.doorman-training\.(qwen$|deepseek-flash$|hub-)/ {
      if (NF != 3 || $1 !~ /^(-|[1-9][0-9]*)$/ || $2 !~ /^-?[0-9]+$/ ||
          $3 !~ /^local\.doorman-training\.(qwen|deepseek-flash|hub-[a-zA-Z0-9_-]+)$/) exit 1
      print $1, $3
    }')
}
lookup_pid() {
  # Empty: not registered. A dash: registered, not currently executing.
  printf '%s\n' "$jobs" | awk -v label="$1" '$2 == label {print $1}'
}
submitted_port() {
  case "$1" in
    "${prefix}qwen") echo 8089;;
    "${prefix}deepseek-flash") echo 8088;;
    *)
      # Read the actual submitted argv, not the current hash mapping. Previously
      # installed apps submitted every Hub job on 8090, including loading jobs.
      args=$(launchctl list "$1") || return 1
      printf '%s\n' "$args" | awk '
        /^[[:space:]]*"ProgramArguments" = \($/ {args=1; next}
        /^[[:space:]]*\);$/ {args=0}
        args && /^[[:space:]]*"--port";$/ {
          if (getline <= 0 || $0 !~ /^[[:space:]]*"[0-9]+";$/) exit 1
          gsub(/[^0-9]/,""); port=$0; count++
        }
        END {if (count != 1 || port < 1 || port+0 > 65535) exit 1; print port+0}'
      ;;
  esac
}

status() {
  actual=0; state='unknown (cannot read launchd)'
  snapshot || return
  pid=$(lookup_pid "$label")
  if [ -z "$pid" ]; then actual=$port; state=stopped; return; fi
  actual=$(submitted_port "$label") || { actual=0; state='unknown (cannot verify endpoint)'; return; }
  if [ "$pid" = - ]; then state='not running (check log)'; return; fi
  # Never route chat to a different server that happens to occupy this port.
  if /usr/sbin/lsof -nP -a -p "$pid" -iTCP:"$actual" -sTCP:LISTEN >/dev/null 2>&1 &&
     curl -fsS --max-time 1 "http://127.0.0.1:$actual/health" >/dev/null 2>&1; then
    state=ready
  else
    state='queued/loading (see server.log)'
  fi
}

# launchctl remove can return before its process exits. Remember the old PID
# across timeouts, interrupted switches and app upgrades until it really exits.
drain="$control/stopping.pid"
drained() {
  [ -e "$drain" ] || return 0
  IFS= read -r stopping < "$drain" || return 1
  case "$stopping" in ''|0*|*[!0-9]*) return 1;; esac
  ! kill -0 "$stopping" 2>/dev/null
}

plan() {
  verdict='blocked Cannot inspect managed jobs.'
  snapshot || return
  drained || { verdict='blocked A previous server is still stopping, or its PID cannot be verified.'; return; }
  server="$helpers/llama-server"
  if [ "$bundled" = no ] && [ ! -x "$server" ]; then server=$(command -v llama-server) || server=; fi
  [ -x "$helpers/model-admission" ] && [ -x "$server" ] || {
    verdict='blocked The inference runtime or admission helper is missing. Install the complete Local Models app.'; return;
  }
  # Validate the weights before any registration verdict, so a relaunch of a
  # dead job cannot promise what a missing record or file would deny.
  case "$id" in
    qwen) [ -s "$weights" ] || { verdict='blocked Qwen weights are not installed.'; return; };;
    hub-*)
      weights=$(/usr/bin/plutil -extract path raw "$record" 2>/dev/null) || { verdict='blocked Cannot read installed model record.'; return; }
      case "$weights" in "$root"/Hub/*.[gG][gG][uU][fF]) ;; *) verdict='blocked Invalid model location.'; return;; esac
      [ -s "$weights" ] || { verdict='blocked Installed weights are missing.'; return; };;
  esac
  existing=$(lookup_pid "$label")
  # A dash means launchd still holds the job while its process is gone (crash, or a
  # respawn backoff gap). That must not read as "already running": Start has to relaunch it.
  if [ -n "$existing" ] && [ "$existing" != - ]; then verdict='start Already registered; no change needed.'; return; fi
  if [ "$existing" = - ]; then verdict='start Registered but not running; relaunch now.'; return; fi

  set -- "$id"
  first_active=
  used=" $port "
  while read -r pid service; do
    [ -n "$service" ] || continue
    active=${service#"$prefix"}; [ "$active" != deepseek-flash ] || active=deepseek
    other_port=$(submitted_port "$service") || { verdict="blocked Cannot verify the endpoint for $active."; return; }
    case "$used" in *" $other_port "*) verdict="blocked Managed endpoints collide on port $other_port. Stop the conflicting model first."; return;; esac
    used="$used$other_port "
    set -- "$@" "$active"
    [ -n "$first_active" ] || first_active=$service
  done <<EOF
$jobs
EOF
  # Include listeners outside this app (the server itself still has to bind).
  listeners=$(/usr/sbin/netstat -an -p tcp) || { verdict='blocked Cannot inspect listening ports.'; return; }
  if ! printf '%s\n' "$listeners" | awk -v port="$port" '$NF == "LISTEN" && $4 ~ ("[.:]" port "$") {exit 1}'; then
    verdict="blocked Port $port is already in use."; return
  fi
  result=$("$helpers/model-admission" "$@") || { verdict='blocked Cannot estimate model memory.'; return; }
  case "$result" in
    'start '?*|'blocked '?*) verdict=$result;;
    'switch '?*) if [ -n "$first_active" ]; then verdict=$result; else verdict='blocked Insufficient available memory.'; fi;;
    *) verdict='blocked Invalid response from memory admission helper.';;
  esac
}

stop_job() {
  snapshot || { echo 'Cannot inspect managed jobs.'; return 1; }
  old_pid=$(lookup_pid "$1")
  if [ -z "$old_pid" ]; then
    drained || { echo 'A previous server is still stopping.'; return 1; }
    return 0
  fi
  if ! drained && [ "${stopping:-}" != "$old_pid" ]; then echo 'A previous server is still stopping.'; return 1; fi
  launchctl remove "$1" || return 1
  # Record the old PID only once launchd took the job: a failed remove must not
  # leave a live-PID drain that blocks every later start or switch.
  if [ "$old_pid" != - ]; then
    printf '%s\n' "$old_pid" > "$drain.new" && mv -f "$drain.new" "$drain" || return 1
  fi
  tries=0
  while [ "$tries" -lt 60 ]; do
    snapshot || { echo 'Cannot verify server shutdown.'; return 1; }
    if [ -z "$(lookup_pid "$1")" ] && drained; then rm -f "$drain"; return $?; fi
    sleep 0.25; tries=$((tries + 1))
  done
  echo 'Server is still stopping. No replacement was launched.'; return 1
}

mutate() (
  umask 077
  mkdir -p "$control" || exit 1
  exec 9>>"$control/lifecycle.lock" || exit 1
  /usr/bin/lockf -s -t 30 9 || { echo 'Another model operation is in progress, or the lock is unavailable.'; exit 1; }
  if [ "$1" = stop ]; then stop_job "$label"; exit $?; fi
  while :; do
    plan
    case "$verdict" in
      'blocked '*) echo "$verdict"; exit 1;;
      'start '*) if [ -n "$existing" ] && [ "$existing" != - ]; then echo "$verdict"; exit 0; fi;;
      'switch '*) if [ "$1" != switch ]; then echo "$verdict Use Switch to stop other models."; exit 1; fi;;
    esac
    mkdir -p "$dir" && : >> "$log" || { echo 'Cannot write the model log.'; exit 1; }
    case "$verdict" in
      'start '*) break;;
      # Re-read both live capacity and registrations after each removal. Never
      # stop another job once the candidate fits, even with switch consent.
      *) stop_job "$first_active" || exit 1;;
    esac
  done
  # A registered-but-dead job must be dropped before submit: launchctl submit
  # refuses a label that already exists. No process survives to drain.
  if [ "$existing" = - ]; then launchctl remove "$label" >/dev/null 2>&1 || exit 1; fi
  if [ "$id" = deepseek ]; then
    launchctl submit -l "$label" -o "$log" -e "$log" -- /bin/sh "$scripts/deepseek/run.sh" "$server" "$dir" || exit 1
  else
    ctx=$("$helpers/model-admission" --context "$id") || { echo 'Cannot choose a context size.'; exit 1; }
    case "$ctx" in ''|0*|*[!0-9]*) echo 'Invalid context size from memory admission helper.'; exit 1;; esac
    # Clients see the same short name as the library, not the internal registry hash.
    alias=Qwen3.6-35B-A3B
    case "$id" in hub-*)
      alias=${weights##*/}; alias=${alias%.[gG][gG][uU][fF]}
      case "$alias" in *-[0-9]*-of-[0-9]*) alias=${alias%-*-of-*};; esac
      alias=$(printf '%s\n' "$alias" | sed -E 's/(-[Uu][Dd])?-([Ii]?[Qq][0-9][A-Za-z0-9_]*|[Bb]?[Ff]16|[Ff]32)$//');;
    esac
    # Optional per-model capability advertisement (comma list) chosen in the
    # app's Preferences; the patched llama-server default reports chat + tools.
    capfile="$control/caps/$id"
    caps=
    [ -s "$capfile" ] && caps=$(/usr/bin/tr '\n' ',' < "$capfile" | /usr/bin/sed 's/,$//')
    launchctl submit -l "$label" -o "$log" -e "$log" -- "$server" --model "$weights" --alias "$alias" --host 127.0.0.1 --port "$port" --ctx-size "$ctx" --parallel 1 --gpu-layers all${caps:+ --capabilities "$caps"} || exit 1
  fi
  printf '%s submitted: http://127.0.0.1:%s/v1\n' "$id" "$port"
)

choose() {
  printf '  1) Qwen3.6-35B-A3B\n  2) DeepSeek V4 Flash\n  Enter) Back\nModel: '
  IFS= read -r choice || exit 0
  case "$choice" in 1) select_model qwen;; 2) select_model deepseek;; *) return 1;; esac
}
if [ "$#" -gt 0 ]; then
  [ "$#" -eq 2 ] && select_model "$2" || { echo 'Unknown model or invalid arguments.' >&2; exit 2; }
  case "$1" in
    state) status; printf '%s\n' "$state";;
    endpoint) status; printf '%s %s\n' "$actual" "$state";;
    plan) plan; printf '%s\n' "$verdict";;
    start|switch|stop) mutate "$1";;
    *) exit 2;;
  esac
  exit $?
fi
while :; do
  select_model qwen; status; qstate=$state
  select_model deepseek; status
  printf '\nLocal models\n  Qwen     : %s\n  DeepSeek : %s\n\n  1) Start / switch\n  2) Stop\n  3) Refresh status\n  4) Quit (leave jobs alone)\nAction: ' "$qstate" "$state"
  IFS= read -r action || exit 0
  case "$action" in
    1) choose || continue
       plan
       case "$verdict" in
         'start '*) mutate start;;
         'switch '*) printf '%s\nStop other managed models as needed to start %s? [y/N] ' "$verdict" "$id"
            IFS= read -r answer || exit 0
            case "$answer" in y|Y|yes|YES) mutate switch;; *) echo 'No changes.';; esac;;
         *) echo "$verdict";;
       esac;;
    2) if choose && mutate stop; then printf '%s stopped.\n' "$id"; fi;;
    3) :;;
    4|q|Q) exit 0;;
    *) echo 'Choose 1–4.';;
  esac
done
