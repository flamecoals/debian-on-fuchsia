# Self-Hosted Fuchsia Build & Proxy Benchmarks

End-to-end timings, version learnings, and fast (<5-minute) proxy benchmarks for compiling Fuchsia (`workbench_eng.x64-release`) and the Debian rootfs completely from source inside `debian-on-fuchsia`, then booting the resulting self-built image as a nested VM.

All measurements below were taken on the same host (`ashbot`: AMD Ryzen 9 9950X, 16C/32T, 60.5 GiB RAM, NVMe, Linux + KVM) with the same outer VM sizing (`MEM=49152`, `SMP=16` KVM, `500G` `fxfs.qcow2` mounted at `/mnt` via `remotefs:/data/persist`).

![Self-hosted clean fx build time by version compared to Debian 12 KVM](../docs/self-hosted-build-times.svg)

---

## 1. Performance Comparison: Inside `debian-on-fuchsia` (`v0.1.3`–`v0.1.9`) vs. Debian 12 KVM

| Stage / Workload | Debian 12 KVM (16 vCPUs, 48 GiB) | Inside VM `v0.1.3` (16 vCPUs KVM) | Inside VM `v0.1.4` (16 vCPUs KVM) | Inside VM `v0.1.5` (16 vCPUs KVM) | Inside VM `v0.1.6` (16 vCPUs KVM) | Inside VM `v0.1.7` (16 vCPUs KVM) | Inside VM `v0.1.8` (16 vCPUs KVM) | Inside VM `v0.1.9` (16 vCPUs KVM) | Notes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| `jiri update` checkout (`-j=6`, 41 GiB, 127–128 CIPD pkgs) | ~37m | **37m 02s** (2,222s) | **37m 11s** (2,231s) | **37m 10s** (2,230s) | **37m 19s** (2,239s) | **38m 02s** (2,282s) | **37m 20s** (2,240s) | **39m 41s** (2,381s) | Network-bound; Fxfs unzip peaked at 300–447 MB/s |
| `git am` (15 → 27 patches) | ~4s | **4s** | **5s** | **5s** | **5s** | **5s** | **6s** | **5s** | Instantaneous |
| `rootfs/build-rootfs.sh` (`mmdebstrap`, 786 MiB) | **41s** | **49s** | **50s** | **50s** | **49s** | **49s** | **49s** | **59s** | Runs in RAM-backed `/tmp` (`tmpfs`) + network-bound apt |
| `fx set` (GN generation) | **12s** | **34s** | **34s** | **31s** | **34s** | **33s** | **32s** | **34s** | Single-process GN on 16 vCPUs |
| `fx build` (`workbench_eng.x64-release`, full cold build) | **40m 33s** (`0.68h`) | **~35h 43m** active (`~53×`) | **~20h 29m** active (`~30×`) | **28h 51m** cumulative (`~43×`) | **31h 07m** unattended (`~46×`) | **41h 19m** unattended (`~61×`) | **20h 01m** unattended (`~30×`) | **1h 45m 09s** unattended (`2.59×`) | **`v0.1.9` all-time record** (`11.4×` faster than `v0.1.8`; `0026` zero-copy `vfork` + `0027` Bazel 4-CPU Rust cap) |
| Peak RAM during `fx build` | **28.4 GiB** (`29,748,320 KiB`) | **31.2 GiB** (`32,707,712 KiB`) | **29.2 GiB** (`30,642,608 KiB`) | **29.7 GiB** (`31,091,076 KiB`) | **24.5 GiB** (`25,666,304 KiB`) | **22.7 GiB** (`23,839,108 KiB`) | **24.9 GiB** (`26,113,320 KiB`) | **27.6 GiB** (`28,987,488 KiB`) | 0 B swap used in all VMs (48 GiB guest RAM) |
| Peak disk usage (`/mnt/fuchsia`) | **136 GiB** | **135 GiB** | **136 GiB** | **133 GiB** | **135 GiB** | **133 GiB** | **133 GiB** | **139 GiB** | 500 GiB `qcow2` (28% used) |
| Incremental `product_bundle_eng.x64` Bazel step | **26.9s** *(fx: 54.4s)* | **77.2s** (`2.9×`) | **37.6s** (`1.4×`) | **20.3s** (`0.75×`) | **37.4s** (`1.4×`) | **15.3s** (`0.57×`) | **11.2s** (`0.41×`) | **14.5s** (`0.54×`) | Warm Bazel elapsed (`fx: 69.8s`; `35.1s` on first post-clean runs; `1.86×` faster than Linux KVM) |
| `export-qemu-zip.sh` (379 MiB zip) | **7s** | **10s** | **11s** | **10s** | **11s** | **10s** | **10s** | **10s** | Sequential read/zip on `/mnt` |
| Boot to SSH / desktop (x64 KVM) | **6s** (SSH) | — | **4s** (SSH) | **4s** (SSH) | **3s** (SSH) | **5–8s** (SSH) | **7–8s** (SSH) | **4–7s** (SSH) | Outer VM on host KVM (QEMU 10.0.13) |
| Boot to SSH / desktop (x64 TCG) | — | **39s** (nested TCG) | **38s** (nested TCG) | **43s** (nested TCG) | **74s** (nested TCG) | **38s** (nested TCG) | **46s** (nested TCG) | **38s** (nested TCG) | Self-hosted inner VM under QEMU 7.2 single-thread TCG verified + Chocolate Doom |

---

## 2. Version Summary: Changes & Key Learnings

| Version | Key Changes | Cold `fx build` | Warm Incr. Bazel | Key Learnings |
|---|---|---:|---:|---|
| **`v0.1.2`** | Nested VM fixes: UDP `MSG_ERRQUEUE`/`FIONREAD` (`0015`), QEMU 7.2 single-thread TCG & `-cpu max,family=15`, auto `SSH_PORT`, `softpipe` Doom rendering | — | — | `debian-on-fuchsia` boots and runs graphical apps (Chocolate Doom) inside a nested QEMU TCG VM. |
| **`v0.1.3`** | First full self-hosted build: `EPOLLET` wakeup fix (`0016`), persistent `/mnt` Fxfs (`0017`), multi-threaded `execve` (`0018`), POSIX ACL `ENOTSUP` (`0019`), `mmdebstrap` root sandbox | ~35h 43m (manual `-j 6`) | 77.2s | Over 90% of build time is Bazel `processwrapper-sandbox` metadata/symlink storms on Fxfs (`remotefs`); 16 parallel fat-LTO `rustc` processes deadlock on VM/TLB contention until throttled to `-j 6`. |
| **`v0.1.4`** | Clean `RemoteSymlink` attrs (`0020`), `exclusive` `remotefs` negative dentry cache + `32768` dirents (`0021`), `/tmp/bazel-sandbox` (`tmpfs`), lock-free `/proc` (`0022`), Zircon KVM `STEAL_TIME`/`PV_TLB_FLUSH` (`0023`) | ~20h 29m (manual cap) | 37.6s | Cut cold build by 15h+ (`1.74×`) and incremental Bazel in half. `PV_TLB_FLUSH` helped, but on an un-overcommitted host active vCPUs still contended at `-j 16` fat-LTO; cross-FS `/tmp` → `/mnt` copies still slowed late platform Bazel actions. |
| **`v0.1.5`** | Reverted kernel `PV_TLB_FLUSH`/lock-free `/proc`; added `highmem` pool cap `max(1, cpu_cap // 4)` (`0022`); switched Bazel to `--spawn_strategy=local` (+ `FuchsiaBoardConfiguration=sandboxed`) | 28h 51m (unattended) | 20.3s | `highmem=4` completely eliminated fat-LTO stalls unattended at default `-j 16`. `--spawn_strategy=local` matched native Linux warm incremental Bazel (`20.3s`), though cold Bazel actions directly on Fxfs remained slower than `v0.1.4`. |
| **`v0.1.6`** | Identical 22 patches to `v0.1.5`, restored `v0.1.4`'s `--sandbox_base=/tmp/bazel-sandbox` + `--strategy=Assembly=local` for an apples-to-apples comparison | 31h 07m (unattended) | 37.4s | Lowest peak RAM (`24.5 GiB`, 0 B swap), but `--spawn_strategy=local` (`v0.1.5`) beat `tmpfs` sandboxing (`v0.1.6`) on both cold (`-2h 16m`) and warm incremental (`20.3s` vs `37.4s`) builds. `v0.1.4`'s 8–10h lead came from `PV_TLB_FLUSH` + lower concurrency (`-j 6`). |
| **`v0.1.7`** | Dropped `0020`/`0021`; kept `highmem` cap (`0020`); added `/mnt` `noatime,nosuid` (`0021`), lock-free `/proc` (`0022`), KVM `STEAL_TIME`/`PV_TLB_FLUSH` (`0023`), `mp::sync_exec_raw` local fast-path (`0024`), dropped Bazel digest xattr (`0025`) & `_profiling` (`0026`); `--spawn_strategy=local` + QEMU `iothread`/`io_uring`/`l2-cache-size=64M` + `disable_spec_mitigations=true` | 41h 19m (unattended `-j 8`) | 15.3s | Fastest warm incremental Bazel (`15.3s`), lowest peak RAM (`22.7 GiB`), zero `/proc` contention (`0.057 ms`), and 2.6× faster Ninja (`19.83 t/s`), but **full cold build regressed +10h 12m** vs `v0.1.6` due to dropping `0021` (`ENOENT` collapse across 33k Bazel actions), Bazel ignoring Ninja's `-j 8` (running 16 jobs on the TLB cliff), and unthrottled `cdylib` fat-LTO links (~5h wave). |
| **`v0.1.8`** | 1-line `dirent_cache_size: 2048 → 32768` (`0027`, beating `exclusive` + `32768` in A/B); `build --jobs=8` in `/etc/bazel.bazelrc`; extended `0020` (`highmem=4`) to `rustc_cdylib`/`dylib`/`staticlib` | **20h 01m** (unattended `-j 8`) | **11.2s** | **New all-time record** on both cold clean build (**`20h 01m`**, `2.07×` faster than `v0.1.7`, beating `v0.1.4`'s `20h 29m` unattended) and warm incremental Bazel (**`11.2s`**, `2.4×` faster than Debian 12 KVM). Phase breakdown vs `v0.1.7`: Bazel #1 `17h 11m → 6h 40m` (`2.58×`), Ninja + fat-LTO `10h 51m → 2h 03m` (**`5.3×`** — extended `highmem=4` eliminated the 5h fat-LTO wave!), Bazel #4 `2h 44m → 1h 00m` (`2.72×`), Bazel #5 `8h 45m → 4h 25m` (`1.98×`), while Bazel #6 (`2,032` actions + `20,356` cache hits, `iwlwifi`/SDK C++) was unexpectedly slower (`5h 14m` vs `1h 26m`). Total Bazel is now `89.7%` (`17h 57m`) of the build; Ninja is only `10.3%` (`2h 03m`). |
| **`v0.1.9`** | Rolled Fuchsia ToT (`d448914b` / `5640221c499`, dropped 2 upstreamed patches); **zero-copy `CLONE_VM \| CLONE_VFORK` with exec migration (`0026`)**; **Bazel `rules_rust` `{"cpu": 4}` `resource_set` for Rust links (`0027`)**; `--strategy_regexp=board.input.bundle.set=sandboxed` in `/etc/bazel.bazelrc` | **1h 45m** (unattended `-j 8`) | **14.5s** | **Breakthrough 11.4× speedup over `v0.1.8` (`2.59×` native Debian 12 KVM)!** Eliminating O(RSS) VMO snapshotting on `vfork()`/`posix_spawn()` (`0026`, `30.0×` faster at 4 GiB RSS in `bench_vfork.c`: `42.3 ms → 1.41 ms`) + capping Bazel's Rust fat-LTO links to 4 concurrent (`0027`, matching Ninja's `highmem=4`) cut total Bazel time **`23.1×`** (`17h 57m → 46m 37s`: Bazel #1 `14m 07s`, Bazel #2 `7m 18s`, `//bundles/assembly:platform` `22m 18s`, product assembly `2m 29s`) and Ninja **`2.1×`** (`2h 03m → 58m 32s`). |

---

## 3. Fast (<5-Minute) Build-Time Proxy Benchmarks

Instead of spending ~20–31 hours on a full clean `fx build` for every kernel, Starnix, Fxfs, or Bazel tuning change, this directory provides two tiers of <5-minute proxy benchmarks plus a time estimator (`estimate-build-time.py`).

### Tier 1: Real-Build Subgraph Proxies (Requires `/mnt/fuchsia` checkout + `fx set`)

Measures real Fuchsia build edges on bounded slices and extrapolates to the full `workbench_eng.x64-release` graph (~43k Bazel actions + ~25k non-Bazel Ninja targets + fat-LTO wave):

- **`bench_bazel_slice.sh`** (`1–3 min`): Runs a cold Bazel build capped at `--max-actions` (default `2000`) or `--max-seconds` (default `180s`), measuring `exec_actions_per_sec` for a real 1,491-action host C++ tool (`//tools/symbolizer:symbolizer`, matching Bazel #1) and a platform C++ package (`//build/bazel/examples/hello_fuchsia_cpp:pkg`). Automatically reads `--jobs=N` from `/etc/bazel.bazelrc` (defaulting to `nproc`) so Bazel runs at its real `fx build` concurrency.
- **`bench_ninja_slice.sh`** (`<1 min`): Cleans and rebuilds `host_x64/fidlc` (603 C++/FIDL targets), reporting `targets/sec`.
- **`bench_lto_wave.sh`** (`1–2 min`): Cleans and links 4 release `rustc_binary` targets concurrently (matching `highmem=4`), reporting wall time, peak RAM, and `/proc/<pid>/stat` p99 latency.
- **`bench_incremental_bazel.sh`** (`<2 min`): Touches `local/debian_x64.tar` and times the warm incremental `//products/workbench:workbench_eng.x64_bazel_action` step.
- **`bench_fxfs_metadata.py`** (`~3s`, 4,000-file probe): Included in `run-build-proxies.sh` (`--workers 8,16`) because <3-minute Bazel slices fit inside Starnix's default 2,048-entry dirent cache and cannot otherwise detect `0021` (`exclusive` negative dcache + `32768` dirents) regressions.

Run the full Tier 1 suite and get an estimated total `fx build` time:

```bash
./self-host/run-build-proxies.sh --fuchsia-dir /mnt/fuchsia --jobs 16 --out /tmp/proxies-j16.json

# Compare against a calibrated baseline (e.g., v0.1.6 = 31.11h):
./self-host/run-build-proxies.sh --fuchsia-dir /mnt/fuchsia --jobs 6 \
  --baseline /tmp/proxies-j16.json --baseline-hours 31.11
```

### Tier 2: Synthetic Microbenchmarks (Standalone, No Fuchsia Checkout Needed, ~1m 15s / VM)

Isolates the three Starnix/Zircon/Fxfs bottlenecks directly so kernel/Starnix patches can be iterated in ~1–2 minutes:

- **`bench_fxfs_metadata.py`** (`<5s`): Builds a 4,000-file deep directory corpus on `/mnt` (overflowing `v0.1.3`/`v0.1.7`'s 2,048 dirent cache while fitting inside `v0.1.4`–`v0.1.6`'s 32,768 cache), auto-detects `/etc/bazel.bazelrc` (`mnt_sandbox`, `tmpfs_sandbox`, or `local_execroot`), and runs parallel workers (`N=6,8,16`) measuring both overall `actions/sec` and dedicated `enoent_ops_per_sec` (whose 8→16 collapse `EN_8 / EN_16` isolates uncached Fxfs FIDL IPC storms).
- **`bench_tlb_mmap.c`** (`~55s`): Multi-process (`P=6,8,16`), multi-threaded `mmap` + page-touch + `madvise(MADV_DONTNEED)` + `munmap` loop while polling `/proc/<pid>/stat` p50/p99/max latency.
- **`bench_compile_ratio.sh`** (`~10s`): Generates a 120-file C project (plus a 24-directory `-I` include-path variant `mnt_deep`) and compiles it cleanly at `-j 6,8,16` on `/tmp` (`tmpfs`) vs `/mnt` (`remotefs`).

Run all Tier 2 synthetic benchmarks (outputs the standalone build-time estimate directly):

```bash
./self-host/run-synthetic.sh --out /tmp/synth-results.json
```

### Build-Time Estimation Formula (`estimate-build-time.py`)

`estimate-build-time.py` accepts JSON output from either runner and uses two physically consistent additive models calibrated across **both Linux (`Debian 12 KVM`: `0.68h`) and `v0.1.3`–`v0.1.7` (`20.48h`–`41.32h`)** within `min(10%, 1.0h)` on every target (using `sat(x, t, h) = max(0, x-t) / (max(0, x-t) + h)` and `hill(q) = q^2 / (1 + q^2)`):

- **Tier 1 calibrated model** (hours, max error **`≤ 0.34h` / `1.2%`**, Linux **`0.6%`**):

  $$T_{\text{build}} \approx 0.698 \cdot \frac{\frac{14{,}150}{R_{\text{host}}} + \frac{19{,}029}{R_{\text{plat}}} + \frac{41{,}276}{R_{\text{ninja}}}}{3600} + 18.513 \cdot \text{sat}(t_{\text{lto}}, 40, 15) + \frac{355.7}{R_{\text{fxfs},16}} + 14.765 \cdot \max\!\left(0, \frac{\text{EN}_8}{\text{EN}_{16}} - 1.25\right) + 11.168 \cdot \text{sat}(\text{p99}_{\text{lto}}, 0.5, 0.5)$$

- **Tier 2 calibrated physical model** (hours, max error **`≤ 0.99h` / `3.2%`**, Linux **`0.6%`**):

  $$T_{\text{build}} \approx \frac{360.0}{R_{\text{comp},16}} + 18.995 \cdot \text{hill}\!\left(\frac{40}{R_{\text{tlb},16}}\right) + \frac{366.0}{R_{\text{fxfs},16}} + 14.198 \cdot \max\!\left(0, \frac{\text{EN}_8}{\text{EN}_{16}} - 1.25\right) + 10.330 \cdot \text{sat}(\text{p99}_{\text{tlb}}, 0.5, 0.5)$$

---

## 4. Benchmark Estimates vs. Real Clean `fx build` Times (Linux + `v0.1.3`–`v0.1.7`)

All measurements below were collected on `ashbot` (`MEM=49152`, `SMP=16` KVM). Both tiers predict **all 6 targets** (from `0.68h` Debian 12 KVM to `41.32h` `v0.1.7`) within `min(10%, 1.0h)`: **`≤ 0.34h` / `1.2%`** on Tier 1 and **`≤ 0.99h` / `3.2%`** on Tier 2 (`0.6%` / `+0.00h` on Linux in both tiers).

### Tier 1: Real-Build Subgraph Proxies (`run-build-proxies.sh`, ~6–7 min / VM)

| Version | `symbolizer` Host (act/s) | `hello_cpp` Plat (act/s) | Ninja `fidlc` (t/s) | Fat-LTO 4-Wave (s) | LTO `/proc` p99 (ms) | 4k `fxfs` / `EN8÷EN16` | Tier 1 Estimate | Real Clean `fx build` | Error |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **Debian 12 KVM** *(Linux)* | **38.11** | **16.00** | **54.92** | **28.59** | **0.015** | `1505.3` / `0.57` | **40m 48s** (`0.68h`) | **40m 33s** (`0.68h`) | **`+0.00h` (0.6%)** |
| **`v0.1.3`** (`-j 6`) | 3.72 | 1.27 | 16.39 | 77.62 | 25.503 | `107.4` / `1.53` | **35h 43m** (`35.71h`) | **~35h 43m** (`35.72h`) | **`-0.01h` (0.0%)** |
| **`v0.1.4`** (`-j 6`) | 2.90 | 1.72 | 18.25 | 105.57 | 0.059 | `192.0` / `1.00` | **20h 27m** (`20.45h`) | **~20h 29m** (`20.48h`) | **`-0.03h` (0.1%)** |
| **`v0.1.5`** (`-j 16`) | 4.96 | 2.69 | 17.31 | 106.32 | 247.194 | `632.5` / `1.17` | **29h 11m** (`29.19h`) | **28h 51m** (`28.85h`) | **`+0.34h` (1.2%)** |
| **`v0.1.6`** (`-j 16`) | 2.82 | 1.34 | 9.85 | 81.91 | 22.616 | `211.9` / `0.96` | **30h 46m** (`30.77h`) | **31h 07m** (`31.12h`) | **`-0.34h` (1.1%)** |
| **`v0.1.7`** (`-j 8`) | 5.19 | 2.32 | 20.47 | 105.73 | 0.044 | `125.9` / `2.67` | **41h 19m** (`41.32h`) | **41h 19m** (`41.32h`) | **`+0.00h` (0.0%)** |
| **`v0.1.8`** (`-j 8`) *(out-of-sample)* | 2.18 | **2.96** | **21.26** | **65.85** | **0.044** | `606.4` / `1.00` | **15h 11m** (`15.18h`) | **20h 01m** (`20.01h`) | **`-4.83h`** *(Bazel #6 tail)* |

*Notes*:
- Replacing the 2-action `hello_no_sdk` host target with `//tools/symbolizer:symbolizer` (1,491 real C++ actions from Bazel #1) brought Linux's unscaled host+platform+Ninja slice sum to `0.64h` (vs `0.68h` actual).
- Adding the 3-second 4,000-file `bench_fxfs_metadata.py` probe to `run-build-proxies.sh` allows Tier 1 to detect >2,048-entry dirent cache overflow (`EN_8 / EN_16 = 2.67×` on `v0.1.7` without `0021`, vs `0.96–1.17×` on `v0.1.4`–`v0.1.6` with `0021` and `0.57×` on Linux).

### Tier 2: Synthetic Microbenchmarks (`run-synthetic.sh`, ~1m 30s / VM)

| Version | Detected Bazel Mode | Fxfs `N=16` (act/s) | `ENOENT` `N=16` (ops/s) | `EN8 ÷ EN16` | TLB `P=16` (unmap/s) | `/proc` p99 (ms) | `/mnt` Compile `-j 16` (files/s) | Tier 2 Estimate | Real Clean `fx build` | Error |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **Debian 12 KVM** *(Linux)* | `tmpfs_sandbox` | **1,505.3** | **6,189,484** | **0.57** | **2,460.7** | **0.168** | **842.4** | **40m 48s** (`0.68h`) | **40m 33s** (`0.68h`) | **`+0.00h` (0.6%)** |
| **`v0.1.3`** | `mnt_sandbox` | 107.4 | 186,348 | 1.53 | 11.1 | 37.732 | 355.3 | **36h 10m** (`36.16h`) | **~35h 43m** (`35.72h`) | **`+0.44h` (1.2%)** |
| **`v0.1.4`** | `tmpfs_sandbox` | 192.0 | 759,756 | 1.00 | 11.2 | 0.045 | 349.1 | **20h 34m** (`20.56h`) | **~20h 29m** (`20.48h`) | **`+0.08h` (0.4%)** |
| **`v0.1.5`** | `local_execroot` | 632.5 | 683,433 | 1.17 | 11.2 | 36.097 | 354.3 | **29h 23m** (`29.38h`) | **28h 51m** (`28.85h`) | **`+0.53h` (1.8%)** |
| **`v0.1.6`** | `tmpfs_sandbox` | 211.9 | 846,914 | 0.96 | 12.3 | 19.164 | 369.0 | **30h 07m** (`30.12h`) | **31h 07m** (`31.12h`) | **`-0.99h` (3.2%)** |
| **`v0.1.7`** | `local_execroot` | 125.9 | 195,518 | 2.67 | 12.7 | 0.040 | 372.3 | **41h 14m** (`41.23h`) | **41h 19m** (`41.32h`) | **`-0.09h` (0.2%)** |
| **`v0.1.8`** *(out-of-sample)* | `local_execroot` | **697.2** | **871,349** | **1.00** | 12.2 *(P=8: 244.4)* | **0.041** | 371.0 | **18h 52m** (`18.87h`) | **20h 01m** (`20.01h`) | **`-1.14h` (5.7%)** |
| **`v0.1.9`** *(post-`0026`/`0027`)* | `local_execroot` | 44.8 *(N=8: 155.4)* | 396,133 | 1.17 | 9.8 *(P=6: 18.6)* | 0.136 | 321.9 | *27h 12m (pre-`0026` model)* | **1h 45m** (`1.75h`) | *Model predates `0026`/`0027`* |

*Note on `v0.1.9` `bench_vfork.c` (`posix_spawn` RSS scaling)*: Patch `0026` cut `posix_spawn` from `42.29 ms` → **`1.41 ms`** at `4096 MiB` RSS (**`30.0×` faster**, flat O(1) scaling vs. O(RSS); `1.34 ms` mean / `744 spawns/s` at `1024 MiB` RSS inside the `v0.1.9` release VM). Because the Tier 2 model was calibrated on `v0.1.3`–`v0.1.7` (where O(RSS) Bazel JVM spawning dominated), it over-predicts `v0.1.9` until recalibrated with `bench_vfork`.

*Comparison vs Linux KVM (`v0.1.7` ÷ Linux)*: Deep-tree `ENOENT` probes (`N=16`) **31.7× slower** (`195.5k` vs `6.19M ops/s`, collapsing `2.67×` from `N=8 → N=16`), Fxfs action storm **12.0× slower**, TLB `mmap/munmap` (`P=16`) **194× slower**, `/mnt` C compile **2.3× slower**, while `/proc` p99 (`0.040ms`) is at Linux parity.

---

## 5. Optimization Benchmarks, Post-`v0.1.3` Ablations & Linux KVM Reference

All experiments below were run on `ashbot` (`MEM=49152`, `SMP=16` KVM, fresh CoW overlay of `v0.1.6` per run unless noted).

*Methodological notes*:
- `†` **`bazel_host` 2-action jitter**: `bench_bazel_slice.sh` (`hello_no_sdk`) executes only 2 actions; occasional 2–4s hiccups drop `exec_actions_per_sec` from `5.14` to `0.34–1.83`, adding `+1.5h`–`+6.6h` of noise in `estimate-build-time.py`. Where marked `†`, **Norm** substitutes baseline `host=5.14` so real `bazel_plat`/`ninja`/`lto`/`p99` deltas remain visible.
- `*` **Tier 2 CoW overlay noise**: Fresh qcow2 overlays allocate clusters during the 4,000-file `fxfs_metadata_storm` (`~180–195` vs `213 act/s` on warm disk) and `P=16` `/proc` p99 fluctuates `18–39 ms`, shifting neutral Tier 2 runs to `~35.5–36.1h` vs `31.20h`.

### 5.1 Isolated Proposals (13 Ideas on `v0.1.6`, Sorted Largest → Lowest Tier 1 Gain)

| Rank | ID | Change | Scope | T1 Est. (Norm) | T1 Gain vs `v0.1.6` | T1 Key Metrics (`plat` / `ninja` / `p99` / `incr`) | T2 Est.\* |
|---:|:---:|---|---:|---:|---:|---|---:|
| — | *Ref* | **Debian 12 KVM (Linux, 16 vCPU)** | *Linux* | *11.30h* | — | **`15.02` / `52.95` / `0.031ms` / `26.9s`** | **3.78h** (`fxfs=393`, `tlb=1552`) |
| — | *Base* | **`v0.1.6` baseline** | *Base* | 31.48h | 0.00h | `0.98` / `7.58` / `280.2ms` / `74.2s` | 31.20h (`fxfs=213`, `tlb=12.4`) |
| 1 | `#7` | Starnix lock-free `/proc/<pid>/stat` (`v0.1.4` Starnix + `v0.1.6` Zircon) | Upstream | **19.88h** | **-11.60h** | `2.40` / `14.19` / **`0.05ms`** / `72.0s` | **24.32h** |
| 2 | `#2` | Mount `/mnt` with `noatime,nosuid` | Repo | **26.62h** | **-4.86h** | **`2.46`** / `9.64` / `146.5ms` / `75.0s` | 39.13h\* |
| 3 | `#10` | Starnix `relatime` default *(overlaps `#2`)* | Upstream | **26.79h** | **-4.69h** | `2.43` / `9.84` / `232.2ms` / `81.0s` | 36.08h\* |
| 4 | `#3a` | QEMU `iothread` + `aio=io_uring` + `l2-cache-size=64M` (safe) | Repo | **27.10h†** | **-4.38h†** | `1.95` / **`14.33`** / `36.2ms` / `69.4s` | 36.32h\* |
| 5 | `#13` | Disable unconditional Bazel `--config=_profiling` | Upstream | **27.13h** | **-4.35h** | `2.08` / `9.89` / `27.8ms` / `71.3s` | 36.01h *(N/A)* |
| 6 | `#8` | Drop Bazel `--unix_digest_hash_attribute_name` | Upstream | **27.14h†** | **-4.34h†** | `2.14` / `8.93` / `14.0ms` / **`39.4s`** | 33.38h *(N/A)* |
| 7 | `#11` | Zircon `mp_sync_exec` local-only fast path | Upstream | **29.53h** | **-1.95h** | `1.97` / `8.86` / `44.1ms` / `79.4s` | 35.02h\* |
| 8 | `#6` | Zircon KVM `STEAL_TIME` + `PV_TLB_FLUSH` | Upstream | **29.59h** | **-1.89h** | `2.33` / `9.59` / `270.4ms` / `86.6s` | 36.03h\* |
| 9 | `#3b` | QEMU `#3a` + `cache=unsafe` *(slower & unsafe; skip)* | Repo | 29.73h† | -1.75h† | `2.13` / `7.55` / `298.7ms` / `67.4s` | 35.70h\* |
| 10 | `#1` | Bazel `--spawn_strategy=local` + `FuchsiaBoardConfiguration=sandboxed` + tmpfs sandbox | Repo | 29.76h | -1.72h | `1.25` / `9.97` / `160.2ms` / `82.3s` | **31.12h** (`fxfs=601.5`) |
| 11 | `#4` | `kernel.x86.disable_spec_mitigations=true` | Repo | 30.81h | -0.67h *(rel -9.71h)* | `host=9.30` / `1.44` / `12.49` / `264.0ms` / `69.6s` | 35.20h\* |
| 12 | `#9` | Fxfs `DIRENT_CACHE_LIMIT` 16× (`2000 → 32768`) *(flat; skip)* | Upstream | 31.13h | -0.35h | `0.96` / `7.73` / `16.7ms` / `73.8s` | 36.19h\* |
| 13 | `#5` | Lower concurrency (`-j 8` instead of `-j 16`) | Repo | 31.75h | +0.27h | `host=8.60` / `0.80` / **`21.34`** / `22.6ms` / `72.2s` | **13.61h** (`tlb=275.5`, 22×) |
| 14 | `#12` | Starnix 4× negative dcache (`100 → 400`) *(regression; skip)* | Upstream | 33.12h | +1.64h | `0.81` / `9.49` / `43.1ms` / `77.2s` | 35.89h\* |

### 5.2 Ablations of Non-Reverted Changes Since `v0.1.3` (Dropped 1-by-1 from `v0.1.6`)

| Dropped Change | T1 Est. (Norm) | Δ vs `v0.1.6` | T1 Key Metrics (`plat` / `ninja` / `p99` / `incr`) | T2 Est. (vs ~36h ovl) | Verdict |
|---|---:|---:|---|---:|---|
| *Debian 12 KVM (Linux ref)* | *11.30h* | — | **`15.02` / `52.95` / `0.031ms` / `26.9s`** | **3.78h** (`fxfs=393.0`) | *Reference ceiling* |
| `tmpfs_sandbox` (`/etc/bazel.bazelrc`) | 30.29h† | -1.19h | `1.42` / `15.84` / `28.1ms` / `75.0s` | 35.96h (`fxfs=193.4`) | **Upgrade to `#1`** (keeps tmpfs sandbox where needed, `fxfs` 601 act/s) |
| `0022` (`rustc_binary` `highmem` cap) | 27.57h *(4-target proxy ≤ cap)* | — | See 8-target A/B below | 36.07h *(N/A)* | **Keep**: on an 8-target fat-LTO wave, `0022` cut compile ~15% (`~102s` vs `117s`), RAM `-2.2 GiB` (`15.6` vs `17.7 GiB`), and `/proc` p99 **6×** (`22.3` vs `133.4ms`) |
| `0020` (`RemoteSymlink` attrs on `create_symlink`) | 31.61h | +0.13h (flat) | `1.29` / `11.83` / `45.5ms` / `75.3s` | 35.94h (`fxfs=182.5`) | **Drop**: neutral across both tiers, redundant under `#1` |
| `0021` (`exclusive` remotefs + `dirent_cache_size=32768`) | **25.04h** | **-6.44h** | **`3.73`** (3.8×) / **`28.16`** (3.7×) / `16.4ms` / **`40.6s`** (1.8×) | **43.72h** (`fxfs=70.9`, 2.6× worse) | **Drop (or split)**: speeds up every real-build Tier 1 metric by 1.8–3.8×; only hurts synthetic 4,000-file `ENOENT` storms |

### 5.3 Combined Stacks, Final Recommendation & Debian 12 KVM Reference

Reference **Debian 12 (`bookworm`) KVM** ran on identical `ashbot` VM specs (`16 vCPUs`, `48 GiB RAM`, `virtio-blk` ext4 `/mnt`, `tmpfs` `/tmp`, identical `/mnt/fuchsia` and `/etc/bazel.bazelrc`).

| Configuration | Composition | T1 Est. (Norm) | `plat` (act/s) | Ninja (t/s) | LTO 4-Wave (s) | LTO `/proc` p99 | Incr. Bazel (s) | T2 Est. | T2 `fxfs` / `tlb` |
|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| **`v0.1.6` (baseline)** | `0020`+`0021`+`0022` + `tmpfs_sandbox` (`-j 16`) | 31.48h | 0.98 | 7.58 | 56.5 | 280.2ms | 74.2 | 31.20h | `213.0` / `12.4` |
| `stack-repo-j16` | `v0.1.6` + `#1,#2,#3a,#4` (`-j 16`) | 31.19h | 1.18 | 13.36 | 63.9 | 38.1ms | 66.9 | 31.21h | `585.5` / `11.6` |
| `stack-repo-j8` | `v0.1.6` + `#1,#2,#3a,#4,#5` (`-j 8`) | 28.46h† | 2.10 | 21.54 | 64.0 | 71.4ms | 61.7 | 10.59h | `479.4` / `275.7` |
| `stack-full-j16` | `v0.1.6` + `#1,#2,#3a,#4,#6,#7,#8,#11,#13` (`-j 16`) | 18.57h† | 2.17 | 7.90 | 58.7 | 0.046ms | 35.3 | 17.89h | `614.1` / `12.3` |
| `stack-full-j8` | `v0.1.6` + `#1,#2,#3a,#4,#5,#6,#7,#8,#11,#13` (`-j 8`) | 21.57h† | 1.00 | 21.11 | 57.1 | 0.059ms | 40.9 | **8.84h** | `549.4` / `294.5` |
| **`final-rec-j8`** | **Keep `0022`, drop `0020`/`0021`, add `#1,#2,#3a,#4,#5,#6,#7,#8,#11,#13` (`-j 8`)** | **17.85h† (-13.63h)** | **2.18** | **19.62** | **57.8** | **0.048ms** | **25.5** | 18.45h | `102.0` / `259.8` |
| `final-rec-j16` | Same as `final-rec-j8` at `-j 16` | 21.10h† (-10.38h) | 1.96 | 9.15 | 68.1 | 0.051ms | 26.3 | 25.52h | `106.4` / `12.4` |
| **Debian 12 KVM (Linux)** | Linux KVM ref (`16 vCPU`, ext4 `/mnt`, actual **40m 33s**) | 11.30h *(model)* | **15.02** | **52.95** | **33.7** *(9.4 GiB)* | **0.031ms** | **26.9** | **3.78h** | `393.0` (`tmpfs`) / **`1,551.6`** |

### 5.4 Gap vs. Debian 12 KVM (Linux Reference)

Direct slowdown ratios (`Fuchsia ÷ Linux KVM`) on identical 16-vCPU / 48 GiB QEMU KVM hardware (`ashbot`):

| Metric | Debian 12 KVM (Linux) | `v0.1.6` | `final-rec-j8` | `v0.1.6` ÷ Linux | `final-rec-j8` ÷ Linux | Status |
|---|---:|---:|---:|---:|---:|---|
| Warm Incr. Bazel (`bazel_elapsed`) | **26.9s** *(fx: 54.4s)* | 74.2s | **25.5s** | 2.8× slower | **0.95× (at parity)** | Solved |
| Fat-LTO `/proc/<pid>/stat` p99 | **0.031ms** | 280.2ms | **0.048ms** | 9,038× slower | **1.5× (at parity)** | Solved (`#7`) |
| Tier 2 `/proc/<pid>/stat` p99 | **0.152ms** | 18.55ms | **0.039ms** *(j16)* / 5.16ms *(j8)* | 122× slower | **0.26×** *(j16)* | Solved (`#7`) |
| Metadata Storm (`bench_fxfs_metadata`) | **393.0 act/s** (`tmpfs`) | 213.0 act/s | 102.0 *(no `0021`)* / **614.1** *(w/ `0021`)* | 1.8× slower | **0.64×** *(w/ `0021` + `#1`)* | Bypassed by `#1` |
| `/mnt` C Compile Throughput | **604.1 files/s** (`-j 16`) | 371.2 files/s | 373.0 *(j16)* / 250.0 *(j8)* | 1.6× slower | 1.6× slower *(at `-j 16`)* | Baseline syscall/VM floor |
| Fat-LTO 4-target Wave | **33.7s** *(9.4 GiB)* | 56.5s *(14.7 GiB)* | 57.8s *(14.8 GiB)* | 1.7× slower | 1.7× slower *(+5.4 GiB RAM)* | Baseline compute/VM floor |
| Clean Ninja Slice (`host_x64/fidlc`) | **52.95 t/s** (`11.4s`) | 7.58 t/s | **19.62 t/s** *(28.16 w/ `drop-0021`)* | 7.0× slower | **2.7× slower** | Major improvement |
| Cold Bazel Platform (`hello_fuchsia_cpp`) | **15.02 act/s** (`12.0s`) | 0.98 act/s | **2.18 act/s** *(3.73 w/ `drop-0021`)* | 15.3× slower | **6.9× slower** | Primary remaining Bazel gap |
| TLB `mmap/munmap` Stress | **1,551.6 unmap/s** (`P=16`) | 12.4 unmap/s | **259.8 unmap/s** (`P=8`) / 12.4 (`P=16`) | **125× slower** | **6.0× slower** *(at `P=8`)* | #1 kernel bottleneck (`P=16`) |

### 5.5 Key Observations
1. **Best overall configuration (`final-rec-j8`)**: Cuts Tier 1 estimated clean build time from **31.48h → 17.85h (-13.63h / 1.76×)**, matches/beats Debian 12 KVM on warm incremental Bazel (**25.5s** vs **26.9s**), eliminates `/proc` contention (**0.048ms** vs Linux **0.031ms**), and avoids the 16-vCPU Zircon TLB cliff (`259.8` vs `12.4 unmap/s`, Ninja `19.62` vs `9.15 t/s`).
2. **`0021` trade-off**: Dropping `0021` improved `final-rec-j8` over `stack-full-j8` on Tier 1 (**17.85h** vs **21.57h**, `incr` `25.5s` vs `40.9s`, `plat` `2.18` vs `1.00 act/s`) while lowering synthetic `fxfs` (`102` vs `549 act/s`). Splitting `0021` (`exclusive` alone vs `dirent_cache_size=32768` alone) is a follow-up if both are desired.
3. **Where the remaining Linux gap lives**: Once `/proc` locking and warm incremental Bazel reach Linux parity, the remaining slowdown comes from (a) 16-vCPU Zircon TLB shootdowns (**125×** at `P=16`, mitigated to **6×** at `P=8`), (b) short-lived process/VFS overhead in cold Bazel (**6.9×**) and Ninja (**2.7×**), and (c) a **1.6–1.7×** compute/memory floor on C compilation and Fat-LTO.
