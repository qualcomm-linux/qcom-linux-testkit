#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Lock_Torture_Validation: locktorture stress of spin_lock, spin_lock_irq, rw_lock and mutex_lock.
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
. "$TOOLS/lib_locktorture.sh"

TESTNAME="Lock_Torture_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
DURATION=60
STAT_INTERVAL=15
TYPES="spin_lock spin_lock_irq rw_lock mutex_lock"
WRITERS=auto

usage() {
    echo "Usage: $0 [--duration V] [--stat-interval V] [--types V] [--writers V]"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --duration)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                DURATION="$2"
                shift 2
                ;;
            --stat-interval)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                STAT_INTERVAL="$2"
                shift 2
                ;;
            --types)
                [ "$#" -ge 2 ] || return 1
                [ -n "$2" ] || return 1
                TYPES="$2"
                shift 2
                ;;
            --writers)
                [ "$#" -ge 2 ] || return 1
                [ -n "$2" ] || return 1
                WRITERS="$2"
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
}

# Remove everything the test started: background load, then the module.
suite_cleanup() {
    :
    lt_unload || { log_warn "locktorture is still loaded after cleanup"; return 1; }
    return 0
}

on_signal() {
    test_result_finish FAIL "$TESTNAME interrupted by signal"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=suite_cleanup
trap on_signal HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
# shellcheck disable=SC2034
LT_OUT="$OUT_DIR"
log_info "Evidence: $OUT_DIR"
lt_prepare
ncpu=$(get_online_cpus | wc -l | tr -d " ")
if ! is_unsigned_number "$ncpu" || [ "$ncpu" -le 0 ]; then
    test_result_finish FAIL "no online CPU listed in /sys/devices/system/cpu/online"
fi
scan_dmesg_errors "$OUT_DIR/pre" "$LT_MODULE_REGEX" >/dev/null 2>&1 || true
if [ "${DMESG_ACCESS_STATUS:-unknown}" != available ]; then
    test_result_finish SKIP "kernel log evidence unavailable status=${DMESG_ACCESS_STATUS:-unknown}"
fi
case "$WRITERS" in
    auto) ;;
    *[!0-9]*|0*) test_result_finish FAIL "invalid --writers value: $WRITERS (auto or a positive number)" ;;
esac
if [ "$WRITERS" = auto ]; then
    WRITERS=$(lt_default_writers "$ncpu")
fi
log_info "Selection: duration=${DURATION}s per type stat_interval=${STAT_INTERVAL}s types=$TYPES writers=$WRITERS online_cpus=$ncpu kernel=$(uname -r)"

for t in $TYPES; do
    lt_run "$t" "$DURATION" "$WRITERS" - "$STAT_INTERVAL" "$t"
    rc=$?
    case "$rc" in
        0) ;;
        2) test_result_record SKIP "$t: kernel log window unavailable"; continue ;;
        *)
            if grep -q 'invalid torture type' "$LT_WINDOW" 2>/dev/null; then
                test_result_record FAIL "$t: kernel rejected the torture type: $(grep 'lock-torture types' "$LT_WINDOW" | tail -n 1)"
            else
                test_result_record FAIL "$t: modprobe locktorture failed rc=$LT_RC: $(head -n 2 "$OUT_DIR/$t.modprobe.log" | tr '\n' ' ')"
            fi
            continue
            ;;
    esac
    lt_judge "$t" "$DURATION" "$STAT_INTERVAL" "$t x$WRITERS writers"
    case "$t" in
        rw_lock|rw_lock_irq|rwsem_lock)
            if ! is_unsigned_number "$LT_READS" || [ "$LT_READS" -eq 0 ]; then
                test_result_record FAIL "$t: reader statistics missing or zero (Reads Total='${LT_READS:-}')"
            else
                test_result_record PASS "$t: readers acquired the lock $LT_READS times"
            fi
            ;;
    esac
    printf '%s %s %s %s\n' "$t" "${LT_END:-none}" "${LT_WRITES:-?}" "${LT_WFAIL:-?}" >>"$OUT_DIR/summary.txt"
done
log_info "type end_of_test writes write_fail"
[ ! -r "$OUT_DIR/summary.txt" ] || cat "$OUT_DIR/summary.txt"
test_result_finish
