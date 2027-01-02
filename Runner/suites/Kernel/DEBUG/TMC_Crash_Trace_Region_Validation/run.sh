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

Debug build. Checks that a kernel with the CoreSight TMC crash-data driver
(crash_tmc) also has the tracedata and metadata reserved-memory regions and
the /dev/crash_tmc_* nodes. The driver present with a region missing is a FAIL
naming $TMCCRASH_ISSUE. No crash is triggered.

  --required 0|1   1 fails instead of skipping when the driver is absent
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
tmccrash_report_prereqs
case "$TMCCRASH_STATE" in
    absent) test_result_finish_unavailable "$REQUIRED" "$TMCCRASH_REASON" ;;
    regions-missing|nodes-missing) test_result_finish FAIL "$TMCCRASH_REASON" ;;
esac
test_result_record PASS "driver, tracedata/metadata regions and crash_tmc nodes are all present"

for kind in tracedata metadata; do
    for node in $(tmccrash_region_nodes "$kind"); do
        if ! rs=$(tmccrash_region_size "$node"); then
            test_result_record FAIL "region $node has neither a decodable reg nor a size property (parent cells: $(tmccrash_cells "${node%/*}" '#address-cells' 2)/$(tmccrash_cells "${node%/*}" '#size-cells' 2))"
            continue
        fi
        rbase=${rs% *}
        rsize=${rs#* }
        log_info "region $node base=$rbase size=$rsize bytes"
        if [ "$rsize" -gt 0 ]; then
            test_result_record PASS "$kind region ${node##*/} has size $rsize (base $rbase)"
        else
            test_result_record FAIL "$kind region ${node##*/} decodes to base $rbase with a zero size"
        fi
    done
done

for node in $(tmccrash_nodes); do
    if [ -c "$node" ]; then
        test_result_record PASS "$node is a character device"
    else
        test_result_record FAIL "$node exists but is not a character device"
    fi
done

if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish FAIL
fi
test_result_finish PASS
