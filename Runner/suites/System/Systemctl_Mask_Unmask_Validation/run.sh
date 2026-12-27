#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1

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
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_systemctl_unit.sh"

TESTNAME="Systemctl_Mask_Unmask_Validation"
RES_FILE="$PWD/${TESTNAME}.res"
RESULTS_DIR="$PWD/results/$TESTNAME"
CTL_TIMEOUT=20

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=scu_cleanup

usage() {
    cat <<'USAGE'
Usage: ./run.sh [options]

  --ctl-timeout SEC   deadline of every systemctl call, 1-600 (default 20)
  -h, --help          show this help
USAGE
}

bad_option() {
    log_error "$1"
    usage >&2
    test_result_finish FAIL "$1"
}

need_value() {
    [ "$2" -ge 2 ] || bad_option "option $1 needs a value"
}

while [ $# -gt 0 ]; do
    case "$1" in

        --ctl-timeout)
            need_value "$1" "$#"
            CTL_TIMEOUT=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            bad_option "unknown option: $1"
            ;;
    esac
done

scu_uint_ok "$CTL_TIMEOUT" 1 600 || bad_option "--ctl-timeout must be 1-600, got '$CTL_TIMEOUT'"

log_info "Test: $TESTNAME on $(uname -n 2>/dev/null) kernel $(uname -r 2>/dev/null); systemctl: $(command -v systemctl 2>/dev/null)"
log_info "Parameters: ctl-timeout=$CTL_TIMEOUT "

if ! scu_setup "$RESULTS_DIR" "$CTL_TIMEOUT"; then
    test_result_finish FAIL "cannot create the evidence directory $RESULTS_DIR"
fi
if ! scu_preflight; then
    test_result_finish SKIP "$SCU_SKIP_REASON"
fi
log_info "systemd: $(systemctl --version 2>/dev/null | head -n 1)"

# Mask/unmask. The unit lives in the runtime directory so that
# the persistent mask symlink in /etc does not collide with a regular unit file
# of the same name there (systemctl mask refuses to replace a regular file).
if [ "$SCU_ETC_WRITABLE" -ne 1 ]; then
    test_result_record SKIP "$SCU_ETC_DIR is not writable (read-only root), persistent mask symlinks cannot be created"
    test_result_finish
fi
scu_new_unit mask
UNIT="$SCU_UNIT"
# shellcheck disable=SC2034 # read by scu_expect_link
SCU_UNIT_DIR="$SCU_RUN_DIR"
scu_create_unit "$UNIT" "$SCU_RUN_DIR" install || test_result_finish
scu_expect_enabled "$UNIT" disabled "initial state" || test_result_finish

scu_ctl mask "$UNIT"
scu_check_rc "mask" ok
scu_expect_enabled "$UNIT" masked "after mask"
scu_expect_load "$UNIT" masked "after mask"
MASK_TARGET=$(readlink "$SCU_ETC_DIR/$UNIT" 2>/dev/null)
if [ "$MASK_TARGET" = /dev/null ]; then
    test_result_record PASS "after mask: $SCU_ETC_DIR/$UNIT -> /dev/null"
else
    test_result_record FAIL "after mask: $SCU_ETC_DIR/$UNIT points to '$MASK_TARGET', expected /dev/null"
fi

scu_ctl start "$UNIT"
scu_check_rc "start of a masked unit" fail
scu_expect_active "$UNIT" inactive dead "masked unit stays stopped"
scu_ctl enable "$UNIT"
scu_check_rc "enable of a masked unit" fail
scu_expect_link "$UNIT" "$SCU_ETC_DIR" absent "enable of a masked unit creates no link"

scu_ctl unmask "$UNIT"
scu_check_rc "unmask" ok
scu_expect_enabled "$UNIT" disabled "after unmask"
scu_expect_load "$UNIT" loaded "after unmask"
scu_ctl start "$UNIT"
scu_check_rc "start after unmask" ok
scu_expect_active "$UNIT" active running "start after unmask"

scu_ctl mask --now "$UNIT"
scu_check_rc "mask --now" ok
scu_expect_enabled "$UNIT" masked "after mask --now"
scu_expect_active "$UNIT" inactive dead "mask --now stops the running unit"
scu_ctl unmask "$UNIT"
scu_check_rc "final unmask" ok
scu_expect_enabled "$UNIT" disabled "after final unmask"
test_result_finish
