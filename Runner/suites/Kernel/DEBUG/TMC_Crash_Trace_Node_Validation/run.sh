#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation of the /dev/crash_tmc_* node ABI: read-only, bounded
# stable reads, no kernel faults. Does not crash the target.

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

TESTNAME="TMC_Crash_Trace_Node_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

READ_BYTES=65536

usage() {
    cat <<USG
Usage: $0 [--read-bytes N] [--help]

Debug build. For each /dev/crash_tmc_* node: open for reading, read up to N
bytes twice with identical results, and reject a write. SKIPs when the driver
or its regions are absent (the region suite reports the missing regions,
$TMCCRASH_ISSUE).

  --read-bytes N   bytes read per node (default 65536)
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --read-bytes) [ "$#" -ge 2 ] || test_result_finish FAIL "--read-bytes needs a value"; READ_BYTES=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
if ! is_unsigned_number "$READ_BYTES" || [ "$READ_BYTES" -lt 1 ]; then
    test_result_finish FAIL "--read-bytes must be a positive integer, got '$READ_BYTES'"
fi

OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

log_info "Suite $TESTNAME read-bytes=$READ_BYTES kernel=$(uname -r 2>/dev/null)"
tmccrash_report_prereqs
case "$TMCCRASH_STATE" in
    absent) test_result_finish SKIP "$TMCCRASH_REASON" ;;
    regions-missing) test_result_finish SKIP "nodes cannot be validated: $TMCCRASH_REASON" ;;
    nodes-missing) test_result_finish FAIL "$TMCCRASH_REASON" ;;
esac

for node in $(tmccrash_nodes); do
    tag=${node##*/}
    log_info "node $node: cmd head -c $READ_BYTES $node (twice)"
    if ! head -c "$READ_BYTES" "$node" >"$OUT_DIR/$tag.1" 2>"$OUT_DIR/$tag.err1"; then
        test_result_record FAIL "$node first read failed: $(head -n 1 "$OUT_DIR/$tag.err1")"
        continue
    fi
    head -c "$READ_BYTES" "$node" >"$OUT_DIR/$tag.2" 2>"$OUT_DIR/$tag.err2" || {
        test_result_record FAIL "$node second read failed: $(head -n 1 "$OUT_DIR/$tag.err2")"
        continue
    }
    n1=$(wc -c <"$OUT_DIR/$tag.1" | tr -d ' ')
    if cmp -s "$OUT_DIR/$tag.1" "$OUT_DIR/$tag.2"; then
        test_result_record PASS "$node two reads of $n1 bytes are identical"
    else
        test_result_record FAIL "$node content changed between two reads of $n1 bytes"
    fi
    # A write probe could corrupt the retained data, so only the mode bits are checked.
    nmode=$(stat -c '%A' "$node" 2>/dev/null)
    log_info "node $node mode=${nmode:-unknown}"
    case "$nmode" in
        "") test_result_record FAIL "$node mode unreadable (stat -c %A failed)" ;;
        ??-*) test_result_record PASS "$node is not writable by owner ($nmode)" ;;
        *) test_result_record FAIL "$node mode $nmode allows owner write, expected read-only" ;;
    esac
done

snap="$OUT_DIR/dmesg.txt"
get_kernel_log >"$snap" 2>/dev/null
if kernel_fault_report "$snap" 'tmc|coresight|crash_tmc' "$OUT_DIR" "the crash_tmc node reads"; then
    test_result_record FAIL "kernel fault attributed to TMC/CoreSight during node reads, see $OUT_DIR/kernel-faults.log"
else
    test_result_record PASS "no TMC/CoreSight kernel fault during node reads"
fi

if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish FAIL
fi
test_result_finish PASS
