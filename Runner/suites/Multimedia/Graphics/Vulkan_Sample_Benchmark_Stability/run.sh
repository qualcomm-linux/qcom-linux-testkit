#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Repeat the Vulkan example benchmark and require every iteration to be valid with a stable mean frame time (coefficient of variation bound).

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"

while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done

if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_vulkan_bench.sh"

TESTNAME="Vulkan_Sample_Benchmark_Stability"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"

EXAMPLES_DIR="${EXAMPLES_DIR:-}"
SAMPLES="${SAMPLES:-bloom}"
WARMUP="${WARMUP:-2}"
RUNTIME="${RUNTIME:-10}"
RUN_TIMEOUT="${RUN_TIMEOUT:-}"
ITERATIONS="${ITERATIONS:-3}"
CV_MAX="${CV_MAX:-15}"
MEM_DROP_MAX_KB="${MEM_DROP_MAX_KB:-}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

trap 'test_result_finalize FAIL "interrupted"; exit 1' HUP INT TERM

usage() {
    cat <<EOF_USAGE
Usage: $0 [OPTIONS]

Repeat the Vulkan example benchmark and require every iteration to be valid with a stable mean frame time (coefficient of variation bound).

Options:
  --examples-dir DIR   Directory with the Vulkan example binaries, shaders and
                       assets (default: search the image locations)
  --samples LIST       Comma-separated example names, default: bloom
  --warmup SEC         Benchmark warm-up seconds (-bw), default: 2
  --runtime SEC        Benchmark runtime seconds (-br), default: 10
  --timeout SEC        Per-run timeout, default: warmup + runtime + 60
  --iterations N       Benchmark iterations per sample, default: 3
  --cv-max PCT         Maximum frame-time coefficient of variation, default: 15
  --mem-drop-max-kb N  Optional: FAIL when MemAvailable drops by more than N kB
                       between the first and last iteration (default: report only)
  -h, --help            Show this help
EOF_USAGE
}

bad_option() {
    log_error "$1"
    usage >&2
    test_result_finish FAIL "$1"
}

need_arg() {
    if [ "$2" -lt 2 ]; then
        bad_option "option $1 needs a value"
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --examples-dir) need_arg "$1" "$#"; EXAMPLES_DIR="$2"; shift 2 ;;
        --samples) need_arg "$1" "$#"; SAMPLES="$2"; shift 2 ;;
        --warmup) need_arg "$1" "$#"; WARMUP="$2"; shift 2 ;;
        --runtime) need_arg "$1" "$#"; RUNTIME="$2"; shift 2 ;;
        --timeout) need_arg "$1" "$#"; RUN_TIMEOUT="$2"; shift 2 ;;
        --iterations) need_arg "$1" "$#"; ITERATIONS="$2"; shift 2 ;;
        --mem-drop-max-kb) need_arg "$1" "$#"; MEM_DROP_MAX_KB="$2"; shift 2 ;;
        --cv-max) need_arg "$1" "$#"; CV_MAX="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) bad_option "unknown option: $1" ;;
    esac
done

if ! vkb_is_uint "$RUNTIME"; then
    bad_option "--runtime must be a positive integer (seconds), got '$RUNTIME'"
fi
case "$WARMUP" in
    ''|*[!0-9]*) bad_option "--warmup must be a non-negative integer (seconds), got '$WARMUP'" ;;
esac
if ! vkb_valid_samples "$SAMPLES"; then
    bad_option "--samples must be a comma-separated list of example names, got '$SAMPLES'"
fi
if [ -z "$RUN_TIMEOUT" ]; then
    RUN_TIMEOUT=$((WARMUP + RUNTIME + 60))
fi
if ! vkb_is_uint "$RUN_TIMEOUT"; then
    bad_option "--timeout must be a positive integer (seconds), got '$RUN_TIMEOUT'"
fi
if ! vkb_is_uint "$ITERATIONS" || [ "$ITERATIONS" -lt 2 ]; then
    bad_option "--iterations must be an integer >= 2, got '$ITERATIONS'"
fi
if ! vkb_is_number "$CV_MAX"; then
    bad_option "--cv-max must be a number, got '$CV_MAX'"
fi

if [ -n "$MEM_DROP_MAX_KB" ] && ! vkb_is_uint "$MEM_DROP_MAX_KB"; then
    bad_option "--mem-drop-max-kb must be a positive integer, got '$MEM_DROP_MAX_KB'"
fi

log_info "Test: $TESTNAME examples-dir=${EXAMPLES_DIR:-auto} samples=$SAMPLES warmup=${WARMUP}s runtime=${RUNTIME}s timeout=${RUN_TIMEOUT}s iterations=$ITERATIONS cv_max=${CV_MAX}%"
log_info "Requires Config 1/base or 2/overlay image with Vulkan hardware driver, a connected display and a Wayland compositor"

if ! mkdir -p "$OUT_DIR"; then
    test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
fi

vkb_prepare "$EXAMPLES_DIR" "$SAMPLES"

for entry in $(printf '%s' "$VKB_BINS" | tr '\n' ' '); do
    sample="${entry%%=*}"
    bin="${entry#*=}"
    means="$OUT_DIR/$sample.means"
    : >"$means"
    bad=0
    skipped=0
    i=1
    printf '%s\n' "iter frames fps mean_ms p99_ms rc memavail_kB procs"
    mem_first=""
    mem_last=""
    procs_first=""
    while [ "$i" -le "$ITERATIONS" ]; do
        vkb_measure "$bin" "$sample" "$WARMUP" "$RUNTIME" "$RUN_TIMEOUT" "$OUT_DIR" "$sample-$i"
        rc=$?
        if [ "$rc" -eq 2 ] && [ "$i" -eq 1 ]; then
            test_result_record SKIP "$VKB_REASON"
            skipped=1
            break
        fi
        if [ "$rc" -eq 2 ]; then
            # assets vanished after an earlier valid run: broken, not absent
            test_result_record FAIL "$sample run $i/$ITERATIONS lost its assets after run $((i - 1)) passed: $VKB_REASON"
            bad=1
            break
        fi
        if [ "$rc" -ne 0 ]; then
            test_result_record FAIL "$sample iteration $i/$ITERATIONS failed: $VKB_REASON"
            bad=1
            break
        fi
        # shellcheck disable=SC2086
        set -- $VKB_STATS
        printf '%s\n' "$5" >>"$means"
        mem_now="$(vkb_memavail)"
        procs_now="$(vkb_nprocs)"
        printf '%s %s %s %s %s %s %s %s\n' "$i" "$1" "$3" "$5" "$7" "$rc" "$mem_now" "$procs_now"
        [ -z "$mem_first" ] && mem_first="$mem_now"
        [ -z "$procs_first" ] && procs_first="$procs_now"
        mem_last="$mem_now"
        if ! vkb_gpu_bound; then
            test_result_record FAIL "$sample iteration $i: GPU render node or hardware Vulkan device gone (${VKB_PREFLIGHT_REASON:-no /dev/dri/renderD*})"
            bad=1
            break
        fi
        if [ -n "$procs_now" ] && [ -n "$procs_first" ] && [ "$procs_now" -gt $((procs_first + 20)) ]; then
            test_result_record FAIL "$sample iteration $i: process count grew from $procs_first to $procs_now (leak of processes)"
            bad=1
            break
        fi
        if pgrep -x "$sample" >/dev/null 2>&1; then
            test_result_record FAIL "$sample iteration $i left a running $sample process behind"
            bad=1
            break
        fi
        i=$((i + 1))
    done
    [ "$skipped" -eq 1 ] && continue
    [ "$bad" -eq 1 ] && continue
    if ! cv="$(vkb_cv "$means")"; then
        test_result_record FAIL "$sample: cannot compute frame-time CV from $means"
        continue
    fi
    mem_drop=$((mem_first - mem_last))
    log_info "$sample: MemAvailable first=${mem_first}kB last=${mem_last}kB drop=${mem_drop}kB (limit ${MEM_DROP_MAX_KB:-none}), processes first=$procs_first"
    if [ -n "$MEM_DROP_MAX_KB" ] && [ "$mem_drop" -gt "$MEM_DROP_MAX_KB" ]; then
        test_result_record FAIL "$sample MemAvailable dropped ${mem_drop}kB over $ITERATIONS iterations, above limit ${MEM_DROP_MAX_KB}kB"
        continue
    fi
    log_info "$sample: mean frame time CV=${cv}% over $ITERATIONS iterations (limit ${CV_MAX}%), MemAvailable_kB=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)"
    if awk -v c="$cv" -v m="$CV_MAX" 'BEGIN { exit !(c > m) }'; then
        test_result_record FAIL "$sample mean frame time CV ${cv}% exceeds ${CV_MAX}% over $ITERATIONS iterations (means: $(tr '\n' ' ' <"$means")ms)"
    else
        test_result_record PASS "$sample $ITERATIONS valid iterations, frame-time CV ${cv}% <= ${CV_MAX}%"
    fi
done
vkb_hw_preflight || test_result_record FAIL "Vulkan device no longer enumerates after the run: $VKB_PREFLIGHT_REASON"
test_result_finish
