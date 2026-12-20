#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate TraceNoC stability on one TPDM to TraceNoC route: after one control
# capture, repeat enable, TPDM integration-test data, disable and sink read
# for a bounded number of iterations. Every capture must deliver the test
# data under the route's trace ID, the TPDM and sink must be released and
# system resources must stay stable. Only one route is exercised, because
# enabling TPDMs route after route has reset some SoCs.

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

TESTNAME="TraceNoC-TPDM-Trace-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

ITERATIONS=10
DURATION=0
TPDM_SEL=""
HEALTH_EVERY=5
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_KERNEL_GROWTH_KB=65536
MAX_TASK_GROWTH=32

usage() {
    cat <<EOF
Usage: $0 [options]

  --iterations N        Test captures to run, 0 for no limit (default $ITERATIONS)
  --duration S          Seconds to run, 0 for no limit (default $DURATION).
                        The run stops at whichever limit comes first.
  --tpdm NAME           Route of this TPDM, by CoreSight device (tpdm23) or
                        device-tree node (tpdm@111a6000). Default: the first
                        route with a readable sink.
  --health-every N      Check system resources every N captures (default $HEALTH_EVERY)
  --max-file-growth N   Allowed growth of allocated file handles (default $MAX_FILE_GROWTH)
  --max-slab-growth-kb N
                        Allowed growth of slab (default $MAX_SLAB_GROWTH_KB)
  --max-kernel-growth-kb N
                        Allowed growth of kernel-held memory (default $MAX_KERNEL_GROWTH_KB)
  --max-task-growth N   Allowed growth of the task count (default $MAX_TASK_GROWTH)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--tpdm|--health-every|--max-file-growth|--max-slab-growth-kb|--max-kernel-growth-kb|--max-task-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --tpdm) TPDM_SEL=$2 ;;
                --health-every) HEALTH_EVERY=$2 ;;
                --max-file-growth) MAX_FILE_GROWTH=$2 ;;
                --max-slab-growth-kb) MAX_SLAB_GROWTH_KB=$2 ;;
                --max-kernel-growth-kb) MAX_KERNEL_GROWTH_KB=$2 ;;
                --max-task-growth) MAX_TASK_GROWTH=$2 ;;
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
for spec in "iterations:$ITERATIONS:0" "duration:$DURATION:0" "health-every:$HEALTH_EVERY:1" \
            "max-file-growth:$MAX_FILE_GROWTH:0" "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0" "max-kernel-growth-kb:$MAX_KERNEL_GROWTH_KB:0" \
            "max-task-growth:$MAX_TASK_GROWTH:0"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
if [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations and --duration are both 0, set at least one limit"
fi
case "$TPDM_SEL" in
    *[!A-Za-z0-9@,._-]*) test_result_finish FAIL "--tpdm must be a CoreSight device or DT node name, got '$TPDM_SEL'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink wc sort; then
    test_result_finish SKIP "Image-provided utilities for TraceNoC validation are unavailable (awk od cat readlink wc sort)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

TNOC_LOADED=0
# cleanup
# Unload coresight-tnoc only when this test loaded it.
cleanup() {
    if [ "$TNOC_LOADED" -eq 1 ]; then
        TNOC_LOADED=0
        modprobe -r coresight-tnoc >/dev/null 2>&1 ||
            log_warn "The coresight-tnoc module loaded by this test is still in use"
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "TraceNoC stability validation interrupted, inspect $OUT_DIR"' HUP INT TERM

if ! dt_list_compatible_nodes '(^|[[:space:]])qcom,coresight-i?tnoc([[:space:]]|$)' regex >"$OUT_DIR/tnoc-dt-nodes.txt"; then
    test_result_finish SKIP "The runtime device tree has no enabled qcom,coresight-tnoc or qcom,coresight-itnoc node, this SoC has no TraceNoC"
fi
[ -d "$CS_ROOT" ] ||
    test_result_finish FAIL "TraceNoC DT nodes exist but $CS_ROOT is missing, CoreSight is not enabled in this kernel"
tnoc_devs=""
for dev in "$CS_ROOT"/traceNoc*; do
    [ -e "$dev" ] && tnoc_devs="$tnoc_devs ${dev##*/}"
done
if [ -z "$tnoc_devs" ] && modprobe coresight-tnoc >/dev/null 2>&1; then
    TNOC_LOADED=1
    for dev in "$CS_ROOT"/traceNoc*; do
        [ -e "$dev" ] && tnoc_devs="$tnoc_devs ${dev##*/}"
    done
fi
[ -n "$tnoc_devs" ] ||
    test_result_finish FAIL "The device tree has TraceNoC nodes but no TraceNoC CoreSight device is registered, see TraceNoC-TPDM-Trace-Capture"
coresight_tpdm_tnoc_routes "$CS_ROOT" "$tnoc_devs" >"$OUT_DIR/routes.txt"
[ -s "$OUT_DIR/routes.txt" ] ||
    test_result_finish SKIP "No TPDM with an integration_test control is connected to a TraceNoC input, no route to exercise"
if [ -n "$TPDM_SEL" ]; then
    awk -v want="$TPDM_SEL" '$1 == want || $3 == want' "$OUT_DIR/routes.txt" >"$OUT_DIR/selected.txt"
    [ -s "$OUT_DIR/selected.txt" ] ||
        test_result_finish FAIL "--tpdm $TPDM_SEL is not a TPDM with an integration_test control feeding a TraceNoC, choose one of: $(awk '{ printf "%s(%s) ", $1, $3 }' "$OUT_DIR/routes.txt")"
else
    cp "$OUT_DIR/routes.txt" "$OUT_DIR/selected.txt"
fi
SRC=""
while read -r src tnoc _; do
    if sink=$(coresight_find_sink "$CS_ROOT/$tnoc" /dev ""); then
        SRC=$src
        TNOC=$tnoc
        SINK=$sink
        break
    fi
done <"$OUT_DIR/selected.txt"
[ -n "$SRC" ] || test_result_finish SKIP "No TPDM to TraceNoC route reaches a readable trace sink"
id_hex=$(coresight_route_traceid "$CS_ROOT" "$TNOC") || id_hex=""
MIN_DELTA=$((CORESIGHT_TPDM_TEST_WRITES * CORESIGHT_TPDM_TEST_BYTES_PER_WRITE))
log_info "Route $SRC -> $TNOC -> ${SINK##*/}, trace ID ${id_hex:-not exported}, limits: iterations=$ITERATIONS duration=${DURATION}s"

LOG_MARK=$(kernel_log_mark || printf '0\n')
BASE=$(system_resource_snapshot)
CTL="$OUT_DIR/control"
mkdir -p "$CTL" || test_result_finish FAIL "Cannot create $CTL"
coresight_tpdm_capture "$CS_ROOT" /dev "$CS_ROOT/$SRC" "$SINK" "$CTL" 0 >"$CTL/capture.log" 2>&1
rc=$?
cat "$CTL/capture.log"
case "$rc" in
    0) ;;
    4) test_result_finish SKIP "The route $SRC -> $TNOC is in use by other tracing, leave existing sessions untouched" ;;
    *) test_result_finish FAIL "The control capture through $SRC -> $TNOC -> ${SINK##*/} failed, see $CTL" ;;
esac
coresight_frame_id_bytes "$CTL/trace.bin" >"$CTL/trace-ids.txt"
log_info "[CONTROL] no integration_test write: $(wc -c <"$CTL/trace.bin" | tr -d ' ') bytes in ${SINK##*/}, IDs (id bytes): $(tr '\n' ';' <"$CTL/trace-ids.txt")"

printf 'iteration\tresult\tvalue\tbytes\ttest_id_bytes\tcontrol_id_bytes\tfile_handles\tsunreclaim_kb\ttasks\n' >"$OUT_DIR/iterations.tsv"
CAP="$OUT_DIR/capture"
START=$(get_monotonic_seconds)
FIRST_FAIL=""
# integration_test value 1 emits 64-bit and value 2 32-bit ATB transfers.
# The first capture finds the value that delivers data on this route, as
# TraceNoC-TPDM-Trace-Capture does, and later captures repeat it.
VALUES="1 2"
i=0
while :; do
    if [ "$ITERATIONS" -gt 0 ] && [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - START)) -ge "$DURATION" ]; then
        break
    fi
    i=$((i + 1))
    reason=""
    used=-
    bytes=-
    tb=-
    cb=-
    tried=""
    for value in $VALUES; do
        rm -rf "$CAP"
        mkdir -p "$CAP" || test_result_finish FAIL "Cannot create $CAP"
        coresight_tpdm_capture "$CS_ROOT" /dev "$CS_ROOT/$SRC" "$SINK" "$CAP" "" "$value" >"$CAP/capture.log" 2>&1
        rc=$?
        if [ "$rc" -ne 0 ]; then
            reason="the capture with integration_test=$value failed: $(tail -n 1 "$CAP/capture.log")"
            break
        fi
        coresight_frame_id_bytes "$CAP/trace.bin" >"$CAP/trace-ids.txt"
        bytes=$(wc -c <"$CAP/trace.bin" | tr -d ' ')
        if [ -n "$id_hex" ]; then
            tb=$(coresight_id_bytes "$CAP/trace-ids.txt" "$((id_hex))")
            cb=$(coresight_id_bytes "$CTL/trace-ids.txt" "$((id_hex))")
            if [ $((tb - cb)) -ge "$MIN_DELTA" ]; then
                used=$value
                break
            fi
        else
            coresight_grown_ids "$CTL/trace-ids.txt" "$CAP/trace-ids.txt" "$MIN_DELTA" >"$CAP/grown-ids.txt"
            if [ "$(awk 'END { print NR }' "$CAP/grown-ids.txt")" -eq 1 ]; then
                read -r _ tb cb <"$CAP/grown-ids.txt"
                used=$value
                break
            fi
        fi
        tried="$tried value $value: IDs $(tr '\n' ';' <"$CAP/trace-ids.txt")"
    done
    if [ -z "$reason" ] && [ "$used" = - ]; then
        reason="no TPDM test data reached ${SINK##*/} under ${id_hex:-a single grown trace ID} (control $(tr '\n' ';' <"$CTL/trace-ids.txt"),$tried expected at least $MIN_DELTA more bytes), TraceNoC-TPDM-Trace-Capture reports the same route (some TPDMs have a known integration_test hardware issue, qualcomm-linux/kernel#1699, choose another route with --tpdm)"
    fi
    [ "$used" = - ] || VALUES=$used
    if [ -z "$reason" ] &&
       { [ "$(cat "$CS_ROOT/$SRC/enable_source" 2>/dev/null)" != 0 ] || [ "$(cat "$SINK/enable_sink" 2>/dev/null)" != 0 ]; }; then
        reason="$SRC or ${SINK##*/} is still enabled after the capture"
    fi
    snap=""
    if [ -z "$reason" ] && [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        snap=$(system_resource_snapshot)
        if ! growth=$(system_resource_growth "$BASE" "$snap" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
            reason="resources grew: $growth"
        fi
    fi
    state=ok
    [ -z "$reason" ] || state=FAIL
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$state" "$used" "$bytes" "$tb" "$cb" \
        "$(system_resource_field "$snap" file_handles)" "$(system_resource_field "$snap" sunreclaim_kb)" \
        "$(system_resource_field "$snap" tasks)" >>"$OUT_DIR/iterations.tsv"
    if [ -n "$reason" ]; then
        FIRST_FAIL=$i
        log_info "[CAPTURE] $i FAIL integration_test=$used bytes=$bytes test_id_bytes=$tb control_id_bytes=$cb IDs (id bytes): $(tr '\n' ';' <"$CAP/trace-ids.txt" 2>/dev/null)"
        cat "$CAP/capture.log" 2>/dev/null
        mv "$CAP" "$OUT_DIR/iteration-$i-failed" 2>/dev/null || true
        test_result_record FAIL "First failing capture $i through $SRC -> $TNOC: $reason, see $OUT_DIR/iteration-$i-failed"
        break
    fi
    if [ "$i" -le 10 ] || [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        log_info "[CAPTURE] $i ok integration_test=$used bytes=$bytes test_id_bytes=$tb control_id_bytes=$cb delta=$((tb - cb)) (at least $MIN_DELTA) IDs (id bytes): $(tr '\n' ';' <"$CAP/trace-ids.txt")${snap:+, $snap}"
    fi
done
ELAPSED=$(($(get_monotonic_seconds) - START))
rm -rf "$CAP"
END_SNAP=$(system_resource_snapshot)
log_info "Resources at start: $BASE, at end: $END_SNAP"
tsv_group_summary "$OUT_DIR/iterations.tsv" 5 3 >"$OUT_DIR/test-bytes-summary.txt"
log_info "[test-bytes] columns: integration_test rows test_id_bytes min avg max, control $cb bytes for the same ID"
log_file_with_label test-bytes "$OUT_DIR/test-bytes-summary.txt" 10
if [ -z "$FIRST_FAIL" ]; then
    if [ "$i" -eq 0 ]; then
        test_result_record FAIL "No capture ran within the limits"
    else
        test_result_record PASS "$i captures through $SRC -> $TNOC -> ${SINK##*/} in ${ELAPSED}s: every capture delivered at least $MIN_DELTA test bytes (integration_test=$VALUES) under ${id_hex:-a single grown trace ID} and released the TPDM and sink"
        if growth=$(system_resource_growth "$BASE" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
            test_result_record PASS "Resources stable across the run: $(system_resource_summary "$BASE" "$END_SNAP")"
        else
            test_result_record FAIL "Resources grew across the run: $growth"
        fi
    fi
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "Kernel logged CoreSight errors during the run, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the run were not checked"
fi

test_result_finish
