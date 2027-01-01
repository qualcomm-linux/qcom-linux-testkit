#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Destructive, phased: arm a remote ETM into a sink, force a remoteproc crash of
# its processor through the debugfs crash knob, wait for recovery and verify
# the trace gathered before the crash is retained in the sink, then that the
# remote ETM traces again after the restart.
# Phases: arm (enable sink and source, load the processor), trigger (crash and
# recovery), verify (read the retained trace, fresh capture, restore).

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
. "$TOOLS/coresight_remote_etm.sh"

TESTNAME="CoreSight_Remote_ETM_Crash_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PHASE="all"
STATE_DIR="$PWD/results/$TESTNAME/state"
RECOVERY_TIMEOUT="60"
DSP_FILTER=""
ACTIVITY_CMD=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --phase VALUE
      arm, trigger, verify or all (arm, trigger and verify in one run). The board is not rebooted: the processor restarts through remoteproc recovery. (default $PHASE)
  --state-dir VALUE
      Directory that keeps the armed state between phases (default $STATE_DIR)
  --recovery-timeout VALUE
      Seconds to wait for the processor to recover (default $RECOVERY_TIMEOUT)
  --dsp VALUE
      Processors or device names to trace, comma separated (adsp, cdsp, modem, ...). Default every remote ETM.
  --activity-cmd VALUE
      Optional shell command that loads the processor during the window (for example a FastRPC client). Default: the processor runs its own workload.
  --help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--phase needs a value"
            PHASE=$2
            shift 2
            ;;
        --state-dir)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--state-dir needs a value"
            STATE_DIR=$2
            shift 2
            ;;
        --recovery-timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--recovery-timeout needs a value"
            RECOVERY_TIMEOUT=$2
            shift 2
            ;;
        --dsp)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--dsp needs a value"
            DSP_FILTER=$2
            shift 2
            ;;
        --activity-cmd)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--activity-cmd needs a value"
            ACTIVITY_CMD=$2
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
case "$RECOVERY_TIMEOUT" in
    ''|*[!0-9]*) test_result_finish FAIL "--recovery-timeout must be a number, got '$RECOVERY_TIMEOUT'" ;;
esac
[ "$RECOVERY_TIMEOUT" -ge 1 ] || test_result_finish FAIL "--recovery-timeout must be at least 1, got $RECOVERY_TIMEOUT"
case "$PHASE" in
    arm|trigger|verify|all) ;;
    *) test_result_finish FAIL "--phase must be arm, trigger, verify or all, got '$PHASE'" ;;
esac
CAPTURE_SECS=3

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink wc sort; then
    test_result_finish SKIP "Image-provided utilities for remote ETM validation are unavailable (awk od cat readlink wc sort)"
fi
# Seed the wall clock before the first evidence and log line.
cre_clock_prepare
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"

# suite_cleanup
# Replaced by suites that own more state than ETR buffer sizes.
# shellcheck disable=SC2317
suite_cleanup() {
    return 0
}
# cleanup
# Restore every control this test changed.
cleanup() {
    cl_rc=0
    suite_cleanup || cl_rc=1
    coresight_etr_restore_buffers "$ETR_RESTORE" || {
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cl_rc=1
    }
    if [ "$cl_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cl_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "$TESTNAME interrupted, inspect $OUT_DIR"' HUP INT TERM

log_info "[env] test $TESTNAME, build requirement: debug (CoreSight remote ETM driver is a posted/downstream series)"
coresight_log_environment
LOG_MARK=$(kernel_log_mark || printf '0\n')
cre_select "$OUT_DIR" "$DSP_FILTER"

ST="$STATE_DIR/state"
CUR_SRC=""
CUR_SINK=""
KEEP_ARMED=0
# suite_cleanup
# Disable the armed remote ETM and sink unless a later phase needs them.
suite_cleanup() {
    # --phase all never hands the arm state to a later run.
    if [ "$PHASE" = all ] && [ -n "$ST" ]; then
        rm -f "$ST"
    fi
    if [ "$KEEP_ARMED" -eq 1 ] && [ "$PHASE" != all ] && [ "$PHASE" != verify ]; then
        return 0
    fi
    sc_rc=0
    if [ -n "$CUR_SRC" ] && [ "$(cat "$CUR_SRC/enable_source" 2>/dev/null)" != 0 ]; then
        coresight_write "$CUR_SRC/enable_source" 0 || sc_rc=1
    fi
    if [ -n "$CUR_SINK" ] && [ "$(cat "$CUR_SINK/enable_sink" 2>/dev/null)" != 0 ]; then
        coresight_write "$CUR_SINK/enable_sink" 0 || sc_rc=1
    fi
    return "$sc_rc"
}

# phase_arm
# Pick the first traceable remote ETM whose processor may be crashed and
# start tracing it. Modem is crashed only when named by --dsp.
phase_arm() {
    mkdir -p "$STATE_DIR" || test_result_finish FAIL "Cannot create $STATE_DIR"
    [ ! -e "$ST" ] || test_result_finish FAIL "$ST exists from an earlier arm, run --phase verify to restore it first"
    while IFS='|' read -r dev dsp sink rp; do
        if [ -z "$DSP_FILTER" ] && [ "$dsp" = modem ]; then
            log_info "[$dev] modem is crashed only when named with --dsp modem"
            continue
        fi
        reason=$(cre_target_gate "$dsp" "$rp" "$sink")
        case $? in
            0) ;;
            1)
                test_result_record FAIL "$dev ($dsp): $reason"
                continue
                ;;
            *)
                log_info "[$dev] not traceable: $reason"
                continue
                ;;
        esac
        if [ "$rp" = - ]; then
            log_info "[$dev] no remoteproc serves processor $dsp"
            continue
        fi
        pol=$(remoteproc_policy "$rp" recovery) || pol=unknown
        if [ "$pol" != enabled ]; then
            log_info "[$dev] ${rp##*/} recovery policy is '$pol', a crash would leave the processor down"
            continue
        fi
        rdbg=$(remoteproc_debugfs_path "$rp") || rdbg=/nonexistent
        if [ ! -e "$rdbg/crash" ]; then
            log_info "[$dev] ${rp##*/} has no debugfs crash control"
            continue
        fi
        pick="$dev|$dsp|$sink|$rp"
        break
    done <"$OUT_DIR/targets.txt"
    [ -n "${pick:-}" ] || test_result_finish_skip_unless_failed "No remote ETM has a running processor with recovery enabled and a debugfs crash control (see the [dev] lines above)"
    IFS='|' read -r dev dsp sink rp <<EOF2
$pick
EOF2
    reason=$(cre_idle_check) || test_result_finish SKIP "$reason"
    CUR_SRC="$CRE_ROOT/$dev"
    CUR_SINK=$sink
    coresight_write "$sink/enable_sink" 1 || test_result_finish FAIL "Cannot activate ${sink##*/}"
    coresight_try_write "$CUR_SRC/enable_source" 1 "$OUT_DIR/enable.err" || test_result_finish FAIL "Cannot enable $dev into ${sink##*/}: $(cat "$OUT_DIR/enable.err")"
    [ "$(cat "$CUR_SRC/enable_source")" = 1 ] || test_result_finish FAIL "$dev does not read 1 after enabling"
    id=$(coresight_source_traceid "$CUR_SRC") || id=-
    printf '%s|%s|%s|%s|%s\n' "$dev" "$dsp" "$sink" "$rp" "$id" >"$ST" || test_result_finish FAIL "Cannot write $ST"
    KEEP_ARMED=1
    log_info "[arm] $dev ($dsp) tracing into ${sink##*/}, trace ID $id, loading the processor for ${CAPTURE_SECS}s"
    if [ -n "$ACTIVITY_CMD" ]; then
        run_with_managed_timeout "$((CAPTURE_SECS + 20))" "$OUT_DIR" cre-activity sh -c "$ACTIVITY_CMD" </dev/null || log_warn "Activity command exited nonzero"
    fi
    sleep "$CAPTURE_SECS"
    test_result_record PASS "Armed $dev ($dsp) into ${sink##*/}, trace ID $id, state saved in $ST"
}

# phase_trigger
# Crash the armed processor and wait for the kernel's recovery.
phase_trigger() {
    [ -s "$ST" ] || test_result_finish FAIL "No arm state in $STATE_DIR, run --phase arm first"
    IFS='|' read -r dev dsp sink rp id <"$ST"
    KEEP_ARMED=1
    log_info "[trigger] crashing ${rp##*/} ($dsp) through $(remoteproc_debugfs_path "$rp")/crash while $dev is enabled (enable_source=$(cat "$CRE_ROOT/$dev/enable_source" 2>/dev/null))"
    remoteproc_crash_recover "$rp" "$RECOVERY_TIMEOUT" "$OUT_DIR/crash-kernel.log"
    crc=$?
    log_file_with_label_escaped crash-kernel "$OUT_DIR/crash-kernel.log" 40
    case "$crc" in
        0) test_result_record PASS "${rp##*/} ($dsp) crashed and recovered in ${REMOTEPROC_RECOVERY_SECONDS}s" ;;
        1) test_result_record FAIL "${rp##*/} ($dsp) did not recover within ${RECOVERY_TIMEOUT}s after the forced crash, state $(get_remoteproc_state "$rp")" ;;
        2)
            if [ "$PHASE" = all ]; then
                # arm found the control moments ago: no crash was injected, so
                # a later verify PASS would prove nothing.
                test_result_finish FAIL "The remoteproc debugfs crash control of ${rp##*/} disappeared between arm and trigger, no crash was injected"
            fi
            test_result_record SKIP "The remoteproc debugfs crash control of ${rp##*/} disappeared"
            ;;
        *) test_result_record FAIL "Could not inject or attribute the crash of ${rp##*/}, see $OUT_DIR/crash-kernel.log" ;;
    esac
    log_info "[trigger] after recovery: $dev enable_source=$(cat "$CRE_ROOT/$dev/enable_source" 2>/dev/null || printf 'unreadable') ${sink##*/} enable_sink=$(cat "$sink/enable_sink" 2>/dev/null || printf 'unreadable')"
}

# phase_verify
# Read what the sink retained, then trace again after the restart.
phase_verify() {
    [ -s "$ST" ] || test_result_finish FAIL "No arm state in $STATE_DIR, run --phase arm first"
    IFS='|' read -r dev dsp sink rp id <"$ST"
    CUR_SRC="$CRE_ROOT/$dev"
    CUR_SINK=$sink
    d="$OUT_DIR/verify"
    mkdir -p "$d" || test_result_finish FAIL "Cannot create $d"
    st=$(get_remoteproc_state "$rp")
    if [ "$st" = running ]; then
        test_result_record PASS "${rp##*/} ($dsp) is running after the crash"
    else
        test_result_record FAIL "${rp##*/} ($dsp) is '$st' after the crash, not running"
    fi
    if ! coresight_write "$CUR_SRC/enable_source" 0; then
        test_result_record FAIL "$dev cannot be disabled after the crash, enable_source reads $(cat "$CUR_SRC/enable_source" 2>/dev/null)"
    fi
    if run_with_managed_timeout 30 "$d" cre-read cat "/dev/${sink##*/}" >"$d/trace.bin"; then
        coresight_frame_decode "$d/trace.bin" ids "" 4194304 >"$d/ids.txt"
        rb=$(cre_ids_remote "$d/ids.txt" "$id")
        log_info "[verify] ${sink##*/} holds $(wc -c <"$d/trace.bin" | tr -d ' ') bytes, IDs (id bytes): $(tr '\n' ';' <"$d/ids.txt"), remote ETM bytes $rb"
        if [ "$rb" -gt 0 ]; then
            test_result_record PASS "The trace gathered from $dev before the crash is retained in ${sink##*/}: $rb bytes for trace ID $id"
        else
            test_result_record FAIL "${sink##*/} holds no remote trace (ID $id) after the crash of $dsp although $dev was tracing for ${CAPTURE_SECS}s before it"
        fi
    else
        test_result_record FAIL "Reading /dev/${sink##*/} after the crash failed"
    fi
    coresight_write "$sink/enable_sink" 0 || test_result_record FAIL "Cannot release ${sink##*/} after the crash"
    KEEP_ARMED=0
    CUR_SRC=""
    CUR_SINK=""
    rm -f "$ST"
    if [ "$st" = running ]; then
        mkdir -p "$d/fresh" || test_result_finish FAIL "Cannot create $d/fresh"
        log_info "capture: $dev -> ${sink##*/} for ${CAPTURE_SECS}s, activity '${ACTIVITY_CMD:-none}' (after the restart)"
        cre_capture "$dev" "$sink" "$d/fresh" "$CAPTURE_SECS" "$ACTIVITY_CMD" >"$d/fresh/capture.log" 2>&1
        rc=$?
        cat "$d/fresh/capture.log"
        if [ "$rc" -ne 0 ]; then
            test_result_record FAIL "$dev cannot trace again after the $dsp restart: $(cre_fail_reason "$d/fresh" "$d/fresh/capture.log")"
        elif [ "$(cat "$d/fresh/remote-bytes.txt")" -gt 0 ]; then
            test_result_record PASS "$dev traces again after the $dsp restart: $(cat "$d/fresh/remote-bytes.txt") bytes"
        else
            test_result_record FAIL "$dev captured no remote trace after the $dsp restart"
        fi
    fi
    if ! cre_kernel_check "$LOG_MARK" "$OUT_DIR" "the crash flow"; then
        test_result_record FAIL "Kernel logged CoreSight errors, see $OUT_DIR/kernel-cs-faults.log: $(head -n 1 "$OUT_DIR/kernel-cs-faults.log")"
    fi
}

case "$PHASE" in
    arm) phase_arm ;;
    trigger) phase_trigger ;;
    verify) phase_verify ;;
    all)
        phase_arm
        phase_trigger
        phase_verify
        ;;
esac
test_result_finish
