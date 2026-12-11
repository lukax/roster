#!/bin/sh
# Exercise the library and both worker launch paths without launchd or model weights.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/roster-launch.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
import_test=${1:-}
if [ -z "$import_test" ]; then
  . ./scripts/sources.sh
  import_test=$work/test-local-import
  xcrun swiftc $(app_library_sources) tests/test_local_import.swift -o "$import_test"
fi
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" ROSTER_REPAIR_APP="$work/Roster.app"
helpers=$ROSTER_REPAIR_APP/Contents/Helpers
mkdir -p "$HOME" "$work/bin" "$helpers"
"$import_test" --check-names tests/model-names.tsv

export PATH="$work/bin:/usr/bin:/bin:/usr/sbin:/sbin"
cat > "$helpers/model-admission" <<'EOF'
#!/bin/sh
case $1 in
  --profile) ctx=4096; case "$2" in deepseek) ctx=32768;; deepseek41-coder) ctx=65536;; esac
    printf '512 %s %s 1 f16 none none\n%s\n-\n-\n' "$MODE" "$ctx" "$WEIGHTS";;
  --admit) echo 'start fits';;
  *) exit 1;;
esac
EOF
cat > "$work/bin/launchctl" <<'EOF'
#!/bin/sh
set -eu
case $1 in
  list) printf 'PID\tStatus\tLabel\n'; [ -z "${WORKER_PID:-}" ] || printf '%s\t0\tlocal.roster.deepseek-flash\n' "$WORKER_PID";;
  submit) while [ "$1" != -- ]; do shift; done; shift; export WORKER_PID=$$; exec "$@";;
  *) exit 1;;
esac
EOF
printf '#!/bin/sh\necho Proto\n' > "$work/bin/netstat"
printf '#!/bin/sh\nexit 1\n' > "$work/bin/defaults"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "$HOME/server-argv"\n' > "$helpers/llama-server"
ln "$helpers/llama-server" "$helpers/mlx-worker"
chmod +x "$work/bin"/* "$helpers"/*
assert_arg() {
  awk -v flag="$1" -v expected="$2" '$0 == flag { count++; if (getline <= 0 || $0 != expected) bad=1 }
    END {exit !(count == 1 && !bad)}' "$HOME/server-argv" || {
      printf 'Expected exactly one %s %s; got:\n' "$1" "$2" >&2; cat "$HOME/server-argv" >&2; exit 1;
  }
}
while IFS="$(printf '\t')" read -r backend file expected; do
  rm -f "$HOME/server-argv"
  case $backend in gguf) mode=cpu;; mlx) mode=mlx;; *) exit 1;; esac
  MODE=$mode WEIGHTS="$work/$file" sh scripts/models.sh start hub-abcd >/dev/null
  assert_arg --alias "$expected"
done < tests/model-names.tsv

dir="$HOME/Models/DeepSeek-V4-Flash-0731/UD-IQ2_M"
mkdir -p "$dir"
for n in 00001 00002 00003; do printf x > "$dir/DeepSeek-V4-Flash-0731-UD-IQ2_M-$n-of-00003.gguf"; done
rm -f "$HOME/server-argv"
MODE=metal WEIGHTS="$dir/DeepSeek-V4-Flash-0731-UD-IQ2_M-00001-of-00003.gguf" sh scripts/models.sh start deepseek >/dev/null
assert_arg --alias DeepSeek-V4-Flash
assert_arg --ctx-size 32768
assert_arg --parallel 1
assert_arg --batch-size 1024
assert_arg --ubatch-size 1024

cdir="$HOME/Models/DeepSeek-V4.1-Flash-1017-GSQ-RCO-Coder/54229d38d588a66d1c6cff08af7b281b9326c656/IQ2_XXS"
mkdir -p "$cdir"
for n in 00001 00002 00003 00004 00005 00006; do
  printf x > "$cdir/DeepSeek-V4.1-Flash-1017-GSQ-RCO-Coder-IQ2_XXS-$n-of-00006.gguf"
done
rm -f "$HOME/server-argv"
MODE=metal WEIGHTS="$cdir/DeepSeek-V4.1-Flash-1017-GSQ-RCO-Coder-IQ2_XXS-00001-of-00006.gguf" sh scripts/models.sh start deepseek41-coder >/dev/null
assert_arg --alias DeepSeek-V4.1-Flash-1017-GSQ-RCO-Coder
assert_arg --ctx-size 65536
assert_arg --parallel 1
assert_arg --batch-size 1024
assert_arg --ubatch-size 1024
assert_arg --load-mode mmap
assert_arg --lazy-mode on
assert_arg --gpu-layers all
assert_arg --sleep-idle-seconds 900
if awk '$0 == "--spec-type" {found=1} END {exit !found}' "$HOME/server-argv"; then
  echo 'The DeepSeek V4.1 Coder must not enable speculative decoding.' >&2; exit 1
fi
echo 'launch contracts: library names, worker aliases and DeepSeek profiles OK'
