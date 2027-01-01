#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Debug_UFS_Probe_Race: temporary debug experiment, not a product suite.
# Measures, over repeated cold boots, whether the initramfs boot stall on UFS
# boards depends on the probe order of the UFS host (ufs_qcom) and its PHY
# (phy_qcom_qmp_ufs) when both are modules. Each arm rebuilds the initramfs
# of the running kernel with the same dracut command; ARM=phy_first also adds
# the PHY module to dracut force_drivers, so systemd-modules-load loads it
# before udev coldplug loads ufs_qcom. Every boot prints the UFS probe attempts,
# the module state and the UFS supply state. See the README.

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

TESTNAME="Debug_UFS_Probe_Race"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
PHASE="arm"
STATE_DIR="/var/lib/debug_ufs_probe_race"
ARM="control"
PHY_MOD="phy_qcom_qmp_ufs"
HOST_MOD="ufs_qcom"
CONF="/etc/dracut.conf.d/90-debug-ufs-probe-race.conf"

usage() {
    cat <<USAGE
Usage: $0 [--phase arm|verify] [--state-dir DIR] [--arm control|phy_first]
Temporary debug experiment. arm rebuilds the initramfs of the running kernel
(phy_first adds $PHY_MOD to dracut force_drivers) and records this boot;
verify records the UFS probe evidence of the current boot.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --phase) PHASE="${2:-}"; shift 2 || shift ;;
        --state-dir) STATE_DIR="${2:-}"; shift 2 || shift ;;
        --arm) ARM="${2:-}"; shift 2 || shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "[ERROR] unknown option: $1" >&2; usage; echo "$TESTNAME FAIL" > "$RES_FILE"; exit 0 ;;
    esac
done

result() {
    echo "$TESTNAME $1" > "$RES_FILE"
    log_info "DEBUG_UFS_RESULT arm=$ARM phase=$PHASE boot=${BOOT_NO:-?} result=$1 reason=$2"
    exit 0
}

case "$ARM" in control|phy_first) ;; *) result FAIL "unknown arm '$ARM'" ;; esac
case "$PHASE" in arm|verify) ;; *) result FAIL "unknown phase '$PHASE'" ;; esac

if [ "$(id -u)" != "0" ]; then
    result FAIL "needs root to rebuild the initramfs and read debugfs"
fi
mkdir -p "$STATE_DIR" || result FAIL "cannot create state dir $STATE_DIR"

KVER=$(uname -r)
BOOT_NO=0
if [ -f "$STATE_DIR/boots" ]; then
    BOOT_NO=$(cat "$STATE_DIR/boots" 2>/dev/null)
    case "$BOOT_NO" in ''|*[!0-9]*) BOOT_NO=0 ;; esac
fi
BOOT_NO=$((BOOT_NO + 1))
echo "$BOOT_NO" > "$STATE_DIR/boots"

log_info "Selection: arm=$ARM phase=$PHASE boot=$BOOT_NO state_dir=$STATE_DIR kernel=$KVER"
log_info "cmdline: $(cat /proc/cmdline)"
log_info "boot_id: $(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"

# Evidence of the current boot, printed on every phase.
for m in "$HOST_MOD" "$PHY_MOD" ufshcd_core ufshcd_pltfrm phy_qcom_qmp_pcie pcie_qcom; do
    if [ -f "/sys/module/$m/initstate" ]; then
        state="module($(cat "/sys/module/$m/initstate" 2>/dev/null))"
    elif [ -d "/sys/module/$m" ]; then
        state="builtin"
    else
        state="absent"
    fi
    log_info "module $m: $state"
done
if [ -f "/lib/modules/$KVER/modules.builtin" ]; then
    log_info "modules.builtin ufs/qmp lines: $(grep -E 'ufs|qmp' "/lib/modules/$KVER/modules.builtin" | tr '\n' ' ')"
fi
ATTEMPTS=$(dmesg | grep -c 'ufshcd_populate_vreg: Unable to find vdd-hba-supply')
log_info "DEBUG_UFS_BOOT arm=$ARM boot=$BOOT_NO ufs_probe_attempts=$ATTEMPTS"
log_info "UFS/PHY kernel lines of this boot:"
dmesg | grep -E 'ufshcd|ufs_qcom|ufs-qcom|1d84000|1d87000|qmp-ufs|scsi host0|\] +sd[a-z]:|Failed to get PHY|vreg_l4c|vreg_l8a' | head -40
log_info "initrd userspace lines (journal, monotonic):"
if command -v journalctl >/dev/null 2>&1; then
    journalctl -b -o short-monotonic --no-pager 2>/dev/null \
        | grep -E 'modules-load|Inserted module|phy_qcom_qmp_ufs|ufs_qcom|Coldplug|udev-trigger|dev-disk-by' | head -30
fi
if ! mountpoint -q /sys/kernel/debug 2>/dev/null; then
    mount -t debugfs none /sys/kernel/debug 2>/dev/null || true
fi
if [ -r /sys/kernel/debug/devices_deferred ]; then
    log_info "devices_deferred now: $(tr '\n' ';' < /sys/kernel/debug/devices_deferred)"
fi
if [ -r /sys/kernel/debug/regulator/regulator_summary ]; then
    log_info "regulator_summary (vreg_l4c / vreg_l8a and consumers):"
    grep -A3 -E 'vreg_l4c|vreg_l8a' /sys/kernel/debug/regulator/regulator_summary | head -16
fi

if [ "$PHASE" = "arm" ]; then
    echo "$ARM" > "$STATE_DIR/arm"
    if ! command -v dracut >/dev/null 2>&1; then
        result FAIL "dracut not found; the image must regenerate its initramfs with dracut"
    fi
    INITRD=""
    for f in "/boot/initrd.img-$KVER" "/boot/initramfs-$KVER.img" "/boot/initrd-$KVER"; do
        [ -f "$f" ] && INITRD="$f" && break
    done
    log_info "/boot: $(find /boot -maxdepth 1 -type f -printf '%f:%s ' 2>/dev/null)"
    for cfg in /boot/grub/grub.cfg /boot/efi/EFI/ubuntu/grub.cfg; do
        [ -f "$cfg" ] && log_info "$cfg initrd lines: $(grep -n 'initrd' "$cfg" | head -4 | tr '\n' ';')"
    done
    [ -n "$INITRD" ] || result FAIL "no initramfs for $KVER under /boot"
    cp -a "$INITRD" "$STATE_DIR/initrd.orig" || result FAIL "cannot back up $INITRD"
    if [ "$ARM" = "phy_first" ]; then
        printf 'force_drivers+=" %s "\n' "$PHY_MOD" > "$CONF"
    else
        rm -f "$CONF"
    fi
    log_info "dracut conf for this arm: $(cat "$CONF" 2>/dev/null || echo none)"
    log_info "Running: dracut -f $INITRD $KVER"
    if ! dracut -f "$INITRD" "$KVER" > "$STATE_DIR/dracut.log" 2>&1; then
        tail -20 "$STATE_DIR/dracut.log"
        cp -a "$STATE_DIR/initrd.orig" "$INITRD"
        result FAIL "dracut failed; original initramfs restored"
    fi
    tail -5 "$STATE_DIR/dracut.log"
    if ! command -v lsinitrd >/dev/null 2>&1; then
        cp -a "$STATE_DIR/initrd.orig" "$INITRD"
        result FAIL "lsinitrd not found, cannot verify the rebuilt initramfs; original restored"
    else
        lsinitrd "$INITRD" > "$STATE_DIR/lsinitrd.txt" 2>/dev/null
        HAVE_HOST=$(grep -c "/$HOST_MOD.ko" "$STATE_DIR/lsinitrd.txt")
        HAVE_PHY=$(grep -c "/$PHY_MOD.ko" "$STATE_DIR/lsinitrd.txt")
        log_info "new initrd: $(wc -l < "$STATE_DIR/lsinitrd.txt") entries, $HOST_MOD.ko=$HAVE_HOST $PHY_MOD.ko=$HAVE_PHY"
        FORCE=$(lsinitrd -f etc/cmdline.d/20-force_drivers.conf "$INITRD" 2>/dev/null)
        log_info "initrd etc/cmdline.d/20-force_drivers.conf: ${FORCE:-none}"
        if [ "$HAVE_HOST" = "0" ] || [ "$HAVE_PHY" = "0" ]; then
            cp -a "$STATE_DIR/initrd.orig" "$INITRD"
            result FAIL "rebuilt initramfs lacks the UFS modules; original restored"
        fi
        if [ "$ARM" = "phy_first" ] && [ "$FORCE" != "rd.driver.pre=$PHY_MOD" ]; then
            cp -a "$STATE_DIR/initrd.orig" "$INITRD"
            result FAIL "rebuilt initramfs does not preload $PHY_MOD; original restored"
        fi
        if [ "$ARM" = "control" ] && [ -n "$FORCE" ]; then
            cp -a "$STATE_DIR/initrd.orig" "$INITRD"
            result FAIL "control initramfs preloads drivers; original restored"
        fi
    fi
    sync
    result PASS "initramfs rebuilt for arm $ARM; next boots are power cycles"
fi

ARMED=$(cat "$STATE_DIR/arm" 2>/dev/null)
[ "$ARMED" = "$ARM" ] || result FAIL "state dir armed for '$ARMED', not '$ARM'"
if [ "$ATTEMPTS" -gt 1 ]; then
    result FAIL "boot reached login after $ATTEMPTS UFS probe attempts (the host probed before its PHY)"
fi
result PASS "boot reached login with $ATTEMPTS UFS probe attempt"
