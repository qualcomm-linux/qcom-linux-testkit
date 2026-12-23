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

TESTNAME="Sched_EAS_Tunable_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CYCLES=10
EXPECT_DEFAULT=1

usage() {
    echo "Usage: $0 [--cycles N] [--expect-default 0|1]"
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
            --cycles)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                CYCLES="$2"
                shift 2
                ;;
            --expect-default)
                [ "$#" -ge 2 ] || return 1
                case "$2" in
                    0|1) ;;
                    *) return 1 ;;
                esac
                EXPECT_DEFAULT="$2"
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

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap on_signal HUP INT TERM
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=eas_cleanup
trap eas_cleanup 0
if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed grep tr wc; then
    test_result_finish SKIP "a basic utility (awk, sed, grep, tr or wc) is unavailable"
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
log_info "Selection: cycles=$CYCLES expected_default=$EXPECT_DEFAULT"

# Case 1: the tunable is readable and holds 0 or 1.
case "$EAS_ORIG" in
    0|1) test_result_record PASS "tunable readable, value $EAS_ORIG" ;;
    *) test_result_finish FAIL "sched_energy_aware reads '$EAS_ORIG', expected 0 or 1" ;;
esac
# Case 2: the value on a freshly booted image is the default.
if [ "$EAS_ORIG" = "$EXPECT_DEFAULT" ]; then
    test_result_record PASS "initial value $EAS_ORIG equals the default $EXPECT_DEFAULT"
else
    test_result_record FAIL "initial value $EAS_ORIG differs from default $EXPECT_DEFAULT (another test or boot step changed it)"
fi
# Case 3, 4: both values accepted with readback.
for v in 0 1; do
    if eas_set "$v"; then
        test_result_record PASS "write $v accepted and read back"
    else
        test_result_record FAIL "write $v rejected or read back as '$(eas_value)'"
    fi
done
# Case 5: writing the current value again is idempotent.
if eas_set 1 && eas_set 1; then
    test_result_record PASS "repeated write of the same value is idempotent"
else
    test_result_record FAIL "repeated write of 1 failed or changed the value"
fi
# Case 6: out-of-range and non-numeric writes are rejected and change nothing
# (proc_dointvec_minmax with 0..1 limits in kernel/sched/topology.c).
for bad in 2 -1 abc; do
    eas_set 1 || test_result_record FAIL "cannot set a known value before the invalid write $bad"
    if sysfs_attr_write "$EAS_SYSCTL" "$bad" "$OUT_DIR/invalid-write.err"; then
        wrc=0
    else
        wrc=1
    fi
    werr=$(cat "$OUT_DIR/invalid-write.err" 2>/dev/null)
    now=$(eas_value)
    log_info "invalid write '$bad' rc=$wrc err='${werr:-none}' readback=$now"
    if [ "$wrc" -eq 1 ] && [ "$now" = 1 ]; then
        test_result_record PASS "invalid write '$bad' rejected (${werr:-no errno text}), value unchanged"
    else
        test_result_record FAIL "invalid write '$bad' rc=$wrc left the value '$now' (expected rejection and 1)"
    fi
done
# Case 7: toggle cycles with an independent cross-check that capacities and
# the energy model survive the sched-domain rebuild each write triggers.
caps0="$EAS_CAPS"
c=0
cycle_bad=""
while [ "$c" -lt "$CYCLES" ]; do
    c=$((c + 1))
    for v in 0 1; do
        if ! eas_set "$v"; then
            cycle_bad="cycle $c write $v readback '$(eas_value)'"
            break 2
        fi
        eas_build_caps
        if capdiff=$(eas_caps_diff "$caps0" "$EAS_CAPS"); then
            cycle_bad="cycle $c after write $v: CPU capacities changed ($capdiff)"
            break 2
        fi
        if ! eas_em_present >/dev/null 2>&1; then
            cycle_bad="cycle $c after write $v: energy model lost"
            break 2
        fi
    done
done
if [ -z "$cycle_bad" ]; then
    test_result_record PASS "$CYCLES toggle cycles: readback correct, capacities and energy model intact"
else
    test_result_record FAIL "toggle cycling failed: $cycle_bad"
fi
# Case 8: the original value comes back.
eas_restore
if [ "$(eas_value)" = "$EAS_ORIG" ]; then
    test_result_record PASS "original value $EAS_ORIG restored"
else
    test_result_record FAIL "original value $EAS_ORIG not restored, now '$(eas_value)'"
fi
# Case 9: no new kernel faults.
eas_kernel_log_check "$OUT_DIR"
case $? in
    0) test_result_record PASS "no scheduler or energy model kernel faults across the tunable writes" ;;
    1) test_result_record FAIL "scheduler/energy model kernel faults across the tunable writes (first counted block: ${EAS_KLOG_FIRST:-?}; see EAS-KERNEL-SCAN and EAS-KERNEL-FAULT above, $OUT_DIR/kernel-faults.log)" ;;
esac
test_result_finish
