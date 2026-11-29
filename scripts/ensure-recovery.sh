#!/bin/sh
# Call only from a verified installation, after the bundled tool inventory passes.
set -eu
if [ "$#" != 1 ] || [ "$1" != "$HOME/Applications/Local Models.app" ]; then
  echo 'Run the recovery check from the verified Local Models app in ~/Applications.' >&2
  exit 2
fi
exec "$1/Contents/Helpers/recovery-kit" "$1"
