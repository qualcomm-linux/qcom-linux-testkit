#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034
# Helpers for the PCIe endpoint rebind suites: endpoint discovery with
# protection of the root file system and the default network link, identity
# and link snapshots, driver unbind/bind, remove + rescan cycles and a bounded
# PCIe/SMMU/oops kernel log check. Source after functestlib.sh.
#
# Test hooks (host fixtures only): PCIRB_SYSFS (default /sys), PCIRB_PROC
# (default /proc).

PCIRB_SYSFS="${PCIRB_SYSFS:-/sys}"
PCIRB_PROC="${PCIRB_PROC:-/proc}"
# Specific PCIe/AER/SMMU lines are faults system-wide. Generic oops blocks
# count only when the block names a PCI related module or function (FF01).
PCIRB_FAULT_REGEX='AER:|PCIe Bus Error|pcieport.*(error|fatal)|arm-smmu.*([Ff]ault|Unhandled)|Unhandled context fault|iommu.*fault'
PCIRB_OOPS_MODULE_REGEX='pci|pcie|aer|smmu|iommu'
PCIRB_DRV_SEEN=""
PCIRB_T0=""
PCIRB_REASON=""
PCIRB_LAST_CS=0
PCIRB_ELIGIBLE=""
PCIRB_SKIPPED=""
PCIRB_DMESG_FILE=""
PCIRB_TOUCHED=""

# pcirb_rd <file>: print a trimmed sysfs attribute, empty when unreadable.
pcirb_rd() {
    [ -r "$1" ] || return 0
    tr -d '\000' <"$1" 2>/dev/null | head -n 1
}

# pcirb_now_cs: uptime in centiseconds (no %N dependency in BusyBox date).
pcirb_now_cs() {
    awk '{printf "%d\n", $1 * 100}' /proc/uptime 2>/dev/null
}

# pcirb_pause: short bounded poll interval.
pcirb_pause() {
    sleep 0.1 2>/dev/null || sleep 1
}

# pcirb_dev <bdf>: sysfs directory of a function.
pcirb_dev() {
    printf '%s/bus/pci/devices/%s\n' "$PCIRB_SYSFS" "$1"
}

# pcirb_snapshot <bdf>: one-line identity/link/driver record.
pcirb_snapshot() {
    psd=$(pcirb_dev "$1")
    [ -d "$psd" ] || return 1
    psdrv=""
    if [ -L "$psd/driver" ]; then
        psdrv=$(basename "$(readlink "$psd/driver")")
    fi
    printf 'ven=%s dev=%s cls=%s spd=%s wid=%s drv=%s\n' \
        "$(pcirb_rd "$psd/vendor")" "$(pcirb_rd "$psd/device")" \
        "$(pcirb_rd "$psd/class")" \
        "$(pcirb_rd "$psd/current_link_speed" | tr ' ' '_')" \
        "$(pcirb_rd "$psd/current_link_width")" "$psdrv"
}

# pcirb_field <snapshot> <key>: value of a key in a snapshot line.
pcirb_field() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1
}

# pcirb_num <value>: leading number of a link speed or width, 0 when absent.
pcirb_num() {
    pnv=$(printf '%s\n' "$1" | sed -n 's/^\([0-9][0-9]*\(\.[0-9][0-9]*\)\{0,1\}\).*/\1/p')
    printf '%s\n' "${pnv:-0}"
}

# pcirb_compare <baseline> <current>: 0 when identity, driver and link match
# or exceed the baseline. Sets PCIRB_REASON otherwise. Link speed and width
# are compared as "not lower than baseline", never as exact readback.
pcirb_compare() {
    pcb="$1"
    pcc="$2"
    PCIRB_REASON=""
    for pck in ven dev cls; do
        if [ "$(pcirb_field "$pcb" "$pck")" != "$(pcirb_field "$pcc" "$pck")" ]; then
            PCIRB_REASON="$pck changed: before '$(pcirb_field "$pcb" "$pck")' after '$(pcirb_field "$pcc" "$pck")'"
            return 1
        fi
    done
    pcbd=$(pcirb_field "$pcb" drv)
    if [ -n "$pcbd" ] && [ "$(pcirb_field "$pcc" drv)" != "$pcbd" ]; then
        PCIRB_REASON="driver not rebound: before '$pcbd' after '$(pcirb_field "$pcc" drv)'"
        return 1
    fi
    pcbs=$(pcirb_num "$(pcirb_field "$pcb" spd)")
    pccs=$(pcirb_num "$(pcirb_field "$pcc" spd)")
    if ! awk -v a="$pccs" -v b="$pcbs" 'BEGIN { exit !(a + 0 >= b + 0) }'; then
        PCIRB_REASON="link speed degraded: before '$(pcirb_field "$pcb" spd)' after '$(pcirb_field "$pcc" spd)'"
        return 1
    fi
    pcbw=$(pcirb_num "$(pcirb_field "$pcb" wid)")
    pccw=$(pcirb_num "$(pcirb_field "$pcc" wid)")
    if ! awk -v a="$pccw" -v b="$pcbw" 'BEGIN { exit !(a + 0 >= b + 0) }'; then
        PCIRB_REASON="link width degraded: before x$pcbw after x$pccw"
        return 1
    fi
    return 0
}

# pcirb_wait_gone <bdf> <seconds>
pcirb_wait_gone() {
    pwg_end=$(( $(pcirb_now_cs) + $2 * 100 ))
    while [ -d "$(pcirb_dev "$1")" ]; do
        if [ "$(pcirb_now_cs)" -ge "$pwg_end" ]; then
            return 1
        fi
        pcirb_pause
    done
    return 0
}

# pcirb_wait_match <bdf> <baseline> <seconds>: poll until the function is
# back and pcirb_compare holds. Leaves the last snapshot in PCIRB_SNAP and
# the elapsed centiseconds in PCIRB_LAST_CS. PCIRB_T0 (centiseconds), set
# before the triggering rescan or bind write, is the start of the measurement
# because those writes complete the enumeration or probe synchronously.
pcirb_wait_match() {
    pwm_start=${PCIRB_T0:-$(pcirb_now_cs)}
    PCIRB_T0=""
    pwm_end=$((pwm_start + $3 * 100))
    PCIRB_SNAP=""
    PCIRB_REASON="function $1 not re-enumerated within $3 s"
    while :; do
        if PCIRB_SNAP=$(pcirb_snapshot "$1"); then
            if pcirb_compare "$2" "$PCIRB_SNAP"; then
                PCIRB_LAST_CS=$(( $(pcirb_now_cs) - pwm_start ))
                return 0
            fi
        else
            PCIRB_REASON="function $1 not re-enumerated within $3 s"
        fi
        if [ "$(pcirb_now_cs)" -ge "$pwm_end" ]; then
            PCIRB_LAST_CS=$(( $(pcirb_now_cs) - pwm_start ))
            return 1
        fi
        pcirb_pause
    done
}

# pcirb_write <value> <file>: write and print the errno text on failure.
pcirb_write() {
    pw_err=$( { printf '%s\n' "$1" >"$2"; } 2>&1 ) || {
        PCIRB_REASON="write '$1' to $2 failed: $pw_err"
        return 1
    }
    return 0
}

# pcirb_touch <bdf> <baseline>: remember a function for pcirb_restore.
pcirb_touch() {
    pt_drv=$(pcirb_field "$2" drv)
    PCIRB_TOUCHED="$PCIRB_TOUCHED $1|$pt_drv"
    if [ -n "$pt_drv" ]; then
        PCIRB_DRV_SEEN="$PCIRB_DRV_SEEN|$pt_drv"
    fi
    PCIRB_DRV_SEEN="$PCIRB_DRV_SEEN|$1"
}

# pcirb_restore: rescan so removed functions come back and rebind drivers
# left unbound. Safe when nothing was touched. Returns 1 when a touched
# function is still absent.
pcirb_restore() {
    [ -n "$PCIRB_TOUCHED" ] || return 0
    pcirb_write 1 "$PCIRB_SYSFS/bus/pci/rescan" || true
    pr_rc=0
    for pr_item in $PCIRB_TOUCHED; do
        pr_bdf=${pr_item%%|*}
        pr_drv=${pr_item#*|}
        pr_end=$(( $(pcirb_now_cs) + 1000 ))
        while [ ! -d "$(pcirb_dev "$pr_bdf")" ] && [ "$(pcirb_now_cs)" -lt "$pr_end" ]; do
            pcirb_pause
        done
        if [ ! -d "$(pcirb_dev "$pr_bdf")" ]; then
            log_warn "cleanup: $pr_bdf is still absent after rescan"
            pr_rc=1
            continue
        fi
        if [ -n "$pr_drv" ] && [ ! -L "$(pcirb_dev "$pr_bdf")/driver" ] &&
           [ -d "$PCIRB_SYSFS/bus/pci/drivers/$pr_drv" ]; then
            pcirb_write "$pr_bdf" "$PCIRB_SYSFS/bus/pci/drivers/$pr_drv/bind" || true
        fi
    done
    PCIRB_TOUCHED=""
    return "$pr_rc"
}

# pcirb_rebind <bdf> <baseline> <seconds>: driver unbind then bind.
# Returns 0 ok, 1 failure (PCIRB_REASON), 2 when the driver offers no unbind.
pcirb_rebind() {
    prb_dev=$(pcirb_dev "$1")
    prb_drv=$(pcirb_field "$2" drv)
    prb_dir="$PCIRB_SYSFS/bus/pci/drivers/$prb_drv"
    if [ -z "$prb_drv" ] || [ ! -L "$prb_dev/driver" ]; then
        PCIRB_REASON="no driver bound to $1"
        return 2
    fi
    if [ ! -w "$prb_dir/unbind" ]; then
        PCIRB_REASON="driver $prb_drv offers no unbind attribute"
        return 2
    fi
    pcirb_touch "$1" "$2"
    pcirb_write "$1" "$prb_dir/unbind" || return 1
    pr_end=$(( $(pcirb_now_cs) + $3 * 100 ))
    while [ -L "$prb_dev/driver" ]; do
        if [ "$(pcirb_now_cs)" -ge "$pr_end" ]; then
            PCIRB_REASON="driver link of $1 still present after unbind"
            return 1
        fi
        pcirb_pause
    done
    if [ ! -d "$prb_dev" ]; then
        PCIRB_REASON="$1 vanished after driver unbind"
        return 1
    fi
    PCIRB_T0=$(pcirb_now_cs)
    if ! pcirb_write "$1" "$prb_dir/bind"; then
        PCIRB_T0=""
        return 1
    fi
    pcirb_wait_match "$1" "$2" "$3" || return 1
    return 0
}

# pcirb_remove_rescan <bdf> <baseline> <seconds>
pcirb_remove_rescan() {
    pcirb_touch "$1" "$2"
    pcirb_write 1 "$(pcirb_dev "$1")/remove" || return 1
    if ! pcirb_wait_gone "$1" "$3"; then
        PCIRB_REASON="$1 still present $3 s after remove"
        return 1
    fi
    PCIRB_T0=$(pcirb_now_cs)
    if ! pcirb_write 1 "$PCIRB_SYSFS/bus/pci/rescan"; then
        PCIRB_T0=""
        return 1
    fi
    pcirb_wait_match "$1" "$2" "$3" || return 1
    return 0
}

# pcirb_busy_paths: print real paths that must not be disturbed: the block
# device behind "/" and the default-route network device. Sets PCIRB_ROOT_UNKNOWN=1
# when the root device cannot be traced to a block device.
pcirb_busy_paths() {
    PCIRB_ROOT_UNKNOWN=0
    pbp_src=$(awk '$5 == "/" { for (i = 6; i <= NF; i++) if ($i == "-") s = $(i + 2) } END { print s }' "$PCIRB_PROC/self/mountinfo" 2>/dev/null)
    case "$pbp_src" in
        /dev/dm-*|/dev/mapper/*|/dev/loop*|/dev/root|"")
            pbp_cmd=$(sed -n 's/.*[ ^]root=\([^ ]*\).*/\1/p' "$PCIRB_PROC/cmdline" 2>/dev/null | head -n 1)
            case "$pbp_cmd" in
                /dev/mmcblk*|/dev/nvme*|/dev/sd*|/dev/vd*) pbp_src="$pbp_cmd" ;;
                *) pbp_src="" ;;
            esac
            ;;
    esac
    case "$pbp_src" in
        /dev/*)
            pbp_blk="$PCIRB_SYSFS/class/block/${pbp_src#/dev/}"
            if [ -e "$pbp_blk" ]; then
                readlink -f "$pbp_blk"
            else
                PCIRB_ROOT_UNKNOWN=1
            fi
            ;;
        *) PCIRB_ROOT_UNKNOWN=1 ;;
    esac
    pbp_if=$(awk '$2 == "00000000" { print $1; exit }' "$PCIRB_PROC/net/route" 2>/dev/null)
    if [ -n "$pbp_if" ] && [ -e "$PCIRB_SYSFS/class/net/$pbp_if/device" ]; then
        readlink -f "$PCIRB_SYSFS/class/net/$pbp_if/device"
    fi
}

# pcirb_discover: fill PCIRB_ELIGIBLE (space separated BDFs) and
# PCIRB_SKIPPED (bdf:reason). Honors PCIRB_BDFS (allow list), PCIRB_EXCLUDE
# and PCIRB_ALLOW_STORAGE=1 (storage functions when the root device cannot
# be traced). Endpoints are non-bridge functions (class 0x06xxxx excluded).
pcirb_discover() {
    PCIRB_ELIGIBLE=""
    PCIRB_SKIPPED=""
    pd_tmp="${TMPDIR:-/tmp}/pcirb_busy.$$"
    pcirb_busy_paths >"$pd_tmp"
    pd_busy=$(cat "$pd_tmp")
    rm -f "$pd_tmp"
    for pd_d in "$PCIRB_SYSFS"/bus/pci/devices/*; do
        [ -e "$pd_d" ] || continue
        pd_bdf=$(basename "$pd_d")
        pd_cls=$(pcirb_rd "$pd_d/class")
        case "$pd_cls" in
            0x06*) continue ;;
        esac
        if [ -n "${PCIRB_BDFS:-}" ]; then
            case " $PCIRB_BDFS " in
                *" $pd_bdf "*) ;;
                *) continue ;;
            esac
        fi
        case " ${PCIRB_EXCLUDE:-} " in
            *" $pd_bdf "*)
                PCIRB_SKIPPED="$PCIRB_SKIPPED $pd_bdf:excluded_by_option"
                continue
                ;;
        esac
        pd_hit=0
        for pd_p in $pd_busy; do
            case "$pd_p" in
                *"/$pd_bdf"|*"/$pd_bdf/"*) pd_hit=1 ;;
            esac
        done
        if [ "$pd_hit" = 1 ]; then
            PCIRB_SKIPPED="$PCIRB_SKIPPED $pd_bdf:carries_rootfs_or_default_network_link"
            continue
        fi
        case "$pd_cls" in
            0x01*)
                if [ "$PCIRB_ROOT_UNKNOWN" = 1 ] && [ "${PCIRB_ALLOW_STORAGE:-0}" != 1 ]; then
                    PCIRB_SKIPPED="$PCIRB_SKIPPED $pd_bdf:storage_with_untraceable_rootfs"
                    continue
                fi
                ;;
        esac
        PCIRB_ELIGIBLE="$PCIRB_ELIGIBLE $pd_bdf"
    done
    PCIRB_ELIGIBLE=${PCIRB_ELIGIBLE# }
    PCIRB_SKIPPED=${PCIRB_SKIPPED# }
}

# pcirb_log_tree <outfile>: record the PCI tree (lspci -tv, else sysfs list).
pcirb_log_tree() {
    {
        if command -v lspci >/dev/null 2>&1; then
            lspci -tv 2>&1
            lspci -nn 2>&1
        else
            for plt_d in "$PCIRB_SYSFS"/bus/pci/devices/*; do
                [ -e "$plt_d" ] || continue
                printf '%s %s:%s class %s\n' "$(basename "$plt_d")" \
                    "$(pcirb_rd "$plt_d/vendor")" "$(pcirb_rd "$plt_d/device")" \
                    "$(pcirb_rd "$plt_d/class")"
            done
        fi
    } >"$1" 2>&1
    head -n 40 "$1" | while IFS= read -r plt_l; do
        log_info "tree: $plt_l"
    done
}

# pcirb_controller_report: report whether each qcom PCIe controller driver
# offers unbind. Prints "ctrl <name> unbind=offered|unsupported" lines and
# never exercises a controller unbind (it would take the root complex down).
pcirb_controller_report() {
    pcr_n=0
    for pcr_drv in "$PCIRB_SYSFS"/bus/platform/drivers/qcom-pcie* \
                   "$PCIRB_SYSFS"/bus/platform/drivers/pcie-qcom*; do
        [ -d "$pcr_drv" ] || continue
        pcr_n=$((pcr_n + 1))
        if [ -e "$pcr_drv/unbind" ]; then
            pcr_st=offered
        else
            pcr_st=unsupported
        fi
        pcr_inst=""
        for pcr_l in "$pcr_drv"/*; do
            [ -L "$pcr_l" ] || continue
            case "$(basename "$pcr_l")" in
                module) continue ;;
            esac
            pcr_inst="$pcr_inst $(basename "$pcr_l")"
        done
        log_info "controller driver $(basename "$pcr_drv") unbind=$pcr_st instances:${pcr_inst:- none}"
    done
    PCIRB_CTRL_COUNT=$pcr_n
}

# pcirb_dmesg_mark: keep the kernel log as it is now. New lines are the ones
# absent from this copy, which stays correct when the ring buffer wraps.
pcirb_dmesg_mark() {
    PCIRB_DMESG_OK=0
    PCIRB_DMESG_FILE="${TMPDIR:-/tmp}/pcirb_dmesg_mark.$$"
    if dmesg >"$PCIRB_DMESG_FILE" 2>/dev/null; then
        PCIRB_DMESG_OK=1
    fi
}

# pcirb_dmesg_new <outfile>: write PCIe, SMMU and oops lines logged since
# the mark. Returns 0 when there are none, 1 when there are, 2 when the
# kernel log is unreadable.
pcirb_dmesg_new() {
    [ "${PCIRB_DMESG_OK:-0}" = 1 ] || return 2
    pdn_now="${PCIRB_DMESG_FILE}.now"
    dmesg >"$pdn_now" 2>/dev/null || return 2
    awk 'NR == FNR { seen[$0] = 1; next } !($0 in seen)' "$PCIRB_DMESG_FILE" "$pdn_now" >"${pdn_now}.new"
    grep -E "$PCIRB_FAULT_REGEX" "${pdn_now}.new" >"$1" 2>/dev/null
    pdn_mod="$PCIRB_OOPS_MODULE_REGEX$PCIRB_DRV_SEEN"
    kernel_log_filter_faults "${pdn_now}.new" "$pdn_mod" >>"$1" 2>/dev/null || true
    rm -f "$pdn_now" "${pdn_now}.new"
    if [ -s "$1" ]; then
        return 1
    fi
    return 0
}

# pcirb_kernel_check <label> <outdir>: record PASS/FAIL/SKIP for new faults.
pcirb_kernel_check() {
    pdn_f="$2/dmesg_new_$1.log"
    pcirb_dmesg_new "$pdn_f"
    case $? in
        0) test_result_record PASS "$1: no new AER, SMMU fault or oops in the kernel log" ;;
        1)
            head -n 20 "$pdn_f" | while IFS= read -r pdn_l; do
                log_fail "kernel: $pdn_l"
            done
            test_result_record FAIL "$1: new PCIe/SMMU/oops lines in the kernel log ($(wc -l <"$pdn_f" | tr -d ' ') lines, see $pdn_f)"
            ;;
        *) test_result_record SKIP "$1: kernel log unreadable (dmesg access), fault check not run" ;;
    esac
}

# pcirb_prepare <outdir>: shared start: root, PCI bus, endpoint discovery.
# Finishes with SKIP when no endpoint is safe. Prints the selection.
pcirb_prepare() {
    mkdir -p "$1" || test_result_finish FAIL "cannot create evidence directory $1"
    if [ ! -d "$PCIRB_SYSFS/bus/pci/devices" ]; then
        test_result_finish SKIP "no PCI bus in sysfs ($PCIRB_SYSFS/bus/pci/devices missing)"
    fi
    if [ "$(id -u)" != 0 ] && [ "$PCIRB_SYSFS" = /sys ]; then
        test_result_finish SKIP "root is required to write PCI sysfs attributes"
    fi
    pcirb_log_tree "$1/pci_tree.txt"
    pcirb_controller_report
    pcirb_discover
    log_info "eligible endpoints: ${PCIRB_ELIGIBLE:-none}"
    log_info "protected or excluded: ${PCIRB_SKIPPED:-none}"
    if [ -z "$PCIRB_ELIGIBLE" ]; then
        test_result_finish SKIP "no PCIe endpoint that is safe to unbind (protected: ${PCIRB_SKIPPED:-none})"
    fi
    for pp_bdf in $PCIRB_ELIGIBLE; do
        pp_snap=$(pcirb_snapshot "$pp_bdf")
        printf '%s\n' "$pp_snap" >"$1/baseline_$pp_bdf.txt"
        log_info "baseline $pp_bdf: $pp_snap"
    done
}

# pcirb_is_uint <value>
pcirb_is_uint() {
    case "$1" in
        ""|*[!0-9]*) return 1 ;;
    esac
    return 0
}
