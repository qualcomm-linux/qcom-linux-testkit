#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate kernel pointer authentication: on CPUs implementing Armv8.3 address
# authentication the kernel signs its own return addresses
# (CONFIG_ARM64_PTR_AUTH_KERNEL) and enabled the capability at boot.
# --exercise 1 corrupts the kernel PAC keys through LKDTM CORRUPT_PAC.
# Userspace PAC exposure is covered by the CPU feature suites.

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

TESTNAME="Kernel_PAuth_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
EXERCISE=0

usage() {
    cat <<EOF
Usage: $0 [--exercise 0|1] [--help]

  --exercise  1 runs LKDTM CORRUPT_PAC, which changes the kernel PAC keys so
              the next signed return fails authentication and oopses the
              writing process. Requires CONFIG_LKDTM and
              kernel.panic_on_oops=0. Default $EXERCISE.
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
    test_result_finish SKIP "Image-provided utilities for pointer authentication validation are unavailable (awk grep sed sort uname cat)"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "Pointer authentication validation applies to arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

cleanup() {
    lkdtm_release
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Pointer authentication validation interrupted"' HUP INT TERM

# Hardware: the boot capability, else the EL0 hwcap, which needs only
# CONFIG_ARM64_PTR_AUTH.
BOOT_LOG="$OUT_DIR/boot-kernel.log"
paca=$(hardening_cpuinfo_flag_count paca)
paca_cpus=${paca%% *}
case "$paca_cpus" in ''|*[!0-9]*) paca_cpus=0 ;; esac
log_info "/proc/cpuinfo paca on $paca (CPUs with flag, CPUs listed)"
boot_ok=0
hardening_capture_boot_log "$BOOT_LOG" && boot_ok=1
hw=unknown
if [ "$boot_ok" -eq 1 ] && hardening_cpu_feature_detected "$BOOT_LOG" 'Address authentication'; then
    hardening_cpu_feature_lines "$BOOT_LOG" '(Address|Generic) authentication' |
        while IFS= read -r line; do log_info "[boot] $line"; done
    hw=yes
elif [ "$paca_cpus" -gt 0 ]; then
    hw=yes
elif [ "$boot_ok" -eq 1 ] && [ "$(hardening_config_state CONFIG_ARM64_PTR_AUTH)" = "y" ]; then
    hw=no
fi
case "$hw" in
    no)
        test_result_finish SKIP "The CPUs do not implement address authentication (no 'Address authentication' capability at boot and no paca hwcap), kernel pointer authentication is not applicable"
        ;;
    unknown)
        log_warn "Address authentication hardware could not be determined: the boot log no longer covers early boot and paca is not exposed"
        ;;
esac

hint="enable it through arch/arm64/configs/hardening.config (needs binutils 2.33.1+ or LLD)"
hardening_require_config CONFIG_ARM64_PTR_AUTH "$hint"
hardening_require_config CONFIG_ARM64_PTR_AUTH_KERNEL "$hint"

if [ "$hw" = "yes" ] && [ "$boot_ok" -eq 1 ] &&
   ! hardening_cpu_feature_detected "$BOOT_LOG" 'Address authentication'; then
    test_result_record FAIL "The CPUs expose paca but the kernel did not enable the address authentication capability at boot"
elif [ "$hw" = "yes" ] && [ "$boot_ok" -eq 1 ]; then
    test_result_record PASS "The kernel enabled address authentication at boot"
fi

if [ "$EXERCISE" -eq 1 ]; then
    if [ "$hw" != "yes" ]; then
        test_result_record SKIP "LKDTM CORRUPT_PAC needs confirmed address authentication hardware"
    elif ! lkdtm_exercise_gate; then
        test_result_record SKIP "$HARDENING_REASON"
    elif ! lkdtm_prepare; then
        test_result_record SKIP "$HARDENING_REASON"
    else
        lkdtm_expect_trap CORRUPT_PAC 'FAIL: survived PAC changes|FAIL: kernel not built with CONFIG_ARM64_PTR_AUTH_KERNEL|FAIL: CPU lacks pointer authentication' "$OUT_DIR"
    fi
else
    log_info "A kernel PAC failure was not provoked, use --exercise 1 with CONFIG_LKDTM to prove return address authentication"
fi

test_result_finish
