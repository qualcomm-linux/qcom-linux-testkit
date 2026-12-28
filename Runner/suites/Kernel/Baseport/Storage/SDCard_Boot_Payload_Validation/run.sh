#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# SDCard_Boot_Payload_Validation: non-destructive check of the SD boot payload
# (SD_IMAGE_DIR or SD_IMAGE_URL): the ESP, boot and rootfs images exist, are
# not empty, the ESP is a FAT image, the optional SHA256SUMS manifest holds,
# and the images fit the default GPT layout of SDCard_Boot_Validation and the
# card, when one is present.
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

SUITE_NAME="SDCard_Boot_Payload_Validation"
TESTNAME="$SUITE_NAME"
SD_IMAGE_DIR="${SD_IMAGE_DIR:-}"
SD_IMAGE_URL="${SD_IMAGE_URL:-}"
SD_DEVICE="${SD_DEVICE:-}"
ESP_MIB="${ESP_MIB:-256}"
BOOT_MIB="${BOOT_MIB:-1024}"
export SD_IMAGE_DIR SD_IMAGE_URL

usage() {
    cat >&2 <<USAGE
Usage: $0 [--image-dir DIR] [--esp-mib N] [--boot-mib N] [--sd-device NAME] [--result-name NAME]
  Payload: DIR (or SD_IMAGE_URL, a tar archive) with efi.bin|esp.img,
  boot.img and rootfs.img|rootfs.ext4, optional SHA256SUMS.
SKIP when no payload is supplied. Read-only.
USAGE
}

ARG_ERROR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --image-dir|--esp-mib|--boot-mib|--sd-device|--result-name)
            if [ $# -lt 2 ]; then ARG_ERROR="Missing value for $1"; break; fi
            case "$1" in
                --image-dir) SD_IMAGE_DIR="$2" ;;
                --esp-mib) ESP_MIB="$2" ;;
                --boot-mib) BOOT_MIB="$2" ;;
                --sd-device) SD_DEVICE="$2" ;;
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
WORK="$PWD/results"
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

if [ -n "$ARG_ERROR" ]; then
    usage
    test_result_finish FAIL "Invalid or incomplete argument: $ARG_ERROR"
fi
for v in "$ESP_MIB" "$BOOT_MIB"; do
    case "$v" in
        ""|*[!0-9]*) test_result_finish FAIL "--esp-mib and --boot-mib must be decimals (got '$v')" ;;
    esac
done
mkdir -p "$WORK" || test_result_finish FAIL "Cannot create $WORK"

log_info "Suite $SUITE_NAME host=$(uname -n) image-dir='$SD_IMAGE_DIR' image-url='$SD_IMAGE_URL' esp=${ESP_MIB}MiB boot=${BOOT_MIB}MiB"
sdb_resolve_payload "$WORK"
rc=$?
if [ "$rc" = 1 ]; then
    test_result_finish FAIL "SD image payload: $SDB_PAYLOAD_ERR"
elif [ "$rc" = 2 ]; then
    test_result_finish SKIP "SD image payload absent: ${SDB_PAYLOAD_ERR:-set SD_IMAGE_DIR or SD_IMAGE_URL}"
fi
log_info "Payload directory: $SDB_PAYLOAD_DIR"
find "$SDB_PAYLOAD_DIR" -maxdepth 1 -type f 2>&1 | head -n 40

total=0
for role in esp boot rootfs; do
    img="$(sdb_find_image "$SDB_PAYLOAD_DIR" "$role")" || {
        test_result_record FAIL "Payload has no $role image in $SDB_PAYLOAD_DIR"
        continue
    }
    sz="$(sdb_size_bytes "$img")"
    log_info "$role image $img size=$sz"
    if [ "${sz:-0}" -gt 0 ]; then
        test_result_record PASS "$role image $img is not empty ($sz bytes)"
        total=$((total + sz))
    else
        test_result_record FAIL "$role image $img is empty"
        continue
    fi
    case "$role" in
        esp)
            if sdb_image_magic "$img" esp; then
                test_result_record PASS "ESP image has a FAT boot sector (55AA and FAT string)"
            else
                test_result_record FAIL "ESP image $img has no FAT boot sector"
            fi
            [ "$sz" -le $((ESP_MIB * 1048576)) ] || test_result_record FAIL "ESP image ($sz bytes) does not fit ${ESP_MIB} MiB"
            ;;
        boot)
            [ "$sz" -le $((BOOT_MIB * 1048576)) ] || test_result_record FAIL "boot image ($sz bytes) does not fit ${BOOT_MIB} MiB"
            ;;
        rootfs)
            if sdb_image_magic "$img" rootfs; then
                log_info "rootfs image carries the ext2/3/4 superblock magic"
            else
                log_info "rootfs image has no ext superblock magic (sparse or other format)"
            fi
            ;;
    esac
done

for m in SHA256SUMS sha256sums.txt; do
    if [ -f "$SDB_PAYLOAD_DIR/$m" ] && command -v sha256sum >/dev/null 2>&1; then
        if (cd "$SDB_PAYLOAD_DIR" && sha256sum -c "$m") >"$WORK/sha256sum.log" 2>&1; then
            test_result_record PASS "Manifest $m verifies"
        else
            tail -n 20 "$WORK/sha256sum.log"
            test_result_record FAIL "Manifest $m does not verify (see lines above)"
        fi
    fi
done

sd="$(sdb_select_sd_card "$SD_DEVICE")"
if [ -n "$sd" ] && command -v blockdev >/dev/null 2>&1; then
    cb="$(blockdev --getsize64 "$(sdb_devdir)/$sd" 2>/dev/null)"
    need=$(( (ESP_MIB + BOOT_MIB + 2) * 1048576 ))
    rsz="$(sdb_size_bytes "$(sdb_find_image "$SDB_PAYLOAD_DIR" rootfs)")"
    log_info "SD card $sd capacity=$cb, layout needs=$((need + ${rsz:-0}))"
    if [ -n "$cb" ] && [ "$cb" -ge $((need + ${rsz:-0})) ]; then
        test_result_record PASS "SD card $sd ($cb bytes) can hold the layout and the rootfs image"
    else
        test_result_record FAIL "SD card $sd (${cb:-?} bytes) is too small for the layout plus the rootfs image ($((need + ${rsz:-0})) bytes)"
    fi
else
    log_info "No usable SD card, capacity fit not checked"
fi
test_result_finish
