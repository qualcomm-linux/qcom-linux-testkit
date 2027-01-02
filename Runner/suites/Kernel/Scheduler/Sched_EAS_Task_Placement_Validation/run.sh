#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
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
. "$TOOLS/lib_eas.sh"

TESTNAME="Sched_EAS_Task_Placement_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=3
DURATION=8
LIGHT_GOAL=0.60
WINDOW_MS=2000
SETTLE_MS=200
WIDEN_GOAL=0.60

usage() {
    echo "Usage: $0 [--iterations N] [--duration S] [--light-goal R] [--window-ms MS] [--settle-ms MS] [--widen-goal R] [--busy-max R]"
}

# parse_args <arguments...>
# Validate the numeric options; return 1 on anything unsupported.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --iterations|--duration|--window-ms|--settle-ms)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --duration) DURATION="$2" ;;
                    --window-ms) WINDOW_MS="$2" ;;
                    --settle-ms) SETTLE_MS="$2" ;;
                esac
                shift 2
                ;;
            --light-goal|--widen-goal)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_decimal "$2" || return 1
                case "$1" in
                    --light-goal) LIGHT_GOAL="$2" ;;
                    --widen-goal) WIDEN_GOAL="$2" ;;
                esac
                shift 2
                ;;
            --busy-max)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_decimal "$2" && decimal_greater_than "$2" 0 && decimal_at_least 1 "$2" || return 1
                EAS_BUSY_MAX="$2"
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
    return 0
}

on_signal() {
    test_result_finish FAIL "$TESTNAME interrupted by signal"
}

# finish_checks
# Restore the tunable, judge the kernel log of the run and add the leak
# attribution to a placement FAIL. Called before every final verdict.
finish_checks() {
    eas_restore || test_result_record FAIL "sched_energy_aware not restored: now '$(eas_value)', original '$EAS_ORIG'"
    eas_kernel_log_check "$OUT_DIR"
    case $? in
        0) log_info "No new scheduler or energy model kernel faults" ;;
        1) test_result_record FAIL "scheduler/energy model kernel faults during placement runs (first counted block: ${EAS_KLOG_FIRST:-?}; see EAS-KERNEL-SCAN and EAS-KERNEL-FAULT above, $OUT_DIR/kernel-faults.log)" ;;
    esac
    if [ "$bad" -gt 0 ] && [ -n "$EAS_LEAK_NOTE" ]; then
        log_warn "Placement misses on a kernel with $EAS_LEAK_NOTE"
    fi
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap on_signal HUP INT TERM
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=eas_cleanup
trap eas_cleanup 0
if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 awk sed grep sort tr wc ls; then
    test_result_finish SKIP "python3 or a basic utility needed by the placement client is unavailable"
fi
# Seed the clock before the first test step: a board can boot at 1970 or at
# the image build date, and the console, the kernel log and the evidence
# names are matched by wall-clock time. Durations use the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is not plausible and could not be seeded, log timestamps may not match the job"
wait_for_time_sync || log_info "Continuing without a synchronized clock"
log_info "Clock: $(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
if ! eas_preflight "$OUT_DIR"; then
    test_result_finish SKIP "$EAS_SKIP_REASON"
fi
eas_save_orig
log_info "Original sched_energy_aware=$EAS_ORIG nproc=$(nproc 2>/dev/null) kernel=$(uname -r)"
eas_log_mark
bad=0
# find_energy_efficient_cpu() places a waking task on the CPU whose perf
# domain the energy model estimates cheapest for it, among the CPUs it fits
# (util_fits_cpu()). eas_em_domains derives that domain for a light task from
# the energy model costs and the per-CPU utilization, and
# eas_em_domains_observable takes the snapshot again while that domain holds
# a maximum-capacity CPU, until two consecutive snapshots agree on one below
# it. Without readable costs, or when no such domain is confirmed (one
# domain for all CPUs, or a cheaper big domain), placement by capacity
# cannot be judged.
eas_em_domains_observable "$OUT_DIR"
case $? in
    0) ;;
    1)
        finish_checks
        test_result_finish_skip_unless_failed "placement not judged, the perf domain find_energy_efficient_cpu() prefers is unknown: $EAS_EXPECT_NOTE"
        ;;
    *)
        finish_checks
        test_result_finish_skip_unless_failed "placement not judged, placement by capacity is not observable: $EAS_EXPECT_NOTE"
        ;;
esac
settle_ok=$(awk -v s="$EAS_LIGHT_SETTLE" -v d="$DURATION" 'BEGIN { print (s < d) ? 1 : 0 }')
[ "$settle_ok" -eq 1 ] || test_result_finish FAIL "invalid --duration $DURATION: must be longer than the ${EAS_LIGHT_SETTLE}s light settle window"
need=$((ITERATIONS / 2 + 1))
log_info "Selection: iterations=$ITERATIONS duration=${DURATION}s light_settle=${EAS_LIGHT_SETTLE}s light_goal=$LIGHT_GOAL window=${WINDOW_MS}ms settle=${SETTLE_MS}ms widen_goal=$WIDEN_GOAL busy_max=$EAS_BUSY_MAX idle_wait=${EAS_IDLE_WAIT}s min_clean=$EAS_MIN_CLEAN judged_needed=$need"
log_info "Little CPUs: capacity < $EAS_CAP_MAX, big CPUs: capacity == $EAS_CAP_MAX, expected CPUs: $EAS_EXPECT_CPUS"
log_info "Asserted with EAS=1 while no CPU is busier than $EAS_BUSY_MAX, every judged iteration: light task wakeups on the expected CPUs (light_ratio), and a light task settled on the big CPUs moving to them once its affinity is widened (widen_move)"

good=0
busy_iters=0
attempt=0
# An iteration that could not be judged because of background load is
# retried, up to ITERATIONS extra attempts. Every judged iteration counts:
# one miss is a FAIL.
while [ $((good + bad)) -lt "$ITERATIONS" ] && [ "$attempt" -lt $((ITERATIONS * 2)) ]; do
    attempt=$((attempt + 1))
    i="$attempt"
    IDIR="$OUT_DIR/iter$i"
    mkdir -p "$IDIR" || test_result_finish FAIL "cannot create $IDIR"
    EAS_FAILED=""
    EAS_NOT_JUDGED=""
    eas_set 1 || test_result_finish FAIL "iteration $i: sched_energy_aware=1 write or readback mismatch"

    # A light task started with the run. The first EAS_LIGHT_SETTLE seconds
    # are not counted, while the initial utilization of the fork decays.
    LIGHT="$IDIR/light.txt"
    eas_workload_idle light "$LIGHT" --duration "$DURATION" --ramp "$EAS_LIGHT_SETTLE"
    rc=$?
    if [ "$rc" -eq 4 ]; then
        finish_checks
        test_result_finish_skip_unless_failed "$EAS_SKIP_REASON"
    fi
    [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || test_result_finish FAIL "iteration $i: light placement client failed (see $LIGHT)"
    eas_judge_append light_ratio "$LIGHT" expect_ratio "$LIGHT_GOAL"

    # A light task settled on the big CPUs, then allowed everywhere. The
    # affinity change leaves it on its big CPU (affine_move_task() moves it
    # only when that CPU is no longer allowed), so its next WF_TTWU wakeups
    # take find_energy_efficient_cpu(), which compares prev_cpu with the best
    # CPU of every perf domain and moves it to the cheaper expected domain.
    # This is the check EAS=0 does not pass: select_idle_sibling() keeps the
    # idle prev_cpu.
    WIDEN="$IDIR/widen.txt"
    eas_workload_idle widen "$WIDEN" --settle-ms "$SETTLE_MS" --window-ms "$WINDOW_MS"
    rc=$?
    if [ "$rc" -eq 4 ]; then
        finish_checks
        test_result_finish_skip_unless_failed "$EAS_SKIP_REASON"
    fi
    [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || test_result_finish FAIL "iteration $i: affinity-widen client failed (see $WIDEN)"
    eas_judge_append widen_move "$WIDEN" expect_ratio "$WIDEN_GOAL"

    log_info "KPI iter=$i light_expect_ratio=$(kv_file_value "$LIGHT" expect_ratio none) clean=$(kv_file_value "$LIGHT" clean_expect_ratio none) little_ratio=$(kv_file_value "$LIGHT" little_ratio none) per_cpu=$(kv_file_value "$LIGHT" per_cpu none) unit=ratio"
    log_info "KPI iter=$i widen_expect_ratio=$(kv_file_value "$WIDEN" expect_ratio none) first_expect_ms=$(kv_file_value "$WIDEN" first_expect_ms none) first_expect_wakeups=$(kv_file_value "$WIDEN" first_expect_wakeups none) cpu_before=$(kv_file_value "$WIDEN" cpu_before_widen none) cpu_after=$(kv_file_value "$WIDEN" cpu_after_widen none) unit=ratio"
    if [ -n "$EAS_FAILED" ]; then
        bad=$((bad + 1))
        test_result_record FAIL "iteration $i: placement missed the expected CPUs $EAS_EXPECT_CPUS outside any busy interval:$EAS_FAILED ($EAS_EXPECT_NOTE)"
    elif [ -n "$EAS_NOT_JUDGED" ]; then
        busy_iters=$((busy_iters + 1))
        log_warn "iteration $i: not judged, background load:$EAS_NOT_JUDGED"
        printf '%s %s\n' "$i" "$EAS_NOT_JUDGED" >>"$OUT_DIR/busy-iterations.txt"
    else
        good=$((good + 1))
        test_result_record PASS "iteration $i: light_ratio and widen_move held on the expected CPUs $EAS_EXPECT_CPUS"
    fi
done
finish_checks
ran=$((good + bad))
if [ "$bad" -eq 0 ] && [ "$good" -lt "$need" ]; then
    test_result_finish_skip_unless_failed "only $ran of $ITERATIONS iterations judged in $attempt attempts, $need needed. CPUs busier than $EAS_BUSY_MAX can make the root domain overutilized, which bypasses EAS: $(eas_join "$OUT_DIR/busy-iterations.txt")"
fi
test_result_finish
