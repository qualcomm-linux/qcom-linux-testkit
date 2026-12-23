#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate kernel Control Flow Integrity: the kernel and its modules are built
# with enforcing kCFI, and loaded modules match the running kernel build.
# --exercise 1 provokes a mismatched indirect call through LKDTM.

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

TESTNAME="Kernel_CFI_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
EXERCISE=0

usage() {
    cat <<EOF
Usage: $0 [--exercise 0|1] [--help]

  --exercise  1 runs LKDTM CFI_FORWARD_PROTO, an indirect call through a
              mismatched function prototype that enforcing kCFI traps.
              Requires CONFIG_LKDTM and kernel.panic_on_oops=0.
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed uname cat; then
    test_result_finish SKIP "Image-provided utilities for kernel CFI validation are unavailable (awk grep sed uname cat)"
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
trap 'test_result_finish FAIL "Kernel CFI validation interrupted"' HUP INT TERM

cfi=$(kernel_config_state_text CONFIG_CFI)
cfi_clang=$(kernel_config_state_text CONFIG_CFI_CLANG)
permissive=$(kernel_config_state_text CONFIG_CFI_PERMISSIVE)
cc_clang=$(kernel_config_state_text CONFIG_CC_IS_CLANG)
cc_version=$(kernel_config_state_text CONFIG_CC_VERSION_TEXT)
log_info "CONFIG_CFI=$cfi CONFIG_CFI_CLANG=$cfi_clang CONFIG_CFI_PERMISSIVE=$permissive CONFIG_CC_IS_CLANG=$cc_clang compiler=$cc_version"

if [ "$cfi" = "unavailable" ]; then
    test_result_finish SKIP "The running kernel configuration is unreadable, kCFI cannot be confirmed (enable CONFIG_IKCONFIG_PROC)"
fi
if cfi_reason=$(hardening_toolchain_excludes kcfi); then
    test_result_finish SKIP "kCFI cannot be built with this toolchain: $cfi_reason. Build the kernel with a compiler supporting -fsanitize=kcfi, such as Clang, to validate it"
fi
# CONFIG_CFI replaced CONFIG_CFI_CLANG; older kernels only have the latter.
if [ "$cfi" = "y" ] || { [ "$cfi" = "absent" ] && [ "$cfi_clang" = "y" ]; }; then
    test_result_record PASS "The kernel and its modules are built with kCFI (CONFIG_CFI=$cfi CONFIG_CFI_CLANG=$cfi_clang)"
    if [ "$permissive" = "y" ]; then
        test_result_record FAIL "CONFIG_CFI_PERMISSIVE=y only warns on CFI violations, disable it so violations trap"
    else
        test_result_record PASS "kCFI is enforcing (CONFIG_CFI_PERMISSIVE=$permissive)"
    fi
else
    test_result_record FAIL "kCFI is not enabled (CONFIG_CFI=$cfi CONFIG_CFI_CLANG=$cfi_clang) although $cc_version can build it, enable CONFIG_CFI through kernel/configs/hardening.config"
fi

# Modules inherit kCFI only from the same build. A module built out of tree
# with another configuration is marked with the O or E taint flag.
taint=$(cat /proc/sys/kernel/tainted 2>/dev/null || printf 'unreadable\n')
case "$taint" in
    ''|*[!0-9]*)
        log_warn "kernel.tainted is unreadable, out-of-tree module builds were not checked"
        ;;
    *)
        if [ $((taint & 4096)) -ne 0 ] || [ $((taint & 8192)) -ne 0 ]; then
            mods=$(awk '$NF ~ /\((O|E|OE|EO|PO|PE|POE)\)/ { print $1 }' /proc/modules 2>/dev/null | tr '\n' ' ')
            log_warn "Out-of-tree or unsigned modules are loaded (tainted=$taint): ${mods:-unidentified}; their kCFI instrumentation depends on how they were built"
        else
            log_info "No out-of-tree or unsigned module is loaded (tainted=$taint)"
        fi
        ;;
esac

if [ "$EXERCISE" -eq 1 ]; then
    if [ "$permissive" = "y" ]; then
        # A permissive violation only warns, and the result is already a FAIL.
        log_warn "CFI_FORWARD_PROTO was not provoked: CONFIG_CFI_PERMISSIVE=y reports violations without trapping"
    elif ! lkdtm_exercise_gate; then
        test_result_record SKIP "$HARDENING_REASON"
    elif ! lkdtm_prepare; then
        test_result_record SKIP "$HARDENING_REASON"
    else
        lkdtm_expect_trap CFI_FORWARD_PROTO 'FAIL: survived mismatched prototype' "$OUT_DIR"
    fi
else
    log_info "A mismatched indirect call was not provoked, use --exercise 1 with CONFIG_LKDTM to prove kCFI enforcement"
fi

test_result_finish
