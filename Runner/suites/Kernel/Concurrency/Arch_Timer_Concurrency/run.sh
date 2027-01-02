#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Arch_Timer_Validation: functional validation of the ARM architected timer
# (clocksource, per-CPU clockevent, PPI interrupts, DT node, counter rate).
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

TESTNAME="Arch_Timer_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
SLEEP_SECONDS=1
SLEEP_TOLERANCE_CS=50
MAX_WORKERS=8
BG_LOAD=1
BG_PIDS=""

usage() {
    echo "Usage: $0 [--sleep-seconds N] [--tolerance-cs N] [--max-workers N] [--bg-load 0|1]"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --sleep-seconds|--tolerance-cs|--max-workers)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                case "$1" in
                    --sleep-seconds) SLEEP_SECONDS="$2" ;;
                    --tolerance-cs) SLEEP_TOLERANCE_CS="$2" ;;
                    *) MAX_WORKERS="$2" ;;
                esac
                shift 2
                ;;
            --bg-load)
                [ "$#" -ge 2 ] || return 1
                case "$2" in 0|1) BG_LOAD="$2" ;; *) return 1 ;; esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
}

# cleanup: stop every background load process this test started.
cleanup() {
    for p in $BG_PIDS; do
        kill "$p" 2>/dev/null || true
        wait "$p" 2>/dev/null || true
    done
    BG_PIDS=""
    return 0
}

on_signal() {
    test_result_finish FAIL "$TESTNAME interrupted by signal"
}

# run_round <label> <cpus...>: start one pinned sleeper per CPU together,
# wait for each PID and judge per-worker elapsed time, irq advance and that
# all sleepers were asleep at the same time.
run_round() {
    rr_label="$1"
    shift
    rr_pids=""
    rr_n=0
    rr_files=""
    rm -f "$OUT_DIR/${rr_label}"_w_*.txt
    for c in "$@"; do
        printf '%s\n' "$(get_interrupt_cpu_count arch_timer "$c" || true)" >"$OUT_DIR/${rr_label}_irq_before_$c.txt"
    done
    for c in "$@"; do
        (
            read -r s _ </proc/uptime
            taskset -c "$c" sleep "$SLEEP_SECONDS"
            rc=$?
            read -r e _ </proc/uptime
            echo "$s $e $rc" >"$OUT_DIR/${rr_label}_w_$c.txt"
        ) &
        rr_pids="$rr_pids $!"
        rr_files="$rr_files $OUT_DIR/${rr_label}_w_$c.txt"
        rr_n=$((rr_n + 1))
    done
    # shellcheck disable=SC2086 # pid list
    wait_pids_bounded $((SLEEP_SECONDS + SLEEP_TOLERANCE_CS / 100 + 30)) "$OUT_DIR/${rr_label}_waits.txt" $rr_pids ||
        test_result_record FAIL "[$rr_label] pinned sleepers still running after $((SLEEP_SECONDS + SLEEP_TOLERANCE_CS / 100 + 30))s, stopped"
    rr_want=$((SLEEP_SECONDS * 100))
    log_info "[$rr_label] workers=$rr_n"
    log_info "[$rr_label] cpu start end rc elapsed_cs irq_before irq_after"
    for c in "$@"; do
        if [ ! -s "$OUT_DIR/${rr_label}_w_$c.txt" ]; then
            test_result_record FAIL "[$rr_label] cpu$c worker produced no result"
            continue
        fi
        read -r s e rc <"$OUT_DIR/${rr_label}_w_$c.txt"
        el=$(awk -v s="$s" -v e="$e" 'BEGIN { printf "%.0f", (e - s) * 100 }')
        b="$(cat "$OUT_DIR/${rr_label}_irq_before_$c.txt")"
        a="$(get_interrupt_cpu_count arch_timer "$c" || true)"
        log_info "[$rr_label] cpu$c $s $e rc=$rc ${el}cs ${b:-?} ${a:-?}"
        if [ "$rc" -ne 0 ]; then
            test_result_record FAIL "[$rr_label] cpu$c pinned sleep exited rc=$rc"
        elif ! is_unsigned_number "$b" || ! is_unsigned_number "$a" || [ "$a" -le "$b" ]; then
            test_result_record FAIL "[$rr_label] cpu$c arch timer irq count did not advance (${b:-?} -> ${a:-?})"
        elif [ "$el" -lt $((rr_want - 2)) ] || [ "$el" -gt $((rr_want + SLEEP_TOLERANCE_CS)) ]; then
            test_result_record FAIL "[$rr_label] cpu$c elapsed ${el}cs outside $((rr_want - 2))..$((rr_want + SLEEP_TOLERANCE_CS))cs"
        else
            test_result_record PASS "[$rr_label] cpu$c elapsed ${el}cs, irq $b -> $a"
        fi
    done
    # Overlap proof: the latest start must come before the earliest end, so
    # every sleeper had its timer armed on its own CPU at the same time.
    # shellcheck disable=SC2086 # file list
    if rr_win=$(worker_time_window $rr_files); then
        set -- $rr_win
        log_info "[$rr_label] workers=$1 last_start=$2 first_end=$3 common_window=${4}s min=${5}s max=${6}s start_spread=${7}s"
        if awk -v w="$4" 'BEGIN { exit !(w > 0) }'; then
            test_result_record PASS "[$rr_label] all $1 pinned sleepers overlapped for ${4}s (start spread ${7}s)"
        else
            test_result_record FAIL "[$rr_label] pinned sleepers did not run together: last start $2 s is after first end $3 s (start spread ${7}s)"
        fi
    else
        test_result_record FAIL "[$rr_label] worker start/end times are missing or malformed"
    fi
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=cleanup
trap on_signal HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

if ! command -v taskset >/dev/null 2>&1; then
    test_result_finish SKIP "taskset not available; cannot pin concurrent timer clients"
fi
online="$(read_first_line /sys/devices/system/cpu/online)"
cpus_all="$(get_online_cpus | tr '\n' ' ')"
cpus=""
n=0
for c in $cpus_all; do
    [ "$n" -lt "$MAX_WORKERS" ] || break
    cpus="$cpus $c"
    n=$((n + 1))
done
log_info "Selection: online=$online workers=$n cpus=$cpus sleep=${SLEEP_SECONDS}s tol=${SLEEP_TOLERANCE_CS}cs bg_load=$BG_LOAD"
if [ -z "$(get_interrupt_line_by_name arch_timer)" ]; then
    test_result_finish FAIL "no arch_timer line in /proc/interrupts; PPI not registered"
fi
if [ "$n" -lt 2 ]; then
    test_result_finish SKIP "only $n online CPU; concurrency across CPUs not possible"
fi

# shellcheck disable=SC2086
run_round idle $cpus

if [ "$BG_LOAD" = 1 ]; then
    # Each loop ends by itself after the round, even if this shell is killed.
    for c in $cpus; do
        pinned_busy_loop_start "$c" $((SLEEP_SECONDS + SLEEP_TOLERANCE_CS / 100 + 40)) ||
            test_result_finish FAIL "cannot start the pinned busy loop on cpu$c"
        BG_PIDS="$BG_PIDS $PINNED_BUSY_LOOP_PID"
    done
    log_info "background busy loops started: $BG_PIDS"
    # shellcheck disable=SC2086
    run_round loaded $cpus
    cleanup
fi

if scan_dmesg_errors "$OUT_DIR" "arch_timer|clocksource|clockevent|timekeeping" >/dev/null 2>&1; then
    head -n 20 "$DMESG_ERRORS"
    test_result_record FAIL "kernel log reports timer errors (see $DMESG_ERRORS)"
elif [ "${DMESG_ACCESS_STATUS:-unknown}" = "available" ]; then
    test_result_record PASS "no timer errors in kernel log"
else
    test_result_record SKIP "kernel log not accessible (${DMESG_ACCESS_STATUS:-unknown})"
fi
test_result_finish
