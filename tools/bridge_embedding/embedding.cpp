// Bridge-local llama.cpp worker. Only public model metadata is in argv.
// Text and vectors pass through anonymous local IPC. A bounded batch shares the
// verified model and context, then the process exits before vault lock proceeds.
// --serve-v1 keeps the verified model loaded for query embeddings until the
// idle deadline expires, the Bridge closes its channel, or the process is killed.
#if defined(__APPLE__)
#define __STDC_WANT_LIB_EXT1__ 1
#endif
#include "llama.h"
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <sys/resource.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>
#include <cerrno>
#include <cstring>
#include <openssl/evp.h>
#if defined(__linux__)
#include <sys/mman.h>
#include <sys/prctl.h>
#elif defined(__APPLE__)
#include <sys/ptrace.h>
#include <string>
#else
#error "ham-embedding requires Linux or macOS"
#endif
#include <memory>
#include <string_view>
#include <utility>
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

static llama_context *context_open(llama_model *model, bool batch) {
    auto config = llama_context_default_params();
    config.n_ctx = 512;
    config.n_seq_max = batch ? 64 : 1;
    config.n_batch = 512;
    config.n_ubatch = 512;
    config.n_threads = 2;
    config.n_threads_batch = 2;
    config.embeddings = true;
    config.pooling_type = LLAMA_POOLING_TYPE_CLS;
    return llama_init_from_model(model, config);
}

static int32_t normalize(const float *pooled, float *out, int32_t dims) {
    if (!pooled) return 0;
    double length2 = 0;
    for (int32_t i = 0; i < dims; ++i)
        length2 += static_cast<double>(pooled[i]) * pooled[i];
    if (!std::isfinite(length2) || length2 <= 0) return 0;
    const double length = std::sqrt(length2);
    for (int32_t i = 0; i < dims; ++i)
        out[i] = static_cast<float>(pooled[i] / length);
    return 1;
}

static void wipe_bytes(void *data, size_t bytes) noexcept {
    if (!bytes) return;
#if defined(__APPLE__)
    memset_s(data, bytes, 0, bytes);
#else
    explicit_bzero(data, bytes);
#endif
}

// Own and wipe the buffers under this worker's control on every exit path.
struct Wipe {
    void *data;
    size_t bytes;
    ~Wipe() { wipe_bytes(data, bytes); }
};

static std::vector<llama_token> tokenize(llama_model *model, const char *text, size_t size) {
    if (std::string_view(text, size).find("vault:") != std::string_view::npos) return {};
    const auto *vocab = llama_model_get_vocab(model);
    const auto count = llama_tokenize(vocab, text, size, nullptr, 0, true, false);
    if (count >= 0 || count < -512) return {};
    std::vector<llama_token> tokens(-count);
    if (llama_tokenize(vocab, text, size, tokens.data(), tokens.size(), true, false) != -count) {
        wipe_bytes(tokens.data(), tokens.size() * sizeof(llama_token));
        return {};
    }
    return tokens;
}

static int32_t infer(llama_model *model, llama_context *ctx, const char *text,
                     int32_t size, float *out, int32_t dims) {
    auto tokens = tokenize(model, text, size);
    if (tokens.empty()) return -1;
    const Wipe wipe_tokens{tokens.data(), tokens.size() * sizeof(llama_token)};
    if (llama_decode(ctx, llama_batch_get_one(tokens.data(), tokens.size())) != 0) return 0;
    return normalize(llama_get_embeddings_seq(ctx, 0), out, dims);
}

struct ScopedBatch {
    llama_batch batch = llama_batch_init(512, 0, 1);
    ~ScopedBatch() {
        wipe_bytes(batch.token, batch.n_tokens * sizeof(llama_token));
        llama_batch_free(batch);
    }
};

static int infer_batch(llama_model *model, llama_context *ctx, const char *input,
                       size_t size, int32_t dims) {
    struct Row {
        std::vector<llama_token> tokens;
        int seq = -1;
        explicit Row(std::vector<llama_token> t) : tokens(std::move(t)) {}
        Row(Row &&) = default;
        ~Row() { wipe_bytes(tokens.data(), tokens.size() * sizeof(llama_token)); }
    };
    std::vector<Row> rows;
    rows.reserve(64);
    for (size_t offset = 0; offset < size;) {
        if (rows.size() == 64 || size - offset < 2) return 1;
        const auto *p = reinterpret_cast<const unsigned char *>(input + offset);
        const auto length = size_t(p[0]) | (size_t(p[1]) << 8);
        offset += 2;
        if (length == 0 || length > size - offset) return 1;
        rows.emplace_back(tokenize(model, input + offset, length));
        offset += length;
    }
    ScopedBatch storage;
    auto &batch = storage.batch;
    for (size_t begin = 0; begin < rows.size();) {
        size_t end = begin;
        int32_t seq = 0;
        wipe_bytes(batch.token, batch.n_tokens * sizeof(llama_token));
        batch.n_tokens = 0;
        while (end < rows.size()) {
            auto &row = rows[end];
            if (row.tokens.size() > static_cast<size_t>(512 - batch.n_tokens)) break;
            if (!row.tokens.empty()) {
                row.seq = seq++;
                for (size_t pos = 0; pos < row.tokens.size(); ++pos) {
                    const int32_t i = batch.n_tokens++;
                    batch.token[i] = row.tokens[pos];
                    batch.pos[i] = pos;
                    batch.n_seq_id[i] = 1;
                    batch.seq_id[i][0] = row.seq;
                    batch.logits[i] = 1;
                }
            }
            ++end;
        }
        if (batch.n_tokens > 0) {
            if (auto memory = llama_get_memory(ctx)) llama_memory_clear(memory, false);
            if (llama_decode(ctx, batch) != 0) return 1;
        }
        for (auto i = begin; i < end; ++i) {
            float out[1024]{};
            const Wipe wipe_out{out, sizeof(out)};
            const auto seq_id = rows[i].seq;
            if (seq_id >= 0 && !normalize(llama_get_embeddings_seq(ctx, seq_id), out, dims))
                return 1;
            if (std::fputc(seq_id >= 0 ? 1 : 0, stdout) == EOF ||
                std::fwrite(out, sizeof(float), dims, stdout) != static_cast<size_t>(dims))
                return 1;
        }
        begin = end;
    }
    return std::fflush(stdout) == 0 ? 0 : 1;
}

struct ScopedFd {
    int fd;
    ~ScopedFd() { if (fd >= 0) close(fd); }
};

// Hash the same bytes we copy, never the cache path llama.cpp would reopen.
static bool copy_verified_weights(const char *path, int target, long size,
                             const char *expected) {
    ScopedFd src{open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)};
    struct stat st{};
    if (src.fd < 0 || fstat(src.fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size != size)
        return false;
    std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)> hash(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    if (!hash || EVP_DigestInit_ex(hash.get(), EVP_sha256(), nullptr) != 1)
        return false;
    unsigned char tmp[64 * 1024];
    for (long remaining = size; remaining > 0;) {
        const size_t limit = remaining < static_cast<long>(sizeof(tmp)) ? remaining : sizeof(tmp);
        const auto n = read(src.fd, tmp, limit);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || EVP_DigestUpdate(hash.get(), tmp, n) != 1) return false;
        for (ssize_t sent = 0; sent < n;) {
            const auto w = write(target, tmp + sent, n - sent);
            if (w < 0 && errno == EINTR) continue;
            if (w <= 0) return false;
            sent += w;
        }
        remaining -= n;
    }
    unsigned char digest[32];
    unsigned int length = 0;
    if (EVP_DigestFinal_ex(hash.get(), digest, &length) != 1 || length != sizeof(digest))
        return false;
    char actual[65]{};
    constexpr const char *hex = "0123456789abcdef";
    for (size_t i = 0; i < sizeof(digest); ++i) {
        actual[2*i] = hex[digest[i] >> 4];
        actual[2*i+1] = hex[digest[i] & 15];
    }
    return std::strcmp(actual, expected) == 0;
}

static bool snapshot_weights(const char *path, long size, const char *expected,
                             ScopedFd &snapshot) {
#if defined(__linux__)
    snapshot.fd = memfd_create("ham-embedding-weights", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    return snapshot.fd >= 0 && copy_verified_weights(path, snapshot.fd, size, expected) &&
        fcntl(snapshot.fd, F_ADD_SEALS,
              F_SEAL_WRITE | F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL) == 0;
#else
    const char *tmp = std::getenv("TMPDIR");
    std::string dir = tmp && tmp[0] == '/' ? tmp : "/tmp";
    dir += "/ham-embedding.XXXXXX";
    std::string name = dir + "/weights";
    if (!mkdtemp(dir.data())) return false; // mode 0700
    std::memcpy(name.data(), dir.data(), dir.size());
    ScopedFd writer{open(name.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600)};
    if (writer.fd < 0) {
        rmdir(dir.c_str());
        return false;
    }
    // Darwin /dev/fd duplicates the supplied descriptor. Open a separate
    // read-only descriptor, unlink the private name before writing anything,
    // then let the writer close before the read-only fd goes to llama.cpp.
    snapshot.fd = open(name.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    const bool unlinked = unlink(name.c_str()) == 0;
    const bool removed = rmdir(dir.c_str()) == 0;
    struct stat read_stat{}, write_stat{};
    return snapshot.fd >= 0 && unlinked && removed &&
        fstat(snapshot.fd, &read_stat) == 0 && fstat(writer.fd, &write_stat) == 0 &&
        read_stat.st_dev == write_stat.st_dev && read_stat.st_ino == write_stat.st_ino &&
        read_stat.st_nlink == 0 &&
        copy_verified_weights(path, writer.fd, size, expected);
#endif
}

static bool disable_dumps() {
    const struct rlimit no_core = {0, 0};
    if (setrlimit(RLIMIT_CORE, &no_core) != 0) return false;
#if defined(__linux__)
    return prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) == 0;
#else
    return ptrace(PT_DENY_ATTACH, 0, nullptr, 0) == 0;
#endif
}

using QueryClock = std::chrono::steady_clock;
#ifndef HAM_EMBEDDING_QUERY_IDLE_MS
#define HAM_EMBEDDING_QUERY_IDLE_MS 300000
#endif
static constexpr auto query_idle = std::chrono::milliseconds(HAM_EMBEDDING_QUERY_IDLE_MS);

static bool read_exact(void *buffer, size_t size, QueryClock::time_point deadline) {
    auto *p = static_cast<unsigned char *>(buffer);
    for (size_t got = 0; got < size;) {
        const auto left = std::chrono::ceil<std::chrono::milliseconds>(deadline - QueryClock::now());
        if (left.count() <= 0) return false;
        struct pollfd input{STDIN_FILENO, POLLIN, 0};
        const int ready = poll(&input, 1, static_cast<int>(left.count()));
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0 || !(input.revents & POLLIN)) return false;
        const auto n = read(STDIN_FILENO, p + got, size - got);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        got += static_cast<size_t>(n);
    }
    return true;
}

static bool write_exact(const void *buffer, size_t size) {
    const auto *p = static_cast<const unsigned char *>(buffer);
    for (size_t sent = 0; sent < size;) {
        const auto n = write(STDOUT_FILENO, p + sent, size - sent);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        sent += static_cast<size_t>(n);
    }
    return true;
}

// Little-endian uint16 length then raw text per query; length 0 or EOF ends
// the session. Each reply is one status byte (1=embedded, 0=not embeddable)
// and dims native float32s. Retain the model only, never a live query context.
static int serve(llama_model *model, int32_t dims) {
    for (;;) {
        // The parent may be parked with the channel open. Neither that nor
        // a partial frame can keep the resident worker waiting indefinitely.
        const auto deadline = QueryClock::now() + query_idle;
        unsigned char header[2];
        if (!read_exact(header, sizeof(header), deadline)) return 0;
        const size_t length = size_t(header[0]) | (size_t(header[1]) << 8);
        if (length == 0) return 0;
        char text[4096];
        float out[1024]{};
        const Wipe wipe_out{out, sizeof(out)};
        int result;
        {
            const Wipe wipe_text{text, sizeof(text)};
            if (length > sizeof(text) || !read_exact(text, length, deadline)) return 1;
            std::unique_ptr<llama_context, decltype(&llama_free)> ctx(context_open(model, false), llama_free);
            if (!ctx) return 1;
            result = infer(model, ctx.get(), text, static_cast<int32_t>(length), out, dims);
        }
        if (result == 0) return 1;
        const unsigned char status = result == 1 ? 1 : 0;
        if (!write_exact(&status, sizeof(status)) || !write_exact(out, dims * sizeof(float))) return 1;
    }
}

int main(int argc, char **argv) try {
    if (argc == 2 && std::strcmp(argv[1], "--version") == 0) {
        if (std::puts("ham-embedding protocol=1 modes=single,--batch-v1,--serve-v1") == EOF)
            return 1;
        return std::fflush(stdout) == 0 ? 0 : 1;
    }
    // Prevent a crash in the worker from dumping a plaintext prompt or vector.
    const bool batch = argc == 6 && std::strcmp(argv[5], "--batch-v1") == 0;
    const bool serving = argc == 6 && std::strcmp(argv[5], "--serve-v1") == 0;
    if ((argc != 5 && !batch && !serving) || !disable_dumps()) return 1;
    char *end = nullptr;
    const long dims = std::strtol(argv[2], &end, 10);
    if (*end || dims < 1 || dims > 1024) return 1;
    errno = 0;
    const long bytes = std::strtol(argv[4], &end, 10);
    if (errno || *end || bytes < 1 || bytes > 512L * 1024 * 1024 || std::strlen(argv[3]) != 64)
        return 1;
    ScopedFd snapshot{-1};
    if (!snapshot_weights(argv[1], bytes, argv[3], snapshot)) return 3;
    char verified[64];
#if defined(__linux__)
    std::snprintf(verified, sizeof(verified), "/proc/self/fd/%d", snapshot.fd);
#else
    std::snprintf(verified, sizeof(verified), "/dev/fd/%d", snapshot.fd);
#endif
    std::unique_ptr<void, decltype(&model_close)> model(model_open(verified, dims), model_close);
    if (!model) return 1;

    if (serving) return serve(static_cast<llama_model *>(model.get()), dims);
    char input[4097];
    const Wipe wipe_input{input, sizeof(input)};
    const size_t size = std::fread(input, 1, sizeof(input), stdin);
    if (std::ferror(stdin) || size == 0 || size == sizeof(input)) return 1;
    static_assert(sizeof(float) == 4, "Bridge worker protocol uses native float32");
    auto *loaded = static_cast<llama_model *>(model.get());
    std::unique_ptr<llama_context, decltype(&llama_free)> ctx(context_open(loaded, batch), llama_free);
    if (!ctx) return 1;
    if (!batch) {
        float out[1024];
        const Wipe wipe_out{out, sizeof(out)};
        const int result = infer(loaded, ctx.get(), input, size, out, dims);
        if (result != 1) return result == -1 ? 2 : 1;
        return std::fwrite(out, sizeof(float), dims, stdout) == static_cast<size_t>(dims)
            && std::fflush(stdout) == 0 ? 0 : 1;
    }
    // Little-endian uint16 length per row, then raw text. Each result has
    // one status byte (1=embedded, 0=too many tokens), then dims float32s.
    return infer_batch(loaded, ctx.get(), input, size, dims);
} catch (...) {
    return 1;
}
