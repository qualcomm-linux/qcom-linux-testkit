#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="SSH_Server_Loopback_Smoke"
LAVA_CASE_ID="SSH_Server_Loopback_Smoke"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"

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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    echo "$LAVA_CASE_ID FAIL" > "$RES_FILE"
    exit 0
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_ssh_loopback.sh"

REQUIRE_SSHD="${REQUIRE_SSHD:-false}"
SSH_PORT="${SSH_PORT:-}"
SSHLB_TIMEOUT="${SSHLB_TIMEOUT:-30}"

usage() {
    cat <<USAGE
Usage: $0 [--require-sshd true|false] [--port PORT] [--timeout SECONDS]
  --require-sshd  FAIL instead of SKIP when sshd is not installed (default: $REQUIRE_SSHD)
  --port          sshd TCP port (default: from sshd -T, else 22)
  --timeout       bound in seconds of every ssh/scp command (default: $SSHLB_TIMEOUT)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --*)
            if [ $# -lt 2 ]; then
                sshlb_bad_option "missing value for $1"
            fi
            case "$1" in
                --require-sshd) REQUIRE_SSHD="$2" ;;
                --port) SSH_PORT="$2" ;;
                --timeout) SSHLB_TIMEOUT="$2" ;;
                *) sshlb_bad_option "unknown option: $1" ;;
            esac
            shift 2
            ;;
        *) sshlb_bad_option "unknown option: $1" ;;
    esac
done

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=suite_cleanup
suite_cleanup() {
    sshlb_cleanup
}
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM

REQUIRE=$(sshlb_bool "$REQUIRE_SSHD")
if ! sshlb_pos_int "$SSHLB_TIMEOUT"; then
    test_result_finish FAIL "invalid --timeout '$SSHLB_TIMEOUT', expected a positive integer without a leading zero"
fi

log_info "target: $(uname -srm), suite $TESTNAME, build requirement: base"
# Seed a sane wall clock before the first step (the target can boot at 1970 or
# at the image build date), so the log stamps line up with the rest of the job.
if ! ensure_reasonable_clock; then
    log_warn "wall clock still looks invalid (date: $(date 2>/dev/null))"
fi
if wait_for_time_sync; then
    log_info "time sync: clock synchronized before the first step"
else
    log_info "time sync: not synchronized or no time source"
fi
sshlb_detect_server "$REQUIRE"
sshlb_tmp_init
sshlb_server_checks
sshlb_kernel_check "sshd smoke"
test_result_finish
