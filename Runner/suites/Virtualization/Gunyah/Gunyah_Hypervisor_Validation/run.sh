#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_gunyah.sh"

TESTNAME="Gunyah_Hypervisor_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted by a signal"' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            echo "Usage: $0"
            echo "  Validate Linux as a Gunyah hypervisor guest: EL1 boot, KVM exclusivity,"
            echo "  the Gunyah watchdog path and a clean Gunyah kernel log."
            exit 0
            ;;
        *)
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
ensure_reasonable_clock || log_warn "Clock seeding failed; wall-clock now $(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)"
wait_for_time_sync || log_info "System clock is not synchronized; no durations are measured"
log_info "Clock: $(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)"
log_info "Target: machine=$(uname -m 2>/dev/null) kernel=$(uname -r 2>/dev/null)"

arch="$(uname -m 2>/dev/null)"
if [ "$arch" != "aarch64" ]; then
    test_result_finish SKIP "not an arm64 target (uname -m=$arch): Gunyah runs only on arm64"
fi

mkdir -p ./results || test_result_finish FAIL "cannot create $(pwd)/results for the boot log"
kernel_boot_el ./results/kernel_boot.log
log_info "Boot EL: $KERNEL_BOOT_EL (source=$KERNEL_BOOT_EL_SOURCE, log=$KERNEL_BOOT_EL_LOG from $KERNEL_BOOT_EL_LOG_SOURCE, lines=$KERNEL_BOOT_EL_LINES, reaches boot banner=$KERNEL_BOOT_EL_COVERS_BOOT, line: ${KERNEL_BOOT_EL_LINE:-none})"
case "$KERNEL_BOOT_EL" in
    EL2)
        test_result_finish SKIP "Linux booted at EL2, so it owns the hypervisor level (KVM host), not a Gunyah guest: $KERNEL_BOOT_EL_LINE"
        ;;
    mixed)
        test_result_finish FAIL "CPUs booted at inconsistent exception levels: $KERNEL_BOOT_EL_LINE"
        ;;
    unknown)
        if [ -e /dev/kvm ]; then
            test_result_finish SKIP "KVM host: /dev/kvm is present ($(ls -l /dev/kvm 2>&1)) and no boot-EL line is left in $KERNEL_BOOT_EL_LINES kernel-log lines from $KERNEL_BOOT_EL_LOG_SOURCE"
        fi
        ;;
esac

if ! gunyah_collect_evidence "$KERNEL_BOOT_EL_LOG"; then
    test_result_finish SKIP "no hypervisor-guest evidence visible to Linux: no $GUNYAH_WDT_DEV, no enabled reserved-memory node named gunyah* or gunyah compatible in DT ${GUNYAH_DT_ROOT:-none}, no 'arm-pv: using stolen time PV' line on a qcom,scm platform; boot EL=$KERNEL_BOOT_EL (${KERNEL_BOOT_EL_LINE:-no boot EL line})"
fi
log_info "Gunyah guest identified by: $GUNYAH_EVIDENCE"

if [ "$KERNEL_BOOT_EL" = "EL1" ]; then
    kvm_line="$(grep -m1 -E 'kvm( \[[0-9]+\])?: HYP mode not available' "$KERNEL_BOOT_EL_LOG" 2>/dev/null)"
    [ -n "$kvm_line" ] || kvm_line="no kvm init line"
    if [ -e /dev/kvm ]; then
        test_result_record FAIL "Linux booted at EL1 under Gunyah but /dev/kvm exists ($(ls -l /dev/kvm 2>&1)): KVM cannot own EL2 here ($KERNEL_BOOT_EL_LINE)"
    else
        test_result_record PASS "Linux runs at EL1 under Gunyah, /dev/kvm absent as expected: $KERNEL_BOOT_EL_LINE; $kvm_line"
    fi
fi

wd_src="$(kernel_config_source 2>/dev/null | cut -d'|' -f1)"
if [ -z "$wd_src" ]; then
    log_info "Kernel config: not readable (no usable /proc/config.gz or /boot/config-$(uname -r 2>/dev/null)); the watchdog verdict uses sysfs only"
elif wd_cfg="$(kernel_config_state CONFIG_GUNYAH_WATCHDOG 2>/dev/null)"; then
    log_info "Kernel config: CONFIG_GUNYAH_WATCHDOG=$wd_cfg (source: $wd_src)"
else
    log_info "Kernel config: CONFIG_GUNYAH_WATCHDOG absent from $wd_src"
fi
gunyah_wdt_check
case "$?" in
    0) test_result_record PASS "Gunyah watchdog: $GUNYAH_WDT_REASON" ;;
    2) log_info "Gunyah watchdog not counted: $GUNYAH_WDT_REASON" ;;
    *) test_result_record FAIL "Gunyah watchdog: $GUNYAH_WDT_REASON" ;;
esac

if [ -c /dev/gunyah ]; then
    log_info "/dev/gunyah VM manager node present: $(ls -l /dev/gunyah 2>&1) (VM manager ioctls are not exercised by this suite)"
else
    log_info "/dev/gunyah absent: this kernel has no Gunyah VM manager driver (CONFIG_GUNYAH); not judged here"
fi

gunyah_dmesg_check validation
case "$?" in
    0) test_result_record PASS "no Gunyah/RM errors in the kernel log" ;;
    1) test_result_record FAIL "Gunyah/RM error lines in the kernel log: $GUNYAH_DMESG_REASON" ;;
    *) log_warn "validation kernel-log scan not counted: $GUNYAH_DMESG_REASON" ;;
esac

if [ "$KERNEL_BOOT_EL" != "EL1" ]; then
    test_result_finish_skip_unless_failed "boot EL not judged: no 'CPU: All CPU(s) started at ELn' or 'kvm: HYP mode not available' line in $KERNEL_BOOT_EL_LINES kernel-log lines from $KERNEL_BOOT_EL_LOG_SOURCE (boot banner reached: $KERNEL_BOOT_EL_COVERS_BOOT), so the EL1 claim was not checked"
fi
test_result_finish
