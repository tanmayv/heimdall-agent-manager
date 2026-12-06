// Linux x86-64 entry point. Keep this binary at the baseline ISA and resolve
// the worker relative to the real executable, never cwd, argv[0], or PATH.
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    (void)argc;
    // GCC's CPU detection uses CPUID and checks OSXSAVE/XCR0 for AVX.
    // Match every extra feature enabled for the optimized ggml variant.
    const char *worker = __builtin_cpu_supports("avx2") &&
                         __builtin_cpu_supports("fma") &&
                         __builtin_cpu_supports("f16c") &&
                         __builtin_cpu_supports("bmi2") &&
                         __builtin_cpu_supports("popcnt") &&
                         __builtin_cpu_supports("sse3") &&
                         __builtin_cpu_supports("ssse3") &&
                         __builtin_cpu_supports("sse4.1") &&
                         __builtin_cpu_supports("sse4.2")
                       ? "ham-embedding-avx2" : "ham-embedding-baseline";
    char path[PATH_MAX];
    ssize_t n = readlink("/proc/self/exe", path, sizeof(path));
    if (n < 0) {
        perror("ham-embedding: readlink /proc/self/exe");
        return 126;
    }
    if ((size_t)n < sizeof(path)) {
        path[n] = '\0';
        char *leaf = strrchr(path, '/');
        if (leaf && strlen(worker) < sizeof(path) - (size_t)(leaf + 1 - path)) {
            strcpy(leaf + 1, worker);
            // Preserve the worker's stdin/stdout pipes, environment and PID.
            execv(path, argv);
            perror(path);
            return 126;
        }
    }
    fputs("ham-embedding: executable path too long or invalid\n", stderr);
    return 126;
}
