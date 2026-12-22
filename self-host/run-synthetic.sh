#!/usr/bin/env bash
# Runs all Tier 2 synthetic microbenchmarks (no Fuchsia checkout required),
# combines results into a single JSON file, and prints a summary (plus a
# projected full fx build time if --baseline is supplied).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MNT_DIR="/mnt/bench-selfhost"
TMP_DIR="/tmp/bench-selfhost"
WORKERS="6,8,16"
PROCS="6,8,16"
JOBS="6,8,16"
SYMLINKS=40
ROUNDS=4
TLB_ITERS=10
TLB_MB=8
COMPILE_FILES=120
OUT_JSON=""
BASELINE_JSON=""
BASELINE_HOURS="31.11"

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]
  --mnt-dir DIR         Target Fxfs directory (default: $MNT_DIR)
  --tmp-dir DIR         tmpfs directory (default: $TMP_DIR)
  --workers CSV         Worker counts for Fxfs storm (default: $WORKERS)
  --procs CSV           Process counts for TLB mmap stress (default: $PROCS)
  --jobs CSV            -j values for compile ratio (default: $JOBS)
  --symlinks N          Symlinks per synthetic action (default: $SYMLINKS)
  --rounds N            Rounds per worker in Fxfs storm (default: $ROUNDS)
  --tlb-iters N         mmap/munmap iterations per thread (default: $TLB_ITERS)
  --tlb-mb N            Mapping size in MiB (default: $TLB_MB)
  --compile-files N     Number of C files for compile ratio (default: $COMPILE_FILES)
  --out PATH            Combined JSON output path (default: <tmp-dir>/synthetic-<ts>.json)
  --baseline PATH       Baseline synthetic JSON to project full fx build time
  --baseline-hours H    Baseline full fx build hours (default: $BASELINE_HOURS)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mnt-dir)        MNT_DIR="$2"; shift 2 ;;
    --tmp-dir)        TMP_DIR="$2"; shift 2 ;;
    --workers)        WORKERS="$2"; shift 2 ;;
    --procs)          PROCS="$2"; shift 2 ;;
    --jobs)           JOBS="$2"; shift 2 ;;
    --symlinks)       SYMLINKS="$2"; shift 2 ;;
    --rounds)         ROUNDS="$2"; shift 2 ;;
    --tlb-iters)      TLB_ITERS="$2"; shift 2 ;;
    --tlb-mb)         TLB_MB="$2"; shift 2 ;;
    --compile-files)  COMPILE_FILES="$2"; shift 2 ;;
    --out)            OUT_JSON="$2"; shift 2 ;;
    --baseline)       BASELINE_JSON="$2"; shift 2 ;;
    --baseline-hours) BASELINE_HOURS="$2"; shift 2 ;;
    -h|--help)        usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

if [[ -z "$OUT_JSON" ]]; then
  mkdir -p "$TMP_DIR"
  OUT_JSON="$TMP_DIR/synthetic-$(date +%Y%m%d-%H%M%S).json"
fi

# 1. Fxfs metadata & sandbox storm
FXFS_DIR="$MNT_DIR/fxfs"
if ! mkdir -p "$FXFS_DIR" 2>/dev/null; then
  echo "Note: $MNT_DIR is not writable; falling back to $TMP_DIR/fxfs-fallback" >&2
  FXFS_DIR="$TMP_DIR/fxfs-fallback"
fi
python3 "$HERE/bench_fxfs_metadata.py" \
  --dir "$FXFS_DIR" \
  --tmp-dir "$TMP_DIR/fxfs-tmp" \
  --workers "$WORKERS" \
  --symlinks "$SYMLINKS" \
  --rounds "$ROUNDS" \
  --json "$STAGE_DIR/fxfs.json"

echo ""

# 2. Multi-process mmap/munmap TLB shootdown stress
TLB_BIN="$STAGE_DIR/bench_tlb_mmap"
"${CC:-cc}" -O2 -pthread -o "$TLB_BIN" "$HERE/bench_tlb_mmap.c"
"$TLB_BIN" \
  --procs "$PROCS" \
  --threads 4 \
  --iters "$TLB_ITERS" \
  --mb "$TLB_MB" \
  --json "$STAGE_DIR/tlb.json"

echo ""

# 3. /mnt vs /tmp compilation ratio
"$HERE/bench_compile_ratio.sh" \
  --tmp-dir "$TMP_DIR/compile" \
  --mnt-dir "$MNT_DIR/compile" \
  --jobs "$JOBS" \
  --files "$COMPILE_FILES" \
  --json "$STAGE_DIR/compile.json"

echo ""

# Combine into a single JSON
python3 - "$STAGE_DIR" "$OUT_JSON" <<'PY'
import json, os, platform, sys, time

stage_dir, out_json = sys.argv[1:3]
combined = {
    "suite": "tier2_synthetic",
    "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "uname": platform.uname()._asdict(),
    "fxfs_metadata_storm": json.load(open(os.path.join(stage_dir, "fxfs.json"))),
    "tlb_mmap_stress": json.load(open(os.path.join(stage_dir, "tlb.json"))),
    "compile_ratio": json.load(open(os.path.join(stage_dir, "compile.json"))),
}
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
