#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: wall time of a memcheck run per workload, with the native python3 time as reference.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TEST_NAME="Valgrind_Memcheck_Run_Time_KPI"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"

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
    echo "$TEST_NAME FAIL" >"$RES_FILE"
    echo "[FAIL] Could not find init_env, starting at $SCRIPT_DIR" >&2
    exit 0
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_valgrind.sh"

test_result_init "$TEST_NAME" "$RES_FILE" || exit 1

VG_TIMEOUT="${VG_TIMEOUT:-300}"
VG_SAMPLES="${VG_SAMPLES:-5}"
VG_KPI_MODES="${VG_KPI_MODES:-control leak invalid_write}"
VG_WARMUP="${VG_WARMUP:-1}"
VG_MAX_MEDIAN_MS="${VG_MAX_MEDIAN_MS:-0}"

usage() {
    cat <<'USAGE'
Usage: run.sh [options]
  --timeout N        seconds allowed for one valgrind run (default 300, env VG_TIMEOUT)
  --samples N        measured samples per workload (default 5, env VG_SAMPLES)
  --warmup N         unmeasured warm-up runs per workload (default 1, env VG_WARMUP)
  --max-median-ms N  optional goal: fail when a median run time exceeds it, 0 = report only (default 0, env VG_MAX_MEDIAN_MS)
  -h, --help         show this help
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --timeout needs a value"
            fi
            VG_TIMEOUT="$2"
            shift 2
            ;;
        --modes)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --modes needs a value"
            fi
            VG_KPI_MODES="$2"
            shift 2
            ;;
        --samples)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --samples needs a value"
            fi
            VG_SAMPLES="$2"
            shift 2
            ;;
        --warmup)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --warmup needs a value"
            fi
            VG_WARMUP="$2"
            shift 2
            ;;
        --max-median-ms)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --max-median-ms needs a value"
            fi
            VG_MAX_MEDIAN_MS="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

if ! is_unsigned_number "$VG_TIMEOUT"; then
    test_result_finish FAIL "--timeout must be an unsigned number, got: $VG_TIMEOUT"
fi
if ! is_unsigned_number "$VG_SAMPLES"; then
    test_result_finish FAIL "--samples must be an unsigned number, got: $VG_SAMPLES"
fi
if ! is_unsigned_number "$VG_WARMUP"; then
    test_result_finish FAIL "--warmup must be an unsigned number, got: $VG_WARMUP"
fi
if ! is_unsigned_number "$VG_MAX_MEDIAN_MS"; then
    test_result_finish FAIL "--max-median-ms must be an unsigned number, got: $VG_MAX_MEDIAN_MS"
fi

VG_BG_PIDS=""
cleanup() {
    for cl_pid in $VG_BG_PIDS; do
        kill "$cl_pid" 2>/dev/null || true
    done
    VG_BG_PIDS=""
    return 0
}
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finalize FAIL "interrupted"; exit 1' HUP INT TERM

# Seed the wall clock so the timestamps match the console; every duration
# below is monotonic.
ensure_reasonable_clock || log_warn "System clock is still before 2020 after seeding: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
wait_for_time_sync || true
log_info "Starting $TEST_NAME (timeout=${VG_TIMEOUT}s)"
if ! vg_prereq; then
    test_result_finish SKIP "$VG_SKIP_REASON"
fi
vg_identity
vg_init_dir "$TEST_NAME" || test_result_finish FAIL "cannot create the evidence directory below $PWD/results"
log_info "evidence: $VG_DIR"

if [ "$VG_SAMPLES" -lt 1 ]; then
    test_result_finish FAIL "--samples must be at least 1"
fi
CSV="$VG_DIR/valgrind_run_time_kpi.csv"
echo "workload,build,samples,median_ms,min_ms,max_ms,native_ms,slowdown_x10" >"$CSV"
log_info "KPI workload: python3 ctypes defect programs under valgrind memcheck, build=base, warmup=$VG_WARMUP samples=$VG_SAMPLES"

for km in $VG_KPI_MODES; do
    if ! vg_expect "$km" && [ "$km" != control ]; then
        test_result_finish FAIL "unknown workload mode: $km"
    fi
    # native reference without valgrind
    ns=$(get_monotonic_ms)
    PYTHONMALLOC=malloc "$VG_PY" "$VG_WORKLOAD_PY" control >/dev/null 2>&1
    native_ms=$(($(get_monotonic_ms) - ns))

    w=0
    while [ "$w" -lt "$VG_WARMUP" ]; do
        w=$((w + 1))
        vg_run "$km" "${km}_warm$w"
    done
    times=""
    n=0
    while [ "$n" -lt "$VG_SAMPLES" ]; do
        n=$((n + 1))
        vg_run "$km" "${km}_s$n"
        if vg_workload_unavailable; then
            break
        fi
        if ! grep -q "WORKLOAD-DONE mode=$km" "$VG_OUT"; then
            vg_dump "${km}_s$n"
            test_result_finish FAIL "$km sample $n invalid: workload did not complete (rc=$VG_RC, output: $(vg_out_excerpt))"
        fi
        if [ "$km" = control ]; then
            vg_control_hits=$(vg_control_clean) || {
                printf '%s\n' "$vg_control_hits"
                test_result_finish FAIL "control sample $n invalid: memcheck reported a test block; first: $(printf '%s\n' "$vg_control_hits" | head -n 1)"
            }
        else
            vg_expect "$km"
            if ! vg_block_match "$VG_NORM" "$VG_PATS"; then
                vg_dump "${km}_s$n"
                test_result_finish FAIL "$km sample $n invalid: defect not reported, a time for a run that detects nothing is meaningless"
            fi
        fi
        times="$times $VG_MS"
    done
    if [ -z "$times" ]; then
        test_result_record SKIP "$km: workload library missing"
        continue
    fi
    # shellcheck disable=SC2086 # numbers separated by spaces
    med=$(vg_median_of $times)
    # shellcheck disable=SC2086
    min=$(printf '%s\n' $times | sort -n | head -n 1)
    # shellcheck disable=SC2086
    max=$(printf '%s\n' $times | sort -n | tail -n 1)
    if [ "$native_ms" -gt 0 ]; then
        slow=$((med * 10 / native_ms))
    else
        slow=0
    fi
    log_info "KPI $km: samples=[$times ] ms median=$med min=$min max=$max native=${native_ms} ms slowdown=${slow}/10 x"
    echo "$km,base,$VG_SAMPLES,$med,$min,$max,$native_ms,$slow" >>"$CSV"
    if [ "$VG_MAX_MEDIAN_MS" -gt 0 ] && [ "$med" -gt "$VG_MAX_MEDIAN_MS" ]; then
        test_result_record FAIL "$km median $med ms exceeds the goal $VG_MAX_MEDIAN_MS ms"
    else
        test_result_record PASS "$km: median $med ms (min $min, max $max, $VG_SAMPLES samples)"
    fi
done
log_info "KPI table ($CSV):"
cat "$CSV"
test_result_finish
