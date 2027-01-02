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

TESTNAME="Sched_EAS_Placement_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
DURATION=8
RAMP=2
LIGHT_WORKERS=""
HEAVY_WORKERS=""
LIGHT_MIN=0.50
HEAVY_MIN=0.60
PID_L=""
PID_H=""

usage() {
    echo "Usage: $0 [--duration S] [--ramp S] [--light-workers N] [--heavy-workers N] [--light-min R] [--heavy-min R]"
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
            --duration)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                DURATION="$2"
                shift 2
                ;;
            --ramp)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" || return 1
                RAMP="$2"
                shift 2
                ;;
            --light-workers)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                LIGHT_WORKERS="$2"
                shift 2
                ;;
            --heavy-workers)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                HEAVY_WORKERS="$2"
                shift 2
                ;;
            --light-min)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_decimal "$2" || return 1
                LIGHT_MIN="$2"
                shift 2
                ;;
            --heavy-min)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_decimal "$2" || return 1
                HEAVY_MIN="$2"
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

# cleanup
# Stop the clients, put the tunable back and remove a debugfs mount the test
# made. Returns 1 when that fails, so the shared finalization records a FAIL.
cleanup() {
    for cl_pid in $PID_L $PID_H; do
        kill "$cl_pid" 2>/dev/null
        wait "$cl_pid" 2>/dev/null
    done
    PID_L=""
    PID_H=""
    eas_cleanup
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap on_signal HUP INT TERM
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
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
[ "$RAMP" -lt "$DURATION" ] || test_result_finish FAIL "invalid --ramp $RAMP: must be shorter than --duration $DURATION"
ncpu=$(nproc 2>/dev/null)
is_unsigned_number "$ncpu" || ncpu=1
nbig=0
for item in $(printf '%s' "$EAS_CAPS" | tr ',' ' '); do
    [ "${item#*:}" = "$EAS_CAP_MAX" ] && nbig=$((nbig + 1))
done
# find_energy_efficient_cpu() compares perf domains by the cost of the
# performance state their busiest CPU needs (eenv_pd_max_util(),
# em_cpu_energy()). eas_em_domains derives that state from the per-CPU
# utilization plus one light task. With at most one light task per CPU of
# the expected domain, each one adds only its own small utilization to a
# CPU there. More light tasks stack on its CPUs and move its busiest CPU to
# a higher state whose cost was not compared, so the estimate may then
# legitimately prefer another domain, and the per-worker check is judged
# only up to one task per expected CPU.
eas_em_domains_observable "$OUT_DIR"
em_rc=$?
nexpect=0
for item in $(printf '%s' "$EAS_EXPECT_CPUS" | tr ',' ' '); do
    nexpect=$((nexpect + 1))
done
if [ -z "$LIGHT_WORKERS" ]; then
    LIGHT_WORKERS="$ncpu"
    [ "$nexpect" -eq 0 ] || LIGHT_WORKERS="$nexpect"
fi
# Heavy tasks must not outnumber the big CPUs, otherwise they have to share.
if [ -z "$HEAVY_WORKERS" ]; then
    HEAVY_WORKERS=$((nbig > 1 ? nbig / 2 : 1))
fi
[ "$HEAVY_WORKERS" -le "$nbig" ] || test_result_finish FAIL "--heavy-workers $HEAVY_WORKERS exceeds the $nbig big CPUs"
log_info "Selection: light_workers=$LIGHT_WORKERS heavy_workers=$HEAVY_WORKERS big_cpus=$nbig expected_cpus=${EAS_EXPECT_CPUS:-unknown} duration=${DURATION}s ramp=${RAMP}s light_min=$LIGHT_MIN heavy_min=$HEAVY_MIN busy_max=$EAS_BUSY_MAX"

eas_set 1 || test_result_finish FAIL "cannot enable sched_energy_aware: write or readback mismatch"

# Scenario A: only light tasks, all started together in one client. Light
# tasks alone keep every CPU below the overutilized margin
# (cpu_overutilized()) once their initial utilization has decayed, so each
# wakeup goes through find_energy_efficient_cpu().
eas_workload_idle light "$OUT_DIR/light-only.txt" --duration "$DURATION" --ramp "$EAS_LIGHT_SETTLE" --workers "$LIGHT_WORKERS"
rc=$?
if [ "$rc" -eq 4 ]; then
    test_result_record SKIP "light-only placement not judged: $EAS_SKIP_REASON"
elif [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
    test_result_record FAIL "light-only client failed (rc=$rc, see $OUT_DIR/light-only.txt)"
elif [ "$em_rc" -ne 0 ]; then
    test_result_record SKIP "light-only placement not judged, the perf domain find_energy_efficient_cpu() prefers is not known, holds a maximum-capacity CPU or is not confirmed: $EAS_EXPECT_NOTE"
elif [ "$LIGHT_WORKERS" -gt "$nexpect" ]; then
    log_info "KPI light_only_expect_ratio=$(kv_file_value "$OUT_DIR/light-only.txt" expect_ratio) clean=$(kv_file_value "$OUT_DIR/light-only.txt" clean_expect_ratio) workers=$LIGHT_WORKERS expected_cpus=$nexpect unit=ratio (not asserted: more light tasks than expected CPUs raise the expected domain's performance state)"
    test_result_record SKIP "light-only placement of $LIGHT_WORKERS tasks reported, not judged: more than the $nexpect expected CPUs ($EAS_EXPECT_CPUS)"
else
    eas_check_workers "$OUT_DIR/light-only.txt" "$LIGHT_WORKERS" expect_ratio "$LIGHT_MIN" light-only
    case $? in
        0) test_result_record PASS "$LIGHT_WORKERS concurrent light tasks each kept expect_ratio >= $LIGHT_MIN on the expected CPUs $EAS_EXPECT_CPUS" ;;
        3) test_result_record SKIP "light-only placement not judged, CPUs busier than $EAS_BUSY_MAX can make the root domain overutilized and bypass EAS:$EAS_CW_BAD" ;;
        *) test_result_record FAIL "light-only workers below expect_ratio $LIGHT_MIN on the expected CPUs $EAS_EXPECT_CPUS outside any busy interval, or without data:$EAS_CW_BAD ($EAS_EXPECT_NOTE)" ;;
    esac
fi

# Scenario B: light and heavy tasks overlap (two clients started together).
# A 100% busy task makes its CPU overutilized (cpu_overutilized()), so
# select_task_rq_fair() skips find_energy_efficient_cpu() and the light tasks
# take the select_idle_sibling() path, which may use idle big CPUs. Only the
# heavy tasks are judged: they do not fit a smaller CPU (task_fits_cpu()),
# so misfit load balancing (update_misfit_status()) keeps them on big CPUs
# with or without EAS. The light ratios are KPI lines.
# The heavy tasks need the maximum-capacity CPUs to themselves: one that a
# foreign task keeps busy is shared with it by CFS, and misfit and load
# balancing may then legitimately keep a heavy task on an idle smaller CPU.
# Both clients start once every CPU is idle (mode idle waits up to
# EAS_IDLE_WAIT seconds for all of them to be at most EAS_BUSY_MAX busy), so
# a load on a smaller CPU that could move to a big one once the heavy
# tasks are placed is caught too. The heavy client then measures the
# foreign threads on the big CPUs after the ramp, and the misses that load
# explains are reported, with the threads, as not judged.
eas_workload_idle idle "$OUT_DIR/mixed-precheck.txt"
rc_p=$?
if [ "$rc_p" -eq 4 ]; then
    test_result_record SKIP "mixed heavy placement not judged: $EAS_SKIP_REASON"
elif [ "$rc_p" -eq 3 ]; then
    test_result_record SKIP "mixed heavy placement not judged, a CPU was busier than $EAS_BUSY_MAX before the start, and the heavy tasks need the maximum-capacity CPUs $EAS_BIG_CPUS to themselves: $(eas_busy_note "$OUT_DIR/mixed-precheck.txt")"
elif [ "$rc_p" -ne 0 ]; then
    test_result_record FAIL "mixed scenario idle check failed (rc=$rc_p, see $OUT_DIR/mixed-precheck.txt)"
else
    log_command python3 "${EAS_CLIENT:-$TOOLS/eas_workload.py}" --mode light --caps "$EAS_CAPS" --expect "$EAS_EXPECT_CPUS" --duration "$DURATION" --workers "$LIGHT_WORKERS"
    python3 "${EAS_CLIENT:-$TOOLS/eas_workload.py}" --mode light --caps "$EAS_CAPS" --expect "$EAS_EXPECT_CPUS" --duration "$DURATION" --workers "$LIGHT_WORKERS" >"$OUT_DIR/mixed-light.txt" 2>&1 &
    PID_L=$!
    log_command python3 "${EAS_CLIENT:-$TOOLS/eas_workload.py}" --mode heavy --caps "$EAS_CAPS" --duration "$DURATION" --ramp "$RAMP" --workers "$HEAVY_WORKERS"
    python3 "${EAS_CLIENT:-$TOOLS/eas_workload.py}" --mode heavy --caps "$EAS_CAPS" --duration "$DURATION" --ramp "$RAMP" --workers "$HEAVY_WORKERS" >"$OUT_DIR/mixed-heavy.txt" 2>&1 &
    PID_H=$!
    log_info "mixed scenario started: light client pid=$PID_L heavy client pid=$PID_H"
    wait "$PID_L"
    rc_l=$?
    PID_L=""
    wait "$PID_H"
    rc_h=$?
    PID_H=""
    log_info "mixed scenario exit: light rc=$rc_l heavy rc=$rc_h"
    eas_client_output EAS-MIXED-LIGHT "$OUT_DIR/mixed-light.txt" "$rc_l" 60
    eas_client_output EAS-MIXED-HEAVY "$OUT_DIR/mixed-heavy.txt" "$rc_h" 40
    if [ "$rc_h" -eq 4 ]; then
        test_result_record SKIP "mixed heavy placement not judged: EAS placement by capacity is not observable: $(kv_file_value "$OUT_DIR/mixed-heavy.txt" skip "client exit 4 without a skip= reason")"
    elif { [ "$rc_l" -ne 0 ] && [ "$rc_l" -ne 4 ]; } || [ "$rc_h" -ne 0 ]; then
        test_result_record FAIL "mixed clients failed: light rc=$rc_l heavy rc=$rc_h"
    else
        log_info "mixed-heavy $(eas_foreign_summary "$OUT_DIR/mixed-heavy.txt")"
        eas_check_workers "$OUT_DIR/mixed-heavy.txt" "$HEAVY_WORKERS" big_ratio "$HEAVY_MIN" mixed-heavy
        case $? in
            0) test_result_record PASS "$HEAVY_WORKERS heavy tasks each kept big_ratio >= $HEAVY_MIN under $LIGHT_WORKERS light tasks" ;;
            3) test_result_record SKIP "mixed heavy placement not judged:$EAS_CW_BAD" ;;
            *) test_result_record FAIL "heavy workers below $HEAVY_MIN or without data under light load:$EAS_CW_BAD ($HEAVY_WORKERS of the maximum-capacity CPUs $EAS_BIG_CPUS needed free, $(eas_foreign_summary "$OUT_DIR/mixed-heavy.txt"))" ;;
        esac
        log_info "KPI mixed_light_expect_ratio=$(kv_file_value "$OUT_DIR/mixed-light.txt" expect_ratio) little_ratio=$(kv_file_value "$OUT_DIR/mixed-light.txt" little_ratio) min_ratio=$(kv_file_value "$OUT_DIR/mixed-light.txt" min_ratio) unit=ratio (not asserted: the root domain is overutilized while heavy tasks run)"
    fi
fi
if [ "$(eas_value)" = 1 ]; then
    test_result_record PASS "sched_energy_aware stayed 1 during concurrent load"
else
    test_result_record FAIL "sched_energy_aware changed to '$(eas_value)' during concurrent load"
fi
eas_kernel_log_check "$OUT_DIR"
case $? in
    0) test_result_record PASS "no scheduler or energy model kernel faults during concurrent load" ;;
    1) test_result_record FAIL "scheduler/energy model kernel faults during concurrent load (first counted block: ${EAS_KLOG_FIRST:-?}; see EAS-KERNEL-SCAN and EAS-KERNEL-FAULT above, $OUT_DIR/kernel-faults.log)" ;;
esac
if ! eas_restore; then
    test_result_record FAIL "cannot restore sched_energy_aware to original '$EAS_ORIG': now '$(eas_value)'"
fi
if [ "${TEST_RESULT_SKIP_COUNT:-0}" -gt 0 ]; then
    test_result_finish_skip_unless_failed "$TEST_RESULT_FIRST_SKIP"
fi
test_result_finish
