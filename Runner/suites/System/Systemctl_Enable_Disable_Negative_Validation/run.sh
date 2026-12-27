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

TESTNAME="Systemctl_Enable_Disable_Negative_Validation"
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

# Refused operations, idempotency and static units.
MISSING_UNIT="qcom-linux-testkit-missing-$$.service"
SCU_UNITS="$SCU_UNITS $MISSING_UNIT"
scu_ctl enable "$MISSING_UNIT"
scu_check_rc "enable of a nonexistent unit" fail
scu_expect_link "$MISSING_UNIT" "$SCU_ETC_DIR" absent "nonexistent unit creates no persistent link"
scu_expect_link "$MISSING_UNIT" "$SCU_RUN_DIR" absent "nonexistent unit creates no runtime link"
scu_ctl is-enabled "$MISSING_UNIT"
scu_check_rc "is-enabled of a nonexistent unit" fail
scu_ctl start "$MISSING_UNIT"
scu_check_rc "start of a nonexistent unit" fail

scu_new_unit idem
# shellcheck disable=SC2153 # SCU_UNIT is set by scu_new_unit
IDEM_UNIT="$SCU_UNIT"
scu_create_unit "$IDEM_UNIT" "$SCU_UNIT_DIR" install || test_result_finish
scu_ctl disable ${SCU_SCOPE:+"$SCU_SCOPE"} "$IDEM_UNIT"
scu_check_rc "disable of a never-enabled unit" ok
scu_expect_enabled "$IDEM_UNIT" disabled "disable of a never-enabled unit"
scu_ctl enable ${SCU_SCOPE:+"$SCU_SCOPE"} "$IDEM_UNIT"
scu_check_rc "first enable" ok
scu_ctl enable ${SCU_SCOPE:+"$SCU_SCOPE"} "$IDEM_UNIT"
scu_check_rc "second enable (idempotent)" ok
scu_expect_enabled "$IDEM_UNIT" "$SCU_ENABLED_STATE" "after double enable"
scu_ctl disable ${SCU_SCOPE:+"$SCU_SCOPE"} "$IDEM_UNIT"
scu_check_rc "first disable" ok
scu_ctl disable ${SCU_SCOPE:+"$SCU_SCOPE"} "$IDEM_UNIT"
scu_check_rc "second disable (idempotent)" ok
scu_expect_enabled "$IDEM_UNIT" disabled "after double disable"
scu_ctl start "$IDEM_UNIT"
scu_check_rc "start of a disabled unit" ok
scu_expect_active "$IDEM_UNIT" active running "a disabled unit can still be started"
scu_stop_unit "$IDEM_UNIT" "stop"

scu_new_unit static
STATIC_UNIT="$SCU_UNIT"
scu_create_unit "$STATIC_UNIT" "$SCU_UNIT_DIR" static || test_result_finish
scu_expect_enabled "$STATIC_UNIT" static "unit without [Install]"
scu_ctl enable ${SCU_SCOPE:+"$SCU_SCOPE"} "$STATIC_UNIT"
scu_expect_enabled "$STATIC_UNIT" static "after enable of a static unit"
scu_expect_link "$STATIC_UNIT" "$SCU_ETC_DIR" absent "static unit gets no persistent link"
scu_expect_link "$STATIC_UNIT" "$SCU_RUN_DIR" absent "static unit gets no runtime link"
scu_ctl disable ${SCU_SCOPE:+"$SCU_SCOPE"} "$STATIC_UNIT"
scu_expect_enabled "$STATIC_UNIT" static "after disable of a static unit"
test_result_finish
