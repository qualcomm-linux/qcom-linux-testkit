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

TESTNAME="SELinux_Mode_Stability"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

usage() {
    cat <<USAGE
Usage: $0 [options]
  --expected-mode MODE        auto, enforcing, permissive or disabled (default auto: the mode
                              the image declares); disabled: SKIP with no policy
                              running, FAIL when a policy is in force
  --iterations N              mode re-checks (default 50)
  --duration SEC              run for SEC seconds instead of N iterations (default 0 = off)
  -h, --help                  show this help
USAGE
}

EXPECTED_MODE="auto"
ITERATIONS=50
DURATION=0

while [ $# -gt 0 ]; do
    case "$1" in
        --expected-mode)
            [ $# -ge 2 ] || test_result_finish FAIL "--expected-mode requires a value"
            EXPECTED_MODE=$2
            shift 2
            ;;
        --iterations)
            [ $# -ge 2 ] || test_result_finish FAIL "--iterations requires a value"
            ITERATIONS=$2
            shift 2
            ;;
        --duration)
            [ $# -ge 2 ] || test_result_finish FAIL "--duration requires a value"
            DURATION=$2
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
case "$ITERATIONS" in
    ''|*[!0-9]*) test_result_finish FAIL "--iterations must be a non-negative integer, got '$ITERATIONS'" ;;
esac
case "$DURATION" in
    ''|*[!0-9]*) test_result_finish FAIL "--duration must be a non-negative integer, got '$DURATION'" ;;
esac
if [ "$DURATION" -eq 0 ] && [ "$ITERATIONS" -lt 1 ]; then
    test_result_finish FAIL "--iterations must be at least 1 when --duration is 0, got '$ITERATIONS'"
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
log_info "First read: mode=$FIRST ($SEL_RUNTIME_WHY), declared: $SEL_IMAGE_WHY"
sel_require_getenforce "$FIRST"
PL0=$(sel_policyload)
if [ -z "$PL0" ]; then
    test_result_finish FAIL "Cannot read the policy change sequence from $SEL_ROOT/sys/fs/selinux/status with SELinux $FIRST (selinuxfs provides it since Linux 2.6.37; readable: $([ -r "$SEL_ROOT/sys/fs/selinux/status" ] && echo yes || echo no), od: $(command -v od || echo 'not in PATH'))"
fi
count_fds() {
    set -- /proc/$$/fd/*
    echo $#
}
FD0=$(count_fds)
sel_avc_scan 0
AVC0=$SEL_AVC_COUNT
START=$(get_monotonic_seconds)
i=0
bad=0
log_info "Reference: policy change sequence=$PL0 (0 until the first policy load or boolean commit after the status page was created) fds=$FD0"
log_info "Each check: read $SEL_ROOT/sys/fs/selinux/enforce and /sys/fs/selinux/class (sel_detect_mode), run 'getenforce' (unbounded in the loop; the bounded run above returned; its exit status must be 0 and its output must name the kernel state), read the policy change sequence (policyload) from /sys/fs/selinux/status, count /proc/$$/fd"
log_info "iter mode getenforce policyload fds elapsed_s"
while :; do
    i=$((i + 1))
    if [ "$DURATION" -gt 0 ]; then
        [ $(( $(get_monotonic_seconds) - START )) -lt "$DURATION" ] || break
    elif [ "$i" -gt "$ITERATIONS" ]; then
        break
    fi
    sel_detect_mode
    m=$SEL_MODE
    sel_getenforce_read
    g=$SEL_GE_MODE
    pl=$(sel_policyload)
    fds=$(count_fds)
    el=$(( $(get_monotonic_seconds) - START ))
    if [ "$i" -le 20 ] || [ $((i % 50)) -eq 0 ]; then
        log_info "$i $m ${g:-n/a} ${pl:-n/a} $fds $el"
    fi
    if [ "$m" != "$FIRST" ]; then
        test_result_record FAIL "Iteration $i: mode changed from $FIRST to $m ($SEL_RUNTIME_WHY)"
        bad=1
        break
    fi
    if [ "$SEL_GE_RC" -ne 0 ] || [ "$g" != "$m" ]; then
        test_result_record FAIL "Iteration $i: getenforce does not report the kernel state $m ($(sel_getenforce_read_desc))"
        bad=1
        break
    fi
    if [ "$pl" != "$PL0" ]; then
        test_result_record FAIL "Iteration $i: the policy change sequence moved from '$PL0' to '$pl' (a policy load or a boolean commit happened during the run)"
        bad=1
        break
    fi
    if [ "$fds" -gt $((FD0 + 2)) ]; then
        test_result_record FAIL "Iteration $i: open file descriptors grew from $FD0 to $fds"
        bad=1
        break
    fi
    if [ "$DURATION" -gt 0 ]; then
        sleep 1
    fi
done
log_info "Iterations done: $((i - 1)), fds start=$FD0 end=$(count_fds); AVC lines new since the start of the loop:"
case "$AVC0" in
    n/a) sel_avc_scan 0 ;;
    *) sel_avc_scan "$AVC0" ;;
esac
log_info "AVC lines before=$AVC0 after=$SEL_AVC_COUNT"
if [ "$bad" -eq 0 ]; then
    test_result_record PASS "SELinux mode stayed $FIRST with no policy load or boolean commit (policy change sequence $PL0) for $((i - 1)) checks, getenforce exiting 0 and agreeing every time, with stable file descriptors"
fi

test_result_finish
