#!/bin/zsh
set -eu
# CLI and app starts share the same locked admission check.
exec "${0:A:h}/../models.sh" start deepseek
