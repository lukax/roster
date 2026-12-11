# Build-time only. Callers supply cache, a private work directory, and mode.
asset() { # filename sha256 https-url
  dest="$cache/$1"
  if [ -f "$dest" ] && printf '%s  %s\n' "$2" "$dest" | /usr/bin/shasum -a 256 -c - >/dev/null; then return; fi
  [ "$mode" = online ] || { echo "Offline: missing or corrupt $dest (SHA-256 $2)" >&2; exit 1; }
  /usr/bin/curl --disable --proto '=https' --proto-redir '=https' -fLsS "$3" -o "$work/$1"
  printf '%s  %s\n' "$2" "$work/$1" | /usr/bin/shasum -a 256 -c - >/dev/null
  mv -f "$work/$1" "$dest"
}
llama_source() {
  src_tar="llamacpp-src-$release.tar.gz"
  asset "$src_tar" 1c4ba891dd2411e1f09cf1b3c914439a272a0aaffd13f7314a1e1aea1b1e2f8d \
    "https://github.com/ggml-org/llama.cpp/archive/refs/tags/$release.tar.gz"
}
