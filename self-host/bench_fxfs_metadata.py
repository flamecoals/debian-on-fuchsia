#!/usr/bin/env python3
"""Tier 2.1: Fxfs (remotefs) Deep-Tree Bazel Action Storm Benchmark.

Simulates real Fuchsia Bazel C++/Rust action I/O & metadata patterns against a
deep corpus on --dir that overflows v0.1.3's 2048-entry dirent cache while
fitting in v0.1.4+'s 32768-entry cache:

  - "mnt_sandbox" (no /etc/bazel.bazelrc, e.g. v0.1.3):
      Creates a symlink forest on --dir (Fxfs), lstats/reads through it,
      performs ENOENT include-path probes on --dir, writes outputs on --dir,
      and unlinks the symlink forest on --dir.
  - "tmpfs_sandbox" (--sandbox_base=/tmp/bazel-sandbox, e.g. v0.1.4/v0.1.6):
      Creates the symlink forest on --tmp-dir (tmpfs), traverses inputs on
      --dir, performs ENOENT probes, writes outputs in --tmp-dir, copies them
      cross-FS (EXDEV fallback) to --dir, and tears down --tmp-dir.
  - "local_execroot" (--spawn_strategy=local, e.g. v0.1.5):
      No per-action symlink forest or cross-FS copy: directly stats/reads
      inputs from --dir, performs ENOENT probes on --dir, and writes outputs
      directly to --dir.

With --mode auto (default), inspects /etc/bazel.bazelrc to select the VM's
configured Bazel spawn mode automatically.
"""

import argparse
import json
import multiprocessing as mp
import os
import shutil
import sys
import time


def detect_bazel_mode(bazelrc_path: str = "/etc/bazel.bazelrc") -> str:
    try:
        with open(bazelrc_path) as f:
            text = f.read()
    except OSError:
        return "mnt_sandbox"
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        if "--spawn_strategy=local" in s:
            return "local_execroot"
        if "--sandbox_base=/tmp" in s:
            return "tmpfs_sandbox"
    return "mnt_sandbox"


def create_corpus(corpus_dir: str, num_dirs: int, files_per_dir: int) -> tuple[list[str], list[str]]:
    """Create a deep directory tree (default 200 dirs x 20 files = 4,000 files)."""
    os.makedirs(corpus_dir, exist_ok=True)
    dirs = []
    paths = []
    payload = b"/* header */\n" + b"x" * 1011
    for d in range(num_dirs):
        sub = os.path.join(corpus_dir, f"grp_{d // 20:02d}", f"pkg_{d:03d}", "include")
        os.makedirs(sub, exist_ok=True)
        dirs.append(sub)
        for f_idx in range(files_per_dir):
            p = os.path.join(sub, f"hdr_{f_idx:02d}.h")
            if not os.path.exists(p):
                with open(p, "wb") as f:
                    f.write(payload)
            paths.append(p)
    return dirs, paths


def worker_run(args_tuple):
    (worker_id, mode, base_dir, tmp_dir, corpus_dirs, corpus_paths,
     symlinks_per_action, inputs_per_action, rounds, output_bytes, output_files) = args_tuple
    out_payload = b"o" * output_bytes
    n_paths = len(corpus_paths)
    n_dirs = len(corpus_dirs)
    ops = 0
    enoent_ops = 0
    enoent_s = 0.0

    for r in range(rounds):
        # Stride across the entire 4,000-file corpus so working set > 2,048 dirents
        start = ((worker_id * 313 + r * 997) % n_paths)
        chosen = [corpus_paths[(start + i * 7) % n_paths] for i in range(inputs_per_action)]
        out_dest_dir = os.path.join(base_dir, f"out_{mode}_{worker_id}_{r}")
        os.makedirs(out_dest_dir, exist_ok=True)

        if mode == "mnt_sandbox":
            sb = os.path.join(base_dir, f"sb_{worker_id}_{r}")
            os.makedirs(sb, exist_ok=True)
            links = []
            for i in range(symlinks_per_action):
                src = chosen[i % inputs_per_action]
                dst = os.path.join(sb, f"in_{i:04d}.h")
                os.symlink(src, dst)
                links.append(dst)
            ops += symlinks_per_action

            for p in links:
                os.lstat(p)
                with open(p, "rb") as f:
                    _ = f.read(64)
            for p in chosen[symlinks_per_action:]:
                os.stat(p)
                with open(p, "rb") as f:
                    _ = f.read(64)
            ops += inputs_per_action * 2

            # Repeated ENOENT include-path probes on /mnt (tests negative dentry cache)
            t_en = time.monotonic()
            for i in range(inputs_per_action):
                d = corpus_dirs[(worker_id * 13 + i) % n_dirs]
                try:
                    os.lstat(os.path.join(d, f"missing_hdr_{i % 64:02d}.h"))
                except FileNotFoundError:
                    pass
            enoent_s += time.monotonic() - t_en
            enoent_ops += inputs_per_action
            ops += inputs_per_action

            for k in range(output_files):
                with open(os.path.join(out_dest_dir, f"art_{k}.o"), "wb") as f:
                    f.write(out_payload)
            ops += output_files

            shutil.rmtree(sb)
            ops += symlinks_per_action + 1

        elif mode == "tmpfs_sandbox":
            sb = os.path.join(tmp_dir, f"sb_{worker_id}_{r}")
            os.makedirs(sb, exist_ok=True)
            links = []
            for i in range(symlinks_per_action):
                src = chosen[i % inputs_per_action]
                dst = os.path.join(sb, f"in_{i:04d}.h")
                os.symlink(src, dst)
                links.append(dst)
            ops += symlinks_per_action

            for p in links:
                os.lstat(p)
                with open(p, "rb") as f:
                    _ = f.read(64)
            for p in chosen[symlinks_per_action:]:
                os.stat(p)
                with open(p, "rb") as f:
                    _ = f.read(64)
            ops += inputs_per_action * 2

            t_en = time.monotonic()
            for i in range(inputs_per_action):
                d = corpus_dirs[(worker_id * 13 + i) % n_dirs]
                try:
                    os.lstat(os.path.join(d, f"missing_hdr_{i % 64:02d}.h"))
                except FileNotFoundError:
                    pass
            enoent_s += time.monotonic() - t_en
            enoent_ops += inputs_per_action
            ops += inputs_per_action

            # Write in tmpfs, then cross-FS copy to /mnt (simulating EXDEV rename fallback)
            for k in range(output_files):
                tmp_out = os.path.join(sb, f"art_{k}.o")
                with open(tmp_out, "wb") as f:
                    f.write(out_payload)
                dst_out = os.path.join(out_dest_dir, f"art_{k}.o")
                shutil.copyfile(tmp_out, dst_out)
                os.unlink(tmp_out)
            ops += output_files * 3

            shutil.rmtree(sb)
            ops += symlinks_per_action + 1

        elif mode == "local_execroot":
            # No per-action symlink forest; direct stat/open/read on /mnt
            for p in chosen:
                os.stat(p)
                with open(p, "rb") as f:
                    _ = f.read(64)
            ops += inputs_per_action * 2

            t_en = time.monotonic()
            for i in range(inputs_per_action):
                d = corpus_dirs[(worker_id * 13 + i) % n_dirs]
                try:
                    os.lstat(os.path.join(d, f"missing_hdr_{i % 64:02d}.h"))
                except FileNotFoundError:
                    pass
            enoent_s += time.monotonic() - t_en
            enoent_ops += inputs_per_action
            ops += inputs_per_action

            # Direct output write on /mnt (no cross-FS copy)
            for k in range(output_files):
                with open(os.path.join(out_dest_dir, f"art_{k}.o"), "wb") as f:
                    f.write(out_payload)
            ops += output_files

        else:
            raise ValueError(f"Unknown mode: {mode}")

        shutil.rmtree(out_dest_dir)
        ops += output_files + 1

    return ops, enoent_ops, enoent_s


def run_case(mode: str, workers: int, base_dir: str, tmp_dir: str,
             corpus_dirs: list[str], corpus_paths: list[str],
             symlinks: int, inputs: int, rounds: int, output_kb: int, output_files: int) -> dict:
    output_bytes = output_kb * 1024
    tasks = [
        (w, mode, base_dir, tmp_dir, corpus_dirs, corpus_paths,
         symlinks, inputs, rounds, output_bytes, output_files)
        for w in range(workers)
    ]
    t0 = time.monotonic()
    with mp.Pool(processes=workers) as pool:
        res_list = pool.map(worker_run, tasks)
    elapsed = time.monotonic() - t0
    total_actions = workers * rounds
    total_ops = sum(r[0] for r in res_list)
    total_enoent_ops = sum(r[1] for r in res_list)
    avg_enoent_s = sum(r[2] for r in res_list) / max(len(res_list), 1)
    return {
        "mode": mode,
        "workers": workers,
        "rounds_per_worker": rounds,
        "total_actions": total_actions,
        "total_ops": total_ops,
        "elapsed_s": round(elapsed, 3),
        "actions_per_sec": round(total_actions / elapsed, 3) if elapsed > 0 else 0.0,
        "ops_per_sec": round(total_ops / elapsed, 1) if elapsed > 0 else 0.0,
        "enoent_ops_per_sec": round(total_enoent_ops / avg_enoent_s, 1) if avg_enoent_s > 0 else 0.0,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Fxfs deep-tree Bazel action storm benchmark")
    parser.add_argument("--dir", default="/mnt/bench-fxfs", help="Target directory (default: /mnt/bench-fxfs)")
    parser.add_argument("--tmp-dir", default="/tmp/bench-fxfs", help="Tmpfs sandbox directory (default: /tmp/bench-fxfs)")
    parser.add_argument("--workers", default="6,16", help="Comma-separated worker counts (default: 6,16)")
    parser.add_argument("--modes", default="auto",
                        help="Comma-separated modes (mnt_sandbox,tmpfs_sandbox,local_execroot) or 'auto'")
    parser.add_argument("--corpus-dirs", type=int, default=200, help="Corpus directory count (default: 200)")
    parser.add_argument("--files-per-dir", type=int, default=20, help="Files per corpus dir (default: 20 => 4000 files)")
    parser.add_argument("--symlinks", type=int, default=40, help="Sandbox symlinks per action (default: 40)")
    parser.add_argument("--inputs", type=int, default=250, help="Input files traversed per action (default: 250)")
    parser.add_argument("--rounds", type=int, default=4, help="Actions per worker (default: 4)")
    parser.add_argument("--output-kb", type=int, default=1024, help="Per-output file size in KiB (default: 1024)")
    parser.add_argument("--output-files", type=int, default=4, help="Number of output files per action (default: 4)")
    parser.add_argument("--json", dest="json_out", default="", help="Write JSON results to this file")
    args = parser.parse_args()

    detected_mode = detect_bazel_mode()
    worker_counts = [int(x.strip()) for x in args.workers.split(",") if x.strip()]
    if args.modes.strip() == "auto":
        modes = [detected_mode]
    elif args.modes.strip() == "all":
        modes = ["mnt_sandbox", "tmpfs_sandbox", "local_execroot"]
    else:
        modes = [m.strip() for m in args.modes.split(",") if m.strip()]

    work_dir = os.path.join(args.dir, f"run_{os.getpid()}")
    tmp_work_dir = os.path.join(args.tmp_dir, f"run_{os.getpid()}")
    corpus_dir = os.path.join(args.dir, f"corpus_{args.corpus_dirs}x{args.files_per_dir}")

    try:
        os.makedirs(work_dir, exist_ok=True)
        os.makedirs(tmp_work_dir, exist_ok=True)
        corpus_dirs, corpus_paths = create_corpus(corpus_dir, args.corpus_dirs, args.files_per_dir)

        results = []
        print(
            f"=== Fxfs Deep-Tree Bazel Storm (dir={args.dir}, corpus={len(corpus_paths)} files, "
            f"detected={detected_mode}, inputs={args.symlinks}, rounds={args.rounds}) ==="
        )
        print(f"{'Mode':<15} {'Workers':>7} {'Actions':>8} {'Elapsed(s)':>10} {'Act/s':>9} {'Ops/s':>10}")
        for mode in modes:
            for w in worker_counts:
                res = run_case(mode, w, work_dir, tmp_work_dir, corpus_dirs, corpus_paths,
                               args.symlinks, args.inputs, args.rounds, args.output_kb, args.output_files)
                results.append(res)
                print(
                    f"{res['mode']:<15} {res['workers']:>7} {res['total_actions']:>8} "
                    f"{res['elapsed_s']:>10.3f} {res['actions_per_sec']:>9.2f} {res['ops_per_sec']:>10.1f}"
                )

        payload = {
            "benchmark": "fxfs_metadata_storm",
            "detected_bazel_mode": detected_mode,
            "dir": args.dir,
            "tmp_dir": args.tmp_dir,
            "corpus_files": len(corpus_paths),
            "symlinks_per_action": args.symlinks,
            "inputs_per_action": args.inputs,
            "rounds_per_worker": args.rounds,
            "output_kb": args.output_kb,
            "output_files": args.output_files,
            "results": results,
        }
        if args.json_out:
            os.makedirs(os.path.dirname(os.path.abspath(args.json_out)), exist_ok=True)
            with open(args.json_out, "w") as f:
                json.dump(payload, f, indent=2)
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)
        shutil.rmtree(tmp_work_dir, ignore_errors=True)

    return 0


if __name__ == "__main__":
    sys.exit(main())
