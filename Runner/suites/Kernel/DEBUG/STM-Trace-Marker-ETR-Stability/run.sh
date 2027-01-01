#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat the ftrace -> STM capture into every reachable TMC sink (ETF and each
# ETR) for a bounded number of iterations or seconds. Every iteration must find
# the trace_marker lines in the STP stream of the STM trace ID with at least
# --min-bytes read, leave the sink and STM disabled and add no CoreSight
# kernel fault; shell file descriptors, free memory and the bound sink devices
# are tracked across the run.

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
MIN_BYTES=""
ITERATIONS=5
DURATION=0
MAX_MEM_DROP_KB=0
ONLY_SINK=""

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--duration S] [--markers N] [--settle S] [--min-bytes B]
          [--max-mem-drop-kb KB] [--sink NAME] [--help]

  --iterations N       captures per sink (default $ITERATIONS)
  --duration S         when above 0, keep repeating after the --iterations captures
                       until S seconds passed in total (default $DURATION)
  --markers N          trace_marker lines per capture (default $MARKERS)
  --settle S           seconds to let ftrace export per capture (default $SETTLE)
  --min-bytes B        smallest sink read that passes (default 16 bytes per marker,
                       the marker text alone)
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
for spec in "iterations:$ITERATIONS" "duration:$DURATION" "markers:$MARKERS" "settle:$SETTLE" "min-bytes:${MIN_BYTES:-0}" "max-mem-drop-kb:$MAX_MEM_DROP_KB"; do
    is_unsigned_number "${spec#*:}" ||
        test_result_finish FAIL "--${spec%%:*} must be an unsigned number, got '${spec#*:}'"
done
[ "$ITERATIONS" -ge 1 ] || test_result_finish FAIL "--iterations must be at least 1"
[ "$MARKERS" -ge 1 ] || test_result_finish FAIL "--markers must be at least 1"
if [ -z "$MIN_BYTES" ]; then
    MIN_BYTES=$((MARKERS * 16))
    MIN_BYTES_FROM="16 bytes per marker"
else
    [ "$MIN_BYTES" -ge 1 ] || test_result_finish FAIL "--min-bytes must be at least 1"
    MIN_BYTES_FROM="--min-bytes"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies od awk wc tr sleep tee cp; then
    test_result_finish SKIP "Image-provided utilities for the STM capture are unavailable (od awk wc tr sleep tee cp)"
fi
# Seed a sane wall clock for readable evidence timestamps. Durations use
# get_monotonic_seconds, so neither call decides a verdict.
ensure_reasonable_clock || log_warn "System clock could not be seeded, evidence timestamps may read 1970"
wait_for_time_sync 10 || log_info "Time is not synchronized yet, durations stay monotonic"
if [ ! -d "$CS_DEVICES" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] ||
    test_result_finish SKIP "Enabling CoreSight components and writing trace_marker needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Selection: iterations=$ITERATIONS duration=${DURATION}s markers=$MARKERS settle=${SETTLE}s min-bytes=$MIN_BYTES ($MIN_BYTES_FROM) max-mem-drop-kb=$MAX_MEM_DROP_KB sink=${ONLY_SINK:-all reachable} root=$CS_DEVICES"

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

if ! STM=$(coresight_stm_device "$CS_DEVICES"); then
    reason=$(coresight_stm_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
coresight_stm_prepare "$STM" "$STM_STATE" 2>"$OUT_DIR/stm-prepare.err"
case $? in
    0) log_info "STM $STM has an STP policy with a default node" ;;
    4) test_result_finish SKIP "STM $STM cannot be configured: $(cat "$OUT_DIR/stm-prepare.err")" ;;
    *) test_result_finish FAIL "STM $STM cannot be configured: $(cat "$OUT_DIR/stm-prepare.err")" ;;
esac

coresight_stm_select_sinks "$CS_DEVICES" "$DEV_ROOT" "$STM" "$ONLY_SINK" "$OUT_DIR/sinks.txt"
case $? in
    0) ;;
    1) test_result_finish SKIP "$STM reaches no TMC sink with a character device under $CS_DEVICES" ;;
    *) test_result_finish FAIL "--sink $ONLY_SINK is not a sink reachable from $STM (reachable: $(tr '\n' ' ' <"$OUT_DIR/sinks.txt"))" ;;
esac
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
exercised=" "
verified=0
owner_stop=""
mem0=$(meminfo_kb MemAvailable || printf '0\n')
fd0=$(fd_count)
procs0=$(proc_count)
start_s=$(get_monotonic_seconds)
: >"$OUT_DIR/iterations.tsv"
printf '%s\n' "iter	sink	kind	bytes	id_bytes	markers	fds	mem_avail_kb" >"$OUT_DIR/iterations.tsv"
iter=0
while :; do
    iter=$((iter + 1))
    now_s=$(get_monotonic_seconds)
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
        sink_cap=$(coresight_sink_capacity "$CS_DEVICES/$sink" 2>/dev/null || true)
        sink_markers=$(coresight_stm_fit_markers "$MARKERS" "$sink_cap")
        sink_min=$MIN_BYTES
        if [ "$sink_markers" -lt "$MARKERS" ]; then
            # 48 to 57 bytes of trace per marker: fit the sink so it does not wrap
            # and every marker stays required.
            [ "$MIN_BYTES_FROM" = "--min-bytes" ] || sink_min=$((sink_markers * 16))
            [ "$iter" -gt 1 ] || log_info "[$sink] writing $sink_markers markers instead of $MARKERS so the $sink_cap byte sink does not wrap (80 bytes per marker), min-bytes $sink_min"
        fi
        cap_mark=$(kernel_log_mark || printf '0\n')
        log_info "iteration $iter [$sink] capture: coresight_stm_ftrace_capture $CS_DEVICES $DEV_ROOT $STM $sink $cap markers=$sink_markers settle=${SETTLE}s min-bytes=$sink_min"
        coresight_stm_ftrace_capture "$CS_DEVICES" "$DEV_ROOT" "$STM" "$sink" "$cap" "$sink_markers" "$SETTLE" >"$cap/capture.log" 2>&1
        rc=$?
        cat "$cap/capture.log"
        if [ "$rc" -eq 5 ]; then
            owner_stop="iteration $iter of $ITERATIONS: another owner holds the trace route or ftrace, stopping: $(coresight_stm_capture_reason "$cap/capture.log")"
            test_result_record SKIP "$owner_stop"
            break 2
        fi
        if [ "$rc" -eq 4 ]; then
            case "$exercised" in
                *" $sink "*)
                    test_result_record FAIL "iteration $iter: $sink captured in an earlier iteration but is no longer usable: $(coresight_stm_capture_reason "$cap/capture.log"), see $cap"
                    fail_seen=1
                    break 2
                    ;;
            esac
            skip_reason="$sink: $(coresight_stm_capture_reason "$cap/capture.log")"
            log_info "iteration $iter $sink not exercised: $skip_reason"
            continue
        fi
        exercised="$exercised$sink "
        if [ "$rc" -ne 0 ]; then
            test_result_record FAIL "iteration $iter: $sink capture failed: $(coresight_stm_capture_reason "$cap/capture.log"), see $cap"
            fail_seen=1
            break 2
        fi
        stm_id=$(cat "$cap/stm-id.txt" 2>/dev/null || true)
        detail=$(coresight_stm_marker_verdict "$cap/trace.bin" "$stm_id" "$sink_min" "$CS_DEVICES/$sink")
        vrc=$?
        if [ "$vrc" -ne 0 ]; then
            test_result_record FAIL "iteration $iter: $sink ($kind) capture failed the STM marker check: $detail, see $cap"
            log_file_with_label "stm-ids-$sink" "$cap/trace.bin.ids" 20
            log_file_with_label "stm-markers-$sink" "$cap/trace.bin.markers" 60
            [ "$vrc" -ne 3 ] || coresight_stm_loss_evidence "$cap/trace.bin" "$CS_DEVICES/$sink" "stm-loss-$sink"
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
           coresight_kernel_faults_report "$cap/kernel.log" "$cap/kernel-faults.log" "$cap/kernel-known.log" "iteration $iter kernel-faults-$sink"; then
            test_result_record FAIL "iteration $iter: kernel CoreSight fault during the $sink capture: $(head -n 1 "$cap/kernel-faults.log")"
            fail_seen=1
            break 2
        fi
        # Reading a disabled ETR frees its retained buffer.
        coresight_sink_drain "$CS_DEVICES/$sink" "$DEV_ROOT" "$cap"
        [ "$kind" = ETR ] && etr_ok=$((etr_ok + 1))
        idb=-
        [ -z "$stm_id" ] || idb=$(coresight_id_bytes "$cap/trace.bin.ids" "$stm_id")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$iter" "$sink" "$kind" "$(wc -c <"$cap/trace.bin" | tr -d ' ')" "$idb" "$(awk '$1 == "total" { print $2 }' "$cap/trace.bin.markers")/$sink_markers" "$(fd_count)" "$(meminfo_kb MemAvailable || printf '?')" >>"$OUT_DIR/iterations.tsv"
        log_info "iteration $iter $sink ($kind): $detail"
        verified=$((verified + 1))
        rm -f "$cap/trace.bin"
    done <"$OUT_DIR/sinks.txt"
    if [ "$verified" -eq 0 ]; then
        log_info "iteration $iter exercised no sink, stopping the loop"
        break
    fi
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
if [ -n "$owner_stop" ]; then
    test_result_finish_skip_unless_failed "The stability run did not complete: $owner_stop"
fi
if [ "$fail_seen" -eq 0 ] && [ "$verified" -gt 0 ]; then
    test_result_record PASS "$((iter - 1)) iterations, $verified sink captures: the ftrace STM export carried the trace_marker lines into every sink read"
fi
if [ "$etr_seen" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No TMC-ETR is reachable from $STM, only the ETF was exercised"
fi
if [ "$etr_ok" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No reachable ETR could be captured: ${skip_reason:-see above}"
fi
test_result_finish
