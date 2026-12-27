#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
. "$TOOLS/lib_display.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_opencl.sh"

TESTNAME="OpenCL_Compute_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ITERATIONS=10
SIZE=128
TIMEOUT=300
GROWTH_KB=4096
TIME_BUDGET=840
ICD=""
LOADER="libOpenCL.so.1"
KGSL_PAGE_ALLOC=/sys/class/kgsl/kgsl/page_alloc

usage() {
    cat <<EOF2
Usage: $0 [options]
Repeat fresh OpenCL client processes (matmul, FFT, buffer copy) and check each
iteration plus KGSL page allocation returning to its baseline.
  --iterations <n>  Iterations (default 10)
  --size <n>        Matmul dimension, multiple of 4 (default 128)
  --timeout <s>     Per-case timeout, cut to the time left in the budget (default 300)
  --growth-kb <n>   Allowed KGSL page_alloc growth after warm-up, KiB (default 4096)
  --time-budget <s> Do not start an iteration that could end past <s> seconds
                    of run time; stopping short is a FAIL (default 840)
  --icd <path>      OpenCL ICD library, default libOpenCL_adreno.so.1
  --loader <lib>    OpenCL loader, default libOpenCL.so.1
EOF2
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$1" in
            --iterations) ITERATIONS="$2" ;;
            --size) SIZE="$2" ;;
            --timeout) TIMEOUT="$2" ;;
            --growth-kb) GROWTH_KB="$2" ;;
            --time-budget) TIME_BUDGET="$2" ;;
            --icd) ICD="$2" ;;
            --loader) LOADER="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

START_S=$(get_monotonic_seconds)
parse_args "$@"
for ov_num in "$ITERATIONS" "$SIZE" "$TIMEOUT" "$GROWTH_KB" "$TIME_BUDGET"; do
    case "$ov_num" in
        ''|*[!0-9]*) test_result_finish FAIL "Numeric option has invalid value=$ov_num" ;;
    esac
done
if [ "$ITERATIONS" -lt 2 ] || [ "$SIZE" -lt 4 ] || [ $((SIZE % 4)) -ne 0 ] || [ "$TIMEOUT" -lt 1 ] || [ "$TIME_BUDGET" -lt 1 ]; then
    test_result_finish FAIL "--iterations must be >= 2, --size a multiple of 4, --timeout and --time-budget >= 1"
fi

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
opencl_prepare "$LOADER" "$ICD"
case $? in
    0) ;;
    2) test_result_finish FAIL "$OPENCL_SKIP_REASON" ;;
    *) test_result_finish SKIP "$OPENCL_SKIP_REASON" ;;
esac
log_info "[OPENCL] loader=$OPENCL_LOADER_PATH icd=$OPENCL_ICD_PATH source=$OPENCL_ICD_SRC iterations=$ITERATIONS size=$SIZE growth_limit_kb=$GROWTH_KB timeout=${TIMEOUT}s time_budget=${TIME_BUDGET}s"

# kgsl_page_alloc_kb: print KGSL allocated pages in KiB, or nothing when unreadable.
kgsl_page_alloc_kb() {
    [ -r "$KGSL_PAGE_ALLOC" ] || return 1
    kpa_val=$(cat "$KGSL_PAGE_ALLOC" 2>/dev/null)
    case "$kpa_val" in
        ''|*[!0-9]*) return 1 ;;
    esac
    echo $((kpa_val / 1024))
}

enum=$(opencl_client_case "$TIMEOUT" "$OUT_DIR/enumerate.log" enumerate)
case "$enum" in
    PASS*) log_info "[OPENCL] enumerate: $enum" ;;
    SKIP*) test_result_finish SKIP "enumerate: ${enum#SKIP }" ;;
    *) opencl_no_verdict_evidence enumerate "$OUT_DIR/enumerate.log"
       test_result_finish FAIL "enumerate: $enum (client log and GPU kernel lines above)" ;;
esac

KMARK=$(kernel_log_mark 2>/dev/null) || KMARK=""
baseline=""
last=""
samples=""
log_info "[OPENCL] iter verdicts kgsl_page_alloc_kb iter_s budget_used_s"
iter=1
iter_max_s=0
while [ "$iter" -le "$ITERATIONS" ]; do
    # Twice the longest iteration so far must still fit, so jitter never
    # cuts a healthy case short at the budget end.
    if ! used=$(time_budget_fits "$START_S" "$TIME_BUDGET" $((iter_max_s * 2))); then
        test_result_record FAIL "Stopped before iteration $iter of $ITERATIONS: $used s of the --time-budget $TIME_BUDGET s are used and the longest iteration took $iter_max_s s; raise --time-budget or lower --iterations or --size"
        break
    fi
    iter_t0=$(get_monotonic_seconds)
    bad=""
    for c in matmul_fp32 fft_1d_radix32 buffer_copy; do
        # A hung case gets only the time left in the budget, so the verdict
        # is still published before the LAVA definition timeout.
        case_to=$((TIME_BUDGET - ($(get_monotonic_seconds) - START_S)))
        if [ "$case_to" -lt 1 ]; then
            bad="$bad $c:not-run(--time-budget $TIME_BUDGET s used up by the cases before it)"
            break
        fi
        [ "$case_to" -le "$TIMEOUT" ] || case_to=$TIMEOUT
        # The console names the running case, so a SoC reset shows where it hit.
        log_info "[OPENCL] iter=$iter case=$c start timeout=${case_to}s"
        v=$(opencl_client_case "$case_to" "$OUT_DIR/iter$iter-$c.log" "$c" --size "$SIZE" --copy-max 1048576)
        case "$v" in
            PASS*) ;;
            *) bad="$bad $c:$v" ;;
        esac
    done
    iter_s=$(($(get_monotonic_seconds) - iter_t0))
    [ "$iter_s" -le "$iter_max_s" ] || iter_max_s=$iter_s
    mem=$(kgsl_page_alloc_kb) || mem=""
    log_info "[OPENCL] iter=$iter verdicts=${bad:-all-pass} kgsl_page_alloc_kb=${mem:-n/a} iter_s=$iter_s budget_used_s=$(($(get_monotonic_seconds) - START_S))"
    samples="$samples ${mem:-0}"
    if [ -n "$bad" ]; then
        for c in matmul_fp32 fft_1d_radix32 buffer_copy; do
            log_file_with_label "iter$iter-$c" "$OUT_DIR/iter$iter-$c.log" 40
        done
        test_result_record FAIL "iteration $iter failed:$bad"
        break
    fi
    if [ "$iter" -eq 1 ]; then
        baseline="$mem"
    fi
    last="$mem"
    iter=$((iter + 1))
done
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "all $ITERATIONS iterations built, ran and matched the reference"
fi

if [ -n "$baseline" ] && [ -n "$last" ]; then
    # Judge the smallest of the last three samples so one transient allocation
    # (another GPU client) cannot fail the run, while a lasting leak still does.
    log_info "[OPENCL] kgsl_page_alloc_kb per iteration:$samples"
    tail_min=$(echo "$samples" | tr ' ' '\n' | grep . | tail -n 3 | sort -n | head -n 1)
    growth=$((tail_min - baseline))
    if [ "$growth" -gt "$GROWTH_KB" ]; then
        test_result_record FAIL "KGSL page_alloc stayed ${growth} KiB above the baseline (baseline after warm-up ${baseline}, lowest of last 3 samples ${tail_min}, final ${last}, limit ${GROWTH_KB}) over $ITERATIONS iterations of exited processes, samples:$samples"
    else
        test_result_record PASS "KGSL page_alloc growth ${growth} KiB within ${GROWTH_KB} KiB (baseline ${baseline}, lowest of last 3 ${tail_min}, final ${last})"
    fi
else
    log_info "[OPENCL] $KGSL_PAGE_ALLOC unreadable, KGSL memory growth not judged"
fi

if [ ! -c /dev/kgsl-3d0 ]; then
    test_result_record FAIL "/dev/kgsl-3d0 disappeared during the run"
fi
if [ -n "$KMARK" ] && kernel_log_since "$KMARK" "$OUT_DIR/kernel-window.log"; then
    faults=$(gpu_kernel_log_faults "$OUT_DIR/kernel-window.log")
    if [ -n "$faults" ]; then
        printf '%s\n' "$faults" | head -n 20
        test_result_record FAIL "GPU kernel faults logged during the stability run, see $OUT_DIR/kernel-window.log"
    else
        test_result_record PASS "No GPU/KGSL fault in the kernel log window of the run"
    fi
else
    log_info "[OPENCL] kernel log window unavailable, fault scan not performed"
fi

test_result_finish
