#!/bin/sh
set -eu
label=local.doorman-training.deepseek-flash
if launchctl list "$label" >/dev/null 2>&1; then
  echo 'DeepSeek job already registered.'; exit 0
fi
dir="$HOME/Models/DeepSeek-V4-Flash-0731"
server=$(command -v llama-server)
worker=$(cd "$(dirname "$0")" && pwd)/run.sh
if [ "$(/usr/sbin/sysctl -n iogpu.wired_limit_mb)" != 98304 ]; then
  sudo /usr/sbin/sysctl -w iogpu.wired_limit_mb=98304
fi
launchctl submit -l "$label" -o "$dir/server.log" -e "$dir/server.log" -- /bin/sh "$worker" "$server" "$dir"
echo "DeepSeek job submitted. Log: $dir/server.log"
