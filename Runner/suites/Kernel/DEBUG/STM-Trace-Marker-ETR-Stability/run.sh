#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat the ftrace -> STM capture into every reachable TMC sink (ETF and each
# ETR) for a bounded number of iterations or seconds. Every iteration must read
# at least --min-bytes of frames with the STM trace ID, leave the sink and STM
# disabled and add no CoreSight kernel fault; shell file descriptors, free
# memory and the bound sink devices are tracked across the run.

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

TESTNAME="STM-Trace-Marker-ETR-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CS_DEVICES=${CS_DEVICES:-/sys/bus/coresight/devices}
DEV_ROOT=${DEV_ROOT:-/dev}
MARKERS=200
SETTLE=3
MIN_BYTES=65536
ITERATIONS=5
DURATION=0
MAX_MEM_DROP_KB=0
ONLY_SINK=""

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--duration S] [--markers N] [--settle S] [--min-bytes B]
          [--max-mem-drop-kb KB] [--sink NAME] [--help]

  --iterations N       captures per sink (default $ITERATIONS)
  --duration S         when above 0, keep repeating until S seconds passed, at least
                       one iteration per sink (default $DURATION)
  --markers N          trace_marker lines per capture (default $MARKERS)
  --settle S           seconds to let ftrace export per capture (default $SETTLE)
  --min-bytes B        smallest sink read that passes (default $MIN_BYTES)
  --max-mem-drop-kb KB fail when MemAvailable fell by more than KB over the run,
                       0 only reports it (default $MAX_MEM_DROP_KB)
  --sink NAME          test only this sink (default: every reachable ETF and ETR)
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--markers|--settle|--min-bytes|--max-mem-drop-kb|--sink)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --markers) MARKERS=$2 ;;
                --settle) SETTLE=$2 ;;
                --min-bytes) MIN_BYTES=$2 ;;
                --max-mem-drop-kb) MAX_MEM_DROP_KB=$2 ;;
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
for spec in "iterations:$ITERATIONS" "duration:$DURATION" "markers:$MARKERS" "settle:$SETTLE" "min-bytes:$MIN_BYTES" "max-mem-drop-kb:$MAX_MEM_DROP_KB"; do
    is_unsigned_number "${spec#*:}" ||
        test_result_finish FAIL "--${spec%%:*} must be an unsigned number, got '${spec#*:}'"
done
[ "$ITERATIONS" -ge 1 ] || test_result_finish FAIL "--iterations must be at least 1"
[ "$MARKERS" -ge 1 ] || test_result_finish FAIL "--markers must be at least 1"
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
log_info "Selection: iterations=$ITERATIONS duration=${DURATION}s markers=$MARKERS settle=${SETTLE}s min-bytes=$MIN_BYTES max-mem-drop-kb=$MAX_MEM_DROP_KB sink=${ONLY_SINK:-all reachable} root=$CS_DEVICES"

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

fd_count() { find "/proc/$$/fd" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' '; }
proc_count() { find /proc -mindepth 1 -maxdepth 1 -name '[0-9]*' 2>/dev/null | wc -l | tr -d ' '; }
etr_ok=0
etr_seen=0
fail_seen=0
skip_reason=""
mem0=$(meminfo_kb MemAvailable || printf '0\n')
fd0=$(fd_count)
procs0=$(proc_count)
start_s=$(awk '{ print int($1) }' /proc/uptime)
: >"$OUT_DIR/iterations.tsv"
printf '%s\n' "iter	sink	kind	bytes	id_bytes	fds	mem_avail_kb" >"$OUT_DIR/iterations.tsv"
iter=0
while :; do
    iter=$((iter + 1))
    now_s=$(awk '{ print int($1) }' /proc/uptime)
    if [ "$iter" -gt "$ITERATIONS" ]; then
        if [ "$DURATION" -le 0 ] || [ $((now_s - start_s)) -ge "$DURATION" ]; then
            break
        fi
    fi
    while IFS= read -r sink; do
        [ -n "$sink" ] || continue
        kind=ETF
        if [ -e "$CS_DEVICES/$sink/buf_modes_available" ]; then
            kind=ETR
            etr_seen=1
        fi
        cap="$OUT_DIR/$sink/iter-$iter"
        mkdir -p "$cap" || test_result_finish FAIL "Cannot create $cap"
        if [ ! -e "$CS_DEVICES/$sink/enable_sink" ]; then
            test_result_record FAIL "iteration $iter: $sink disappeared from $CS_DEVICES, the driver unbound"
            fail_seen=1
            break 2
        fi
        cap_mark=$(kernel_log_mark || printf '0\n')
        coresight_stm_ftrace_capture "$CS_DEVICES" "$DEV_ROOT" "$STM" "$sink" "$cap" "$MARKERS" "$SETTLE" >"$cap/capture.log" 2>&1
        rc=$?
        if [ "$rc" -eq 4 ]; then
            skip_reason="$sink: $(tail -n 1 "$cap/capture.log")"
            log_info "iteration $iter $sink not exercised: $skip_reason"
            continue
        fi
        if [ "$rc" -ne 0 ]; then
            cat "$cap/capture.log"
            test_result_record FAIL "iteration $iter: $sink capture failed: $(tail -n 1 "$cap/capture.log"), see $cap"
            fail_seen=1
            break 2
        fi
        stm_id=$(cat "$cap/stm-id.txt" 2>/dev/null || true)
        if ! detail=$(coresight_stm_marker_verdict "$cap/trace.bin" "$stm_id" "$MIN_BYTES" "$CS_DEVICES/$sink"); then
            cat "$cap/capture.log"
            test_result_record FAIL "iteration $iter: $sink ($kind) capture is empty or short of STM data: $detail, see $cap"
            log_file_with_label "stm-ids-$sink" "$cap/trace.bin.ids" 20
            fail_seen=1
            break 2
        fi
        if [ "$(cat "$CS_DEVICES/$sink/enable_sink" 2>/dev/null)" != 0 ] ||
           [ "$(cat "$CS_DEVICES/$STM/enable_source" 2>/dev/null)" != 0 ]; then
            test_result_record FAIL "iteration $iter: $sink or $STM is still enabled after the capture"
            fail_seen=1
            break 2
        fi
        if kernel_log_since "$cap_mark" "$cap/kernel.log" &&
           coresight_kernel_faults "$cap/kernel.log" "$cap/kernel-faults.log" "$cap/kernel-known.log"; then
            test_result_record FAIL "iteration $iter: kernel CoreSight fault during the $sink capture: $(head -n 1 "$cap/kernel-faults.log")"
            log_file_with_label "kernel-fault-$sink" "$cap/kernel-faults.log" 40
            fail_seen=1
            break 2
        fi
        # Reading a disabled ETR frees its retained buffer.
        coresight_sink_drain "$CS_DEVICES/$sink" "$DEV_ROOT" "$cap"
        [ "$kind" = ETR ] && etr_ok=$((etr_ok + 1))
        idb=-
        [ -z "$stm_id" ] || idb=$(coresight_id_bytes "$cap/trace.bin.ids" "$stm_id")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$iter" "$sink" "$kind" "$(wc -c <"$cap/trace.bin" | tr -d ' ')" "$idb" "$(fd_count)" "$(meminfo_kb MemAvailable || printf '?')" >>"$OUT_DIR/iterations.tsv"
        log_info "iteration $iter $sink ($kind): $detail"
        rm -f "$cap/trace.bin"
    done <"$OUT_DIR/sinks.txt"
done
log_info "Per-iteration table ($OUT_DIR/iterations.tsv):"
cat "$OUT_DIR/iterations.tsv"

mem1=$(meminfo_kb MemAvailable || printf '0\n')
fd1=$(fd_count)
procs1=$(proc_count)
mem_drop=$((mem0 - mem1))
log_info "Resource health: fds $fd0 -> $fd1, processes $procs0 -> $procs1, MemAvailable $mem0 -> $mem1 kB (drop $mem_drop kB)"
if [ "$fd1" -gt "$fd0" ]; then
    test_result_record FAIL "The test shell leaked file descriptors: $fd0 before, $fd1 after $((iter - 1)) iterations"
fi
if [ "$MAX_MEM_DROP_KB" -gt 0 ] && [ "$mem_drop" -gt "$MAX_MEM_DROP_KB" ]; then
    test_result_record FAIL "MemAvailable fell by $mem_drop kB over the run, above --max-mem-drop-kb $MAX_MEM_DROP_KB"
fi
if [ "$fail_seen" -eq 0 ]; then
    test_result_record PASS "$((iter - 1)) iterations of the ftrace STM capture held STM data in every sink read"
fi
if [ "$etr_seen" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No TMC-ETR is reachable from $STM, only the ETF was exercised"
fi
if [ "$etr_ok" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No reachable ETR could be captured: ${skip_reason:-see above}"
fi
test_result_finish
