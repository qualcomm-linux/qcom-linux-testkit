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

TESTNAME="Sched_EAS_Toggle_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=20
WORKLOAD_SECONDS=1
FINAL_SECONDS=8
LIGHT_GOAL=0.60
# Kernel-held memory (system_resource_snapshot kernel_kb, sampled after
# every iteration) must not grow steadily by more than MEM_GROWTH_KB over
# the iterations: system_resource_trend_growth scales the median and the
# trimmed mean of its per-iteration increments over the run and fails only
# when both exceed the limit, so a one-time allocation or a step of
# another kernel user does not count. File handles and tasks are
# system-wide counters that any other process moves, so they are logged
# only; the descriptors of this shell are checked on every iteration
# instead.
MEM_GROWTH_KB=20480

usage() {
    echo "Usage: $0 [--iterations N] [--workload-seconds S] [--final-seconds S] [--light-goal R] [--mem-growth-kb KB]"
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
            --iterations)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                ITERATIONS="$2"
                shift 2
                ;;
            --workload-seconds)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                WORKLOAD_SECONDS="$2"
                shift 2
                ;;
            --final-seconds)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                FINAL_SECONDS="$2"
                shift 2
                ;;
            --light-goal)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_decimal "$2" || return 1
                LIGHT_GOAL="$2"
                shift 2
                ;;
            --mem-growth-kb)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                MEM_GROWTH_KB="$2"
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

# final_judge <label> <file> <what>
# Record the verdict of one final placement run.
final_judge() {
    eas_judge "$2" expect_ratio "$LIGHT_GOAL"
    case $? in
        0) test_result_record PASS "after $i toggles $3 on the expected CPUs $EAS_EXPECT_CPUS with EAS=1: $EAS_JUDGE_NOTE" ;;
        1) test_result_record FAIL "after $i toggles $3 off the expected CPUs $EAS_EXPECT_CPUS with EAS=1 outside any busy interval: $EAS_JUDGE_NOTE ($EAS_EXPECT_NOTE)" ;;
        3) test_result_record SKIP "final EAS=1 $1 not judged, CPUs busier than $EAS_BUSY_MAX can make the root domain overutilized and bypass EAS: $EAS_JUDGE_NOTE" ;;
        *) test_result_record FAIL "final EAS=1 $1 output invalid (see $2): $EAS_JUDGE_NOTE" ;;
    esac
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
log_info "Selection: iterations=$ITERATIONS workload=${WORKLOAD_SECONDS}s final=${FINAL_SECONDS}s light_goal=$LIGHT_GOAL mem_growth_limit=${MEM_GROWTH_KB}kB"
caps0="$EAS_CAPS"
snap0="$(system_resource_snapshot)"
printf '0 %s\n' "$snap0" >"$OUT_DIR/resources.log"
fd0=0
shell_fd_count fd0
log_info "baseline $snap0 fds=$fd0"
log_info "iter state rc samples little_ratio cross_migrations fds"
i=0
while [ "$i" -lt "$ITERATIONS" ]; do
    i=$((i + 1))
    state=$((i % 2))
    if ! eas_set "$state"; then
        test_result_record FAIL "iteration $i: write $state or readback mismatch (value '$(eas_value)')"
        break
    fi
    out="$OUT_DIR/iter$i.txt"
    eas_workload light "$out" --duration "$WORKLOAD_SECONDS" --workers 2
    wrc=$?
    if [ "$wrc" -eq 4 ]; then
        test_result_record SKIP "toggle workload not run: $EAS_SKIP_REASON"
        break
    fi
    samples=$(kv_file_value "$out" samples)
    ratio=$(kv_file_value "$out" little_ratio)
    cross=$(kv_file_value "$out" cross_migrations)
    fds=0
    shell_fd_count fds
    printf '%s %s\n' "$i" "$(system_resource_snapshot)" >>"$OUT_DIR/resources.log"
    printf '%s %s %s %s %s %s %s\n' "$i" "$state" "$wrc" "${samples:-?}" "${ratio:-?}" "${cross:-?}" "$fds" >>"$OUT_DIR/iterations.txt"
    log_info "$i $state $wrc ${samples:-?} ${ratio:-?} ${cross:-?} $fds"
    if [ "$wrc" -ne 0 ] || ! is_unsigned_number "$samples" || [ "$samples" -eq 0 ]; then
        test_result_record FAIL "iteration $i: workload under EAS=$state failed (rc=$wrc samples='${samples:-}')"
        break
    fi
    if [ "$(eas_value)" != "$state" ]; then
        test_result_record FAIL "iteration $i: tunable changed to '$(eas_value)' while EAS=$state was set"
        break
    fi
    eas_build_caps
    if capdiff=$(eas_caps_diff "$caps0" "$EAS_CAPS"); then
        test_result_record FAIL "iteration $i: CPU capacities changed ($capdiff)"
        break
    fi
    if [ "$fds" -gt "$fd0" ]; then
        test_result_record FAIL "iteration $i: open file descriptors grew from $fd0 to $fds"
        break
    fi
done
if [ "$i" -eq "$ITERATIONS" ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_record PASS "$ITERATIONS toggle iterations: write, readback, workload, capacities and fds correct on every iteration"
fi
# Placement must still work after the toggling. With EAS=1 a light task's
# wakeups take find_energy_efficient_cpu() while the root domain is not
# overutilized, which puts it on the perf domain the energy model makes
# cheapest for it (see eas_em_domains), so its share of samples on those
# CPUs must reach LIGHT_GOAL. A light task settled on the big CPUs and then
# allowed everywhere must move there too: affine_move_task() leaves it on
# its big CPU, so only the EAS wakeup path moves it, which is what a kernel
# whose toggle left EAS off does not do.
if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ] && [ "${TEST_RESULT_SKIP_COUNT:-0}" -eq 0 ]; then
    eas_em_domains_observable "$OUT_DIR"
    em_rc=$?
    if [ "$em_rc" -ne 0 ]; then
        test_result_record SKIP "final EAS=1 placement not judged, the perf domain find_energy_efficient_cpu() prefers is not known, holds a maximum-capacity CPU or is not confirmed: $EAS_EXPECT_NOTE"
    elif ! eas_set 1; then
        test_result_record FAIL "cannot set sched_energy_aware=1 for the final placement run (value '$(eas_value)')"
    else
        eas_workload_idle light "$OUT_DIR/final.txt" --duration "$FINAL_SECONDS" --ramp "$EAS_LIGHT_SETTLE"
        rc=$?
        if [ "$rc" -eq 4 ]; then
            test_result_record SKIP "final EAS=1 placement not judged: $EAS_SKIP_REASON"
        elif [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
            test_result_record FAIL "final EAS=1 light placement client failed (rc=$rc, see $OUT_DIR/final.txt)"
        else
            final_judge "light placement" "$OUT_DIR/final.txt" "a light task ran"
            eas_workload_idle widen "$OUT_DIR/final-widen.txt" --settle-ms 200 --window-ms $((FINAL_SECONDS * 1000))
            rc=$?
            if [ "$rc" -eq 4 ]; then
                test_result_record SKIP "final EAS=1 widen placement not judged: $EAS_SKIP_REASON"
            elif [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
                test_result_record FAIL "final EAS=1 widen placement client failed (rc=$rc, see $OUT_DIR/final-widen.txt)"
            else
                final_judge "widen placement" "$OUT_DIR/final-widen.txt" "a light task settled on the big CPUs and then allowed everywhere ran"
            fi
        fi
    fi
fi
snap1="$(system_resource_snapshot)"
printf 'end %s\n' "$snap1" >>"$OUT_DIR/resources.log"
log_info "final $snap1"
log_info "Resources over the whole run (file handles and tasks are system-wide, logged only): $(system_resource_summary "$snap0" "$snap1")"
RESOURCES="$OUT_DIR/resources.log"
trend=$(system_resource_trend_growth kernel_kb "$RESOURCES" "$MEM_GROWTH_KB" iteration)
case $? in
    0) test_result_record PASS "kernel-held memory has no steady growth over $i iterations: kernel_kb $trend, not both above +$MEM_GROWTH_KB kB" ;;
    1)
        log_file_with_label "resources" "$RESOURCES" 60
        test_result_record FAIL "kernel-held memory grew steadily over $i iterations: kernel_kb $trend, both above +$MEM_GROWTH_KB kB, iteration:kB $(system_resource_series_field "$RESOURCES" kernel_kb): toggling may leak, see $RESOURCES"
        ;;
    *) test_result_record SKIP "kernel-held memory growth is not judged: fewer than 2 increments with a readable kernel_kb in $RESOURCES, raise --iterations" ;;
esac
eas_restore
if [ "$(eas_value)" != "$EAS_ORIG" ]; then
    test_result_record FAIL "sched_energy_aware not restored: now '$(eas_value)', original '$EAS_ORIG'"
fi
eas_kernel_log_check "$OUT_DIR"
case $? in
    0) test_result_record PASS "no scheduler or energy model kernel faults across the toggles" ;;
    1) test_result_record FAIL "scheduler/energy model kernel faults across the toggles (first counted block: ${EAS_KLOG_FIRST:-?}; see EAS-KERNEL-SCAN and EAS-KERNEL-FAULT above, $OUT_DIR/kernel-faults.log)" ;;
esac
if [ "${TEST_RESULT_SKIP_COUNT:-0}" -gt 0 ]; then
    test_result_finish_skip_unless_failed "$TEST_RESULT_FIRST_SKIP"
fi
test_result_finish
