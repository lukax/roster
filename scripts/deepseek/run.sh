#!/bin/sh
set -eu
# Only the registered worker owns the reservation for these waiting shards.
# Direct invocations must use the same admission path as every other start.
jobs=$(launchctl list) || { echo 'Cannot verify the managed DeepSeek worker.' >&2; exit 1; }
if ! printf '%s\n' "$jobs" | awk -v pid="$$" '$1 == pid && $3 == "local.doorman-training.deepseek-flash" {found=1} END {exit !found}'; then
  exec "$(/bin/zsh -fc 'print -r -- ${1:A:h}' _ "$0")/../models.sh" start deepseek
fi
server=$1
prefix="$2/UD-IQ2_M/DeepSeek-V4-Flash-0731-UD-IQ2_M"
echo 'Waiting for all three model shards.'
for shard in 00001 00002 00003; do
  while [ ! -f "$prefix-$shard-of-00003.gguf" ]; do sleep 5; done
done
exec "$server" --model "$prefix-00001-of-00003.gguf" --alias DeepSeek-V4-Flash --host 127.0.0.1 --port 8088 --ctx-size 4096 --parallel 1 --gpu-layers all
