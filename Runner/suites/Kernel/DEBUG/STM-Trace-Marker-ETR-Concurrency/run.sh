#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the ftrace -> STM path under concurrent writers: --workers processes
# write trace_marker at the same time (plus the sched_switch events they cause)
# while the ftrace STM source exports into each reachable TMC sink, ETF and
# ETR. Every writer must complete and the sink must hold --min-bytes of frames
# with the STM trace ID.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/coresight_common.sh"

TESTNAME="STM-Trace-Marker-ETR-Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CS_DEVICES=${CS_DEVICES:-/sys/bus/coresight/devices}
DEV_ROOT=${DEV_ROOT:-/dev}
WORKERS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '2\n')
case "$WORKERS" in
    ''|*[!0-9]*) WORKERS=2 ;;
esac
[ "$WORKERS" -le 8 ] || WORKERS=8
[ "$WORKERS" -ge 2 ] || WORKERS=2
MARKERS=2000
SETTLE=5
MIN_BYTES=65536
ONLY_SINK=""

usage() {
    cat <<EOF2
Usage: $0 [--workers N] [--markers N] [--settle SECONDS] [--min-bytes BYTES] [--sink NAME] [--help]

  --workers N      concurrent trace_marker writer processes (default $WORKERS, online CPUs
                   within 2..8)
  --markers N      total trace_marker lines per sink, split over the workers (default $MARKERS)
  --settle S       seconds to let ftrace export before stopping (default $SETTLE)
  --min-bytes B    smallest sink read that passes (default $MIN_BYTES)
  --sink NAME      test only this sink, for example tmc_etr0 (default: every
                   reachable ETF and ETR)
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers|--markers|--settle|--min-bytes|--sink)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --workers) WORKERS=$2 ;;
                --markers) MARKERS=$2 ;;
                --settle) SETTLE=$2 ;;
                --min-bytes) MIN_BYTES=$2 ;;
                --sink) ONLY_SINK=$2 ;;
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
for spec in "workers:$WORKERS" "markers:$MARKERS" "settle:$SETTLE" "min-bytes:$MIN_BYTES"; do
    is_unsigned_number "${spec#*:}" ||
        test_result_finish FAIL "--${spec%%:*} must be an unsigned number, got '${spec#*:}'"
done
[ "$WORKERS" -ge 2 ] || test_result_finish FAIL "--workers must be at least 2 for a concurrency test"
[ "$MARKERS" -ge "$WORKERS" ] || test_result_finish FAIL "--markers must be at least --workers"
[ "$MIN_BYTES" -ge 1 ] || test_result_finish FAIL "--min-bytes must be at least 1"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies od awk wc tr sleep; then
    test_result_finish SKIP "Image-provided utilities for the STM capture are unavailable (od awk wc tr sleep)"
fi
[ -d "$CS_DEVICES" ] ||
    test_result_finish SKIP "No runtime CoreSight bus at $CS_DEVICES, the kernel needs CONFIG_CORESIGHT"
[ "$(id -u)" -eq 0 ] ||
    test_result_finish SKIP "Enabling CoreSight components and writing trace_marker needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Selection: workers=$WORKERS markers=$MARKERS settle=${SETTLE}s min-bytes=$MIN_BYTES sink=${ONLY_SINK:-all reachable} root=$CS_DEVICES"

STM_STATE="$OUT_DIR/stm-state.txt"
cleanup() {
    cleanup_rc=0
    coresight_ctcu_release
    if ! coresight_stm_release "$STM_STATE"; then
        log_fail "The STP policy or module set up for the STM could not be fully removed, see $STM_STATE"
        cleanup_rc=1
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "STM trace marker capture interrupted, inspect $OUT_DIR"' HUP INT TERM

STM=$(coresight_stm_device "$CS_DEVICES") ||
    test_result_finish SKIP "No CoreSight STM source with an STM class device ($DEV_ROOT/stm*) under $CS_DEVICES, the kernel needs CONFIG_CORESIGHT_STM and the device tree an enabled arm,coresight-stm node"
coresight_stm_prepare "$STM" "$STM_STATE" 2>"$OUT_DIR/stm-prepare.err"
case $? in
    0) log_info "STM $STM has an STP policy with a default node" ;;
    4) test_result_finish SKIP "STM $STM cannot be configured: $(cat "$OUT_DIR/stm-prepare.err")" ;;
    *) test_result_finish FAIL "STM $STM cannot be configured: $(cat "$OUT_DIR/stm-prepare.err")" ;;
esac

if ! coresight_stm_reachable_sinks "$CS_DEVICES" "$DEV_ROOT" "$STM" >"$OUT_DIR/sinks.txt"; then
    test_result_finish SKIP "$STM reaches no TMC sink with a character device under $CS_DEVICES"
fi
if [ -n "$ONLY_SINK" ]; then
    grep -x -- "$ONLY_SINK" "$OUT_DIR/sinks.txt" >"$OUT_DIR/sinks.sel" ||
        test_result_finish FAIL "--sink $ONLY_SINK is not a sink reachable from $STM (reachable: $(tr '\n' ' ' <"$OUT_DIR/sinks.txt"))"
    mv "$OUT_DIR/sinks.sel" "$OUT_DIR/sinks.txt"
fi
log_info "Sinks reachable from $STM: $(tr '\n' ' ' <"$OUT_DIR/sinks.txt")"

if coresight_etr_devices "$CS_DEVICES" >"$OUT_DIR/etr-devices.txt"; then
    log_info "$(coresight_ctcu_prepare "$CS_DEVICES")"
fi

etr_tested=0
etr_seen=0
while IFS= read -r sink; do
    [ -n "$sink" ] || continue
    kind=ETF
    if [ -e "$CS_DEVICES/$sink/buf_modes_available" ]; then
        kind=ETR
        etr_seen=1
    fi
    cap="$OUT_DIR/$sink"
    mkdir -p "$cap" || test_result_finish FAIL "Cannot create $cap"
    log_info "[$sink] $kind buffer=$(coresight_sink_capacity "$CS_DEVICES/$sink" 2>/dev/null || printf unknown) bytes"
    cap_mark=$(kernel_log_mark || printf '0\n')
    coresight_stm_ftrace_capture "$CS_DEVICES" "$DEV_ROOT" "$STM" "$sink" "$cap" "$MARKERS" "$SETTLE" "$WORKERS" >"$cap/capture.log" 2>&1
    rc=$?
    cat "$cap/capture.log"
    case "$rc" in
        0)
            stm_id=$(cat "$cap/stm-id.txt" 2>/dev/null || true)
            if detail=$(coresight_stm_marker_verdict "$cap/trace.bin" "$stm_id" "$MIN_BYTES" "$CS_DEVICES/$sink"); then
                test_result_record PASS "$sink ($kind) carried the ftrace STM export (all $WORKERS concurrent writers completed; only aggregate size and STM trace ID are checked, not per-writer markers): $detail"
            else
                test_result_record FAIL "$sink ($kind) capture is empty or short of STM data: $detail, see $cap"
                log_file_with_label "stm-ids-$sink" "$cap/trace.bin.ids" 20
            fi
            [ "$kind" = ETR ] && etr_tested=1
            done_n=$(find "$cap" -name 'writer-*.done' | wc -l | tr -d ' ')
            if [ "$done_n" -ne "$WORKERS" ]; then
                test_result_record FAIL "$sink: only $done_n of $WORKERS concurrent writers completed, see $cap"
            fi
            if [ "$(cat "$CS_DEVICES/$sink/enable_sink" 2>/dev/null)" != 0 ] ||
               [ "$(cat "$CS_DEVICES/$STM/enable_source" 2>/dev/null)" != 0 ]; then
                test_result_record FAIL "$sink or $STM is still enabled after the capture (sink=$(cat "$CS_DEVICES/$sink/enable_sink" 2>/dev/null) source=$(cat "$CS_DEVICES/$STM/enable_source" 2>/dev/null))"
            fi
            ;;
        4)
            test_result_record SKIP "$sink was not exercised: $(tail -n 1 "$cap/capture.log")"
            ;;
        *)
            test_result_record FAIL "$sink capture failed: $(tail -n 1 "$cap/capture.log"), see $cap"
            ;;
    esac
    if kernel_log_since "$cap_mark" "$cap/kernel.log" &&
       coresight_kernel_faults "$cap/kernel.log" "$cap/kernel-faults.log" "$cap/kernel-known.log"; then
        test_result_record FAIL "The kernel logged a CoreSight fault during the $sink capture: $(head -n 1 "$cap/kernel-faults.log")"
        log_file_with_label "kernel-fault-$sink" "$cap/kernel-faults.log" 40
    fi
    # Reading a disabled ETR frees its retained sysfs buffer.
    coresight_sink_drain "$CS_DEVICES/$sink" "$DEV_ROOT" "$cap"
done <"$OUT_DIR/sinks.txt"

if [ "$etr_seen" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No TMC-ETR is reachable from $STM, only the ETF was exercised"
fi
if [ "$etr_tested" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No reachable ETR could be captured, see the per-sink SKIP reasons above"
fi
test_result_finish
