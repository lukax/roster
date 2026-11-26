#!/bin/zsh
set -eu
exec "${0:A:h}/../models.sh" stop deepseek
