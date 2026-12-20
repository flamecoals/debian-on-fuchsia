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
import math
import sys


BAZEL_HOST_ACTIONS = 11_000
BAZEL_PLAT_ACTIONS = 25_000
BAZEL_TOTAL_ACTIONS = BAZEL_HOST_ACTIONS + BAZEL_PLAT_ACTIONS
NINJA_NON_BAZEL_TARGETS = 25_000
LTO_WAVE_MULTIPLIER = 820.0
TIER1_MM_LOCK_HOURS = 9.6  # Saturated mm.state / PV_TLB_FLUSH contention penalty
FIXED_OVERHEAD_S = 15 * 60  # GN, assembly, packaging, tails

# Tier 2 calibrated physical additive model constants (hours), validated across
# v0.1.3-v0.1.6 (20.48h-35.72h) within <= 0.36h error:
#   T_hours = C_FXFS / r_fxfs_16 + C_TLB / r_tlb_16
#             + C_MM_LOCK * ln(1 + proc_p99_ms) + C_COMP / r_comp_mnt_16
TIER2_C_FXFS = 1000.0     # Deep-tree Fxfs Bazel storm (N=16, auto-detected mode)
TIER2_C_TLB = 186.0       # Multi-process mmap/munmap TLB shootdown (P=16)
TIER2_C_MM_LOCK = 3.55    # mm.state lock contention via /proc/<pid>/stat p99 (ms)
TIER2_C_COMP = 370.0      # /mnt parallel C compile throughput (-j 16)


def fmt_duration(seconds: float) -> str:
    seconds = max(0.0, seconds)
    h = int(seconds // 3600)
    m = int((seconds % 3600) // 60)
    s = int(seconds % 60)
    if h > 0:
        return f"{h}h {m:02d}m {s:02d}s ({seconds / 3600:.2f}h)"
    return f"{m}m {s:02d}s"


def extract_bazel_rate(entry: dict | None, prefer_wall: bool = False) -> float | None:
    if not entry:
        return None
    if prefer_wall:
        r = entry.get("actions_per_sec") or entry.get("exec_actions_per_sec")
    else:
        r = entry.get("exec_actions_per_sec") or entry.get("actions_per_sec")
    return float(r) if r and r > 0 else None


def estimate_tier1(data: dict, baseline: dict | None, baseline_hours: float) -> dict:
    host = data.get("bazel_host")
    plat = data.get("bazel_platform")
    ninja = data.get("ninja_slice")
    lto = data.get("lto_wave")

    r_host = extract_bazel_rate(host, prefer_wall=False)
    r_plat = extract_bazel_rate(plat, prefer_wall=True)
    r_ninja = float(ninja["targets_per_sec"]) if ninja and ninja.get("targets_per_sec", 0) > 0 else None
    t_lto = float(lto["elapsed_s"]) if lto and lto.get("elapsed_s", 0) > 0 else None
    lto_p99_ms = float(lto.get("proc_stat_p99_ms", 0.0)) if lto else None

    components = {}
    notes = []

    if r_host and r_plat:
        components["bazel_host_s"] = BAZEL_HOST_ACTIONS / r_host
        components["bazel_platform_s"] = BAZEL_PLAT_ACTIONS / r_plat
    elif r_host:
        components["bazel_total_s"] = BAZEL_TOTAL_ACTIONS / r_host
        notes.append("Only host Bazel slice measured; scaled to all 36,000 equivalent Bazel actions.")
    elif r_plat:
        components["bazel_total_s"] = BAZEL_TOTAL_ACTIONS / r_plat
        notes.append("Only platform Bazel slice measured; scaled to all 36,000 equivalent Bazel actions.")
    else:
        notes.append("No Bazel slice data found; cannot compute absolute Bazel estimate.")

    if r_ninja:
        components["ninja_s"] = NINJA_NON_BAZEL_TARGETS / r_ninja
    else:
        components["ninja_s"] = 2400.0
        notes.append("Ninja slice missing; using 40m placeholder.")

    if t_lto:
        components["lto_s"] = LTO_WAVE_MULTIPLIER * t_lto
    else:
        components["lto_s"] = 14.0 * 3600.0
        notes.append("LTO mini-wave missing; using 14h placeholder.")

    if lto_p99_ms is not None:
        sat = lto_p99_ms / (lto_p99_ms + 2.0) if lto_p99_ms > 0 else 0.0
        components["mm_lock_s"] = TIER1_MM_LOCK_HOURS * 3600.0 * sat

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

    # Calibrated physical additive model (works standalone without --baseline)
    tlb_rows = tlb.get("results", [])
    comp_rows = comp.get("results", [])

    fxfs_high = max(fxfs_rows, key=lambda r: r["workers"]) if fxfs_rows else None
    tlb_high = max(tlb_rows, key=lambda r: r["procs"]) if tlb_rows else None
    comp_mnt_rows = [r for r in comp_rows if r.get("target") == "mnt"]
    comp_high = max(comp_mnt_rows, key=lambda r: r["jobs"]) if comp_mnt_rows else None

    if fxfs_high and tlb_high and comp_high:
        r_fxfs = float(fxfs_high["actions_per_sec"])
        r_tlb = float(tlb_high["unmaps_per_sec"])
        p99_ms = float(tlb_high["proc_p99_ms"])
        r_comp = float(comp_high["files_per_sec"])

        t_fxfs_h = TIER2_C_FXFS / r_fxfs if r_fxfs > 0 else 0.0
        t_tlb_h = TIER2_C_TLB / r_tlb if r_tlb > 0 else 0.0
        t_lock_h = TIER2_C_MM_LOCK * math.log1p(max(0.0, p99_ms))
        t_comp_h = TIER2_C_COMP / r_comp if r_comp > 0 else 0.0
        total_h = t_fxfs_h + t_tlb_h + t_lock_h + t_comp_h

        print("\n=== Tier 2 Build-Time Estimate (Calibrated Physical Model) ===")
        print(f"  Fxfs Bazel storm ({fxfs_high['mode']}, N={fxfs_high['workers']}): {fmt_duration(t_fxfs_h * 3600)}")
        print(f"  TLB shootdown    (P={tlb_high['procs']}): {fmt_duration(t_tlb_h * 3600)}")
        print(f"  mm.state /proc   (p99={p99_ms:.3f}ms): {fmt_duration(t_lock_h * 3600)}")
        print(f"  /mnt C compile   (-j {comp_high['jobs']}): {fmt_duration(t_comp_h * 3600)}")
        print(f"  ESTIMATED TOTAL  : {fmt_duration(total_h * 3600)}")

        out["absolute_components_hours"] = {
            "fxfs_bazel_h": round(t_fxfs_h, 3),
            "tlb_shootdown_h": round(t_tlb_h, 3),
            "mm_lock_h": round(t_lock_h, 3),
            "mnt_compile_h": round(t_comp_h, 3),
        }
        out["estimated_total_hours"] = round(total_h, 2)
        out["estimated_total_s"] = round(total_h * 3600, 1)

    if baseline:
        # Compare calibrated estimates against baseline if both have full data
        b_fxfs_rows = baseline.get("fxfs_metadata_storm", {}).get("results", [])
        b_tlb_rows = baseline.get("tlb_mmap_stress", {}).get("results", [])
        b_comp_rows = [r for r in baseline.get("compile_ratio", {}).get("results", []) if r.get("target") == "mnt"]

        b_fx = max(b_fxfs_rows, key=lambda r: r["workers"]) if b_fxfs_rows else None
        b_tlb = max(b_tlb_rows, key=lambda r: r["procs"]) if b_tlb_rows else None
        b_cmp = max(b_comp_rows, key=lambda r: r["jobs"]) if b_comp_rows else None

        if fxfs_high and tlb_high and comp_high and b_fx and b_tlb and b_cmp:
            b_est_h = (
                TIER2_C_FXFS / float(b_fx["actions_per_sec"])
                + TIER2_C_TLB / float(b_tlb["unmaps_per_sec"])
                + TIER2_C_MM_LOCK * math.log1p(max(0.0, float(b_tlb["proc_p99_ms"])))
                + TIER2_C_COMP / float(b_cmp["files_per_sec"])
            )
            ratio = out["estimated_total_hours"] / b_est_h if b_est_h > 0 else 1.0
            proj_s = baseline_hours * 3600.0 * ratio
            print("\n=== Tier 2 Projected Build Time (vs Baseline) ===")
            print(f"  Baseline            : {baseline_hours:.2f}h")
            print(f"  Model ratio         : {ratio:.3f}x ({1.0/ratio:.2f}x speedup)")
            print(f"  PROJECTED TOTAL     : {fmt_duration(proj_s)}")
            out["relative_ratio"] = round(ratio, 4)
            out["projected_total_s"] = round(proj_s, 1)
            out["projected_total_hours"] = round(proj_s / 3600.0, 2)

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
