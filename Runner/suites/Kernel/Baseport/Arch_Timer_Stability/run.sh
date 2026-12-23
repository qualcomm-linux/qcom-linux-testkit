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

TESTNAME="Arch_Timer_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$SCRIPT_DIR/results"
ITERATIONS="${ITERATIONS:-20}"
SLEEP_SECONDS="${SLEEP_SECONDS:-1}"
SLEEP_TOLERANCE_CS="${SLEEP_TOLERANCE_CS:-50}"
MEM_GROWTH_KB="${MEM_GROWTH_KB:-20480}"
PROC_INTR="${ARCH_TIMER_PROC_INTR:-/proc/interrupts}"

usage() {
    echo "Usage: $0 [--iterations N] [--sleep-seconds N] [--tolerance-cs N] [--mem-growth-kb N]"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --iterations|--sleep-seconds|--tolerance-cs|--mem-growth-kb)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --sleep-seconds) SLEEP_SECONDS="$2" ;;
                    --tolerance-cs) SLEEP_TOLERANCE_CS="$2" ;;
                    *) MEM_GROWTH_KB="$2" ;;
                esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
}

on_signal() {
    test_result_finish FAIL "$TESTNAME interrupted by signal"
}

# mem_avail_kb / fd_count / proc_count: resource health probes.
mem_avail_kb() {
    awk '/^MemAvailable:/ { print $2 }' /proc/meminfo
}
fd_count() {
    n=0
    for f in /proc/"$$"/fd/*; do
        [ -e "$f" ] && n=$((n + 1))
    done
    echo "$n"
}
proc_count() {
    n=0
    for f in /proc/[0-9]*; do
        [ -d "$f" ] && n=$((n + 1))
    done
    echo "$n"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap on_signal HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

if ! command -v taskset >/dev/null 2>&1; then
    test_result_finish SKIP "taskset not available; cannot pin timer clients"
fi
online="$(cat /sys/devices/system/cpu/online 2>/dev/null)"
cpus="$(at_online_cpus "${online:-0}")"
ncpu=0
for c in $cpus; do ncpu=$((ncpu + 1)); done
if [ -z "$(timer_counts)" ]; then
    test_result_finish FAIL "no arch timer line in $PROC_INTR; PPI not registered"
fi
log_info "Selection: iterations=$ITERATIONS sleep=${SLEEP_SECONDS}s tol=${SLEEP_TOLERANCE_CS}cs online=$online mem_growth_limit=${MEM_GROWTH_KB}kB"

mem0="$(mem_avail_kb)"
fd0="$(fd_count)"
pr0="$(proc_count)"
want=$((SLEEP_SECONDS * 100))
log_info "baseline MemAvailable=${mem0}kB fds=$fd0 procs=$pr0"
log_info "iter cpu elapsed_cs irq_before irq_after clocksource"
i=0
while [ "$i" -lt "$ITERATIONS" ]; do
    i=$((i + 1))
    k=$(( (i - 1) % ncpu + 1 ))
    c="$(echo "$cpus" | awk -v k="$k" '{ print $k }')"
    timer_counts >"$OUT_DIR/it_b.txt"
    t0="$(uptime_cs)"
    if ! taskset -c "$c" sleep "$SLEEP_SECONDS"; then
        test_result_record FAIL "iteration $i: pinned sleep on cpu$c failed"
        break
    fi
    t1="$(uptime_cs)"
    timer_counts >"$OUT_DIR/it_a.txt"
    b="$(count_for "$OUT_DIR/it_b.txt" "cpu$c")"
    a="$(count_for "$OUT_DIR/it_a.txt" "cpu$c")"
    el=$((t1 - t0))
    cs="$(cat /sys/devices/system/clocksource/clocksource0/current_clocksource 2>/dev/null)"
    log_info "$i cpu$c $el ${b:-?} ${a:-?} $cs"
    if [ -z "$b" ] || [ -z "$a" ] || [ "$a" -le "$b" ]; then
        test_result_record FAIL "iteration $i: cpu$c arch timer irq did not advance (${b:-?} -> ${a:-?})"
        break
    fi
    if [ "$el" -lt $((want - 2)) ] || [ "$el" -gt $((want + SLEEP_TOLERANCE_CS)) ]; then
        test_result_record FAIL "iteration $i: cpu$c elapsed ${el}cs outside $((want - 2))..$((want + SLEEP_TOLERANCE_CS))cs"
        break
    fi
    case "$cs" in
        arch_sys_counter|arch_mem_counter) : ;;
        *) test_result_record FAIL "iteration $i: clocksource changed to '$cs'"; break ;;
    esac
done
if [ "$i" -eq "$ITERATIONS" ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_record PASS "$ITERATIONS iterations: irq advanced and sleep accurate on every iteration"
fi

mem1="$(mem_avail_kb)"
fd1="$(fd_count)"
pr1="$(proc_count)"
log_info "final MemAvailable=${mem1}kB fds=$fd1 procs=$pr1"
if [ "$fd1" -gt "$fd0" ]; then
    test_result_record FAIL "open fd count grew $fd0 -> $fd1"
else
    test_result_record PASS "open fds stable ($fd0 -> $fd1)"
fi
if [ "$pr1" -gt $((pr0 + 5)) ]; then
    test_result_record FAIL "process count grew $pr0 -> $pr1"
else
    test_result_record PASS "process count stable ($pr0 -> $pr1)"
fi
if [ $((mem0 - mem1)) -gt "$MEM_GROWTH_KB" ]; then
    test_result_record FAIL "MemAvailable fell $((mem0 - mem1))kB (limit ${MEM_GROWTH_KB}kB)"
else
    test_result_record PASS "MemAvailable change $((mem0 - mem1))kB within ${MEM_GROWTH_KB}kB"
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
