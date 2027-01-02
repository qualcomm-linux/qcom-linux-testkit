#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate Armv8.5 Branch Target Identification: on CPUs implementing BTI the
# kernel enables the capability, guards its own code
# (CONFIG_ARM64_BTI_KERNEL) and applies guarded pages to BTI-marked user
# executables, shown as the "bt" VmFlag in /proc/<pid>/smaps.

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

TESTNAME="BTI_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

usage() {
    cat <<EOF
Usage: $0 [--help]

Checks BTI hardware and kernel support, then looks for BTI-guarded mappings of
init and of this shell's executables in /proc/<pid>/smaps.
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort uname cat; then
    test_result_finish SKIP "Image-provided utilities for BTI validation are unavailable (awk grep sed sort uname cat)"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "BTI validation applies to arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

bti_cfg=$(kernel_config_state_text CONFIG_ARM64_BTI)
log_info "CONFIG_ARM64_BTI=$bti_cfg CONFIG_ARM64_BTI_KERNEL=$(kernel_config_state_text CONFIG_ARM64_BTI_KERNEL)"
case "$bti_cfg" in
    y|unavailable) ;;
    *) test_result_finish FAIL "CONFIG_ARM64_BTI is not enabled (state: $bti_cfg), the kernel cannot use BTI on any CPU; enable it through arch/arm64/configs/hardening.config" ;;
esac

# The bti hwcap and the boot capability both require CONFIG_ARM64_BTI.
BOOT_LOG="$OUT_DIR/boot-kernel.log"
bti_hw=$(hardening_cpuinfo_flag_count bti)
bti_cpus=${bti_hw%% *}
case "$bti_cpus" in ''|*[!0-9]*) bti_cpus=0 ;; esac
log_info "/proc/cpuinfo bti on $bti_hw (CPUs with flag, CPUs listed)"
boot_ok=0
kernel_boot_log_capture "$BOOT_LOG" && boot_ok=1
detected=0
if [ "$boot_ok" -eq 1 ] && hardening_cpu_feature_detected "$BOOT_LOG" 'Branch Target Identification'; then
    detected=1
fi
if [ "$bti_cpus" -eq 0 ] && [ "$detected" -eq 0 ]; then
    if [ "$boot_ok" -eq 1 ]; then
        test_result_finish SKIP "The CPUs do not implement BTI (no bti hwcap and no 'Branch Target Identification' capability at boot), Armv8.5 or later CPUs are required"
    fi
    test_result_finish SKIP "BTI hardware could not be confirmed: no bti hwcap and the boot log no longer covers early boot"
fi
if [ "$boot_ok" -eq 1 ] && [ "$detected" -eq 0 ]; then
    test_result_record FAIL "The CPUs expose the bti hwcap but the kernel did not enable the BTI capability at boot"
else
    test_result_record PASS "The CPUs implement BTI and the kernel exposes it (bti hwcap on $bti_hw)"
fi

# A compiler that arch/arm64/Kconfig excludes cannot build kernel BTI, which
# is not a configuration gap; user-space BTI is still checked below.
if bti_reason=$(hardening_toolchain_excludes bti-kernel); then
    test_result_record SKIP "Kernel BTI cannot be built with this toolchain: $bti_reason"
else
    hardening_require_config CONFIG_ARM64_BTI_KERNEL "enable it through arch/arm64/configs/hardening.config, it needs CONFIG_ARM64_PTR_AUTH_KERNEL and CONFIG_CC_HAS_BRANCH_PROT_PAC_RET_BTI"
fi

GUARDED="$OUT_DIR/bti-guarded-mappings.log"
: >"$GUARDED"
for smaps in /proc/1/smaps /proc/self/smaps; do
    [ -r "$smaps" ] || continue
    hardening_bti_guarded_paths "$smaps" | sed "s#^#$smaps #" >>"$GUARDED"
done
if [ -s "$GUARDED" ]; then
    while IFS= read -r line; do log_info "[bt] $line"; done <"$GUARDED"
    test_result_record PASS "The kernel maps BTI-marked user code as guarded pages ($(awk 'END { print NR }' "$GUARDED") mappings of init and this process)"
else
    test_result_record SKIP "No BTI-guarded user mapping was found for init or this process: the userspace binaries are not BTI-marked, build them with -mbranch-protection=standard to enforce BTI in userspace"
fi

test_result_finish
