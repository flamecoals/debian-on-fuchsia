#!/usr/bin/env bash
# Tier 1.3: Fat-LTO rustc_binary Mini-Wave Benchmark.
#
# Cleans and rebuilds 4 release rustc_binary targets concurrently (matching
# highmem=4 on 16 vCPUs) while monitoring peak system RAM and /proc/<pid>/stat
# latency on active rustc processes to detect VM/TLB contention.
set -euo pipefail

FUCHSIA_DIR="${FUCHSIA_DIR:-/mnt/fuchsia}"
BUILD_DIR=""
TARGETS_CSV="lowpan_ot_driver,setui_service,iquery,grand_swd_binary"
JOBS=16
JSON_OUT=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]
  --fuchsia-dir DIR   Fuchsia checkout root (default: $FUCHSIA_DIR)
  --build-dir DIR     Ninja build dir (default: read from .fx-build-dir or out/default)
  --targets CSV       Comma-separated Ninja targets (default: $TARGETS_CSV)
  --jobs N            Ninja -j concurrency (default: $JOBS)
  --json PATH         Write JSON results to PATH
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fuchsia-dir) FUCHSIA_DIR="$2"; shift 2 ;;
    --build-dir)   BUILD_DIR="$2"; shift 2 ;;
    --targets)     TARGETS_CSV="$2"; shift 2 ;;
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
[[ -d "$BUILD_DIR" ]] || { echo "Build dir not found: $BUILD_DIR" >&2; exit 1; }

NINJA_BIN="$FUCHSIA_DIR/prebuilt/third_party/ninja/linux-x64/ninja"
[[ -x "$NINJA_BIN" ]] || NINJA_BIN="$(command -v ninja || true)"
[[ -n "$NINJA_BIN" ]] || { echo "ninja binary not found" >&2; exit 1; }

IFS=',' read -ra TARGETS <<< "$TARGETS_CSV"

echo "=== Fat-LTO rustc_binary Mini-Wave (targets=${#TARGETS[@]}, jobs=$JOBS) ==="

# Clean only the final binary outputs (not all transitive rlibs) so the wave
# measures link/fat-LTO codegen rather than rebuilding the whole Rust sysroot.
for t in "${TARGETS[@]}"; do
  rm -f "$BUILD_DIR/$t" "$BUILD_DIR/exe.unstripped/$t" 2>/dev/null || true
done

python3 - "$NINJA_BIN" "$BUILD_DIR" "$JOBS" "$JSON_OUT" "${TARGETS[@]}" <<'PY'
import glob, json, os, subprocess, sys, threading, time

ninja_bin, build_dir, jobs_s, json_out = sys.argv[1:5]
targets = sys.argv[5:]
jobs = int(jobs_s)

stop_evt = threading.Event()
proc_latencies_ms = []
peak_used_kib = 0

def read_mem_used_kib():
    info = {}
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 2:
                    info[parts[0].rstrip(":")] = int(parts[1])
        return info.get("MemTotal", 0) - info.get("MemAvailable", 0)
    except OSError:
        return 0

def monitor():
    global peak_used_kib
    while not stop_evt.is_set():
        used = read_mem_used_kib()
        if used > peak_used_kib:
            peak_used_kib = used
        # Sample /proc/<pid>/stat latency on active rustc processes
        for comm_path in glob.glob("/proc/[0-9]*/comm"):
            try:
                with open(comm_path) as f:
                    if f.read().strip() != "rustc":
                        continue
                stat_path = comm_path[:-4] + "stat"
                s0 = time.monotonic()
                with open(stat_path) as f:
                    _ = f.read()
                proc_latencies_ms.append((time.monotonic() - s0) * 1000.0)
                break
            except OSError:
                continue
        stop_evt.wait(0.2)

mon = threading.Thread(target=monitor, daemon=True)
mon.start()

t0 = time.monotonic()
proc = subprocess.run([ninja_bin, "-C", build_dir, "-j", str(jobs), *targets])
elapsed = time.monotonic() - t0
stop_evt.set()
mon.join(timeout=2)

proc_latencies_ms.sort()
p99_ms = proc_latencies_ms[int((len(proc_latencies_ms) - 1) * 0.99)] if proc_latencies_ms else 0.0
max_ms = proc_latencies_ms[-1] if proc_latencies_ms else 0.0

result = {
    "benchmark": "lto_wave",
    "targets": targets,
    "target_count": len(targets),
    "jobs": jobs,
    "elapsed_s": round(elapsed, 3),
    "peak_ram_kib": peak_used_kib,
    "proc_stat_samples": len(proc_latencies_ms),
    "proc_stat_p99_ms": round(p99_ms, 3),
    "proc_stat_max_ms": round(max_ms, 3),
    "exit_code": proc.returncode,
}

print(
    f"targets={len(targets)} jobs={jobs} elapsed={result['elapsed_s']}s "
    f"peak_ram={peak_used_kib / (1024*1024):.2f} GiB "
    f"/proc_p99={result['proc_stat_p99_ms']}ms /proc_max={result['proc_stat_max_ms']}ms"
)

if json_out:
    os.makedirs(os.path.dirname(os.path.abspath(json_out)), exist_ok=True)
    with open(json_out, "w") as f:
        json.dump(result, f, indent=2)

sys.exit(proc.returncode)
PY
