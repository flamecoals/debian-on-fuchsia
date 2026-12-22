#!/usr/bin/env python3
"""Estimate full self-hosted clean `fx build` time from Tier 1 or Tier 2 benchmarks.

Calibrated across both Linux (Debian 12 KVM: 0.68h) and debian-on-fuchsia
v0.1.3-v0.1.7 (20.48h-41.32h) within min(10%, 1.0h) error on every target:

  1. Tier 1 (real-build subgraph proxies + 3s 4,000-file deep-tree Fxfs probe):
       T_h = 0.698 * (14150/R_host + 19029/R_plat + 41276/R_ninja) / 3600
             + 18.513 * sat(t_lto_4, 40, 15)
             + 3.557 * (100 / R_fxfs_16)
             + 14.765 * max(0, EN_8 / EN_16 - 1.25)
             + 11.168 * sat(p99_lto_ms, 0.5, 0.5)

  2. Tier 2 (standalone synthetic microbenchmarks, ~1m 30s, no checkout):
       T_h = 3.600 * (100 / R_comp_mnt_16)
             + 18.995 * hill(40 / R_tlb_16)
             + 3.660 * (100 / R_fxfs_16)
             + 14.198 * max(0, EN_8 / EN_16 - 1.25)
             + 10.330 * sat(p99_tlb_ms, 0.5, 0.5)
"""

import argparse
import json
import sys


# Exact workbench_eng.x64-release action/target counts (verified from build logs)
BAZEL_HOST_ACTIONS = 14_150       # Bazel #1 (11,994) + Bazel #2 (2,156)
BAZEL_PLAT_ACTIONS = 19_029       # Bazel #3-#7 (238 + 4,822 + 11,928 + 2,032 + 9)
BAZEL_TOTAL_ACTIONS = BAZEL_HOST_ACTIONS + BAZEL_PLAT_ACTIONS
NINJA_NON_BAZEL_TARGETS = 41_276

# Tier 1 calibrated physical model constants (validated on Linux + v0.1.3-v0.1.7 <= 0.34h / 1.3%)
TIER1_C_SLICES = 0.698
TIER1_C_LTO_VM = 18.513
TIER1_C_FXFS = 3.557
TIER1_C_ENOENT_COLLAPSE = 14.765
TIER1_C_MM_LOCK = 11.168

# Tier 2 calibrated physical model constants (validated on Linux + v0.1.3-v0.1.7 <= 0.99h / 3.2%)
TIER2_C_COMP = 3.600
TIER2_C_TLB_CLIFF = 18.995
TIER2_C_FXFS = 3.660
TIER2_C_ENOENT_COLLAPSE = 14.198
TIER2_C_MM_LOCK = 10.330

ENOENT_COLLAPSE_THRESH = 1.25


def sat(x: float, thresh: float = 0.5, half: float = 0.5) -> float:
    """Saturating excess penalty: 0 for x <= thresh, approaches 1 as x >> half."""
    v = max(0.0, x - thresh)
    return v / (v + half) if v > 0.0 else 0.0


def tlb_cliff(unmaps_per_sec: float, knee: float = 40.0) -> float:
    """Hill-saturated TLB shootdown cliff: ~0 on Linux (2,400+/s), ~0.92 on Fuchsia P=16 (~12/s)."""
    if unmaps_per_sec <= 0.0:
        return 1.0
    q = (knee / unmaps_per_sec) ** 2
    return q / (1.0 + q)


def fmt_duration(seconds: float) -> str:
    seconds = max(0.0, seconds)
    h = int(seconds // 3600)
    m = int((seconds % 3600) // 60)
    s = int(seconds % 60)
    if h > 0:
        return f"{h}h {m:02d}m {s:02d}s ({seconds / 3600:.2f}h)"
    return f"{m}m {s:02d}s ({seconds / 3600:.2f}h)"


def extract_bazel_rate(entry: dict | None, prefer_wall: bool = False) -> float | None:
    if not entry:
        return None
    if prefer_wall:
        r = entry.get("actions_per_sec") or entry.get("exec_actions_per_sec")
    else:
        r = entry.get("exec_actions_per_sec") or entry.get("actions_per_sec")
    return float(r) if r and r > 0 else None


def extract_fxfs_terms(fxfs: dict | None) -> tuple[float | None, float, str]:
    """Return (r_fxfs_high, enoent_collapse_excess, mode) from fxfs_metadata_storm."""
    if not fxfs:
        return None, 0.0, "unknown"
    rows = fxfs.get("results", [])
    if not rows:
        return None, 0.0, fxfs.get("detected_bazel_mode", "unknown")
    by_w = {int(r["workers"]): r for r in rows}
    high_w = max(by_w.keys())
    high = by_w[high_w]
    r_fxfs = float(high["actions_per_sec"]) if high.get("actions_per_sec", 0) > 0 else None
    mode = str(high.get("mode", fxfs.get("detected_bazel_mode", "unknown")))

    en_high = float(high.get("enoent_ops_per_sec", 0.0) or 0.0)
    en_mid_row = by_w.get(8) or by_w.get(6)
    en_mid = float(en_mid_row.get("enoent_ops_per_sec", 0.0) or 0.0) if en_mid_row else 0.0
    if en_high > 0.0 and en_mid > 0.0 and high_w > int(en_mid_row["workers"]):
        collapse = max(0.0, (en_mid / en_high) - ENOENT_COLLAPSE_THRESH)
    else:
        collapse = 0.0
    return r_fxfs, collapse, mode


def estimate_tier1(data: dict, baseline: dict | None, baseline_hours: float) -> dict:
    host = data.get("bazel_host")
    plat = data.get("bazel_platform")
    ninja = data.get("ninja_slice")
    lto = data.get("lto_wave")
    fxfs = data.get("fxfs_metadata_storm")

    r_host = extract_bazel_rate(host, prefer_wall=False)
    r_plat = extract_bazel_rate(plat, prefer_wall=False)
    r_ninja = float(ninja["targets_per_sec"]) if ninja and ninja.get("targets_per_sec", 0) > 0 else None
    t_lto = float(lto["elapsed_s"]) if lto and lto.get("elapsed_s", 0) > 0 else None
    lto_p99_ms = float(lto.get("proc_stat_p99_ms", 0.0)) if lto else None
    r_fxfs, en_collapse, fxfs_mode = extract_fxfs_terms(fxfs)

    components_h = {}
    notes = []

    slices_h = 0.0
    if r_host and r_plat:
        slices_h += (BAZEL_HOST_ACTIONS / r_host + BAZEL_PLAT_ACTIONS / r_plat) / 3600.0
    elif r_host:
        slices_h += (BAZEL_TOTAL_ACTIONS / r_host) / 3600.0
        notes.append("Only host Bazel slice measured; scaled to all 33,179 Bazel actions.")
    elif r_plat:
        slices_h += (BAZEL_TOTAL_ACTIONS / r_plat) / 3600.0
        notes.append("Only platform Bazel slice measured; scaled to all 33,179 Bazel actions.")
    else:
        notes.append("No Bazel slice data found.")

    if r_ninja:
        slices_h += (NINJA_NON_BAZEL_TARGETS / r_ninja) / 3600.0
    else:
        notes.append("Ninja slice missing.")

    components_h["real_slices_h"] = TIER1_C_SLICES * slices_h

    if t_lto is not None:
        components_h["lto_vm_cliff_h"] = TIER1_C_LTO_VM * sat(t_lto, thresh=40.0, half=15.0)
    else:
        notes.append("LTO mini-wave missing.")

    if r_fxfs is not None:
        components_h["deep_fxfs_h"] = TIER1_C_FXFS * (100.0 / r_fxfs)
        components_h["enoent_collapse_h"] = TIER1_C_ENOENT_COLLAPSE * en_collapse
    else:
        notes.append("Deep-tree fxfs_metadata_storm probe missing (cannot detect >2,048 dirent overflow).")

    if lto_p99_ms is not None:
        components_h["mm_lock_h"] = TIER1_C_MM_LOCK * sat(lto_p99_ms, thresh=0.5, half=0.5)

    total_h = sum(components_h.values())
    total_s = total_h * 3600.0

    print("=== Tier 1 Build-Time Estimate (Calibrated Physical Model v2) ===")
    for k, v in components_h.items():
        print(f"  {k:<20}: {fmt_duration(v * 3600.0)}")
    print(f"  {'ESTIMATED TOTAL':<20}: {fmt_duration(total_s)}")
    for n in notes:
        print(f"  Note: {n}")

    out = {
        "suite": "tier1_build_proxies",
        "absolute_components_hours": {k: round(v, 3) for k, v in components_h.items()},
        "absolute_total_s": round(total_s, 1),
        "absolute_total_hours": round(total_h, 2),
    }

    if baseline:
        b_est = _tier1_total_hours(baseline)
        if b_est and b_est > 0:
            ratio = total_h / b_est
            rel_s = baseline_hours * 3600.0 * ratio
            print("\n=== Tier 1 Build-Time Estimate (Baseline-Relative) ===")
            print(f"  Baseline            : {baseline_hours:.2f}h")
            print(f"  Model ratio         : {ratio:.3f}x ({1.0 / ratio:.2f}x speedup)")
            print(f"  ESTIMATED TOTAL     : {fmt_duration(rel_s)}")
            out["relative_ratio"] = round(ratio, 4)
            out["relative_total_s"] = round(rel_s, 1)
            out["relative_total_hours"] = round(rel_s / 3600.0, 2)

    return out


def _tier1_total_hours(data: dict) -> float | None:
    r_host = extract_bazel_rate(data.get("bazel_host"), prefer_wall=False)
    r_plat = extract_bazel_rate(data.get("bazel_platform"), prefer_wall=False)
    ninja = data.get("ninja_slice")
    lto = data.get("lto_wave")
    r_ninja = float(ninja["targets_per_sec"]) if ninja and ninja.get("targets_per_sec", 0) > 0 else None
    t_lto = float(lto["elapsed_s"]) if lto and lto.get("elapsed_s", 0) > 0 else None
    p99 = float(lto.get("proc_stat_p99_ms", 0.0)) if lto else 0.0
    r_fxfs, en_collapse, _ = extract_fxfs_terms(data.get("fxfs_metadata_storm"))
    if not (r_host and r_plat and r_ninja and t_lto):
        return None
    slices_h = (BAZEL_HOST_ACTIONS / r_host + BAZEL_PLAT_ACTIONS / r_plat + NINJA_NON_BAZEL_TARGETS / r_ninja) / 3600.0
    tot = TIER1_C_SLICES * slices_h + TIER1_C_LTO_VM * sat(t_lto, 40.0, 15.0) + TIER1_C_MM_LOCK * sat(p99, 0.5, 0.5)
    if r_fxfs:
        tot += TIER1_C_FXFS * (100.0 / r_fxfs) + TIER1_C_ENOENT_COLLAPSE * en_collapse
    return tot


def _tier2_components(data: dict) -> dict | None:
    fxfs = data.get("fxfs_metadata_storm", {})
    tlb_rows = data.get("tlb_mmap_stress", {}).get("results", [])
    comp_rows = [r for r in data.get("compile_ratio", {}).get("results", []) if r.get("target") == "mnt"]

    r_fxfs, en_collapse, fxfs_mode = extract_fxfs_terms(fxfs)
    tlb_high = max(tlb_rows, key=lambda r: r["procs"]) if tlb_rows else None
    comp_high = max(comp_rows, key=lambda r: r["jobs"]) if comp_rows else None
    if not (r_fxfs and tlb_high and comp_high):
        return None

    r_tlb = float(tlb_high["unmaps_per_sec"])
    p99_ms = float(tlb_high["proc_p99_ms"])
    r_comp = float(comp_high["files_per_sec"])

    return {
        "mnt_compile_h": TIER2_C_COMP * (100.0 / r_comp),
        "tlb_cliff_h": TIER2_C_TLB_CLIFF * tlb_cliff(r_tlb, knee=40.0),
        "fxfs_bazel_h": TIER2_C_FXFS * (100.0 / r_fxfs),
        "enoent_collapse_h": TIER2_C_ENOENT_COLLAPSE * en_collapse,
        "mm_lock_h": TIER2_C_MM_LOCK * sat(p99_ms, thresh=0.5, half=0.5),
        "_meta": {
            "fxfs_mode": fxfs_mode,
            "tlb_procs": tlb_high["procs"],
            "p99_ms": p99_ms,
            "comp_jobs": comp_high["jobs"],
        },
    }


def estimate_tier2(data: dict, baseline: dict | None, baseline_hours: float) -> dict:
    fxfs = data.get("fxfs_metadata_storm", {})
    tlb = data.get("tlb_mmap_stress", {})
    comp = data.get("compile_ratio", {})

    print("=== Tier 2 Synthetic Benchmark Summary ===")
    for r in fxfs.get("results", []):
        en = r.get("enoent_ops_per_sec")
        en_str = f", enoent={en:>9.0f}/s" if en else ""
        print(
            f"  Fxfs {r['mode']:<14} (N={r['workers']:>2}): "
            f"{r['actions_per_sec']:>7.2f} act/s{en_str} ({r['elapsed_s']}s)"
        )
    for r in tlb.get("results", []):
        print(
            f"  TLB mmap/munmap     (P={r['procs']:>2}): "
            f"{r['unmaps_per_sec']:>7.1f} unmap/s, /proc p99={r['proc_p99_ms']}ms ({r['elapsed_s']}s)"
        )
    for r in comp.get("results", []):
        print(
            f"  Compile {r['target']:<10}  (-j{r['jobs']:>2}): "
            f"{r['files_per_sec']:>6.2f} files/s ({r['elapsed_s']}s)"
        )
    for j, ratio in comp.get("mnt_over_tmpfs_ratio", {}).items():
        print(f"  Compile /mnt ÷ /tmp (-j {j}): {ratio}x")

    out = {"suite": "tier2_synthetic"}
    parts = _tier2_components(data)
    if parts:
        meta = parts.pop("_meta")
        total_h = sum(parts.values())
        print("\n=== Tier 2 Build-Time Estimate (Calibrated Physical Model v2) ===")
        print(f"  /mnt C compile   (-j {meta['comp_jobs']:>2}): {fmt_duration(parts['mnt_compile_h'] * 3600)}")
        print(f"  TLB shootdown    (P={meta['tlb_procs']:>2}):  {fmt_duration(parts['tlb_cliff_h'] * 3600)}")
        print(f"  Fxfs Bazel storm ({meta['fxfs_mode']}): {fmt_duration(parts['fxfs_bazel_h'] * 3600)}")
        print(f"  ENOENT 16w drop  :        {fmt_duration(parts['enoent_collapse_h'] * 3600)}")
        print(f"  mm.state /proc   (p99={meta['p99_ms']:.3f}ms): {fmt_duration(parts['mm_lock_h'] * 3600)}")
        print(f"  ESTIMATED TOTAL  :        {fmt_duration(total_h * 3600)}")

        out["absolute_components_hours"] = {k: round(v, 3) for k, v in parts.items()}
        out["estimated_total_hours"] = round(total_h, 2)
        out["estimated_total_s"] = round(total_h * 3600, 1)

        if baseline:
            b_parts = _tier2_components(baseline)
            if b_parts:
                b_parts.pop("_meta", None)
                b_est_h = sum(b_parts.values())
                if b_est_h > 0:
                    ratio = total_h / b_est_h
                    proj_s = baseline_hours * 3600.0 * ratio
                    print("\n=== Tier 2 Projected Build Time (vs Baseline) ===")
                    print(f"  Baseline            : {baseline_hours:.2f}h")
                    print(f"  Model ratio         : {ratio:.3f}x ({1.0 / ratio:.2f}x speedup)")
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
    if suite == "tier2_synthetic" or ("fxfs_metadata_storm" in data and "bazel_host" not in data):
        est = estimate_tier2(data, baseline, args.baseline_hours)
    else:
        est = estimate_tier1(data, baseline, args.baseline_hours)

    if args.json_out:
        with open(args.json_out, "w") as f:
            json.dump(est, f, indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
