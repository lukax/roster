#include "EngineBridge.h"

#include <cerrno>
#include <fcntl.h>
#include <spawn.h>
#include <cmath>
#include <cstdlib>
#include <sys/socket.h>
#include <unistd.h>

#include "llama.h"
#include "common.h"
#include "jinja/parser.h"
#include "json.h"

#include <memory>
#include <stdexcept>

struct SplashVocab {
    std::unique_ptr<llama_model, decltype(&llama_model_free)> model{nullptr, llama_model_free};
    const llama_vocab * vocab;
    jinja::program program;
    llama_token think, endThink;
};
struct SplashTokens {
    std::vector<llama_token> ids;
    bool thinking = false;
};

SplashVocab * splash_vocab_open(const char * gguf) {
    try {
        auto state = std::make_unique<SplashVocab>();
        auto params = llama_model_default_params();
        params.vocab_only = true;
        params.n_gpu_layers = 0;
        state->model.reset(llama_model_load_from_file(gguf, params));
        if (!state->model) return nullptr;
        state->vocab = llama_model_get_vocab(state->model.get());
        const char * source = llama_model_chat_template(state->model.get(), nullptr);
        if (!source || !*source || !state->vocab) return nullptr;
        state->program = jinja::parse_from_tokens(jinja::lexer().tokenize(source));
        const auto open = common_tokenize(state->vocab, "<think>", false, true);
        const auto close = common_tokenize(state->vocab, "</think>", false, true);
        if (open.size() != 1 || close.size() != 1 || open == close) return nullptr;
        state->think = open.front();
        state->endThink = close.front();
        return state.release();
    } catch (const std::exception &) { return nullptr; }
}
void splash_vocab_close(SplashVocab * state) { delete state; }
int32_t splash_vocab_count(const SplashVocab * state) { return llama_vocab_n_tokens(state->vocab); }

SplashTokens * splash_tokenize(const SplashVocab * state, const uint8_t * bytes, size_t size) {
    try {
        auto result = std::make_unique<SplashTokens>();
        if (size) result->ids = common_tokenize(state->vocab, std::string(reinterpret_cast<const char *>(bytes), size), false, false);
        return result.release();
    } catch (const std::exception &) { return nullptr; }
}

SplashTokens * splash_prepare(const SplashVocab * state, const uint8_t * bytes, size_t size, bool thinking) {
    try {
        // Render this GGUF's actual Jinja program. Keep provenance through macros, string
        // joins and tool-history serialization: only template literals may become controls.
        jinja::context context;
        auto inputs = common_json::parse(std::string(reinterpret_cast<const char *>(bytes), size));
        jinja::global_from_json(context, inputs, jinja::MARK_INPUT);
        context.set_val("enable_thinking", jinja::mk_val<jinja::value_bool>(thinking));
        context.set_val("reasoning_effort", jinja::mk_val<jinja::value_string>(thinking ? "high" : "off"));
        context.set_val("add_generation_prompt", jinja::mk_val<jinja::value_bool>(true));
        auto rendered = jinja::runtime::gather_string_parts(jinja::runtime(context).execute(state->program));
        auto result = std::make_unique<SplashTokens>();
        for (const auto & part : rendered->val_str.parts) {
            auto tokens = common_tokenize(state->vocab, part.val, false, !part.is_input());
            result->ids.insert(result->ids.end(), tokens.begin(), tokens.end());
        }
        // The supported template ends in an open or explicitly closed thinking block.
        // Never guess a private channel's initial state from the client's preference.
        if (result->ids.empty()) return nullptr;
        if (result->ids.back() == state->think) result->thinking = true;
        else if (result->ids.back() != state->endThink) return nullptr;
        return result.release();
    } catch (const std::exception &) { return nullptr; }
}
const int32_t * splash_tokens_data(const SplashTokens * tokens) { return tokens->ids.data(); }
size_t splash_tokens_count(const SplashTokens * tokens) { return tokens->ids.size(); }
bool splash_tokens_thinking(const SplashTokens * tokens) { return tokens->thinking; }
void splash_tokens_free(SplashTokens * tokens) { delete tokens; }
int32_t splash_token_piece(const SplashVocab * state, int32_t id, char * out, int32_t capacity) {
    return llama_token_to_piece(state->vocab, id, out, capacity, 0, true);
}

bool splash_meta_number(const SplashVocab * state, const char * key, double * out) {
    char buffer[64];
    const int32_t n = llama_model_meta_val_str(state->model.get(), key, buffer, sizeof buffer);
    if (n <= 0 || n >= static_cast<int32_t>(sizeof buffer)) return false;
    char * end = nullptr;
    const double value = strtod(buffer, &end);
    if (end == buffer || *end != '\0' || !std::isfinite(value)) return false;
    *out = value;
    return true;
}

int32_t splash_single_special(const SplashVocab * state, const char * text) {
    try {
        const auto ids = common_tokenize(state->vocab, text, false, true);
        return ids.size() == 1 ? ids[0] : LLAMA_TOKEN_NULL;
    } catch (const std::exception &) { return LLAMA_TOKEN_NULL; }
}

int splash_spawn(const char * executable, const char * package, const char * home,
                 const char * context, const char * budget, int * fd, int * pid) {
    std::string homeEnv = std::string("HOME=") + home;
    const char * argv[] = { "/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)",
        executable, "serve-native", package, context, budget, "0", "--weights", "original", "--ane", "off",
        "--max-concurrent-requests", "1", "--kv-format", "bf16", "--idle-release", "off",
        "--persistent-cache", "off", nullptr };
    const char * env[] = { homeEnv.c_str(), "PATH=/nonexistent", "LC_ALL=C", nullptr };
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) < 0) return errno;
    int enabled = 1;
    int error = 0;
    if (fcntl(pair[0], F_SETFD, FD_CLOEXEC) < 0 || fcntl(pair[1], F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(pair[0], F_SETFL, O_NONBLOCK) < 0 ||
        setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) < 0) error = errno;
    posix_spawnattr_t attr;
    if (!error && !(error = posix_spawnattr_init(&attr))) {
        posix_spawn_file_actions_t actions;
        if (!(error = posix_spawn_file_actions_init(&actions))) {
            if (!(error = posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT)) &&
                !(error = posix_spawn_file_actions_adddup2(&actions, pair[1], STDIN_FILENO)) &&
                !(error = posix_spawn_file_actions_adddup2(&actions, pair[1], STDOUT_FILENO)) &&
                !(error = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0))) {
                error = posix_spawn(pid, argv[0], &actions, &attr, const_cast<char **>(argv), const_cast<char **>(env));
            }
            posix_spawn_file_actions_destroy(&actions);
        }
        posix_spawnattr_destroy(&attr);
    }
    close(pair[1]);
    if (error) close(pair[0]);
    else *fd = pair[0];
    return error;
}
