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

## 3. Performance Comparison: Inside VM vs Outside VM

All measurements were taken on the same host (`ashbot`, Ryzen 9 9950X, 32 threads, 60.5 GiB RAM, NVMe).

| Stage / Workload | Outside VM (Native Linux, 32 threads) | Inside VM (`debian-on-fuchsia`, 16 vCPUs KVM) | Ratio (In-VM / Native) | Notes |
|---|---:|---:|---:|---|
| `jiri update` checkout (`-j=6`, 41 GiB, 127 CIPD pkgs) | 37m 18s | **37m 02s** (2,222s) | **0.99×** | Network-bound; Fxfs unzip peaked at 447 MB/s |
| `git am` (15 patches) | ~4s | **4s** | **~1.0×** | Instantaneous |
| `rootfs/build-rootfs.sh` (`mmdebstrap`, 786 MiB) | 1m 11s | **49s** | **0.69×** | Runs in RAM-backed `/tmp` (`tmpfs`) + network-bound apt |
| `fx set` (GN generation) | ~15–20s | **34s** | **~1.7–2.2×** | Single-process GN on 16 vCPUs |
| `fx build` (`workbench_eng.x64-release`, full cold build) | **32m 54s** | **~35h 43m** active wall time | **~65×** | See bottleneck analysis below |
| Peak RAM during `fx build` | 37.0 GiB | **31.2 GiB** (`32,707,712 KiB`) | **0.84×** | 0 B swap used in VM (47 GiB guest RAM) |
| Peak disk usage (`/mnt/fuchsia`) | ~130 GiB | **135 GiB** | **~1.04×** | 500 GiB `fxfs.qcow2` (27% used) |
| Incremental `product_bundle_eng.x64` Bazel step | 21.3s | **77.2s** | **3.6×** | 22,336 Bazel cache hits, 3 sandboxed actions |
| `export-qemu-zip.sh` (378 MiB zip) | 7s | **10s** | **1.4×** | Sequential read/zip on Fxfs |
| Boot to SSH / desktop (x64 KVM) | 7s | — | — | Outer VM on host KVM (QEMU 10.0.13) |
| Boot to SSH / desktop (x64 TCG) | 15s | **39s** (nested TCG) | **2.6×** | Inner VM under QEMU 7.2 single-thread TCG inside outer KVM VM |

### Bottleneck Analysis: Why Full `fx build` Was ~65× Slower Inside the VM

While network-bound, `tmpfs`, and sequential I/O workloads ran at **0.7×–1.4×** of native Linux speed, the full cold `fx build` was dominated by two specific Starnix/Zircon bottlenecks:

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

### Practical Recommendations for Building Inside `debian-on-fuchsia`

- Resize `fxfs.qcow2` to at least **250–500 GiB** (`qemu-img resize fxfs.qcow2 500G`) and build under `/mnt`.
- Allocate at least **32–48 GiB** of guest RAM (`MEM=49152`).
- Cap Ninja concurrency (`fx build -j 4` or `-j 6`) to avoid fat-LTO VM lock contention across vCPUs.
