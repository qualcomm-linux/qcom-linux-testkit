#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability: repeated valgrind runs report the same defects every iteration and leave no process, descriptor or kernel fault behind.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TEST_NAME="Valgrind_Memcheck_Detection_Stability"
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
VG_ITERATIONS="${VG_ITERATIONS:-4}"
VG_DURATION="${VG_DURATION:-0}"
VG_MAX_MEMAVAIL_DROP_KB="${VG_MAX_MEMAVAIL_DROP_KB:-0}"

usage() {
    cat <<'USAGE'
Usage: run.sh [options]
  --timeout N        seconds allowed for one valgrind run (default 300, env VG_TIMEOUT)
  --iterations N     iterations; each runs the control and two rotating defect modes (default 4, env VG_ITERATIONS)
  --duration N       seconds; when set, keep iterating until the time is used up (at least --iterations) (default 0, env VG_DURATION)
  --max-memavail-drop-kb N optional goal for the MemAvailable drop over the run in kB, 0 = report only (default 0, env VG_MAX_MEMAVAIL_DROP_KB)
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
        --iterations)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --iterations needs a value"
            fi
            VG_ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --duration needs a value"
            fi
            VG_DURATION="$2"
            shift 2
            ;;
        --max-memavail-drop-kb)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "option --max-memavail-drop-kb needs a value"
            fi
            VG_MAX_MEMAVAIL_DROP_KB="$2"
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
if ! is_unsigned_number "$VG_ITERATIONS"; then
    test_result_finish FAIL "--iterations must be an unsigned number, got: $VG_ITERATIONS"
fi
if ! is_unsigned_number "$VG_DURATION"; then
    test_result_finish FAIL "--duration must be an unsigned number, got: $VG_DURATION"
fi
if ! is_unsigned_number "$VG_MAX_MEMAVAIL_DROP_KB"; then
    test_result_finish FAIL "--max-memavail-drop-kb must be an unsigned number, got: $VG_MAX_MEMAVAIL_DROP_KB"
fi

if [ "$VG_ITERATIONS" -eq 0 ] && [ "$VG_DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations 0 with --duration 0 would exercise nothing; use at least one iteration"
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

MODES="leak invalid_read invalid_write double_free mismatched struct_overflow array_overflow array_underflow"
NMODES=8
MEM0=$(vg_mem_available_kb)
FD0=$(vg_fd_count)
T0=$(get_monotonic_seconds)
log_info "baseline: MemAvailable=${MEM0} kB fds=$FD0 iterations=$VG_ITERATIONS duration=${VG_DURATION}s"
printf 'iter mode time_ms rc errors mem_avail_kb fds\n'

iter=0
CTRL_ERR=""
while :; do
    iter=$((iter + 1))
    if [ "$iter" -gt "$VG_ITERATIONS" ]; then
        if [ "$VG_DURATION" -eq 0 ] ||
           [ $(($(get_monotonic_seconds) - T0)) -ge "$VG_DURATION" ]; then
            break
        fi
    fi
    k=$(( (iter - 1) * 2 % NMODES ))
    m1=$(printf '%s\n' "$MODES" | tr ' ' '\n' | sed -n "$((k + 1))p")
    m2=$(printf '%s\n' "$MODES" | tr ' ' '\n' | sed -n "$((( k + 1) % NMODES + 1))p")
    for sm in control $m1 $m2; do
        tag="i${iter}_$sm"
        vg_run "$sm" "$tag"
        errs=$(vg_error_count "$VG_NORM")
        printf '%s %s %s %s %s %s %s\n' "$iter" "$sm" "$VG_MS" "$VG_RC" "$errs" "$(vg_mem_available_kb)" "$(vg_fd_count)"
        if [ "$sm" = control ]; then
            if ! grep -q 'WORKLOAD-DONE mode=control' "$VG_OUT"; then
                vg_dump "$tag"
                test_result_finish FAIL "iteration $iter: control workload did not complete (rc=$VG_RC, output: $(vg_out_excerpt))"
            fi
            if ! vg_control_hits=$(vg_control_clean); then
                printf '%s\n' "$vg_control_hits"
                vg_dump "$tag"
                test_result_finish FAIL "iteration $iter: control run not clean (rc=$VG_RC); first: $(printf '%s\n' "$vg_control_hits" | head -n 1)"
            fi
            if [ -z "$CTRL_ERR" ]; then
                CTRL_ERR="$errs"
            elif [ "$errs" != "$CTRL_ERR" ]; then
                vg_dump "$tag"
                test_result_finish FAIL "iteration $iter: control error count $errs differs from the first iteration ($CTRL_ERR)"
            fi
            continue
        fi
        vg_expect "$sm"
        if vg_workload_unavailable; then
            log_skip "iteration $iter: $sm needs a missing library"
            continue
        fi
        if ! grep -q "WORKLOAD-DONE mode=$sm" "$VG_OUT" || ! vg_block_match "$VG_NORM" "$VG_PATS"; then
            vg_dump "$tag"
            test_result_finish FAIL "iteration $iter: $sm not reported as expected ($(printf '%s' "$VG_PATS" | sed 's/@@/ + /g'))"
        fi
        if [ "$errs" -le "${CTRL_ERR:-0}" ]; then
            vg_dump "$tag"
            test_result_finish FAIL "iteration $iter: $sm error count $errs is not above the control count ${CTRL_ERR:-0}"
        fi
        test_result_record PASS "iteration $iter: $sm reported (errors=$errs, control=${CTRL_ERR:-0})"
    done
    LEFT=$(vg_leftover_procs)
    FDN=$(vg_fd_count)
    if [ "$LEFT" -gt 0 ] || [ "$FDN" -gt $((FD0 + 2)) ]; then
        test_result_finish FAIL "iteration $iter: leftover processes=$LEFT, shell fds=$FDN (baseline $FD0)"
    fi
done

MEM1=$(vg_mem_available_kb)
DROP=$((MEM0 - MEM1))
log_info "MemAvailable: start=${MEM0} kB end=${MEM1} kB drop=${DROP} kB goal=${VG_MAX_MEMAVAIL_DROP_KB} (0 = report only)"
if [ "$VG_MAX_MEMAVAIL_DROP_KB" -gt 0 ] && [ "$DROP" -gt "$VG_MAX_MEMAVAIL_DROP_KB" ]; then
    test_result_record FAIL "MemAvailable dropped $DROP kB, goal $VG_MAX_MEMAVAIL_DROP_KB kB"
fi

scan_dmesg_errors "$VG_DIR/kernel" 'python3|memcheck' "" 'python3\[[0-9]+\]: (segfault|unhandled)|memcheck-[a-z0-9]+\[[0-9]+\]: (segfault|unhandled)' || true
log_info "kernel log access: ${DMESG_ACCESS_STATUS:-unknown}"
if kernel_fault_report "${DMESG_SNAPSHOT:-/dev/null}" 'python3|memcheck' "$VG_DIR" "the valgrind stability run"; then
    test_result_record FAIL "kernel fault block attributed to python3 or memcheck during the run; first: $(head -n 1 "$VG_DIR/kernel-faults.log" 2>/dev/null)"
fi
if [ $((iter - 1)) -lt 1 ]; then
    test_result_finish FAIL "no iteration completed"
fi
test_result_record PASS "$((iter - 1)) iteration(s) completed, no leftover process, fds stable at $FD0"
test_result_finish
