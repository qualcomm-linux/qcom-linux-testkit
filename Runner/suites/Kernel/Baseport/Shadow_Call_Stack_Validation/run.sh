#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the kernel shadow call stack: the kernel is built with
# CONFIG_SHADOW_CALL_STACK and allocates shadow stacks for running tasks, or
# with dynamic SCS defers to PAC or BTI as the kernel decides. --exercise 1
# provokes a return address overwrite through LKDTM CFI_BACKWARD.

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

TESTNAME="Shadow_Call_Stack_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
EXERCISE=0

usage() {
    cat <<EOF
Usage: $0 [--exercise 0|1] [--help]

  --exercise  1 runs LKDTM CFI_BACKWARD, which tries to redirect a kernel
              return address. Requires CONFIG_LKDTM and
              kernel.panic_on_oops=0, because PAC protection oopses the
              writing process. Default $EXERCISE.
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
    test_result_finish SKIP "Image-provided utilities for shadow call stack validation are unavailable (awk grep sed sort uname cat)"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "Shadow call stack validation applies to arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

cleanup() {
    lkdtm_release
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Shadow call stack validation interrupted"' HUP INT TERM

scs_cfg=$(kernel_config_state_text CONFIG_SHADOW_CALL_STACK)
dyn_cfg=$(kernel_config_state_text CONFIG_DYNAMIC_SCS)
log_info "CONFIG_SHADOW_CALL_STACK=$scs_cfg CONFIG_DYNAMIC_SCS=$dyn_cfg CONFIG_UNWIND_PATCH_PAC_INTO_SCS=$(kernel_config_state_text CONFIG_UNWIND_PATCH_PAC_INTO_SCS)"
case "$scs_cfg" in
    y)
        test_result_record PASS "CONFIG_SHADOW_CALL_STACK=y"
        ;;
    unavailable)
        log_warn "The running kernel configuration is unreadable, CONFIG_SHADOW_CALL_STACK is judged from /proc/meminfo"
        ;;
    *)
        test_result_record FAIL "CONFIG_SHADOW_CALL_STACK is not enabled (state: $scs_cfg), enable it through arch/arm64/configs/hardening.config (needs GCC 12 or Clang, -fsanitize=shadow-call-stack)"
        ;;
esac

scs_kb=$(awk '$1 == "ShadowCallStack:" { print $2; found = 1 } END { exit !found }' /proc/meminfo 2>/dev/null || printf 'missing\n')
log_info "/proc/meminfo ShadowCallStack: $scs_kb kB"
BOOT_LOG="$OUT_DIR/boot-kernel.log"
case "$scs_kb" in
    missing)
        if [ "$scs_cfg" != "y" ] && [ "$scs_cfg" != "unavailable" ]; then
            log_info "No ShadowCallStack accounting in /proc/meminfo, consistent with the disabled option"
        else
            test_result_record FAIL "/proc/meminfo has no ShadowCallStack entry, the running kernel was built without CONFIG_SHADOW_CALL_STACK"
        fi
        ;;
    0)
        # Dynamic SCS stays off when the kernel protects return addresses
        # with PAC (CONFIG_ARM64_PTR_AUTH_KERNEL on PAC CPUs) or needs the
        # PACIASP landing pads for BTI (CONFIG_ARM64_BTI_KERNEL on BTI CPUs),
        # see arch/arm64/kernel/pi/map_kernel.c. The boot capability lines are
        # lost once the kernel log wraps, the hwcaps in /proc/cpuinfo are not.
        boot_log=""
        kernel_boot_log_capture "$BOOT_LOG" && boot_log=$BOOT_LOG
        hardening_cpu_feature_state "$boot_log" 'Address authentication' paca
        pac_hw=$HARDENING_FEATURE_STATE
        pac_src=$HARDENING_FEATURE_SOURCE
        hardening_cpu_feature_state "$boot_log" 'Branch Target Identification' bti
        bti_hw=$HARDENING_FEATURE_STATE
        bti_src=$HARDENING_FEATURE_SOURCE
        bti_cfg=$(kernel_config_state_text CONFIG_ARM64_BTI_KERNEL)
        log_info "Pointer authentication: $pac_hw ($pac_src). BTI: $bti_hw ($bti_src), CONFIG_ARM64_BTI_KERNEL=$bti_cfg"
        if [ -n "$boot_log" ] && grep -q 'Enabling dynamic shadow call stack' "$boot_log"; then
            test_result_record FAIL "The kernel enabled dynamic shadow call stack at boot, yet no shadow stacks are allocated (ShadowCallStack: 0 kB)"
        elif [ "$dyn_cfg" = "y" ] && [ "$pac_hw" = 1 ]; then
            test_result_record PASS "Dynamic SCS left shadow stacks unused because the CPUs implement pointer authentication ($pac_src), which protects kernel return addresses instead"
        elif [ "$dyn_cfg" = "y" ] && [ "$bti_hw" = 1 ] && [ "$bti_cfg" = "y" ]; then
            test_result_record PASS "Dynamic SCS left shadow stacks unused because the kernel is built with CONFIG_ARM64_BTI_KERNEL and the CPUs implement BTI ($bti_src), whose PACIASP landing pads dynamic SCS must not patch"
        elif [ "$dyn_cfg" = "y" ] && { [ "$pac_hw" = unknown ] || { [ "$bti_hw" = unknown ] && [ "$bti_cfg" = "y" ]; }; }; then
            log_warn "Dynamic SCS allocated no shadow stacks, and neither the boot log nor /proc/cpuinfo shows whether the CPUs implement pointer authentication or BTI, which would explain it"
        else
            test_result_record FAIL "Shadow call stack is built in but no shadow stacks are allocated (ShadowCallStack: 0 kB, CONFIG_DYNAMIC_SCS=$dyn_cfg, PAC detected=$pac_hw from $pac_src, BTI detected=$bti_hw from $bti_src with CONFIG_ARM64_BTI_KERNEL=$bti_cfg)"
        fi
        ;;
    *[!0-9]*)
        test_result_record FAIL "/proc/meminfo ShadowCallStack value is malformed: $scs_kb"
        ;;
    *)
        test_result_record PASS "Running tasks use kernel shadow call stacks (ShadowCallStack: $scs_kb kB)"
        ;;
esac

if [ "$EXERCISE" -eq 1 ]; then
    backward_log="$OUT_DIR/lkdtm-CFI_BACKWARD.log"
    if ! lkdtm_exercise_gate; then
        test_result_record SKIP "$HARDENING_REASON"
    elif ! lkdtm_prepare; then
        test_result_record SKIP "$HARDENING_REASON"
    elif ! lkdtm_supports CFI_BACKWARD; then
        test_result_record SKIP "LKDTM in this kernel does not offer CFI_BACKWARD"
    elif ! lkdtm_provoke CFI_BACKWARD "$backward_log"; then
        : # lkdtm_provoke recorded why there is no evidence
    elif grep -Eq 'FAIL: stack return address was redirected|FAIL: stack return address manipulation failed' "$backward_log"; then
        test_result_record FAIL "LKDTM CFI_BACKWARD: $(grep -E 'FAIL: stack return' "$backward_log" | head -n 1 | sed 's/^.*\] //')"
    elif grep -q 'ok: control flow unchanged' "$backward_log"; then
        test_result_record PASS "LKDTM CFI_BACKWARD: the shadow call stack kept the original return address"
    elif grep -Eqi 'call trace:|Internal error:' "$backward_log"; then
        test_result_record PASS "LKDTM CFI_BACKWARD: the redirected return address trapped (pointer authentication), see $backward_log"
    else
        test_result_record FAIL "LKDTM CFI_BACKWARD logged no protection result, see $backward_log"
    fi
else
    log_info "Return address redirection was not provoked, use --exercise 1 with CONFIG_LKDTM to prove backward-edge protection"
fi

test_result_finish
