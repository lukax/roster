#!/bin/sh
# All inputs are local. Supply Splash's extracted tokenizer directory or an empty
# directory to derive the pinned tokenizer directly from the verified GGUF.
set -eu
[ "$#" = 3 ] || [ "$#" = 4 ] || { echo 'usage: prepare-splash.sh FIRST_SHARD DRAFT_DIRECTORY TOKENIZER_DIRECTORY [PROJECTOR_GGUF]' >&2; exit 2; }
repo=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cache="$HOME/Library/Caches/LocalModels-build"
mkdir -p "$cache"
work=$(mktemp -d "$cache/.splash-prepare.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
/usr/bin/xcrun swiftc -O -parse-as-library "$repo/src/Inference/SplashPackage.swift" "$repo/packaging/splash-prepare.swift" -o "$work/prepare"
"$work/prepare" "$@"
