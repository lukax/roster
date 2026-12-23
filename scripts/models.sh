#!/bin/sh
# Controls for this user's launchd-managed inference servers.
set -u
root="$HOME/Models"
control="$root/LocalModels"
scripts=$(/bin/zsh -fc 'print -r -- ${1:A:h}' _ "$0") || exit 1
prefix=local.roster.
case "$scripts" in
  */Contents/Resources/scripts) helpers="${scripts%/Resources/scripts}/Helpers";;
  *) helpers="${ROSTER_REPAIR_APP:-$HOME/Applications/Roster.app}/Contents/Helpers";;
esac

select_model() {
  id=$1
  case "$id" in
    qwen) label=${prefix}qwen; dir="$root/Qwen3.6-35B-A3B"
      weights="$dir/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf"; log="$dir/server.log";;
    deepseek) label=${prefix}deepseek-flash; dir="$root/DeepSeek-V4-Flash-0731"; log="$dir/server.log";;
    deepseek41-coder) label=$prefix$id; alias=DeepSeek-V4.1-Flash-1017-GSQ-RCO-Coder
      dir="$root/$alias/54229d38d588a66d1c6cff08af7b281b9326c656"
      weights="$dir/IQ2_XXS/$alias-IQ2_XXS-00001-of-00006.gguf"; log="$dir/server.log";;
    hub-*)
      key=${id#hub-}
      case "$key" in *[!a-zA-Z0-9_-]*) return 1;; esac
      case "$key" in [[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]]*) ;; *) return 1;; esac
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
    /(^|[[:space:]])local\.roster\.(qwen($|[[:space:]])|deepseek-flash($|[[:space:]])|deepseek41-coder($|[[:space:]])|hub-)/ {
      if (NF != 3 || $1 !~ /^(-|[1-9][0-9]*)$/ || $2 !~ /^-?[0-9]+$/ || seen[$3]++ ||
          $3 !~ /^local\.roster\.(qwen|deepseek-flash|deepseek41-coder|hub-[[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]][a-zA-Z0-9_-]*)$/) exit 1
      print $1, $3, $2
    }
    END {if (NR == 0) exit 1}')
}
lookup_pid() {
  # Empty: not registered. A dash: registered, not currently executing.
  printf '%s\n' "$jobs" | awk -v label="$1" '$2 == label {print $1}'
}
submitted_value() {
  # A registration (even one without a PID) reserves its submitted argv, never
  # a prediction from a preference or from today's automatic selection rules.
  # A claim is that reservation plus, as MiB:PID, the process launchd reports in
  # the same reply. Admission verifies that process itself; nothing here signals it.
  args=$(launchctl list "$1") || return 1
  printf '%s\n' "$args" | LC_ALL=C awk -v field="$2" -v service="$1" -v deepseek="${prefix}deepseek-flash" \
    -v server="$helpers/llama-server" -v mlx="$helpers/mlx-worker" -v splash="$helpers/splash-worker" -v wrapper="$scripts/deepseek/run.sh" '
    /^[[:space:]]*"ProgramArguments" = \($/ {if (opened++) bad=1; args=1; next}
    args && /^[[:space:]]*\);$/ {args=0; next}
    !args && /^\t"PID" = [1-9][0-9]*;$/ {pid=(pids++ ? "" : $3); sub(/;$/,"",pid); next}
    args {
      if ($0 !~ /^[[:space:]]*".*";$/) {bad=1; next}
      sub(/^[[:space:]]*"/,""); sub(/";$/,""); argv[++n]=$0
    }
    END {
      if (bad || args || !opened) exit 1
      if (field=="reservation" || field=="claim") {
        if (argv[1]!="/usr/bin/env" || argv[2] !~ /^ROSTER_RESERVATION_MIB=[1-9][0-9]*$/) exit 1
        sub(/^ROSTER_RESERVATION_MIB=/,"",argv[2]); print argv[2] (field=="claim" && pid!="" ? ":" pid : ""); exit
      }
      if (field=="idle-generation") {
        if (argv[1]!="/usr/bin/env" || argv[2] !~ /^ROSTER_RESERVATION_MIB=[1-9][0-9]*$/ ||
            argv[3] !~ /^ROSTER_DRAFT_ID=(none|qwen|hub-[a-zA-Z0-9_-]+)$/ ||
            argv[4] !~ /^ROSTER_IDLE_SWITCH_TOKEN=[[:xdigit:]-]+$/) exit 1
        if (service==deepseek) {
          if (argv[5]!="/bin/sh" || argv[6]!=wrapper || argv[7]!="--worker" || argv[8]!=server) exit 1
        } else if (argv[5]!=server && argv[5]!=mlx && argv[5]!=splash) exit 1
        token=argv[4]; sub(/^ROSTER_IDLE_SWITCH_TOKEN=/,"",token)
        if (split(token,g,"-")!=5 || length(g[1])!=8 || length(g[2])!=4 || length(g[3])!=4 ||
            length(g[4])!=4 || length(g[5])!=12) exit 1
      }
      # Inspect the registered executable and its arguments, not next-start preferences.
      if (field=="endpoint") {
        exe=1
        if (argv[1]=="/usr/bin/env") for (exe=2; exe<=n && argv[exe] ~ /^[A-Za-z_][A-Za-z_0-9]*=/; exe++) {}
        backend=(argv[exe] ~ /\/splash-worker$/ ? "splash" : argv[exe] ~ /\/mlx-worker$/ ? "mlx" : "default")
        ctx=slots=vision=0
        budget=(backend=="default" ? "default" : "-")
        for (i=1; i<n; i++) {
          if (argv[i]=="--ctx-size") ctx=argv[i+1]
          if (argv[i]=="--mmproj") vision=1
          if (backend!="mlx" && argv[i]=="--parallel") slots=argv[i+1]
          if (backend=="default" && argv[i]=="--reasoning-budget" && argv[i+1] ~ /^(-1|0|[1-9][0-9]*)$/ &&
              argv[i+1]+0<=2147483647) budget=argv[i+1]
          if (service==deepseek && argv[i] ~ /\/deepseek\/run\.sh$/ && argv[i+1]=="--worker") {if (ctx==0) ctx=4096; slots=1}
        }
        # MLX serves one request; a Splash job registered before lanes existed has no --parallel.
        if (backend=="mlx" || (backend=="splash" && slots==0)) slots=1
        # llama.cpp divides its pool among the slots; every Splash lane may hold the whole window.
        valid_slots=(slots ~ /^[124]$/ || (backend=="splash" && slots=="8"))
        window=(ctx ~ /^[1-9][0-9]*$/ && ctx+0<=2147483647 && valid_slots) ? (backend=="splash" ? ctx+0 : int(ctx/slots)) : 0
      }
      for (i=1; i<=n; i++) if (argv[i]=="--port") {
        value=argv[i+1]
        if (++count>1 || value !~ /^[1-9][0-9]*$/ || value+0>65535) exit 1
      }
      if (count==1) {
        if (field=="endpoint") print value+0,window,backend,budget,vision
        else if (field=="idle-generation") print value+0,token
        else print value+0
        exit
      }
      if (field=="idle-generation") exit 1
      # Older registrations passed no port to this specific fixed-port wrapper.
      if (service==deepseek && argv[1]=="/bin/sh" && argv[2] ~ /^\/.*\/deepseek\/run\.sh$/ &&
          argv[3]=="--worker" && argv[4] ~ /^\/.*\/llama-server$/ && argv[5] ~ /^\/.*\/DeepSeek-V4-Flash-0731$/ &&
          (n==5 || (n==7 && argv[6]=="--capabilities" && length(argv[7])))) {
        if (field=="endpoint") print 8088,window,"default","default",0; else print 8088; exit
      }
      exit 1
    }'
}
submitted_port() { submitted_value "$1" port; }

valid_port() {
  case "$1" in
    [1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9]) [ "$1" -ge 1024 ] && [ "$1" -le 65535 ];;
    *) return 1;;
  esac
}
port_path_ok() {
  [ ! -L "$control" ] && [ ! -L "$1" ] && { [ ! -e "$1" ] || { [ -d "$1" ] && [ -x "$1" ]; }; } &&
    [ ! -L "$1/$id" ] && { [ ! -e "$1/$id" ] || [ -f "$1/$id" ]; }
}
read_port() {
  port_path_ok "$1" || return 1
  if [ ! -e "$1/$id" ]; then printf '%s\n' "$2"; return; fi
  {
    IFS= read -r number && valid_port "$number" || return 1
    if IFS= read -r extra || [ -n "$extra" ]; then return 1; fi
  } < "$1/$id" || return 1
  printf '%s\n' "$number"
}
# Stage a custom preference before stopping a working job. The lifecycle lock covers every writer.
stage_port() {
  setting="$1/$id"
  port_path_ok "$1" && mkdir -p "$1" && [ -w "$1" ] || return 1
  if [ "$2" != auto ]; then
    staged=$(mktemp "$1/.port.XXXXXXXX") && printf '%s\n' "$2" > "$staged" || return 1
  fi
}
commit_port() {
  if [ -z "$staged" ]; then rm -f "$setting"; else mv -f "$staged" "$setting" && staged=; fi
}

listener_snapshot() {
  table=$(netstat -an -p tcp) || return 1
  # Some macOS GUI launches get success with no netstat table (not even
  # column headers). Do not interpret that as proof every port is unused.
  if [ -z "$table" ]; then
    # lsof exits 1 without output when no sockets match. Diagnostics or
    # partial output on failure are not evidence that the ports are free.
    sockets=$(lsof -nP -iTCP -sTCP:LISTEN -Fn 2>&1) || {
      [ "$?" -eq 1 ] && [ -z "$sockets" ] || return 1
    }
    listening=$(printf '%s\n' "$sockets" | LC_ALL=C awk '/^n/ {
      sub(/^.*:/,""); if ($0 !~ /^[0-9]+$/ || $0+0<1 || $0+0>65535) exit 1
      print $0+0
    }')
    return $?
  fi
  listening=$(printf '%s\n' "$table" | LC_ALL=C awk '/[[:space:]]LISTEN([[:space:]]|$)/ {
    if ($6!="LISTEN") exit 1
    p=$4; sub(/^.*[.:]/,"",p)
    if (p !~ /^[0-9]+$/ || p+0<1 || p+0>65535) exit 1
    print p+0
  }')
}
owns_listener() {
  [ -n "$1" ] && [ "$1" != - ] &&
    /usr/sbin/lsof -nP -a -p "$1" -i4TCP:"$2" -sTCP:LISTEN -Fn 2>/dev/null |
    grep -Fqx "n127.0.0.1:$2"
}
listener_count() {
  printf '%s\n' "$listening" | awk -v p="$1" '$1==p {n++} END {print n+0}'
}

# Choose against both reservations and actual listeners. Ignore a listener on a
# restart only when its exact loopback socket belongs to the registered PID.
choose_port() {
  mode=$1; own_pid=$2; reserved=${raced_ports:-}; ignore=0
  while read -r peer_pid service last_status; do
    [ -n "$service" ] && [ "$service" != "$label" ] || continue
    other=$(submitted_port "$service") || { verdict="blocked Cannot verify the endpoint for $service."; return 1; }
    reserved="$reserved $other"
  done <<EOF
$jobs
EOF
  listener_snapshot || { verdict='blocked Cannot inspect listening ports.'; return 1; }
  if [ -n "$own_pid" ] && [ "$own_pid" != - ]; then
    own_port=$(submitted_port "$label") || { verdict='blocked Cannot verify the registered endpoint.'; return 1; }
    if [ "$(listener_count "$own_port")" = 1 ] && owns_listener "$own_pid" "$own_port"; then ignore=$own_port; fi
  fi
  port=$(printf '%s\n' "$listening" | awk -v reserved="$reserved" -v ignore="$ignore" -v mode="$mode" '
    BEGIN {n=split(reserved,r," "); for(i=1;i<=n;i++) used[r[i]]=1}
    NF && $1!=ignore {used[$1]=1}
    END {
      if (mode!="auto") {if (!(mode in used)) print mode; exit}
      for (p=8091; p<=65535; p++) if (!(p in used)) {print p; exit}
    }') || { verdict='blocked Cannot select a listening port.'; return 1; }
  if [ -z "$port" ]; then
    if [ "$mode" = auto ]; then verdict='blocked No available loopback port.'; else verdict="blocked Port $mode is already in use."; fi
    return 1
  fi
}

status() {
  worker=-; actual=0; slot_ctx=0; registered_backend=default; submitted_budget=-; submitted_vision=0; state='unknown (cannot read launchd)'
  snapshot || return
  pid=$(lookup_pid "$label")
  if [ -z "$pid" ]; then state=stopped; return; fi
  endpoint=$(submitted_value "$label" endpoint) || { state='unknown (cannot verify endpoint)'; return; }
  read -r actual slot_ctx registered_backend submitted_budget submitted_vision <<EOF
$endpoint
EOF
  if [ "$pid" = - ]; then
    last=$(printf '%s\n' "$jobs" | awk -v label="$label" '$2 == label {print $3}')
    case "$last" in
      0) state='not running (check log)';;
      -*) state="not running (terminated by signal ${last#-}; check log)";;
      *) state="not running (last exit status $last; check log)";;
    esac
  else
    worker=$pid
    # Never route chat to a different server that happens to occupy this port.
    state='queued/loading (see server.log)'
    if owns_listener "$pid" "$actual"; then
      # Do not probe a possibly shared address or publish an endpoint if the
      # worker lost its socket while the HTTP request was in flight.
      if listener_snapshot && [ "$(listener_count "$actual")" = 1 ] &&
         health=$(/usr/bin/curl -q --noproxy '*' -fsS --max-time 1 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$actual/health" 2>/dev/null) &&
         [ "$health" = 200 ]; then
        # /health stays OK while weights are unloaded. GET /props is also
        # passive, but can block while llama-server is reloading the model.
        observed=checking
        if props=$(/usr/bin/curl -q --noproxy '*' -fsS --max-time 1 --max-filesize 1048576 -w ' %{http_code}' "http://127.0.0.1:$actual/props" 2>/dev/null) &&
           [ "${props##* }" = 200 ] &&
           sleeping=$(printf '%s' "${props% *}" | /usr/bin/plutil -extract is_sleeping raw -expect bool - 2>/dev/null); then
          case "$sleeping" in true) observed=sleeping;; false) observed=ready;; esac
        fi
        if owns_listener "$pid" "$actual"; then state=$observed; fi
      fi
      return
    fi
  fi
  # The external process may have bound after submission, while weights loaded.
  if listener_snapshot && [ "$(listener_count "$actual")" -gt 0 ]; then state="$state; Port $actual is already in use."; fi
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
  drain_problem='Cannot verify the previous server shutdown recorded in ~/Models/LocalModels/stopping.pid. Do not remove it while servers may be running. Restart the Mac; before starting models, move the old file aside and retry.'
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

runtime_available() {
  server="$helpers/llama-server"
  [ -f "$helpers/model-admission" ] && [ -x "$helpers/model-admission" ] && [ -f "$server" ] && [ -x "$server" ] || {
    verdict='blocked The inference runtime or admission helper is missing. Install the complete Roster app.'; return 1;
  }
  if [ "$id" = deepseek ] && [ ! -r "$scripts/deepseek/run.sh" ]; then verdict='blocked The DeepSeek launcher is missing.'; return 1; fi
}

# Independent BF16 minimum in whole GiB, matching SplashContextPreference.
# Width eight retains 32 histories, not eight. KV grows within the shared cap.
splash_charge() {
  residents=$1
  if [ "$residents" = 8 ]; then residents=32; fi
  splash_min_mib=$(((23234 + (ctx * 165 + 8191) / 8192 + 825 + 512 + (residents - 1) * 320 + 512 + 1023) / 1024 * 1024))
  if [ "$vision_enabled" = 1 ]; then splash_min_mib=$((splash_min_mib + 3072)); fi
}

capture_profile() {
  [ "$#" != 0 ] || set -- --profile "$id"
  profile=$("$helpers/model-admission" "$@") || {
    case "$profile" in
      'draft-only '*) draft_only=1; verdict="blocked ${profile#draft-only }";;
      'blocked '*) verdict=$profile;;
      *) verdict='blocked Cannot verify installed model record and weights.';;
    esac
    return 1
  }
  # Only the first line is numeric/enumerated fields; each subsequent line
  # is a whole path (spaces, quotes and glob characters stay literal).
  verdict='blocked Invalid response from launch profile helper.'
  {
    read -r reservation mode_kind ctx slots cache_type draft_id yarn spec_hint extra && [ -z "$extra" ] &&
      IFS= read -r weights && IFS= read -r draft_weights && IFS= read -r mmproj_file &&
      { [ "$mode_kind" != splash ] || IFS= read -r splash_package; } &&
      ! IFS= read -r extra
  } <<EOF || return 1
$profile
EOF
  case "$reservation:$ctx" in *[!0-9:]*|0*|*:0*|:*|*:) return 1;; esac
  case "$mode_kind:$slots:$cache_type" in metal:[124]:q4|metal:[124]:q8|metal:[124]:f16|cpu:1:f16|mlx:1:q4|mlx:1:q8|mlx:1:f16|splash:[1248]:bf16) ;; *) return 1;; esac
  case "$spec_hint" in ""|off|ngram-simple|mtp|mtp-k1|draft-simple|draft-dflash|draft-dflash2|draft-dflash2-prob|draft-dflash2-code|draft-eagle3|draft-dspark) ;; *) return 1;; esac
  case "$spec_hint:$draft_id" in
    draft-*:none) return 1;;
    draft-*:*|*:none) ;;
    *) return 1;;
  esac
  case "$yarn" in
    none) yarn_scale=; yarn_orig=;;
    *:*)
      yarn_scale=${yarn%%:*}; yarn_orig=${yarn#*:}
      [ "$yarn_scale:$yarn_orig" = "$yarn" ] || return 1
      case "$yarn_orig" in ''|0*|*[!0-9]*) return 1;; esac
      case "$yarn_scale" in ''|0*|.*|*.|*.*.*|*[!0-9.]*) return 1;; esac;;
    *) return 1;;
  esac
  if [ "$mode_kind" = mlx ]; then
    case "$weights" in /*) ;; *) return 1;; esac
    [ -x "$helpers/mlx-worker" ] || { verdict='blocked Native MLX worker is not installed in this build.'; return 1; }
  else
    case "$weights" in /*.[gG][gG][uU][fF]) ;; *) return 1;; esac
  fi
  case "$draft_id:$draft_weights" in none:-|qwen:/*|hub-*:/*) ;; *) return 1;; esac
  case "$mmproj_file" in -|off) vision_enabled=0;; /*) vision_enabled=1;; *) return 1;; esac
  if [ "$mode_kind" = splash ]; then
    case "$id" in hub-*) ;; *) return 1;; esac
    [ ! -L "$helpers" ] && [ ! -L "$helpers/model-admission" ] &&
      [ -f "$helpers/splash-worker" ] && [ ! -L "$helpers/splash-worker" ] && [ -x "$helpers/splash-worker" ] || {
      verdict='blocked Cannot verify the bundled Splash helper location.'; return 1
    }
    case "$ctx" in
      4096|8192|16384|32768|65536|131072|262144|524288) splash_charge "$slots";;
      *) return 1;;
    esac
    [ "$reservation" -ge "$splash_min_mib" ] &&
      [ "$draft_id:$draft_weights:$yarn:$spec_hint" = "none:-:none:" ] &&
      [ "$splash_package" = "$weights.splash" ] &&
      { [ "$mmproj_file" = - ] || [ "$mmproj_file" = off ] || [ "$mmproj_file" = "$splash_package/vision/mmproj.gguf" ]; } || return 1
    # Before evicting or submitting any job, verify all signed runtime resources.
    if [ -n "${action:-}" ]; then
      verdict=$("$helpers/model-admission" --verify-splash-runtime) || {
        case "$verdict" in 'blocked '*) ;; *) verdict='blocked Cannot verify signed Splash runtime.';; esac
        return 1
      }
      [ "$verdict" = ok ] && /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin "$helpers/splash-worker" --version >/dev/null 2>&1 || {
        verdict='blocked The signed Splash worker could not load. Restore the complete Splash build.'; return 1
      }
    fi
  fi
  # llama.cpp divides its pool among the slots; every Splash lane may hold the whole window.
  if [ "$mode_kind" = splash ]; then profile_slot=$ctx; else profile_slot=$((ctx / slots)); fi
  return 0
}

# Only the candidate comes from current settings. Keep the peer reservations
# from launchd even if the workers are sleeping, queued or no longer on disk.
# Admission credits what a peer's process already holds, so it gets claims;
# a preflight checks the budget only.
memory_request() {
  first_active=; active_count=0; idle_generation=
  if [ "$1" = --admit ]; then peer_field=claim; else peer_field=reservation; fi
  while read -r pid service last_status; do
    [ -n "$service" ] && [ "$service" != "$label" ] || continue
    active=$(submitted_value "$service" "$peer_field") || {
      verdict="blocked Cannot verify the memory reserved by $service. Stop that model before starting another."; return 1;
    }
    set -- "$@" "$active"
    [ -n "$first_active" ] || first_active=$service
    active_count=$((active_count + 1))
    if [ "$active_count" = 1 ] && [ "${action:-}" = switch-sleeping ]; then
      idle_generation=$(submitted_value "$service" idle-generation) || idle_generation=
    fi
  done <<EOF
$jobs
EOF
  if [ "$1" = --preflight ]; then capture_profile "$@"; return; fi
  if [ "$mode_kind:$slots" = splash:8 ]; then
    # Keep the verified settings manifest stable across switch/port retries.
    # Only the submitted capacity changes. Reuse the same peer claims, never
    # reread settings or stop another model to obtain optional concurrency.
    shift 4
    result=$("$helpers/model-admission" --admit "$id" splash-rotation "$reservation" "$@") ||
      { verdict='blocked Cannot estimate Splash memory.'; return 1; }
    case "$result" in
      'start '?*) return 0;;
      compact)
        slots=2
        splash_charge "$slots"
        reservation=$splash_min_mib
        set -- --admit "$id" splash "$reservation" "$@";;
      'blocked '?*) verdict=$result; return 1;;
      *) verdict='blocked Invalid response from Splash memory admission.'; return 1;;
    esac
  fi
  result=$("$helpers/model-admission" "$@") || { verdict='blocked Cannot estimate model memory.'; return 1; }
  # A projector is optional. Before asking to swap or stop another model,
  # re-admit text only with the same window, slots and peer claims.
  case "$mode_kind:$vision_enabled:$result" in
    splash:1:start-anyway\ *|splash:1:switch\ *|splash:1:blocked\ needs\ *)
      shift 4
      vision_enabled=0
      splash_charge "$slots"
      reservation=$splash_min_mib
      result=$("$helpers/model-admission" --admit "$id" splash "$reservation" "$@") ||
        { verdict='blocked Cannot estimate text-only Splash memory.'; return 1; };;
  esac
}

plan() {
  verdict='blocked Cannot inspect managed jobs.'
  snapshot || return
  drained || { verdict="blocked $drain_problem"; return; }
  runtime_available || return
  existing=$(lookup_pid "$label")
  # A dash means launchd still holds the job while its process is gone (crash, or a
  # respawn backoff gap). That must not read as "already running": Start has to relaunch it.
  if [ -n "$existing" ] && [ "$existing" != - ]; then verdict='start Already registered; no change needed.'; return; fi
  # Restart preflight already accounted for peer reservations when choosing
  # Splash capacity. Compare like with like after draining the old process.
  case "${action:-}:${mode_kind:-}" in
    restart:splash|restart-port:splash) memory_request --preflight "$id" || return;;
    *) capture_profile || return;;
  esac
  if [ -n "${approved_profile:-}" ] && [ "$profile" != "$approved_profile" ]; then
    verdict='blocked The model launch profile changed during the operation. Review the new settings and retry.'; return
  fi
  mode=$(read_port "$control/ports" auto) || { verdict='blocked Cannot read the port preference. Set a valid port or choose Automatic.'; return; }
  choose_port "$mode" "$existing" || return

  memory_request --admit "$id" "$mode_kind" "$reservation" || return
  case "$result" in
    'start '?*|'start-anyway '?*|'blocked '?*) verdict=$result;;
    'trial '?*) if [ "$id" = deepseek41-coder ] && [ -z "$first_active" ]; then verdict=$result; else verdict='blocked Invalid trial request.'; fi;;
    'switch '?*) if [ -n "$first_active" ]; then verdict=$result; else verdict='blocked Insufficient available memory.'; fi;;
    *) verdict='blocked Invalid response from memory admission helper.';;
  esac
}

# A PID alone is not a registration generation: launchd can reuse the label
# and the kernel can recycle a PID. A PID-less registration cannot be reviewed
# for an implicit stop; the user can stop it explicitly before removing files.
removal_identity() (
  snapshot || exit 1
  pid=$(lookup_pid "$1")
  if [ -z "$pid" ]; then drained && echo stopped; exit $?; fi
  [ "$pid" != - ] && born=$(process_birth "$pid") && [ "$born" != - ] &&
    port=$(submitted_port "$1") && snapshot && [ "$(lookup_pid "$1")" = "$pid" ] &&
    [ "$(process_birth "$pid")" = "$born" ] || exit 1
  printf '%s:%s:%s\n' "$pid" "$port" "$born"
)

# The worker, not this controller, arbitrates shutdown against incoming wakes.
# Never signal a process here, even after a 200: a stale socket or a server
# that did not actually exit must not turn an automatic switch into a kill.
retire_sleeping_peer() (
  [ "$active_count" = 1 ] && [ -n "$idle_generation" ] || exit 1
  peer=$first_active; peer_port=${idle_generation%% *}; planned_jobs=$jobs
  peer_pid=$(lookup_pid "$peer")
  [ -n "$peer_pid" ] && [ "$peer_pid" != - ] && born=$(process_birth "$peer_pid") && [ "$born" != - ] &&
    listener_snapshot && [ "$(listener_count "$peer_port")" = 1 ] && owns_listener "$peer_pid" "$peer_port" &&
    snapshot && [ "$jobs" = "$planned_jobs" ] && [ "$(submitted_value "$peer" idle-generation)" = "$idle_generation" ] &&
    [ "$(process_birth "$peer_pid")" = "$born" ] || exit 1
  code=$(printf 'X-Roster-Idle-Token: %s\n' "${idle_generation#* }" |
    /usr/bin/curl -q --noproxy '*' --silent --max-time 3 --header @- --data '' -o /dev/null -w '%{http_code}' \
      "http://127.0.0.1:$peer_port/roster/shutdown-if-sleeping") && [ "$code" = 200 ] || exit 1

  removed=no; tries=0
  while [ "$tries" -lt 60 ]; do
    snapshot || exit 1
    registered=$(lookup_pid "$peer")
    case "$registered" in ''|-|"$peer_pid") ;; *) exit 1;; esac
    if [ -n "$registered" ] && [ "$(submitted_value "$peer" idle-generation)" != "$idle_generation" ]; then
      # A one-shot registration may disappear between the two launchd reads.
      # Only its verified absence is safe; never operate on a replacement.
      snapshot && [ -z "$(lookup_pid "$peer")" ] || exit 1
      registered=
    fi
    current=$(process_birth "$peer_pid") || exit 1
    if [ "$current" = - ] || [ "$current" -gt "$born" ]; then
      if [ -z "$registered" ]; then printf '%s\n' "$peer_port"; exit 0; fi
      if [ "$registered" = - ] && [ "$removed" = no ]; then
        # Only retire the same, now PID-less, launchctl submit registration.
        # Roster writers hold the lifecycle lock; never chase a respawn.
        if ! { snapshot && [ "$(lookup_pid "$peer")" = - ] &&
               [ "$(submitted_value "$peer" idle-generation)" = "$idle_generation" ] &&
               launchctl remove "$peer" >&2; }; then
          snapshot && [ -z "$(lookup_pid "$peer")" ] || exit 1
        fi
        removed=yes
        continue
      fi
    elif [ "$current" != "$born" ]; then exit 1
    fi
    sleep 0.25; tries=$((tries + 1))
  done
  exit 1
)

stop_job() {
  snapshot || { echo 'Cannot inspect managed jobs.'; return 1; }
  old_pid=$(lookup_pid "$1")
  if [ "$#" = 2 ]; then
    reviewed=$(removal_identity "$1") && [ "$reviewed" = "$2" ] && [ "${reviewed%%:*}" = "${old_pid:-stopped}" ] || {
      echo 'The registered worker changed or cannot be verified. Review removal again.'; return 1
    }
  fi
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
    # The reviewed process might exit or respawn while its birth is journaled.
    if [ "$#" = 2 ]; then
      reviewed=$(removal_identity "$1") && [ "$reviewed" = "$2" ] || { echo 'The registered worker changed. Review removal again.'; return 1; }
    fi
    if ! launchctl remove "$1" >&2; then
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

# Every admission verdict reports raw live memory ("; live X GiB before").
# Returns success, after sleeping a second, while that number is still rising.
settling() {
  case "$verdict" in
    'start '*) return 1;;
    'blocked '*) case "$verdict" in *' GiB live after headroom'*) ;; *) return 1;; esac;;
  esac
  live=$(printf '%s\n' "$verdict" | LC_ALL=C sed -n 's/.*; live \([0-9][0-9.]*\) GiB before .*/\1/p')
  [ -n "$live" ] || return 1
  if [ -n "$last_live" ] && ! LC_ALL=C awk -v a="$live" -v b="$last_live" 'BEGIN { exit !(a > b) }'; then
    stalled=$((stalled + 1))
  else stalled=0; fi
  last_live=$live
  [ "$stalled" -lt 3 ] || return 1
  release_wait=$((release_wait - 1)); sleep 1
}

mutate() (
  action=$1; raced_ports=; attempts=0; staged=; approved_profile=; release_wait=0; last_live=; stalled=0
  trap '[ -z "$staged" ] || rm -f "$staged"' EXIT
  umask 077
  mkdir -p "$control" || exit 1
  if [ -L "$control/lifecycle.lock" ] || { [ -e "$control/lifecycle.lock" ] && [ ! -f "$control/lifecycle.lock" ]; }; then
    echo 'The lifecycle lock is not a regular file. No model was changed.'; exit 1
  fi
  exec 9>>"$control/lifecycle.lock" || exit 1
  /usr/bin/lockf -s -t 30 9 || { echo 'Another model operation is in progress, or the lock is unavailable.'; exit 1; }
  if [ "$1" = stop ]; then stop_job "$label"; exit $?; fi
  case "$action" in
    set-port|restart-port|restart)
      snapshot || { echo 'Cannot inspect managed jobs.'; exit 1; }
      existing=$(lookup_pid "$label")
      if [ "$action" = restart ]; then
        requested=$(read_port "$control/ports" auto) || { echo 'Cannot read the port preference. Choose Automatic or set a valid port.'; exit 1; }
      else
        requested=$2
        if [ "$action" = set-port ] && [ -n "$existing" ]; then echo 'The model is registered. Confirm a restart to change its port.'; exit 1; fi
        if [ "$action" = restart-port ] && [ -z "$existing" ]; then echo 'The model is stopped. Set its port without a restart.'; exit 1; fi
      fi
      if [ "$action" = set-port ]; then choose_port "$requested" "$existing" || { echo "$verdict"; exit 1; }; fi
      if [ "$action" != restart ]; then
        stage_port "$control/ports" "$requested" || { echo 'Cannot save the port preference.'; exit 1; }
        if [ "$action" = set-port ]; then commit_port || { echo 'Cannot save the port preference.'; exit 1; }; echo 'Port preference saved.'; exit 0; fi
      fi;;
  esac
  if [ "$action" = restart ] || [ "$action" = restart-port ]; then
    # A broken install must not evict a working (possibly already mmap'd) model.
    # File preflight deliberately does not check live capacity until after drain.
    runtime_available || { echo "$verdict"; exit 1; }
    /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin "$server" --help >/dev/null 2>&1 || {
      echo 'blocked The inference runtime could not load. Restore the complete Roster app.'; exit 1;
    }
    memory_request --preflight "$id" || { echo "$verdict"; exit 1; }
    approved_profile=$profile
    prepare_log || exit 1
    # File validation may take time. Recheck availability and registration as
    # close to removal as possible, without mistaking our own PID for a conflict.
    snapshot || { echo 'Cannot inspect managed jobs.'; exit 1; }
    existing=$(lookup_pid "$label")
    if [ "$action" = restart-port ] && [ -z "$existing" ]; then echo 'The model is no longer registered. No port was changed.'; exit 1; fi
    choose_port "$requested" "$existing" || { echo "$verdict"; exit 1; }
    stop_job "$label" || exit 1
    release_wait=15
    if [ "$action" = restart-port ]; then commit_port || { echo 'Model stopped, but the port preference could not be saved.'; exit 1; }; fi
  fi
  while :; do
    plan
    # Memory from a worker this operation just stopped can take seconds to show
    # as free. While it keeps rising, recheck rather than act on a transient
    # shortfall, switch or trial verdict (and never stop another peer early).
    if [ "$release_wait" -gt 0 ] && settling; then continue; fi
    case "$verdict" in
      'blocked '*) echo "$verdict"; exit 1;;
      'start-anyway '*) if [ "$action" != start-anyway ]; then echo "$verdict Use start-anyway to accept the risk of swapping for this launch."; exit 1; fi;;
      'trial '*) if [ "$action" != trial ]; then echo "$verdict Explicit confirmation required."; exit 1; fi;;
      'start '*) if [ -n "$existing" ] && [ "$existing" != - ]; then echo "$verdict"; exit 0; fi;;
      'switch '*) case "$action" in switch|switch-sleeping) ;; *) echo "$verdict Use Switch to stop other models."; exit 1;; esac;;
    esac
    approved_profile=$profile
    prepare_log || exit 1
    case "$verdict" in
      'start '*|'start-anyway '*|'trial '*)
        if [ "$existing" = - ]; then stop_job "$label" || exit 1; continue; fi
        submit_job || exit $?
        # The kernel, not our advisory lifecycle lock, arbitrates with external
        # binders. Recheck after submission; never inspect health by port alone.
        listener_snapshot || { echo 'Model submitted, but listening ports could not be checked. Inspect its status.'; exit 1; }
        count=$(listener_count "$port")
        if [ "$count" != 0 ]; then
          snapshot && [ "$(submitted_port "$label")" = "$port" ] || {
            echo 'Cannot verify the newly submitted job. Inspect its status.'; exit 1;
          }
          current=$(lookup_pid "$label")
          if [ "$count" != 1 ] || ! owns_listener "$current" "$port"; then
            stop_job "$label" || exit 1
            attempts=$((attempts + 1))
            if [ "$mode" != auto ] || [ "$attempts" -ge 3 ]; then echo "blocked Port $port is already in use."; exit 1; fi
            raced_ports="$raced_ports $port"
            case "$action" in switch|switch-sleeping) action=start;; esac
            continue
          fi
        fi
        printf '%s submitted. Check status for the verified endpoint.\n' "$id"
        exit 0;;
      # Re-read both live capacity and registrations after each removal. Never
      # stop another job once the candidate fits, even with switch consent.
      'switch '*)
        if [ "$action" = switch-sleeping ]; then
          retired_port=$(retire_sleeping_peer) || { echo "$verdict Automatic sleeping switch unavailable. Review the switch again."; exit 1; }
          # Do not send stale direct routes to a different model, and never
          # evict a second peer on a subsequent admission or bind retry.
          raced_ports="$raced_ports $retired_port"
          action=start
        elif [ "$#" -eq 2 ]; then
          # The user saw a particular set of running workers. A new or
          # replaced peer must never be evicted under that earlier consent.
          peer_id=${first_active#"$prefix"}; [ "$peer_id" != deepseek-flash ] || peer_id=deepseek
          token=$(printf '%s\n' "$2" | awk -v peer="$peer_id" '$1==peer && NF==2 { print $2 }')
          [ -n "$token" ] || { echo 'The running models changed. Review the switch again.'; exit 1; }
          stop_job "$first_active" "$token" || exit 1
        else
          stop_job "$first_active" || exit 1
        fi
        release_wait=15;;
    esac
  done
)

submit_job() {
  if [ "$id" = deepseek ]; then
    set -- /bin/sh "$scripts/deepseek/run.sh" --worker "$server" "$dir" --port "$port" --ctx-size "$ctx"
  else
    # Clients see the same short name as the library, not the internal registry hash.
    case "$id" in
    qwen) alias=Qwen3.6-35B-A3B;;
    hub-*)
      alias=${weights##*/}
      if [ "$mode_kind" != mlx ]; then
        alias=${alias%.[gG][gG][uU][fF]}
        alias=$(printf '%s\n' "$alias" | LC_ALL=C sed -E 's/-[0-9]+-of-[0-9]+$//; s/(-[Uu][Dd])?-([Ii]?[Qq][0-9][A-Za-z0-9_]*|[Bb]?[Ff]16|[Ff]32)$//')
      fi;;
    esac
    if [ "$mode_kind" = splash ]; then
      set -- "$helpers/splash-worker" --model "$weights" --package "$splash_package" --alias "$alias" --host 127.0.0.1 --port "$port" --ctx-size "$ctx" --parallel "$slots"
      if [ "$vision_enabled" = 1 ]; then set -- "$@" --mmproj "$mmproj_file"; fi
    elif [ "$mode_kind" = mlx ]; then
      case "$cache_type" in
        q4) kv_bits=4;;
        q8) kv_bits=8;;
        *) kv_bits=16;;
      esac
      set -- "$helpers/mlx-worker" --model "$weights" --alias "$alias" --host 127.0.0.1 --port "$port" --ctx-size "$ctx" --kv-bits "$kv_bits"
    else
      if [ "$id" = deepseek41-coder ]; then
        # Admission prices the pool from llama.cpp's own projection for these settings.
        # Batch/ubatch 1024 measured ~55% faster prefill than 512/128 on M5 Max.
        set -- --ctx-size "$ctx" --parallel "$slots" --batch-size 1024 --ubatch-size 1024 --load-mode mmap --lazy-mode on --gpu-layers all
      else
        # The helper has already admitted this exact total pool, not a per-slot window.
        case "$mode_kind" in
          cpu) set -- --ctx-size "$ctx" --parallel "$slots" --gpu-layers 0 --batch-size 128 --ubatch-size 64;;
          metal)
            set -- --ctx-size "$ctx" --parallel "$slots" --gpu-layers all --cache-reuse 256
            phys_bytes=$(/usr/sbin/sysctl -n hw.memsize 2>/dev/null || printf '0')
            case "$phys_bytes" in
              ''|*[!0-9]*) ;;
              *) if [ "$phys_bytes" -ge 34359738368 ]; then set -- "$@" --ubatch-size 1024; fi;;
            esac;;
        esac
        case "$cache_type" in
          q8) set -- "$@" --cache-type-k q8_0 --cache-type-v q8_0;;
          q4) set -- "$@" --cache-type-k q4_0 --cache-type-v q4_0;;
        esac
        if [ -n "$yarn_scale" ]; then
          set -- "$@" --rope-scaling yarn --rope-scale "$yarn_scale" --yarn-orig-ctx "$yarn_orig"
        fi
      fi
      set -- "$server" --model "$weights" --alias "$alias" --host 127.0.0.1 --port "$port" "$@"
    fi
  fi
  # Capture the preference in launchd's argv; changing it never perturbs a live job.
  minutes=$(defaults read local.roster.model-controls modelIdleMinutes 2>/dev/null) || minutes=15
  # llama-server accepts a signed int in seconds (-1 disables idle sleep; 0 is rejected).
  case "$minutes" in
    0) sleep_seconds=-1;;
    ''|0*|*[!0-9]*|?????????*) sleep_seconds=900;;
    *) if [ "$minutes" -le 35791394 ]; then sleep_seconds=$((minutes * 60)); else sleep_seconds=900; fi;;
  esac
  set -- "$@" --sleep-idle-seconds "$sleep_seconds"
  sfile="$control/sampling/$id"
  sfirst=default
  if [ -f "$sfile" ] && [ ! -L "$sfile" ] && [ -s "$sfile" ]; then
    sfirst=$(/usr/bin/head -n 1 "$sfile")
  elif [ ! -e "$sfile" ] && [ ! -L "$sfile" ]; then
    sfirst=$("$helpers/model-admission" --sampling-defaults "$id") || sfirst=default
  fi
  if [ "$sfirst" != default ] && [ -n "$sfirst" ]; then
      svals=$(printf '%s\n' "$sfirst" | LC_ALL=C awk '
        function num(v) { return v ~ /^[0-9]+(\.[0-9]+)?$/ }
        (NF == 4 || NF == 5) && num($1) && num($2) && num($3) && num($4) &&
        $1+0 >= 0 && $1+0 <= 2 && $2+0 >= 0 && $2+0 <= 1 &&
        $3+0 >= 0 && $3+0 <= 1 && $4+0 >= 0.5 && $4+0 <= 2 {
          print $1, $2, $3, $4
        }')
      if [ -n "$svals" ]; then
        set -- "$@" --temp "${svals%% *}"
        srest=${svals#* }
        set -- "$@" --top-p "${srest%% *}"
        srest=${srest#* }
        set -- "$@" --min-p "${srest%% *}" --repeat-penalty "${srest#* }"
      fi
  fi
  metal_expert_tiles=
  if [ "$mode_kind" = splash ]; then
    # Sampling applies; llama.cpp draft, capabilities and cache preferences do not.
    launch_worker "$@"; return $?
  fi
  scfile="$control/slotcache/$id"
  if [ "$mode_kind" != mlx ] && [ -f "$helpers/../Resources/llama-idle-cache" ] && [ ! -L "$control/slotcache" ]; then
    if [ ! -e "$scfile" ] || { [ -f "$scfile" ] && [ ! -L "$scfile" ] && [ "$(/usr/bin/head -n 1 "$scfile")" != off ]; }; then
      set -- "$@" --warm-slots-on-sleep
    fi
  fi
  # This strategy and draft path were sized together in the approved manifest.
  # Never reread the preference after admission or load a previously disabled draft.
  # Pack complete K=512 Q4_K/Q5_K expert tiles during verification on the measured GPU.
  # The kernel checks tensor geometry; this changes neither draft depth nor admission.
  case "$mode_kind:$spec_hint" in
    metal:mtp|metal:draft-dflash2|metal:draft-dflash2-code)
      if [ "$(/usr/sbin/sysctl -n machdep.cpu.brand_string 2>/dev/null)" = 'Apple M5 Max' ]; then
        metal_expert_tiles=GGML_METAL_K512_MIN_ROWS=2
      fi;;
  esac
  case "$spec_hint" in
      draft-dflash2-code)
        # Depth seven is valid only when its rollback buffers were admitted.
        set -- "$@" --spec-type ngram-simple,draft-dflash2 --spec-draft-p-min 0.4 --spec-draft-n-max 7 --model-draft "$draft_weights";;
      draft-dflash2-prob)
        set -- "$@" --spec-type ngram-simple,draft-dflash2 --spec-draft-sampling probabilistic --model-draft "$draft_weights";;
      draft-dflash2)
        set -- "$@" --spec-type ngram-simple,draft-dflash2 --spec-draft-p-min 0.4 --model-draft "$draft_weights";;
      draft-dflash|draft-eagle3|draft-dspark)
        set -- "$@" --spec-type "$spec_hint" --model-draft "$draft_weights";;
      draft-simple)
        set -- "$@" --spec-type draft-simple --model-draft "$draft_weights";;
      mtp|mtp-k1)
        depth=2; [ "$spec_hint" != mtp-k1 ] || depth=1
        set -- "$@" --spec-type draft-mtp,ngram-simple --spec-draft-sampling probabilistic --spec-draft-n-max "$depth";;
      off) set -- "$@" --spec-type none;;
      ngram-simple) set -- "$@" --spec-type ngram-simple;;
  esac
  if [ "$vision_enabled" = 1 ]; then set -- "$@" --mmproj "$mmproj_file"; fi
  rfile="$control/reasoning/$id"
  if [ "$mode_kind" != mlx ] && [ -f "$rfile" ] && [ ! -L "$rfile" ] && [ -s "$rfile" ]; then
    rbudget=$(/usr/bin/head -n 1 "$rfile" | /usr/bin/tr -d '[:space:]')
    case "$rbudget" in
      off) set -- "$@" --reasoning-budget 0;;
      unlimited) set -- "$@" --reasoning-budget -1;;
      ''|0*|*[!0-9]*|????????*) ;;
      *) [ "$rbudget" -le 1048576 ] && set -- "$@" --reasoning-budget "$rbudget";;
    esac
  fi
  capfile="$control/caps/$id"
  if [ "$mode_kind" != mlx ] && [ -f "$capfile" ] && [ ! -L "$capfile" ] && [ -s "$capfile" ]; then
    if [ -f "$helpers/../Resources/llama-capabilities" ]; then
      caps=$(/usr/bin/tr '\n' ',' < "$capfile" | /usr/bin/sed 's/,$//')
      [ -z "$caps" ] || set -- "$@" --capabilities "$caps"
    else
      echo 'The installed runtime does not support capability overrides; using its defaults.'
    fi
  fi
  launch_worker "$@"
}

launch_worker() {
  # env execs in place: launchd still owns the actual worker PID. Its submitted
  # arguments retain the admission decision even if files/preferences disappear.
  idle_token=$(/usr/bin/uuidgen) || { echo 'Could not create the worker launch identity.'; return 1; }
  set -- /usr/bin/env "ROSTER_RESERVATION_MIB=$reservation" "ROSTER_DRAFT_ID=$draft_id" "ROSTER_IDLE_SWITCH_TOKEN=$idle_token" ${metal_expert_tiles:+"$metal_expert_tiles"} "$@"
  launchctl submit -l "$label" -o "$log" -e "$log" -- "$@" >&2 || {
    code=$?; printf 'launchd could not submit the model server (exit status %s).\n' "$code"; exit "$code"
  }
}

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
    /^c/ {llama=($0=="cllama-server" || $0=="cmlx-worker" || $0=="csplash-worker")}
    /^n/ && llama && !(pid in managed) {print "PID " pid " · " substr($0,2)}' | sort -u
  exit 0
fi
if [ "$#" = 2 ] && [ "$1" = delete-identity ]; then
  select_model "$2" && removal_identity "$label"; exit $?
fi
# The app passes the *same open file description* it holds locked through the
# move to Trash. Never reopen the path for locking: that would deadlock against
# the app. lockf on the inherited descriptor also makes direct CLI use safe.
if [ "$#" = 3 ] && [ "$1" = delete-drain ]; then
  select_model "$2" && [ ! -L "$root" ] && [ ! -L "$control" ] &&
    [ ! -L "$control/lifecycle.lock" ] && [ -f "$control/lifecycle.lock" ] &&
    /usr/bin/perl -e 'my @fd = stat(STDIN); my @path = lstat($ARGV[0]);
      exit !(@fd && @path && -f _ && $fd[0] == $path[0] && $fd[1] == $path[1]);' "$control/lifecycle.lock" &&
    /usr/bin/lockf -s -t 0 0 || {
    echo 'Cannot verify the model removal lock.'; exit 1
  }
  snapshot || { echo 'Cannot inspect managed jobs.'; exit 1; }
  # Another registered server may still need these weights for its draft.
  while read -r peer_pid peer last_status; do
    [ -n "$peer" ] && [ "$peer" != "$label" ] || continue
    args=$(launchctl list "$peer") && printf '%s\n' "$args" | LC_ALL=C awk -v target="$id" '
      /^[[:space:]]*"ProgramArguments" = \($/ {if (opened++) bad=1; args=1; next}
      args && /^[[:space:]]*\);$/ {args=0; next}
      args {
        if ($0 !~ /^[[:space:]]*".*";$/) {bad=1; next}
        sub(/^[[:space:]]*"/,""); sub(/";$/,""); argv[++n]=$0
        if ($0=="--model-draft") draft=1
      }
      END {
        if (bad || args || !opened || !n) exit 1
        if (draft && (argv[1]!="/usr/bin/env" || argv[3] !~ /^ROSTER_DRAFT_ID=(qwen|deepseek|deepseek41-coder|hub-[a-zA-Z0-9_-]+)$/ ||
                      argv[3]=="ROSTER_DRAFT_ID=" target)) exit 1
      }' || { echo "Cannot rule out draft-model use by $peer. Stop it before removing this model."; exit 1; }
  done <<EOF
$jobs
EOF
  stop_job "$label" "$3"; exit $?
fi
if [ "$#" -eq 1 ] && [ "$1" = splash-install-supported ]; then
  [ -x "$helpers/splash-worker" ] && exec "$helpers/model-admission" --splash-install-supported
  exit 1
fi
if [ "$#" -eq 1 ] && [ "$1" = registered ]; then
  snapshot || { echo 'Cannot inspect managed jobs.' >&2; exit 1; }
  printf '%s\n' "$jobs" | awk '$2 ~ /^local\.roster\.hub-/ {sub(/^local\.roster\./,"",$2); print $2}'
  exit $?
fi
if [ "$#" -gt 0 ]; then
  case "$1" in
    switch)
      if [ "$#" = 3 ]; then
        select_model "$2" && mutate switch "$3"; exit $?
      fi;;
    speculation-options)
      [ "$#" = 3 ] && select_model "$2" || { echo 'Unknown model or invalid arguments.' >&2; exit 2; }
      runtime_available >/dev/null 2>&1 && "$helpers/model-admission" --speculation-options "$id" "$3"; exit $?;;
    set-port|restart-port)
      [ "$#" = 3 ] && select_model "$2" || { echo 'Unknown model or invalid arguments.' >&2; exit 2; }
      [ "$3" = auto ] || valid_port "$3" || { echo 'Use Automatic or a decimal port from 1024 to 65535.'; exit 2; }
      mutate "$1" "$3"; exit $?;;
  esac
  [ "$#" = 2 ] && select_model "$2" || { echo 'Unknown model or invalid arguments.' >&2; exit 2; }
  case "$1" in
    state) status; printf '%s\n' "$state";;
    inspect) status; printf '%s %s %s\n' "$worker" "$actual" "$state";;
    inspect-port) status; mode=$(read_port "$control/ports" auto) || mode=invalid; printf '%s %s %s %s\n' "$worker" "$actual" "$mode" "$state";;
    inspect-library) status; mode=$(read_port "$control/ports" auto) || mode=invalid; printf '%s %s %s %s %s %s %s\n' "$worker" "$actual" "$mode" "$slot_ctx" "$registered_backend" "$submitted_budget" "$state";;
    inspect-library-kv)
      status
      mode=$(read_port "$control/ports" auto) || mode=invalid
      printf 'worker=%s\nport=%s\nmode=%s\ncontext=%s\nbackend=%s\nbudget=%s\nvision=%s\nstate=%s\n' \
        "$worker" "$actual" "$mode" "$slot_ctx" "$registered_backend" "$submitted_budget" "$submitted_vision" "$state";;
    endpoint) status; printf '%s %s\n' "$actual" "$state";;
    next-profile)
      if runtime_available && capture_profile; then printf '%s\n' "$profile"
      else printf '%s\n' "$verdict"; exit 1; fi;;
    context-info|recommendation-info|sampling-defaults) runtime_available >/dev/null 2>&1 && "$helpers/model-admission" "--$1" "$id";;
    splash-available)
      [ -x "$helpers/splash-worker" ] || { echo 'blocked This Roster build does not include the optional Splash worker.'; exit 1; }
      runtime_available || { printf '%s\n' "$verdict"; exit 1; }
      "$helpers/model-admission" --splash-available "$id";;
    plan) plan; printf '%s\n' "$verdict";;
    plan-slot|plan-library)
      profile_slot=0
      plan
      # A verified GGUF remains discoverable when memory admission denies launch.
      if [ "$1" = plan-library ]; then
        printf '%s %s %s\n' "$profile_slot" "${mode_kind:-default}" "$verdict"
      else
        printf '%s %s\n' "$profile_slot" "$verdict"
      fi;;
    plan-library-kv)
      profile_slot=0
      plan
      vision=0
      if [ "$profile_slot" -gt 0 ]; then vision=$vision_enabled; fi
      printf 'context=%s\nbackend=%s\nslots=%s\nvision=%s\ndraft=%s\nplan=%s\n' "$profile_slot" "${mode_kind:-default}" "${slots:-}" "$vision" "${draft_only:-0}" "$verdict";;
    start|start-anyway|restart|switch|switch-sleeping|stop) mutate "$1";;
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
         'start-anyway '*) printf '%s\nStarting may cause swapping. Start %s anyway this time? [y/N] ' "$verdict" "$id"
            IFS= read -r answer || exit 0
            case "$answer" in y|Y|yes|YES) mutate start-anyway;; *) echo 'No changes.';; esac;;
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
