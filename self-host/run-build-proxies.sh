#!/usr/bin/env bash
# Runs Tier 1 real-build subgraph proxy benchmarks against a Fuchsia checkout,
# combines results into JSON, and estimates full clean `fx build` time.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FUCHSIA_DIR="${FUCHSIA_DIR:-/mnt/fuchsia}"
JOBS=16
BAZEL_JOBS="auto"
MAX_ACTIONS=2000
MAX_SECONDS=180
BAZEL_HOST_TARGET="//tools/symbolizer:symbolizer"
BAZEL_PLAT_TARGET="//build/bazel/examples/hello_fuchsia_cpp:pkg"
NINJA_TARGET="host_x64/fidlc"
LTO_TARGETS="lowpan_ot_driver,setui_service,iquery,grand_swd_binary"
SKIP_LTO=0
SKIP_INCREMENTAL=0
OUT_JSON=""
BASELINE_JSON=""
BASELINE_HOURS="31.11"

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]
  --fuchsia-dir DIR        Fuchsia checkout root (default: $FUCHSIA_DIR)
  --jobs N                 Concurrency -j for Bazel/Ninja slices (default: $JOBS)
  --max-actions N          Max cold Bazel actions per slice (default: $MAX_ACTIONS)
  --max-seconds S          Hard time cap per Bazel slice (default: $MAX_SECONDS)
  --bazel-host-target L    Host Bazel target (default: $BAZEL_HOST_TARGET)
  --bazel-plat-target L    Platform Bazel target (default: $BAZEL_PLAT_TARGET)
  --ninja-target T         Ninja target to clean & rebuild (default: $NINJA_TARGET)
  --lto-targets CSV        4 release rustc_binary targets (default: $LTO_TARGETS)
  --skip-lto               Skip fat-LTO mini-wave (e.g. if tree not yet built once)
  --skip-incremental       Skip warm incremental product_bundle_eng.x64 step
  --out PATH               Combined JSON output path (default: /tmp/build-proxies-<ts>.json)
  --baseline PATH          Baseline Tier 1 JSON for relative scaling
  --baseline-hours H       Baseline full fx build hours (default: $BASELINE_HOURS)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fuchsia-dir)       FUCHSIA_DIR="$2"; shift 2 ;;
    --jobs)              JOBS="$2"; shift 2 ;;
    --bazel-jobs)        BAZEL_JOBS="$2"; shift 2 ;;
    --max-actions)       MAX_ACTIONS="$2"; shift 2 ;;
    --max-seconds)       MAX_SECONDS="$2"; shift 2 ;;
    --bazel-host-target) BAZEL_HOST_TARGET="$2"; shift 2 ;;
    --bazel-plat-target) BAZEL_PLAT_TARGET="$2"; shift 2 ;;
    --ninja-target)      NINJA_TARGET="$2"; shift 2 ;;
    --lto-targets)       LTO_TARGETS="$2"; shift 2 ;;
    --skip-lto)          SKIP_LTO=1; shift ;;
    --skip-incremental)  SKIP_INCREMENTAL=1; shift ;;
    --out)               OUT_JSON="$2"; shift 2 ;;
    --baseline)          BASELINE_JSON="$2"; shift 2 ;;
    --baseline-hours)    BASELINE_HOURS="$2"; shift 2 ;;
    -h|--help)           usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

if [[ -z "$OUT_JSON" ]]; then
  OUT_JSON="/tmp/build-proxies-j${JOBS}-$(date +%Y%m%d-%H%M%S).json"
fi

# Run in dependency-safe order so cleaning a tool target (like fidlc) does not
# invalidate incremental Bazel or the fat-LTO mini-wave.

# 1. Warm incremental product_bundle_eng.x64 Bazel step
if [[ "$SKIP_INCREMENTAL" -eq 0 && -f "$FUCHSIA_DIR/local/debian_x64.tar" ]]; then
  "$HERE/bench_incremental_bazel.sh" \
    --fuchsia-dir "$FUCHSIA_DIR" \
    --runs 1 \
    --json "$STAGE_DIR/incremental_bazel.json"
  echo ""
fi

# 2. Fat-LTO rustc_binary mini-wave (cleans only 4 leaf binaries)
if [[ "$SKIP_LTO" -eq 0 ]]; then
  "$HERE/bench_lto_wave.sh" \
    --fuchsia-dir "$FUCHSIA_DIR" \
    --targets "$LTO_TARGETS" \
    --jobs "$JOBS" \
    --json "$STAGE_DIR/lto_wave.json"
  echo ""
fi

# 3. Clean Ninja C++/FIDL slice (runs after LTO & incremental Bazel)
"$HERE/bench_ninja_slice.sh" \
  --fuchsia-dir "$FUCHSIA_DIR" \
  --target "$NINJA_TARGET" \
  --jobs "$JOBS" \
  --json "$STAGE_DIR/ninja_slice.json"

echo ""

# 4a. Cold Bazel host-tools slice (isolated --output_base)
"$HERE/bench_bazel_slice.sh" \
  --fuchsia-dir "$FUCHSIA_DIR" \
  --mode host \
  --target "$BAZEL_HOST_TARGET" \
  --jobs "$BAZEL_JOBS" \
  --max-actions "$MAX_ACTIONS" \
  --max-seconds "$MAX_SECONDS" \
  --json "$STAGE_DIR/bazel_host.json"

echo ""

# 4b. Cold Bazel platform/product slice (isolated --output_base)
"$HERE/bench_bazel_slice.sh" \
  --fuchsia-dir "$FUCHSIA_DIR" \
  --mode platform \
  --target "$BAZEL_PLAT_TARGET" \
  --jobs "$BAZEL_JOBS" \
  --max-actions "$MAX_ACTIONS" \
  --max-seconds "$MAX_SECONDS" \
  --json "$STAGE_DIR/bazel_platform.json"

# 5. Deep-tree Fxfs metadata & ENOENT probe (4,000 files, ~3s; catches >2,048 dirent cache overflow)
FXFS_PROBE_DIR="$(dirname "$FUCHSIA_DIR")/bench-selfhost-t1/fxfs"
if mkdir -p "$FXFS_PROBE_DIR" 2>/dev/null; then
  python3 "$HERE/bench_fxfs_metadata.py" \
    --dir "$FXFS_PROBE_DIR" \
    --tmp-dir "/tmp/bench-selfhost-t1/fxfs-tmp" \
    --workers "8,16" \
    --symlinks 40 \
    --rounds 4 \
    --json "$STAGE_DIR/fxfs_metadata_storm.json"
  rm -rf "$(dirname "$FXFS_PROBE_DIR")" "/tmp/bench-selfhost-t1"
  echo ""
fi

# Combine into a single JSON
python3 - "$STAGE_DIR" "$OUT_JSON" "$JOBS" <<'PY'
import json, os, platform, sys, time

stage_dir, out_json, jobs_s = sys.argv[1:4]
combined = {
    "suite": "tier1_build_proxies",
    "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "jobs": int(jobs_s),
    "uname": platform.uname()._asdict(),
}
for key in ["bazel_host", "bazel_platform", "ninja_slice", "lto_wave", "incremental_bazel", "fxfs_metadata_storm"]:
    p = os.path.join(stage_dir, f"{key}.json")
    if os.path.exists(p):
        combined[key] = json.load(open(p))

os.makedirs(os.path.dirname(os.path.abspath(out_json)), exist_ok=True)
with open(out_json, "w") as f:
    json.dump(combined, f, indent=2)
print(f"Wrote combined results to {out_json}")
PY

echo ""
if [[ -n "$BASELINE_JSON" ]]; then
  python3 "$HERE/estimate-build-time.py" "$OUT_JSON" \
    --baseline "$BASELINE_JSON" \
    --baseline-hours "$BASELINE_HOURS"
else
  python3 "$HERE/estimate-build-time.py" "$OUT_JSON"
fi
