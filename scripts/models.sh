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
    deepseek41-coder) label=$prefix$id; port=8087; alias=DeepSeek-V4.1-Flash-1017-GSQ-RCO-Coder
      dir="$root/$alias/54229d38d588a66d1c6cff08af7b281b9326c656"
      weights="$dir/IQ2_XXS/$alias-IQ2_XXS-00001-of-00006.gguf"; log="$dir/server.log";;
    hub-*)
      key=${id#hub-}
      case "$key" in *[!a-zA-Z0-9_-]*) return 1;; esac
      case "$key" in [[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]]*) ;; *) return 1;; esac
      first=${key%"${key#????}"}; port=$((8091 + 0x$first % 20000))
      label=$prefix$id; dir="$control/installed"; log="$dir/$label.log";;
    *) return 1;;
  esac
}

# A registered service reserves its entire working set, even without a PID.
# A failed listing is not an empty one.
snapshot() {
  listing=$(launchctl list) || return 1
  jobs=$(printf '%s\n' "$listing" | awk '
    NR == 1 { if (NF != 3 || $1 != "PID" || $2 != "Status" || $3 != "Label") exit 1; next }
    /(^|[[:space:]])local\.doorman-training\.(qwen($|[[:space:]])|deepseek-flash($|[[:space:]])|deepseek41-coder($|[[:space:]])|hub-)/ {
      if (NF != 3 || $1 !~ /^(-|[1-9][0-9]*)$/ || $2 !~ /^-?[0-9]+$/ || seen[$3]++ ||
          $3 !~ /^local\.doorman-training\.(qwen|deepseek-flash|deepseek41-coder|hub-[[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]][a-zA-Z0-9_-]*)$/) exit 1
      print $1, $3
    }
    END {if (NR == 0) exit 1}')
}
lookup_pid() {
  # Empty: not registered. A dash: registered, not currently executing.
  printf '%s\n' "$jobs" | awk -v label="$1" '$2 == label {print $1}'
}
submitted_port() {
  case "$1" in
    "${prefix}qwen") echo 8089;;
    "${prefix}deepseek-flash") echo 8088;;
    "${prefix}deepseek41-coder") echo 8087;;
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
  worker=-; actual=0; state='unknown (cannot read launchd)'
  snapshot || return
  pid=$(lookup_pid "$label")
  if [ -z "$pid" ]; then actual=$port; state=stopped; return; fi
  actual=$(submitted_port "$label") || { actual=0; state='unknown (cannot verify endpoint)'; return; }
  if [ "$pid" = - ]; then state='not running (check log)'; return; fi
  worker=$pid
  # Never route chat to a different server that happens to occupy this port.
  if /usr/sbin/lsof -nP -a -p "$pid" -iTCP:"$actual" -sTCP:LISTEN >/dev/null 2>&1 &&
     health=$(/usr/bin/curl -q --noproxy '*' -fsS --max-time 1 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$actual/health" 2>/dev/null) &&
     [ "$health" = 200 ]; then
    state=ready
  else
    state='queued/loading (see server.log)'
  fi
}

# launchctl may unregister a job before its process exits. Journal its identity
# before removal so interruption cannot lose that reservation. Never signal a PID.
drain="$control/stopping.pid"
process_birth() {
  # Include our own PID as a witness: an empty or failed ps is not proof of exit.
  rows=$(LC_ALL=C TZ=UTC0 /bin/ps -p "$1,$$" -o pid=,lstart=) || return 1
  stamp=$(printf '%s\n' "$rows" | awk -v pid="$1" -v self="$$" '
    $1 == self {seen=1}
    $1 == pid {found=1; $1=""; sub(/^ /,""); stamp=$0}
    END {if (!seen) exit 1; print found ? stamp : "-"}') || return 1
  if [ "$stamp" != - ]; then LC_ALL=C /bin/date -ju -f '%a %b %e %T %Y' "$stamp" +%s; return; fi
  # A hidden/inaccessible process is not a dead one. Signal 0 only probes;
  # require ESRCH, not a permission error, before declaring the PID gone.
  error=$(LC_ALL=C /bin/kill -0 "$1" 2>&1) && return 1
  case "$error" in *'No such process'*) printf '%s\n' -;; *) return 1;; esac
}
drained() {
  pending_label=; pending_pid=
  drain_problem="Cannot verify the previous server shutdown recorded in $drain. Do not remove it while servers may be running. Restart the Mac; before starting models, move the old file aside and retry."
  [ -e "$drain" ] || [ -L "$drain" ] || return 0
  [ -f "$drain" ] && [ ! -L "$drain" ] || return 1
  {
    IFS=' ' read -r saved_pid saved_birth saved_label extra || return 1
    if IFS= read -r trailing || [ -n "$trailing" ]; then return 1; fi
  } < "$drain" || return 1
  case "$saved_pid" in ''|0*|*[!0-9]*) return 1;; esac
  [ "$saved_pid" -le 2147483647 ] || return 1
  [ -z "$extra" ] || return 1
  if [ -z "$saved_birth$saved_label" ]; then
    # Legacy PID-only journals were written after removal. Only a process
    # demonstrably newer than the journal can be dismissed as PID reuse.
    saved_birth=$(/usr/bin/stat -f %m "$drain") || return 1
  else
    case "$saved_label" in
      "${prefix}qwen"|"${prefix}deepseek-flash"|"${prefix}deepseek41-coder") ;;
      "${prefix}hub-"[[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]]*)
        case "${saved_label#"$prefix"}" in *[!a-zA-Z0-9_-]*) return 1;; esac;;
      *) return 1;;
    esac
  fi
  case "$saved_birth" in ''|0*|*[!0-9]*) return 1;; esac
  current_birth=$(process_birth "$saved_pid") || return 1
  [ "$current_birth" != - ] || return 0
  [ "$current_birth" -gt "$saved_birth" ] && return 0
  [ -z "$saved_label" ] || [ "$current_birth" = "$saved_birth" ] || return 1
  pending_pid=$saved_pid; pending_label=$saved_label
  drain_problem="A previous server is still stopping (PID $saved_pid)."
  [ -z "$pending_label" ] || drain_problem="A previous stop of $pending_label is still pending (PID $saved_pid)."
  drain_problem="$drain_problem Wait and retry Stop. Check that PID and its identity in Activity Monitor; if unsure or stuck, restart the Mac."
  return 1
}

runtime_and_entry() {
  server="$helpers/llama-server"
  if [ "$bundled" = no ] && [ ! -x "$server" ]; then server=$(command -v llama-server) || server=; fi
  [ -f "$helpers/model-admission" ] && [ -x "$helpers/model-admission" ] && [ -f "$server" ] && [ -x "$server" ] || {
    verdict='blocked The inference runtime or admission helper is missing. Install the complete Local Models app.'; return 1;
  }
  # Validate the weights before any registration verdict, so a relaunch of a
  # dead job cannot promise what a missing record or file would deny.
  case "$id" in
    qwen) [ -s "$weights" ] || { verdict='blocked Qwen weights are not installed.'; return 1; };;
    deepseek) [ -f "$scripts/deepseek/run.sh" ] && [ -r "$scripts/deepseek/run.sh" ] || {
      verdict='blocked The DeepSeek launcher is missing.'; return 1; };;
    hub-*)
      # The helper verifies the complete model under Hub or a still-approved
      # model folder. Do not follow the receipt (or reopen its path) in shell.
      weights=$("$helpers/model-admission" --entry "$id") || { verdict='blocked Cannot verify installed model record and weights.'; return 1; }
      case "$weights" in /*.[gG][gG][uU][fF]) ;; *) verdict='blocked Invalid model location.'; return 1;; esac;;
  esac
  return 0
}

plan() {
  verdict='blocked Cannot inspect managed jobs.'
  snapshot || return
  drained || { verdict="blocked $drain_problem"; return; }
  runtime_and_entry || return
  existing=$(lookup_pid "$label")
  # A dash means launchd still holds the job while its process is gone (crash, or a
  # respawn backoff gap). That must not read as "already running": Start has to relaunch it.
  if [ -n "$existing" ] && [ "$existing" != - ]; then verdict='start Already registered; no change needed.'; return; fi

  set -- "$id"
  first_active=
  used=" $port "
  while read -r pid service; do
    [ -n "$service" ] || continue
    [ "$service" != "$label" ] || continue  # Do not count a dead candidate twice.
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
  listeners=$(netstat -an -p tcp) || { verdict='blocked Cannot inspect listening ports.'; return; }
  if ! printf '%s\n' "$listeners" | awk -v port="$port" '$NF == "LISTEN" && $4 ~ ("[.:]" port "$") {exit 1}'; then
    verdict="blocked Port $port is already in use."; return
  fi
  result=$("$helpers/model-admission" "$@") || { verdict='blocked Cannot estimate model memory.'; return; }
  case "$result" in
    'start '?*|'blocked '?*) verdict=$result;;
    'trial '?*) if [ "$id" = deepseek41-coder ] && [ -z "$first_active" ]; then verdict=$result; else verdict='blocked Invalid trial request.'; fi;;
    'switch '?*) if [ -n "$first_active" ]; then verdict=$result; else verdict='blocked Insufficient available memory.'; fi;;
    *) verdict='blocked Invalid response from memory admission helper.';;
  esac
}

stop_job() {
  snapshot || { echo 'Cannot inspect managed jobs.'; return 1; }
  old_pid=$(lookup_pid "$1")
  if ! drained; then
    # An interrupted remove can be retried, but only for its exact job and
    # process. If it was already unregistered, just continue waiting.
    if [ "$pending_label" != "$1" ] || { [ -n "$old_pid" ] && [ "$pending_pid" != "$old_pid" ]; }; then
      echo "$drain_problem"; return 1
    fi
  fi
  if [ -n "$old_pid" ]; then
    fresh=no
    if [ "$old_pid" != - ] && [ -z "$pending_pid" ]; then
      birth=$(process_birth "$old_pid") || { echo 'Cannot verify the server process before stopping.'; return 1; }
      if [ "$birth" != - ]; then
        journal=$(mktemp "$control/.stopping.XXXXXXXX") || return 1
        printf '%s %s %s\n' "$old_pid" "$birth" "$1" > "$journal" && mv -f "$journal" "$drain" || {
          rm -f "$journal"; echo 'Cannot record the server identity. The job was not removed.'; return 1;
        }
        fresh=yes
      fi
    fi
    if ! launchctl remove "$1"; then
      # Roll back a rejected request only if this call created the journal and
      # launchd still registers the exact worker. Otherwise preserve evidence.
      if [ "$fresh" = yes ] && snapshot && [ "$(lookup_pid "$1")" = "$old_pid" ] &&
         [ "$(process_birth "$old_pid")" = "$birth" ]; then rm -f "$drain"; fi
      echo "Could not remove $1. Retry Stop to finish shutdown."; return 1
    fi
  fi
  tries=0
  while [ "$tries" -lt 60 ]; do
    snapshot || { echo 'Cannot verify server shutdown. Wait and retry Stop; no replacement was launched.'; return 1; }
    if [ -z "$(lookup_pid "$1")" ] && drained; then rm -f "$drain"; return $?; fi
    sleep 0.25; tries=$((tries + 1))
  done
  echo 'Server is still stopping. No replacement was launched.'
  if ! drained; then echo "$drain_problem"; else echo "launchd still lists $1. Wait and retry Stop; if stuck, restart the Mac."; fi
  return 1
}

prepare_log() {
  if [ -L "$log" ] || { [ -e "$log" ] && [ ! -f "$log" ]; }; then echo 'The model log is not a regular file.'; return 1; fi
  mkdir -p "$dir" && : >> "$log" || { echo 'Cannot write the model log.'; return 1; }
}

mutate() (
  umask 077
  mkdir -p "$control" || exit 1
  if [ -L "$control/lifecycle.lock" ] || { [ -e "$control/lifecycle.lock" ] && [ ! -f "$control/lifecycle.lock" ]; }; then
    echo 'The lifecycle lock is not a regular file. No model was changed.'; exit 1
  fi
  exec 9>>"$control/lifecycle.lock" || exit 1
  /usr/bin/lockf -s -t 30 9 || { echo 'Another model operation is in progress, or the lock is unavailable.'; exit 1; }
  if [ "$1" = stop ]; then stop_job "$label"; exit $?; fi
  if [ "$1" = restart ]; then
    # A broken install must not evict a working (possibly already mmap'd) model.
    # File preflight deliberately does not check live capacity until after drain.
    runtime_and_entry || { echo "$verdict"; exit 1; }
    /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin "$server" --help >/dev/null 2>&1 || {
      echo 'blocked The inference runtime could not load. Restore the complete Local Models app.'; exit 1;
    }
    checked=$("$helpers/model-admission" --check-files "$id") && [ "$checked" = ok ] || {
      case "$checked" in 'blocked '*) echo "$checked";; *) echo 'blocked Cannot verify all installed model files.';; esac
      exit 1
    }
    prepare_log && stop_job "$label" || exit 1
  fi
  while :; do
    plan
    case "$verdict" in
      'blocked '*) echo "$verdict"; exit 1;;
      'trial '*) if [ "$1" != trial ]; then echo "$verdict Explicit confirmation required."; exit 1; fi;;
      'start '*) if [ -n "$existing" ] && [ "$existing" != - ]; then echo "$verdict"; exit 0; fi;;
      'switch '*) if [ "$1" != switch ]; then echo "$verdict Use Switch to stop other models."; exit 1; fi;;
    esac
    prepare_log || exit 1
    case "$verdict" in
      'start '*|'trial '*)
        if [ "$existing" = - ]; then stop_job "$label" || exit 1; continue; fi
        break;;
      # Re-read both live capacity and registrations after each removal. Never
      # stop another job once the candidate fits, even with switch consent.
      *) stop_job "$first_active" || exit 1;;
    esac
  done
  if [ "$id" = deepseek ]; then
    set -- /bin/sh "$scripts/deepseek/run.sh" --worker "$server" "$dir"
  else
    # Clients see the same short name as the library, not the internal registry hash.
    case "$id" in
    qwen) alias=Qwen3.6-35B-A3B;;
    hub-*)
      alias=${weights##*/}; alias=${alias%.[gG][gG][uU][fF]}
      case "$alias" in *-[0-9]*-of-[0-9]*) alias=${alias%-*-of-*};; esac
      alias=$(printf '%s\n' "$alias" | sed -E 's/(-[Uu][Dd])?-([Ii]?[Qq][0-9][A-Za-z0-9_]*|[Bb]?[Ff]16|[Ff]32)$//');;
    esac
    if [ "$id" = deepseek41-coder ]; then
      set -- --ctx-size 4096 --parallel 1 --batch-size 512 --ubatch-size 128 --load-mode mmap --lazy-mode on --gpu-layers all
    else
      case "$id" in
        hub-*) ctx=$("$helpers/model-admission" --context "$id" "$weights");;
        *) ctx=$("$helpers/model-admission" --context "$id");;
      esac || { echo 'Cannot verify the model and choose a context size.'; exit 1; }
      case "$ctx" in ''|0*|*[!0-9]*) echo 'Invalid context size from memory admission helper.'; exit 1;; esac
      set -- --ctx-size "$ctx" --parallel 1 --gpu-layers all
    fi
    set -- "$server" --model "$weights" --alias "$alias" --host 127.0.0.1 --port "$port" "$@"
  fi
  capfile="$control/caps/$id"
  if [ -f "$capfile" ] && [ ! -L "$capfile" ] && [ -s "$capfile" ]; then
    if [ "$server" = "$helpers/llama-server" ] && [ -f "$helpers/../Resources/llama-capabilities" ]; then
      caps=$(/usr/bin/tr '\n' ',' < "$capfile" | /usr/bin/sed 's/,$//')
      [ -z "$caps" ] || set -- "$@" --capabilities "$caps"
    else
      echo 'The installed runtime does not support capability overrides; using its defaults.'
    fi
  fi
  launchctl submit -l "$label" -o "$log" -e "$log" -- "$@" || exit 1
  printf '%s submitted: http://127.0.0.1:%s/v1\n' "$id" "$port"
)

choose() {
  printf '  1) Qwen3.6-35B-A3B\n  2) DeepSeek V4 Flash\n  3) DeepSeek V4.1 Flash Coder\n  Enter) Back\nModel: '
  IFS= read -r choice || exit 0
  case "$choice" in 1) select_model qwen;; 2) select_model deepseek;; 3) select_model deepseek41-coder;; *) return 1;; esac
}
if [ "$#" -eq 1 ] && [ "$1" = external ]; then
  # Observe only this user's TCP listeners. Never probe, adopt, or signal them.
  snapshot || exit 1
  listing=$(/usr/sbin/lsof -nP +c 0 -a -u "$(id -u)" -iTCP -sTCP:LISTEN -Fpcn 2>&1) || {
    [ -z "$listing" ] && exit 0
    printf '%s\n' "$listing" >&2; exit 1
  }
  printf '%s\n' "$listing" | awk -v jobs="$jobs" '
    BEGIN { n=split(jobs, lines, "\n"); for (i=1;i<=n;i++) {split(lines[i], f, " "); managed[f[1]]=1} }
    /^p/ {pid=substr($0,2); llama=0}
    /^c/ {llama=($0=="cllama-server")}
    /^n/ && llama && !(pid in managed) {print "PID " pid " · " substr($0,2)}' | sort -u
  exit 0
fi
if [ "$#" -eq 1 ] && [ "$1" = registered ]; then
  snapshot || { echo 'Cannot inspect managed jobs.' >&2; exit 1; }
  printf '%s\n' "$jobs" | awk '$2 ~ /^local\.doorman-training\.hub-/ {sub(/^local\.doorman-training\./,"",$2); print $2}'
  exit $?
fi
if [ "$#" -gt 0 ]; then
  [ "$#" -eq 2 ] && select_model "$2" || { echo 'Unknown model or invalid arguments.' >&2; exit 2; }
  case "$1" in
    state) status; printf '%s\n' "$state";;
    inspect) status; printf '%s %s %s\n' "$worker" "$actual" "$state";;
    endpoint) status; printf '%s %s\n' "$actual" "$state";;
    plan) plan; printf '%s\n' "$verdict";;
    start|restart|switch|stop) mutate "$1";;
    trial) [ "$id" = deepseek41-coder ] || exit 2; mutate trial;;
    *) exit 2;;
  esac
  exit $?
fi
while :; do
  select_model qwen; status; qstate=$state
  select_model deepseek; status; dstate=$state
  select_model deepseek41-coder; status
  printf '\nLocal models\n  Qwen     : %s\n  DeepSeek : %s\n  V4.1 Coder: %s\n\n  1) Start / switch\n  2) Stop\n  3) Refresh status\n  4) Quit (leave jobs alone)\nAction: ' "$qstate" "$dstate" "$state"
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
