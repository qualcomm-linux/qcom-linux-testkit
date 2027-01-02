#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# TMC_Crash_Region_Config_Validation: non-destructive debug build validation of
# the device-tree and sysfs side of TMC crash trace retention. Every enabled
# arm,coresight-tmc node with memory-region-names must name both "tracedata"
# and "metadata" (tmc_get_reserved_region in coresight-tmc-core.c), the
# memory-region phandles must resolve to reserved-memory nodes with a size,
# the metadata region must hold struct tmc_crash_metadata, the driver must be
# bound to the node, an ETR must offer the reserved buffer mode and every
# /dev/crash_<sink> must belong to such a TMC.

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
. "$TOOLS/lib_tmc_crash.sh"

TESTNAME="TMC_Crash_Region_Config_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"
DEV_DIR="/dev"

usage() {
    cat <<EOF2
Usage: $0 [--root DIR] [--dev-dir DIR] [--help]
Non-destructive. Debug build. SKIP when no TMC node declares crash regions.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --root)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--root needs a value"
            CS_ROOT=$2
            shift 2
            ;;
        --dev-dir)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--dev-dir needs a value"
            DEV_DIR=$2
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk tr grep; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk tr grep)"
fi
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM
# Seed the wall clock once (RTC, then the kernel build time) so log and evidence
# timestamps are usable; durations and deadlines stay monotonic.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
log_info "Test: $TESTNAME root=$CS_ROOT dev=$DEV_DIR kernel $(uname -r 2>/dev/null)"

if [ ! -d "$CS_ROOT" ]; then
    if reason=$(coresight_bus_absent_reason); then
        test_result_finish SKIP "$reason"
    fi
    test_result_finish FAIL "No CoreSight bus at $CS_ROOT: $reason"
fi
tcr_log_tmc_inventory "$CS_ROOT"
nodes=$(tcr_nodes)
if [ -z "$nodes" ]; then
    test_result_finish SKIP "No enabled arm,coresight-tmc node has memory-region-names: the tracedata and metadata regions are not declared in this DT (qualcomm-linux/kernel#1779)"
fi
log_info "TMC nodes with memory-region-names: $(printf '%s\n' "$nodes" | tr '\n' ' ')"

declared=""
for node in $nodes; do
    names=$(tcr_region_names "$node" | tr '\n' ' ')
    log_info "$node memory-region-names: $names"
    for want in tracedata metadata; do
        if ! tcr_has_region "$node" "$want"; then
            test_result_record FAIL "$node: memory-region-names '$names' lacks '$want', the driver (tmc_get_reserved_region) then ignores the crash buffers"
            continue 2
        fi
    done
    sizes=""
    bad=0
    for want in tracedata metadata; do
        if ! rnode=$(tcr_region_node "$node" "$want"); then
            test_result_record FAIL "$node: the '$want' memory-region phandle does not resolve to a node"
            bad=1
            continue
        fi
        if ! rsize=$(tcr_region_size "$rnode"); then
            test_result_record FAIL "$node: $want region $rnode has no readable reg size"
            bad=1
            continue
        fi
        log_info "$node $want -> $rnode size $rsize ($(dt_node_enabled "$rnode" && echo enabled || echo disabled))"
        sizes="$sizes $want=$rsize"
        if [ "$rsize" -le 0 ]; then
            test_result_record FAIL "$node: $want region $rnode has size 0"
            bad=1
        fi
        if [ "$want" = "metadata" ] && [ "$rsize" -lt "$(tcr_metadata_min)" ]; then
            test_result_record FAIL "$node: metadata region is $rsize bytes, struct tmc_crash_metadata needs $(tcr_metadata_min)"
            bad=1
        fi
    done
    [ "$bad" -eq 0 ] || continue
    if ! dev=$(coresight_device_for_dt_node "$CS_ROOT" "$node"); then
        test_result_record FAIL "$node declares crash regions but no CoreSight device is registered for it under $CS_ROOT, the TMC driver did not bind"
        continue
    fi
    name=${dev##*/}
    declared="$declared $name"
    if [ -r "$dev/buf_modes_available" ]; then
        modes=$(cat "$dev/buf_modes_available")
        if printf '%s\n' "$modes" | grep -q -i resrv; then
            log_info "$name (ETR) buf_modes_available '$modes' offers the reserved mode"
        else
            test_result_record SKIP "$name (ETR) has crash regions in DT but buf_modes_available '$modes' has no resrv mode: this kernel lacks ETR_MODE_RESRV support"
            continue
        fi
    else
        log_info "$name has no buf_modes_available (ETB/ETF), crash capture is done by tmc_panic_sync_etf"
    fi
    test_result_record PASS "$name: regions$sizes valid, driver bound"
done

for cdev in $(tcr_crash_devices "$DEV_DIR"); do
    cname=${cdev##*/crash_}
    case " $declared " in
        *" $cname "*)
            if [ -c "$cdev" ]; then
                one=$(dd if="$cdev" bs=1 count=1 2>/dev/null | wc -c | tr -d ' ')
                log_info "$cdev: first byte read returned $one byte(s)"
                [ "$one" -eq 1 ] || test_result_record FAIL "$cdev exists but a 1 byte read returned $one bytes"
            else
                test_result_record FAIL "$cdev is not a character device"
            fi
            ;;
        *)
            test_result_record FAIL "$cdev exists but $cname has no tracedata and metadata regions in the DT (declared: ${declared:-none})"
            ;;
    esac
done

if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No TMC could be validated: $TEST_RESULT_FIRST_SKIP"
fi
test_result_finish
