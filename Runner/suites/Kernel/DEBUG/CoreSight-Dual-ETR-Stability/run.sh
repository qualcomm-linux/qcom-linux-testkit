#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat the two-ETR routed capture (two sources into different ETRs at once,
# each source enabled with only its own ETR activated) for --iterations
# rounds. Every round must keep each ETR holding only its own source's trace
# ID, the open file descriptor count of the test must stay bounded (MemAvailable
# is reported) and the CoreSight kernel log clean. A round that could end past
# --time-budget is not started, so the verdict is always published.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/coresight_common.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_coresight_dual_etr.sh"

TESTNAME="CoreSight-Dual-ETR-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="${CS_ROOT:-/sys/bus/coresight/devices}"
DEV_ROOT="${DEV_ROOT:-/dev}"

ITERATIONS=5
WORKLOAD=2000
STM_MESSAGES=200
BUFFER_SIZE=0x100000
TIME_BUDGET=840

usage() {
    cat <<EOT
Usage: $0 [options]

  --iterations N     routed capture rounds (default $ITERATIONS)
  --workload N       Shell loop iterations of each pinned CPU workload (default $WORKLOAD)
  --stm-messages N   32-byte messages written to the STM (default $STM_MESSAGES)
  --buffer-size BYTES  ETR buffer size during the captures, restored
                     afterwards; both captures of every round are decoded
                     whole, so the round time grows with it (default $BUFFER_SIZE)
  --time-budget S    do not start a round that could end past S seconds of
                     run time (default $TIME_BUDGET)
EOT
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--workload|--stm-messages|--buffer-size|--time-budget)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --workload) WORKLOAD=$2 ;;
                --stm-messages) STM_MESSAGES=$2 ;;
                --buffer-size) BUFFER_SIZE=$2 ;;
                --time-budget) TIME_BUDGET=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
START_S=$(get_monotonic_seconds)
for spec in "iterations:$ITERATIONS" "workload:$WORKLOAD" "stm-messages:$STM_MESSAGES" "time-budget:$TIME_BUDGET"; do
    case "${spec#*:}" in
        ''|*[!0-9]*|0) test_result_finish FAIL "--${spec%%:*} must be a positive number, got '${spec#*:}'" ;;
    esac
done
case "$BUFFER_SIZE" in
    0x*|0X*)
        case "${BUFFER_SIZE#0[xX]}" in
            ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
        esac
        ;;
    ''|*[!0-9]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
esac
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
if [ $((BUFFER_SIZE)) -le 0 ] || [ $((BUFFER_SIZE % PAGE_SIZE)) -ne 0 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE must be a positive multiple of the $PAGE_SIZE-byte page size"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink taskset wc sort cut; then
    test_result_finish SKIP "Image-provided utilities for CoreSight validation are unavailable (awk od cat readlink taskset wc sort cut)"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling CoreSight sources needs root"
# Seed the wall clock once, before the evidence directory is named, so the
# console and evidence timestamps are usable (LAVA boards boot at 1970 or at
# the build date); durations stay monotonic.
ensure_reasonable_clock ||
    log_warn "System clock still looks invalid after seeding from the RTC and the kernel build time: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
wait_for_time_sync ||
    log_info "Clock not synchronized within the wait (no time source, or still syncing), wall-clock timestamps may still step"
log_info "Clock: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
# Log every CoreSight sysfs write with its status and readback (coresight_write).
# shellcheck disable=SC2034 # Read by coresight_write in coresight_common.sh.
CORESIGHT_WRITE_LOG=1

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Selection: iterations=$ITERATIONS workload=$WORKLOAD stm-messages=$STM_MESSAGES buffer-size=$BUFFER_SIZE time-budget=${TIME_BUDGET}s"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
STM_STATE="$OUT_DIR/stm-state.txt"
IDLE_RESTORE="$OUT_DIR/cpuidle-restore.txt"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"
: >"$STM_STATE"
TOGGLING=""

# cleanup
# Disable the sinks the toggle may have left enabled, restore the ETR buffer
# sizes and cpuidle states, remove the STP policy and the CTCU module this
# test set up.
cleanup() {
    cleanup_rc=0
    for cl_s in $TOGGLING; do
        if [ "$(cat "$CS_ROOT/$cl_s/enable_sink" 2>/dev/null)" = 1 ]; then
            printf '0\n' >"$CS_ROOT/$cl_s/enable_sink" 2>/dev/null || {
                log_fail "Could not disable sink $cl_s"
                cleanup_rc=1
            }
        fi
    done
    coresight_idle_release_all "$IDLE_RESTORE" || cleanup_rc=1
    if ! coresight_etr_restore_buffers "$ETR_RESTORE"; then
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cleanup_rc=1
    fi
    coresight_stm_release "$STM_STATE" ||
        log_warn "The STP policy or module set up for the STM could not be fully removed"
    if [ "${CORESIGHT_CTCU_LOADED:-0}" = 1 ]; then
        coresight_ctcu_release
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Dual-ETR stability validation interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')

ETRS=$(dual_etr_list "$CS_ROOT" "$DEV_ROOT" | tr '\n' ' ')
# shellcheck disable=SC2086 # Space-separated names.
set -- $ETRS
if [ "$#" -lt 2 ]; then
    all=$(for d in "$CS_ROOT"/*; do [ -r "$d/enable_sink" ] && printf '%s ' "${d##*/}"; done)
    test_result_finish SKIP "Fewer than two TMC-ETRs with a character device (ETRs: ${ETRS:-none}; all sinks: ${all:-none}), two ETRs are needed"
fi
log_info "ETRs found: $ETRS"
TOGGLING="$1 $2"

ALL_SRC="$(for d in "$CS_ROOT"/*; do [ -r "$d/enable_source" ] && printf '%s ' "${d##*/}"; done)"
coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
CPUS=$(awk '{ printf "%s ", $1 }' "$OUT_DIR/cpu-sources.txt")
log_info "Sources: all=$ALL_SRC cpu=$CPUS"

STM=""
if STM=$(coresight_stm_device "$CS_ROOT"); then
    coresight_stm_prepare "$STM" "$STM_STATE" 2>"$OUT_DIR/stm-prepare.err"
    stm_rc=$?
    if [ "$stm_rc" -ne 0 ]; then
        log_info "STM $STM is not usable (status $stm_rc): $(cat "$OUT_DIR/stm-prepare.err")"
        STM=""
    fi
else
    STM=""
fi
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"
coresight_idle_hold_all "$IDLE_RESTORE"
[ "$?" -ne 1 ] || test_result_finish FAIL "Could not hold every online CPU out of power-down idle, see $IDLE_RESTORE"

# Two sources traced at the same time, each into its own ETR, every round.
SHORT=""
if ! pick=$(dual_etr_select "$CS_ROOT" "$ETRS" "$STM" "$CPUS"); then
    test_result_record SKIP "$pick, CPU sources in $OUT_DIR/cpu-sources.txt"
else
    log_info "Routed pair (etr-a etr-b src-a src-b kind): $pick"
    # shellcheck disable=SC2086 # etr-a etr-b src-a src-b kind.
    set -- $pick
    fd0=$(proc_fd_count)
    mem0=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
    it=0
    done_rounds=0
    round_max_s=0
    while [ "$it" -lt "$ITERATIONS" ]; do
        it=$((it + 1))
        round_t0=$(get_monotonic_seconds)
        if ! used=$(time_budget_fits "$START_S" "$TIME_BUDGET" "$round_max_s"); then
            test_result_record FAIL "Stopped before round $it of $ITERATIONS: $used s of the --time-budget $TIME_BUDGET s are used and the longest round took $round_max_s s; raise --time-budget or lower --iterations or --buffer-size"
            break
        fi
        fails_before=$TEST_RESULT_FAIL_COUNT
        log_info "Round $it of $ITERATIONS"
        dual_etr_routed_capture "$CS_ROOT" "$DEV_ROOT" "$OUT_DIR/round-$it" "$1" "$2" "$3" "$4" "$BUFFER_SIZE" "$ETR_RESTORE" "$WORKLOAD" "$STM_MESSAGES" 0
        dual_etr_record_verdicts "round-$it" "$OUT_DIR/round-$it" "$3 into $1 and $4 into $2"
        rec_rc=$?
        round_s=$(($(get_monotonic_seconds) - round_t0))
        [ "$round_s" -le "$round_max_s" ] || round_max_s=$round_s
        log_info "Round $it took $round_s s, $(($(get_monotonic_seconds) - START_S)) s of the $TIME_BUDGET s budget used"
        if [ "$TEST_RESULT_FAIL_COUNT" -gt "$fails_before" ]; then
            test_result_record FAIL "First failing round: $it of $ITERATIONS, see $OUT_DIR/round-$it"
            break
        fi
        if [ "$rec_rc" -eq 4 ]; then
            SHORT="round $it of $ITERATIONS did not run ($(sed -n 's/^SKIP //p' "$OUT_DIR/round-$it/verdicts.txt" | head -n 1)) after $done_rounds passing rounds"
            log_warn "Stopping: $SHORT"
            break
        fi
        done_rounds=$it
        rm -f "$OUT_DIR/round-$it"/*.bin
    done
    fd1=$(proc_fd_count)
    mem1=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
    log_info "Resources: open fds $fd0 -> $fd1, MemAvailable $mem0 kB -> $mem1 kB after $done_rounds passing rounds of $ITERATIONS"
    if [ "$fd1" -gt $((fd0 + 2)) ]; then
        test_result_record FAIL "The test shell holds $fd1 file descriptors after $it rounds, $fd0 before"
    fi
    for e in $ETRS; do
        if [ "$(cat "$CS_ROOT/$e/enable_sink" 2>/dev/null)" != 0 ]; then
            test_result_record FAIL "$e enable_sink is not 0 after $it rounds"
        fi
    done
    [ "$done_rounds" -ne "$ITERATIONS" ] ||
        test_result_record PASS "$ITERATIONS routed rounds of $3 into $1 and $4 into $2 passed"
fi

coresight_idle_release_all "$IDLE_RESTORE" ||
    test_result_record FAIL "Could not restore the cpuidle states recorded in $IDLE_RESTORE"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "CoreSight kernel fault during the dual-ETR run: $CORESIGHT_FAULT_FIRST ($(wc -l <"$OUT_DIR/kernel-faults.log" | tr -d ' ') counted lines, listed above as [kernel-scan] counted)"
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages were not checked"
fi

# Rounds that passed before a round could not run are not a stability PASS.
[ -z "$SHORT" ] ||
    test_result_finish_skip_unless_failed "The stability run stopped short: $SHORT"
test_result_finish
