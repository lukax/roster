#!/bin/sh
set -eu
# Direct invocations must use admission. A submitted worker that loses its
# registration during Stop must exit, not request another launch.
if [ "${1:-}" != --worker ]; then
  exec "$(/bin/zsh -fc 'print -r -- ${1:A:h}' _ "$0")/../models.sh" start deepseek
fi
shift
jobs=$(launchctl list) || { echo 'Cannot verify the managed DeepSeek worker.' >&2; exit 1; }
if ! printf '%s\n' "$jobs" | awk -v pid="$$" '$1 == pid && $3 == "local.roster.deepseek-flash" {found=1} END {exit !found}'; then
  echo 'DeepSeek is no longer registered to this worker.' >&2; exit 1
fi
server=$1
prefix="$2/UD-IQ2_M/DeepSeek-V4-Flash-0731-UD-IQ2_M"
shift 2
# Already-registered workers from older installs have no --port argument.
if [ "${1:-}" = --port ]; then port=$2; shift 2; else port=8088; fi
# New controller registrations pass the admitted window; older ones keep the
# compact 4K profile.
ctx=4096
if [ "${1:-}" = --ctx-size ]; then ctx=$2; shift 2; fi
for shard in 00001 00002 00003; do
  file="$prefix-$shard-of-00003.gguf"
  [ -f "$file" ] && [ -s "$file" ] && [ -r "$file" ] || { echo "Missing DeepSeek shard: $file" >&2; exit 1; }
done
# Forward the submitted idle timeout and any capability override unchanged.
exec "$server" --model "$prefix-00001-of-00003.gguf" --alias DeepSeek-V4-Flash --host 127.0.0.1 --port "$port" \
  --ctx-size "$ctx" --parallel 1 --batch-size 1024 --ubatch-size 1024 --gpu-layers all "$@"
