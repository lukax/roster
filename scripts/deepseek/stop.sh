#!/bin/sh
set -eu
label=local.doorman-training.deepseek-flash
if launchctl list "$label" >/dev/null 2>&1; then
  launchctl remove "$label"
  echo 'Stopped the DeepSeek job.'
else
  echo 'No managed DeepSeek job.'
fi
