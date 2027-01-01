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

TESTNAME="SELinux_Userspace_Validation"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

usage() {
    cat <<USAGE
Usage: $0 [options]
  --expected-mode MODE        auto, disabled, permissive or enforcing (default auto:
                              the mode the image declares in /etc/selinux/config
                              and on the kernel command line)
  -h, --help                  show this help
USAGE
}

EXPECTED_MODE="auto"

while [ $# -gt 0 ]; do
    case "$1" in
        --expected-mode)
            [ $# -ge 2 ] || test_result_finish FAIL "--expected-mode requires a value"
            EXPECTED_MODE=$2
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

# Seed the clock before the first step so the console and kernel log
# timestamps line up (the board may boot at 1970 or at the build date).
ensure_reasonable_clock || log_warn "System clock is not reasonable; log timestamps may be wrong (durations use the monotonic clock)"
wait_for_time_sync || log_info "Clock not synchronised (or no time source); durations use the monotonic clock"

RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Could not create a unique diagnostics directory"
log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r) $(uname -m), diagnostics $RUN_DIR"
sel_require_enabled "$EXPECTED_MODE"
sel_check_userspace

test_result_finish
