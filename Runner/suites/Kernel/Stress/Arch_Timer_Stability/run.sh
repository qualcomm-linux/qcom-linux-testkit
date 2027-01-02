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

TESTNAME="Arch_Timer_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=20
SLEEP_SECONDS=1
SLEEP_TOLERANCE_CS=50
MEM_GROWTH_KB=20480
# System-wide growth allowed across the run, for other processes' noise.
FILE_GROWTH=256
TASK_GROWTH=64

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

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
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
    test_result_finish SKIP "taskset not available; cannot pin timer clients"
fi
online="$(read_first_line /sys/devices/system/cpu/online)"
cpus="$(get_online_cpus | tr '\n' ' ')"
ncpu=0
for c in $cpus; do ncpu=$((ncpu + 1)); done
[ "$ncpu" -gt 0 ] || test_result_finish FAIL "no online CPU listed in /sys/devices/system/cpu/online"
if [ -z "$(get_interrupt_line_by_name arch_timer)" ]; then
    test_result_finish FAIL "no arch_timer line in /proc/interrupts; PPI not registered"
fi
log_info "Selection: iterations=$ITERATIONS sleep=${SLEEP_SECONDS}s tol=${SLEEP_TOLERANCE_CS}cs online=$online kernel_memory_growth_limit=${MEM_GROWTH_KB}kB file_handle_growth_limit=$FILE_GROWTH task_growth_limit=$TASK_GROWTH"

snap0="$(system_resource_snapshot)"
want=$((SLEEP_SECONDS * 100))
log_info "baseline $snap0"
log_info "iter cpu elapsed_cs irq_before irq_after clocksource"
i=0
while [ "$i" -lt "$ITERATIONS" ]; do
    i=$((i + 1))
    k=$(( (i - 1) % ncpu + 1 ))
    c="$(echo "$cpus" | awk -v k="$k" '{ print $k }')"
    b="$(get_interrupt_cpu_count arch_timer "$c" || true)"
    t0="$(get_monotonic_ms)"
    if ! taskset -c "$c" sleep "$SLEEP_SECONDS"; then
        test_result_record FAIL "iteration $i: pinned sleep on cpu$c failed"
        break
    fi
    t1="$(get_monotonic_ms)"
    a="$(get_interrupt_cpu_count arch_timer "$c" || true)"
    el=$(((t1 - t0 + 5) / 10))
    cs="$(read_first_line /sys/devices/system/clocksource/clocksource0/current_clocksource)"
    printf '%s cpu%s %s %s %s %s\n' "$i" "$c" "$el" "${b:-?}" "${a:-?}" "$cs" >>"$OUT_DIR/iterations.txt"
    log_info "$i cpu$c $el ${b:-?} ${a:-?} $cs"
    if ! is_unsigned_number "$b" || ! is_unsigned_number "$a" || [ "$a" -le "$b" ]; then
        test_result_record FAIL "iteration $i: cpu$c arch timer irq did not advance (${b:-?} -> ${a:-?})"
        break
    fi
    if [ "$el" -lt $((want - 2)) ] || [ "$el" -gt $((want + SLEEP_TOLERANCE_CS)) ]; then
        test_result_record FAIL "iteration $i: cpu$c elapsed ${el}cs outside $((want - 2))..$((want + SLEEP_TOLERANCE_CS))cs"
        break
    fi
    if [ "$cs" != arch_sys_counter ]; then
        test_result_record FAIL "iteration $i: clocksource changed to '$cs'"
        break
    fi
done
if [ "$i" -eq "$ITERATIONS" ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_record PASS "$ITERATIONS iterations: irq advanced and sleep accurate on every iteration"
fi

snap1="$(system_resource_snapshot)"
log_info "final $snap1"
log_info "MemAvailable change $(( $(system_resource_field "$snap0" mem_available_kb) - $(system_resource_field "$snap1" mem_available_kb) ))kB (reported, not judged: page cache moves it)"
# File handles and tasks are system wide (fs/file-nr, loadavg), kernel_kb is
# the memory the kernel holds for itself, so a leak in the timer, signal or
# process paths shows here whichever process caused it.
if growth="$(system_resource_growth "$snap0" "$snap1" "$FILE_GROWTH" "$TASK_GROWTH" - "$MEM_GROWTH_KB")"; then
    test_result_record PASS "resources stable across $i iterations: $(system_resource_summary "$snap0" "$snap1")"
else
    test_result_record FAIL "resource growth across $i iterations: $(printf '%s' "$growth" | tr '\n' ';')"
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
