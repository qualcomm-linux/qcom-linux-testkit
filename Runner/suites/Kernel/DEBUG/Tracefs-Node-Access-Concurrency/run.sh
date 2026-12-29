#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Concurrent readers over tracefs: READERS processes started together each
# read every readable file (blocking pipes excluded). Each must finish its
# whole list, no hang, tracer state unchanged. Debug build validation.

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
. "$TOOLS/lib_tracefs.sh"

TESTNAME="Tracefs-Node-Access-Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TRACEFS=""
READ_TIMEOUT=30
READERS=""
ITERATIONS=1
MAX_SECONDS=540

usage() {
    cat <<EOF2
Usage: $0 [--tracefs DIR] [--readers N] [--iterations N] [--read-timeout SEC] [--max-seconds SEC] [--help]
EOF2
}

need_value() {
    [ "$2" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --tracefs) need_value "$1" "$#"; TRACEFS=$2; shift 2 ;;
        --read-timeout) need_value "$1" "$#"; READ_TIMEOUT=$2; shift 2 ;;
        --readers) need_value "$1" "$#"; READERS=$2; shift 2 ;;
        --iterations) need_value "$1" "$#"; ITERATIONS=$2; shift 2 ;;
        --max-seconds) need_value "$1" "$#"; MAX_SECONDS=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$ITERATIONS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--iterations must be a positive number, got '$ITERATIONS'" ;;
esac
case "$MAX_SECONDS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--max-seconds must be a positive number, got '$MAX_SECONDS'" ;;
esac
case "$READERS" in
    ''|[1-9]*[0-9]|[1-9]) ;;
    *) test_result_finish FAIL "--readers must be a positive number, got '$READERS'" ;;
esac
case "$READ_TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--read-timeout must be a positive number, got '$READ_TIMEOUT'" ;;
esac

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
tfs_init
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "Tracefs read walk interrupted, see $OUT_DIR"' HUP INT TERM

tfs_locate
tfs_default_readers
tfs_make_list
log_info "tracefs=$TRACEFS readers=$READERS rounds=$ITERATIONS read_timeout=${READ_TIMEOUT}s evidence=$OUT_DIR"
KMARK=$(kernel_log_mark) || KMARK=""
STATE0=$(tracer_state)
log_info "Tracer state before: $(printf '%s' "$STATE0" | tr '\n' ' ')"
T0=$(tfs_ticks)
RAN=0
it=1
while [ "$it" -le "$ITERATIONS" ]; do
    log_info "Round $it/$ITERATIONS: $READERS concurrent readers"
    RT0=$(tfs_ticks)
    run_readers "r$it" "$READERS"
    RD_LAST=$(( ($(tfs_ticks) - RT0) / 100 ))
    log_info "Round $it: $NFILES files per reader took ${RD_LAST}s"
    RAN=$it
    if [ "$RR_BAD" -eq 0 ]; then
        test_result_record PASS "Round $it: $READERS concurrent readers each read all $NFILES files cleanly"
    else
        test_result_record FAIL "Round $it: $RR_BAD hang, incomplete or unexpected-result findings among $READERS readers"
    fi
    if [ "$READERS" -gt 1 ]; then
        if [ "$RR_OVERLAP" -eq 1 ]; then
            test_result_record PASS "Round $it: reader intervals overlapped (all started behind a start gate before the first finished)"
        elif [ "$RR_OVERLAP" -eq 2 ]; then
            log_warn "Round $it: no overlap but the whole walk was under ${TFS_MIN_WALK:-50}/100 s, too short to judge contention (not a failure)"
        else
            test_result_record FAIL "Round $it: readers did not overlap in time, the round was sequential and proves no contention (see interval table above)"
        fi
    fi
    it=$((it + 1))
    EL=$(( ($(tfs_ticks) - T0) / 100 ))
    if [ "$it" -le "$ITERATIONS" ] && [ $((EL + RD_LAST)) -ge "$MAX_SECONDS" ]; then
        log_warn "Time budget ${MAX_SECONDS}s: ${EL}s used, last round ${RD_LAST}s, stopping after $RAN of $ITERATIONS rounds"
        TFS_SKIP_REASON="Time budget ${MAX_SECONDS}s used after ${EL}s (last round ${RD_LAST}s, $NFILES files, $READERS readers): only $RAN of $ITERATIONS rounds ran (raise --max-seconds or lower --readers)"
        export TFS_SKIP_REASON
        break
    fi
done
tfs_tracer_verdict "$STATE0" "concurrent readers"
tfs_kernel_check "$KMARK"
test_result_finish
