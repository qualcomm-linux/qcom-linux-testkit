#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate remote ETM trace: every qcom,coresight-remote-etm device (ADSP, CDSP,
# MPSS) is enabled into a reachable TMC sink while its processor runs, the
# capture must hold data for the remote trace ID, and the source and sink must
# disable cleanly.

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

TESTNAME="CoreSight_Remote_ETM_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DSP_FILTER=""
CAPTURE_SECS="5"
ACTIVITY_CMD=""
BUFFER_SIZE="0x40000"

usage() {
    cat <<EOF
Usage: $0 [options]

  --dsp VALUE
      Processors or device names to trace, comma separated (adsp, cdsp, modem, ...). Default every remote ETM.
  --seconds VALUE
      Seconds each remote ETM stays enabled while the processor runs (default $CAPTURE_SECS)
  --activity-cmd VALUE
      Optional shell command that loads the processor during the window (for example a FastRPC client). Default: the processor runs its own workload.
  --buffer-size VALUE
      ETR buffer size while the sink is an ETR, restored afterwards (default $BUFFER_SIZE)
  --help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dsp)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--dsp needs a value"
            DSP_FILTER=$2
            shift 2
            ;;
        --seconds)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--seconds needs a value"
            CAPTURE_SECS=$2
            shift 2
            ;;
        --activity-cmd)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--activity-cmd needs a value"
            ACTIVITY_CMD=$2
            shift 2
            ;;
        --buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-size needs a value"
            BUFFER_SIZE=$2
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
case "$CAPTURE_SECS" in
    ''|*[!0-9]*) test_result_finish FAIL "--seconds must be a number, got '$CAPTURE_SECS'" ;;
esac
[ "$CAPTURE_SECS" -ge 1 ] || test_result_finish FAIL "--seconds must be at least 1, got $CAPTURE_SECS"
case "$BUFFER_SIZE" in
    0x*|0X*)
        case "${BUFFER_SIZE#0[xX]}" in
            ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
        esac
        ;;
    ''|*[!0-9]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
esac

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
# Another owner's session is checked before any sink setting is changed.
reason=$(cre_idle_check) || test_result_finish SKIP "$reason"

verified=0
skipped=0
while IFS='|' read -r dev dsp sink rp; do
    d="$OUT_DIR/$dev"
    mkdir -p "$d" || test_result_finish FAIL "Cannot create $d"
    reason=$(cre_target_gate "$dsp" "$rp" "$sink")
    grc=$?
    case "$grc" in
        0) ;;
        4)
            test_result_record SKIP "$dev ($dsp): $reason"
            skipped=$((skipped + 1))
            continue
            ;;
        *)
            test_result_record FAIL "$dev ($dsp): $reason"
            continue
            ;;
    esac
    if ! cre_set_buffer "$sink" "$BUFFER_SIZE" "$ETR_RESTORE"; then
        test_result_record FAIL "${sink##*/} rejected buffer_size=$BUFFER_SIZE"
        continue
    fi
    log_info "[$dev] processor=$dsp ($(get_remoteproc_state "$rp" 2>/dev/null || printf 'state unknown')) sink=${sink##*/} window=${CAPTURE_SECS}s"
    log_info "capture: $dev -> ${sink##*/} for ${CAPTURE_SECS}s, activity '${ACTIVITY_CMD:-none}'"
    cre_capture "$dev" "$sink" "$d" "$CAPTURE_SECS" "$ACTIVITY_CMD" >"$d/capture.log" 2>&1
    rc=$?
    cat "$d/capture.log"
    case "$rc" in
        0) ;;
        4)
            test_result_record SKIP "$dev: $(cre_fail_reason "$d" "$d/capture.log")"
            skipped=$((skipped + 1))
            continue
            ;;
        *)
            test_result_record FAIL "$dev ($dsp) capture failed: $(cre_fail_reason "$d" "$d/capture.log"), see $d/capture.log"
            continue
            ;;
    esac
    rb=$(cat "$d/remote-bytes.txt")
    id=$(cat "$d/traceid.txt")
    if [ "$rb" -le 0 ]; then
        test_result_record FAIL "$dev ($dsp) produced an empty trace: no formatter data for trace ID $id in $(wc -c <"$d/trace.bin" | tr -d ' ') captured bytes (IDs: $(tr '\n' ';' <"$d/ids.txt")) while $dsp was running"
        continue
    fi
    if [ "$(cat "$CRE_ROOT/$dev/enable_source")" != 0 ] || [ "$(cat "$sink/enable_sink")" != 0 ]; then
        test_result_record FAIL "$dev enable_source=$(cat "$CRE_ROOT/$dev/enable_source") or ${sink##*/} enable_sink=$(cat "$sink/enable_sink") is not 0 after the capture"
        continue
    fi
    if [ "$id" = - ]; then
        test_result_record PASS "$dev ($dsp) captured $rb bytes of remote trace into ${sink##*/} (the source exports no trace ID attribute, data attributed by the only enabled source), disabled cleanly"
    else
        test_result_record PASS "$dev ($dsp) captured $rb bytes for remote trace ID $id into ${sink##*/}, source and sink disabled cleanly"
    fi
    verified=$((verified + 1))
done <"$OUT_DIR/targets.txt"

if ! cre_kernel_check "$LOG_MARK" "$OUT_DIR" "the remote ETM capture"; then
    test_result_record FAIL "Kernel logged CoreSight errors during the test, see $OUT_DIR/kernel-cs-faults.log: $(head -n 1 "$OUT_DIR/kernel-cs-faults.log")"
fi
[ "$verified" -gt 0 ] || test_result_finish_skip_unless_failed "No remote ETM could be traced ($skipped skipped, see the SKIP reasons above)"
test_result_finish
