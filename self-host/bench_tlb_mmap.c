/*
 * Tier 2.2: Multi-Process Multi-Thread mmap/munmap + TLB Shootdown Stress.
 *
 * Simulates the VM / TLB shootdown contention observed during parallel fat-LTO
 * rustc/lld builds while polling /proc/<pid>/stat from the parent process to
 * detect mm.state.read() stalls.
 *
 * Build: cc -O2 -pthread -o bench_tlb_mmap bench_tlb_mmap.c
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

typedef struct {
    int iters;
    size_t map_bytes;
} thread_cfg_t;

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a;
    double db = *(const double *)b;
    return (da > db) - (da < db);
}

static void *worker_thread(void *arg) {
    const thread_cfg_t *cfg = (const thread_cfg_t *)arg;
    long page_size = sysconf(_SC_PAGESIZE);
    if (page_size <= 0) page_size = 4096;

    for (int i = 0; i < cfg->iters; i++) {
        void *p = mmap(NULL, cfg->map_bytes, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p == MAP_FAILED) {
            perror("mmap");
            return (void *)1;
        }
        volatile unsigned char *bytes = (volatile unsigned char *)p;
        for (size_t off = 0; off < cfg->map_bytes; off += (size_t)page_size) {
            bytes[off] = (unsigned char)(i & 0xff);
        }
        (void)madvise(p, cfg->map_bytes, MADV_DONTNEED);
        for (size_t off = 0; off < cfg->map_bytes; off += (size_t)page_size * 4) {
            bytes[off] = (unsigned char)((i + 1) & 0xff);
        }
        if (munmap(p, cfg->map_bytes) != 0) {
            perror("munmap");
            return (void *)1;
        }
    }
    return NULL;
}

static int run_child(int threads, int iters, size_t map_bytes) {
    pthread_t *tids = calloc((size_t)threads, sizeof(pthread_t));
    if (!tids) return 1;
    thread_cfg_t cfg = {.iters = iters, .map_bytes = map_bytes};
    for (int t = 0; t < threads; t++) {
        if (pthread_create(&tids[t], NULL, worker_thread, &cfg) != 0) {
            perror("pthread_create");
            free(tids);
            return 1;
        }
    }
    int rc = 0;
    for (int t = 0; t < threads; t++) {
        void *ret = NULL;
        pthread_join(tids[t], &ret);
        if (ret != NULL) rc = 1;
    }
    free(tids);
    return rc;
}

typedef struct {
    int procs;
    int threads;
    int iters;
    int map_mb;
    double elapsed_s;
    double unmaps_per_sec;
    int proc_samples;
    double proc_p50_ms;
    double proc_p99_ms;
    double proc_max_ms;
} case_result_t;

static int run_case(int procs, int threads, int iters, int map_mb, case_result_t *out) {
    pid_t *pids = calloc((size_t)procs, sizeof(pid_t));
    if (!pids) return 1;

    size_t map_bytes = (size_t)map_mb * 1024ULL * 1024ULL;
    double t0 = now_sec();

    for (int i = 0; i < procs; i++) {
        pid_t pid = fork();
        if (pid < 0) {
            perror("fork");
            free(pids);
            return 1;
        }
        if (pid == 0) {
            _exit(run_child(threads, iters, map_bytes));
        }
        pids[i] = pid;
    }

    size_t cap = 4096;
    size_t nsamples = 0;
    double *samples = malloc(cap * sizeof(double));
    char path[64];
    char buf[512];
    int alive = procs;
    int poll_idx = 0;

    while (alive > 0) {
        /* Poll /proc/<pid>/stat on a live child */
        for (int attempt = 0; attempt < procs; attempt++) {
            int idx = (poll_idx + attempt) % procs;
            if (pids[idx] > 0) {
                snprintf(path, sizeof(path), "/proc/%d/stat", pids[idx]);
                double s0 = now_sec();
                int fd = open(path, O_RDONLY);
                if (fd >= 0) {
                    ssize_t n = read(fd, buf, sizeof(buf));
                    close(fd);
                    if (n > 0 && samples) {
                        double ms = (now_sec() - s0) * 1000.0;
                        if (nsamples == cap) {
                            cap *= 2;
                            double *tmp = realloc(samples, cap * sizeof(double));
                            if (tmp) samples = tmp;
                        }
                        if (nsamples < cap) samples[nsamples++] = ms;
                    }
                }
                poll_idx = (idx + 1) % procs;
                break;
            }
        }

        /* Reap any finished children */
        int status = 0;
        pid_t done;
        while ((done = waitpid(-1, &status, WNOHANG)) > 0) {
            for (int i = 0; i < procs; i++) {
                if (pids[i] == done) {
                    pids[i] = 0;
                    alive--;
                    break;
                }
            }
        }
        if (alive > 0) {
            struct timespec req = {.tv_sec = 0, .tv_nsec = 5000000L}; /* 5 ms */
            nanosleep(&req, NULL);
        }
    }

    double elapsed = now_sec() - t0;
    long total_unmaps = (long)procs * threads * iters;

    double p50 = 0.0, p99 = 0.0, pmax = 0.0;
    if (samples && nsamples > 0) {
        qsort(samples, nsamples, sizeof(double), cmp_double);
        p50 = samples[(nsamples - 1) * 50 / 100];
        p99 = samples[(nsamples - 1) * 99 / 100];
        pmax = samples[nsamples - 1];
    }

    out->procs = procs;
    out->threads = threads;
    out->iters = iters;
    out->map_mb = map_mb;
    out->elapsed_s = elapsed;
    out->unmaps_per_sec = elapsed > 0 ? (double)total_unmaps / elapsed : 0.0;
    out->proc_samples = (int)nsamples;
    out->proc_p50_ms = p50;
    out->proc_p99_ms = p99;
    out->proc_max_ms = pmax;

    free(samples);
    free(pids);
    return 0;
}

static void usage(const char *prog) {
    fprintf(stderr,
            "Usage: %s [--procs 4,16] [--threads 4] [--iters 30] [--mb 8] [--json PATH]\n",
            prog);
}

int main(int argc, char **argv) {
    const char *procs_str = "4,16";
    int threads = 4;
    int iters = 30;
    int map_mb = 8;
    const char *json_path = NULL;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--procs") == 0 && i + 1 < argc) {
            procs_str = argv[++i];
        } else if (strcmp(argv[i], "--threads") == 0 && i + 1 < argc) {
            threads = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--iters") == 0 && i + 1 < argc) {
            iters = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--mb") == 0 && i + 1 < argc) {
            map_mb = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--json") == 0 && i + 1 < argc) {
            json_path = argv[++i];
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            usage(argv[0]);
            return 0;
        } else {
            usage(argv[0]);
            return 1;
        }
    }

    int proc_list[16];
    int nprocs = 0;
    char *copy = strdup(procs_str);
    char *tok = strtok(copy, ",");
    while (tok && nprocs < 16) {
        int v = atoi(tok);
        if (v > 0) proc_list[nprocs++] = v;
        tok = strtok(NULL, ",");
    }
    free(copy);

    case_result_t results[16];
    printf("=== Multi-Process mmap/munmap TLB Shootdown Stress (threads=%d, iters=%d, mb=%d) ===\n",
           threads, iters, map_mb);
    printf("%-7s %10s %12s %11s %11s %11s\n",
           "Procs", "Elapsed(s)", "Unmap/s", "/proc p50ms", "/proc p99ms", "/proc maxms");

    for (int i = 0; i < nprocs; i++) {
        if (run_case(proc_list[i], threads, iters, map_mb, &results[i]) != 0) {
            return 1;
        }
        printf("%-7d %10.3f %12.1f %11.3f %11.3f %11.3f\n",
               results[i].procs, results[i].elapsed_s, results[i].unmaps_per_sec,
               results[i].proc_p50_ms, results[i].proc_p99_ms, results[i].proc_max_ms);
    }

    if (json_path && json_path[0] != '\0') {
        FILE *fp = fopen(json_path, "w");
        if (!fp) {
            perror("fopen json");
            return 1;
        }
        fprintf(fp, "{\n  \"benchmark\": \"tlb_mmap_stress\",\n  \"threads\": %d,\n  \"iters\": %d,\n  \"map_mb\": %d,\n  \"results\": [\n",
                threads, iters, map_mb);
        for (int i = 0; i < nprocs; i++) {
            fprintf(fp,
                    "    {\"procs\": %d, \"elapsed_s\": %.3f, \"unmaps_per_sec\": %.2f, "
                    "\"proc_samples\": %d, \"proc_p50_ms\": %.3f, \"proc_p99_ms\": %.3f, \"proc_max_ms\": %.3f}%s\n",
                    results[i].procs, results[i].elapsed_s, results[i].unmaps_per_sec,
                    results[i].proc_samples, results[i].proc_p50_ms, results[i].proc_p99_ms,
                    results[i].proc_max_ms, (i + 1 < nprocs) ? "," : "");
        }
        fprintf(fp, "  ]\n}\n");
        fclose(fp);
    }

    return 0;
}
