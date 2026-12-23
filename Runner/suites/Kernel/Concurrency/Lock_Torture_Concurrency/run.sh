#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Lock_Torture_Concurrency: locktorture while CPU, fork and procfs/sysfs clients run alongside.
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

TESTNAME="Lock_Torture_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
DURATION=30
STAT_INTERVAL=10
TYPES="spin_lock rw_lock mutex_lock"
WRITERS=auto
HOGS=auto

usage() {
    echo "Usage: $0 [--duration V] [--stat-interval V] [--types V] [--writers V] [--hogs V]"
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
            --hogs)
                [ "$#" -ge 2 ] || return 1
                [ -n "$2" ] || return 1
                HOGS="$2"
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
}

# Remove everything the test started: background load, then the module.
suite_cleanup() {
    if command -v cleanup_bg >/dev/null 2>&1; then cleanup_bg; fi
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
log_info "Selection: duration=${DURATION}s per type types=$TYPES writers=$WRITERS hogs=$HOGS online_cpus=$ncpu kernel=$(uname -r)"

stop="$OUT_DIR/stop"
# Fork+exec a real binary per iteration; fall back to a subshell fork.
TRUE_PATH=$(command -v true 2>/dev/null)
case "$TRUE_PATH" in
    /*) true_bin() { "$TRUE_PATH"; } ;;
    *) true_bin() { (:); } ;;
esac
cleanup_bg() {
    [ -z "${stop:-}" ] || : >"$stop"
    if [ -n "${BG_PIDS:-}" ]; then
        # shellcheck disable=SC2086
        wait_pids_bounded 15 "$OUT_DIR/bg-status.txt" $BG_PIDS || true
        for bg_pid in $BG_PIDS; do
            wait "$bg_pid" 2>/dev/null || true
        done
    fi
    BG_PIDS=""
}

if [ "$HOGS" = auto ]; then
    HOGS=$ncpu
fi
case "$HOGS" in
    ""|*[!0-9]*) test_result_finish FAIL "invalid --hogs value: $HOGS (auto or an unsigned number)" ;;
esac
[ "$HOGS" -le 16 ] || HOGS=16
BG_PIDS=""
for t in $TYPES; do
    rm -f "$stop"
    rm -f "$OUT_DIR"/bg-*.count
    BG_PIDS=""
    h=0
    while [ "$h" -lt "$HOGS" ]; do
        h=$((h + 1))
        (
            n=0
            while [ ! -e "$stop" ]; do n=$((n + 1)); done
            echo "$n" >"$OUT_DIR/bg-hog$h.count"
        ) &
        BG_PIDS="$BG_PIDS $!"
    done
    (
        n=0
        while [ ! -e "$stop" ]; do
            if true_bin; then n=$((n + 1)); fi
        done
        echo "$n" >"$OUT_DIR/bg-fork.count"
    ) &
    BG_PIDS="$BG_PIDS $!"
    (
        n=0
        while [ ! -e "$stop" ]; do
            if cat /proc/interrupts /proc/meminfo /sys/devices/system/cpu/online >/dev/null 2>&1; then n=$((n + 1)); fi
        done
        echo "$n" >"$OUT_DIR/bg-proc.count"
    ) &
    BG_PIDS="$BG_PIDS $!"
    log_info "[$t] started $HOGS cpu hogs, a fork client and a procfs client: pids$BG_PIDS"
    lt_run "$t" "$DURATION" "$WRITERS" - "$STAT_INTERVAL" "$t"
    rc=$?
    cleanup_bg
    if [ "$rc" -eq 2 ]; then
        test_result_record SKIP "$t: kernel log unavailable, cannot judge locktorture under load"
        continue
    fi
    if [ "$rc" -ne 0 ]; then
        test_result_record FAIL "$t: locktorture did not run under load (rc=$rc modprobe=$LT_RC)"
        continue
    fi
    lt_judge "$t" "$DURATION" "$STAT_INTERVAL" "$t under $HOGS hogs + fork + procfs clients"
    bad=""
    nb=0
    for f in "$OUT_DIR"/bg-*.count; do
        [ -e "$f" ] || continue
        nb=$((nb + 1))
        v=$(cat "$f")
        log_info "[$t] $(basename "$f") iterations=${v:-?}"
        if ! is_unsigned_number "$v" || [ "$v" -eq 0 ]; then
            bad="$bad $(basename "$f")"
        fi
    done
    want=$((HOGS + 2))
    if [ "$nb" -ne "$want" ]; then
        test_result_record FAIL "$t: $nb of $want background clients reported (a client died or hung)"
    elif [ -n "$bad" ]; then
        test_result_record FAIL "$t: background clients made no progress:$bad"
    else
        test_result_record PASS "$t: all $want background clients progressed during the run"
    fi
done
test_result_finish
