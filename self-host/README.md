# Self-Hosted Fuchsia Build & Proxy Benchmarks

End-to-end timings, version learnings, and fast (<5-minute) proxy benchmarks for compiling Fuchsia (`workbench_eng.x64-release`) and the Debian rootfs completely from source inside `debian-on-fuchsia`, then booting the resulting self-built image as a nested VM.

All measurements below were taken on the same host (`ashbot`: AMD Ryzen 9 9950X, 16C/32T, 60.5 GiB RAM, NVMe, Linux + KVM) with the same outer VM sizing (`MEM=49152`, `SMP=16` KVM, `500G` `fxfs.qcow2` mounted at `/mnt` via `remotefs:/data/persist`).

![Self-hosted clean fx build time by version compared to native Linux](../docs/self-hosted-build-times.svg)

---

## 1. Performance Comparison: Inside VM (`v0.1.3`–`v0.1.6`) vs Outside VM

| Stage / Workload | Outside VM (Native Linux, 32 threads) | Inside VM `v0.1.3` (16 vCPUs KVM) | Inside VM `v0.1.4` (16 vCPUs KVM) | Inside VM `v0.1.5` (16 vCPUs KVM) | Inside VM `v0.1.6` (16 vCPUs KVM) | Notes |
|---|---:|---:|---:|---:|---:|---|
| `jiri update` checkout (`-j=6`, 41 GiB, 127 CIPD pkgs) | 37m 18s | **37m 02s** (2,222s) | **37m 11s** (2,231s) | **37m 10s** (2,230s) | **37m 19s** (2,239s) | Network-bound; Fxfs unzip peaked at 300–447 MB/s |
| `git am` (15 → 23 → 22 patches) | ~4s | **4s** | **5s** | **5s** | **5s** | Instantaneous |
| `rootfs/build-rootfs.sh` (`mmdebstrap`, 786 MiB) | 1m 11s | **49s** | **50s** | **50s** | **49s** | Runs in RAM-backed `/tmp` (`tmpfs`) + network-bound apt |
| `fx set` (GN generation) | ~15–20s | **34s** | **34s** | **31s** | **34s** | Single-process GN on 16 vCPUs |
| `fx build` (`workbench_eng.x64-release`, full cold build) | **32m 54s** | **~35h 43m** active (`~65×`) | **~20h 29m** active (`~37×`) | **28h 51m** cumulative (`~53×`) | **31h 07m** unattended (`~57×`) | `v0.1.5`/`v0.1.6`: zero manual `-j` throttling |
| Peak RAM during `fx build` | 37.0 GiB | **31.2 GiB** (`32,707,712 KiB`) | **29.2 GiB** (`30,642,608 KiB`) | **29.7 GiB** (`31,091,076 KiB`) | **24.5 GiB** (`25,666,304 KiB`) | 0 B swap used in VM (47 GiB guest RAM) |
| Peak disk usage (`/mnt/fuchsia`) | ~130 GiB | **135 GiB** | **136 GiB** | **133 GiB** | **135 GiB** | 500 GiB `fxfs.qcow2` (27% used) |
| Incremental `product_bundle_eng.x64` Bazel step | 21.3s | **77.2s** (`3.6×`) | **37.6s** (`1.8×`) | **20.3s** (`0.95×`) | **37.4s** (`1.8×`) | Bazel elapsed time (`v0.1.6` first run `37.4s`, `97.2s` total `fx build`) |
| `export-qemu-zip.sh` (378 MiB zip) | 7s | **10s** | **11s** | **10s** | **11s** | Sequential read/zip on Fxfs |
| Boot to SSH / desktop (x64 KVM) | 7s | — | **4s** (SSH) | **4s** (SSH) | **3s** (SSH) | Outer VM on host KVM (QEMU 10.0.13) |
| Boot to SSH / desktop (x64 TCG) | 15s | **39s** (nested TCG) | **38s** (nested TCG) | **43s** (nested TCG) | **74s** (nested TCG) | Self-hosted inner VM under QEMU 7.2 single-thread TCG + Chocolate Doom verified |

---

## 2. Version Summary: Changes & Key Learnings

| Version | Key Changes | Cold `fx build` | Warm Incr. Bazel | Key Learnings |
|---|---|---:|---:|---|
| **`v0.1.2`** | Nested VM fixes: UDP `MSG_ERRQUEUE`/`FIONREAD` (`0015`), QEMU 7.2 single-thread TCG & `-cpu max,family=15`, auto `SSH_PORT`, `softpipe` Doom rendering | — | — | `debian-on-fuchsia` boots and runs graphical apps (Chocolate Doom) inside a nested QEMU TCG VM. |
| **`v0.1.3`** | First full self-hosted build: `EPOLLET` wakeup fix (`0016`), persistent `/mnt` Fxfs (`0017`), multi-threaded `execve` (`0018`), POSIX ACL `ENOTSUP` (`0019`), `mmdebstrap` root sandbox | ~35h 43m (manual `-j 6`) | 77.2s | Over 90% of build time is Bazel `processwrapper-sandbox` metadata/symlink storms on Fxfs (`remotefs`); 16 parallel fat-LTO `rustc` processes deadlock on VM/TLB contention until throttled to `-j 6`. |
| **`v0.1.4`** | Clean `RemoteSymlink` attrs (`0020`), `exclusive` `remotefs` negative dentry cache + `32768` dirents (`0021`), `/tmp/bazel-sandbox` (`tmpfs`), lock-free `/proc` (`0022`), Zircon KVM `STEAL_TIME`/`PV_TLB_FLUSH` (`0023`) | ~20h 29m (manual cap) | 37.6s | Cut cold build by 15h+ (`1.74×`) and incremental Bazel in half. `PV_TLB_FLUSH` helped, but on an un-overcommitted host active vCPUs still contended at `-j 16` fat-LTO; cross-FS `/tmp` → `/mnt` copies still slowed late platform Bazel actions. |
| **`v0.1.5`** | Reverted kernel `PV_TLB_FLUSH`/lock-free `/proc`; added `highmem` pool cap `max(1, cpu_cap // 4)` (`0022`); switched Bazel to `--spawn_strategy=local` (+ `FuchsiaBoardConfiguration=sandboxed`) | 28h 51m (unattended) | 20.3s | `highmem=4` completely eliminated fat-LTO stalls unattended at default `-j 16`. `--spawn_strategy=local` matched native Linux warm incremental Bazel (`20.3s`), though cold Bazel actions directly on Fxfs remained slower than `v0.1.4`. |
| **`v0.1.6`** | Identical 22 patches to `v0.1.5`, restored `v0.1.4`'s `--sandbox_base=/tmp/bazel-sandbox` + `--strategy=Assembly=local` for an apples-to-apples comparison | 31h 07m (unattended) | 37.4s | Lowest peak RAM (`24.5 GiB`, 0 B swap), but `--spawn_strategy=local` (`v0.1.5`) beat `tmpfs` sandboxing (`v0.1.6`) on both cold (`-2h 16m`) and warm incremental (`20.3s` vs `37.4s`) builds. `v0.1.4`'s 8–10h lead came from `PV_TLB_FLUSH` + lower concurrency (`-j 6`). |

---

## 3. Fast (<5-Minute) Build-Time Proxy Benchmarks

Instead of spending ~20–31 hours on a full clean `fx build` for every kernel, Starnix, Fxfs, or Bazel tuning change, this directory provides two tiers of <5-minute proxy benchmarks plus a time estimator (`estimate-build-time.py`).

### Tier 1: Real-Build Subgraph Proxies (Requires `/mnt/fuchsia` checkout + `fx set`)

Measures real Fuchsia build edges on bounded slices and extrapolates to the full `workbench_eng.x64-release` graph (~43k Bazel actions + ~25k non-Bazel Ninja targets + fat-LTO wave):

- **`bench_bazel_slice.sh`** (`3–5 min`): Runs a cold Bazel build in an isolated `--output_base` capped at `--max-actions` (default `150`) or `--max-seconds` (default `240s`), reporting cold `actions/sec` for host and platform slices.
- **`bench_ninja_slice.sh`** (`2–4 min`): Cleans and rebuilds a bounded C++/FIDL Ninja subgraph (default `host_x64/fidlc`), reporting `targets/sec`.
- **`bench_lto_wave.sh`** (`2–4 min`): Cleans and links 4 release `rustc_binary` targets concurrently (matching `highmem=4`), reporting wall time, peak RAM, and `/proc/<pid>/stat` p99/max latency.
- **`bench_incremental_bazel.sh`** (`<2 min`): Touches `local/debian_x64.tar` and times the warm incremental `//products/workbench:workbench_eng.x64_bazel_action` step.

Run the full Tier 1 suite and get an estimated total `fx build` time:

```bash
./self-host/run-build-proxies.sh --fuchsia-dir /mnt/fuchsia --jobs 16 --out /tmp/proxies-j16.json

# Compare against a calibrated baseline (e.g., v0.1.6 = 31.11h):
./self-host/run-build-proxies.sh --fuchsia-dir /mnt/fuchsia --jobs 6 \
  --baseline /tmp/proxies-j16.json --baseline-hours 31.11
```

### Tier 2: Synthetic Microbenchmarks (Standalone, No Fuchsia Checkout Needed, ~1m 15s / VM)

Isolates the three Starnix/Zircon/Fxfs bottlenecks directly so kernel/Starnix patches can be iterated in ~1–2 minutes:

- **`bench_fxfs_metadata.py`** (`<5s`): Builds a 4,000-file deep directory corpus on `/mnt` (overflowing `v0.1.3`'s 2,048 dirent cache while fitting inside `v0.1.4+`'s 32,768 cache), auto-detects `/etc/bazel.bazelrc` (`mnt_sandbox`, `tmpfs_sandbox`, or `local_execroot`), and runs parallel workers (`N=6,16`) performing sandbox symlinks, 250 input reads, 250 `ENOENT` probes, 4 × 1 MiB output writes (with `/tmp` → `/mnt` cross-FS copies in `tmpfs_sandbox`), and teardown.
- **`bench_tlb_mmap.c`** (`~55s`): Multi-process (`P=6,16`), multi-threaded `mmap` + page-touch + `madvise(MADV_DONTNEED)` + `munmap` loop while polling `/proc/<pid>/stat` p50/p99/max latency.
- **`bench_compile_ratio.sh`** (`~10s`): Generates a 120-file C project and compiles it cleanly at `-j 6,16` on `/tmp` (`tmpfs`) vs `/mnt` (`remotefs`), isolating Fxfs overhead (`/mnt` ÷ `/tmp` ratio).

Run all Tier 2 synthetic benchmarks (outputs the standalone build-time estimate directly):

```bash
./self-host/run-synthetic.sh --out /tmp/synth-results.json
```

### Build-Time Estimation Formula (`estimate-build-time.py`)

`estimate-build-time.py` accepts JSON output from either runner:

- **Tier 1 absolute model** (calibrated to `workbench_eng.x64-release` action counts):

  $$T_{\text{build}} \approx \frac{12{,}000}{R_{\text{bazel\_host}}} + \frac{31{,}000}{R_{\text{bazel\_plat}}} + \frac{25{,}000}{R_{\text{ninja}}} + 4 \cdot t_{\text{lto\_4}} + 15\text{ min}$$

- **Tier 2 calibrated physical additive model** (hours, validated across `v0.1.3`–`v0.1.6`):

  $$T_{\text{build}} \approx \frac{1000}{R_{\text{fxfs},16}} + \frac{186}{R_{\text{tlb},16}} + 3.55 \cdot \ln(1 + \text{p99}_{\text{proc,ms}}) + \frac{370}{R_{\text{comp},16}}$$

---

## 4. Benchmark Estimates vs. Real Clean `fx build` Times (`v0.1.3`–`v0.1.6`)

Measured on `ashbot` (`MEM=49152`, `SMP=16` KVM, `50G` `fxfs.qcow2` at `/mnt`) using `./self-host/run-synthetic.sh` (~1m 15s per VM; 4m 58s total for all four versions):

| Version | Detected Bazel Mode | Fxfs `N=16` (act/s) | TLB `P=16` (unmap/s) | `/proc` p99 (ms) | `/mnt` Compile `-j 16` (files/s) | Estimated `fx build` | Real Clean `fx build` | Error |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| **`v0.1.3`** | `mnt_sandbox` | 120.64 | 11.9 | 17.614 | 363.17 | **35h 21m** (`35.36h`) | **~35h 43m** (`35.72h`) | **`-0.36h`** |
| **`v0.1.4`** | `tmpfs_sandbox` | 213.47 | 12.9 | 0.038 | 373.56 | **20h 16m** (`20.26h`) | **~20h 29m** (`20.48h`) | **`-0.22h`** |
| **`v0.1.5`** | `local_execroot` | 616.49 | 12.1 | 17.993 | 368.99 | **28h 30m** (`28.50h`) | **28h 51m** (`28.85h`) | **`-0.35h`** |
| **`v0.1.6`** | `tmpfs_sandbox` | 213.01 | 12.4 | 18.546 | 371.17 | **31h 12m** (`31.20h`) | **31h 07m** (`31.11h`) | **`+0.09h`** |

All four versions estimate within **`±0.36h`** (max 22 minutes) of the real 20–36h clean `fx build`. Iteration 1 had up to `+11.3h` error because a 100-file corpus fit inside `v0.1.3`'s 2,048 dirent cache and ignored `/etc/bazel.bazelrc` spawn strategies and `mm.state` `/proc` lock contention; moving to a 4,000-file corpus, auto-detecting `/etc/bazel.bazelrc`, and including the `/proc` p99 contention term brought every version well within the 1-hour target.
