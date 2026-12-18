# Nested Virtualization & Self-Hosted Fuchsia Build Report

This report documents two milestones for `debian-on-fuchsia`:

1. **Nested `debian-on-fuchsia` + Doom demo (`v0.1.2`)**: running `debian-on-fuchsia` inside `debian-on-fuchsia` and playing Chocolate Doom inside the inner VM.
2. **Self-hosted in-VM Fuchsia build (`v0.1.3`)**: checking out and compiling Fuchsia (`workbench_eng.x64-release`) and the Debian rootfs from scratch *inside* `debian-on-fuchsia`, then booting the resulting self-built binaries as a nested VM.

It also compares end-to-end build, packaging, and boot performance **inside** the VM versus **outside** the VM on the same host hardware.

---

## 1. Nested `debian-on-fuchsia` + Doom Demo (`v0.1.2`)

![Chocolate Doom running inside a nested debian-on-fuchsia VM](../demo/v0.1.2-nested-doom.png)

- **Video**: [`demo/v0.1.2-nested-doom.mp4`](../demo/v0.1.2-nested-doom.mp4) (`1280x720`, 35s)
- **Screenshot**: [`demo/v0.1.2-nested-doom.png`](../demo/v0.1.2-nested-doom.png)

### Stack

```
Linux host (KVM)
 └─ Outer VM: debian-on-fuchsia (Zircon + Starnix + Debian Bookworm + Xorg/Fluxbox)
     └─ Inner VM: QEMU 7.2 (TCG) running debian-on-fuchsia (Zircon + Starnix + Debian)
         └─ Chocolate Doom + Freedoom (GALLIUM_DRIVER=softpipe)
```

### Issues Fixed for Nested Execution (`v0.1.2`)

| Component | Symptom | Root Cause & Fix |
|---|---|---|
| Starnix sockets (`0015`) | All UDP/DNS failed inside the inner VM | QEMU's `libslirp` (`-netdev user`) calls `recvmsg(..., MSG_ERRQUEUE)` and `ioctl(fd, FIONREAD)` on UDP sockets before `recvfrom()`. Starnix only handled both on `SocketType::Stream`, causing `zxio` to ignore `MSG_ERRQUEUE` (consuming real UDP replies) and `FIONREAD` to return `ENOTTY`. Patch `0015` handles both on datagram sockets. |
| `emulator/run-qemu.sh` | QEMU 7.2 segfaulted (`EXIT=139`) during Zircon `bus-pci` init | QEMU 7.2 MTTCG crashes in `memory_region_dispatch_read` (reproduced on native Linux `debian:bookworm`). `run-qemu.sh` now passes `-accel tcg,thread=single` on QEMU `< 8`. |
| `emulator/run-qemu.sh` | Mesa `llvmpipe` aborted with `LLVM ERROR: 64-bit code requested on a subtarget that doesn't support it!` | QEMU x64 TCG `-cpu max` reports `AuthenticAMD` Family 6 Model 6 (`athlon`, 32-bit in LLVM 15). `run-qemu.sh` now uses `-cpu max,family=15` under x64 TCG. |
| `emulator/run-qemu.sh` | Inner VM failed to bind host port `2222` | Outer VM already runs `sshd` on `2222`. `run-qemu.sh` now auto-selects the next free `SSH_PORT` (`2223`+) if `2222` is in use. |
| Inner Doom rendering | `llvmpipe` JIT segfaulted under nested TCG | Running Chocolate Doom with `GALLIUM_DRIVER=softpipe` renders cleanly with accurate colors. |

---

## 2. Self-Hosted In-VM Fuchsia Build (`v0.1.3`)

The goal was to compile Fuchsia (`workbench_eng.x64-release`) and the Debian rootfs completely from source *inside* `debian-on-fuchsia`, export `fuchsia-qemu-x64.zip` inside the VM, and boot those self-hosted binaries inside the VM without using prebuilt release blobs.

### Test Environment

- **Host (`ashbot`)**: AMD Ryzen 9 9950X (16 cores / 32 threads), 60.5 GiB RAM, 3.6 TB NVMe, Linux + KVM.
- **Outer VM**: `MEM=49152` (48 GiB RAM, 47 GiB visible), `SMP=16` vCPUs (KVM), `fxfs.qcow2` resized to `500G` via `qemu-img resize`, auto-mounted at `/mnt` (`remotefs:/data/persist`).
- **Pinned source**: `integration` `77fd94b6ef4aaa63ee9a8a8c0b93a0faa0d85ec2`, `fuchsia.git` `2c695788c226433359a76b0ee88413d41442f289`.

### Issues Discovered & Fixed During Self-Hosted Compilation (`v0.1.3`)

Four Fuchsia/Starnix bugs and one rootfs build-script quirk were uncovered and fixed to make self-hosted compilation work end-to-end:

1. **Patch `0016` — `EPOLLET` missed-wakeup race (`src/starnix/kernel/core/vfs/epoll.rs`)**
   - **Symptom**: `cipd` (Go) stalled permanently at `0.00 MB/s` during `jiri update` with 362 KB unread in the host TCP `Recv-Q`.
   - **Root cause**: `EpollFileObject::wait_with_lazy_deadline()` queried `target.query_events()` *before* re-arming `wait_on_file_edge_triggered()` (`ZX_WAIT_ASYNC_EDGE`). Data arriving between the query and re-arm was lost forever.
   - **Fix**: Re-arm `wait_on_file_edge_triggered()` first, then re-query `target.query_events()` and OR the result into `reported_events`. All 127 CIPD packages then downloaded cleanly at ~11.3 MB/s with zero stalls.

2. **Patch `0017` — Persistent `/mnt` Fxfs storage (`src/starnix/tools/gen_docker_container/src/main.rs`)**
   - **Symptom**: `/` is RAM-backed `overlayfs(tmpfs, remote_bundle)` and cannot hold a ~135 GiB Fuchsia checkout + build tree; `sshfs` over Starnix FUSE aborted under load.
   - **Fix**: Request optional `data` storage at `/data` and mount `/mnt:remotefs:/data/persist:nodev,relatime,nofail`. Resizing `fxfs.qcow2` to `500G` gives 500 GiB of persistent, executable Fxfs storage transparently.

3. **Patch `0018` — Multi-threaded `execve(2)` (`src/starnix/kernel/core/task/{thread_group,current_task}.rs`)**
   - **Symptom**: `fx build` failed at `[20,120 / 41,276]` on Bazel `@@rules_go+//:stdlib` (`filterbuildid: invalid argument`). Go binaries are always multi-threaded (GC/sysmon threads) and `CurrentTask::exec()` returned `EINVAL` whenever `tasks_count() > 1` (`TODO(fxbug.dev/297434895)`).
   - **Fix**: Implemented `ThreadGroup::dethread_for_exec()`: marks sibling tasks exiting, wakes and interrupts them, rejects concurrent `add_task()`, and waits killably on `lifecycle_waiters` (`TaskRemoved`) until all siblings detach before `finish_exec()`. Verified with both main-thread and non-leader worker-thread `execve`.

4. **Patch `0019` — POSIX ACL xattrs returning `EPERM` / corrupting modes (`src/starnix/kernel/core/vfs/fs_node.rs`)**
   - **Symptom**:
     - Non-root `cp -p` on `/mnt` (`fxfs`) failed at `[15,159 / 15,163]` (`copy_ota_manifest`) with `cp: preserving permissions ... Operation not permitted`.
     - Root `cp -p` on `/tmp` (`tmpfs`, used by `mmdebstrap` `usrmerge` and `base-files`) turned `0755`/`0644` files into `0700+`/`0600+`, leaving 150 binaries including `/usr/bin/bash` unreadable by `debian` (`/bin/bash: Permission denied` on SSH into the self-hosted VM).
   - **Root cause**: `FsNode::check_xattr_access()` required `CAP_SYS_ADMIN` for all `system.*` xattrs (converting `EPERM` to `ENODATA` on read, causing GNU `cp -p` to attempt `removexattr` -> `EPERM`) and allowed root writes to `system.posix_acl_access` to fall through to raw xattr storage without updating `inode.mode`.
   - **Fix**: Return `ENOTSUP` for `system.posix_acl_{access,default}` in `check_xattr_access()` so `cp -p` cleanly falls back to `fchmod(2)`.

5. **`rootfs/build-rootfs.sh` — `mmdebstrap` GPG sandbox under Starnix**
   - **Symptom**: `mmdebstrap` failed with `At least one invalid signature was encountered` under `_apt` sandboxing.
   - **Fix**: Automatically pass `--aptopt='APT::Sandbox::User "root"'` to `mmdebstrap` when `uname -r` contains `starnix`.

### Self-Hosted Boot Verification

After building `workbench_eng.x64` from scratch inside the VM and exporting `/mnt/selfhost-built-x64.zip` (378 MiB), we unzipped and booted it *inside* the outer VM (`MEM=4096 SMP=4 SSH_PORT=2223`):

- Booted to SSH (`debian@127.0.0.1:2223`) in **39 seconds** under nested QEMU TCG.
- Verified `uname -a` (`6.6.30-starnix`), persistent `/mnt` auto-mount, nested DNS (`getent hosts example.com`), and `cp -p` mode preservation for both `root` on `/tmp` (`-rwxr-xr-x`, no `+`) and `debian` on `/mnt` (`-rwxr-xr-x`).

---

## 3. Performance Comparison: Inside VM (`v0.1.3`–`v0.1.6`) vs Outside VM

All measurements were taken on the same host (`ashbot`, Ryzen 9 9950X, 32 threads, 60.5 GiB RAM, NVMe) with the same outer VM sizing (`MEM=49152`, `SMP=16` KVM, `500G` `fxfs.qcow2` at `/mnt`).

| Stage / Workload | Outside VM (Native Linux, 32 threads) | Inside VM `v0.1.3` (16 vCPUs KVM) | Inside VM `v0.1.4` (16 vCPUs KVM) | Inside VM `v0.1.5` (16 vCPUs KVM) | Inside VM `v0.1.6` (16 vCPUs KVM) | Notes |
|---|---:|---:|---:|---:|---:|---|
| `jiri update` checkout (`-j=6`, 41 GiB, 127 CIPD pkgs) | 37m 18s | **37m 02s** (2,222s) | **37m 11s** (2,231s) | **37m 10s** (2,230s) | **37m 19s** (2,239s) | Network-bound; Fxfs unzip peaked at 300–447 MB/s |
| `git am` (15 → 23 → 22 patches) | ~4s | **4s** | **5s** | **5s** | **5s** | Instantaneous |
| `rootfs/build-rootfs.sh` (`mmdebstrap`, 786 MiB) | 1m 11s | **49s** | **50s** | **50s** | **49s** | Runs in RAM-backed `/tmp` (`tmpfs`) + network-bound apt |
| `fx set` (GN generation) | ~15–20s | **34s** | **34s** | **31s** | **34s** | Single-process GN on 16 vCPUs |
| `fx build` (`workbench_eng.x64-release`, full cold build) | **32m 54s** | **~35h 43m** active (`~65×`) | **~20h 29m** active (`~37×`) | **28h 51m** cumulative (`~53×`) | **31h 07m** unattended (`~57×`) | `v0.1.5`/`v0.1.6`: zero manual `-j` throttling; see Section 6 |
| Peak RAM during `fx build` | 37.0 GiB | **31.2 GiB** (`32,707,712 KiB`) | **29.2 GiB** (`30,642,608 KiB`) | **29.7 GiB** (`31,091,076 KiB`) | **24.5 GiB** (`25,666,304 KiB`) | 0 B swap used in VM (47 GiB guest RAM) |
| Peak disk usage (`/mnt/fuchsia`) | ~130 GiB | **135 GiB** | **136 GiB** | **133 GiB** | **135 GiB** | 500 GiB `fxfs.qcow2` (27% used) |
| Incremental `product_bundle_eng.x64` Bazel step | 21.3s | **77.2s** (`3.6×`) | **37.6s** (`1.8×`) | **20.3s** (`0.95×`) | **37.4s** (`1.8×`) | Bazel elapsed time (`v0.1.6` first run `37.4s`, `97.2s` total `fx build`) |
| `export-qemu-zip.sh` (378 MiB zip) | 7s | **10s** | **11s** | **10s** | **11s** | Sequential read/zip on Fxfs |
| Boot to SSH / desktop (x64 KVM) | 7s | — | **4s** (SSH) | **4s** (SSH) | **3s** (SSH) | Outer VM on host KVM (QEMU 10.0.13) |
| Boot to SSH / desktop (x64 TCG) | 15s | **39s** (nested TCG) | **38s** (nested TCG) | **43s** (nested TCG) | **74s** (nested TCG) | Self-hosted inner VM under QEMU 7.2 single-thread TCG + Chocolate Doom verified |

### `v0.1.3` Bottleneck Analysis: Why Full `fx build` Was ~65× Slower Inside the VM

While network-bound, `tmpfs`, and sequential I/O workloads ran at **0.7×–1.4×** of native Linux speed, the `v0.1.3` full cold `fx build` was dominated by two specific Starnix/Zircon bottlenecks:

1. **Bazel `processwrapper-sandbox` metadata/symlink storms on Fxfs (`remotefs`)**
   - Fuchsia's build executes ~42,000 Bazel actions across multiple Bazel invocations (`10,748` host tools + `3,151` SDK/target + `8,583` platform + `22,312` product bundle).
   - Every Bazel sandboxed action creates and tears down a forest of symlinks and performs thousands of `stat`/`openat`/`unlink` syscalls across FIDL IPC into Fxfs.
   - Inside the VM, individual Bazel C++/Rust compile actions took **60–250 seconds** each (vs **1–5 seconds** natively), accounting for over **90% of the ~35.7-hour** total build time.
   - By contrast, once Ninja exited Bazel and ran pure C++/FIDL compilation directly on `/mnt` without Bazel's symlink sandbox, `fx build -j 6` completed **9,287 Ninja targets in 30 minutes** (~5.2 targets/sec).

2. **Multi-process fat-LTO `rustc` VM/TLB contention at high `-j`**
   - When Ninja scheduled 16 parallel `-Clto=fat` Rust binaries simultaneously (`starnix_core`, `component_manager` ×3, `fxfs` ×2, `grand_swd_binary`, `lowpan_ot_driver`, `setui_service`, etc.), each `rustc`/`lld` spawned multiple threads performing heavy `mmap`/`munmap`/`madvise` activity.
   - Under `-j 16`, host QEMU burned **10.4 cores** mostly in kernel `sy` time while each guest `rustc` stalled at ~10% CPU for >80 minutes and `/proc/<pid>/{stat,cmdline}` (which acquire `mm.state.read()`) blocked for 30+ minutes.
   - Pausing all but 1–2 giant fat-LTO `rustc` processes immediately broke the contention: `lowpan_ot_driver`, `setui_service`, `iquery`, `run-test-suite`, and `libstarnix_core.rlib` each finished in **5–20 seconds**.
   - Restarting Ninja with **`fx build -j 6`** eliminated the contention completely and allowed the remaining build to run cleanly to completion with zero swap and steady ~10–15 GiB RAM usage.

---

## 4. `v0.1.4` Optimization Patches & Empirical Results

To address both bottlenecks with upstream-aligned changes, `v0.1.4` added four Fuchsia/Starnix/Zircon patches (`0020`–`0023`) and a Debian rootfs Bazel configuration:

1. **Patch `0020` — Clean `RemoteSymlink` attributes on `create_symlink` (`src/starnix/kernel/core/fs/fuchsia/remote.rs`)**: Queries `NODE_INFO_ATTRIBUTES | ID` in `RemoteNode::create_symlink()` and initializes `BaseNode` clean, eliminating an extra `attr_get` FIDL round-trip on the first `lstat()` after `symlink()`.
2. **Patch `0021` — `exclusive` `remotefs` mount option & `32768` `dirent_cache_size` (`remote.rs`, `gen_docker_container`, `container_config.shard.cml`)**: Adds an `exclusive` mount option for negative dentry (`ENOENT`) caching, enables it on `/mnt`, and raises the default container `dirent_cache_size` 16× from `2048` to `32768`.
3. **Rootfs overlay `/etc/bazel.bazelrc` + `/etc/tmpfiles.d/bazel-sandbox.conf`**: Configures `build --sandbox_base=/tmp/bazel-sandbox` so ephemeral Bazel `processwrapper-sandbox` symlink trees live on RAM-backed `tmpfs` instead of Fxfs, plus `build --strategy=Assembly=local` so `ffx-product` repository writes run directly on `/mnt` (avoiding an `EIO` error when `ffx-product` writes product-bundle repositories into cross-device `tmpfs`).
4. **Patch `0022` — Lock-free `/proc/<pid>/{stat,cmdline}` metadata (`src/starnix/kernel/core/mm/memory_manager.rs`, `procfs/pid_directory.rs`)**: Mirrors `stack_start`, `argv`/`environ` bounds, and mapping usage totals into atomics on `MemoryManager` and checks `cached_stats` before taking `mm.state.read()`.
5. **Patch `0023` — Zircon x86 KVM `STEAL_TIME` and `PV_TLB_FLUSH` (`zircon/kernel/arch/x86/src/{registers,feature,pv,mmu}.rs`, `platform/pc/`)**: Enables per-CPU KVM steal time (`MSR 0x4b564d03`) and uses `KVM_FEATURE_PV_TLB_FLUSH` in `MmuPolicy::tlb_invalidate_impl()` to skip synchronous TLB shootdown IPIs on host-preempted vCPUs. Verified at boot via Zircon serial log (`hyp_pv_steal_time, hyp_pv_tlb_flush`).

### What Improved in `v0.1.4` and What Remains

- **Cold `fx build` cut by 15+ hours (`~35h 43m` → `~20h 29m`, `1.74×` faster)** and **incremental `product_bundle_eng.x64` Bazel step cut in half (`77.2s` → `37.6s`, `2.06×` faster)**:
  - During the first Bazel host-tools invocation (`11,994` actions), individual C++ `processwrapper-sandbox` actions dropped from **60–250s** in `v0.1.3` to **5–15s** with 15–16 actions running concurrently.
  - During the later platform (`8,583` actions) and product-bundle (`22,312` actions) invocations, individual actions still took **35–90s** because cross-filesystem output moves (`/tmp/bazel-sandbox` → `/mnt`) fall back from `rename(2)` (`EXDEV`) to file copies and deep input target resolution still traverses `/mnt` (`remotefs`).
- **Fat-LTO `rustc` wave at `-j 16` (`[25,884 / 41,276]`)**:
  - Patch `0023` (`PV_TLB_FLUSH`) reduced host QEMU `sy` burn from **10.4 cores** (`v0.1.3`) to **~6.9 cores** (`21.7%` of 32 host threads) and Patch `0022` kept `/proc` fast while `cached_stats` was warm.
  - However, because the 32-thread host was 60% idle, all 16 guest vCPUs remained *running* rather than host-preempted (`KVM_VCPU_PREEMPTED == 0`), so 16 simultaneous `-Clto=fat` `rustc` processes still contended on active-vCPU `PV_IPI` shootdowns and `mm.state.write()` (`zx_vmar_unmap` + `private_anonymous.zero`). Capping concurrent `rustc` processes to 4 during that wave immediately broke the contention (12 fat-LTO targets finished in 15s), confirming that a full `-j 16` fix for un-overcommitted hosts requires reducing active-vCPU shootdowns and `mm.state.write()` hold time during `unmap`.

### Practical Recommendations for Building Inside `debian-on-fuchsia`

- Resize `fxfs.qcow2` to at least **250–500 GiB** (`qemu-img resize fxfs.qcow2 500G`) and build under `/mnt`.
- Allocate at least **32–48 GiB** of guest RAM (`MEM=49152`).
- Keep `/etc/bazel.bazelrc` (`--sandbox_base=/tmp/bazel-sandbox` + `--strategy=Assembly=local`, restored in `v0.1.6` to optimize cold builds; switch to `--spawn_strategy=local` + `--strategy=FuchsiaBoardConfiguration=sandboxed` if prioritizing warm incremental rebuilds).
- In `v0.1.5+`, Patch `0022` automatically caps local release `rustc_binary` concurrency (`highmem = max(1, cpu_cap // 4)`), so `fx build` runs unattended at default `-j` without manual `-j 4`/`-j 6` throttling.

---

## 5. `v0.1.5` Simplified Strategy & Empirical Results

To keep the patch set minimal and avoid kernel-level complexity that did not eliminate active-vCPU fat-LTO contention on un-overcommitted hosts, `v0.1.5` made three targeted changes:

1. **Reverted `v0.1.4`'s kernel fat-LTO patches (`0022` lock-free `/proc` and `0023` Zircon KVM `STEAL_TIME`/`PV_TLB_FLUSH`)**, while keeping Bottleneck 1 Starnix patches `0020` and `0021`.
2. **New Patch `0022` — Cap local release `rustc_binary` concurrency by CPU and RAM (`build/toolchain/get_concurrent_jobs.py`, `build/rust/rustc_binary.gni`)**: Caps the `highmem` Ninja pool by `max(1, cpu_cap // 4)` in addition to RAM (`highmem = 4` on 16 vCPUs, `7` on 32-thread / 60 GiB `ashbot`) and assigns local release `rustc_binary` targets without an explicit `pool` to `//build/config:highmem`.
3. **Switched `/etc/bazel.bazelrc` to `--spawn_strategy=local`** (removing `/etc/tmpfiles.d/bazel-sandbox.conf`), with `build --strategy=FuchsiaBoardConfiguration=sandboxed` because `assembly_config generate board` rejects directory symlinks from `gn_targets+` in the local execroot (`external/gn_targets+/boards/x64/_files/obj/boards/x64/paver`).

### What Improved in `v0.1.5` vs `v0.1.3` and `v0.1.4`

- **Unattended `fx build` at default `-j 16`**: Patch `0022` completely eliminated the `-j 16` fat-LTO stall without any manual `kill -STOP` or `-j 6` intervention. Peak RAM stayed at **29.7 GiB** (`31,091,076 KiB`) with **0 B swap** across the entire build.
- **Incremental `product_bundle_eng.x64` Bazel step (`77.2s` → `37.6s` → `20.3s`, `3.80×` faster than `v0.1.3`, `1.85×` faster than `v0.1.4`)**: Warm incremental Bazel elapsed time dropped to **20.3s** (`5.55s` critical path; `78.9s` total `fx build`), matching native sandboxed Linux (`21.3s`). On a cold analysis cache immediately following a `--platforms` change (`host` → `fuchsia_sdk_x64`), Bazel elapsed time was **64.2s** (`128.2s` total `fx build`).
- **Cold `fx build` (`~35h 43m` → `~20h 29m` → `28h 51m` cumulative)**:
  - Cumulative wall time across the run was **28h 51m 18s** (`103,878s`: Phase 1 `29,643s` + Phase 2 `74,088s` + Phase 3 `147s` after pausing/resuming once and adding `FuchsiaBoardConfiguration=sandboxed` at `[11,595/11,622]`) — **1.24× faster (`-6h 52m`) than `v0.1.3`** with zero manual `-j` throttling, though slower than `v0.1.4`'s `~20h 29m`.
  - Why cold `fx build` was slower than `v0.1.4` despite faster warm incremental Bazel: under `--spawn_strategy=local`, all ~40,000 cold Bazel actions read/write directly inside `/mnt` (`remotefs`/Fxfs) instead of RAM-backed `/tmp/bazel-sandbox` (`tmpfs`), so cold host-tools and product-bundle actions averaged **40–90s** each on Fxfs (vs **5–15s** on `tmpfs` during host-tools in `v0.1.4`).
- **Self-hosted boot + Chocolate Doom verification**: Exported `/mnt/selfhost-v015-x64.zip` (`378 MiB`) in **10s**, booted it inside the outer VM (`MEM=4096 SMP=4 SSH_PORT=2223`) to SSH in **43s** under nested QEMU TCG, and verified `chocolate-doom` + `freedoom` initialization cleanly.

---

## 6. `v0.1.6` Controlled Comparison (`tmpfs` Sandbox + `highmem=4`, Unattended)

`v0.1.6` kept the exact same 22 Fuchsia patches as `v0.1.5` (including Patch `0022`'s `highmem=4` CPU+RAM cap, without `v0.1.4`'s kernel `PV_TLB_FLUSH` or lock-free `/proc` patches) and restored `v0.1.4`'s `/etc/bazel.bazelrc` (`--sandbox_base=/tmp/bazel-sandbox` + `--strategy=Assembly=local`), giving a direct apples-to-apples comparison of Bazel's `tmpfs` sandbox (`v0.1.6`) against `--spawn_strategy=local` (`v0.1.5`).

### Key Empirical Findings

- **Single uninterrupted unattended run**: `fx build` ran from start to finish at default `-j 16` with zero manual intervention in **31h 06m 55s** (`112,015s`), with the lowest peak memory of any release (**24.5 GiB**, `25,666,304 KiB`, **0 B swap**).
- **`v0.1.5` (`--spawn_strategy=local`) outperformed `v0.1.6` (`--sandbox_base=/tmp/bazel-sandbox`) on identical patches**:
  - **Cold `fx build`**: `28h 51m` (`v0.1.5`) vs `31h 07m` (`v0.1.6`, `+2h 16m`). The 20,340-action platform/AIB Bazel invocation alone took `29,670s` (~8h 15m) under `tmpfs` sandboxing due to per-action sandbox setup/teardown and cross-filesystem output copies (`/tmp` → `/mnt`).
  - **Incremental `product_bundle_eng.x64` Bazel step**: `20.3s` warm (`v0.1.5`) vs `37.4s` (`v0.1.6`, matching `v0.1.4`'s `37.6s`).
- **Why `v0.1.4` (`~20h 29m`) remained the fastest cold build**: Unlike `v0.1.5` and `v0.1.6`, `v0.1.4` included Zircon x86 KVM `STEAL_TIME`/`PV_TLB_FLUSH` (former Patch `0023`) and ran the second half of the build at lower concurrency (`-j 6` after capping the fat-LTO wave), avoiding both cross-vCPU TLB shootdown overhead and 16-way Fxfs FIDL contention.
- **Self-hosted boot + Chocolate Doom verification**: Exported `/mnt/selfhost-v016-x64.zip` (`378 MiB`) in **11s**, booted it inside the outer VM (`MEM=4096 SMP=4 SSH_PORT=2223`) to SSH in **74s** under nested QEMU TCG, and verified `chocolate-doom` + `freedoom` initialization cleanly.
