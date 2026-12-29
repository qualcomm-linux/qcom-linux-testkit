#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate TPDM trace capture through a TPDA aggregator: every enabled TPDA
# device-tree node registers a CoreSight link, and integration-test data from
# one TPDM feeding a TPDA input reaches every readable sink that TPDA
# reaches, carried by a single trace ID found against a control capture of
# the same route. The same ID must carry the data on every sink and across
# repeated captures. Only one route is exercised, because enabling TPDMs
# route after route has reset some SoCs.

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

TESTNAME="TPDA-TPDM-Trace-Capture"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

TPDM_SEL=""
ITERATIONS=5
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_KERNEL_GROWTH_KB=65536
MAX_TASK_GROWTH=32

usage() {
    cat <<EOF
Usage: $0 [options]

Captures TPDM test data through a runtime-discovered TPDM to TPDA route.

  --tpdm NAME           Exercise the route of this TPDM, named by its CoreSight
                        device (tpdm3) or device-tree node (tpdm@4003000).
                        Default: the first route with a readable sink.
  --iterations N        Test captures through the first sink, at least 1
                        (default $ITERATIONS)
  --max-file-growth N   Allowed growth of allocated file handles (default $MAX_FILE_GROWTH)
  --max-slab-growth-kb N
                        Allowed unreclaimable slab growth (default $MAX_SLAB_GROWTH_KB)
  --max-kernel-growth-kb N
                        Allowed kernel memory growth (default $MAX_KERNEL_GROWTH_KB)
  --max-task-growth N   Allowed task count growth (default $MAX_TASK_GROWTH)
EOF
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --tpdm|--iterations|--max-file-growth|--max-slab-growth-kb|--max-kernel-growth-kb|--max-task-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --tpdm) TPDM_SEL=$2 ;;
                --iterations) ITERATIONS=$2 ;;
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
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$TPDM_SEL" in
    *[!A-Za-z0-9@,._-]*) test_result_finish FAIL "--tpdm must be a CoreSight device or DT node name, got '$TPDM_SEL'" ;;
esac
for spec in "iterations:$ITERATIONS:1" "max-file-growth:$MAX_FILE_GROWTH:0" "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0" \
            "max-kernel-growth-kb:$MAX_KERNEL_GROWTH_KB:0" "max-task-growth:$MAX_TASK_GROWTH:0"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done

coresight_log_environment
log_info "Parameters: tpdm=${TPDM_SEL:-first route} iterations=$ITERATIONS integration_test_writes=$CORESIGHT_TPDM_TEST_WRITES min_bytes_per_write=$CORESIGHT_TPDM_TEST_BYTES_PER_WRITE max_file_growth=$MAX_FILE_GROWTH max_slab_growth_kb=$MAX_SLAB_GROWTH_KB max_kernel_growth_kb=$MAX_KERNEL_GROWTH_KB max_task_growth=$MAX_TASK_GROWTH"
# shellcheck disable=SC2034 # Read by coresight_write: log every sysfs write.
CORESIGHT_WRITE_LOG=1
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink wc sort; then
    test_result_finish SKIP "Image-provided utilities for TPDA validation are unavailable (awk od cat readlink wc sort)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

dt_list_compatible_nodes '(^|[[:space:]])qcom,coresight-tpda([[:space:]]|$)' regex \
    >"$OUT_DIR/tpda-dt-nodes.txt" || true
dt_count=$(awk 'NF' "$OUT_DIR/tpda-dt-nodes.txt" | wc -l | tr -d ' ')
if [ "$dt_count" -eq 0 ]; then
    test_result_finish SKIP "The runtime device tree has no enabled qcom,coresight-tpda node, this SoC has no TPDA"
fi
log_info "Enabled TPDA DT nodes: $dt_count"
log_file_with_label tpda-dt "$OUT_DIR/tpda-dt-nodes.txt" 32
[ -d "$CS_ROOT" ] ||
    test_result_finish FAIL "TPDA DT nodes exist but $CS_ROOT is missing, CoreSight is not enabled in this kernel"
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling TPDM sources needs root"
LOG_MARK=$(kernel_log_mark || printf '0\n')

# cleanup
# Unload the TPDA and CTCU drivers when this test loaded them.
cleanup() {
    coresight_module_unload || log_warn "The coresight-tpda module loaded by this test is still in use"
    if [ "${CORESIGHT_CTCU_LOADED:-0}" = 1 ]; then
        coresight_ctcu_release
        [ -e /sys/module/coresight_ctcu ] || log_info "Unloaded coresight_ctcu, which this test loaded"
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "TPDA capture interrupted, inspect $OUT_DIR"' HUP INT TERM

# An ETR behind a TMC control unit only accepts the trace IDs the CTCU
# driver allows. Called directly so CORESIGHT_CTCU_LOADED reaches the
# cleanup.
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"

# A TPDA driver built as a module is not always loaded at boot; the TPDM
# routes stay unconnected until it is.
load_note=""
set -- "$CS_ROOT"/tpda*
if [ ! -e "$1" ]; then
    mods=""
    for m in /sys/module/coresight*; do
        [ -e "$m" ] && mods="$mods ${m##*/}"
    done
    log_info "No tpda* device on $CS_ROOT at start, loaded CoreSight modules:${mods:- none}"
    # Why the driver did not autoload: the bus device modalias for each
    # TPDA node and the aliases the module exports.
    while IFS= read -r node; do
        [ -n "$node" ] || continue
        for bdev in /sys/bus/amba/devices/* /sys/bus/platform/devices/*; do
            [ "$(readlink -f "$bdev/of_node" 2>/dev/null)" = "$(readlink -f "$node")" ] || continue
            balias=$(sed -n 's/^MODALIAS=//p' "$bdev/uevent" 2>/dev/null)
            bdrv=unbound
            [ ! -e "$bdev/driver" ] || bdrv=$(basename "$(readlink -f "$bdev/driver")")
            log_info "[autoload] ${node##*/}: ${bdev#/sys/bus/} uevent MODALIAS=${balias:-none} driver=$bdrv"
        done
    done <"$OUT_DIR/tpda-dt-nodes.txt"
    if command -v modinfo >/dev/null 2>&1; then
        aliases=$(modinfo -F alias coresight-tpda 2>&1 | tr '\n' ' ')
        log_info "[autoload] modinfo -F alias coresight-tpda: ${aliases:-none, the module exports no device alias}"
    fi
    if coresight_module_load coresight-tpda CONFIG_CORESIGHT_TPDA "$OUT_DIR/module-load.txt"; then
        [ -z "${CORESIGHT_LOADED_MODULES:-}" ] || log_info "Loaded the coresight-tpda module, no TPDA was registered at boot"
    else
        load_note=$(cat "$OUT_DIR/module-load.txt")
    fi
fi

tpda_devs=""
while IFS= read -r node; do
    [ -n "$node" ] || continue
    if dev=$(coresight_device_for_dt_node "$CS_ROOT" "$node"); then
        drv=$(platform_device_driver_name "$(readlink -f "$dev/..")" 2>/dev/null || printf 'unbound')
        tpda_devs="$tpda_devs ${dev##*/}"
        log_info "TPDA ${node##*/} registered as ${dev##*/}, driver $drv"
    else
        test_result_record FAIL "Enabled TPDA node $node has no CoreSight device, CONFIG_CORESIGHT_TPDA=$(kernel_config_state CONFIG_CORESIGHT_TPDA 2>/dev/null || printf 'unknown')${load_note:+, $load_note}"
    fi
done <"$OUT_DIR/tpda-dt-nodes.txt"
if [ -z "$tpda_devs" ]; then
    devs=""
    for d in "$CS_ROOT"/*; do
        [ -e "$d" ] && devs="$devs ${d##*/}"
    done
    log_info "CoreSight bus devices:${devs:- none}"
    [ -z "$load_note" ] || log_info "Module load: $load_note"
fi
[ -n "$tpda_devs" ] || test_result_finish FAIL "No TPDA CoreSight device registered for $dt_count enabled DT nodes"
tpda_n=$(printf '%s\n' "$tpda_devs" | wc -w | tr -d ' ')
[ "$tpda_n" -lt "$dt_count" ] || test_result_record PASS "All $dt_count enabled TPDA device-tree nodes registered CoreSight links:$tpda_devs"

# Route candidates: TPDMs whose output port feeds a TPDA input directly.
coresight_tpdm_tnoc_routes "$CS_ROOT" "$tpda_devs" >"$OUT_DIR/candidates.txt"
if [ ! -s "$OUT_DIR/candidates.txt" ]; then
    test_result_finish SKIP "No TPDM with an integration_test control is connected to a TPDA input, no route to exercise"
fi
routes=$(awk '{ printf "%s(%s) %s; ", $1, $3, $2 }' "$OUT_DIR/candidates.txt")
log_info "TPDM to TPDA routes: $routes"
for tpda in $tpda_devs; do
    coresight_log_device "$CS_ROOT" "$tpda"
done
if [ -n "$TPDM_SEL" ]; then
    awk -v want="$TPDM_SEL" '$1 == want || $3 == want' "$OUT_DIR/candidates.txt" >"$OUT_DIR/selected.txt"
    if [ ! -s "$OUT_DIR/selected.txt" ]; then
        test_result_finish FAIL "--tpdm $TPDM_SEL is not a TPDM with an integration_test control feeding a TPDA, choose one of: $routes"
    fi
    mv "$OUT_DIR/selected.txt" "$OUT_DIR/candidates.txt"
fi

# reachable_sinks <device-dir>
# Print every readable TMC or other character-device sink reachable from
# <device-dir> through its output connections.
reachable_sinks() {
    for rs_dev in "$CS_ROOT"/*; do
        if [ ! -r "$rs_dev/enable_sink" ] || [ ! -c "/dev/${rs_dev##*/}" ]; then
            continue
        fi
        rs_want=$(CDPATH='' cd "$rs_dev" && pwd -P) || continue
        coresight_find_sink "$1" /dev "" "$rs_want" >/dev/null 2>&1 && printf '%s\n' "${rs_dev##*/}"
    done
}

MIN_DELTA=$((CORESIGHT_TPDM_TEST_WRITES * CORESIGHT_TPDM_TEST_BYTES_PER_WRITE))
BASE=$(system_resource_snapshot)
SRC=""
while read -r src tpda node; do
    sinks=$(reachable_sinks "$CS_ROOT/$tpda" | tr '\n' ' ')
    if [ -z "$sinks" ]; then
        log_info "No readable sink downstream of $tpda for $src"
        continue
    fi
    SRC=$src
    TPDA=$tpda
    SINKS=${sinks% }
    log_info "Route: $src ($node) -> $TPDA, reachable sinks: $SINKS"
    coresight_log_device "$CS_ROOT" "$src"
    for sink in $SINKS; do
        coresight_log_device "$CS_ROOT" "$sink"
    done
    break
done <"$OUT_DIR/candidates.txt"
[ -n "$SRC" ] || test_result_finish SKIP "No TPDM to TPDA route reaches a readable trace sink"

# The first sink finds the trace ID of the route's test data, the others
# must deliver it under the same ID. A busy sink is passed over.
ROUTE_ID=""
MODE=""
first=""
busy=0
for sink in $SINKS; do
    run_dir="$OUT_DIR/$SRC-$sink"
    found=$(coresight_tpdm_grown_id "$CS_ROOT" /dev "$CS_ROOT/$SRC" "$CS_ROOT/$sink" "$run_dir" "$MIN_DELTA")
    rc=$?
    coresight_log_tpdm_grown "$sink" "$run_dir"
    coresight_sink_drain "$CS_ROOT/$sink" /dev "$run_dir"
    case "$rc" in
        0)
            read -r mode id test_bytes ctl_bytes <<EOF
$found
EOF
            if [ -z "$ROUTE_ID" ]; then
                ROUTE_ID=$id
                MODE=$mode
                first=$sink
                test_result_record PASS "TPDM $SRC test data (integration_test=$mode) reached $sink through $TPDA under trace ID $id ($test_bytes bytes, control $ctl_bytes, expected at least $MIN_DELTA more)"
            elif [ "$id" = "$ROUTE_ID" ]; then
                test_result_record PASS "TPDM $SRC test data reached $sink through $TPDA under the same trace ID $id as $first ($test_bytes bytes, control $ctl_bytes)"
            else
                test_result_record FAIL "TPDM $SRC test data reached $sink under trace ID $id, but $first received it under $ROUTE_ID, one TPDA output must carry one trace ID, see $run_dir"
            fi
            ;;
        4)
            busy=$((busy + 1))
            log_info "$sink or $SRC is in use by other tracing, $sink is left untouched"
            ;;
        3)
            test_result_record FAIL "Capture through $TPDA into $sink has no single trace ID that grew by at least $MIN_DELTA bytes over the control run ($(tr '\n' ' ' <"$run_dir/tried.txt")), so the TPDM, its TPDA input or their device-tree connection does not carry test data (some TPDMs have a known integration_test hardware issue, qualcomm-linux/kernel#1699, choose another route with --tpdm), see $run_dir"
            ;;
        *)
            test_result_record FAIL "$SRC -> $TPDA -> $sink: $(cat "$run_dir/reason.txt" 2>/dev/null || printf 'capture failed'), see $run_dir"
            ;;
    esac
done

n_sinks=$(printf '%s\n' "$SINKS" | wc -w | tr -d ' ')
[ "$busy" -lt "$n_sinks" ] ||
    test_result_finish SKIP "$SRC or every sink its TPDA reaches ($SINKS) is in use by other tracing, existing sessions are left untouched"

# Repeated captures through the first sink: each must deliver the test data
# under the route's trace ID.
if [ -n "$ROUTE_ID" ] && [ "$ITERATIONS" -gt 1 ]; then
    ctl_ids="$OUT_DIR/$SRC-$first/control/trace-ids.txt"
    ctl_bytes=$(coresight_id_bytes "$ctl_ids" "$ROUTE_ID")
    printf 'iteration\tbytes\tresult\n' >"$OUT_DIR/iterations.tsv"
    i=1
    bad=""
    min_seen=""
    while [ "$i" -lt "$ITERATIONS" ]; do
        i=$((i + 1))
        it_dir="$OUT_DIR/iteration-$i"
        mkdir -p "$it_dir" || test_result_finish FAIL "Cannot create $it_dir"
        if ! coresight_tpdm_capture "$CS_ROOT" /dev "$CS_ROOT/$SRC" "$CS_ROOT/$first" "$it_dir" "" "$MODE" >"$it_dir/capture.log" 2>&1; then
            bad="capture $i failed: $(tail -n 1 "$it_dir/capture.log")"
            printf '%s\t-\tFAIL\n' "$i" >>"$OUT_DIR/iterations.tsv"
            break
        fi
        coresight_sink_drain "$CS_ROOT/$first" /dev "$it_dir"
        coresight_frame_id_bytes "$it_dir/trace.bin" >"$it_dir/trace-ids.txt"
        bytes=$(coresight_id_bytes "$it_dir/trace-ids.txt" "$ROUTE_ID")
        if [ "$((bytes - ctl_bytes))" -lt "$MIN_DELTA" ]; then
            bad="capture $i has $bytes bytes for trace ID $ROUTE_ID (control $ctl_bytes, expected at least $MIN_DELTA more; IDs seen: $(tr '\n' ';' <"$it_dir/trace-ids.txt"))"
            printf '%s\t%s\tFAIL\n' "$i" "$bytes" >>"$OUT_DIR/iterations.tsv"
            break
        fi
        printf '%s\t%s\tPASS\n' "$i" "$bytes" >>"$OUT_DIR/iterations.tsv"
        if [ -z "$min_seen" ] || [ "$bytes" -lt "$min_seen" ]; then
            min_seen=$bytes
        fi
        rm -f "$it_dir/trace.bin"
    done
    log_file_with_label iterations "$OUT_DIR/iterations.tsv" 64
    if [ -n "$bad" ]; then
        log_file_with_label "iteration-$i" "$it_dir/capture.log" 20
        coresight_log_ids "iteration-$i ids" "$it_dir/trace-ids.txt"
        [ ! -f "$it_dir/trace.bin" ] || coresight_log_hex "iteration-$i trace" "$it_dir/trace.bin" 64
        test_result_record FAIL "Repeated TPDM $SRC captures through $first: $bad, see $OUT_DIR"
    else
        test_result_record PASS "$ITERATIONS TPDM $SRC captures through $TPDA into $first each delivered the test data under trace ID $ROUTE_ID (at least $min_seen bytes, control $ctl_bytes)"
    fi
fi
v=$(cat "$CS_ROOT/$SRC/enable_source" 2>/dev/null)
[ "$v" = 0 ] || test_result_record FAIL "$SRC/enable_source reads '$v' after the captures, the route was not released"

END_SNAP=$(system_resource_snapshot)
if growth=$(system_resource_growth "$BASE" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
    test_result_record PASS "Resources stable across the captures: $(system_resource_summary "$BASE" "$END_SNAP")"
else
    test_result_record FAIL "Resources grew across the captures: $growth"
fi
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        coresight_log_faults "$OUT_DIR/kernel-faults.log"
        test_result_record FAIL "Kernel logged trace path errors during the test, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the test were not checked"
fi
test_result_finish
