#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation: parallel readers of each /dev/crash_tmc_* node get the same data.
# Does not crash the target.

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

TESTNAME="TMC_Crash_Trace_Node_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

READERS=""
READ_BYTES=65536

usage() {
    cat <<USG
Usage: $0 [--readers N] [--read-bytes N] [--help]

Debug build. Starts N concurrent readers per /dev/crash_tmc_* node and checks
that every reader exits 0 and returns the same bytes as a single-reader
reference. N defaults to the online CPU count (max 8). SKIPs when the driver
or its regions are absent ($TMCCRASH_ISSUE).
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --readers) [ "$#" -ge 2 ] || test_result_finish FAIL "--readers needs a value"; READERS=$2; shift 2 ;;
        --read-bytes) [ "$#" -ge 2 ] || test_result_finish FAIL "--read-bytes needs a value"; READ_BYTES=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$READERS" in null|auto) READERS="" ;; esac
if [ -z "$READERS" ]; then
    READERS=$(nproc 2>/dev/null || echo 2)
    [ "$READERS" -gt 8 ] && READERS=8
    log_info "readers=$READERS (detected from nproc, capped at 8)"
fi
if ! is_unsigned_number "$READERS" || [ "$READERS" -lt 2 ]; then
    test_result_finish FAIL "--readers must be an integer >= 2, got '$READERS'"
fi
if ! is_unsigned_number "$READ_BYTES" || [ "$READ_BYTES" -lt 1 ]; then
    test_result_finish FAIL "--read-bytes must be a positive integer, got '$READ_BYTES'"
fi

OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

log_info "Suite $TESTNAME readers=$READERS read-bytes=$READ_BYTES"
tmccrash_report_prereqs
case "$TMCCRASH_STATE" in
    absent) test_result_finish SKIP "$TMCCRASH_REASON" ;;
    regions-missing) test_result_finish SKIP "nodes cannot be read: $TMCCRASH_REASON" ;;
    nodes-missing) test_result_finish FAIL "$TMCCRASH_REASON" ;;
esac

for node in $(tmccrash_nodes); do
    tag=${node##*/}
    head -c "$READ_BYTES" "$node" >"$OUT_DIR/$tag.ref" 2>/dev/null || {
        test_result_record FAIL "$node reference read failed"
        continue
    }
    pids=""
    i=1
    while [ "$i" -le "$READERS" ]; do
        log_info "launch reader $i: head -c $READ_BYTES $node > $OUT_DIR/$tag.r$i"
        head -c "$READ_BYTES" "$node" >"$OUT_DIR/$tag.r$i" 2>/dev/null &
        pids="$pids $!"
        i=$((i + 1))
    done
    bad=0
    i=1
    for pid in $pids; do
        if ! wait "$pid"; then
            log_info "reader $i (pid $pid) exited non-zero"
            bad=$((bad + 1))
        elif ! cmp -s "$OUT_DIR/$tag.ref" "$OUT_DIR/$tag.r$i"; then
            log_info "reader $i (pid $pid) returned different bytes"
            bad=$((bad + 1))
        fi
        i=$((i + 1))
    done
    if [ "$bad" -eq 0 ]; then
        test_result_record PASS "$node: $READERS concurrent readers returned identical data"
    else
        test_result_record FAIL "$node: $bad of $READERS concurrent readers failed or differed"
    fi
done

snap="$OUT_DIR/dmesg.txt"
get_kernel_log >"$snap" 2>/dev/null
if kernel_fault_report "$snap" 'tmc|coresight|crash_tmc' "$OUT_DIR" "the concurrent crash_tmc reads"; then
    test_result_record FAIL "kernel fault attributed to TMC/CoreSight, see $OUT_DIR/kernel-faults.log"
fi
if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish FAIL
fi
test_result_finish PASS
