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
# shellcheck disable=SC1091
. "$TOOLS/lib_arch_timer.sh"

TESTNAME="Arch_Timer_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$SCRIPT_DIR/results"
SLEEP_SECONDS="${SLEEP_SECONDS:-1}"
SLEEP_TOLERANCE_CS="${SLEEP_TOLERANCE_CS:-50}"
MAX_WORKERS="${MAX_WORKERS:-8}"
BG_LOAD="${BG_LOAD:-1}"
PROC_INTR="${ARCH_TIMER_PROC_INTR:-/proc/interrupts}"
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
# wait for each PID and judge per-worker elapsed time and irq advance.
run_round() {
    rr_label="$1"
    shift
    rr_pids=""
    rr_n=0
    rm -f "$OUT_DIR"/w_*.txt
    timer_counts >"$OUT_DIR/${rr_label}_before.txt"
    rr_t0="$(uptime_cs)"
    for c in "$@"; do
        (
            s="$(uptime_cs)"
            taskset -c "$c" sleep "$SLEEP_SECONDS"
            rc=$?
            e="$(uptime_cs)"
            echo "$c $s $e $rc" >"$OUT_DIR/w_$c.txt"
        ) &
        rr_pids="$rr_pids $!"
        rr_n=$((rr_n + 1))
    done
    rr_bad=0
    for p in $rr_pids; do
        wait "$p" || rr_bad=$((rr_bad + 1))
    done
    rr_t1="$(uptime_cs)"
    timer_counts >"$OUT_DIR/${rr_label}_after.txt"
    rr_want=$((SLEEP_SECONDS * 100))
    log_info "[$rr_label] workers=$rr_n failed_waits=$rr_bad wall=$((rr_t1 - rr_t0))cs"
    log_info "[$rr_label] cpu start end rc elapsed_cs irq_before irq_after"
    for c in "$@"; do
        if [ ! -s "$OUT_DIR/w_$c.txt" ]; then
            test_result_record FAIL "[$rr_label] cpu$c worker produced no result"
            continue
        fi
        read -r _c s e rc <"$OUT_DIR/w_$c.txt"
        el=$((e - s))
        b="$(count_for "$OUT_DIR/${rr_label}_before.txt" "cpu$c")"
        a="$(count_for "$OUT_DIR/${rr_label}_after.txt" "cpu$c")"
        log_info "[$rr_label] cpu$c $s $e rc=$rc ${el}cs ${b:-?} ${a:-?}"
        if [ "$rc" -ne 0 ]; then
            test_result_record FAIL "[$rr_label] cpu$c pinned sleep exited rc=$rc"
        elif [ -z "$b" ] || [ -z "$a" ] || [ "$a" -le "$b" ]; then
            test_result_record FAIL "[$rr_label] cpu$c arch timer irq count did not advance (${b:-?} -> ${a:-?})"
        elif [ "$el" -lt $((rr_want - 2)) ] || [ "$el" -gt $((rr_want + SLEEP_TOLERANCE_CS)) ]; then
            test_result_record FAIL "[$rr_label] cpu$c elapsed ${el}cs outside $((rr_want - 2))..$((rr_want + SLEEP_TOLERANCE_CS))cs"
        else
            test_result_record PASS "[$rr_label] cpu$c elapsed ${el}cs, irq $b -> $a"
        fi
    done
    # Overlap proof: serial execution would take n*sleep.
    if [ "$rr_n" -gt 1 ]; then
        rr_wall=$((rr_t1 - rr_t0))
        if [ "$rr_wall" -lt $((rr_want * rr_n)) ]; then
            test_result_record PASS "[$rr_label] workers overlapped: wall ${rr_wall}cs < serial $((rr_want * rr_n))cs"
        else
            test_result_record FAIL "[$rr_label] workers did not overlap: wall ${rr_wall}cs >= serial $((rr_want * rr_n))cs"
        fi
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
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

if ! command -v taskset >/dev/null 2>&1; then
    test_result_finish SKIP "taskset not available; cannot pin concurrent timer clients"
fi
online="$(cat /sys/devices/system/cpu/online 2>/dev/null)"
cpus_all="$(at_online_cpus "${online:-0}")"
cpus=""
n=0
for c in $cpus_all; do
    [ "$n" -lt "$MAX_WORKERS" ] || break
    cpus="$cpus $c"
    n=$((n + 1))
done
log_info "Selection: online=$online workers=$n cpus=$cpus sleep=${SLEEP_SECONDS}s tol=${SLEEP_TOLERANCE_CS}cs bg_load=$BG_LOAD"
if [ -z "$(timer_counts)" ]; then
    test_result_finish FAIL "no arch timer line in $PROC_INTR; PPI not registered"
fi
if [ "$n" -lt 2 ]; then
    test_result_finish SKIP "only $n online CPU; concurrency across CPUs not possible"
fi

# shellcheck disable=SC2086
run_round idle $cpus

if [ "$BG_LOAD" = 1 ]; then
    for c in $cpus; do
        taskset -c "$c" sh -c 'while :; do :; done' &
        BG_PIDS="$BG_PIDS $!"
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
