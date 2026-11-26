#!/bin/sh
set -eu
# Use the same runtime resolution and single-active-model guard as the GUI.
exec "$(dirname "$(/usr/bin/realpath "$0")")/../models.sh" start deepseek
