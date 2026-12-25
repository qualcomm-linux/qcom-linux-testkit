#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Measure mean fps and p99 frame time of the Vulkan example benchmark over repeated runs, reporting median, min and max in a results table.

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

TESTNAME="Vulkan_Sample_Benchmark_KPI"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"

EXAMPLES_DIR="${EXAMPLES_DIR:-}"
SAMPLES="${SAMPLES:-bloom}"
WARMUP="${WARMUP:-2}"
RUNTIME="${RUNTIME:-10}"
RUN_TIMEOUT="${RUN_TIMEOUT:-}"
REPEATS="${REPEATS:-5}"
MIN_FPS="${MIN_FPS:-}"
MAX_P99_MS="${MAX_P99_MS:-}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

trap 'test_result_finalize FAIL "interrupted"; exit 1' HUP INT TERM

usage() {
    cat <<EOF_USAGE
Usage: $0 [OPTIONS]

Measure mean fps and p99 frame time of the Vulkan example benchmark over repeated runs, reporting median, min and max in a results table.

Options:
  --examples-dir DIR   Directory with the Vulkan example binaries, shaders and
                       assets (default: search the image locations)
  --samples LIST       Comma-separated example names, default: bloom
  --warmup SEC         Benchmark warm-up seconds (-bw), default: 2
  --runtime SEC        Benchmark runtime seconds (-br), default: 10
  --timeout SEC        Per-run timeout, default: warmup + runtime + 60
  --repeats N          Measured runs per sample, default: 5
  --min-fps FPS        Optional goal for median fps (no default)
  --max-p99-ms MS      Optional goal for median p99 frame time (no default)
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
        --repeats) need_arg "$1" "$#"; REPEATS="$2"; shift 2 ;;
        --min-fps) need_arg "$1" "$#"; MIN_FPS="$2"; shift 2 ;;
        --max-p99-ms) need_arg "$1" "$#"; MAX_P99_MS="$2"; shift 2 ;;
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
if ! vkb_is_uint "$REPEATS" || [ "$REPEATS" -lt 3 ]; then
    bad_option "--repeats must be an integer >= 3, got '$REPEATS'"
fi
if [ -n "$MIN_FPS" ] && ! vkb_is_number "$MIN_FPS"; then
    bad_option "--min-fps must be a number, got '$MIN_FPS'"
fi
if [ -n "$MAX_P99_MS" ] && ! vkb_is_number "$MAX_P99_MS"; then
    bad_option "--max-p99-ms must be a number, got '$MAX_P99_MS'"
fi

log_info "Test: $TESTNAME examples-dir=${EXAMPLES_DIR:-auto} samples=$SAMPLES warmup=${WARMUP}s runtime=${RUNTIME}s timeout=${RUN_TIMEOUT}s repeats=$REPEATS min_fps=${MIN_FPS:-none} max_p99_ms=${MAX_P99_MS:-none}"
log_info "Requires Config 1/base or 2/overlay image with Vulkan hardware driver, a connected display and a Wayland compositor"

if ! mkdir -p "$OUT_DIR"; then
    test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
fi

vkb_prepare "$EXAMPLES_DIR" "$SAMPLES"

TABLE="$OUT_DIR/kpi.tsv"
printf 'sample\trun\tfps\tmean_ms\tp99_ms\n' >"$TABLE"
log_info "KPI workload: Vulkan example benchmark, fullscreen Wayland, device=${VKB_DEVICE:-unknown}; fps = frames / measured duration, p99 = nearest-rank over per-frame times"
for entry in $(printf '%s' "$VKB_BINS" | tr '\n' ' '); do
    sample="${entry%%=*}"
    bin="${entry#*=}"
    : >"$OUT_DIR/$sample.fps"
    : >"$OUT_DIR/$sample.p99"
    bad=0
    skipped=0
    i=1
    while [ "$i" -le "$REPEATS" ]; do
        vkb_measure "$bin" "$sample" "$WARMUP" "$RUNTIME" "$RUN_TIMEOUT" "$OUT_DIR" "$sample-$i"
        rc=$?
        if [ "$rc" -eq 2 ] && [ "$i" -eq 1 ]; then
            test_result_record SKIP "$VKB_REASON"
            skipped=1
            break
        fi
        if [ "$rc" -eq 2 ]; then
            # assets vanished after an earlier valid run: broken, not absent
            test_result_record FAIL "$sample run $i/$REPEATS lost its assets after run $((i - 1)) passed: $VKB_REASON"
            bad=1
            break
        fi
        if [ "$rc" -ne 0 ]; then
            test_result_record FAIL "$sample run $i/$REPEATS invalid, measurement discarded: $VKB_REASON"
            bad=1
            break
        fi
        # shellcheck disable=SC2086
        set -- $VKB_STATS
        printf '%s\n' "$3" >>"$OUT_DIR/$sample.fps"
        printf '%s\n' "$7" >>"$OUT_DIR/$sample.p99"
        printf '%s\t%s\t%s\t%s\t%s\n' "$sample" "$i" "$3" "$5" "$7" >>"$TABLE"
        i=$((i + 1))
    done
    [ "$skipped" -eq 1 ] && continue
    [ "$bad" -eq 1 ] && continue
    fps_s="$(numeric_min_median_max "$OUT_DIR/$sample.fps")" || fps_s=""
    p99_s="$(numeric_min_median_max "$OUT_DIR/$sample.p99")" || p99_s=""
    if [ -z "$fps_s" ] || [ -z "$p99_s" ]; then
        test_result_record FAIL "$sample: no numeric samples collected"
        continue
    fi
    # shellcheck disable=SC2086
    set -- $fps_s
    f_n="$1"; f_min="$2"; f_med="$3"; f_max="$4"
    # shellcheck disable=SC2086
    set -- $p99_s
    p_min="$2"; p_med="$3"; p_max="$4"
    log_info "KPI $sample (n=$f_n): fps median=$f_med min=$f_min max=$f_max | p99_ms median=$p_med min=$p_min max=$p_max"
    verdict=PASS
    msg="$sample fps median $f_med (min $f_min max $f_max), p99 median $p_med ms (min $p_min max $p_max), n=$f_n"
    if [ -n "$MIN_FPS" ] && awk -v v="$f_med" -v g="$MIN_FPS" 'BEGIN { exit !(v < g) }'; then
        verdict=FAIL
        msg="$sample median fps $f_med is below goal $MIN_FPS"
    elif [ -n "$MAX_P99_MS" ] && awk -v v="$p_med" -v g="$MAX_P99_MS" 'BEGIN { exit !(v > g) }'; then
        verdict=FAIL
        msg="$sample median p99 $p_med ms is above goal $MAX_P99_MS ms"
    fi
    test_result_record "$verdict" "$msg"
done
log_info "KPI table ($TABLE):"
cat "$TABLE"
test_result_finish
