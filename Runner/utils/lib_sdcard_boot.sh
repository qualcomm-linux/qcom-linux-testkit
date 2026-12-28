#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers of the SDCard_Boot_* suites: SD card discovery (never the boot or
# root disk), boot payload resolution and image sanity checks.
# Test hooks: SDB_SYSFS (default /sys), SDB_DEV (default /dev),
# SDB_ROOT_SOURCE (root device node, default from findmnt).

sdb_sysfs() { printf '%s\n' "${SDB_SYSFS:-/sys}"; }
sdb_devdir() { printf '%s\n' "${SDB_DEV:-/dev}"; }

# sdb_part_name DISK N: partition node name (mmcblk1 -> mmcblk1p1, sda -> sda1)
sdb_part_name() {
    case "$1" in
        *[0-9]) printf '%sp%s\n' "$1" "$2" ;;
        *) printf '%s%s\n' "$1" "$2" ;;
    esac
}

# sdb_root_source: block device node holding the root filesystem
sdb_root_source() {
    srs_src="${SDB_ROOT_SOURCE:-}"
    if [ -z "$srs_src" ] && command -v findmnt >/dev/null 2>&1; then
        srs_src="$(findmnt -n -o SOURCE / 2>/dev/null)"
    fi
    if [ -z "$srs_src" ]; then
        srs_src="$(awk '$2 == "/" { print $1 }' /proc/mounts 2>/dev/null | tail -n 1)"
    fi
    case "$srs_src" in
        /dev/root|""|rootfs|overlay|/dev/disk/*)
            srs_cmd="$(sed -n 's/.*[ ^]root=\([^ ]*\).*/\1/p' /proc/cmdline 2>/dev/null)"
            case "$srs_cmd" in
                PARTUUID=*) srs_src="$(sdb_dev_by_partuuid "${srs_cmd#PARTUUID=}")" ;;
                /dev/*) srs_src="$srs_cmd" ;;
            esac
            ;;
    esac
    printf '%s\n' "$srs_src"
}

# sdb_dev_by_partuuid UUID: resolve a PARTUUID to a device node
sdb_dev_by_partuuid() {
    sdp_u="$(printf '%s' "$1" | tr 'A-F' 'a-f')"
    if [ -e "/dev/disk/by-partuuid/$sdp_u" ]; then
        readlink -f "/dev/disk/by-partuuid/$sdp_u"
        return 0
    fi
    if command -v blkid >/dev/null 2>&1; then
        blkid -t "PARTUUID=$sdp_u" -o device 2>/dev/null | head -n 1
    fi
}

# sdb_disk_of NAME: whole-disk name for a block device name or node
sdb_disk_of() {
    sdo_name="$(basename "$1")"
    sdo_sys="$(sdb_sysfs)/class/block/$sdo_name"
    if [ -e "$sdo_sys/partition" ]; then
        basename "$(dirname "$(readlink -f "$sdo_sys")")"
    else
        printf '%s\n' "$sdo_name"
    fi
}

# sdb_root_disk: whole-disk name of the root device (empty when unknown)
sdb_root_disk() {
    srd_src="$(sdb_root_source)"
    [ -n "$srd_src" ] || return 0
    sdb_disk_of "$srd_src"
}

# sdb_list_sd_cards: block names of every mmc host card whose type is SD
sdb_list_sd_cards() {
    for slc_t in "$(sdb_sysfs)"/class/mmc_host/mmc*/mmc*/type; do
        [ -f "$slc_t" ] || continue
        slc_type="$(tr -d '\n' <"$slc_t" 2>/dev/null)"
        [ "$slc_type" = "SD" ] || continue
        for slc_b in "$(dirname "$slc_t")"/block/*; do
            [ -e "$slc_b" ] || continue
            basename "$slc_b"
        done
    done
}

# sdb_select_sd_card [FORCED]: print the SD block name that is not the root
# disk. Returns 0 found, 2 no SD card at all, 3 only the root disk is an SD card.
sdb_select_sd_card() {
    ssc_root="$(sdb_root_disk)"
    ssc_all="$(sdb_list_sd_cards)"
    [ -n "$ssc_all" ] || return 2
    for ssc_c in $ssc_all; do
        if [ -n "${1:-}" ] && [ "$1" != "$ssc_c" ]; then
            continue
        fi
        if [ "$ssc_c" = "$ssc_root" ]; then
            continue
        fi
        printf '%s\n' "$ssc_c"
        return 0
    done
    return 3
}

# sdb_size_bytes FILE: size of a file in bytes
sdb_size_bytes() {
    wc -c <"$1" 2>/dev/null | tr -d ' '
}

# sdb_find_image DIR ROLE: first existing image of a role (esp, boot, rootfs)
sdb_find_image() {
    case "$2" in
        esp) sfi_names="efi.bin esp.img efi.img esp.bin" ;;
        boot) sfi_names="boot.img boot.bin" ;;
        rootfs) sfi_names="rootfs.img rootfs.ext4 rootfs.bin" ;;
        *) return 1 ;;
    esac
    for sfi_n in $sfi_names; do
        if [ -f "$1/$sfi_n" ]; then
            printf '%s\n' "$1/$sfi_n"
            return 0
        fi
    done
    return 1
}

# sdb_resolve_payload WORKDIR: sets SDB_PAYLOAD_DIR from SD_IMAGE_DIR or
# SD_IMAGE_URL (tar archive). Returns 0 ok, 2 not supplied, 1 error
# (SDB_PAYLOAD_ERR holds the reason).
sdb_resolve_payload() {
    SDB_PAYLOAD_DIR=""
    SDB_PAYLOAD_ERR=""
    export SDB_PAYLOAD_DIR SDB_PAYLOAD_ERR
    if [ -n "${SD_IMAGE_DIR:-}" ]; then
        if [ -d "$SD_IMAGE_DIR" ]; then
            SDB_PAYLOAD_DIR="$SD_IMAGE_DIR"
            return 0
        fi
        SDB_PAYLOAD_ERR="SD_IMAGE_DIR $SD_IMAGE_DIR is not a directory"
        return 2
    fi
    [ -n "${SD_IMAGE_URL:-}" ] || return 2
    srp_dir="$1/payload"
    mkdir -p "$srp_dir" || { SDB_PAYLOAD_ERR="cannot create $srp_dir"; return 1; }
    srp_arc="$1/payload.tar"
    case "$SD_IMAGE_URL" in
        file://*|/*) cp "${SD_IMAGE_URL#file://}" "$srp_arc" 2>/dev/null ;;
        *)
            if command -v wget >/dev/null 2>&1; then
                wget -q -T 60 -O "$srp_arc" "$SD_IMAGE_URL" 2>/dev/null
            elif command -v curl >/dev/null 2>&1; then
                curl -fsSL --max-time 600 -o "$srp_arc" "$SD_IMAGE_URL" 2>/dev/null
            else
                SDB_PAYLOAD_ERR="neither wget nor curl is available to fetch SD_IMAGE_URL"
                return 2
            fi
            ;;
    esac || { SDB_PAYLOAD_ERR="cannot fetch SD_IMAGE_URL $SD_IMAGE_URL"; return 1; }
    if tar -xf "$srp_arc" -C "$srp_dir" 2>/dev/null || tar -xzf "$srp_arc" -C "$srp_dir" 2>/dev/null; then
        rm -f "$srp_arc"
        SDB_PAYLOAD_DIR="$srp_dir"
        return 0
    fi
    SDB_PAYLOAD_ERR="SD_IMAGE_URL payload is not a tar or tar.gz archive"
    return 1
}

# sdb_image_magic FILE ROLE: 0 when the image header fits the role.
# esp: FAT boot sector (55 AA and FAT string); rootfs: ext superblock magic
# EF53 when the image is ext, other roles are not inspected.
sdb_image_magic() {
    sim_f="$1"
    case "$2" in
        esp)
            sim_sig="$(dd if="$sim_f" bs=1 skip=510 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')"
            [ "$sim_sig" = "55aa" ] || return 1
            sim_a="$(dd if="$sim_f" bs=1 skip=54 count=3 2>/dev/null | tr -d '\000')"
            sim_b="$(dd if="$sim_f" bs=1 skip=82 count=3 2>/dev/null | tr -d '\000')"
            [ "$sim_a" = "FAT" ] || [ "$sim_b" = "FAT" ]
            ;;
        rootfs)
            sim_m="$(dd if="$sim_f" bs=1 skip=1080 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')"
            [ "$sim_m" = "53ef" ]
            ;;
        *) return 0 ;;
    esac
}
