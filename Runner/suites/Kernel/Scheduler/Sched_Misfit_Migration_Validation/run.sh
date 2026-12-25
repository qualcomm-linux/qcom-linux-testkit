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

TESTNAME="Sched_Misfit_Migration_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=3
DURATION=6
RAMP=2
PIN_MS=500
HEAVY_GOAL=0.80

usage() {
    echo "Usage: $0 [--iterations N] [--duration S] [--ramp S] [--pin-ms MS] [--heavy-goal R] [--busy-max R]"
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
            --iterations|--duration|--pin-ms)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --duration) DURATION="$2" ;;
                    --pin-ms) PIN_MS="$2" ;;
                esac
                shift 2
                ;;
            --ramp)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" || return 1
                RAMP="$2"
                shift 2
                ;;
            --heavy-goal)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_decimal "$2" || return 1
                HEAVY_GOAL="$2"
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
# Restore the EAS tunable when it was changed and judge the kernel log of
# the run. Called before every final verdict.
finish_checks() {
    eas_restore || test_result_record FAIL "sched_energy_aware not restored: now '$(eas_value)', original '$EAS_ORIG'"
    eas_kernel_log_check "$OUT_DIR"
    case $? in
        0) log_info "No new scheduler kernel faults" ;;
        1) test_result_record FAIL "scheduler kernel faults during the heavy runs (first counted block: ${EAS_KLOG_FIRST:-?}; see EAS-KERNEL-SCAN and EAS-KERNEL-FAULT above, $OUT_DIR/kernel-faults.log)" ;;
    esac
}

# judge_heavy <label> <file> <pinned 0|1>
# Judge one heavy run: worker0 big_ratio after RAMP >= HEAVY_GOAL, and for a
# pinned start a first sample on a maximum-capacity CPU after the widen.
# A miss while foreign threads took every maximum-capacity CPU after the
# ramp (eas_foreign_note) is not judged. Appends to RUN_FAILED or
# RUN_NOT_JUDGED.
judge_heavy() {
    if [ "$(kv_file_value "$2" precheck)" = busy ]; then
        RUN_NOT_JUDGED="$RUN_NOT_JUDGED $1($(eas_busy_note "$2"))"
        return 0
    fi
    jh_err=$(kv_file_value "$2" worker0_error)
    jh_ratio=$(kv_file_value "$2" worker0_big_ratio)
    jh_samples=$(kv_file_value "$2" worker0_samples)
    jh_first=$(kv_file_value "$2" worker0_first_big_ms none)
    log_info "$1: samples=${jh_samples:-?} big_ratio=${jh_ratio:-?} first_big_ms=$jh_first per_cpu=$(kv_file_value "$2" worker0_per_cpu none) goal=$HEAVY_GOAL $(eas_foreign_summary "$2")"
    if [ -n "$jh_err" ] || ! is_unsigned_number "$jh_samples" || [ "$jh_samples" -eq 0 ] || ! is_unsigned_decimal "$jh_ratio"; then
        RUN_FAILED="$RUN_FAILED $1(no valid data: ${jh_err:-samples=${jh_samples:-none} big_ratio=${jh_ratio:-none}})"
        return 0
    fi
    jh_miss=""
    if [ "$3" -eq 1 ] && ! is_unsigned_decimal "$jh_first"; then
        jh_miss="never ran on a capacity $EAS_CAP_MAX CPU after the affinity was widened, big_ratio=$jh_ratio"
    elif ! decimal_at_least "$jh_ratio" "$HEAVY_GOAL"; then
        jh_miss="big_ratio=$jh_ratio goal=$HEAVY_GOAL first_big_ms=$jh_first"
    fi
    [ -n "$jh_miss" ] || return 0
    if jh_foreign=$(eas_foreign_note "$2" 1); then
        RUN_NOT_JUDGED="$RUN_NOT_JUDGED $1($jh_miss, $jh_foreign)"
    else
        RUN_FAILED="$RUN_FAILED $1($jh_miss)"
    fi
    return 0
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
[ "$RAMP" -lt "$DURATION" ] || test_result_finish FAIL "invalid --ramp $RAMP: must be shorter than --duration $DURATION"
# Seed the clock before the first test step: a board can boot at 1970 or at
# the image build date, and the console, the kernel log and the evidence
# names are matched by wall-clock time. Durations use the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is not plausible and could not be seeded, log timestamps may not match the job"
wait_for_time_sync || log_info "Continuing without a synchronized clock"
log_info "Clock: $(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
# shellcheck disable=SC2034 # Read by eas_errfile in lib_eas.sh.
EAS_OUT_DIR="$OUT_DIR"
if ! eas_build_caps; then
    test_result_finish SKIP "No cpu_capacity attribute under $EAS_CPU_ROOT"
fi
log_info "CPU capacities: $EAS_CAPS (min=$EAS_CAP_MIN max=$EAS_CAP_MAX)"
if [ "$EAS_CAP_MIN" = "$EAS_CAP_MAX" ]; then
    test_result_finish SKIP "CPU capacities are symmetric ($EAS_CAP_MAX), a misfit task has no bigger CPU to move to"
fi
# Misfit load balancing pulls a task only to a CPU whose capacity is more
# than about 5% above its current one (capacity_greater() in fair.c,
# cap * 1024 > other * 1078).
next_cap=$(eas_cap_below_max)
if [ $((EAS_CAP_MAX * 1024)) -le $((next_cap * 1078)) ]; then
    test_result_finish SKIP "misfit migration to the capacity $EAS_CAP_MAX CPUs is not guaranteed: it is not more than 5% above the next capacity $next_cap (capacity_greater())"
fi
# Misfit migration does not depend on EAS, so both tunable states are
# judged when the tunable is there. sched_energy_aware reads empty when EAS
# is not possible (sched_energy_aware_handler()).
STATES="current"
case "$(eas_value)" in
    0|1)
        eas_save_orig
        STATES="1 0"
        ;;
esac
eas_log_mark
need=$((ITERATIONS / 2 + 1))
log_info "Selection: iterations=$ITERATIONS duration=${DURATION}s ramp=${RAMP}s pin=${PIN_MS}ms heavy_goal=$HEAVY_GOAL busy_max=$EAS_BUSY_MAX idle_wait=${EAS_IDLE_WAIT}s eas_states=$STATES next_capacity=$next_cap judged_needed=$need"
log_info "Asserted per EAS state: a 100% busy task runs on capacity $EAS_CAP_MAX CPUs after RAMP (heavy_free), and a 100% busy task started pinned to the capacity $EAS_CAP_MIN CPUs reaches them after its affinity is widened (heavy_pinned)"

good=0
bad=0
attempt=0
while [ $((good + bad)) -lt "$ITERATIONS" ] && [ "$attempt" -lt $((ITERATIONS * 2)) ]; do
    attempt=$((attempt + 1))
    i="$attempt"
    IDIR="$OUT_DIR/iter$i"
    mkdir -p "$IDIR" || test_result_finish FAIL "cannot create $IDIR"
    RUN_FAILED=""
    RUN_NOT_JUDGED=""
    for state in $STATES; do
        if [ "$state" != current ]; then
            eas_set "$state" || test_result_finish FAIL "iteration $i: sched_energy_aware=$state write or readback mismatch"
        fi
        # A 100% busy task does not fit a CPU below the maximum capacity
        # (task_fits_cpu()), so update_misfit_status() marks it misfit and
        # misfit load balancing moves it to a bigger CPU.
        for kind in free pinned; do
            out="$IDIR/heavy-$kind-eas$state.txt"
            pin=0
            [ "$kind" = pinned ] && pin="$PIN_MS"
            eas_workload heavy "$out" --duration "$DURATION" --ramp "$RAMP" --start-min-ms "$pin" \
                --busy-max "$EAS_BUSY_MAX" --idle-wait "$EAS_IDLE_WAIT"
            rc=$?
            if [ "$rc" -eq 4 ]; then
                finish_checks
                test_result_finish_skip_unless_failed "$EAS_SKIP_REASON"
            fi
            [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ] || [ "$rc" -eq 3 ] || test_result_finish FAIL "iteration $i: heavy client failed with rc=$rc (see $out)"
            if [ "$kind" = pinned ]; then
                judge_heavy "heavy_pinned(eas=$state)" "$out" 1
            else
                judge_heavy "heavy_free(eas=$state)" "$out" 0
            fi
        done
    done
    if [ -n "$RUN_FAILED" ]; then
        bad=$((bad + 1))
        test_result_record FAIL "iteration $i: heavy task not on the capacity $EAS_CAP_MAX CPUs:$RUN_FAILED"
    elif [ -n "$RUN_NOT_JUDGED" ]; then
        log_warn "iteration $i: not judged, background load:$RUN_NOT_JUDGED"
        printf '%s %s\n' "$i" "$RUN_NOT_JUDGED" >>"$OUT_DIR/busy-iterations.txt"
    else
        good=$((good + 1))
        test_result_record PASS "iteration $i: heavy tasks reached and stayed on the capacity $EAS_CAP_MAX CPUs in every state"
    fi
done
finish_checks
if [ "$bad" -eq 0 ] && [ "$good" -lt "$need" ]; then
    test_result_finish_skip_unless_failed "only $good of $ITERATIONS iterations judged in $attempt attempts, $need needed, no idle window before a heavy run or foreign threads on the capacity $EAS_CAP_MAX CPUs during it: $(eas_join "$OUT_DIR/busy-iterations.txt")"
fi
test_result_finish
