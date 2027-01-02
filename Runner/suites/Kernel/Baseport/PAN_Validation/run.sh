#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate Privileged Access Never: the kernel enables hardware PAN, or its
# TTBR0 software emulation, so kernel code cannot dereference user memory
# outside the uaccess helpers. --exercise 1 proves it with LKDTM.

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

TESTNAME="PAN_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
EXERCISE=0

usage() {
    cat <<EOF
Usage: $0 [--exercise 0|1] [--help]

  --exercise  1 provokes a kernel read of user memory through LKDTM
              ACCESS_USERSPACE, which oopses the writing process when PAN
              works. Requires CONFIG_LKDTM and kernel.panic_on_oops=0.
              Default $EXERCISE.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --exercise)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--exercise needs a value"
            EXERCISE=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$EXERCISE" in
    0|1) ;;
    *) test_result_finish FAIL "--exercise must be 0 or 1, got '$EXERCISE'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort uname cat; then
    test_result_finish SKIP "Image-provided utilities for PAN validation are unavailable (awk grep sed sort uname cat)"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "PAN validation applies to arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

cleanup() {
    lkdtm_release
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "PAN validation interrupted"' HUP INT TERM

BOOT_LOG="$OUT_DIR/boot-kernel.log"
sw_pan=$(kernel_config_state_text CONFIG_ARM64_SW_TTBR0_PAN)
log_info "CONFIG_ARM64_SW_TTBR0_PAN=$sw_pan CONFIG_ARM64_EPAN=$(kernel_config_state_text CONFIG_ARM64_EPAN)"
if kernel_boot_log_capture "$BOOT_LOG"; then
    if hardening_cpu_feature_detected "$BOOT_LOG" 'Privileged Access Never'; then
        hardening_cpu_feature_lines "$BOOT_LOG" '(Enhanced )?Privileged Access Never' |
            while IFS= read -r line; do log_info "[boot] $line"; done
        test_result_record PASS "The CPUs implement PAN and the kernel enabled it at boot"
    elif [ "$sw_pan" = "y" ]; then
        test_result_record PASS "The CPUs lack hardware PAN, the kernel emulates it through CONFIG_ARM64_SW_TTBR0_PAN=y"
    else
        test_result_finish SKIP "The CPUs do not implement PAN (no 'CPU features: detected: Privileged Access Never' at boot) and CONFIG_ARM64_SW_TTBR0_PAN=$sw_pan, enable it to emulate PAN on this hardware"
    fi
else
    log_warn "The kernel log no longer covers early boot, hardware PAN detection could not be checked"
fi

# Kernels before the option was removed made hardware PAN optional.
pan_cfg=$(kernel_config_state_text CONFIG_ARM64_PAN)
case "$pan_cfg" in
    y) test_result_record PASS "CONFIG_ARM64_PAN=y" ;;
    absent) log_info "This kernel has no CONFIG_ARM64_PAN option, hardware PAN support is built in unconditionally" ;;
    unavailable) log_warn "The running kernel configuration is unreadable, CONFIG_ARM64_PAN could not be checked" ;;
    *) test_result_record FAIL "CONFIG_ARM64_PAN=$pan_cfg, enable it so the kernel uses hardware PAN" ;;
esac

if [ "$EXERCISE" -eq 1 ]; then
    if ! lkdtm_exercise_gate; then
        test_result_record SKIP "$HARDENING_REASON"
    elif ! lkdtm_prepare; then
        test_result_record SKIP "$HARDENING_REASON"
    else
        lkdtm_expect_trap ACCESS_USERSPACE 'FAIL: survived bad read' "$OUT_DIR"
    fi
else
    log_info "Kernel access to user memory was not provoked, use --exercise 1 with CONFIG_LKDTM to prove PAN enforcement"
fi

test_result_finish
