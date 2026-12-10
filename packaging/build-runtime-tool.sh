#!/bin/sh
# Build only into the caller's private work directory; never ship this executable.
set -eu
here=$(dirname "$0")
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
exec /usr/bin/xcrun swiftc -O -parse-as-library -I "$sdk/usr/include/libxml2" \
    "$here/runtime-tool.swift" "$here/stage-images.swift" "$here/probe-runtime.swift" -o "${1:?missing output path}"
