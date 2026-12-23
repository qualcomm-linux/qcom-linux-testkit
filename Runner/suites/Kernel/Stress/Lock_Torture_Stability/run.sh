#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Lock_Torture_Stability: repeated locktorture load/run/unload cycles with resource health checks.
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
. "$TOOLS/lib_locktorture.sh"

TESTNAME="Lock_Torture_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=6
ITER_SECONDS=10
STAT_INTERVAL=3
TYPES="spin_lock spin_lock_irq rw_lock mutex_lock"
WRITERS=auto
MEM_GROWTH_KB=10240
TASK_GROWTH=64

usage() {
    echo "Usage: $0 [--iterations V] [--iter-seconds V] [--stat-interval V] [--types V] [--writers V] [--mem-growth-kb V] [--task-growth V]"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --iterations)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                ITERATIONS="$2"
                shift 2
                ;;
            --iter-seconds)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                ITER_SECONDS="$2"
                shift 2
                ;;
            --stat-interval)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                STAT_INTERVAL="$2"
                shift 2
                ;;
            --types)
                [ "$#" -ge 2 ] || return 1
                [ -n "$2" ] || return 1
                TYPES="$2"
                shift 2
                ;;
            --writers)
                [ "$#" -ge 2 ] || return 1
                [ -n "$2" ] || return 1
                WRITERS="$2"
                shift 2
                ;;
            --mem-growth-kb)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" || return 1
                MEM_GROWTH_KB="$2"
                shift 2
                ;;
            --task-growth)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" || return 1
                TASK_GROWTH="$2"
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
}

# Remove everything the test started: background load, then the module.
suite_cleanup() {
    :
    lt_unload || { log_warn "locktorture is still loaded after cleanup"; return 1; }
    return 0
}

on_signal() {
    test_result_finish FAIL "$TESTNAME interrupted by signal"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=suite_cleanup
trap on_signal HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
# shellcheck disable=SC2034
LT_OUT="$OUT_DIR"
log_info "Evidence: $OUT_DIR"
lt_prepare
ncpu=$(get_online_cpus | wc -l | tr -d " ")
if ! is_unsigned_number "$ncpu" || [ "$ncpu" -le 0 ]; then
    test_result_finish FAIL "no online CPU listed in /sys/devices/system/cpu/online"
fi
scan_dmesg_errors "$OUT_DIR/pre" "$LT_MODULE_REGEX" >/dev/null 2>&1 || true
if [ "${DMESG_ACCESS_STATUS:-unknown}" != available ]; then
    test_result_finish SKIP "kernel log evidence unavailable status=${DMESG_ACCESS_STATUS:-unknown}"
fi
case "$WRITERS" in
    auto) ;;
    *[!0-9]*|0*) test_result_finish FAIL "invalid --writers value: $WRITERS (auto or a positive number)" ;;
esac
if [ "$WRITERS" = auto ]; then
    WRITERS=$(lt_default_writers "$ncpu")
fi
log_info "Selection: iterations=$ITERATIONS iter_seconds=$ITER_SECONDS types=$TYPES writers=$WRITERS mem_growth_limit=${MEM_GROWTH_KB}kB task_growth_limit=$TASK_GROWTH online_cpus=$ncpu kernel=$(uname -r)"

# shellcheck disable=SC2086
set -- $TYPES
ntypes=$#
snap0=$(system_resource_snapshot)
log_info "baseline $snap0"
: >"$OUT_DIR/series.txt"
: >"$OUT_DIR/iterations.txt"
log_info "iter type end writes write_fail stats elapsed kernel_kb tasks"
i=0
failed=0
while [ "$i" -lt "$ITERATIONS" ]; do
    i=$((i + 1))
    idx=$(( (i - 1) % ntypes + 1 ))
    t=$(echo "$TYPES" | awk -v k="$idx" '{ print $k }')
    tag="iter$i"
    lt_run "$t" "$ITER_SECONDS" "$WRITERS" - "$STAT_INTERVAL" "$tag"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        test_result_record FAIL "iteration $i ($t): locktorture did not run (rc=$rc modprobe=$LT_RC)"
        failed=1
        break
    fi
    snap=$(system_resource_snapshot)
    echo "$i $snap" >>"$OUT_DIR/series.txt"
    printf '%s %s %s %s %s %s %s %s %s\n' "$i" "$t" "${LT_END:-none}" "${LT_WRITES:-?}" "${LT_WFAIL:-?}" "$LT_STATS" "$LT_ELAPSED" "$(system_resource_field "$snap" kernel_kb)" "$(system_resource_field "$snap" tasks)" | tee -a "$OUT_DIR/iterations.txt"
    if ! lt_judge "$tag" "$ITER_SECONDS" "$STAT_INTERVAL" "iteration $i $t"; then
        failed=1
        break
    fi
    if lt_loaded; then
        test_result_record FAIL "iteration $i: locktorture still loaded after rmmod"
        failed=1
        break
    fi
done
if [ "$failed" -eq 0 ]; then
    test_result_record PASS "$ITERATIONS cycles: every cycle ended SUCCESS with writes and no attributed fault"
fi
snap1=$(system_resource_snapshot)
log_info "final $snap1"
log_info "MemAvailable change $(( $(system_resource_field "$snap0" mem_available_kb) - $(system_resource_field "$snap1" mem_available_kb) ))kB (reported, not judged)"
t0=$(system_resource_field "$snap0" tasks)
t1=$(system_resource_field "$snap1" tasks)
if is_unsigned_number "$t0" && is_unsigned_number "$t1"; then
    if [ $((t1 - t0)) -gt "$TASK_GROWTH" ]; then
        test_result_record FAIL "scheduling entities grew $t0 -> $t1 (> $TASK_GROWTH) after all modules were unloaded: torture kthreads leaked"
    else
        test_result_record PASS "scheduling entities $t0 -> $t1 after unload"
    fi
else
    log_warn "task count unreadable ($t0 -> $t1), not judged"
fi
if [ "$i" -ge 3 ]; then
    trend=$(system_resource_trend_growth kernel_kb "$OUT_DIR/series.txt" "$MEM_GROWTH_KB" cycle)
    rc=$?
    case "$rc" in
        0) test_result_record PASS "kernel memory trend within ${MEM_GROWTH_KB}kB: $trend" ;;
        1) test_result_record FAIL "kernel memory grows steadily across cycles: $trend" ;;
        *) log_warn "kernel memory trend not judged (rc=$rc)" ;;
    esac
else
    log_info "kernel memory trend needs at least 3 cycles, ran $i"
fi
test_result_finish
