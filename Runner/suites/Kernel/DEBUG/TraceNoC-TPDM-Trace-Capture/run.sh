#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate Qualcomm Trace Network On Chip (TraceNoC) support: every enabled
# TNOC device-tree node registers a CoreSight link, and test data emitted by
# a TPDM connected to a TNOC input reaches a trace sink tagged with the trace
# ID of that route, measured against a control capture of the same route.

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

TESTNAME="TraceNoC-TPDM-Trace-Capture"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

TPDM_SEL=""

usage() {
    cat <<EOF
Usage: $0 [options]

Captures TPDM test data through a runtime-discovered TraceNoC route.

  --tpdm NAME   Exercise the route of this TPDM, named by its CoreSight device
                (tpdm23) or device-tree node (tpdm@111a6000). Default: the
                first route with a readable sink.
EOF
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --tpdm)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--tpdm needs a value"
            TPDM_SEL=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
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
        if modprobe -r coresight-tnoc >/dev/null 2>&1; then
            log_info "Unloaded the coresight-tnoc module loaded by this test"
        else
            log_warn "The coresight-tnoc module loaded by this test is still in use"
        fi
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "TraceNoC capture interrupted, inspect restoration evidence in $OUT_DIR"' HUP INT TERM

dt_list_compatible_nodes '(^|[[:space:]])qcom,coresight-i?tnoc([[:space:]]|$)' regex \
    >"$OUT_DIR/tnoc-dt-nodes.txt" || true
dt_count=$(awk 'NF' "$OUT_DIR/tnoc-dt-nodes.txt" | wc -l | tr -d ' ')
if [ "$dt_count" -eq 0 ]; then
    test_result_finish SKIP "The runtime device tree has no enabled qcom,coresight-tnoc or qcom,coresight-itnoc node, this SoC has no TraceNoC"
fi
log_info "Enabled TraceNoC DT nodes: $dt_count"
LOG_MARK=$(kernel_log_mark || printf '0\n')
[ -d "$CS_ROOT" ] ||
    test_result_finish FAIL "TraceNoC DT nodes exist but $CS_ROOT is missing, CoreSight is not enabled in this kernel"

tnoc_registered=0
for dev in "$CS_ROOT"/traceNoc*; do
    [ -e "$dev" ] && tnoc_registered=1
done
if [ "$tnoc_registered" -eq 0 ]; then
    tnoc_cfg=$(kernel_config_state CONFIG_CORESIGHT_TNOC 2>/dev/null || printf '%s\n' unknown)
    if [ "$tnoc_cfg" = m ] || [ "$tnoc_cfg" = unknown ]; then
        if modprobe coresight-tnoc >/dev/null 2>&1; then
            TNOC_LOADED=1
            log_info "Loaded the coresight-tnoc module"
        fi
    fi
fi

tnoc_devs=""
while IFS= read -r node; do
    [ -n "$node" ] || continue
    compat=$(dt_property_text "$node" compatible 2>/dev/null || printf 'unknown')
    if dev=$(coresight_device_for_dt_node "$CS_ROOT" "$node"); then
        drv=$(platform_device_driver_name "$(readlink -f "$dev/..")" 2>/dev/null || printf 'unbound')
        test_result_record PASS "TraceNoC ${node##*/} ($compat) registered as ${dev##*/}, driver $drv"
        tnoc_devs="$tnoc_devs ${dev##*/}"
    else
        test_result_record FAIL "Enabled TraceNoC node $node ($compat) has no CoreSight device, CONFIG_CORESIGHT_TNOC=$(kernel_config_state CONFIG_CORESIGHT_TNOC 2>/dev/null || printf 'unknown')"
    fi
done <"$OUT_DIR/tnoc-dt-nodes.txt"
[ -n "$tnoc_devs" ] || test_result_finish FAIL "No TraceNoC CoreSight device registered for $dt_count enabled DT nodes"

# Route candidates: TPDMs whose output port feeds a TraceNoC directly, so the
# data carries that TraceNoC's trace ID.
: >"$OUT_DIR/candidates.txt"
for src in "$CS_ROOT"/tpdm*; do
    [ -e "$src/enable_source" ] || continue
    [ -e "$src/integration_test" ] || continue
    src_node=$(coresight_dt_node "$src" || printf 'none')
    for tgt in $(coresight_out_targets "$src"); do
        case " $tnoc_devs " in
            *" $tgt "*) printf '%s %s %s\n' "${src##*/}" "$tgt" "${src_node##*/}" >>"$OUT_DIR/candidates.txt" ;;
        esac
    done
done
if [ ! -s "$OUT_DIR/candidates.txt" ]; then
    test_result_finish SKIP "No TPDM with an integration_test control is connected to a TraceNoC input, no route to exercise"
fi
routes=$(awk '{ printf "%s(%s) %s; ", $1, $3, $2 }' "$OUT_DIR/candidates.txt")
log_info "TPDM to TraceNoC routes: $routes"
if [ -n "$TPDM_SEL" ]; then
    awk -v want="$TPDM_SEL" '$1 == want || $3 == want' "$OUT_DIR/candidates.txt" >"$OUT_DIR/selected.txt"
    if [ ! -s "$OUT_DIR/selected.txt" ]; then
        test_result_finish FAIL "--tpdm $TPDM_SEL is not a TPDM with an integration_test control feeding a TraceNoC, choose one of: $routes"
    fi
    mv "$OUT_DIR/selected.txt" "$OUT_DIR/candidates.txt"
    log_info "Exercising the route selected by --tpdm $TPDM_SEL"
fi

# route_traceid <device>
# Print the trace ID that tags data leaving a TraceNoC: its own traceid, or
# for an interconnect TNOC without one, the traceid of the nearest
# downstream TraceNoC. A TPDA re-tags data without exporting its ID, so the
# search stops there. Return 1 when the ID is not known.
route_traceid() {
    rt_frontier=$1
    rt_depth=0
    while [ -n "$rt_frontier" ] && [ "$rt_depth" -lt 8 ]; do
        rt_next=""
        for rt_dev in $rt_frontier; do
            if [ -r "$CS_ROOT/$rt_dev/traceid" ]; then
                cat "$CS_ROOT/$rt_dev/traceid" 2>/dev/null && return 0
            fi
            case "$rt_dev" in
                tpda*) continue ;;
            esac
            rt_next="$rt_next $(coresight_out_targets "$CS_ROOT/$rt_dev" | tr '\n' ' ')"
        done
        rt_frontier=$rt_next
        rt_depth=$((rt_depth + 1))
    done
    return 1
}

# id_bytes <trace-ids-file> <id>
# Print the data byte count recorded for one trace ID, 0 when absent.
id_bytes() {
    awk -v id="$2" '$1 == id { n = $2 } END { print n + 0 }' "$1"
}

# grown_ids <control-ids> <test-ids> <min-bytes>
# Print "<id> <test-bytes> <control-bytes>" for every trace ID whose data grew
# by at least <min-bytes> from the control capture to the test capture.
grown_ids() {
    awk -v min="$3" '
        FILENAME == ARGV[1] { ctl[$1] = $2; next }
        $2 - ctl[$1] >= min { print $1, $2, ctl[$1] + 0 }
    ' "$1" "$2"
}

MIN_DELTA=$((CORESIGHT_TPDM_TEST_WRITES * CORESIGHT_TPDM_TEST_BYTES_PER_WRITE))
# Exercise only the first route with a readable sink, or the one selected by
# --tpdm. integration_test checks that route's path and links, so a route
# without the data fails; enabling TPDMs route after route has also reset
# some SoCs. Once a route was enabled, a capture error ends the loop too,
# so a systematic error cannot walk every TPDM. Only routes without a
# readable sink or with a busy source or sink are passed over.
captured=0
attempted=0
busy=0
while read -r src tnoc _; do
    sink=$(coresight_find_sink "$CS_ROOT/$tnoc" /dev "") || {
        log_info "No readable sink downstream of $tnoc for $src"
        continue
    }
    attempted=$((attempted + 1))
    run_dir="$OUT_DIR/$src-$tnoc"
    mkdir -p "$run_dir/control" || test_result_finish FAIL "Cannot create $run_dir/control"
    # The control run enables the same route without integration_test writes,
    # so TraceNoC SYNC, FLAG and FREQ_TS packets are not counted as test data.
    coresight_tpdm_capture "$CS_ROOT" /dev "$CS_ROOT/$src" "$sink" "$run_dir/control" 0 \
        >"$run_dir/control.log" 2>&1
    rc=$?
    cat "$run_dir/control.log"
    case "$rc" in
        0) ;;
        4)
            busy=$((busy + 1))
            continue
            ;;
        *)
            captured=3
            test_result_record FAIL "Control capture through $src -> $tnoc -> ${sink##*/} failed: $(tail -n 1 "$run_dir/control.log"), no further route is tried, see $run_dir"
            break
            ;;
    esac
    coresight_frame_id_bytes "$run_dir/control/trace.bin" >"$run_dir/control/trace-ids.txt"
    ctl_seen=$(tr '\n' ';' <"$run_dir/control/trace-ids.txt")
    id_hex=$(route_traceid "$tnoc") || id_hex=""
    # integration_test value 1 emits 64-bit and value 2 emits 32-bit ATB
    # transfers. Value 2 runs only when value 1 delivered no test data, so a
    # route that carries just one of the two widths still proves the path.
    # MIN_DELTA assumes 32-bit transfers, so it holds for both values.
    result=""
    tried=""
    for mode in 1 2; do
        cap_dir="$run_dir/value$mode"
        mkdir -p "$cap_dir" || test_result_finish FAIL "Cannot create $cap_dir"
        coresight_tpdm_capture "$CS_ROOT" /dev "$CS_ROOT/$src" "$sink" "$cap_dir" "" "$mode" \
            >"$cap_dir/capture.log" 2>&1
        rc=$?
        cat "$cap_dir/capture.log"
        if [ "$rc" -ne 0 ]; then
            result=error
            break
        fi
        coresight_frame_id_bytes "$cap_dir/trace.bin" >"$cap_dir/trace-ids.txt"
        ids_seen=$(tr '\n' ';' <"$cap_dir/trace-ids.txt")
        log_info "Trace IDs in $src capture with integration_test=$mode: $ids_seen control: $ctl_seen"
        if [ -n "$id_hex" ]; then
            id=$((id_hex))
            ctl_bytes=$(id_bytes "$run_dir/control/trace-ids.txt" "$id")
            test_bytes=$(id_bytes "$cap_dir/trace-ids.txt" "$id")
            if [ "$((test_bytes - ctl_bytes))" -ge "$MIN_DELTA" ]; then
                test_result_record PASS "TPDM $src test data (integration_test=$mode) reached ${sink##*/} through $tnoc with trace ID $id_hex ($test_bytes bytes, control $ctl_bytes, expected at least $MIN_DELTA more)"
                result=pass
                break
            fi
            tried="$tried value $mode: $test_bytes bytes (IDs seen: $ids_seen);"
        else
            # No trace ID is exported on this route. Only an ID whose data
            # grew by the integration-test volume over the control run is
            # attributed to it.
            grown_ids "$run_dir/control/trace-ids.txt" "$cap_dir/trace-ids.txt" "$MIN_DELTA" \
                >"$cap_dir/grown-ids.txt"
            grown=$(awk 'END { print NR }' "$cap_dir/grown-ids.txt")
            if [ "$grown" -eq 1 ]; then
                read -r id test_bytes ctl_bytes <"$cap_dir/grown-ids.txt"
                test_result_record PASS "TPDM $src test data (integration_test=$mode) reached ${sink##*/} through $tnoc, which exports no trace ID: only trace ID $id grew by the test volume ($test_bytes bytes, control $ctl_bytes, expected at least $MIN_DELTA more)"
                result=pass
                break
            fi
            tried="$tried value $mode: $grown IDs grew (IDs seen: $ids_seen);"
        fi
        log_info "No test data from $src through $tnoc with integration_test=$mode"
    done
    if [ "$result" = error ]; then
        captured=3
        test_result_record FAIL "Test capture through $src -> $tnoc -> ${sink##*/} failed: $(tail -n 1 "$cap_dir/capture.log"), no further route is tried, see $run_dir"
        break
    fi
    captured=1
    if [ "$result" != pass ]; then
        captured=2
        if [ -n "$id_hex" ]; then
            test_result_record FAIL "Capture through $tnoc has no TPDM $src test data for trace ID $id_hex: control $ctl_bytes bytes,$tried expected at least $MIN_DELTA more from $CORESIGHT_TPDM_TEST_WRITES integration_test writes of 64-bit and of 32-bit data, so the TPDM, its TraceNoC input or their device-tree connection does not carry test data, see $run_dir"
        else
            test_result_record FAIL "Capture through $tnoc, which exports no trace ID, has no single trace ID that grew by at least $MIN_DELTA bytes over the control run ($tried), expected exactly one, see $run_dir"
        fi
    fi
    break
done <"$OUT_DIR/candidates.txt"

# captured: 0 no route ran, 1 test data passed, 2 no test data, 3 error.
route_skip=""
if [ "$captured" -eq 0 ]; then
    if [ "$attempted" -eq 0 ]; then
        route_skip="No TPDM to TraceNoC route reaches a readable trace sink, the TraceNoC data path was not exercised"
    else
        route_skip="Every TraceNoC route with a readable sink is in use by other tracing ($busy routes busy), leave existing sessions untouched"
    fi
    test_result_record SKIP "$route_skip"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "Kernel logged CoreSight errors during the test, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the test were not checked"
fi

# The TraceNoC registration PASS alone does not validate the data path.
[ -z "$route_skip" ] || test_result_finish_skip_unless_failed "$route_skip"
test_result_finish
