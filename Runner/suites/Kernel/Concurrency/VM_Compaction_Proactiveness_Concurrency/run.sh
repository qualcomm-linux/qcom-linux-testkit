#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Several clients retune vm.compaction_proactiveness at the same time, as
# a vendor daemon and an admin tool might. Each worker writes its own value and
# reads back; every readback must be one of the values written by some worker.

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
. "$TOOLS/lib_vm_compaction.sh"

TESTNAME="VM_Compaction_Proactiveness_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

WORKERS=4
ROUNDS=200
ORIG=""
WORKER_PIDS=""
OUT_DIR=""

usage() {
    cat <<USAGE
Usage: $0 [--workers N] [--rounds N] [--help]

  --workers   Concurrent writers, 2..16 (default $WORKERS).
  --rounds    Write+read rounds per worker, 1..100000 (default $ROUNDS).
USAGE
}

cleanup() {
    for pid in $WORKER_PIDS; do
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    WORKER_PIDS=""
    if [ -n "$ORIG" ]; then
        if vmc_write_value "$ORIG"; then
            log_info "Restored compaction_proactiveness to $ORIG"
        else
            log_warn "Could not restore compaction_proactiveness to $ORIG"
        fi
        ORIG=""
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Compaction proactiveness concurrency interrupted"' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers|--rounds)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            if [ "$1" = "--workers" ]; then WORKERS=$2; else ROUNDS=$2; fi
            shift 2
            ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! is_unsigned_number "$WORKERS" || [ "$WORKERS" -lt 2 ] || [ "$WORKERS" -gt 16 ]; then
    test_result_finish FAIL "--workers must be an integer 2..16, got '$WORKERS'"
fi
if ! is_unsigned_number "$ROUNDS" || [ "$ROUNDS" -lt 1 ] || [ "$ROUNDS" -gt 100000 ]; then
    test_result_finish FAIL "--rounds must be an integer 1..100000, got '$ROUNDS'"
fi

vmc_common_checks
case $? in
    0) ;;
    2) test_result_finish SKIP "$VMC_REASON" ;;
    *) test_result_finish FAIL "$VMC_REASON" ;;
esac
if [ ! -w "$VMC_SYSCTL_DIR/compaction_proactiveness" ]; then
    test_result_finish SKIP "$VMC_SYSCTL_DIR/compaction_proactiveness is not writable by uid $(id -u 2>/dev/null), run as root"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"

ORIG=$(vmc_read_value)
MARK=$(vmc_dmesg_mark)
log_info "Original value $ORIG, workers $WORKERS, rounds $ROUNDS, evidence $OUT_DIR"

# Worker n writes value (n*7) mod 101, always within 0..100 and distinct for n<=16.
ALLOWED=" $ORIG"
w=1
while [ "$w" -le "$WORKERS" ]; do
    ALLOWED="$ALLOWED $(((w * 7) % 101))"
    w=$((w + 1))
done
log_info "Values the sysctl may hold:$ALLOWED"

worker() { # n
    val=$((($1 * 7) % 101))
    r=0
    errs=0
    while [ "$r" -lt "$ROUNDS" ]; do
        if ! vmc_write_value "$val"; then
            errs=$((errs + 1))
            printf 'worker %s round %s: write %s failed\n' "$1" "$r" "$val" >>"$OUT_DIR/w$1.err"
        fi
        got=$(vmc_read_value)
        case "$ALLOWED " in
            *" $got "*) ;;
            *)
                errs=$((errs + 1))
                printf 'worker %s round %s: read %s, not in:%s\n' "$1" "$r" "$got" "$ALLOWED" >>"$OUT_DIR/w$1.err"
                ;;
        esac
        r=$((r + 1))
    done
    printf '%s\n' "$errs" >"$OUT_DIR/w$1.errs"
}

w=1
while [ "$w" -le "$WORKERS" ]; do
    worker "$w" &
    WORKER_PIDS="$WORKER_PIDS $!"
    w=$((w + 1))
done
bad=0
for pid in $WORKER_PIDS; do
    wait "$pid" || bad=$((bad + 1))
done
WORKER_PIDS=""

total=0
w=1
while [ "$w" -le "$WORKERS" ]; do
    e=$(cat "$OUT_DIR/w$w.errs" 2>/dev/null || echo missing)
    log_info "worker $w: errors=$e"
    case "$e" in
        ''|*[!0-9]*) bad=$((bad + 1)) ;;
        *) total=$((total + e)) ;;
    esac
    w=$((w + 1))
done
if [ "$bad" -ne 0 ] || [ "$total" -ne 0 ]; then
    first=$(cat "$OUT_DIR"/w*.err 2>/dev/null | head -5)
    test_result_record FAIL "Concurrent writers: $total bad operations, $bad failed workers. First: $first"
else
    test_result_record PASS "$WORKERS workers x $ROUNDS rounds: every write accepted and every readback was a written value"
fi

final=$(vmc_read_value)
case "$ALLOWED " in
    *" $final "*) test_result_record PASS "Final value $final is one of the written values" ;;
    *) test_result_record FAIL "Final value '$final' is not a written value (allowed:$ALLOWED)" ;;
esac
if [ -n "$(vmc_kcompactd_pids)" ]; then
    test_result_record PASS "kcompactd threads still present"
else
    test_result_record FAIL "kcompactd thread vanished during concurrent writes"
fi
if FAULTS=$(vmc_dmesg_faults "$MARK"); then
    test_result_record FAIL "Kernel fault naming compaction during the run: $FAULTS"
else
    test_result_record PASS "No compaction-related kernel fault during the run"
fi
test_result_finish
