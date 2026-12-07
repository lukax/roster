#!/bin/sh
# Exercise the installed dylib against real Qwen4 GGUF metadata, without loading tensors.
# Use the headers from the verified source archive retained by the patched runtime build.
set -eu
model=${1:?Usage: sh tests/check-qwen4-runtime.sh /path/to/first-shard.gguf [Roster.app]}
app=${2:-"$HOME/Applications/Roster.app"}
helpers="$app/Contents/Helpers"
read -r kind tag < "$app/Contents/Resources/runtime-kind"
case "$tag" in b*[!0-9]*|b|'') echo 'Invalid bundled build number' >&2; exit 1;; b*) ;; *) exit 1;; esac
archive="$HOME/Library/Caches/LocalModels-build/llamacpp-src-$tag.tar.gz"
work=$(mktemp -d "${TMPDIR:-/tmp}/roster-vocab.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
src="llama.cpp-$tag"
tar -xzf "$archive" -C "$work" "$src/include" "$src/ggml/include"
xcrun clang -std=c11 -I"$work/$src/include" -I"$work/$src/ggml/include" -x c - -x none \
    "$helpers/libllama.1.dylib" -Wl,-rpath,"$helpers" -o "$work/check" <<'C'
#include <llama.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    llama_backend_init();
    struct llama_model_params params = llama_model_default_params();
    params.vocab_only = true;
    struct llama_model *model = llama_model_load_from_file(argv[1], params);
    if (!model) return 1;
    char pre[32];
    if (llama_model_meta_val_str(model, "tokenizer.ggml.pre", pre, sizeof pre) < 0 || strcmp(pre, "qwen4")) {
        fprintf(stderr, "Expected a GGUF with the qwen4 pre-tokenizer\n"); return 1;
    }
    const struct llama_vocab *vocab = llama_model_get_vocab(model);
    const char text[] = "Hello, Qwen4! 你好";
    llama_token tokens[sizeof text];
    char decoded[sizeof text];
    int count = llama_tokenize(vocab, text, sizeof text - 1, tokens, sizeof text, false, false);
    int ok = count > 0 && llama_detokenize(vocab, tokens, count, decoded, sizeof decoded, false, false) == sizeof text - 1
        && memcmp(decoded, text, sizeof text - 1) == 0;
    llama_model_free(model);
    llama_backend_free();
    if (ok) printf("Qwen4 GGUF vocabulary loaded; mixed-language text round-tripped (%d tokens).\n", count);
    return ok ? 0 : 1;
}
C
"$work/check" "$model"
