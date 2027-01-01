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

# hvmode_boot_el <kernel-log-file>
# Sets HV_BOOT_EL from the arm64 boot line of hyp_mode_check()
# (arch/arm64/kernel/smp.c): EL2 for "CPU: All CPU(s) started at EL2" (the
# kernel owns EL2, so KVM can register /dev/kvm), EL1 for "... started at EL1"
# (a resident hypervisor, Gunyah on Qualcomm boards, owns EL2), mismatch for
# "CPU: CPUs started in inconsistent modes", unknown when no such line is in
# the log (ring buffer wrapped, log unreadable). HV_BOOT_EL_LINE holds the
# deciding line and HV_BOOT_LOG_LINES the number of log lines read.
# Always returns 0.
# shellcheck disable=SC2034 # HV_BOOT_* are consumed by the callers.
hvmode_boot_el() {
    HV_BOOT_LOG_LINES=$(wc -l <"$1" 2>/dev/null | tr -d ' ')
    HV_BOOT_EL_LINE=$(grep -m 1 -E 'CPU: (All CPU\(s\) started at EL[12]|CPUs started in inconsistent modes)' "$1" 2>/dev/null)
    case "$HV_BOOT_EL_LINE" in
        *"started at EL2"*) HV_BOOT_EL=EL2 ;;
        *"started at EL1"*) HV_BOOT_EL=EL1 ;;
        *"inconsistent modes"*) HV_BOOT_EL=mismatch ;;
        *) HV_BOOT_EL=unknown ;;
    esac
    return 0
}

# hvmode_no_node_verdict <kernel-log-file> <dev-root>
# For a run that found neither <dev-root>/kvm nor <dev-root>/gunyah, decide
# from the boot exception level whether that is expected. Sets HV_VERDICT to
# FAIL (EL2 boot without /dev/kvm: KVM did not register; CPUs in inconsistent
# modes) or SKIP (EL1 boot: the resident hypervisor owns EL2 and this kernel
# has no Gunyah VM-manager node; no boot-EL line), and HV_REASON to the
# message naming the deciding line. Prints the kvm lines of the log on FAIL.
# Always returns 0.
# shellcheck disable=SC2034 # HV_VERDICT/HV_REASON are consumed by the callers.
hvmode_no_node_verdict() {
    hvmode_boot_el "$1"
    log_info "boot exception level: $HV_BOOT_EL (${HV_BOOT_LOG_LINES:-0} kernel log line(s) read from $1): ${HV_BOOT_EL_LINE:-<no hyp_mode_check line>}"
    case "$HV_BOOT_EL" in
        EL2)
            HV_VERDICT=FAIL
            HV_REASON="kernel started at EL2 ('$HV_BOOT_EL_LINE') but $2/kvm is not a char device: KVM did not register"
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
            HV_REASON="kernel started at EL1 ('$HV_BOOT_EL_LINE'): the resident hypervisor owns EL2, so KVM cannot register $2/kvm, and this kernel exposes no Gunyah VM-manager node $2/gunyah"
            ;;
        *)
            HV_VERDICT=SKIP
            HV_REASON="neither $2/kvm nor $2/gunyah is a char device and the kernel log (${HV_BOOT_LOG_LINES:-0} line(s)) has no 'CPU: All CPU(s) started at EL' line to tell the boot exception level"
            ;;
    esac
    return 0
}
