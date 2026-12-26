#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate kernel stack buffer overflow protection: the kernel is built with
# the strong stack protector, and LKDTM finds a canary in an instrumented
# frame, per task when CONFIG_STACKPROTECTOR_PER_TASK is set.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_kernel_hardening.sh"

TESTNAME="Stack_Protector_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

usage() {
    cat <<EOF
Usage: $0 [--help]

Checks CONFIG_STACKPROTECTOR and CONFIG_STACKPROTECTOR_STRONG, then, when
LKDTM is available, runs the non-destructive REPORT_STACK_CANARY probe from two
processes to locate the canary in an instrumented kernel frame.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed uname cat dmesg; then
    test_result_finish SKIP "Image-provided utilities for stack protector validation are unavailable (awk grep sed uname cat dmesg)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

cleanup() {
    lkdtm_release
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Stack protector validation interrupted"' HUP INT TERM

hint="enable it through kernel/configs/hardening.config"
hardening_require_config CONFIG_STACKPROTECTOR "$hint"
hardening_require_config CONFIG_STACKPROTECTOR_STRONG "$hint"
per_task=$(kernel_config_state_text CONFIG_STACKPROTECTOR_PER_TASK)
log_info "CONFIG_STACKPROTECTOR_PER_TASK=$per_task"

if ! lkdtm_prepare; then
    test_result_record SKIP "Runtime canary placement was not checked: $HARDENING_REASON"
elif ! lkdtm_supports REPORT_STACK_CANARY; then
    test_result_record SKIP "LKDTM in this kernel does not offer REPORT_STACK_CANARY"
else
    canary_log="$OUT_DIR/lkdtm-REPORT_STACK_CANARY.log"
    # Each write comes from a new process, so the second run compares the
    # canaries of two tasks.
    if ! lkdtm_provoke REPORT_STACK_CANARY "$canary_log" 2; then
        : # lkdtm_provoke recorded why there is no evidence
    elif grep -q 'did not correctly locate stack canary' "$canary_log"; then
        test_result_record FAIL "LKDTM found no stack canary in an instrumented kernel frame, the kernel is not built with the stack protector"
    elif grep -q 'ok: stack canaries differ' "$canary_log"; then
        test_result_record PASS "Kernel frames carry a per-task stack canary (LKDTM: canaries differ between two processes)"
    elif grep -q 'global stack canary found' "$canary_log"; then
        if [ "$per_task" = "y" ]; then
            test_result_record FAIL "CONFIG_STACKPROTECTOR_PER_TASK=y but LKDTM found the global canary in a task frame"
        else
            test_result_record PASS "Kernel frames carry a stack canary, shared by all tasks because CONFIG_STACKPROTECTOR_PER_TASK=$per_task (the compiler lacks -mstack-protector-guard=sysreg)"
        fi
    elif grep -q 'FAIL: canary identical' "$canary_log"; then
        test_result_record FAIL "Two processes ran with an identical kernel stack canary: $(grep 'FAIL: canary identical' "$canary_log" | head -n 1 | sed 's/^.*\] //')"
    else
        test_result_record FAIL "LKDTM REPORT_STACK_CANARY reported no canary result, see $canary_log"
    fi
fi

test_result_finish
