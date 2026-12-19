#!/usr/bin/env python3
"""Tier 2.1: Fxfs (remotefs) Parallel Metadata & Bazel Sandbox Storm Benchmark.

Simulates Bazel's per-action filesystem pattern under concurrent workers:
  - "local" mode (--spawn_strategy=local): symlink forest, lstat/open/read hits,
    ENOENT negative lookups, output write, and teardown directly under --dir.
  - "tmpfs_sandbox" mode (--sandbox_base=/tmp/bazel-sandbox): symlink forest and
    output write under --tmp-dir, input traversal into --dir, and cross-FS copy
    back to --dir (simulating EXDEV rename fallback).
"""

import argparse
import json
import multiprocessing as mp
import os
import shutil
import sys
import time


def create_corpus(corpus_dir: str, count: int) -> list[str]:
    os.makedirs(corpus_dir, exist_ok=True)
    paths = []
    payload = b"x" * 1024
    for i in range(count):
        sub = os.path.join(corpus_dir, f"pkg_{i // 20:02d}")
        os.makedirs(sub, exist_ok=True)
        p = os.path.join(sub, f"file_{i:04d}.h")
        if not os.path.exists(p):
            with open(p, "wb") as f:
                f.write(payload)
        paths.append(p)
    return paths


def worker_run(args_tuple):
    worker_id, mode, base_dir, tmp_dir, corpus_paths, symlinks, rounds, output_bytes = args_tuple
    out_payload = b"o" * output_bytes
    corpus_len = len(corpus_paths)
    ops = 0

    for r in range(rounds):
        sandbox_root = os.path.join(
            base_dir if mode == "local" else tmp_dir,
            f"sb_{mode}_{worker_id}_{r}",
        )
        out_dest_dir = os.path.join(base_dir, f"out_{mode}_{worker_id}_{r}")
        os.makedirs(sandbox_root, exist_ok=True)
        os.makedirs(out_dest_dir, exist_ok=True)

        # 1. Create symlink forest pointing to corpus on --dir
        link_paths = []
        for i in range(symlinks):
            src = corpus_paths[i % corpus_len]
            dst = os.path.join(sandbox_root, f"in_{i:04d}.h")
            os.symlink(src, dst)
            link_paths.append(dst)
        ops += symlinks

        # 2. lstat + stat + open/read hits (simulating compiler include resolution)
        for p in link_paths:
            os.lstat(p)
            with open(p, "rb") as f:
                _ = f.read(64)
        ops += symlinks * 2

        # 3. Negative lookups (ENOENT — compiler include path search)
        for i in range(symlinks):
            try:
                os.lstat(os.path.join(sandbox_root, f"missing_{i:04d}.h"))
            except FileNotFoundError:
                pass
        ops += symlinks

        # 4. Write output artifact (+ cross-FS copy in tmpfs_sandbox mode)
        if mode == "local":
            out_path = os.path.join(out_dest_dir, "artifact.o")
            with open(out_path, "wb") as f:
                f.write(out_payload)
            ops += 1
        else:
            tmp_out = os.path.join(sandbox_root, "artifact.o")
            with open(tmp_out, "wb") as f:
                f.write(out_payload)
            dst_out = os.path.join(out_dest_dir, "artifact.o")
            shutil.copyfile(tmp_out, dst_out)
            os.unlink(tmp_out)
            ops += 3

        # 5. Teardown sandbox and output
        shutil.rmtree(sandbox_root)
        shutil.rmtree(out_dest_dir)
        ops += symlinks + 2

    return ops


def run_case(mode: str, workers: int, base_dir: str, tmp_dir: str,
             corpus_paths: list[str], symlinks: int, rounds: int, output_kb: int) -> dict:
    output_bytes = output_kb * 1024
    tasks = [
        (w, mode, base_dir, tmp_dir, corpus_paths, symlinks, rounds, output_bytes)
        for w in range(workers)
    ]
    t0 = time.monotonic()
    with mp.Pool(processes=workers) as pool:
        ops_list = pool.map(worker_run, tasks)
    elapsed = time.monotonic() - t0
    total_actions = workers * rounds
    total_ops = sum(ops_list)
    return {
        "mode": mode,
        "workers": workers,
        "rounds_per_worker": rounds,
        "total_actions": total_actions,
        "total_ops": total_ops,
        "elapsed_s": round(elapsed, 3),
        "actions_per_sec": round(total_actions / elapsed, 3) if elapsed > 0 else 0.0,
        "ops_per_sec": round(total_ops / elapsed, 1) if elapsed > 0 else 0.0,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Fxfs parallel metadata & sandbox storm benchmark")
    parser.add_argument("--dir", default="/mnt/bench-fxfs", help="Target directory (default: /mnt/bench-fxfs)")
    parser.add_argument("--tmp-dir", default="/tmp/bench-fxfs", help="Tmpfs sandbox directory (default: /tmp/bench-fxfs)")
    parser.add_argument("--workers", default="6,16", help="Comma-separated worker counts (default: 6,16)")
    parser.add_argument("--modes", default="local,tmpfs_sandbox", help="Comma-separated modes: local,tmpfs_sandbox")
    parser.add_argument("--symlinks", type=int, default=300, help="Symlinks per synthetic action (default: 300)")
    parser.add_argument("--rounds", type=int, default=3, help="Actions per worker (default: 3)")
    parser.add_argument("--output-kb", type=int, default=256, help="Output file size in KiB (default: 256)")
    parser.add_argument("--json", dest="json_out", default="", help="Write JSON results to this file")
    args = parser.parse_args()

    worker_counts = [int(x.strip()) for x in args.workers.split(",") if x.strip()]
    modes = [m.strip() for m in args.modes.split(",") if m.strip()]

    work_dir = os.path.join(args.dir, f"run_{os.getpid()}")
    tmp_work_dir = os.path.join(args.tmp_dir, f"run_{os.getpid()}")
    corpus_dir = os.path.join(work_dir, "corpus")

    try:
        os.makedirs(work_dir, exist_ok=True)
        os.makedirs(tmp_work_dir, exist_ok=True)
        corpus_paths = create_corpus(corpus_dir, 100)

        results = []
        print(f"=== Fxfs Metadata & Sandbox Storm (dir={args.dir}, symlinks={args.symlinks}, rounds={args.rounds}) ===")
        print(f"{'Mode':<15} {'Workers':>7} {'Actions':>8} {'Elapsed(s)':>10} {'Act/s':>9} {'Ops/s':>10}")
        for mode in modes:
            for w in worker_counts:
                res = run_case(mode, w, work_dir, tmp_work_dir, corpus_paths,
                               args.symlinks, args.rounds, args.output_kb)
                results.append(res)
                print(
                    f"{res['mode']:<15} {res['workers']:>7} {res['total_actions']:>8} "
                    f"{res['elapsed_s']:>10.3f} {res['actions_per_sec']:>9.2f} {res['ops_per_sec']:>10.1f}"
                )

        payload = {
            "benchmark": "fxfs_metadata_storm",
            "dir": args.dir,
            "tmp_dir": args.tmp_dir,
            "symlinks_per_action": args.symlinks,
            "rounds_per_worker": args.rounds,
            "output_kb": args.output_kb,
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
