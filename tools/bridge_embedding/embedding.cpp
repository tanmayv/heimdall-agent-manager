// Bridge-local llama.cpp worker. Only public model metadata is in argv.
// Text and vectors pass through anonymous pipes, and this process exits after
// each inference so no llama.cpp context survives a request.
#include "llama.h"
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <sys/resource.h>
#include <sys/prctl.h>
#include <memory>
#include <vector>

static void *model_open(const char *path, int32_t dims) noexcept {
    try {
        // llama.cpp's diagnostic stream is not part of the bridge's logging.
        llama_log_set([](enum ggml_log_level, const char *, void *) {}, nullptr);
        llama_backend_init();
        auto params = llama_model_default_params();
        params.n_gpu_layers = 0;
        auto *model = llama_model_load_from_file(path, params);
        if (!model) return nullptr;
        if (llama_model_n_embd(model) != dims) {
            llama_model_free(model);
            return nullptr;
        }
        return model;
    } catch (...) {
        return nullptr;
    }
}

static void model_close(void *handle) noexcept {
    llama_model_free(static_cast<llama_model *>(handle));
}

static int32_t infer(
    void *handle, const char *text, int32_t size, float *out, int32_t dims
) noexcept {
    try {
        auto *model = static_cast<llama_model *>(handle);
        if (!model || size < 1 || dims != llama_model_n_embd(model)) return 0;
        const auto *vocab = llama_model_get_vocab(model);
        auto count = llama_tokenize(vocab, text, size, nullptr, 0, true, false);
        if (count >= 0 || count < -512) return -1;
        std::vector<llama_token> tokens(-count);
        count = llama_tokenize(vocab, text, size, tokens.data(), tokens.size(), true, false);
        if (count < 1) return -1;

        auto config = llama_context_default_params();
        config.n_ctx = 512;
        config.n_batch = 512;
        config.n_ubatch = 512;
        config.n_threads = 2;
        config.n_threads_batch = 2;
        config.embeddings = true;
        config.pooling_type = LLAMA_POOLING_TYPE_CLS;
        std::unique_ptr<llama_context, decltype(&llama_free)> ctx(
            llama_init_from_model(model, config), llama_free);
        if (!ctx || llama_decode(ctx.get(), llama_batch_get_one(tokens.data(), count)) != 0)
            return 0;
        auto *pooled = llama_get_embeddings_seq(ctx.get(), 0);
        if (!pooled) return 0;
        double length2 = 0;
        for (int32_t i = 0; i < dims; ++i)
            length2 += static_cast<double>(pooled[i]) * pooled[i];
        if (!std::isfinite(length2) || length2 <= 0) return 0;
        const double length = std::sqrt(length2);
        for (int32_t i = 0; i < dims; ++i)
            out[i] = static_cast<float>(pooled[i] / length);
        return 1;
    } catch (...) {
        return 0;
    }
}

int main(int argc, char **argv) {
    // Prevent a crash in the worker from dumping a plaintext prompt or vector.
    const struct rlimit no_core = {0, 0};
    if (argc != 3 || setrlimit(RLIMIT_CORE, &no_core) != 0 ||
        prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) != 0) return 1;
    char *end = nullptr;
    const long dims = std::strtol(argv[2], &end, 10);
    if (*end || dims < 1 || dims > 1024) return 1;
    char input[4097];
    const size_t size = std::fread(input, 1, sizeof(input), stdin);
    if (std::ferror(stdin) || size == 0 || size == sizeof(input)) return 1;
    std::unique_ptr<void, decltype(&model_close)> model(model_open(argv[1], dims), model_close);
    if (!model) return 1;
    float out[1024];
    static_assert(sizeof(float) == 4, "Bridge worker protocol uses native float32");
    const int result = infer(model.get(), input, size, out, dims);
    if (result != 1) return result == -1 ? 2 : 1;
    return std::fwrite(out, sizeof(float), dims, stdout) == static_cast<size_t>(dims)
        && std::fflush(stdout) == 0 ? 0 : 1;
}
