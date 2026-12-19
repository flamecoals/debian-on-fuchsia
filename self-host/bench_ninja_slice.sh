#!/usr/bin/env bash
# Tier 1.2: Clean Ninja C++/FIDL Slice Benchmark.
#
# Cleans a bounded Ninja target (without wiping the whole build tree) and
# rebuilds it at --jobs, measuring effective Ninja targets/sec.
set -euo pipefail

FUCHSIA_DIR="${FUCHSIA_DIR:-/mnt/fuchsia}"
BUILD_DIR=""
TARGET="host_x64/fidlc"
JOBS=16
JSON_OUT=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]
  --fuchsia-dir DIR   Fuchsia checkout root (default: $FUCHSIA_DIR)
  --build-dir DIR     Ninja build dir (default: read from .fx-build-dir or out/default)
  --target TARGET     Ninja target to clean & rebuild (default: $TARGET)
  --jobs N            Ninja -j concurrency (default: $JOBS)
  --json PATH         Write JSON results to PATH
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fuchsia-dir) FUCHSIA_DIR="$2"; shift 2 ;;
    --build-dir)   BUILD_DIR="$2"; shift 2 ;;
    --target)      TARGET="$2"; shift 2 ;;
    --jobs)        JOBS="$2"; shift 2 ;;
    --json)        JSON_OUT="$2"; shift 2 ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

[[ -d "$FUCHSIA_DIR" ]] || { echo "Fuchsia dir not found: $FUCHSIA_DIR" >&2; exit 1; }

if [[ -z "$BUILD_DIR" ]]; then
  if [[ -f "$FUCHSIA_DIR/.fx-build-dir" ]]; then
    BUILD_DIR="$FUCHSIA_DIR/$(cat "$FUCHSIA_DIR/.fx-build-dir")"
  else
    BUILD_DIR="$FUCHSIA_DIR/out/default"
  fi
fi
[[ -d "$BUILD_DIR" ]] || { echo "Build dir not found: $BUILD_DIR (run 'fx set' first)" >&2; exit 1; }

NINJA_BIN="$FUCHSIA_DIR/prebuilt/third_party/ninja/linux-x64/ninja"
[[ -x "$NINJA_BIN" ]] || NINJA_BIN="$(command -v ninja || true)"
[[ -n "$NINJA_BIN" ]] || { echo "ninja binary not found" >&2; exit 1; }

echo "=== Clean Ninja Slice (target=$TARGET, jobs=$JOBS, build_dir=$BUILD_DIR) ==="

# Clean only the requested target's subgraph
"$NINJA_BIN" -C "$BUILD_DIR" -t clean "$TARGET" >/dev/null

python3 - "$NINJA_BIN" "$BUILD_DIR" "$TARGET" "$JOBS" "$JSON_OUT" <<'PY'
import json, os, re, subprocess, sys, time

ninja_bin, build_dir, target, jobs_s, json_out = sys.argv[1:6]
jobs = int(jobs_s)

env = os.environ.copy()
env["NINJA_STATUS"] = "[%f/%t] "

t0 = time.monotonic()
proc = subprocess.Popen(
    [ninja_bin, "-C", build_dir, "-j", str(jobs), target],
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    text=True,
    env=env,
)

prog_re = re.compile(r"^\[(\d+)/(\d+)\]")
completed = 0
total = 0
for line in proc.stdout:
    m = prog_re.match(line.strip())
    if m:
        completed = max(completed, int(m.group(1)))
        total = max(total, int(m.group(2)))
proc.wait()
elapsed = time.monotonic() - t0

tps = completed / elapsed if elapsed > 0 else 0.0
result = {
    "benchmark": "ninja_slice",
    "target": target,
    "jobs": jobs,
    "targets_completed": completed,
    "targets_total": total,
    "elapsed_s": round(elapsed, 3),
    "targets_per_sec": round(tps, 3),
    "exit_code": proc.returncode,
}

print(
    f"target={target} jobs={jobs} completed={completed}/{total} "
    f"elapsed={result['elapsed_s']}s rate={result['targets_per_sec']:.2f} targets/s"
)

if json_out:
    os.makedirs(os.path.dirname(os.path.abspath(json_out)), exist_ok=True)
    with open(json_out, "w") as f:
        json.dump(result, f, indent=2)

sys.exit(proc.returncode)
PY
