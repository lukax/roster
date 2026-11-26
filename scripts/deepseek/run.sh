#!/bin/sh
set -eu
server=$1
prefix="$2/UD-IQ2_M/DeepSeek-V4-Flash-0731-UD-IQ2_M"
echo 'Waiting for all three model shards.'
for shard in 00001 00002 00003; do
  while [ ! -f "$prefix-$shard-of-00003.gguf" ]; do sleep 5; done
done
exec "$server" --model "$prefix-00001-of-00003.gguf" --alias deepseek-flash --host 127.0.0.1 --port 8088 --ctx-size 4096 --parallel 1 --gpu-layers all
