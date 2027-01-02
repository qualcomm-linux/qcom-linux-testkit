#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# SDCard_Boot_Validation: DESTRUCTIVE phased reset suite. The arm phase wipes
# and partitions the SD card (GPT: ESP, boot, rootfs), formats and copies the
# boot images, verifies a sha256 per partition and records the PARTUUIDs. The
# trigger phase reboots the target. The verify phase, run from the SD card
# after the boot, checks that the root filesystem, the ESP and root= resolve
# to the recorded PARTUUIDs and that the system reaches "running".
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
. "$TOOLS/lib_sdcard_boot.sh"

SUITE_NAME="SDCard_Boot_Validation"
TESTNAME="$SUITE_NAME"

PHASE="${PHASE:-auto}"
STATE_DIR="${STATE_DIR:-/var/lib/$SUITE_NAME}"
FALLBACK_STATE_DIR="${FALLBACK_STATE_DIR:-/etc/$SUITE_NAME}"
SD_DEVICE="${SD_DEVICE:-}"
SD_IMAGE_DIR="${SD_IMAGE_DIR:-}"
SD_IMAGE_URL="${SD_IMAGE_URL:-}"
SD_LAYOUT_FILE="${SD_LAYOUT_FILE:-}"
ESP_MIB="${ESP_MIB:-256}"
BOOT_MIB="${BOOT_MIB:-1024}"
REBOOT_CMD="${REBOOT_CMD:-}"
REBOOT_DELAY="${REBOOT_DELAY:-20}"
REBOOT_GRACE="${REBOOT_GRACE:-120}"
SYSTEM_TIMEOUT="${SYSTEM_TIMEOUT:-180}"
export SD_IMAGE_DIR SD_IMAGE_URL

usage() {
    cat >&2 <<USAGE
Usage: $0 [options]    (DESTRUCTIVE: repartitions the SD card and reboots)
  --phase arm|trigger|verify|auto   (default: $PHASE)
                      arm: prepare the SD card and record the expected state
                      trigger: reboot when the arm phase left a reboot pending
                      verify: check the boot from the SD card
                      auto: verify when a reboot is pending, else arm
  --state-dir DIR     Persistent state, copied into the SD rootfs so the next
                      boot sees it (default: $STATE_DIR)
  --sd-device NAME    SD block device name, e.g. mmcblk1 (default: detected)
  --image-dir DIR     Payload directory with efi.bin|esp.img, boot.img and
                      rootfs.img|rootfs.ext4 (or SD_IMAGE_URL, a tar archive)
  --layout-file FILE  sfdisk script instead of the default 3-partition GPT
  --esp-mib N         ESP size, default layout (default: $ESP_MIB)
  --boot-mib N        boot size, default layout (default: $BOOT_MIB)
  --reboot-delay SEC  delay between the trigger step and the reboot (default: $REBOOT_DELAY)
  --system-timeout SEC wait for is-system-running = running (default: $SYSTEM_TIMEOUT)
  --result-name NAME  Testcase and result file name (default: $SUITE_NAME)
Standalone: --phase arm, --phase trigger, boot from the SD card, --phase verify.
Needs root, sfdisk, mkfs.vfat, mkfs.ext4, blkid, sha256sum and an SD card.
USAGE
}

ARG_ERROR=""
require_value() {
    if [ "$2" -lt 2 ]; then
        ARG_ERROR="Missing value for $1"
        return 1
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --phase) require_value "$1" $# || break; PHASE="$2"; shift 2 ;;
        --state-dir) require_value "$1" $# || break; STATE_DIR="$2"; shift 2 ;;
        --sd-device) require_value "$1" $# || break; SD_DEVICE="$2"; shift 2 ;;
        --image-dir) require_value "$1" $# || break; SD_IMAGE_DIR="$2"; shift 2 ;;
        --layout-file) require_value "$1" $# || break; SD_LAYOUT_FILE="$2"; shift 2 ;;
        --esp-mib) require_value "$1" $# || break; ESP_MIB="$2"; shift 2 ;;
        --boot-mib) require_value "$1" $# || break; BOOT_MIB="$2"; shift 2 ;;
        --reboot-delay) require_value "$1" $# || break; REBOOT_DELAY="$2"; shift 2 ;;
        --system-timeout) require_value "$1" $# || break; SYSTEM_TIMEOUT="$2"; shift 2 ;;
        --result-name) require_value "$1" $# || break; TESTNAME="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) ARG_ERROR="Unknown argument: $1"; break ;;
    esac
done

sbv_boot_id() {
    if [ -r /proc/sys/kernel/random/boot_id ]; then
        tr -d '\n' </proc/sys/kernel/random/boot_id
    fi
}

sbv_valid_count() {
    case "$2" in
        ""|*[!0-9]*) return 1 ;;
    esac
    [ "$2" -ge "$3" ] && [ "$2" -le "$4" ]
}

sbv_state_get() {
    [ -f "$STATE_DIR/state.env" ] || return 0
    sed -n "s/^$1=//p" "$STATE_DIR/state.env" | tail -n 1
}

# sbv_state_put KEY VALUE: rewrite one key of the state file
sbv_state_put() {
    mkdir -p "$STATE_DIR" || return 1
    if [ -f "$STATE_DIR/state.env" ]; then
        grep -v "^$1=" "$STATE_DIR/state.env" >"$STATE_DIR/state.tmp" || true
    else
        : >"$STATE_DIR/state.tmp"
    fi
    printf '%s=%s\n' "$1" "$2" >>"$STATE_DIR/state.tmp" &&
        mv "$STATE_DIR/state.tmp" "$STATE_DIR/state.env"
}

SBV_MNT=""
sbv_cleanup() {
    if [ -n "$SBV_MNT" ] && grep -q " $SBV_MNT " /proc/mounts 2>/dev/null; then
        if ! umount "$SBV_MNT"; then
            log_warn "Could not unmount $SBV_MNT"
            return 1
        fi
    fi
    [ -z "$SBV_MNT" ] || rmdir "$SBV_MNT" 2>/dev/null || true
    return 0
}

# --- trigger phase: runs as the last LAVA step, never touches the result ---
if [ -z "$ARG_ERROR" ] && [ "$PHASE" = trigger ]; then
    # Reboot only for an arm of this boot: the SD boot sees the staged copy
    # (pending=1, triggered=0), and a failed verify there must not reboot again.
    if [ "$(sbv_state_get pending)" = 1 ] && [ "$(sbv_state_get triggered)" != 1 ] &&
        [ "$(sbv_state_get boot_id)" = "$(sbv_boot_id)" ]; then
        if ! sbv_valid_count --reboot-delay "$REBOOT_DELAY" 0 3600; then
            echo "[FAIL] --reboot-delay must be a decimal between 0 and 3600" >&2
            exit 0
        fi
        sbv_state_put triggered 1 || exit 0
        echo "[INFO] Reboot pending, rebooting in ${REBOOT_DELAY}s (boot_id $(sbv_boot_id))"
        sync
        if [ -n "$REBOOT_CMD" ]; then
            nohup sh -c "trap '' HUP; sleep $REBOOT_DELAY; sync; $REBOOT_CMD" >/dev/null 2>&1 &
        else
            nohup sh -c "trap '' HUP; sleep $REBOOT_DELAY; sync; reboot || systemctl reboot" >/dev/null 2>&1 &
        fi
    else
        echo "[INFO] No reboot pending for this boot in $STATE_DIR (pending=$(sbv_state_get pending) triggered=$(sbv_state_get triggered) armed_boot_id=$(sbv_state_get boot_id)), nothing to trigger"
    fi
    exit 0
fi

test_path=$(find_test_case_by_name "$SUITE_NAME" 2>/dev/null) || test_path="$SCRIPT_DIR"
cd "$test_path" || exit 1
RES_FILE="$PWD/$TESTNAME.res"
if ! test_result_valid_name "$TESTNAME"; then
    echo "[FAIL] Invalid --result-name $TESTNAME" >&2
    exit 1
fi
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
TEST_RESULT_CLEANUP=sbv_cleanup
export TEST_RESULT_CLEANUP
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

if [ -n "$ARG_ERROR" ]; then
    usage
    test_result_finish FAIL "Invalid or incomplete argument: $ARG_ERROR"
fi
case "$PHASE" in
    arm|verify|auto) ;;
    *) test_result_finish FAIL "Unsupported --phase $PHASE, use arm, verify, trigger or auto" ;;
esac
sbv_valid_count --esp-mib "$ESP_MIB" 16 65536 || test_result_finish FAIL "--esp-mib must be a decimal between 16 and 65536"
sbv_valid_count --boot-mib "$BOOT_MIB" 16 65536 || test_result_finish FAIL "--boot-mib must be a decimal between 16 and 65536"
sbv_valid_count --reboot-delay "$REBOOT_DELAY" 0 3600 || test_result_finish FAIL "--reboot-delay must be a decimal between 0 and 3600"
sbv_valid_count --system-timeout "$SYSTEM_TIMEOUT" 1 3600 || test_result_finish FAIL "--system-timeout must be a decimal between 1 and 3600"

log_info "Suite $SUITE_NAME phase=$PHASE state-dir=$STATE_DIR host=$(uname -n) kernel=$(uname -r) boot_id=$(sbv_boot_id)"

mkdir -p "$PWD/results" || test_result_finish FAIL "Cannot create $PWD/results"

if [ "$PHASE" = auto ]; then
    if [ ! -f "$STATE_DIR/state.env" ] && [ -f "$FALLBACK_STATE_DIR/state.env" ]; then
        log_info "State not found in $STATE_DIR, using the staged copy $FALLBACK_STATE_DIR"
        STATE_DIR="$FALLBACK_STATE_DIR"
    fi
    if [ "$(sbv_state_get pending)" = 1 ]; then
        if [ "$(sbv_state_get boot_id)" = "$(sbv_boot_id)" ] && [ "$(sbv_state_get triggered)" != 1 ]; then
            log_warn "Pending state of this boot was never triggered (stale), re-arming"
            PHASE=arm
        else
            PHASE=verify
        fi
    else
        PHASE=arm
    fi
fi
log_info "Resolved phase: $PHASE"

# ---------------------------------------------------------------- arm ------
sbv_arm() {
    for t in sfdisk mkfs.vfat mkfs.ext4 blkid sha256sum dd blockdev; do
        command -v "$t" >/dev/null 2>&1 || test_result_finish SKIP "Required tool $t is not installed on this image"
    done
    [ "$(id -u)" = 0 ] || test_result_finish SKIP "Not root: partitioning the SD card needs root"

    sel="$(sdb_select_sd_card "$SD_DEVICE")"
    rc=$?
    case "$rc" in
        0) ;;
        2) test_result_finish SKIP "No SD card detected (no mmc host with card type SD)" ;;
        *) test_result_finish SKIP "The only SD card is the current boot/root disk ($(sdb_root_disk)) or does not match --sd-device '$SD_DEVICE'" ;;
    esac
    sd="$sel"
    dev="$(sdb_devdir)/$sd"
    [ -b "$dev" ] || test_result_finish FAIL "SD card $sd is bound in sysfs but $dev is not a block device"
    root_disk="$(sdb_root_disk)"
    card_bytes="$(blockdev --getsize64 "$dev" 2>/dev/null)"
    log_info "SD card: $dev size=${card_bytes:-?} bytes; current boot/root disk: ${root_disk:-unknown}"

    sdb_resolve_payload "$STATE_DIR"
    rc=$?
    if [ "$rc" = 1 ]; then
        test_result_finish FAIL "SD image payload: $SDB_PAYLOAD_ERR"
    elif [ "$rc" = 2 ]; then
        test_result_finish SKIP "SD image payload absent: ${SDB_PAYLOAD_ERR:-set SD_IMAGE_DIR or SD_IMAGE_URL}"
    fi
    esp_img="$(sdb_find_image "$SDB_PAYLOAD_DIR" esp)" || test_result_finish SKIP "SD image payload lacks the ESP image (efi.bin|esp.img) in $SDB_PAYLOAD_DIR"
    boot_img="$(sdb_find_image "$SDB_PAYLOAD_DIR" boot)" || test_result_finish SKIP "SD image payload lacks the boot image (boot.img) in $SDB_PAYLOAD_DIR"
    root_img="$(sdb_find_image "$SDB_PAYLOAD_DIR" rootfs)" || test_result_finish SKIP "SD image payload lacks the rootfs image (rootfs.img|rootfs.ext4) in $SDB_PAYLOAD_DIR"
    esp_sz="$(sdb_size_bytes "$esp_img")"
    boot_sz="$(sdb_size_bytes "$boot_img")"
    root_sz="$(sdb_size_bytes "$root_img")"
    log_info "Images: esp=$esp_img ($esp_sz) boot=$boot_img ($boot_sz) rootfs=$root_img ($root_sz)"
    if [ "${esp_sz:-0}" -le 0 ] || [ "${boot_sz:-0}" -le 0 ] || [ "${root_sz:-0}" -le 0 ]; then
        test_result_finish FAIL "A payload image is empty"
    fi
    sdb_image_magic "$esp_img" esp || test_result_finish FAIL "ESP image $esp_img has no FAT boot sector"

    layout="$SD_LAYOUT_FILE"
    [ -n "$layout" ] || { [ -f "$SDB_PAYLOAD_DIR/layout.sfdisk" ] && layout="$SDB_PAYLOAD_DIR/layout.sfdisk"; }
    if [ -z "$layout" ]; then
        need=$(( (ESP_MIB + BOOT_MIB + 2) * 1048576 + root_sz ))
        [ "$esp_sz" -le $((ESP_MIB * 1048576)) ] || test_result_finish FAIL "ESP image ($esp_sz bytes) does not fit --esp-mib $ESP_MIB"
        [ "$boot_sz" -le $((BOOT_MIB * 1048576)) ] || test_result_finish FAIL "boot image ($boot_sz bytes) does not fit --boot-mib $BOOT_MIB"
        [ "${card_bytes:-0}" -ge "$need" ] || test_result_finish FAIL "SD card ($card_bytes bytes) is smaller than the layout needs ($need bytes)"
        layout="$PWD/results/layout.sfdisk"
        {
            echo "label: gpt"
            echo "size=${ESP_MIB}MiB, type=U, name=\"efi\""
            echo "size=${BOOT_MIB}MiB, type=L, name=\"boot\""
            echo "type=L, name=\"rootfs\""
        } >"$layout"
    fi
    log_info "Partition layout ($layout):"
    cat "$layout"

    # Unmount anything of the card
    awk -v d="$dev" 'index($1, d) == 1 { print $2 }' /proc/mounts >"$PWD/results/mounts.txt"
    while read -r m; do
        log_info "umount $m"
        umount "$m" || test_result_finish FAIL "Cannot unmount $m of the SD card before partitioning"
    done <"$PWD/results/mounts.txt"

    log_info "Wiping $dev (first 4 MiB and last 1 MiB)"
    dd if=/dev/zero of="$dev" bs=1M count=4 conv=fsync 2>/dev/null || test_result_finish FAIL "Cannot wipe the start of $dev"
    mib=$((card_bytes / 1048576))
    dd if=/dev/zero of="$dev" bs=1M seek=$((mib - 1)) count=1 conv=fsync 2>/dev/null || log_warn "Could not wipe the end of $dev"
    log_info "sfdisk $dev < $layout"
    sfdisk "$dev" <"$layout" >"$PWD/results/sfdisk.log" 2>&1
    src=$?
    tail -n 20 "$PWD/results/sfdisk.log"
    [ "$src" = 0 ] || test_result_finish FAIL "sfdisk failed with status $src on $dev"
    blockdev --rereadpt "$dev" 2>/dev/null || true
    command -v partprobe >/dev/null 2>&1 && partprobe "$dev" 2>/dev/null
    command -v udevadm >/dev/null 2>&1 && udevadm settle 2>/dev/null
    p1="$(sdb_devdir)/$(sdb_part_name "$sd" 1)"
    p2="$(sdb_devdir)/$(sdb_part_name "$sd" 2)"
    p3="$(sdb_devdir)/$(sdb_part_name "$sd" 3)"
    waited=0
    while [ "$waited" -lt 15 ]; do
        [ -b "$p1" ] && [ -b "$p2" ] && [ -b "$p3" ] && break
        sleep 1
        waited=$((waited + 1))
    done
    for p in "$p1" "$p2" "$p3"; do
        [ -b "$p" ] || test_result_finish FAIL "Partition node $p did not appear within 15 s after sfdisk"
    done
    log_info "Partitions: $p1 $p2 $p3"

    log_info "mkfs.vfat -F 32 -n ESP $p1"
    mkfs.vfat -F 32 -n ESP "$p1" >"$PWD/results/mkfs1.log" 2>&1 || { tail -n 10 "$PWD/results/mkfs1.log"; test_result_finish FAIL "mkfs.vfat failed on $p1"; }
    log_info "mkfs.ext4 -F -q $p2"
    mkfs.ext4 -F -q "$p2" >"$PWD/results/mkfs2.log" 2>&1 || { tail -n 10 "$PWD/results/mkfs2.log"; test_result_finish FAIL "mkfs.ext4 failed on $p2"; }
    log_info "mkfs.ext4 -F -q $p3"
    mkfs.ext4 -F -q "$p3" >"$PWD/results/mkfs3.log" 2>&1 || { tail -n 10 "$PWD/results/mkfs3.log"; test_result_finish FAIL "mkfs.ext4 failed on $p3"; }

    for pair in "$esp_img:$p1" "$boot_img:$p2" "$root_img:$p3"; do
        img="${pair%%:*}"
        part="${pair#*:}"
        psz="$(blockdev --getsize64 "$part" 2>/dev/null)"
        isz="$(sdb_size_bytes "$img")"
        [ "${psz:-0}" -ge "$isz" ] || test_result_finish FAIL "Image $img ($isz bytes) is larger than partition $part (${psz:-?} bytes)"
        log_info "dd if=$img of=$part bs=4M conv=fsync"
        dd if="$img" of="$part" bs=4M conv=fsync 2>"$PWD/results/dd.log" || { tail -n 5 "$PWD/results/dd.log"; test_result_finish FAIL "dd of $img to $part failed"; }
    done
    sync
    blockdev --flushbufs "$dev" 2>/dev/null || true
    [ -w /proc/sys/vm/drop_caches ] && echo 3 >/proc/sys/vm/drop_caches 2>/dev/null

    bad=0
    for pair in "$esp_img:$p1" "$boot_img:$p2" "$root_img:$p3"; do
        img="${pair%%:*}"
        part="${pair#*:}"
        isz="$(sdb_size_bytes "$img")"
        want="$(sha256sum "$img" | awk '{print $1}')"
        got="$(head -c "$isz" "$part" | sha256sum | awk '{print $1}')"
        if [ -n "$want" ] && [ "$want" = "$got" ]; then
            test_result_record PASS "$part readback sha256 matches $img ($want, $isz bytes)"
        else
            test_result_record FAIL "$part readback sha256 $got differs from $img sha256 $want ($isz bytes)"
            bad=1
        fi
    done
    [ "$bad" = 0 ] || test_result_finish FAIL "Readback checksum mismatch after copying the images"

    pu1="$(blkid -s PARTUUID -o value "$p1" 2>/dev/null)"
    pu2="$(blkid -s PARTUUID -o value "$p2" 2>/dev/null)"
    pu3="$(blkid -s PARTUUID -o value "$p3" 2>/dev/null)"
    log_info "PARTUUIDs: esp=$pu1 boot=$pu2 rootfs=$pu3"
    if [ -z "$pu1" ] || [ -z "$pu2" ] || [ -z "$pu3" ]; then
        test_result_finish FAIL "blkid returned no PARTUUID for a partition of $dev (GPT expected)"
    fi

    mkdir -p "$STATE_DIR" || test_result_finish FAIL "Cannot create --state-dir $STATE_DIR"
    cat >"$STATE_DIR/state.env" <<STATE
boot_id=$(sbv_boot_id)
root_disk=$root_disk
sd_disk=$sd
esp_partuuid=$pu1
boot_partuuid=$pu2
rootfs_partuuid=$pu3
pending=1
triggered=0
STATE
    SBV_MNT="$(mktemp -d /tmp/sdcard-boot.XXXXXX)" || test_result_finish FAIL "Cannot create a mount point"
    mount "$p3" "$SBV_MNT" || test_result_finish FAIL "Cannot mount the new rootfs $p3 to stage the state for the next boot"
    for d in "$STATE_DIR" "$FALLBACK_STATE_DIR"; do
        if ! mkdir -p "$SBV_MNT$d" || ! cp "$STATE_DIR/state.env" "$SBV_MNT$d/state.env"; then
            test_result_finish FAIL "Cannot stage the state into the SD rootfs at $d"
        fi
    done
    sync
    umount "$SBV_MNT" || test_result_finish FAIL "Cannot unmount the staged SD rootfs"
    rmdir "$SBV_MNT" 2>/dev/null
    SBV_MNT=""
    log_info "State staged into the SD rootfs ($STATE_DIR, $FALLBACK_STATE_DIR)"
    test_result_finish PASS "SD card $dev prepared: 3 partitions, images copied and sha256 verified, reboot pending (run --phase trigger)"
}

# -------------------------------------------------------------- verify -----
sbv_verify() {
    if [ ! -f "$STATE_DIR/state.env" ] && [ -f "$FALLBACK_STATE_DIR/state.env" ]; then
        STATE_DIR="$FALLBACK_STATE_DIR"
    fi
    [ -f "$STATE_DIR/state.env" ] || test_result_finish SKIP "No armed state in $STATE_DIR or $FALLBACK_STATE_DIR, the arm phase did not run"
    [ "$(sbv_state_get pending)" = 1 ] || test_result_finish SKIP "No reboot is pending in $STATE_DIR, run --phase arm to start again"
    cat "$STATE_DIR/state.env"
    old_boot="$(sbv_state_get boot_id)"
    now_boot="$(sbv_boot_id)"
    if [ "$old_boot" = "$now_boot" ]; then
        t0="$(get_monotonic_seconds)"
        limit=$((REBOOT_DELAY + REBOOT_GRACE))
        log_info "boot_id unchanged, waiting up to ${limit}s for the scheduled reboot"
        while [ $(( $(get_monotonic_seconds) - t0 )) -lt "$limit" ]; do sleep 5; done
        test_result_finish FAIL "boot_id $now_boot did not change within ${limit}s, the target did not reboot"
    fi
    test_result_record PASS "New boot: boot_id $old_boot -> $now_boot"

    want_root="$(sbv_state_get rootfs_partuuid)"
    want_esp="$(sbv_state_get esp_partuuid)"
    src="$(sdb_root_source)"
    if [ -z "$src" ] || [ ! -e "$src" ]; then
        test_result_finish FAIL "Cannot resolve the root device (source '$src')"
    fi
    src="$(readlink -f "$src")"
    got_root="$(blkid -s PARTUUID -o value "$src" 2>/dev/null | tr 'A-F' 'a-f')"
    log_info "root device $src PARTUUID=$got_root expected=$want_root; booted from $(sdb_root_disk), previous boot disk $(sbv_state_get root_disk)"
    if [ -n "$got_root" ] && [ "$got_root" = "$(printf '%s' "$want_root" | tr 'A-F' 'a-f')" ]; then
        test_result_record PASS "Root filesystem $src is the SD rootfs partition (PARTUUID $got_root)"
    else
        test_result_record FAIL "Root filesystem $src has PARTUUID '$got_root', expected the SD rootfs PARTUUID $want_root: the target did not boot from the SD card"
    fi
    rd="$(sdb_root_disk)"
    if sdb_list_sd_cards | grep -qx "$rd"; then
        test_result_record PASS "Root disk $rd is an SD card (mmc type SD)"
    else
        test_result_record FAIL "Root disk '$rd' is not an SD card (SD cards: $(sdb_list_sd_cards | tr '\n' ' '))"
    fi

    cmd_root="$(sed -n 's/.*[ ^]root=\([^ ]*\).*/\1/p' /proc/cmdline)"
    log_info "kernel cmdline root=$cmd_root"
    case "$cmd_root" in
        "") test_result_record SKIP "Kernel cmdline carries no root= (initrd-selected root)" ;;
        PARTUUID=*)
            if [ "$(printf '%s' "${cmd_root#PARTUUID=}" | tr 'A-F' 'a-f')" = "$got_root" ]; then
                test_result_record PASS "cmdline root=$cmd_root matches the mounted root"
            else
                test_result_record FAIL "cmdline root=$cmd_root differs from the mounted root PARTUUID $got_root"
            fi
            ;;
        /dev/root) test_result_record SKIP "cmdline root=/dev/root is generic, the PARTUUID check decides" ;;
        /dev/*)
            if [ "$(readlink -f "$cmd_root" 2>/dev/null)" = "$src" ]; then
                test_result_record PASS "cmdline root=$cmd_root resolves to $src"
            else
                test_result_record FAIL "cmdline root=$cmd_root does not resolve to the mounted root $src"
            fi
            ;;
        *)
            r="$(blkid -t "$cmd_root" -o device 2>/dev/null | head -n 1)"
            if [ -n "$r" ] && [ "$(readlink -f "$r")" = "$src" ]; then
                test_result_record PASS "cmdline root=$cmd_root resolves to $src"
            else
                test_result_record FAIL "cmdline root=$cmd_root resolves to '$r', not the mounted root $src"
            fi
            ;;
    esac

    esp_found=0
    for mp in /boot/efi /efi /boot; do
        esrc="$(awk -v m="$mp" '$2 == m { print $1 }' /proc/mounts | tail -n 1)"
        [ -n "$esrc" ] || continue
        epu="$(blkid -s PARTUUID -o value "$esrc" 2>/dev/null | tr 'A-F' 'a-f')"
        if [ "$epu" = "$(printf '%s' "$want_esp" | tr 'A-F' 'a-f')" ]; then
            test_result_record PASS "$mp is mounted from the SD ESP ($esrc, PARTUUID $epu)"
            esp_found=1
        fi
        log_info "mount $mp source=$esrc PARTUUID=$epu (ESP expected $want_esp)"
    done
    if [ "$esp_found" = 0 ]; then
        test_result_record SKIP "The SD ESP (PARTUUID $want_esp) is not mounted at /boot/efi, /efi or /boot on this image"
    fi

    if command -v systemctl >/dev/null 2>&1; then
        t0="$(get_monotonic_seconds)"
        st=""
        while :; do
            st="$(systemctl is-system-running 2>/dev/null)"
            [ "$st" = running ] && break
            [ $(( $(get_monotonic_seconds) - t0 )) -ge "$SYSTEM_TIMEOUT" ] && break
            sleep 3
        done
        if [ "$st" = running ]; then
            test_result_record PASS "is-system-running reached running after $(( $(get_monotonic_seconds) - t0 ))s"
        else
            systemctl --failed --no-pager 2>&1 | head -n 20
            test_result_record FAIL "is-system-running is '$st' after ${SYSTEM_TIMEOUT}s, expected running"
        fi
    else
        test_result_record SKIP "systemctl is not available, is-system-running was not checked"
    fi

    dmesg >"$PWD/results/dmesg.log" 2>/dev/null
    kernel_fault_report "$PWD/results/dmesg.log" 'mmc[0-9]|mmcblk|sdhci|EXT4-fs|FAT-fs' "$PWD/results" "SD boot"
    krc=$?
    case "$krc" in
        0) test_result_record FAIL "Kernel fault attributed to the mmc/ext4/vfat path after the SD boot (see KERNEL-FAULT lines above)" ;;
        1) test_result_record PASS "No mmc/mmcblk/ext4/vfat kernel fault in the SD boot log" ;;
        *) test_result_record SKIP "Kernel log unreadable, clean mmc log not claimed" ;;
    esac

    if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
        sbv_state_put pending 0
        sbv_state_put status verified
        rm -rf "$FALLBACK_STATE_DIR"
    fi
    test_result_finish
}

case "$PHASE" in
    arm) sbv_arm ;;
    verify) sbv_verify ;;
esac
