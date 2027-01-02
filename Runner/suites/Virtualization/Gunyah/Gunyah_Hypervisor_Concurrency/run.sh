#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_gunyah.sh"

TESTNAME="Gunyah_Hypervisor_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted by a signal"' HUP INT TERM

THREADS=auto
ROUNDS=10
while [ "$#" -gt 0 ]; do
    case "$1" in
        --threads)
            if [ "$#" -lt 2 ]; then
                test_result_finish FAIL "--threads needs a value"
            fi
            THREADS="$2"
            shift 2
            ;;
        --rounds)
            if [ "$#" -lt 2 ]; then
                test_result_finish FAIL "--rounds needs a value"
            fi
            ROUNDS="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [--threads N|auto] [--rounds N]   (defaults auto=nproc, 10)"
            echo "  Run the Gunyah guest watchdog-path check from N concurrent readers and"
            echo "  verify every reader sees the single-reader verdict and the log stays clean."
            exit 0
            ;;
        *)
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done
if [ "$THREADS" = auto ] || [ "$THREADS" = null ] || [ -z "$THREADS" ]; then
    THREADS="$(nproc 2>/dev/null)"
    [ -n "$THREADS" ] || THREADS=2
    log_info "THREADS auto-detected from nproc: $THREADS"
fi
case "$THREADS$ROUNDS" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid THREADS '$THREADS' or ROUNDS '$ROUNDS': need positive integers" ;;
esac
if [ "$THREADS" -lt 1 ] || [ "$ROUNDS" -lt 1 ]; then
    test_result_finish FAIL "THREADS=$THREADS and ROUNDS=$ROUNDS must be at least 1"
fi

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
ensure_reasonable_clock || log_warn "Clock seeding failed"
wait_for_time_sync || log_info "System clock is not synchronized; no durations are measured"

gunyah_guest_prereq
gunyah_wdt_check
base_rc=$?
log_info "Single-reader baseline rc=$base_rc: $GUNYAH_WDT_REASON"
if [ "$base_rc" -eq 2 ]; then
    test_result_finish SKIP "gunyah-wdt path not judged on this board: $GUNYAH_WDT_REASON"
fi
if [ "$base_rc" -ne 0 ]; then
    # Readers that repeat a failing baseline would only prove the fault is stable.
    test_result_finish FAIL "single-reader baseline gunyah-wdt check failed: $GUNYAH_WDT_REASON"
fi
gunyah_dmesg_check before
if [ "$?" -eq 1 ]; then
    test_result_finish FAIL "Gunyah/RM errors before the run: $GUNYAH_DMESG_REASON"
fi

wdir="./results/concurrency"
rm -rf "$wdir"
mkdir -p "$wdir" || test_result_finish FAIL "cannot create $wdir"
pids=""
t=1
while [ "$t" -le "$THREADS" ]; do
    (
        n=1
        bad=0
        first=""
        while [ "$n" -le "$ROUNDS" ]; do
            gunyah_wdt_check >/dev/null 2>&1
            rc=$?
            if [ "$rc" -ne 0 ]; then
                bad=$((bad + 1))
                [ -n "$first" ] || first="round $n rc=$rc: $GUNYAH_WDT_REASON"
            fi
            n=$((n + 1))
        done
        printf '%s\n%s\n' "$bad" "$first" > "$wdir/reader$t"
    ) &
    pids="$pids $!"
    log_info "launched reader $t/$THREADS pid=$! rounds=$ROUNDS"
    t=$((t + 1))
done
hung=0
for p in $pids; do
    wait "$p" || hung=$((hung + 1))
done
total_bad=0
first_bad=""
t=1
while [ "$t" -le "$THREADS" ]; do
    b="$(head -n 1 "$wdir/reader$t" 2>/dev/null)"
    bfirst="$(sed -n 2p "$wdir/reader$t" 2>/dev/null)"
    [ -n "$b" ] || b="missing"
    log_info "reader $t: failing rounds=$b${bfirst:+, first: $bfirst}"
    case "$b" in
        missing)
            total_bad=$((total_bad + ROUNDS))
            [ -n "$first_bad" ] || first_bad="reader $t wrote no result file $wdir/reader$t"
            ;;
        *)
            total_bad=$((total_bad + b))
            if [ -z "$first_bad" ] && [ -n "$bfirst" ]; then
                first_bad="reader $t $bfirst"
            fi
            ;;
    esac
    t=$((t + 1))
done
if [ "$hung" -ne 0 ] || [ "$total_bad" -ne 0 ]; then
    test_result_record FAIL "$THREADS concurrent readers: $hung failed worker(s), $total_bad failing round(s) after a passing baseline${first_bad:+, first: $first_bad}"
else
    test_result_record PASS "$THREADS concurrent readers x $ROUNDS rounds all passed the gunyah-wdt check like the baseline"
fi
gunyah_dmesg_check after
case "$?" in
    0) test_result_record PASS "no Gunyah/RM errors after the concurrent run" ;;
    1) test_result_record FAIL "Gunyah/RM errors after the run: $GUNYAH_DMESG_REASON" ;;
    *) log_warn "kernel-log scan not counted: $GUNYAH_DMESG_REASON" ;;
esac
test_result_finish
