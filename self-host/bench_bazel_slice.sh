#!/usr/bin/env bash
# Tier 1.1: Cold Bazel Action-Throughput Slice Benchmark.
#
# Runs a bounded cold Bazel build inside a Fuchsia checkout (using a fresh
# --output_base or --clean) and measures effective cold actions/sec. Stops
# cleanly once --max-actions complete or --max-seconds elapse so each run
# stays under 5 minutes.
set -euo pipefail

FUCHSIA_DIR="${FUCHSIA_DIR:-/mnt/fuchsia}"
TARGET=""
MODE="host"
BAZEL_CONFIG=""
JOBS="auto"
MAX_ACTIONS=2000
MAX_SECONDS=180
EXTRA_BAZEL_ARGS=""
JSON_OUT=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]
  --fuchsia-dir DIR     Fuchsia checkout root (default: $FUCHSIA_DIR)
  --mode host|platform  Slice label & default --config (default: $MODE)
  --config NAME         Bazel --config (default: host or fuchsia_platform)
  --target LABEL        Bazel target label to build (default depends on --mode)
  --jobs N              Bazel --jobs concurrency (default: $JOBS)
  --max-actions N       Stop after N completed Bazel actions (default: $MAX_ACTIONS)
  --max-seconds S       Hard wall-time cap in seconds (default: $MAX_SECONDS)
  --extra-args STR      Extra flags passed to 'fx bazel build'
  --json PATH           Write JSON results to PATH
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fuchsia-dir) FUCHSIA_DIR="$2"; shift 2 ;;
    --mode)        MODE="$2"; shift 2 ;;
    --config)      BAZEL_CONFIG="$2"; shift 2 ;;
    --target)      TARGET="$2"; shift 2 ;;
    --jobs)        JOBS="$2"; shift 2 ;;
    --max-actions) MAX_ACTIONS="$2"; shift 2 ;;
    --max-seconds) MAX_SECONDS="$2"; shift 2 ;;
    --extra-args)  EXTRA_BAZEL_ARGS="$2"; shift 2 ;;
    --json)        JSON_OUT="$2"; shift 2 ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ -z "$BAZEL_CONFIG" ]]; then
  if [[ "$MODE" == "host" ]]; then
    BAZEL_CONFIG="host"
  else
    BAZEL_CONFIG="fuchsia_sdk"
  fi
fi

if [[ "$JOBS" == "auto" ]]; then
  JOBS=""
  if [[ -r /etc/bazel.bazelrc ]]; then
    JOBS="$(grep -E '^[[:space:]]*build[[:space:]].*--jobs=' /etc/bazel.bazelrc | sed -E 's/.*--jobs=([0-9]+).*/\1/' | tail -n 1 || true)"
  fi
  if [[ -z "$JOBS" ]]; then
    JOBS="$(nproc 2>/dev/null || echo 16)"
  fi
fi

if [[ -z "$TARGET" ]]; then
  if [[ "$MODE" == "host" ]]; then
    TARGET="//tools/symbolizer:symbolizer"
  else
    TARGET="//build/bazel/examples/hello_fuchsia_cpp:pkg"
  fi
fi

PLATFORM_FLAG=""
if [[ "$MODE" == "platform" && "$EXTRA_BAZEL_ARGS" != *"--platforms="* ]]; then
  PLATFORM_FLAG="--platforms=//build/bazel/platforms:fuchsia_sdk_x64"
fi

[[ -d "$FUCHSIA_DIR" ]] || { echo "Fuchsia dir not found: $FUCHSIA_DIR" >&2; exit 1; }
FX_BIN="$FUCHSIA_DIR/.jiri_root/bin/fx"
[[ -x "$FX_BIN" ]] || FX_BIN="$(command -v fx || true)"
[[ -n "$FX_BIN" ]] || { echo "fx not found in $FUCHSIA_DIR or PATH" >&2; exit 1; }

NONCE="bench_${MODE}_$(date +%s)_$$"
echo "=== Cold Bazel Slice (mode=$MODE, config=$BAZEL_CONFIG, target=$TARGET, jobs=$JOBS, cap=${MAX_ACTIONS} acts / ${MAX_SECONDS}s) ==="

python3 - "$FUCHSIA_DIR" "$FX_BIN" "$BAZEL_CONFIG" "$PLATFORM_FLAG" "$NONCE" "$TARGET" "$MODE" "$JOBS" "$MAX_ACTIONS" "$MAX_SECONDS" "$EXTRA_BAZEL_ARGS" "$JSON_OUT" <<'PY'
import json, os, re, select, signal, shlex, subprocess, sys, time

(fuchsia_dir, fx_bin, bazel_config, platform_flag, nonce, target, mode, jobs_s,
 max_actions_s, max_seconds_s, extra_args, json_out) = sys.argv[1:13]
jobs = int(jobs_s)
max_actions = int(max_actions_s)
max_seconds = int(max_seconds_s)

cmd = [
    fx_bin, "bazel", "build",
    f"--config={bazel_config}",
    f"--jobs={jobs}",
    f"--action_env=SELFHOST_BENCH_NONCE={nonce}",
    "--noshow_loading_progress",
    "--ui_event_filters=+info,+stdout,+stderr",
    "--color=no",
    "--curses=no",
]
if platform_flag:
    cmd.append(platform_flag)
if extra_args.strip():
    cmd.extend(shlex.split(extra_args))
cmd.append(target)

# Match Bazel progress lines like: [142 / 3,456] Compiling ...
prog_re = re.compile(r"\[\s*([\d,]+)\s*/\s*([\d,]+)\s*\]")
# Match Bazel final summary: INFO: 198 processes: 386 action cache hit, 39 internal, 159 processwrapper-sandbox.
proc_re = re.compile(r"INFO:\s+(\d+)\s+processes?:(.*)")
spawn_re = re.compile(r"(\d+)\s+(?:processwrapper-sandbox|local|linux-sandbox)")
elapsed_re = re.compile(r"INFO:\s+Elapsed time:\s*([\d.]+)s")

t0 = time.monotonic()
exec_t0 = None
completed = 0
executed_spawns = 0
bazel_elapsed_s = None
total_seen = 0
capped_reason = None
exit_code = None

proc = subprocess.Popen(
    cmd,
    cwd=fuchsia_dir,
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    text=True,
    bufsize=1,
    start_new_session=True,
)

def stop_proc(reason):
    global capped_reason
    capped_reason = reason
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGINT)
    except ProcessLookupError:
        return
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()

try:
    fd = proc.stdout.fileno()
    buf = ""
    while True:
        now = time.monotonic()
        if now - t0 >= max_seconds:
            stop_proc("max_seconds")
            break
        rlist, _, _ = select.select([fd], [], [], 0.5)
        if not rlist:
            if proc.poll() is not None:
                break
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
        while "\n" in buf or "\r" in buf:
            # Split on either \n or \r
            idx_n = buf.find("\n")
            idx_r = buf.find("\r")
            idxs = [i for i in (idx_n, idx_r) if i != -1]
            idx = min(idxs)
            line = buf[:idx]
            buf = buf[idx + 1:]
            if "ERROR:" in line:
                sys.stderr.write(line + "\n")
            m = prog_re.search(line)
            if m:
                c = int(m.group(1).replace(",", ""))
                t = int(m.group(2).replace(",", ""))
                if exec_t0 is None and c > 0:
                    exec_t0 = time.monotonic()
                if c > completed:
                    completed = c
                if t > total_seen:
                    total_seen = t
                if completed >= max_actions:
                    stop_proc("max_actions")
                    break
            mp = proc_re.search(line)
            if mp:
                pcount = int(mp.group(1))
                spawns = sum(int(x) for x in spawn_re.findall(mp.group(2)))
                if spawns > 0:
                    executed_spawns = spawns
                elif pcount > completed:
                    completed = pcount
            me = elapsed_re.search(line)
            if me:
                bazel_elapsed_s = float(me.group(1))
        if capped_reason:
            break
    if proc.poll() is None:
        proc.wait()
    exit_code = proc.returncode
finally:
    if proc.poll() is None:
        stop_proc("cleanup")

elapsed = time.monotonic() - t0
eff_elapsed = bazel_elapsed_s if bazel_elapsed_s is not None else elapsed
eff_actions = executed_spawns if executed_spawns > 0 else completed
exec_elapsed = (time.monotonic() - exec_t0) if exec_t0 is not None else eff_elapsed
aps_wall = eff_actions / eff_elapsed if eff_elapsed > 0 else 0.0
aps_exec = eff_actions / exec_elapsed if exec_elapsed > 0 else 0.0

result = {
    "benchmark": f"bazel_slice_{mode}",
    "mode": mode,
    "target": target,
    "jobs": jobs,
    "actions_completed": eff_actions,
    "actions_total_seen": total_seen,
    "elapsed_s": round(eff_elapsed, 3),
    "exec_elapsed_s": round(exec_elapsed, 3),
    "actions_per_sec": round(aps_wall, 4),
    "exec_actions_per_sec": round(aps_exec, 4),
    "capped": capped_reason,
    "exit_code": exit_code,
}

print(
    f"mode={mode} jobs={jobs} completed={completed}/{total_seen} "
    f"elapsed={result['elapsed_s']}s rate={result['actions_per_sec']:.3f} act/s "
    f"(exec={result['exec_actions_per_sec']:.3f} act/s, capped={capped_reason})"
)

if json_out:
    os.makedirs(os.path.dirname(os.path.abspath(json_out)), exist_ok=True)
    with open(json_out, "w") as f:
        json.dump(result, f, indent=2)

if capped_reason is None and exit_code != 0:
    sys.exit(exit_code)
PY
