#!/usr/bin/env python3
"""Estimate full self-hosted clean `fx build` time from Tier 1 or Tier 2 benchmarks.

Supports:
  1. Absolute estimation from Tier 1 real-build proxy JSON (produced by
     run-build-proxies.sh) using workbench_eng.x64-release action counts:
       T_build = 12,000 / R_bazel_host + 31,000 / R_bazel_plat
                 + 25,000 / R_ninja + 4 * t_lto_4 + 15 min
  2. Baseline-relative scaling when --baseline <baseline.json> is provided
     (works for both Tier 1 build-proxy JSON and Tier 2 synthetic JSON).
"""

import argparse
import json
import sys


BAZEL_HOST_ACTIONS = 12_000
BAZEL_PLAT_ACTIONS = 31_000
BAZEL_TOTAL_ACTIONS = BAZEL_HOST_ACTIONS + BAZEL_PLAT_ACTIONS
NINJA_NON_BAZEL_TARGETS = 25_000
LTO_WAVE_MULTIPLIER = 4.0
FIXED_OVERHEAD_S = 15 * 60  # GN, assembly, packaging, tails


def fmt_duration(seconds: float) -> str:
    seconds = max(0.0, seconds)
    h = int(seconds // 3600)
    m = int((seconds % 3600) // 60)
    s = int(seconds % 60)
    if h > 0:
        return f"{h}h {m:02d}m {s:02d}s ({seconds / 3600:.2f}h)"
    return f"{m}m {s:02d}s"


def extract_bazel_rate(entry: dict | None) -> float | None:
    if not entry:
        return None
    # Prefer exec_actions_per_sec when available and non-zero, else actions_per_sec
    r = entry.get("exec_actions_per_sec") or entry.get("actions_per_sec")
    return float(r) if r and r > 0 else None


def estimate_tier1(data: dict, baseline: dict | None, baseline_hours: float) -> dict:
    host = data.get("bazel_host")
    plat = data.get("bazel_platform")
    ninja = data.get("ninja_slice")
    lto = data.get("lto_wave")

    r_host = extract_bazel_rate(host)
    r_plat = extract_bazel_rate(plat)
    r_ninja = float(ninja["targets_per_sec"]) if ninja and ninja.get("targets_per_sec", 0) > 0 else None
    t_lto = float(lto["elapsed_s"]) if lto and lto.get("elapsed_s", 0) > 0 else None

    components = {}
    notes = []

    if r_host and r_plat:
        components["bazel_host_s"] = BAZEL_HOST_ACTIONS / r_host
        components["bazel_platform_s"] = BAZEL_PLAT_ACTIONS / r_plat
    elif r_host:
        components["bazel_total_s"] = BAZEL_TOTAL_ACTIONS / r_host
        notes.append("Only host Bazel slice measured; scaled to all 43,000 Bazel actions.")
    elif r_plat:
        components["bazel_total_s"] = BAZEL_TOTAL_ACTIONS / r_plat
        notes.append("Only platform Bazel slice measured; scaled to all 43,000 Bazel actions.")
    else:
        notes.append("No Bazel slice data found; cannot compute absolute Bazel estimate.")

    if r_ninja:
        components["ninja_s"] = NINJA_NON_BAZEL_TARGETS / r_ninja
    else:
        components["ninja_s"] = 5400.0
        notes.append("Ninja slice missing; using 1.5h placeholder.")

    if t_lto:
        components["lto_s"] = LTO_WAVE_MULTIPLIER * t_lto
    else:
        components["lto_s"] = 1200.0
        notes.append("LTO mini-wave missing; using 20m placeholder.")

    components["fixed_s"] = FIXED_OVERHEAD_S
    total_abs_s = sum(components.values())

    print("=== Tier 1 Build-Time Estimate (Absolute Model) ===")
    for k, v in components.items():
        print(f"  {k:<18}: {fmt_duration(v)}")
    print(f"  {'ESTIMATED TOTAL':<18}: {fmt_duration(total_abs_s)}")
    for n in notes:
        print(f"  Note: {n}")

    out = {
        "suite": "tier1_build_proxies",
        "absolute_components_s": {k: round(v, 1) for k, v in components.items()},
        "absolute_total_s": round(total_abs_s, 1),
        "absolute_total_hours": round(total_abs_s / 3600.0, 2),
    }

    if baseline:
        b_host = extract_bazel_rate(baseline.get("bazel_host"))
        b_plat = extract_bazel_rate(baseline.get("bazel_platform"))
        b_ninja = baseline.get("ninja_slice", {}).get("targets_per_sec")
        b_lto = baseline.get("lto_wave", {}).get("elapsed_s")

        ratios = []
        weights = []

        # Time ratio = baseline_rate / new_rate (< 1.0 means faster)
        if r_host and b_host and r_plat and b_plat:
            ratios.append(b_host / r_host)
            weights.append(0.24)
            ratios.append(b_plat / r_plat)
            weights.append(0.63)
        elif r_host and b_host:
            ratios.append(b_host / r_host)
            weights.append(0.87)
        elif r_plat and b_plat:
            ratios.append(b_plat / r_plat)
            weights.append(0.87)

        if r_ninja and b_ninja:
            ratios.append(float(b_ninja) / r_ninja)
            weights.append(0.08)
        if t_lto and b_lto:
            ratios.append(t_lto / float(b_lto))
            weights.append(0.05)

        if weights:
            w_sum = sum(weights)
            combined_ratio = sum(r * w for r, w in zip(ratios, weights)) / w_sum
            rel_s = baseline_hours * 3600.0 * combined_ratio
            print("\n=== Tier 1 Build-Time Estimate (Baseline-Relative) ===")
            print(f"  Baseline          : {baseline_hours:.2f}h")
            print(f"  Weighted ratio    : {combined_ratio:.3f}x ({1.0/combined_ratio:.2f}x speedup)")
            print(f"  ESTIMATED TOTAL   : {fmt_duration(rel_s)}")
            out["relative_ratio"] = round(combined_ratio, 4)
            out["relative_total_s"] = round(rel_s, 1)
            out["relative_total_hours"] = round(rel_s / 3600.0, 2)

    return out


def _pick_metric(rows: list[dict], match: dict, field: str) -> float | None:
    for r in rows:
        if all(r.get(k) == v for k, v in match.items()):
            val = r.get(field)
            return float(val) if val is not None else None
    return None


def estimate_tier2(data: dict, baseline: dict | None, baseline_hours: float) -> dict:
    fxfs = data.get("fxfs_metadata_storm", {})
    tlb = data.get("tlb_mmap_stress", {})
    comp = data.get("compile_ratio", {})

    print("=== Tier 2 Synthetic Benchmark Summary ===")
    fxfs_rows = fxfs.get("results", [])
    for r in fxfs_rows:
        print(
            f"  Fxfs {r['mode']:<13} (N={r['workers']:>2}): "
            f"{r['actions_per_sec']:>6.2f} act/s, {r['ops_per_sec']:>8.1f} ops/s ({r['elapsed_s']}s)"
        )
    for r in tlb.get("results", []):
        print(
            f"  TLB mmap/munmap    (P={r['procs']:>2}): "
            f"{r['unmaps_per_sec']:>7.1f} unmap/s, /proc p99={r['proc_p99_ms']}ms ({r['elapsed_s']}s)"
        )
    for r in comp.get("results", []):
        print(
            f"  Compile {r['target']:<10} (-j{r['jobs']:>2}): "
            f"{r['files_per_sec']:>6.2f} files/s ({r['elapsed_s']}s)"
        )
    for j, ratio in comp.get("mnt_over_tmpfs_ratio", {}).items():
        print(f"  Compile /mnt ÷ /tmp (-j {j}): {ratio}x")

    out = {"suite": "tier2_synthetic"}

    if baseline:
        # Compare key high-concurrency metrics against baseline (ratio < 1.0 = faster)
        b_fxfs_rows = baseline.get("fxfs_metadata_storm", {}).get("results", [])
        b_tlb_rows = baseline.get("tlb_mmap_stress", {}).get("results", [])
        b_comp_rows = baseline.get("compile_ratio", {}).get("results", [])

        parts = []
        # Pick highest worker count present in both
        for mode, weight in [("local", 0.35), ("tmpfs_sandbox", 0.35)]:
            new_w = sorted({r["workers"] for r in fxfs_rows if r.get("mode") == mode})
            base_w = sorted({r["workers"] for r in b_fxfs_rows if r.get("mode") == mode})
            common = sorted(set(new_w) & set(base_w))
            if common:
                w = common[-1]
                nv = _pick_metric(fxfs_rows, {"mode": mode, "workers": w}, "actions_per_sec")
                bv = _pick_metric(b_fxfs_rows, {"mode": mode, "workers": w}, "actions_per_sec")
                if nv and bv and nv > 0:
                    parts.append((f"fxfs_{mode}_N{w}", bv / nv, weight))

        new_p = sorted({r["procs"] for r in tlb.get("results", [])})
        base_p = sorted({r["procs"] for r in b_tlb_rows})
        common_p = sorted(set(new_p) & set(base_p))
        if common_p:
            p = common_p[-1]
            nv = _pick_metric(tlb.get("results", []), {"procs": p}, "unmaps_per_sec")
            bv = _pick_metric(b_tlb_rows, {"procs": p}, "unmaps_per_sec")
            if nv and bv and nv > 0:
                parts.append((f"tlb_P{p}", bv / nv, 0.15))

        new_j = sorted({r["jobs"] for r in comp.get("results", []) if r.get("target") == "mnt"})
        base_j = sorted({r["jobs"] for r in b_comp_rows if r.get("target") == "mnt"})
        common_j = sorted(set(new_j) & set(base_j))
        if common_j:
            j = common_j[-1]
            nv = _pick_metric(comp.get("results", []), {"target": "mnt", "jobs": j}, "files_per_sec")
            bv = _pick_metric(b_comp_rows, {"target": "mnt", "jobs": j}, "files_per_sec")
            if nv and bv and nv > 0:
                parts.append((f"compile_mnt_j{j}", bv / nv, 0.15))

        if parts:
            w_sum = sum(w for _, _, w in parts)
            combined = sum(r * w for _, r, w in parts) / w_sum
            est_s = baseline_hours * 3600.0 * combined
            print("\n=== Tier 2 Projected Build Time (vs Baseline) ===")
            for name, r, w in parts:
                print(f"  {name:<20}: {r:.3f}x time ({1.0/r:.2f}x speedup, weight={w:.2f})")
            print(f"  Baseline            : {baseline_hours:.2f}h")
            print(f"  Weighted time ratio : {combined:.3f}x ({1.0/combined:.2f}x speedup)")
            print(f"  PROJECTED TOTAL     : {fmt_duration(est_s)}")
            out["relative_ratio"] = round(combined, 4)
            out["projected_total_s"] = round(est_s, 1)
            out["projected_total_hours"] = round(est_s / 3600.0, 2)
    else:
        print("\nTip: pass --baseline <baseline-synthetic.json> --baseline-hours 31.11 to project full fx build time.")

    return out


def main() -> int:
    parser = argparse.ArgumentParser(description="Estimate full clean fx build time from proxy benchmarks")
    parser.add_argument("results_json", help="Path to results JSON from run-build-proxies.sh or run-synthetic.sh")
    parser.add_argument("--baseline", default="", help="Optional baseline JSON for relative scaling")
    parser.add_argument("--baseline-hours", type=float, default=31.11,
                        help="Known full build hours for --baseline (default: 31.11 for v0.1.6)")
    parser.add_argument("--json-out", default="", help="Optional path to save estimate JSON")
    args = parser.parse_args()

    with open(args.results_json) as f:
        data = json.load(f)
    baseline = None
    if args.baseline:
        with open(args.baseline) as f:
            baseline = json.load(f)

    suite = data.get("suite", "")
    if suite == "tier2_synthetic" or "fxfs_metadata_storm" in data:
        est = estimate_tier2(data, baseline, args.baseline_hours)
    else:
        est = estimate_tier1(data, baseline, args.baseline_hours)

    if args.json_out:
        with open(args.json_out, "w") as f:
            json.dump(est, f, indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
