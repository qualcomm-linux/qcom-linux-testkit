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

TESTNAME="Systemctl_Enable_Disable_Validation"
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

# Enable/disable with and without --now on /etc.
if [ "$SCU_ETC_WRITABLE" -ne 1 ]; then
    test_result_record SKIP "$SCU_ETC_DIR is not writable (read-only root), persistent enablement cannot be tested; Systemctl_Enable_Runtime_Validation covers the runtime scope"
    test_result_finish
fi
scu_new_unit enable
UNIT="$SCU_UNIT"
scu_create_unit "$UNIT" "$SCU_ETC_DIR" install || test_result_finish
scu_expect_enabled "$UNIT" disabled "initial state" || test_result_finish
scu_expect_link "$UNIT" "$SCU_ETC_DIR" absent "initial state"

scu_ctl enable "$UNIT"
scu_check_rc "enable" ok
scu_expect_enabled "$UNIT" enabled "after enable"
scu_expect_link "$UNIT" "$SCU_ETC_DIR" present "after enable"
scu_expect_active "$UNIT" inactive dead "enable does not start the unit"

scu_ctl disable "$UNIT"
scu_check_rc "disable" ok
scu_expect_enabled "$UNIT" disabled "after disable"
scu_expect_link "$UNIT" "$SCU_ETC_DIR" absent "after disable"

scu_ctl enable --now "$UNIT"
scu_check_rc "enable --now" ok
scu_expect_enabled "$UNIT" enabled "after enable --now"
scu_expect_link "$UNIT" "$SCU_ETC_DIR" present "after enable --now"
scu_expect_active "$UNIT" active running "after enable --now"

scu_ctl disable "$UNIT"
scu_check_rc "disable without --now" ok
scu_expect_enabled "$UNIT" disabled "after disable of a running unit"
scu_expect_active "$UNIT" active running "disable without --now keeps the unit running"

scu_ctl enable "$UNIT"
scu_check_rc "re-enable" ok
scu_ctl disable --now "$UNIT"
scu_check_rc "disable --now" ok
scu_expect_enabled "$UNIT" disabled "after disable --now"
scu_expect_link "$UNIT" "$SCU_ETC_DIR" absent "after disable --now"
scu_expect_active "$UNIT" inactive dead "after disable --now"
test_result_finish
