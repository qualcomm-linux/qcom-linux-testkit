#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat the concurrent CPU memory client and display client run on the LLCC
# interconnect nodes (qns_llcc, llcc_mc): every iteration must raise a
# CPU-side vote above idle, hold a display-side vote and aggregate both, and
# memory, processes and the kernel log must stay healthy.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
[ -f "$TOOLS/lib_display.sh" ] && . "$TOOLS/lib_display.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_interconnect.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_llcc_clients.sh"

TESTNAME="LLCC_Client_Concurrency_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

OUT_DIR="$SCRIPT_DIR/results"
DURATION=10
ITERATIONS=5
MEM_MB=auto
INTERFACE=auto
REQUIRED=0
# Allowed MemAvailable drop between the end of iteration 1 and the last
# iteration, in MB. auto is half of the CPU client size (min 32): a client
# that leaks its buffer drops MemAvailable by the full client size.
MEM_DRIFT_MB=auto

usage() {
    cat <<EOF2
Usage: $0 [options]

  --iterations N   Concurrent CPU plus display runs, 2 to 200 (default $ITERATIONS).
  --duration S     Seconds of each run and of the idle baseline, 5 to 300
                   (default $DURATION). Votes are sampled about every 500 ms.
  --mem-mb N|auto  CPU client memory, auto is 1024 capped at half of MemAvailable.
  --interface P    interconnect_summary file, auto is the debugfs one.
  --mem-drift-mb N|auto MemAvailable drop allowed after iteration 1, auto is half the
                   CPU client size, min 32 MB (default $MEM_DRIFT_MB).
  --required 0|1   1 reports FAIL instead of SKIP when the summary or display is missing.
EOF2
}

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--duration|--mem-mb|--interface|--mem-drift-mb|--required)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --iterations) ITERATIONS=$2 ;;
                    --duration) DURATION=$2 ;;
                    --mem-mb) MEM_MB=$2 ;;
                    --interface) INTERFACE=$2 ;;
                    --mem-drift-mb) MEM_DRIFT_MB=$2 ;;
                    --required) REQUIRED=$2 ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                test_result_finish SKIP "help requested"
                ;;
            *)
                usage
                test_result_finish FAIL "unknown option: $1"
                ;;
        esac
    done
    is_uint "$ITERATIONS" || test_result_finish FAIL "--iterations must be an integer: $ITERATIONS"
    is_uint "$DURATION" || test_result_finish FAIL "--duration must be an integer: $DURATION"
    if [ "$MEM_DRIFT_MB" != auto ]; then
        is_uint "$MEM_DRIFT_MB" || test_result_finish FAIL "--mem-drift-mb must be auto or an integer: $MEM_DRIFT_MB"
    fi
    if [ "$ITERATIONS" -lt 2 ] || [ "$ITERATIONS" -gt 200 ]; then
        test_result_finish FAIL "--iterations must be 2 to 200: $ITERATIONS"
    fi
    if [ "$DURATION" -lt 5 ] || [ "$DURATION" -gt 300 ]; then
        test_result_finish FAIL "--duration must be 5 to 300: $DURATION"
    fi
    if [ "$MEM_MB" != auto ]; then
        is_uint "$MEM_MB" || test_result_finish FAIL "--mem-mb must be auto or an integer: $MEM_MB"
    fi
    case "$REQUIRED" in
        0|1) ;;
        *) test_result_finish FAIL "--required must be 0 or 1: $REQUIRED" ;;
    esac
}

on_interrupt() {
    stop_clients
    test_result_finish FAIL "interrupted"
}
trap on_interrupt HUP INT TERM

mem_avail_mb() {
    awk '/^MemAvailable:/ { printf "%d\n", $2 / 1024 }' /proc/meminfo 2>/dev/null
}

parse_args "$@"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME iterations=$ITERATIONS duration=$DURATION mem-mb=$MEM_MB interface=$INTERFACE required=$REQUIRED"
log_info "Target: $(uname -srm) cores=$(nproc 2>/dev/null)"

# Seed the clock before the first logged verdict, durations stay monotonic.
ensure_reasonable_clock || true
wait_for_time_sync || log_warn "System clock is not synchronized, timestamps in the kernel log window may be off"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies find grep awk sort sleep kill cat; then
    test_result_finish SKIP "required base utilities are unavailable"
fi
if ! llcc_prereqs; then
    test_result_finish_unavailable "$LLCC_SKIP_REQ" "$LLCC_SKIP_REASON"
fi

if [ "$MEM_DRIFT_MB" = auto ]; then
    MEM_DRIFT_MB=$((MEM_MB / 2))
    [ "$MEM_DRIFT_MB" -lt 32 ] && MEM_DRIFT_MB=32
    log_info "Memory drift limit: ${MEM_DRIFT_MB} MB (auto, half of the ${MEM_MB} MB CPU client)"
fi

mark=$(kernel_log_mark 2>/dev/null || true)
mem_first=""
mem_last=""
proc_first=""
fd_first=""
leak=""
# Idle baseline: same duration, Weston present, no client.
run_phase idle 0 0 || test_result_finish FAIL "idle phase could not run"
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    run_phase "it$i" 1 1 || test_result_finish FAIL "iteration $i could not run"
    it_cpu_rc=0
    llcc_cpu_raised "it$i" || it_cpu_rc=$?
    it_disp=$(llcc_disp_voting "it$i") || it_disp=""
    it_agg_rc=0
    llcc_aggregate_check "it$i" || it_agg_rc=$?
    procs=$(find /proc -maxdepth 1 -name '[0-9]*' 2>/dev/null | wc -l)
    fds=$(find "/proc/$$/fd" -type l 2>/dev/null | wc -l)
    mem_after=$(mem_avail_mb)
    mem_last=$mem_after
    if clients_running; then
        leak="iteration $i: a CPU or display client is still running after stop"
    fi
    log_info "Iteration $i/$ITERATIONS: cpu_rise=$it_cpu_rc display_votes=$(printf '%s' "$it_disp" | tr '\n' ' ') aggregate_rc=$it_agg_rc MemAvailable=${mem_after}MB processes=$procs shell_fds=$fds"
    if [ "$it_cpu_rc" = 1 ]; then
        test_result_record FAIL "iteration $i: no CPU-side LLCC vote rose above the idle p90 with both clients:$LLCC_RISE_DETAIL (LLCC-RISE lines above)"
        break
    fi
    [ "$it_cpu_rc" = 2 ] && log_warn "iteration $i: every CPU-side LLCC vote sat at its top already at idle:$LLCC_RISE_DETAIL"
    if [ -z "$it_disp" ]; then
        test_result_record FAIL "iteration $i: no display-side consumer (MDSS, DPU or GPU) held a vote on the LLCC nodes"
        break
    fi
    if [ "$it_agg_rc" = 0 ]; then
        test_result_record FAIL "iteration $i: an LLCC node kept less than its requests in two consecutive snapshots: $(head -n 1 "$OUT_DIR/aggregate_it$i.confirmed")"
        break
    elif [ "$it_agg_rc" = 2 ]; then
        test_result_record FAIL "iteration $i: the interconnect_summary snapshots are unreadable"
        break
    fi
    if [ "$i" -eq 1 ]; then
        # Baseline after the first run so allocator warm-up is not counted.
        mem_first=$mem_after
        proc_first=$procs
        fd_first=$fds
    else
        if [ "$fds" -gt "$fd_first" ]; then
            test_result_record FAIL "iteration $i: open file descriptors of the test shell grew from $fd_first to $fds"
            break
        fi
        if [ "$procs" -gt $((proc_first + 5)) ]; then
            test_result_record FAIL "iteration $i: process count grew from $proc_first to $procs (more than 5 above iteration 1)"
            break
        fi
    fi
    i=$((i + 1))
done
if [ "$i" -gt "$ITERATIONS" ]; then
    test_result_record PASS "all $ITERATIONS iterations raised a CPU-side LLCC vote above idle, held a display-side LLCC vote and aggregated both, fds and process count stable"
fi

if [ -n "$mem_first" ] && [ -n "$mem_last" ]; then
    drop=$((mem_first - mem_last))
    log_info "MemAvailable after iteration 1=${mem_first}MB last=${mem_last}MB drop=${drop}MB limit=${MEM_DRIFT_MB}MB"
    if [ "$drop" -gt "$MEM_DRIFT_MB" ]; then
        test_result_record FAIL "MemAvailable fell by ${drop} MB after iteration 1 (limit ${MEM_DRIFT_MB} MB): clients left memory behind"
    else
        test_result_record PASS "MemAvailable drop ${drop} MB within ${MEM_DRIFT_MB} MB"
    fi
fi

if [ -n "$leak" ]; then
    test_result_record FAIL "$leak"
fi

if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    kernel_fault_report "$OUT_DIR/kernel-during-test.log" 'llcc|qcom-llcc|drm|msm|dpu' "$OUT_DIR" "the LLCC client runs"
    faults=$?
    if [ "$faults" -eq 0 ]; then
        test_result_record FAIL "kernel fault during the LLCC client runs: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    elif [ "$faults" -eq 1 ]; then
        test_result_record PASS "no LLCC, display or memory fault in the kernel log during the runs"
    fi
else
    log_warn "Kernel log is unavailable, faults during the runs were not checked"
fi

test_result_finish
