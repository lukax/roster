#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
cd "$(dirname "$0")"
exec /bin/sh ./install.sh --restore "$PWD/recovery.zip" --no-open
