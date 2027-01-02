#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation: the CoreSight TMC crash-data path has its tracedata and
# metadata reserved-memory regions and its /dev/crash_tmc_* nodes.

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
. "$TOOLS/lib_tmc_crash.sh"

TESTNAME="TMC_Crash_Trace_Region_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

REQUIRED=0

usage() {
    cat <<USG
Usage: $0 [--required 0|1] [--help]

Debug build. Checks that every TMC sink the crash-data code can use is set up:
the TMC DT node names the tracedata and metadata regions in
memory-region-names, each resolves to a sized reserved-memory node, and an ETR
offers the resrv buffer mode (the driver mapped the tracedata region). The
TMC driver bound with no node naming both regions is a FAIL naming
$TMCCRASH_ISSUE. /dev/crash_tmc_* nodes, present only after a retained crash,
must be character devices. No crash is triggered.

  --required 0|1   1 fails instead of skipping when the target has no TMC or
                   the kernel no crash-data code
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --required) [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"; REQUIRED=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$REQUIRED" in 0|1) ;; *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;; esac

log_info "Suite $TESTNAME required=$REQUIRED kernel=$(uname -r 2>/dev/null)"
ensure_reasonable_clock
wait_for_time_sync 5 || log_info "time sync not confirmed within 5s, timestamps may step later"
tmccrash_report_prereqs
case "$TMCCRASH_STATE" in
    ready) ;;
    absent|unsupported) test_result_finish_unavailable "$REQUIRED" "$TMCCRASH_REASON" ;;
    *) test_result_finish FAIL "$TMCCRASH_REASON" ;;
esac

for dev in $(tmccrash_tmc_devices); do
    tmccrash_has_regions "$dev" || continue
    name=${dev##*/}
    for kind in tracedata metadata; do
        if ! rnode=$(tmccrash_region_node "$dev" "$kind"); then
            test_result_record FAIL "$name names the $kind region but its memory-region phandle does not resolve to a node below $TMCCRASH_DT_ROOT/reserved-memory"
            continue
        fi
        if ! rs=$(tmccrash_region_size "$rnode"); then
            test_result_record FAIL "$name $kind region $rnode has neither a decodable reg nor a size property (parent cells: $(tmccrash_cells "${rnode%/*}" '#address-cells' 2)/$(tmccrash_cells "${rnode%/*}" '#size-cells' 2))"
            continue
        fi
        rbase=${rs% *}
        rsize=${rs#* }
        log_info "$name $kind region $rnode base=$rbase size=$rsize bytes"
        if [ "$rsize" -gt 0 ]; then
            test_result_record PASS "$name $kind region ${rnode##*/} has size $rsize (base $rbase)"
        else
            test_result_record FAIL "$name $kind region ${rnode##*/} decodes to base $rbase with a zero size"
        fi
    done
    case "$name" in
        tmc_etr*)
            modes=$(tr -s ' \n' ' ' <"$dev/buf_modes_available" 2>/dev/null)
            case " $modes " in
                *" resrv "*) test_result_record PASS "$name offers the resrv buffer mode ($modes)" ;;
                *) test_result_record FAIL "$name names both regions but buf_modes_available '$modes' has no resrv: the tracedata region was not mapped" ;;
            esac
            ;;
    esac
done

nodes=$(tmccrash_nodes)
if [ -z "$nodes" ]; then
    log_info "no /dev/crash_tmc_* node: expected on a boot that did not follow a retained crash"
fi
for node in $nodes; do
    if [ -c "$node" ]; then
        test_result_record PASS "$node (record of a previous crash) is a character device"
    else
        test_result_record FAIL "$node exists but is not a character device"
    fi
done

if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish FAIL
fi
test_result_finish PASS
