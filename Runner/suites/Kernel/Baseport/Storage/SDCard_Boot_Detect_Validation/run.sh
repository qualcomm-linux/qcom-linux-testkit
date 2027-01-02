#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# SDCard_Boot_Detect_Validation: non-destructive pre-flight of the SD boot
# flow. Finds the SD card (mmc host, card type SD), proves it is not the
# boot/root disk, that the block node size agrees with sysfs and that reads are
# stable. Writes nothing to the card.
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

SUITE_NAME="SDCard_Boot_Detect_Validation"
TESTNAME="$SUITE_NAME"
SD_DEVICE="${SD_DEVICE:-}"
READ_MIB="${READ_MIB:-4}"

usage() {
    cat >&2 <<USAGE
Usage: $0 [--sd-device NAME] [--read-mib N] [--result-name NAME]
  --sd-device NAME   SD block device name (default: detected)
  --read-mib N       MiB read twice and compared, 1 to 64 (default: $READ_MIB)
Read-only. SKIP when no SD card is present or only the boot disk is an SD card.
USAGE
}

ARG_ERROR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --sd-device|--read-mib|--result-name)
            if [ $# -lt 2 ]; then ARG_ERROR="Missing value for $1"; break; fi
            case "$1" in
                --sd-device) SD_DEVICE="$2" ;;
                --read-mib) READ_MIB="$2" ;;
                --result-name) TESTNAME="$2" ;;
            esac
            shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) ARG_ERROR="Unknown argument: $1"; break ;;
    esac
done

test_path=$(find_test_case_by_name "$SUITE_NAME" 2>/dev/null) || test_path="$SCRIPT_DIR"
cd "$test_path" || exit 1
test_result_valid_name "$TESTNAME" || { echo "[FAIL] Invalid --result-name $TESTNAME" >&2; exit 1; }
test_result_init "$TESTNAME" "$PWD/$TESTNAME.res" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

if [ -n "$ARG_ERROR" ]; then
    usage
    test_result_finish FAIL "Invalid or incomplete argument: $ARG_ERROR"
fi
case "$READ_MIB" in
    ""|*[!0-9]*) test_result_finish FAIL "--read-mib must be a decimal between 1 and 64" ;;
esac
if [ "$READ_MIB" -lt 1 ] || [ "$READ_MIB" -gt 64 ]; then
    test_result_finish FAIL "--read-mib must be a decimal between 1 and 64"
fi

log_info "Suite $SUITE_NAME host=$(uname -n) kernel=$(uname -r) sd-device='$SD_DEVICE' read-mib=$READ_MIB"
for t in dd sha256sum blockdev; do
    command -v "$t" >/dev/null 2>&1 || test_result_finish SKIP "Required tool $t is not installed on this image"
done

log_info "SD cards seen in sysfs: $(sdb_list_sd_cards | tr '\n' ' ')"
log_info "Root source: $(sdb_root_source), root disk: $(sdb_root_disk)"
sd="$(sdb_select_sd_card "$SD_DEVICE")"
rc=$?
case "$rc" in
    0) ;;
    2) test_result_finish SKIP "No SD card detected (no mmc host with card type SD)" ;;
    *) test_result_finish SKIP "The only SD card is the current boot/root disk ($(sdb_root_disk)) or does not match --sd-device '$SD_DEVICE'" ;;
esac
test_result_record PASS "SD card $sd found and it is not the boot/root disk ($(sdb_root_disk))"

cdir="$(dirname "$(dirname "$(readlink -f "$(sdb_sysfs)/class/block/$sd")")")"
for f in type name manfid oemid serial date; do
    [ -r "$cdir/$f" ] && log_info "card $f=$(tr -d '\n' <"$cdir/$f")"
done
dev="$(sdb_devdir)/$sd"
if [ -b "$dev" ]; then
    test_result_record PASS "Block node $dev exists"
else
    test_result_record FAIL "Block node $dev is missing although the card is bound in sysfs"
    test_result_finish
fi

sys_sectors="$(cat "$(sdb_sysfs)/class/block/$sd/size" 2>/dev/null)"
dev_bytes="$(blockdev --getsize64 "$dev" 2>/dev/null)"
log_info "size: sysfs sectors=$sys_sectors blockdev bytes=$dev_bytes"
if [ -n "$sys_sectors" ] && [ -n "$dev_bytes" ] && [ "$dev_bytes" -gt 0 ] && [ $((sys_sectors * 512)) -eq "$dev_bytes" ]; then
    test_result_record PASS "Capacity agrees: $dev_bytes bytes"
else
    test_result_record FAIL "Capacity mismatch or zero: sysfs ${sys_sectors:-?} sectors x 512 vs blockdev ${dev_bytes:-?} bytes"
fi

if [ -n "$dev_bytes" ] && [ "$dev_bytes" -ge $((READ_MIB * 1048576)) ]; then
    blockdev --flushbufs "$dev" 2>/dev/null || true
    h1="$(dd if="$dev" bs=1M count="$READ_MIB" 2>/dev/null | sha256sum | awk '{print $1}')"
    blockdev --flushbufs "$dev" 2>/dev/null || true
    h2="$(dd if="$dev" bs=1M count="$READ_MIB" 2>/dev/null | sha256sum | awk '{print $1}')"
    empty="$(dd if=/dev/null bs=1 count=0 2>/dev/null | sha256sum | awk '{print $1}')"
    log_info "first ${READ_MIB} MiB sha256: read1=$h1 read2=$h2"
    if [ -n "$h1" ] && [ "$h1" != "$empty" ] && [ "$h1" = "$h2" ]; then
        test_result_record PASS "Two cache-flushed reads of the first $READ_MIB MiB are identical"
    else
        test_result_record FAIL "Reads of the first $READ_MIB MiB of $dev differ or returned no data (read1=$h1 read2=$h2)"
    fi
else
    test_result_record SKIP "Card smaller than $READ_MIB MiB, read check not run"
fi

if command -v blkid >/dev/null 2>&1; then
    log_info "blkid $dev: $(blkid "$dev" 2>/dev/null)"
fi
test_result_finish
