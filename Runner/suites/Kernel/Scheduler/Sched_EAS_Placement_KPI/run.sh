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

TESTNAME="Sched_EAS_Placement_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
SAMPLES=5
DURATION=6
RAMP=2
LIGHT_GOAL=""
HEAVY_GOAL=""
WIDEN_GOAL=""

usage() {
    echo "Usage: $0 [--samples N] [--duration S] [--ramp S] [--light-goal R] [--heavy-goal R] [--widen-goal R]"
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
            --samples|--duration)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                case "$1" in
                    --samples) SAMPLES="$2" ;;
                    --duration) DURATION="$2" ;;
                esac
                shift 2
                ;;
            --ramp)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" || return 1
                RAMP="$2"
                shift 2
                ;;
            --light-goal|--heavy-goal|--widen-goal)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_decimal "$2" || return 1
                case "$1" in
                    --light-goal) LIGHT_GOAL="$2" ;;
                    --heavy-goal) HEAVY_GOAL="$2" ;;
                    --widen-goal) WIDEN_GOAL="$2" ;;
                esac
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

# kpi_stats <name> <state>
# Print "<count> <min> <median> <max>" of the values kept in
# $OUT_DIR/values/<name>-eas<state>.txt, or "0 none none none".
kpi_stats() {
    numeric_min_median_max "$OUT_DIR/values/$1-eas$2.txt" || echo "0 none none none"
}

# kpi_keep <name> <state> <value>
# Keep one sample value for kpi_stats.
kpi_keep() {
    printf '%s\n' "$3" >>"$OUT_DIR/values/$1-eas$2.txt"
}

# kpi_goal <label> <name> <goal> <note>
# Judge the EAS=1 median of <name> against an optional goal.
kpi_goal() {
    [ -n "$3" ] || return 0
    read -r kg_n kg_min kg_med kg_max <<EOF
$(kpi_stats "$2" 1)
EOF
    if [ "$kg_n" -eq 0 ]; then
        test_result_record SKIP "$1 goal not judged, no EAS=1 sample with a value to judge (a light or widen sample needs $EAS_MIN_CLEAN samples outside busy intervals)"
    elif decimal_at_least "$kg_med" "$3"; then
        test_result_record PASS "EAS=1 $1 median $kg_med >= goal $3 over $kg_n samples"
    else
        test_result_record FAIL "EAS=1 $1 median $kg_med below goal $3 (min $kg_min max $kg_max over $kg_n samples${4:+, $4})"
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
mkdir -p "$OUT_DIR/values" "$OUT_DIR/warmup" || test_result_finish FAIL "cannot create the value directories under $OUT_DIR"
if ! eas_preflight "$OUT_DIR"; then
    test_result_finish SKIP "$EAS_SKIP_REASON"
fi
eas_save_orig
log_info "Original sched_energy_aware=$EAS_ORIG nproc=$(nproc 2>/dev/null) kernel=$(uname -r)"
eas_log_mark
# find_energy_efficient_cpu() moves a light task to the perf domain the
# energy model makes cheapest for it (eas_em_domains, taken again while that
# domain holds a maximum-capacity CPU by eas_em_domains_observable, until
# two consecutive snapshots agree on one below it). Without readable costs,
# or when no such domain is confirmed, the expected-CPU ratios use the
# minimum-capacity CPUs and the light and widen goals are not judged.
EM_NOTE=""
if ! eas_em_domains_observable "$OUT_DIR"; then
    EM_NOTE="$EAS_EXPECT_NOTE"
    log_warn "light_expect_ratio, widen_expect_ratio and newtask_first_expect_ms use the minimum-capacity CPUs, the expected perf domain is not usable: $EM_NOTE"
    EAS_EXPECT_CPUS=""
fi
[ "$RAMP" -lt "$DURATION" ] || test_result_finish FAIL "invalid --ramp $RAMP: must be shorter than --duration $DURATION"
log_info "Selection: samples=$SAMPLES (plus 1 warm-up, up to $SAMPLES retries per state) duration=${DURATION}s ramp=${RAMP}s light_settle=${EAS_LIGHT_SETTLE}s light_goal=${LIGHT_GOAL:-none} heavy_goal=${HEAVY_GOAL:-none} widen_goal=${WIDEN_GOAL:-none} workload=python 800us/16ms light task and 100% busy task, default build"
log_info "Per sample also: a light task settled on the big CPUs for 200 ms and then allowed on every CPU (widen_expect_ratio, both states), and with EAS=1 one newly forked light task (fork CPU capacity, time to its first expected CPU). Expected CPUs: ${EAS_EXPECT_CPUS:-minimum-capacity CPUs}"
TABLE="$OUT_DIR/kpi.csv"
printf 'state,sample,light_expect_ratio,light_expect_judged,light_little_ratio,heavy_big_ratio,cross_migrations,widen_expect_ratio,widen_expect_judged,newtask_fork_capacity,newtask_first_expect_ms\n' >"$TABLE"
for state in 1 0; do
    # The warm-up is not measured. One that background load kept from
    # running is not repeated.
    eas_measure_state "$state" "$OUT_DIR/warmup" "$DURATION" "$RAMP"
    rc=$?
    [ "$rc" -ne 4 ] || test_result_finish_skip_unless_failed "$EAS_SKIP_REASON"
    [ "$rc" -ne 2 ] || test_result_finish FAIL "warm-up with EAS=$state: sched_energy_aware write or readback mismatch"
    [ "$rc" -ne 1 ] || test_result_finish FAIL "warm-up run with EAS=$state failed or was invalid"
    [ "$rc" -ne 3 ] || log_warn "warm-up with EAS=$state not run, $M_NOT_RUN"
    k=0
    attempt=0
    never=0
    : >"$OUT_DIR/busy-eas$state.txt"
    # A sample that background load kept from running is retried, up to
    # SAMPLES extra attempts.
    while [ "$k" -lt "$SAMPLES" ] && [ "$attempt" -lt $((SAMPLES * 2)) ]; do
        attempt=$((attempt + 1))
        SDIR="$OUT_DIR/s$state-$attempt"
        mkdir -p "$SDIR" || test_result_finish FAIL "cannot create sample directory"
        eas_measure_state "$state" "$SDIR" "$DURATION" "$RAMP"
        rc=$?
        [ "$rc" -ne 4 ] || test_result_finish_skip_unless_failed "$EAS_SKIP_REASON"
        if [ "$rc" -eq 3 ]; then
            printf 'attempt %s %s\n' "$attempt" "$M_NOT_RUN" >>"$OUT_DIR/busy-eas$state.txt"
            log_warn "sample attempt $attempt with EAS=$state not run, $M_NOT_RUN"
            continue
        fi
        [ "$rc" -eq 0 ] || test_result_finish FAIL "sample attempt $attempt with EAS=$state failed or was invalid"
        WF="$SDIR/widen.txt"
        eas_workload_idle widen "$WF" --settle-ms 200 --window-ms 2000
        rc=$?
        [ "$rc" -ne 4 ] || test_result_finish_skip_unless_failed "$EAS_SKIP_REASON"
        if [ "$rc" -eq 3 ]; then
            printf 'attempt %s widen: %s\n' "$attempt" "$(eas_busy_note "$WF")" >>"$OUT_DIR/busy-eas$state.txt"
            log_warn "widen attempt $attempt with EAS=$state not run: $(eas_busy_note "$WF")"
            continue
        fi
        wr=$(kv_file_value "$WF" expect_ratio)
        if [ "$rc" -ne 0 ] || ! is_unsigned_decimal "$wr"; then
            test_result_finish FAIL "widen attempt $attempt with EAS=$state failed or was invalid (see $WF)"
        fi
        wj=""
        eas_judge "$WF" expect_ratio 0
        case $? in
            0|1) wj="$EAS_JUDGE_VALUE" ;;
            3) ;;
            *) test_result_finish FAIL "widen attempt $attempt with EAS=$state cannot be judged: $EAS_JUDGE_NOTE" ;;
        esac
        fcap="na"
        fms="na"
        if [ "$state" -eq 1 ]; then
            NF="$SDIR/newtask.txt"
            eas_workload_idle newtask "$NF" --tasks 1 --converge-ms 200 --window-ms 2000
            rc=$?
            [ "$rc" -ne 4 ] || test_result_finish_skip_unless_failed "$EAS_SKIP_REASON"
            if [ "$rc" -eq 3 ]; then
                printf 'attempt %s new task: %s\n' "$attempt" "$(eas_busy_note "$NF")" >>"$OUT_DIR/busy-eas$state.txt"
                log_warn "new-task attempt $attempt not run: $(eas_busy_note "$NF")"
                continue
            fi
            fcap=$(kv_file_value "$NF" fork_capacities)
            fms=$(kv_file_value "$NF" first_expect_ms_max)
            if [ "$rc" -ne 0 ] || ! is_unsigned_number "$fcap" || [ -z "$fms" ]; then
                test_result_finish FAIL "new-task attempt $attempt failed or was invalid (see $NF)"
            fi
        fi
        k=$((k + 1))
        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$state" "$k" "$M_LIGHT_EXP" "${M_LIGHT_EXP_JUDGE:-none}" "$M_LIGHT" "$M_HEAVY" "$M_CROSS" "$wr" "${wj:-none}" "$fcap" "$fms" >>"$TABLE"
        kpi_keep light_little "$state" "$M_LIGHT"
        kpi_keep light_expect "$state" "$M_LIGHT_EXP"
        [ -z "$M_LIGHT_EXP_JUDGE" ] || kpi_keep light_judged "$state" "$M_LIGHT_EXP_JUDGE"
        kpi_keep heavy_big "$state" "$M_HEAVY"
        kpi_keep cross "$state" "$M_CROSS"
        kpi_keep widen_expect "$state" "$wr"
        [ -z "$wj" ] || kpi_keep widen_judged "$state" "$wj"
        if [ "$state" -eq 1 ]; then
            # -1.0 means the task never reached an expected CPU.
            if is_unsigned_decimal "$fms"; then
                kpi_keep newtask_first_ms "$state" "$fms"
            else
                never=$((never + 1))
            fi
        fi
    done
    if [ "$k" -lt "$SAMPLES" ]; then
        test_result_record SKIP "only $k of $SAMPLES samples with EAS=$state in $attempt attempts, background load can make the root domain overutilized and bypass EAS: $(eas_join "$OUT_DIR/busy-eas$state.txt")"
    fi
    for v in light_expect light_judged light_little heavy_big cross widen_expect widen_judged; do
        read -r n mn md mx <<EOF
$(kpi_stats "$v" "$state")
EOF
        log_info "KPI eas=$state $v median=$md min=$mn max=$mx n=$n"
        printf 'eas=%s,%s_median=%s,%s_min=%s,%s_max=%s,%s_n=%s\n' "$state" "$v" "$md" "$v" "$mn" "$v" "$mx" "$v" "$n" >>"$OUT_DIR/summary.csv"
    done
    if [ "$state" -eq 1 ]; then
        read -r n mn md mx <<EOF
$(kpi_stats newtask_first_ms 1)
EOF
        log_info "KPI eas=1 newtask_first_expect_ms median=$md min=$mn max=$mx unit=ms n=$n not_reached=$never"
        printf 'eas=1,newtask_first_expect_ms_median=%s,not_reached=%s\n' "$md" "$never" >>"$OUT_DIR/summary.csv"
        # The light and widen goals are judged on the samples outside busy
        # intervals (eas_judge), over the samples that had enough of them.
        if [ -n "$EM_NOTE" ]; then
            [ -z "$LIGHT_GOAL$WIDEN_GOAL" ] || test_result_record SKIP "light and widen goals not judged, the expected perf domain is not usable: $EM_NOTE"
        else
            kpi_goal "light expect_ratio on the expected CPUs $EAS_EXPECT_CPUS" light_judged "$LIGHT_GOAL" "$EAS_EXPECT_NOTE"
            kpi_goal "widened light task expect_ratio on the expected CPUs $EAS_EXPECT_CPUS" widen_judged "$WIDEN_GOAL" "$EAS_EXPECT_NOTE"
        fi
        kpi_goal "heavy big_ratio" heavy_big "$HEAVY_GOAL" ""
    fi
done
log_info "KPI table: $TABLE"
log_file_with_label EAS-KPI "$TABLE" 60
if ! eas_restore; then
    test_result_record FAIL "cannot restore sched_energy_aware to original '$EAS_ORIG': now '$(eas_value)'"
fi
eas_kernel_log_check "$OUT_DIR"
if [ "$?" -eq 1 ]; then
    test_result_record FAIL "scheduler/energy model kernel faults during measurement (first counted block: ${EAS_KLOG_FIRST:-?}; see EAS-KERNEL-SCAN and EAS-KERNEL-FAULT above, $OUT_DIR/kernel-faults.log)"
fi
if [ "${TEST_RESULT_SKIP_COUNT:-0}" -gt 0 ]; then
    test_result_finish_skip_unless_failed "$TEST_RESULT_FIRST_SKIP"
fi
test_result_record PASS "KPI measurement completed: $SAMPLES verified samples per state in $TABLE"
test_result_finish
