#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat the concurrent CPU memory client and display client run against the
# downstream or posted LLCC slice counters: every iteration must grow the same
# slice counters, and memory, processes and the kernel log must stay healthy.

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
  --duration S     Seconds of each run, 5 to 300 (default $DURATION).
  --mem-mb N|auto  CPU client memory, auto is 1024 capped at half of MemAvailable.
  --interface P    LLCC slice file or directory, auto searches debugfs and sysfs.
  --mem-drift-mb N|auto MemAvailable drop allowed after iteration 1, auto is half the
                   CPU client size, min 32 MB (default $MEM_DRIFT_MB).
  --required 0|1   1 reports FAIL instead of SKIP when the interface or display is missing.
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
# shellcheck disable=SC2034 # Read by lib_llcc_clients.sh.
SLICE_LIST="$OUT_DIR/slice_files.txt"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME iterations=$ITERATIONS duration=$DURATION mem-mb=$MEM_MB interface=$INTERFACE required=$REQUIRED"
log_info "Target: $(uname -srm) cores=$(nproc 2>/dev/null)"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies find grep awk sort sleep kill; then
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

ensure_reasonable_clock || true
wait_for_time_sync || log_warn "System clock is not synchronized, timestamps in the kernel log window may be off"

mark=$(kernel_log_mark 2>/dev/null || true)
mem_first=""
mem_last=""
proc_first=""
fd_first=""
leak=""
ref_set="$OUT_DIR/grown_ref.txt"
: >"$ref_set"
# Idle baseline: same duration, Weston present, no client.
run_phase idle 0 0 || test_result_finish FAIL "idle phase could not run"
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    run_phase "it$i" 1 1 || test_result_finish FAIL "iteration $i could not run"
    driven_list "it$i" >"$OUT_DIR/grown_it$i.txt"
    procs=$(find /proc -maxdepth 1 -name '[0-9]*' 2>/dev/null | wc -l)
    fds=$(find "/proc/$$/fd" -type l 2>/dev/null | wc -l)
    mem_after=$(mem_avail_mb)
    mem_last=$mem_after
    if clients_running; then
        leak="iteration $i: a CPU or display client is still running after stop"
    fi
    log_info "Iteration $i/$ITERATIONS: driven_files=$(wc -l <"$OUT_DIR/grown_it$i.txt") MemAvailable=${mem_after}MB processes=$procs shell_fds=$fds"
    if [ "$i" -eq 1 ]; then
        # Baseline after the first run so allocator warm-up is not counted.
        mem_first=$mem_after
        proc_first=$procs
        fd_first=$fds
        cp "$OUT_DIR/grown_it1.txt" "$ref_set"
        if [ ! -s "$ref_set" ]; then
            test_result_record FAIL "iteration 1: no LLCC slice counter grew above its idle growth under the CPU plus display clients (see LLCC-DELTA lines)"
            break
        fi
    else
        missing=""
        while IFS= read -r rf; do
            [ -n "$rf" ] || continue
            grep -qxF "$rf" "$OUT_DIR/grown_it$i.txt" || missing="$missing $rf"
        done <"$ref_set"
        if [ -n "$missing" ]; then
            test_result_record FAIL "iteration $i: slice counter(s) that grew in iteration 1 did not grow above idle:$missing"
            break
        fi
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
    test_result_record PASS "all $ITERATIONS iterations grew the $(wc -l <"$ref_set") slice counter(s) of iteration 1 above idle, fds and process count stable"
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
