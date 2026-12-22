#!/usr/bin/env bash
# Tier 2.3: /mnt vs /tmp Compilation Ratio Benchmark.
#
# Generates a synthetic multi-file C project (no external dependencies beyond
# cc/gcc and python3) and compiles it cleanly at multiple -j levels on both
# --tmp-dir (tmpfs) and --mnt-dir (Fxfs remotefs). The /mnt-to-/tmp ratio
# isolates Fxfs I/O + metadata overhead from pure CPU/execve/VM overhead.
set -euo pipefail

TMP_DIR="/tmp/bench-compile"
MNT_DIR="/mnt/bench-compile"
JOBS_CSV="6,16"
NUM_FILES=120
CC_BIN="${CC:-cc}"
JSON_OUT=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]
  --tmp-dir DIR     tmpfs scratch directory (default: $TMP_DIR)
  --mnt-dir DIR     Fxfs /mnt scratch directory (default: $MNT_DIR)
  --jobs CSV        Comma-separated -j values (default: $JOBS_CSV)
  --files N         Number of C translation units to generate (default: $NUM_FILES)
  --cc BIN          C compiler binary (default: $CC_BIN)
  --json PATH       Write JSON results to PATH
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tmp-dir) TMP_DIR="$2"; shift 2 ;;
    --mnt-dir) MNT_DIR="$2"; shift 2 ;;
    --jobs)    JOBS_CSV="$2"; shift 2 ;;
    --files)   NUM_FILES="$2"; shift 2 ;;
    --cc)      CC_BIN="$2"; shift 2 ;;
    --json)    JSON_OUT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

command -v "$CC_BIN" >/dev/null 2>&1 || { echo "Compiler not found: $CC_BIN" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "python3 not found" >&2; exit 1; }

PID="$$"
TMP_RUN="$TMP_DIR/run_$PID"
MNT_RUN="$MNT_DIR/run_$PID"
RESULTS_TSV="$(mktemp)"

cleanup() {
  rm -rf "$TMP_RUN" "$MNT_RUN" "$RESULTS_TSV"
}
trap cleanup EXIT

generate_project() {
  local dir="$1"
  local nfiles="$2"
  python3 - "$dir" "$nfiles" <<'PY'
import os, sys

root = sys.argv[1]
nfiles = int(sys.argv[2])
os.makedirs(os.path.join(root, "include"), exist_ok=True)
os.makedirs(os.path.join(root, "src"), exist_ok=True)

for d in range(24):
    os.makedirs(os.path.join(root, f"inc_{d:02d}"), exist_ok=True)
for h in range(8):
    with open(os.path.join(root, "include", f"hdr_{h}.h"), "w") as f:
        f.write(f"#ifndef HDR_{h}_H\n#define HDR_{h}_H\n#include <stdint.h>\n")
        f.write(f"typedef struct {{ uint64_t a, b, c, d; }} rec_{h}_t;\n")
        f.write(f"static inline uint64_t mix_{h}(uint64_t x) {{ return (x ^ (x >> 13)) * 0x9e3779b97f4a7c15ULL + {h}; }}\n")
        f.write("#endif\n")

for i in range(nfiles):
    with open(os.path.join(root, "src", f"unit_{i:04d}.c"), "w") as f:
        for h in range(8):
            f.write(f'#include "hdr_{h}.h"\n')
        f.write(f"uint64_t fn_{i:04d}(uint64_t x) {{\n")
        f.write("    uint64_t acc = x;\n")
        for k in range(24):
            f.write(f"    acc ^= mix_{k % 8}(acc + {i * 31 + k}ULL);\n")
        f.write("    return acc;\n}\n")

with open(os.path.join(root, "src", "main.c"), "w") as f:
    f.write("#include <stdint.h>\n#include <stdio.h>\n")
    for i in range(nfiles):
        f.write(f"extern uint64_t fn_{i:04d}(uint64_t x);\n")
    f.write("int main(void) {\n    uint64_t acc = 1;\n")
    for i in range(nfiles):
        f.write(f"    acc ^= fn_{i:04d}(acc);\n")
    f.write('    printf("%llu\\n", (unsigned long long)acc);\n    return 0;\n}\n')
PY
}

run_compile() {
  local label="$1"
  local dir="$2"
  local jobs="$3"
  local extra_inc="${4:-}"
  local obj_dir="$dir/obj_${label}_j${jobs}"
  rm -rf "$obj_dir"
  mkdir -p "$obj_dir"

  local t0 t1 elapsed fps
  t0="$(python3 -c 'import time; print(f"{time.monotonic():.6f}")')"
  find "$dir/src" -name '*.c' -print0 | \
    xargs -0 -P "$jobs" -I{} bash -c \
      '"$1" -O2 $5 -I"$2/include" -c "$3" -o "$4/$(basename "$3" .c).o"' \
      _ "$CC_BIN" "$dir" {} "$obj_dir" "$extra_inc"
  "$CC_BIN" -O2 "$obj_dir"/*.o -o "$obj_dir/app"
  t1="$(python3 -c 'import time; print(f"{time.monotonic():.6f}")')"

  elapsed="$(python3 -c "print(f'{$t1 - $t0:.3f}')")"
  fps="$(python3 -c "print(f'{($NUM_FILES + 1) / max($t1 - $t0, 1e-6):.2f}')")"
  printf "%-8s %6s %10s %10s\n" "$label" "$jobs" "$elapsed" "$fps"
  printf "%s\t%s\t%s\t%s\n" "$label" "$jobs" "$elapsed" "$fps" >> "$RESULTS_TSV"
}

echo "=== /mnt vs /tmp Compilation Ratio (files=$NUM_FILES, cc=$CC_BIN) ==="
printf "%-8s %6s %10s %10s\n" "Target" "Jobs" "Elapsed(s)" "Files/s"

generate_project "$TMP_RUN" "$NUM_FILES"
HAS_MNT=1
if ! mkdir -p "$MNT_RUN" 2>/dev/null; then
  HAS_MNT=0
  echo "Warning: cannot create $MNT_RUN; running tmpfs only." >&2
else
  generate_project "$MNT_RUN" "$NUM_FILES"
fi

DEEP_INC_FLAGS=""
for d in $(seq -w 0 23); do
  DEEP_INC_FLAGS="$DEEP_INC_FLAGS -I$MNT_RUN/inc_$d"
done

IFS=',' read -ra JOBS_ARR <<< "$JOBS_CSV"
for j in "${JOBS_ARR[@]}"; do
  j="$(echo "$j" | tr -d ' ')"
  [[ -z "$j" ]] && continue
  run_compile "tmpfs" "$TMP_RUN" "$j"
  if [[ "$HAS_MNT" -eq 1 ]]; then
    run_compile "mnt" "$MNT_RUN" "$j"
    run_compile "mnt_deep" "$MNT_RUN" "$j" "$DEEP_INC_FLAGS"
  fi
done

python3 - "$RESULTS_TSV" "$NUM_FILES" "$CC_BIN" "$TMP_DIR" "$MNT_DIR" "$JSON_OUT" <<'PY'
import json, os, sys

tsv_path, nfiles, cc_bin, tmp_dir, mnt_dir, json_out = sys.argv[1:7]
rows = []
by_key = {}
with open(tsv_path) as f:
    for line in f:
        target, jobs, elapsed, fps = line.strip().split("\t")
        rec = {
            "target": target,
            "jobs": int(jobs),
            "elapsed_s": float(elapsed),
            "files_per_sec": float(fps),
        }
        rows.append(rec)
        by_key[(target, int(jobs))] = rec

ratios = {}
for (target, jobs), rec in by_key.items():
    if target == "mnt" and ("tmpfs", jobs) in by_key:
        tmp_t = by_key[("tmpfs", jobs)]["elapsed_s"]
        ratio = round(rec["elapsed_s"] / tmp_t, 3) if tmp_t > 0 else None
        ratios[str(jobs)] = ratio
        print(f"Ratio mnt/tmpfs at -j {jobs}: {ratio}x")

if json_out:
    os.makedirs(os.path.dirname(os.path.abspath(json_out)), exist_ok=True)
    with open(json_out, "w") as f:
        json.dump({
            "benchmark": "compile_ratio",
            "files": int(nfiles) + 1,
            "cc": cc_bin,
            "tmp_dir": tmp_dir,
            "mnt_dir": mnt_dir,
            "results": rows,
            "mnt_over_tmpfs_ratio": ratios,
        }, f, indent=2)
PY
