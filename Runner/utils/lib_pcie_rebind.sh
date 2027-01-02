#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034
# Helpers for the PCIe endpoint rebind suites: endpoint discovery that
# protects the devices behind mounted file systems, swap and the
# default-route network link, identity and link snapshots, driver
# unbind/bind, remove + rescan cycles and a bounded PCIe/SMMU/oops kernel
# log check. Source after functestlib.sh.
#
# Test hooks (host fixtures only): PCIRB_SYSFS (default /sys), PCIRB_PROC
# (default /proc).

PCIRB_SYSFS="${PCIRB_SYSFS:-/sys}"
PCIRB_PROC="${PCIRB_PROC:-/proc}"
# SMMU/IOMMU faults are faults system-wide. AER and PCIe bus error lines count
# only when they name a touched function or its upstream port (PCIRB_SCOPE),
# so a correctable error of an unrelated endpoint is not counted. Generic
# oops blocks count only when the block names a PCI related module or
# function.
PCIRB_FAULT_REGEX='arm-smmu.*([Ff]ault|Unhandled)|Unhandled context fault|iommu.*fault'
PCIRB_AER_REGEX='AER:|PCIe Bus Error|pcieport.*(error|fatal)'
PCIRB_SCOPE=""
PCIRB_OOPS_MODULE_REGEX='pci|pcie|aer|smmu|iommu'
# Fault block headers, for listing the blocks not attributed to PCI.
PCIRB_OOPS_HEADER_REGEX='BUG:|WARNING:|Oops|Internal error:|Kernel panic|kernel BUG at|Unable to handle|Unhandled fault|invalid opcode:'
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
    # Scope of AER lines: the function and its upstream port, found while the
    # function is still present.
    PCIRB_SCOPE="$PCIRB_SCOPE $1"
    pt_real=$(readlink -f "$(pcirb_dev "$1")" 2>/dev/null)
    if [ -n "$pt_real" ]; then
        pt_up=$(basename "$(dirname "$pt_real")")
        case "$pt_up" in
            [0-9a-fA-F]*:*:*.*) PCIRB_SCOPE="$PCIRB_SCOPE $pt_up" ;;
        esac
    fi
}

# pcirb_cleanup_run: restore touched functions and drop the dmesg copy.
# Returns 1 when pcirb_restore failed, so the result finalizer reports FAIL.
pcirb_cleanup_run() {
    pcr_rc=0
    pcirb_restore || pcr_rc=1
    rm -f "${PCIRB_DMESG_FILE:-}"
    return "$pcr_rc"
}

# pcirb_restore: rescan so removed functions come back and rebind drivers
# left unbound. Safe when nothing was touched. Returns 1 when a touched
# function is still absent.
pcirb_restore() {
    [ -n "$PCIRB_TOUCHED" ] || return 0
    pcirb_write 1 "$PCIRB_SYSFS/bus/pci/rescan" || true
    pr_rc=0
    pr_left=""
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
            pr_left="$pr_left $pr_item"
            continue
        fi
        if [ -n "$pr_drv" ] && [ ! -L "$(pcirb_dev "$pr_bdf")/driver" ] &&
           [ -d "$PCIRB_SYSFS/bus/pci/drivers/$pr_drv" ]; then
            pcirb_write "$pr_bdf" "$PCIRB_SYSFS/bus/pci/drivers/$pr_drv/bind" || true
        fi
    done
    # Functions still absent stay listed so the final cleanup retries them and
    # reports the failure instead of losing it after a mid-run restore.
    PCIRB_TOUCHED="${pr_left# }"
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

# pcirb_busy_add <reason> <sysfs path>: record one path that must not be
# disturbed in PCIRB_BUSY ("<reason> <path>" lines).
pcirb_busy_add() {
    [ -n "$2" ] || return 0
    PCIRB_BUSY="${PCIRB_BUSY}$1 $2
"
}

# pcirb_blk_paths <reason> <device node> [major:minor]: record the sysfs
# device of a block node and, for device-mapper, md and other stacked
# devices, of every disk under its slaves/ directory. The node is found
# through /sys/dev/block/<major:minor> when given, else through its name
# after resolving /dev symlinks (/dev/disk/by-*); /dev/mapper/<name> is
# also matched through dm/name. Returns 0 when at least one block device
# was found in sysfs.
pcirb_blk_paths() {
    pbk_node="$2"
    if [ -n "${3:-}" ] && [ -e "$PCIRB_SYSFS/dev/block/$3" ]; then
        pbk_node="/dev/$(basename "$(readlink -f "$PCIRB_SYSFS/dev/block/$3")")"
    elif [ -L "$pbk_node" ]; then
        pbk_r=$(readlink -f "$pbk_node" 2>/dev/null)
        case "$pbk_r" in
            /dev/*) pbk_node="$pbk_r" ;;
        esac
    fi
    set -- "$1" "$pbk_node"
    pbk_todo=${2#/dev/}
    case "$2" in
        /dev/mapper/*)
            pbk_todo=""
            for pbk_dm in "$PCIRB_SYSFS"/class/block/dm-*; do
                [ -e "$pbk_dm/dm/name" ] || continue
                if [ "$(pcirb_rd "$pbk_dm/dm/name")" = "${2#/dev/mapper/}" ]; then
                    pbk_todo=${pbk_dm##*/}
                fi
            done
            ;;
    esac
    pbk_found=1
    pbk_n=0
    # Worklist instead of recursion: the pbk_ variables are global.
    while [ -n "$pbk_todo" ] && [ "$pbk_n" -lt 32 ]; do
        pbk_name=${pbk_todo%% *}
        pbk_todo=${pbk_todo#"$pbk_name"}
        pbk_todo=${pbk_todo# }
        pbk_n=$((pbk_n + 1))
        pbk_blk="$PCIRB_SYSFS/class/block/$pbk_name"
        [ -e "$pbk_blk" ] || continue
        pcirb_busy_add "$1" "$(readlink -f "$pbk_blk")"
        pbk_found=0
        for pbk_s in "$pbk_blk"/slaves/*; do
            [ -e "$pbk_s" ] || continue
            pbk_todo="$pbk_todo ${pbk_s##*/}"
        done
        pbk_todo=${pbk_todo# }
    done
    return "$pbk_found"
}

# pcirb_net_paths <reason> <interface>: record the device behind a network
# interface, following lower_* and brif/* links of bridges, bonds and VLANs
# down to the interfaces that have a device link.
pcirb_net_paths() {
    pnp_todo="$2"
    pnp_n=0
    while [ -n "$pnp_todo" ] && [ "$pnp_n" -lt 32 ]; do
        pnp_if=${pnp_todo%% *}
        pnp_todo=${pnp_todo#"$pnp_if"}
        pnp_todo=${pnp_todo# }
        pnp_n=$((pnp_n + 1))
        pnp_dir="$PCIRB_SYSFS/class/net/$pnp_if"
        if [ -e "$pnp_dir/device" ]; then
            pcirb_busy_add "$1" "$(readlink -f "$pnp_dir/device")"
        fi
        for pnp_l in "$pnp_dir"/lower_* "$pnp_dir"/brif/*; do
            [ -e "$pnp_l" ] || continue
            case "$pnp_l" in
                */lower_*) pnp_todo="$pnp_todo ${pnp_l##*/lower_}" ;;
                *) pnp_todo="$pnp_todo ${pnp_l##*/}" ;;
            esac
        done
        pnp_todo=${pnp_todo# }
    done
    return 0
}

# pcirb_netfs_paths <reason> <mount source>: protect the interface that
# reaches the server of a network file system (NFS host:/path or
# [v6addr]:/path, CIFS //host/share), found with ip route get and cached per
# server. When it cannot be resolved, PCIRB_NETFS_UNRESOLVED keeps the first
# such reason, PCIRB_NETFS_UNRESOLVED_N counts them and pcirb_discover holds
# back every network-class endpoint. At most 5 mounts are logged.
pcirb_netfs_paths() {
    pnf_host="$2"
    case "$pnf_host" in
        //*) pnf_host=${pnf_host#//}; pnf_host=${pnf_host%%/*} ;;
        \[*\]*) pnf_host=${pnf_host#\[}; pnf_host=${pnf_host%%\]*} ;;
        *:*) pnf_host=${pnf_host%%:*} ;;
    esac
    PCIRB_NETFS_N=$((${PCIRB_NETFS_N:-0} + 1))
    case " ${PCIRB_NETFS_HOSTS:-} " in
        *" $pnf_host="*)
            pnf_if=${PCIRB_NETFS_HOSTS#*" $pnf_host="}
            pnf_if=${pnf_if%% *}
            ;;
        *)
            pnf_if=""
            if [ "$PCIRB_SYSFS" = /sys ] && [ -n "$pnf_host" ] && command -v ip >/dev/null 2>&1; then
                pnf_addr="$pnf_host"
                case "$pnf_addr" in
                    *[!0-9a-fA-F.:]*)
                        pnf_addr=""
                        if command -v getent >/dev/null 2>&1; then
                            pnf_addr=$(getent hosts "$pnf_host" 2>/dev/null | awk '{ print $1; exit }')
                        fi
                        ;;
                esac
                if [ -n "$pnf_addr" ]; then
                    pnf_if=$(ip route get "$pnf_addr" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1)
                fi
            fi
            [ "$pnf_if" != lo ] || pnf_if=""
            PCIRB_NETFS_HOSTS="${PCIRB_NETFS_HOSTS:-} $pnf_host=${pnf_if:--}"
            if [ -n "$pnf_if" ]; then
                pcirb_net_paths "$1" "$pnf_if"
            fi
            ;;
    esac
    [ "$pnf_if" != - ] || pnf_if=""
    if [ -n "$pnf_if" ]; then
        [ "$PCIRB_NETFS_N" -gt 5 ] || log_info "network file system $2 reaches its server through $pnf_if"
    else
        [ "$PCIRB_NETFS_N" -gt 5 ] || log_info "network file system $2: server interface not resolved, every network endpoint is held back"
        PCIRB_NETFS_UNRESOLVED_N=$((${PCIRB_NETFS_UNRESOLVED_N:-0} + 1))
        [ -n "${PCIRB_NETFS_UNRESOLVED:-}" ] || PCIRB_NETFS_UNRESOLVED="$1"
    fi
    return 0
}

# pcirb_busy_paths: fill PCIRB_BUSY with the real sysfs paths that must not
# be disturbed, one "<reason> <path>" line each: the block devices behind
# "/" (rootfs), behind every other mounted filesystem
# (mounted_filesystem:<mount point>) and behind active swap (swap), the
# interface that reaches a network file system server
# (network_filesystem:<mount point>, see pcirb_netfs_paths), and the
# devices behind every IPv4 and IPv6 default-route interface
# (default_route:<interface>). Sets PCIRB_ROOT_UNKNOWN=1 when the root
# device cannot be traced to a block device.
pcirb_busy_paths() {
    PCIRB_ROOT_UNKNOWN=0
    PCIRB_BUSY=""
    PCIRB_NETFS_UNRESOLVED=""
    PCIRB_NETFS_UNRESOLVED_N=0
    PCIRB_NETFS_N=0
    PCIRB_NETFS_HOSTS=""
    # "<mount point> <source> <major:minor> <fstype>" per mount.
    pbp_mounts=$(awk '{ for (i = 6; i <= NF; i++) if ($i == "-") { print $5, $(i + 2), $3, $(i + 1); break } }' "$PCIRB_PROC/self/mountinfo" 2>/dev/null)
    pbp_src=$(printf '%s\n' "$pbp_mounts" | awk '$1 == "/" { s = $2; d = $3 } END { print s, d }')
    pbp_devno=${pbp_src#* }
    pbp_src=${pbp_src%% *}
    pbp_root_ok=0
    case "$pbp_src" in
        /dev/loop*|"") ;;
        /dev/*)
            if pcirb_blk_paths rootfs "$pbp_src" "$pbp_devno"; then
                pbp_root_ok=1
            fi
            ;;
    esac
    if [ "$pbp_root_ok" = 0 ]; then
        pbp_cmd=$(sed -n 's/.*[ ^]root=\([^ ]*\).*/\1/p' "$PCIRB_PROC/cmdline" 2>/dev/null | head -n 1)
        case "$pbp_cmd" in
            /dev/mmcblk*|/dev/nvme*|/dev/sd*|/dev/vd*|/dev/dm-*|/dev/mapper/*)
                if pcirb_blk_paths rootfs "$pbp_cmd"; then
                    pbp_root_ok=1
                fi
                ;;
        esac
    fi
    if [ "$pbp_root_ok" = 0 ]; then
        PCIRB_ROOT_UNKNOWN=1
    fi
    while read -r pbp_mp pbp_dev pbp_no pbp_fs; do
        case "$pbp_fs" in
            nfs|nfs4|cifs|smb3|smbfs)
                pcirb_netfs_paths "network_filesystem:$pbp_mp" "$pbp_dev"
                continue
                ;;
        esac
        [ "$pbp_mp" = / ] && continue
        case "$pbp_dev" in
            /dev/*) pcirb_blk_paths "mounted_filesystem:$pbp_mp" "$pbp_dev" "$pbp_no" || true ;;
        esac
    done <<EOF
$pbp_mounts
EOF
    pbp_swaps=$(awk 'NR > 1 { print $1 }' "$PCIRB_PROC/swaps" 2>/dev/null)
    while read -r pbp_sw; do
        case "$pbp_sw" in
            /dev/*) pcirb_blk_paths swap "$pbp_sw" || true ;;
        esac
    done <<EOF
$pbp_swaps
EOF
    pbp_ifs=$(
        awk 'NR > 1 && $2 == "00000000" { print $1 }' "$PCIRB_PROC/net/route" 2>/dev/null
        awk '$1 == "00000000000000000000000000000000" && $2 == "00" && $10 != "lo" { print $10 }' "$PCIRB_PROC/net/ipv6_route" 2>/dev/null
    )
    if [ "$PCIRB_NETFS_N" -gt 5 ]; then
        log_info "network file systems: $PCIRB_NETFS_N mounts, $PCIRB_NETFS_UNRESOLVED_N with an unresolved server interface (first 5 logged)"
    fi
    for pbp_if in $(printf '%s\n' "$pbp_ifs" | sort -u); do
        pcirb_net_paths "default_route:$pbp_if" "$pbp_if"
    done
    return 0
}

# pcirb_discover: fill PCIRB_ELIGIBLE (space separated BDFs) and
# PCIRB_SKIPPED (bdf:reason). Functions behind a path of pcirb_busy_paths
# are never eligible, even when PCIRB_BDFS names them. Honors PCIRB_BDFS
# (allow list), PCIRB_EXCLUDE and PCIRB_ALLOW_STORAGE=1 (storage functions
# when the root device cannot be traced). Wireless radios (class 0x0280) except the safe list (17cb:1103) are skipped unless
# PCIRB_BDFS names them. Endpoints are non-bridge functions (class 0x06xxxx excluded).
pcirb_discover() {
    PCIRB_ELIGIBLE=""
    PCIRB_SKIPPED=""
    pcirb_busy_paths
    while read -r pd_r pd_p; do
        [ -n "$pd_p" ] && log_info "protected: $pd_r $pd_p"
    done <<EOF
$PCIRB_BUSY
EOF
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
        pd_reason=""
        while read -r pd_r pd_p; do
            case "$pd_p" in
                *"/$pd_bdf"|*"/$pd_bdf/"*) pd_reason="$pd_r"; break ;;
            esac
        done <<EOF
$PCIRB_BUSY
EOF
        if [ -n "$pd_reason" ]; then
            PCIRB_SKIPPED="$PCIRB_SKIPPED $pd_bdf:carries_$pd_reason"
            log_info "protect: $pd_bdf carries $pd_reason, never touched"
            continue
        fi
        if [ -n "$PCIRB_NETFS_UNRESOLVED" ]; then
            case "$pd_cls" in
                0x02*)
                    PCIRB_SKIPPED="$PCIRB_SKIPPED $pd_bdf:may_carry_$PCIRB_NETFS_UNRESOLVED"
                    log_info "protect: $pd_bdf is a network endpoint and the server interface of $PCIRB_NETFS_UNRESOLVED ($PCIRB_NETFS_UNRESOLVED_N unresolved network mounts) is unknown, never touched"
                    continue
                    ;;
            esac
        fi
        case "$pd_cls" in
            0x0280*)
                # Wireless radios are held back unless --bdfs names them or
                # the id is on the allow list proven safe for remove + rescan
                # (ath11k QCNFA765, 17cb:1103). The WCN785x (ath12k) failed to
                # restart after remove + rescan on glymur-crd and
                # hamoa-iot-evk and the board hung or crashed (LAVA jobs
                # 755027, 755030). Unbound or unknown ath12k-family ids
                # (QCN9274 and later) are therefore held back too.
                pd_ven=$(pcirb_rd "$pd_d/vendor")
                pd_dev=$(pcirb_rd "$pd_d/device")
                pd_safe=0
                if [ "$pd_ven" = 0x17cb ] && [ "$pd_dev" = 0x1103 ]; then
                    pd_safe=1
                fi
                if [ "$pd_safe" = 0 ] && [ -z "${PCIRB_BDFS:-}" ]; then
                    PCIRB_SKIPPED="$PCIRB_SKIPPED $pd_bdf:wireless_radio_not_on_safe_list_needs_explicit_bdfs"
                    log_info "hold-back: $pd_bdf wireless radio $pd_ven:$pd_dev is not on the remove+rescan safe list (17cb:1103), needs --bdfs"
                    continue
                fi
                ;;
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

# pcirb_dmesg_mark <outdir>: keep the kernel log as it is now, in <outdir>.
# New lines are the ones absent from this copy, which stays correct when the
# ring buffer wraps.
pcirb_dmesg_mark() {
    PCIRB_DMESG_OK=0
    PCIRB_DMESG_FILE="${1:-.}/dmesg_mark.$$.log"
    if dmesg >"$PCIRB_DMESG_FILE" 2>/dev/null; then
        PCIRB_DMESG_OK=1
    fi
}

# pcirb_dmesg_new <outfile>: scan the kernel lines logged since the mark and
# write the counted ones to <outfile>. Prints the scan parameters, every
# collected line with the rule that counted it or treated it as benign (up
# to 20 of each), and a collected/benign/counted summary. Rules, first match
# wins per line:
#   counted smmu                 PCIRB_FAULT_REGEX, system-wide
#   counted aer scope=<bdf>      PCIRB_AER_REGEX naming a touched function or
#                                its upstream port (PCIRB_SCOPE)
#   counted oops                 fault block attributed to a PCI module, a
#                                touched driver or function (kernel_log_filter_faults)
#   benign aer-out-of-scope      PCIRB_AER_REGEX naming nothing in scope
#   benign oops-unattributed     fault header of a block not attributed
# Sets PCIRB_KSCAN_COUNTED, PCIRB_KSCAN_SUMMARY and PCIRB_KSCAN_FIRST (the
# first counted line, cut to 200 characters). Returns 0 when nothing was
# counted, 1 when lines were counted, 2 when the kernel log is unreadable.
pcirb_dmesg_new() {
    PCIRB_KSCAN_COUNTED=0
    PCIRB_KSCAN_SUMMARY=""
    PCIRB_KSCAN_FIRST=""
    [ "${PCIRB_DMESG_OK:-0}" = 1 ] || return 2
    pdn_now="${PCIRB_DMESG_FILE}.now"
    dmesg >"$pdn_now" 2>/dev/null || return 2
    pdn_new="${pdn_now}.new"
    pdn_tag="${pdn_now}.tagged"
    awk 'NR == FNR { seen[$0] = 1; next } !($0 in seen)' "$PCIRB_DMESG_FILE" "$pdn_now" >"$pdn_new"
    pdn_mod="$PCIRB_OOPS_MODULE_REGEX$PCIRB_DRV_SEEN"
    pdn_scope=""
    for pdn_s in $PCIRB_SCOPE; do
        case " $pdn_scope " in
            *" $pdn_s "*) ;;
            *) pdn_scope="${pdn_scope:+$pdn_scope }$pdn_s" ;;
        esac
    done
    log_info "kernel-scan: source=dmesg window=lines logged since the mark read=$(wc -l <"$pdn_new" | tr -d ' ')"
    log_info "kernel-scan: smmu='$PCIRB_FAULT_REGEX' aer='$PCIRB_AER_REGEX' aer_scope='${pdn_scope:-none}'"
    log_info "kernel-scan: oops_header='$PCIRB_OOPS_HEADER_REGEX' oops_modules='$pdn_mod'"
    pdn_t=$(printf '\t')
    {
        grep -E "$PCIRB_FAULT_REGEX" "$pdn_new" 2>/dev/null | sed "s/^/counted smmu$pdn_t/"
        grep -E "$PCIRB_AER_REGEX" "$pdn_new" 2>/dev/null |
            awk -v scope="$pdn_scope" 'BEGIN { n = split(scope, s, " ") }
                { r = "benign aer-out-of-scope"
                  for (i = 1; i <= n; i++) if (index($0, s[i])) { r = "counted aer scope=" s[i]; break }
                  print r "\t" $0 }'
        kernel_log_filter_faults "$pdn_new" "$pdn_mod" 2>/dev/null | sed "s/^/counted oops$pdn_t/"
        grep -E "$PCIRB_OOPS_HEADER_REGEX" "$pdn_new" 2>/dev/null | sed "s/^/benign oops-unattributed$pdn_t/"
    } >"$pdn_tag.raw"
    # Counted rules win over benign ones for a line matched by both.
    {
        grep '^counted ' "$pdn_tag.raw"
        grep '^benign ' "$pdn_tag.raw"
    } | awk '{ t = index($0, "\t"); l = substr($0, t + 1); if (!(l in seen)) { seen[l] = 1; print } }' >"$pdn_tag"
    pdn_col=$(wc -l <"$pdn_tag" | tr -d ' ')
    PCIRB_KSCAN_COUNTED=$(grep -c '^counted ' "$pdn_tag")
    pdn_ben=$((pdn_col - PCIRB_KSCAN_COUNTED))
    grep '^counted ' "$pdn_tag" | cut -f2- >"$1"
    grep '^counted ' "$pdn_tag" | head -n 20 | while IFS= read -r pdn_l; do
        log_fail "kernel: [${pdn_l%%"$pdn_t"*}] ${pdn_l#*"$pdn_t"}"
    done
    grep '^benign ' "$pdn_tag" | head -n 20 | while IFS= read -r pdn_l; do
        log_info "kernel: [${pdn_l%%"$pdn_t"*}] ${pdn_l#*"$pdn_t"}"
    done
    PCIRB_KSCAN_FIRST=$(head -n 1 "$1" | cut -c1-200)
    PCIRB_KSCAN_SUMMARY="collected=$pdn_col benign=$pdn_ben counted=$PCIRB_KSCAN_COUNTED"
    log_info "kernel-scan: $PCIRB_KSCAN_SUMMARY"
    rm -f "$pdn_now" "$pdn_new" "$pdn_tag" "$pdn_tag.raw"
    if [ "$PCIRB_KSCAN_COUNTED" -gt 0 ]; then
        return 1
    fi
    return 0
}

# pcirb_kernel_check <label> <outdir>: record PASS/FAIL/SKIP for new faults.
pcirb_kernel_check() {
    pdn_f="$2/dmesg_new_$1.log"
    pcirb_dmesg_new "$pdn_f"
    case $? in
        0) test_result_record PASS "$1: no new SMMU fault, in-scope AER or PCI-attributed oops in the kernel log ($PCIRB_KSCAN_SUMMARY)" ;;
        1) test_result_record FAIL "$1: $PCIRB_KSCAN_COUNTED counted kernel line(s), first: $PCIRB_KSCAN_FIRST ($PCIRB_KSCAN_SUMMARY, all counted lines in $pdn_f)" ;;
        *) test_result_record SKIP "$1: kernel log unreadable (dmesg access), fault check not run" ;;
    esac
}

# pcirb_clock_prepare: seed a plausible wall clock (ensure_reasonable_clock)
# and wait, bounded, for time sync (wait_for_time_sync) before the first
# test step, so console and kernel timestamps can be correlated. Durations
# and budgets stay on the monotonic helpers, so neither outcome changes a
# verdict.
pcirb_clock_prepare() {
    if ! ensure_reasonable_clock; then
        log_warn "clock: no plausible wall clock could be set (now $(date 2>/dev/null)); console timestamps may step later"
    fi
    if wait_for_time_sync; then
        log_info "clock: synchronized (now $(date 2>/dev/null))"
    else
        log_warn "clock: not synchronized within the wait or no time source (now $(date 2>/dev/null)); durations are monotonic and unaffected"
    fi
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

# pcirb_time_budget_fits <start_s> <budget_s> <round_max_s>
# Prints the seconds used so far. Returns 0 when one more round of the
# longest length seen still ends inside the budget, 1 otherwise.
pcirb_time_budget_fits() {
    tb_now=$(get_monotonic_seconds)
    tb_used=$((tb_now - $1))
    printf '%s\n' "$tb_used"
    [ $((tb_used + $3)) -le "$2" ]
}
