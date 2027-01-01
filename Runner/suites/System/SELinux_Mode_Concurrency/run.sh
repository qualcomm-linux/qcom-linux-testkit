#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    CDPATH='' cd "$(dirname "$0")" && pwd -P
)" || exit 1

INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH") || exit 1
done

if [ -z "$INIT_ENV" ]; then
    printf '[ERROR] Could not find init_env (starting at %s)\n' "$SCRIPT_DIR" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV" || exit 1
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/lib_selinux.sh" || exit 1

TESTNAME="SELinux_Mode_Concurrency"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

usage() {
    cat <<USAGE
Usage: $0 [options]
  --expected-mode MODE        auto, enforcing, permissive or disabled (default auto: the mode
                              the image declares); disabled: SKIP with no policy
                              running, FAIL when a policy is in force
  --workers N|auto            parallel readers (default auto: one per online CPU,
                              at least 2; always capped at max(nproc,2) and 16)
  --iterations N              reads per worker (default 50)
  -h, --help                  show this help
USAGE
}

EXPECTED_MODE="auto"
WORKERS=auto
ITERATIONS=50

while [ $# -gt 0 ]; do
    case "$1" in
        --expected-mode)
            [ $# -ge 2 ] || test_result_finish FAIL "--expected-mode requires a value"
            EXPECTED_MODE=$2
            shift 2
            ;;
        --workers)
            [ $# -ge 2 ] || test_result_finish FAIL "--workers requires a value"
            WORKERS=$2
            shift 2
            ;;
        --iterations)
            [ $# -ge 2 ] || test_result_finish FAIL "--iterations requires a value"
            ITERATIONS=$2
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "help requested, nothing was run"
            ;;
        *)
            usage
            test_result_finish FAIL "Unknown option: $1"
            ;;
    esac
done

if ! sel_expected_mode_valid "$EXPECTED_MODE"; then
    test_result_finish FAIL "Invalid --expected-mode '$EXPECTED_MODE' (use auto, disabled, permissive, enforcing)"
fi
case "$WORKERS" in
    auto) ;;
    ''|*[!0-9]*) test_result_finish FAIL "--workers must be auto or a positive integer, got '$WORKERS'" ;;
esac
case "$ITERATIONS" in
    ''|*[!0-9]*) test_result_finish FAIL "--iterations must be a non-negative integer, got '$ITERATIONS'" ;;
esac
if [ "$ITERATIONS" -lt 1 ]; then
    test_result_finish FAIL "--iterations must be at least 1, got '$ITERATIONS'"
fi
if [ "$WORKERS" != auto ] && [ "$WORKERS" -lt 1 ]; then
    test_result_finish FAIL "--workers must be at least 1"
fi

# Seed the clock before the first step so the console and kernel log
# timestamps line up (the board may boot at 1970 or at the build date).
ensure_reasonable_clock || log_warn "System clock is not reasonable; log timestamps may be wrong (durations use the monotonic clock)"
wait_for_time_sync || log_info "Clock not synchronised (or no time source); durations use the monotonic clock"

RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Could not create a unique diagnostics directory"
log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r) $(uname -m), diagnostics $RUN_DIR"
sel_require_enabled "$EXPECTED_MODE"
FIRST=$SEL_MODE
log_info "Reference read: mode=$FIRST ($SEL_RUNTIME_WHY), declared: $SEL_IMAGE_WHY"
sel_require_getenforce "$FIRST"
NCPU=$(nproc 2>/dev/null || echo 2)
CAP=$NCPU
[ "$CAP" -ge 2 ] || CAP=2
[ "$CAP" -le 16 ] || CAP=16
if [ "$WORKERS" = auto ]; then
    WORKERS=$CAP
    log_info "Workers: auto, $WORKERS (nproc=$NCPU, at least 2, at most 16)"
elif [ "$WORKERS" -gt "$CAP" ]; then
    log_info "Capping workers from $WORKERS to $CAP (nproc=$NCPU)"
    WORKERS=$CAP
fi
WDIR="$RUN_DIR/workers"
mkdir -p "$WDIR" || test_result_finish FAIL "Could not create $WDIR"
worker() {
    w_id=$1
    w_k=0
    while [ "$w_k" -lt "$ITERATIONS" ]; do
        w_k=$((w_k + 1))
        sel_detect_mode
        w_m=$SEL_MODE
        sel_getenforce_read
        w_g=$SEL_GE_MODE
        if [ "$w_m" != "$FIRST" ]; then
            echo "FAIL worker $w_id read $w_k: mode $w_m, expected $FIRST ($SEL_RUNTIME_WHY)" >"$WDIR/w$w_id.res"
            return 1
        fi
        if [ "$SEL_GE_RC" -ne 0 ] || [ "$w_g" != "$w_m" ]; then
            echo "FAIL worker $w_id read $w_k: getenforce does not report the kernel state $w_m ($(sel_getenforce_read_desc))" >"$WDIR/w$w_id.res"
            return 1
        fi
    done
    echo "PASS worker $w_id $w_k reads of mode $FIRST, getenforce exiting 0 and agreeing every time" >"$WDIR/w$w_id.res"
    return 0
}
log_info "Each worker, $ITERATIONS times: read $SEL_ROOT/sys/fs/selinux/enforce and /sys/fs/selinux/class (sel_detect_mode), then run 'getenforce' (unbounded in the loop; the bounded run above returned; its exit status must be 0 and its output must name the kernel state)"
PIDS=""
w=1
while [ "$w" -le "$WORKERS" ]; do
    worker "$w" &
    PIDS="$PIDS $!"
    w=$((w + 1))
done
log_info "Started $WORKERS workers, pids:$PIDS"
w=0
for p in $PIDS; do
    w=$((w + 1))
    rc=0
    wait "$p" || rc=$?
    log_info "worker $w pid $p exit $rc: $(cat "$WDIR/w$w.res" 2>/dev/null)"
    if [ "$rc" -eq 0 ]; then
        test_result_record PASS "worker $w kept reading mode $FIRST consistently, getenforce agreeing"
    else
        test_result_record FAIL "worker $w failed (exit $rc): $(cat "$WDIR/w$w.res" 2>/dev/null)"
    fi
done

test_result_finish
