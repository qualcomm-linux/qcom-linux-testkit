#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# hvmode_detect <dev-root>
# Sets HVMODE to kvm, gunyah, both or none from the char device nodes
# <dev-root>/kvm and <dev-root>/gunyah, and HVNODE to the decisive node path
# (empty unless exactly one node exists). Always returns 0.
# shellcheck disable=SC2034 # HVMODE/HVNODE are consumed by the callers.
hvmode_detect() {
    hv_kvm=0
    hv_gh=0
    [ -c "$1/kvm" ] && hv_kvm=1
    [ -c "$1/gunyah" ] && hv_gh=1
    HVNODE=""
    if [ "$hv_kvm" -eq 1 ] && [ "$hv_gh" -eq 0 ]; then
        HVMODE=kvm
        HVNODE="$1/kvm"
    elif [ "$hv_gh" -eq 1 ] && [ "$hv_kvm" -eq 0 ]; then
        HVMODE=gunyah
        HVNODE="$1/gunyah"
    elif [ "$hv_gh" -eq 1 ]; then
        HVMODE=both
    else
        HVMODE=none
    fi
    return 0
}

# hvmode_open_close <node>
# Open and close <node> read-only once. Returns 0 on success.
hvmode_open_close() {
    # exec is a special builtin: a failed redirection would end a dash/ash
    # script, so the open runs in a subshell and its error text is printed.
    hv_err=$( (exec 9<"$1") 2>&1 )
    hv_rc=$?
    if [ "$hv_rc" -ne 0 ]; then
        echo "[WARN] open of $1 failed rc=$hv_rc: ${hv_err:-<no message>}" >&2
        return 1
    fi
    return 0
}

# Boot exception level line of hyp_mode_check() (arch/arm64/kernel/smp.c).
HV_BOOT_EL_ERE='CPU: (All CPU\(s\) started at EL[12]|CPUs started in inconsistent modes)'

# hvmode_kernel_log <out-file> [log-file]
# Write this boot's kernel log to <out-file>: [log-file] when given, else
# dmesg, falling back to journalctl -k -b when dmesg holds no boot exception
# level line (ring buffer wrapped, dmesg restricted). Prints each command
# before it runs and the source used; sets HV_LOG_SOURCE. Returns 1 when the
# log is empty.
hvmode_kernel_log() {
    if [ -n "${2:-}" ]; then
        log_info "run: cat $2 (kernel log from --dmesg-file)"
        cat "$2" >"$1" 2>/dev/null
        HV_LOG_SOURCE="file $2"
    else
        log_info "run: dmesg (kernel log)"
        dmesg >"$1" 2>/dev/null
        HV_LOG_SOURCE=dmesg
        if ! grep -qE "$HV_BOOT_EL_ERE" "$1" 2>/dev/null && command -v journalctl >/dev/null 2>&1; then
            log_info "run: journalctl -k -b --no-pager (dmesg holds no boot exception level line)"
            if journalctl -k -b --no-pager >"$1.journal" 2>/dev/null &&
                grep -qE "$HV_BOOT_EL_ERE" "$1.journal" 2>/dev/null; then
                mv "$1.journal" "$1"
                HV_LOG_SOURCE="journalctl -k -b"
            else
                rm -f "$1.journal"
            fi
        fi
    fi
    hvkl_n=$(wc -l <"$1" 2>/dev/null | tr -d ' ')
    log_info "kernel log source: $HV_LOG_SOURCE, ${hvkl_n:-0} line(s) in $1"
    [ "${hvkl_n:-0}" -gt 0 ]
}

# hvmode_boot_el <kernel-log-file>
# Sets HV_BOOT_EL from the hyp_mode_check() line: EL2 for "CPU: All CPU(s)
# started at EL2" (the kernel owns EL2, so KVM can register /dev/kvm), EL1 for
# "... started at EL1" (the boot firmware's hypervisor keeps EL2: Gunyah, or
# QHEE on older boards), mismatch for "CPU: CPUs started in inconsistent
# modes", unknown when no such line is in the log. HV_BOOT_EL_LINE holds that
# line, HV_KVM_LINE the KVM init outcome of kvm_arm_init()
# (arch/arm64/kvm/arm.c: "... mode initialized successfully" or "HYP mode not
# available", else the first "kvm [N]:" line), HV_KVM_INIT ok, unavailable,
# other or none, and HV_BOOT_LOG_LINES the number of log lines read.
# Always returns 0.
# shellcheck disable=SC2034 # HV_* are consumed by the callers.
hvmode_boot_el() {
    HV_BOOT_LOG_LINES=$(wc -l <"$1" 2>/dev/null | tr -d ' ')
    HV_BOOT_EL_LINE=$(grep -m 1 -E "$HV_BOOT_EL_ERE" "$1" 2>/dev/null)
    case "$HV_BOOT_EL_LINE" in
        *"started at EL2"*) HV_BOOT_EL=EL2 ;;
        *"started at EL1"*) HV_BOOT_EL=EL1 ;;
        *"inconsistent modes"*) HV_BOOT_EL=mismatch ;;
        *) HV_BOOT_EL=unknown ;;
    esac
    HV_KVM_LINE=$(grep -m 1 -E 'kvm \[[0-9]+\]: .*(mode initialized|HYP mode not available)' "$1" 2>/dev/null)
    case "$HV_KVM_LINE" in
        *"mode initialized"*) HV_KVM_INIT=ok ;;
        *"HYP mode not available"*) HV_KVM_INIT=unavailable ;;
        *)
            HV_KVM_LINE=$(grep -m 1 -E 'kvm \[[0-9]+\]:' "$1" 2>/dev/null)
            if [ -n "$HV_KVM_LINE" ]; then HV_KVM_INIT=other; else HV_KVM_INIT=none; fi
            ;;
    esac
    return 0
}

# hvmode_gunyah_marker
# Sets HV_GUNYAH_MARKER to a Linux-visible proof that Gunyah keeps EL2, or
# empty: the gunyah-wdt platform device, which qcom_scm registers only when the
# SMCCC hypervisor UUID is Gunyah's (drivers/firmware/qcom/qcom_scm.c,
# qcom_scm_gunyah_wdt_init()), or a watchdog whose identity reads "Gunyah"
# (drivers/watchdog/gunyah_wdt.c). Boards whose DT has an available
# qcom,kpss-wdt or arm,sbsa-gwdt node get no such device, so an empty marker
# does not rule Gunyah out. HV_SYS_ROOT overrides /sys for fixtures.
# Returns 0 when a marker was found.
# shellcheck disable=SC2034 # HV_GUNYAH_MARKER is consumed by the callers.
hvmode_gunyah_marker() {
    hvg_sys="${HV_SYS_ROOT:-/sys}"
    HV_GUNYAH_MARKER=""
    if [ -e "$hvg_sys/bus/platform/devices/gunyah-wdt" ]; then
        HV_GUNYAH_MARKER="$hvg_sys/bus/platform/devices/gunyah-wdt exists"
        return 0
    fi
    for hvg_id in "$hvg_sys"/class/watchdog/*/identity; do
        [ -r "$hvg_id" ] || continue
        hvg_val=$(cat "$hvg_id" 2>/dev/null)
        case "$hvg_val" in
            *Gunyah*)
                HV_GUNYAH_MARKER="$hvg_id reads '$hvg_val'"
                return 0
                ;;
        esac
    done
    return 1
}

# hvmode_el1_owner
# Print the EL2 owner of an EL1 boot for messages: "gunyah (<marker>)" or
# "an unidentified firmware hypervisor (no gunyah-wdt device or Gunyah
# watchdog identity)".
hvmode_el1_owner() {
    if hvmode_gunyah_marker; then
        printf 'gunyah (%s)\n' "$HV_GUNYAH_MARKER"
    else
        printf 'an unidentified firmware hypervisor (no gunyah-wdt device or Gunyah watchdog identity)\n'
    fi
}

# hvmode_no_node_verdict <kernel-log-file> <dev-root>
# For a run that found neither <dev-root>/kvm nor <dev-root>/gunyah, decide
# from the boot exception level whether that is expected. Sets HV_VERDICT to
# FAIL (EL2 boot without /dev/kvm: KVM did not register; CPUs in inconsistent
# modes) or SKIP (EL1 boot: the boot firmware's hypervisor keeps EL2 and the
# kernel has no Gunyah VM interface; no boot-EL line), and HV_REASON to the
# message quoting the deciding lines. Prints the kvm lines of the log on FAIL.
# Always returns 0.
# shellcheck disable=SC2034 # HV_VERDICT/HV_REASON are consumed by the callers.
hvmode_no_node_verdict() {
    hvmode_boot_el "$1"
    log_info "boot exception level: $HV_BOOT_EL (${HV_BOOT_LOG_LINES:-0} kernel log line(s) read from $1): ${HV_BOOT_EL_LINE:-<no hyp_mode_check line>}; kvm init: $HV_KVM_INIT ${HV_KVM_LINE:-<no kvm [N]: line>}"
    case "$HV_BOOT_EL" in
        EL2)
            HV_VERDICT=FAIL
            HV_REASON="kernel started at EL2 ('$HV_BOOT_EL_LINE') but $2/kvm is not a char device: KVM did not register (kvm init: '${HV_KVM_LINE:-no kvm [N]: line}')"
            grep -E 'kvm \[[0-9]+\]|kvm:' "$1" 2>/dev/null | head -n 10 | while IFS= read -r hvn_line; do
                log_info "kvm log: $hvn_line"
            done
            ;;
        mismatch)
            HV_VERDICT=FAIL
            HV_REASON="CPUs started in inconsistent exception levels ('$HV_BOOT_EL_LINE'): no hypervisor mode can be used"
            ;;
        EL1)
            HV_VERDICT=SKIP
            HV_REASON="kernel started at EL1 ('$HV_BOOT_EL_LINE', kvm: '${HV_KVM_LINE:-no kvm [N]: line}'): EL2 is kept by $(hvmode_el1_owner), so KVM cannot register $2/kvm, and kernel $(uname -r 2>/dev/null) provides no Gunyah VM interface ($2/gunyah)"
            ;;
        *)
            HV_VERDICT=SKIP
            HV_REASON="neither $2/kvm nor $2/gunyah is a char device and the kernel log (${HV_BOOT_LOG_LINES:-0} line(s)) has no 'CPU: All CPU(s) started at EL' line to tell the boot exception level"
            ;;
    esac
    return 0
}
