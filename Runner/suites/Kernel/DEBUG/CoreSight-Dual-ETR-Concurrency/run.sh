#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate two TMC-ETR sinks used at the same time: two trace sources routed
# to different ETRs (STM and a CPU ETM/ETE, else two CPU sources) trace
# together into both ETRs, and each ETR must hold only its own source's trace
# ID, which the TMC control unit's per-ETR trace ID filter provides behind a
# shared replicator; opt-in, a TPDM is routed to one ETR beside a CPU source
# in the other. Each source is enabled with only its own ETR activated, the
# kernel binds the source's path to that sink. A first case toggles the
# enable_sink selection flags of both ETRs from two concurrent workers with
# readback; that flag is sysfs state only and enables no ETR hardware.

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

TESTNAME="CoreSight-Dual-ETR-Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="${CS_ROOT:-/sys/bus/coresight/devices}"
DEV_ROOT="${DEV_ROOT:-/dev}"

ITERATIONS=50
USE_TPDM=0
WORKLOAD=2000
STM_MESSAGES=200
TPDM_WRITES=50
BUFFER_SIZE=0x100000

usage() {
    cat <<EOT
Usage: $0 [options]

  --iterations N     enable_sink 1/0 selection flag cycles per ETR in the
                     concurrent toggle (default $ITERATIONS)
  --tpdm 0|1         1 also routes a TPDM to one ETR and a CPU source to the
                     other; off by default because TPDM route scans reset
                     some SoCs (default $USE_TPDM)
  --workload N       Shell loop iterations of each pinned CPU workload (default $WORKLOAD)
  --stm-messages N   32-byte messages written to the STM (default $STM_MESSAGES)
  --tpdm-writes N    integration_test writes to the TPDM (default $TPDM_WRITES)
  --buffer-size BYTES  ETR buffer size during the captures, restored
                     afterwards; both captures are decoded whole, so the
                     run time grows with it (default $BUFFER_SIZE)
EOT
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--tpdm|--workload|--stm-messages|--tpdm-writes|--buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --tpdm) USE_TPDM=$2 ;;
                --workload) WORKLOAD=$2 ;;
                --stm-messages) STM_MESSAGES=$2 ;;
                --tpdm-writes) TPDM_WRITES=$2 ;;
                --buffer-size) BUFFER_SIZE=$2 ;;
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
case "$USE_TPDM" in
    0|1) ;;
    *) test_result_finish FAIL "--tpdm must be 0 or 1, got '$USE_TPDM'" ;;
esac
for spec in "iterations:$ITERATIONS" "workload:$WORKLOAD" "stm-messages:$STM_MESSAGES" "tpdm-writes:$TPDM_WRITES"; do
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
log_info "Selection: iterations=$ITERATIONS tpdm=$USE_TPDM workload=$WORKLOAD stm-messages=$STM_MESSAGES tpdm-writes=$TPDM_WRITES buffer-size=$BUFFER_SIZE"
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
trap 'test_result_finish FAIL "Dual-ETR concurrency validation interrupted, inspect $OUT_DIR"' HUP INT TERM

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

# Case 1: the enable_sink selection flags of both ETRs toggled at the same
# time with readback. enable_sink_store() only sets sysfs_sink_activated, the
# sink chosen for the next source enable, so this enables no ETR hardware.
log_info "Toggle: $1 and $2, $ITERATIONS enable_sink 1/0 selection flag cycles each from concurrent workers (sysfs selection state only, no ETR hardware is enabled)"
dual_etr_toggle "$CS_ROOT/$1" "$CS_ROOT/$2" "$ITERATIONS" "$OUT_DIR" >"$OUT_DIR/toggle.log" 2>&1
rc=$?
cat "$OUT_DIR/toggle.log"
case "$rc" in
    0)
        overlap=$(sed -n 's/^toggle overlap total: //p' "$OUT_DIR/toggle.log" | tail -n 1)
        retry_iter=$ITERATIONS
        if [ "${overlap:-0}" -eq 0 ]; then
            retry_iter=$((ITERATIONS * 10))
            log_warn "No iteration saw both sinks enabled at once (overlap 0), retrying with $retry_iter iterations"
            dual_etr_toggle "$CS_ROOT/$1" "$CS_ROOT/$2" "$retry_iter" "$OUT_DIR" >"$OUT_DIR/toggle-retry.log" 2>&1
            rc=$?
            cat "$OUT_DIR/toggle-retry.log"
            overlap=$(sed -n 's/^toggle overlap total: //p' "$OUT_DIR/toggle-retry.log" | tail -n 1)
            cp "$OUT_DIR/toggle-retry.log" "$OUT_DIR/toggle.log"
        fi
        case "$rc" in
            0)
                if [ "${overlap:-0}" -eq 0 ]; then
                    log_warn "Toggle of $1 and $2: readbacks were correct but the two workers never overlapped (overlap 0 after $retry_iter iterations), so the toggle proves no concurrent access; the routed capture below is the concurrency check"
                else
                    test_result_record PASS "$1 and $2 enable_sink selection flags toggled from two workers $retry_iter times each with correct readbacks, both ended deselected, overlap observed in $overlap iterations"
                fi ;;
            4) test_result_record SKIP "Selection flag toggle retry did not run: $(tail -n 1 "$OUT_DIR/toggle.log")" ;;
            *) test_result_record FAIL "Concurrent enable_sink selection flag toggling of $1 and $2 failed on retry: $(tail -n 3 "$OUT_DIR/toggle.log" | tr '\n' ';')" ;;
        esac ;;
    4) test_result_record SKIP "Selection flag toggle did not run: $(tail -n 1 "$OUT_DIR/toggle.log")" ;;
    *) test_result_record FAIL "Concurrent enable_sink selection flag toggling of $1 and $2 failed: $(tail -n 3 "$OUT_DIR/toggle.log" | tr '\n' ';')" ;;
esac

# run_routed <label> <etr-a> <etr-b> <src-a> <src-b> <tpdm-writes>
# Capture <src-a> into <etr-a> and <src-b> into <etr-b> at once and record
# the verdicts under <label>. Sets ROUTED_RAN=1 when the capture ran (judged,
# or a FAIL recorded because it left no verdicts), else appends why it did
# not run to ROUTED_SKIP.
run_routed() {
    dual_etr_routed_capture "$CS_ROOT" "$DEV_ROOT" "$OUT_DIR/$1" "$2" "$3" "$4" "$5" "$BUFFER_SIZE" "$ETR_RESTORE" "$WORKLOAD" "$STM_MESSAGES" "$6"
    dual_etr_record_verdicts "$1" "$OUT_DIR/$1" "$4 into $2 and $5 into $3"
    case $? in
        0|1) ROUTED_RAN=1 ;;
        *) ROUTED_SKIP="$ROUTED_SKIP [$1] $(sed -n 's/^SKIP //p' "$OUT_DIR/$1/verdicts.txt" | head -n 1);" ;;
    esac
}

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

# Case 2: two sources traced at the same time, each into its own ETR. A
# routed capture (this or case 3) is the two-ETR hardware concurrency check;
# without one the run is a SKIP.
ROUTED_RAN=0
ROUTED_SKIP=""
if pick=$(dual_etr_select "$CS_ROOT" "$ETRS" "$STM" "$CPUS"); then
    log_info "Routed pair (etr-a etr-b src-a src-b kind): $pick"
    # shellcheck disable=SC2086 # etr-a etr-b src-a src-b kind.
    set -- $pick
    run_routed sources "$1" "$2" "$3" "$4" 0
else
    test_result_record SKIP "$pick, CPU sources in $OUT_DIR/cpu-sources.txt"
    ROUTED_SKIP=" [sources] $pick;"
fi

# Case 3: TPDM into one ETR, CPU source into the other, opt-in.
if [ "$USE_TPDM" -eq 1 ]; then
    TPDMS=$(for d in "$CS_ROOT"/tpdm*; do [ -e "$d/enable_source" ] && [ -e "$d/integration_test" ] && printf '%s ' "${d##*/}"; done)
    pick=""
    [ -z "$TPDMS" ] || pick=$(dual_etr_pick "$CS_ROOT" "$ETRS" "$TPDMS" "$CPUS")
    if [ -n "$pick" ]; then
        log_info "Routed TPDM pair (etr-a etr-b src-a src-b): $pick"
        # shellcheck disable=SC2086 # etr-a etr-b src-a src-b.
        set -- $pick
        run_routed tpdm "$1" "$2" "$3" "$4" "$TPDM_WRITES"
    else
        test_result_record SKIP "No TPDM with an integration_test control and CPU source reach different ETRs (TPDMs:${TPDMS:-none} CPU sources:${CPUS:-none})"
        ROUTED_SKIP="$ROUTED_SKIP [tpdm] no TPDM and CPU source pair;"
    fi
else
    log_info "TPDM routing is off, pass --tpdm 1 to enable it"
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

# The selection flag toggle alone enables no ETR hardware, it is not a PASS.
[ "$ROUTED_RAN" -eq 1 ] ||
    test_result_finish_skip_unless_failed "No two-ETR concurrent capture ran:${ROUTED_SKIP:- none attempted}; only the enable_sink selection flag toggle ran"
test_result_finish
