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
. "$TOOLS/lib_hypervisor_mode.sh"

TESTNAME="Hypervisor_Mode_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXPECTED_MODE="${EXPECTED_MODE:-}"
DEV_ROOT="/dev"
DT_ROOT="/proc/device-tree"
DMESG_FILE=""

usage() {
    cat <<EOF
Usage: $0 [--expected-mode kvm|gunyah] [--dev-root DIR] [--dt-root DIR] [--dmesg-file FILE]
  --expected-mode  kvm, gunyah or auto (default: \$EXPECTED_MODE, unset = auto). The mode is
                   always detected (boot EL line, kvm init line, /dev/kvm, /dev/gunyah,
                   Gunyah watchdog marker); a set value must match it. auto PASSes the
                   detected kvm or gunyah mode and SKIPs an EL1 boot whose EL2 owner Linux
                   cannot identify
  --dmesg-file     read the kernel log from FILE instead of dmesg (journalctl -k -b fallback)
  --dev-root       device node directory (default /dev)
  --dt-root        device tree root (default /proc/device-tree)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --expected-mode) EXPECTED_MODE="${2:-}"; shift 2 ;;
        --dev-root) DEV_ROOT="${2:-}"; shift 2 ;;
        --dt-root) DT_ROOT="${2:-}"; shift 2 ;;
        --dmesg-file) DMESG_FILE="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested" ;;
        *)
            usage
            log_fail "$TESTNAME FAIL - unknown option: $1"
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
log_info "kernel='$(uname -r 2>/dev/null)' arch='$(uname -m 2>/dev/null)' expected_mode='${EXPECTED_MODE:-<unset>}' dev_root=$DEV_ROOT dt_root=$DT_ROOT"

ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait"

EXPECTED_MODE=$(printf '%s' "${EXPECTED_MODE:-auto}" | tr '[:upper:]' '[:lower:]')
case "$EXPECTED_MODE" in
    kvm|gunyah|auto) ;;
    *)
        log_fail "$TESTNAME FAIL - EXPECTED_MODE='$EXPECTED_MODE' is not kvm, gunyah or auto"
        test_result_finish FAIL "invalid EXPECTED_MODE $EXPECTED_MODE"
        ;;
esac

OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
mkdir -p "$OUT_DIR" 2>/dev/null || true
if [ -n "$DMESG_FILE" ] && [ ! -r "$DMESG_FILE" ]; then
    log_fail "$TESTNAME FAIL - dmesg file $DMESG_FILE is not readable"
    test_result_finish FAIL "dmesg file unreadable"
fi
KLOG="$OUT_DIR/kernel.log"
hvmode_kernel_log "$KLOG" "$DMESG_FILE" || log_warn "kernel log is empty: the boot exception level and the KVM init line cannot be read"

# Detection first, every source printed; the verdict below compares them.
hvmode_detect "$DEV_ROOT"
BOOTED="$HVMODE"
has_kvm_node=0
has_gh_node=0
[ -c "$DEV_ROOT/kvm" ] && has_kvm_node=1
[ -c "$DEV_ROOT/gunyah" ] && has_gh_node=1
log_info "device nodes: $DEV_ROOT/kvm char=$has_kvm_node, $DEV_ROOT/gunyah char=$has_gh_node (node mode=$BOOTED)"
hvmode_boot_el "$KLOG"
log_info "boot exception level: $HV_BOOT_EL (${HV_BOOT_LOG_LINES:-0} line(s) from $HV_LOG_SOURCE): ${HV_BOOT_EL_LINE:-<no hyp_mode_check line>}"
log_info "kvm init: $HV_KVM_INIT ${HV_KVM_LINE:-<no kvm [N]: line>}"
gh_lines=$(grep -iE 'gunyah' "$KLOG" 2>/dev/null | head -5)
log_info "kernel log gunyah lines: ${gh_lines:-<none>}"
dt_hyp=""
if [ -r "$DT_ROOT/hypervisor/compatible" ]; then
    dt_hyp=$(tr '\000' ' ' < "$DT_ROOT/hypervisor/compatible" 2>/dev/null)
fi
log_info "DT hypervisor compatible: ${dt_hyp:-<none>}"
if hvmode_gunyah_marker; then
    log_info "Gunyah marker: $HV_GUNYAH_MARKER"
else
    log_info "Gunyah marker: none (no ${HV_SYS_ROOT:-/sys}/bus/platform/devices/gunyah-wdt, no watchdog identity naming Gunyah)"
fi

# Consistency between independent sources, whatever the expectation.
if [ "$BOOTED" = "both" ]; then
    log_fail "$TESTNAME FAIL - both $DEV_ROOT/kvm and $DEV_ROOT/gunyah are char devices: the booted mode is ambiguous"
    test_result_finish FAIL "both hypervisor nodes present"
fi
case "$HV_BOOT_EL" in
    mismatch)
        log_fail "$TESTNAME FAIL - CPUs started in inconsistent exception levels ('$HV_BOOT_EL_LINE')"
        test_result_finish FAIL "CPUs in inconsistent boot modes"
        ;;
    EL1)
        if [ "$has_kvm_node" -eq 1 ]; then
            log_fail "$TESTNAME FAIL - kernel started at EL1 ('$HV_BOOT_EL_LINE') but $DEV_ROOT/kvm is a char device: KVM claims EL2 that the firmware hypervisor keeps"
            test_result_finish FAIL "EL1 boot with /dev/kvm"
        fi
        ;;
    EL2)
        if [ "$has_kvm_node" -eq 0 ]; then
            log_fail "$TESTNAME FAIL - kernel started at EL2 ('$HV_BOOT_EL_LINE') but $DEV_ROOT/kvm is not a char device: KVM did not register (kvm init: '${HV_KVM_LINE:-no kvm [N]: line}')"
            test_result_finish FAIL "EL2 boot without /dev/kvm"
        fi
        if [ "$HV_KVM_INIT" != "ok" ]; then
            log_fail "$TESTNAME FAIL - kernel started at EL2 and $DEV_ROOT/kvm exists, but the log has no 'kvm [N]: ... mode initialized successfully' line (kvm init: $HV_KVM_INIT '${HV_KVM_LINE:-none}')"
            test_result_finish FAIL "no KVM init line on EL2 boot"
        fi
        ;;
esac

# The detected mode: kvm from EL2 + node + init line, gunyah from /dev/gunyah
# or from EL1 with a Gunyah marker, el1 for EL1 with an unidentified owner.
case "$HV_BOOT_EL:$BOOTED" in
    EL2:kvm|unknown:kvm) DETECTED=kvm ;;
    *:gunyah) DETECTED=gunyah ;;
    EL1:none) if [ -n "$HV_GUNYAH_MARKER" ]; then DETECTED=gunyah; else DETECTED=el1; fi ;;
    *) DETECTED=unknown ;;
esac
log_info "detected mode=$DETECTED expected=$EXPECTED_MODE"

if [ "$EXPECTED_MODE" = "auto" ]; then
    case "$DETECTED" in
        kvm|gunyah)
            EXPECTED_MODE="$DETECTED"
            log_info "auto mode: expected mode $EXPECTED_MODE from the detected sources"
            ;;
        el1)
            log_skip "$TESTNAME SKIP - kernel started at EL1 ('$HV_BOOT_EL_LINE', kvm: '${HV_KVM_LINE:-no kvm [N]: line}'): EL2 is kept by $(hvmode_el1_owner), so KVM cannot register $DEV_ROOT/kvm, and kernel $(uname -r 2>/dev/null) provides no Gunyah VM interface ($DEV_ROOT/gunyah); no hypervisor mode Linux can verify"
            test_result_finish SKIP "EL1 boot, EL2 kept by the firmware hypervisor"
            ;;
        *)
            log_skip "$TESTNAME SKIP - the kernel log (${HV_BOOT_LOG_LINES:-0} line(s) from $HV_LOG_SOURCE) has no 'CPU: All CPU(s) started at EL' line and no mode node exists; pass --expected-mode kvm|gunyah"
            test_result_finish SKIP "boot exception level unknown"
            ;;
    esac
fi

if [ "$DETECTED" != "$EXPECTED_MODE" ]; then
    log_fail "$TESTNAME FAIL - detected mode '$DETECTED' differs from expected '$EXPECTED_MODE' (boot: ${HV_BOOT_EL_LINE:-<no EL line>}; kvm node=$has_kvm_node gunyah node=$has_gh_node; Gunyah marker: ${HV_GUNYAH_MARKER:-none})"
    test_result_finish FAIL "detected $DETECTED expected $EXPECTED_MODE"
fi

case "$EXPECTED_MODE" in
    kvm)
        log_info "run: hvmode_open_close $DEV_ROOT/kvm"
        if ! hvmode_open_close "$DEV_ROOT/kvm"; then
            log_fail "$TESTNAME FAIL - $DEV_ROOT/kvm is a char device but cannot be opened"
            test_result_finish FAIL "open of /dev/kvm failed"
        fi
        log_pass "$TESTNAME PASS - booted hypervisor mode kvm: ${HV_BOOT_EL_LINE:-<no EL line, log wrapped>}; $HV_KVM_LINE; $DEV_ROOT/kvm opens"
        ;;
    gunyah)
        if [ "$has_gh_node" -eq 1 ]; then
            log_info "run: hvmode_open_close $DEV_ROOT/gunyah"
            if ! hvmode_open_close "$DEV_ROOT/gunyah"; then
                log_fail "$TESTNAME FAIL - $DEV_ROOT/gunyah is a char device but cannot be opened"
                test_result_finish FAIL "open of /dev/gunyah failed"
            fi
        fi
        log_pass "$TESTNAME PASS - booted hypervisor mode gunyah: ${HV_BOOT_EL_LINE:-<no EL line>}; ${HV_GUNYAH_MARKER:-$DEV_ROOT/gunyah char device}"
        ;;
esac
test_result_finish PASS "mode $EXPECTED_MODE"
