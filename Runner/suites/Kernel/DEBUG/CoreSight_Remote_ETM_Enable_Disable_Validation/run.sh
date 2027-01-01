#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Remote ETM sysfs control paths: enable without an activated sink is refused,
# a non-numeric value is refused, a repeated enable can be undone, and
# enable/disable cycles read back correctly and leave the source and sink
# at 0.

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

TESTNAME="CoreSight_Remote_ETM_Enable_Disable_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DSP_FILTER=""
BUFFER_SIZE="0x40000"
CYCLES="5"

usage() {
    cat <<EOF
Usage: $0 [options]

  --dsp VALUE
      Processors or device names to trace, comma separated (adsp, cdsp, modem, ...). Default every remote ETM.
  --buffer-size VALUE
      ETR buffer size while the sink is an ETR, restored afterwards (default $BUFFER_SIZE)
  --cycles VALUE
      Enable/disable cycles per remote ETM (default $CYCLES)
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
        --buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-size needs a value"
            BUFFER_SIZE=$2
            shift 2
            ;;
        --cycles)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--cycles needs a value"
            CYCLES=$2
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
case "$BUFFER_SIZE" in
    0x*|0X*)
        case "${BUFFER_SIZE#0[xX]}" in
            ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
        esac
        ;;
    ''|*[!0-9]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
esac
case "$CYCLES" in
    ''|*[!0-9]*) test_result_finish FAIL "--cycles must be a number, got '$CYCLES'" ;;
esac
[ "$CYCLES" -ge 1 ] || test_result_finish FAIL "--cycles must be at least 1, got $CYCLES"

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

CUR_SRC=""
CUR_SINK=""
# suite_cleanup
# Disable the remote ETM and sink under test.
suite_cleanup() {
    sc_rc=0
    if [ -n "$CUR_SRC" ] && [ "$(cat "$CUR_SRC/enable_source" 2>/dev/null)" != 0 ]; then
        coresight_write "$CUR_SRC/enable_source" 0 || sc_rc=1
    fi
    if [ -n "$CUR_SINK" ] && [ "$(cat "$CUR_SINK/enable_sink" 2>/dev/null)" != 0 ]; then
        coresight_write "$CUR_SINK/enable_sink" 0 || sc_rc=1
    fi
    return "$sc_rc"
}

# fail_case <message>
# Record a FAIL for the current device and mark the device failed.
fail_case() {
    test_result_record FAIL "$dev: $1"
    dev_ok=0
}

done_devs=0
skipped=0
while IFS='|' read -r dev dsp sink rp; do
    src="$CRE_ROOT/$dev"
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
    reason=$(cre_idle_check) || {
        test_result_record SKIP "$dev: $reason"
        skipped=$((skipped + 1))
        continue
    }
    cre_set_buffer "$sink" "$BUFFER_SIZE" "$ETR_RESTORE" || { test_result_record FAIL "${sink##*/} rejected buffer_size=$BUFFER_SIZE"; continue; }
    CUR_SRC=$src
    CUR_SINK=$sink
    dev_ok=1
    nosink="refused"
    d="$OUT_DIR/$dev"
    mkdir -p "$d" || test_result_finish FAIL "Cannot create $d"
    log_info "[$dev] processor=$dsp sink=${sink##*/} cycles=$CYCLES"

    # 1. No sink is activated: coresight_enable_sysfs() builds the path to an
    #    activated sink and returns -EINVAL when there is none.
    if coresight_try_write "$src/enable_source" 1 "$d/nosink.err"; then
        if [ "$(cat "$src/enable_source")" = 1 ]; then
            fail_case "enable_source=1 was accepted with no sink activated and reads 1, a trace path without a sink"
            coresight_write "$src/enable_source" 0 || fail_case "could not disable after the sink-less enable"
        else
            log_info "[$dev] sink-less enable accepted but reads back 0"
            nosink="accepted without effect (reads back 0)"
        fi
    else
        log_info "[$dev] sink-less enable refused: $(cat "$d/nosink.err")"
        [ "$(cat "$src/enable_source")" = 0 ] || fail_case "enable_source reads $(cat "$src/enable_source") after a refused sink-less enable"
    fi

    # 2. Activate the sink, then write a non-numeric value (kstrtoul fails).
    coresight_write "$sink/enable_sink" 1 || fail_case "cannot activate ${sink##*/}"
    if [ "$dev_ok" -eq 1 ]; then
        if coresight_try_write "$src/enable_source" notanumber "$d/invalid.err"; then
            fail_case "enable_source accepted the non-numeric value 'notanumber'"
        else
            log_info "[$dev] non-numeric value refused: $(cat "$d/invalid.err")"
        fi
        [ "$(cat "$src/enable_source")" = 0 ] || fail_case "enable_source reads $(cat "$src/enable_source") after a refused invalid write"
    fi

    # 3. Enable, repeat the enable, then disable until the source reads 0.
    if [ "$dev_ok" -eq 1 ]; then
        if coresight_write "$src/enable_source" 1; then
            if coresight_try_write "$src/enable_source" 1 "$d/second.err"; then
                log_info "[$dev] repeated enable accepted"
            else
                log_info "[$dev] repeated enable refused: $(cat "$d/second.err")"
            fi
            n=0
            while [ "$n" -lt 2 ] && [ "$(cat "$src/enable_source")" != 0 ]; do
                coresight_try_write "$src/enable_source" 0 "$d/disable.err" || log_info "[$dev] disable write failed: $(cat "$d/disable.err")"
                n=$((n + 1))
            done
            if [ "$(cat "$src/enable_source")" != 0 ]; then
                fail_case "the source is stuck: enable_source still reads $(cat "$src/enable_source") after $n disable writes"
            else
                log_info "[$dev] repeated enable undone with $n disable write(s)"
            fi
        else
            fail_case "enable_source=1 failed or does not read back 1 with ${sink##*/} activated, see the [sysfs] line above"
        fi
    fi

    # 4. Enable/disable cycles with readback.
    i=0
    while [ "$dev_ok" -eq 1 ] && [ "$i" -lt "$CYCLES" ]; do
        i=$((i + 1))
        if ! coresight_write "$src/enable_source" 1; then
            fail_case "cycle $i: enabling failed or does not read back 1"
            break
        fi
        id=$(coresight_source_traceid "$src") || id=-
        if ! coresight_write "$src/enable_source" 0; then
            fail_case "cycle $i: disabling failed or does not read back 0, trace ID was $id"
            break
        fi
        log_info "[$dev] cycle $i/$CYCLES ok, trace ID $id"
    done

    # 5. Sink release.
    coresight_write "$sink/enable_sink" 0 || fail_case "cannot release ${sink##*/}, reads $(cat "$sink/enable_sink" 2>/dev/null)"
    CUR_SRC=""
    CUR_SINK=""
    if [ "$dev_ok" -eq 1 ]; then
        test_result_record PASS "$dev ($dsp): sink-less enable $nosink, invalid value refused, repeated enable undone, $CYCLES enable/disable cycles read back, source and ${sink##*/} released"
        done_devs=$((done_devs + 1))
    fi
done <"$OUT_DIR/targets.txt"

if ! cre_kernel_check "$LOG_MARK" "$OUT_DIR" "the enable/disable cases"; then
    test_result_record FAIL "Kernel logged CoreSight errors during the test, see $OUT_DIR/kernel-cs-faults.log: $(head -n 1 "$OUT_DIR/kernel-cs-faults.log")"
fi
[ "$done_devs" -gt 0 ] || test_result_finish_skip_unless_failed "No remote ETM could be exercised ($skipped skipped, see the SKIP reasons above)"
test_result_finish
