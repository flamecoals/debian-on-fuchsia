// Microbenchmark measuring posix_spawn() / clone(CLONE_VM | CLONE_VFORK) + execve()
// latency from a large-RSS parent process (simulating Bazel's 1–5 GiB JVM).
//
// Compile: gcc -O2 -o bench_vfork bench_vfork.c
// Run:     ./bench_vfork [rss_mb] [iters]
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a;
    double db = *(const double *)b;
    return (da > db) - (da < db);
}

static double read_proc_self_stat_ms(void) {
    char buf[4096];
    double t0 = now_ms();
    int fd = open("/proc/self/stat", O_RDONLY);
    if (fd >= 0) {
        (void)read(fd, buf, sizeof(buf));
        close(fd);
    }
    return now_ms() - t0;
}

int main(int argc, char **argv) {
    size_t rss_mb = (argc > 1) ? (size_t)atol(argv[1]) : 1024;
    int iters = (argc > 2) ? atoi(argv[2]) : 30;
    size_t bytes = rss_mb * 1024ULL * 1024ULL;

    char *mem = NULL;
    if (bytes > 0) {
        mem = mmap(NULL, bytes, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (mem == MAP_FAILED) {
            perror("mmap");
            return 1;
        }
        // Touch every page so RSS is actually committed.
        for (size_t off = 0; off < bytes; off += 4096) {
            mem[off] = (char)(off >> 12);
        }
    }

    double stat_before = read_proc_self_stat_ms();
    double *latencies = calloc((size_t)iters, sizeof(double));
    char *const child_argv[] = {"/bin/true", NULL};

    double t_start = now_ms();
    for (int i = 0; i < iters; i++) {
        // Dirty a few pages between spawns to exercise CoW clone chains.
        if (mem && bytes >= 4096 * 16) {
            for (size_t k = 0; k < 16; k++) {
                mem[((size_t)i * 65536 + k * 4096) % bytes] ^= 1;
            }
        }
        double t0 = now_ms();
        pid_t pid = 0;
        int rc = posix_spawn(&pid, "/bin/true", NULL, NULL, child_argv, environ);
        if (rc != 0) {
            fprintf(stderr, "posix_spawn failed: %s\n", strerror(rc));
            return 1;
        }
        int status = 0;
        if (waitpid(pid, &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
            fprintf(stderr, "waitpid failed or non-zero status: %d\n", status);
            return 1;
        }
        latencies[i] = now_ms() - t0;
    }
    double total_ms = now_ms() - t_start;
    double stat_after = read_proc_self_stat_ms();

    qsort(latencies, (size_t)iters, sizeof(double), cmp_double);
    double p50 = latencies[iters / 2];
    double p99 = latencies[(iters * 99) / 100];
    double mean = total_ms / (double)iters;
    double rate = (double)iters / (total_ms / 1000.0);

    printf("rss_mb=%zu iters=%d total_ms=%.1f mean_ms=%.2f p50_ms=%.2f p99_ms=%.2f spawns_per_sec=%.2f proc_stat_before_ms=%.2f proc_stat_after_ms=%.2f\n",
           rss_mb, iters, total_ms, mean, p50, p99, rate, stat_before, stat_after);

    free(latencies);
    if (mem) munmap(mem, bytes);
    return 0;
}
