#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Run each selected Vulkan example in benchmark mode fullscreen on Wayland and validate the exit status, the result file and its internal consistency.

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

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_vulkan_bench.sh"

TESTNAME="Vulkan_Sample_Benchmark_Functional_Validation"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"
OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"

EXAMPLES_DIR=""
APP_DIR=""
SAMPLES="bloom"
WARMUP="2"
RUNTIME="10"
RUN_TIMEOUT=""

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

trap 'test_result_finalize FAIL "interrupted"; exit 1' HUP INT TERM

usage() {
    cat <<EOF_USAGE
Usage: $0 [OPTIONS]

Run each selected Vulkan example in benchmark mode fullscreen on Wayland and validate the exit status, the result file and its internal consistency.

Options:
  --examples-dir DIR   Vulkan examples tree pushed to the target: the top
                       directory holding bin/<example>, assets/ and shaders/
  --app-dir DIR        Examples tree staged by the CI controller
                       (APP_FALLBACK_DIR), used without --examples-dir
  --samples LIST       Comma-separated example names, default: bloom
  --warmup SEC         Benchmark warm-up seconds (-bw), default: 2
  --runtime SEC        Benchmark runtime seconds (-br), default: 10
  --timeout SEC        Per-run timeout, default: warmup + runtime + 60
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
        --app-dir) need_arg "$1" "$#"; APP_DIR="$2"; shift 2 ;;
        --samples) need_arg "$1" "$#"; SAMPLES="$2"; shift 2 ;;
        --warmup) need_arg "$1" "$#"; WARMUP="$2"; shift 2 ;;
        --runtime) need_arg "$1" "$#"; RUNTIME="$2"; shift 2 ;;
        --timeout) need_arg "$1" "$#"; RUN_TIMEOUT="$2"; shift 2 ;;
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

log_info "Test: $TESTNAME examples-dir=${EXAMPLES_DIR:-none} app-dir=${APP_DIR:-none} samples=$SAMPLES warmup=${WARMUP}s runtime=${RUNTIME}s timeout=${RUN_TIMEOUT}s"
log_info "Requires Config 1/base or 2/overlay image with Vulkan hardware driver, a connected display and a Wayland compositor"

if ! mkdir -p "$OUT_DIR"; then
    test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
fi

vkb_prepare "$EXAMPLES_DIR" "$APP_DIR" "$SAMPLES"

for entry in $(printf '%s' "$VKB_BINS" | tr '\n' ' '); do
    sample="${entry%%=*}"
    bin="${entry#*=}"
    vkb_measure "$bin" "$sample" "$WARMUP" "$RUNTIME" "$RUN_TIMEOUT" "$OUT_DIR" "$sample"
    rc=$?
    case "$rc" in
        0)
            # shellcheck disable=SC2086
            set -- $VKB_STATS
            log_info "$sample: frames=$1 duration_ms=$2 fps=$3 rows=$4 mean_ms=$5 p50_ms=$6 p99_ms=$7 max_ms=$8"
            test_result_record PASS "$sample benchmark valid on ${VKB_DEVICE:-device}: frames=$1 fps=$3 mean=$5 ms p99=$7 ms"
            ;;
        *) test_result_record FAIL "$VKB_REASON" ;;
    esac
done
test_result_finish
