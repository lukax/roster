#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Spawn a sealed executable under a network-denying sandbox. Only `input` as stdin,
// `output` as stdout and /dev/null on stderr survive exec; the caller keeps both open.
int splash_spawn(const char * executable, const char * package, const char * home,
                 const char * context, const char * budget, const char * lanes, bool vision, int input, int output, int * pid);

typedef struct SplashVocab SplashVocab;
typedef struct SplashTokens SplashTokens;
SplashVocab * splash_vocab_open(const char * gguf);
void splash_vocab_close(SplashVocab * vocab);
int32_t splash_vocab_count(const SplashVocab * vocab);
int32_t splash_single_special(const SplashVocab * vocab, const char * text);
SplashTokens * splash_tokenize(const SplashVocab * vocab, const uint8_t * bytes, size_t size);
SplashTokens * splash_prepare(const SplashVocab * vocab, const uint8_t * request_json, size_t size, bool thinking);
const int32_t * splash_tokens_data(const SplashTokens * tokens);
size_t splash_tokens_count(const SplashTokens * tokens);
bool splash_tokens_thinking(const SplashTokens * tokens);
void splash_tokens_free(SplashTokens * tokens);
int32_t splash_token_piece(const SplashVocab * vocab, int32_t id, char * out, int32_t capacity);
// A numeric GGUF metadata value, e.g. "general.sampling.temp". False when absent or not a number.
bool splash_meta_number(const SplashVocab * vocab, const char * key, double * out);

#ifdef __cplusplus
}
#endif
