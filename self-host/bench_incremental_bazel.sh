#!/usr/bin/env bash
# Tier 1.4: Warm Incremental product_bundle_eng.x64 Bazel Step Benchmark.
#
# Touches /mnt/fuchsia/local/debian_x64.tar and runs
# `fx build //products/workbench:workbench_eng.x64_bazel_action`, reporting
# both Bazel elapsed time and total fx build wall time.
set -euo pipefail

FUCHSIA_DIR="${FUCHSIA_DIR:-/mnt/fuchsia}"
TOUCH_FILE=""
TARGET="//products/workbench:workbench_eng.x64_bazel_action"
RUNS=1
JSON_OUT=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]
  --fuchsia-dir DIR   Fuchsia checkout root (default: $FUCHSIA_DIR)
  --touch-file PATH   File to touch before rebuild (default: <fuchsia-dir>/local/debian_x64.tar)
  --target LABEL      GN target to rebuild (default: $TARGET)
  --runs N            Number of runs; use 2 to warm --platforms analysis cache (default: $RUNS)
  --json PATH         Write JSON results to PATH
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fuchsia-dir) FUCHSIA_DIR="$2"; shift 2 ;;
    --touch-file)  TOUCH_FILE="$2"; shift 2 ;;
    --target)      TARGET="$2"; shift 2 ;;
    --runs)        RUNS="$2"; shift 2 ;;
    --json)        JSON_OUT="$2"; shift 2 ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

[[ -d "$FUCHSIA_DIR" ]] || { echo "Fuchsia dir not found: $FUCHSIA_DIR" >&2; exit 1; }
[[ -n "$TOUCH_FILE" ]] || TOUCH_FILE="$FUCHSIA_DIR/local/debian_x64.tar"
[[ -f "$TOUCH_FILE" ]] || { echo "Touch file not found: $TOUCH_FILE" >&2; exit 1; }

FX_BIN="$FUCHSIA_DIR/.jiri_root/bin/fx"
[[ -x "$FX_BIN" ]] || FX_BIN="$(command -v fx || true)"
[[ -n "$FX_BIN" ]] || { echo "fx not found" >&2; exit 1; }

echo "=== Warm Incremental Bazel Step (runs=$RUNS, target=$TARGET) ==="

python3 - "$FUCHSIA_DIR" "$FX_BIN" "$TOUCH_FILE" "$TARGET" "$RUNS" "$JSON_OUT" <<'PY'
import json, os, re, subprocess, sys, time

fuchsia_dir, fx_bin, touch_file, target, runs_s, json_out = sys.argv[1:7]
runs = int(runs_s)
elapsed_re = re.compile(r"Elapsed time:\s*([\d.]+)s")

records = []
for i in range(1, runs + 1):
    os.utime(touch_file, None)
    t0 = time.monotonic()
    proc = subprocess.run(
        [fx_bin, "build", target],
        cwd=fuchsia_dir,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    wall = time.monotonic() - t0
    bazel_s = None
    for m in elapsed_re.finditer(proc.stdout):
        bazel_s = float(m.group(1))
    rec = {
        "run": i,
        "fx_build_s": round(wall, 3),
        "bazel_elapsed_s": bazel_s,
        "exit_code": proc.returncode,
    }
    records.append(rec)
    print(f"run={i} fx_build={rec['fx_build_s']}s bazel_elapsed={bazel_s}s rc={proc.returncode}")
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout[-2000:])
        sys.exit(proc.returncode)

last = records[-1]
payload = {
    "benchmark": "incremental_bazel",
    "target": target,
    "runs": records,
    "warm_fx_build_s": last["fx_build_s"],
    "warm_bazel_elapsed_s": last["bazel_elapsed_s"],
}

if json_out:
    os.makedirs(os.path.dirname(os.path.abspath(json_out)), exist_ok=True)
    with open(json_out, "w") as f:
        json.dump(payload, f, indent=2)
PY
