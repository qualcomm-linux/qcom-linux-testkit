#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for the SystemReady_ACS suites. They run in the Linux of Arm's
# SystemReady DT ACS live image, after its automated run has stored the logs
# on the BOOT_ACS partition and parsed them into acs_results/acs_summary.
# Requires functestlib.sh (logging, run_with_bounded_timeout,
# test_result_record).
# shellcheck disable=SC2034 # The ACS_* results are read by the suite runners.

# Locations the ACS init scripts leave the results in, newest layout first.
ACS_RESULTS_FIXED_DIRS="/mnt/acs_results_template/acs_results /mnt/acs_results"
ACS_RESULTS=""
ACS_RESULTS_CHECKED=""
ACS_RESULTS_MOUNT=""
ACS_RESULTS_STATUS=""
ACS_FAILURE=""

# acs_results_checked_add <location>
# Append one location to the comma-separated list printed when none holds results.
acs_results_checked_add() {
    if [ -n "$ACS_RESULTS_CHECKED" ]; then
        ACS_RESULTS_CHECKED="$ACS_RESULTS_CHECKED, $1"
    else
        ACS_RESULTS_CHECKED="$1"
    fi
}

# acs_results_locate <explicit-dir-or-empty> <scratch-dir>
# Select the acs_results directory: the explicit one when given, else the
# fixed locations, else acs_results_template/acs_results or acs_results on
# the BOOT_ACS partition. An unmounted BOOT_ACS partition is mounted
# read-only below <scratch-dir>; acs_results_release unmounts it.
# Sets ACS_RESULTS, ACS_RESULTS_CHECKED, ACS_RESULTS_MOUNT and
# ACS_RESULTS_STATUS (the return status). Call directly, not in a command
# substitution. Returns 0 when found, 1 when no location holds results, 2
# when the explicit directory does not exist.
acs_results_locate() {
    acs_results_search "$@"
    ACS_RESULTS_STATUS=$?
    return "$ACS_RESULTS_STATUS"
}

# acs_results_search <explicit-dir-or-empty> <scratch-dir>
# The search of acs_results_locate.
acs_results_search() {
    arl_explicit=$1
    arl_scratch=$2
    ACS_RESULTS=""
    ACS_RESULTS_CHECKED=""
    if [ -n "$arl_explicit" ]; then
        acs_results_checked_add "$arl_explicit"
        if [ -d "$arl_explicit" ]; then
            ACS_RESULTS=$arl_explicit
            log_info "ACS results: $ACS_RESULTS (from --results)"
            return 0
        fi
        return 2
    fi
    for arl_dir in $ACS_RESULTS_FIXED_DIRS; do
        acs_results_checked_add "$arl_dir"
        if [ -d "$arl_dir" ]; then
            ACS_RESULTS=$arl_dir
            log_info "ACS results: $ACS_RESULTS (fixed ACS location)"
            return 0
        fi
    done
    arl_device=""
    if command -v blkid >/dev/null 2>&1; then
        arl_device=$(blkid -L BOOT_ACS 2>/dev/null || true)
    fi
    if [ -z "$arl_device" ] && command -v findfs >/dev/null 2>&1; then
        arl_device=$(findfs LABEL=BOOT_ACS 2>/dev/null || true)
    fi
    if [ -z "$arl_device" ] || [ ! -b "$arl_device" ]; then
        acs_results_checked_add "BOOT_ACS partition (no block device labelled BOOT_ACS)"
        return 1
    fi
    arl_real=$(readlink -f "$arl_device" 2>/dev/null || printf '%s\n' "$arl_device")
    arl_mount=$(awk -v a="$arl_device" -v b="$arl_real" '$1 == a || $1 == b { print $2; exit }' /proc/mounts 2>/dev/null)
    if [ -n "$arl_mount" ]; then
        log_info "BOOT_ACS partition $arl_device is mounted at $arl_mount"
    else
        arl_mount="$arl_scratch/boot_acs"
        if ! mkdir -p "$arl_mount" || ! mount -o ro "$arl_device" "$arl_mount"; then
            acs_results_checked_add "BOOT_ACS partition $arl_device (read-only mount at $arl_mount failed)"
            return 1
        fi
        ACS_RESULTS_MOUNT=$arl_mount
        log_info "Mounted BOOT_ACS partition $arl_device read-only at $arl_mount"
    fi
    for arl_dir in "$arl_mount/acs_results_template/acs_results" "$arl_mount/acs_results"; do
        acs_results_checked_add "$arl_dir (BOOT_ACS $arl_device)"
        if [ -d "$arl_dir" ]; then
            ACS_RESULTS=$arl_dir
            log_info "ACS results: $ACS_RESULTS"
            return 0
        fi
    done
    return 1
}

# acs_results_release
# Unmount the BOOT_ACS partition when acs_results_locate mounted it.
# Returns 1 when the partition stays mounted.
acs_results_release() {
    [ -n "$ACS_RESULTS_MOUNT" ] || return 0
    if ! umount "$ACS_RESULTS_MOUNT"; then
        log_error "Cannot unmount the BOOT_ACS partition at $ACS_RESULTS_MOUNT"
        return 1
    fi
    log_info "Unmounted the BOOT_ACS partition from $ACS_RESULTS_MOUNT"
    rmdir "$ACS_RESULTS_MOUNT" 2>/dev/null || true
    ACS_RESULTS_MOUNT=""
    return 0
}

# acs_suite_cleanup
# TEST_RESULT_CLEANUP of the SystemReady_ACS suites: stop the report parser
# if it still runs, then release the BOOT_ACS mount. Returns 1 when either fails.
acs_suite_cleanup() {
    asc_status=0
    bounded_timeout_cancel || asc_status=1
    acs_results_release || asc_status=1
    return "$asc_status"
}

# acs_results_prepare <explicit-dir-or-empty> <scratch-dir>
# Locate the results, unless acs_results_locate already ran, and require the
# parsed summary the ACS writes when its automated run finished. On failure
# set ACS_FAILURE to the reason and return 1.
acs_results_prepare() {
    [ -n "$ACS_RESULTS_STATUS" ] || acs_results_locate "$1" "$2"
    arp_status=$ACS_RESULTS_STATUS
    if [ "$arp_status" -eq 2 ]; then
        ACS_FAILURE="Selected --results=$1 is not a directory, provide the acs_results directory of a completed ACS run"
        return 1
    fi
    if [ "$arp_status" -ne 0 ]; then
        ACS_FAILURE="No ACS results found, checked: $ACS_RESULTS_CHECKED. Run this suite in the Arm SystemReady DT ACS Linux after its automated run, or pass --results"
        return 1
    fi
    if ! acs_results_complete "$ACS_RESULTS"; then
        ACS_FAILURE="ACS did not finish: $ACS_RESULTS has no acs_summary/acs_jsons/merged_results.json, the ACS log parser did not complete"
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        ACS_FAILURE="python3 is missing, the Arm ACS Linux ships it for its log parser, check that the target booted the ACS image"
        return 1
    fi
    return 0
}

# acs_results_complete <acs_results>
# Returns 0 when the ACS log parser wrote its merged summary.
acs_results_complete() {
    [ -d "$1/acs_summary/acs_jsons" ] && [ -r "$1/acs_summary/acs_jsons/merged_results.json" ]
}

# acs_firmware_fingerprint_check <fingerprint>
# Compare the SMBIOS BIOS version of the running firmware with the build
# fingerprint. Prints the version read. Returns 0 when it contains the
# fingerprint, 1 when it does not, 2 when the version is unreadable.
acs_firmware_fingerprint_check() {
    afc_file=/sys/class/dmi/id/bios_version
    if [ ! -r "$afc_file" ]; then
        log_info "SMBIOS BIOS version: $afc_file unreadable"
        return 2
    fi
    afc_version=$(cat "$afc_file" 2>/dev/null)
    log_info "SMBIOS BIOS version: ${afc_version:-empty}, expected fingerprint: $1"
    case "$afc_version" in
        *"$1"*)
            return 0
            ;;
    esac
    return 1
}

# acs_results_dump_archive <acs_results> <output-dir>
# Print a gzip tarball of the results, without the linux_dump/firmware copy
# of /sys/firmware, base64 encoded between the lines
# "SYSTEMREADY-ACS-ARCHIVE-BEGIN <name> <bytes> <sha256>" and
# "SYSTEMREADY-ACS-ARCHIVE-END", so a host can rebuild it from the console
# log. Keeps the archive in <output-dir>. On failure set ACS_FAILURE and
# return 1.
acs_results_dump_archive() {
    for arda_tool in tar gzip base64 sha256sum; do
        if ! command -v "$arda_tool" >/dev/null 2>&1; then
            ACS_FAILURE="Archive dump needs $arda_tool, absent from this image"
            return 1
        fi
    done
    arda_top=$(dirname "$1")
    arda_base=$(basename "$1")
    arda_archive="$2/acs_results.tar.gz"
    if ! tar -C "$arda_top" -czf "$arda_archive" --exclude="$arda_base/linux_dump/firmware" "$arda_base"; then
        ACS_FAILURE="Cannot archive $1 into $arda_archive"
        return 1
    fi
    arda_bytes=$(wc -c <"$arda_archive" | tr -d '[:space:]')
    arda_sum=$(sha256sum "$arda_archive" | awk '{ print $1 }')
    printf 'SYSTEMREADY-ACS-ARCHIVE-BEGIN %s %s %s\n' "$(basename "$arda_archive")" "$arda_bytes" "$arda_sum"
    if ! base64 "$arda_archive"; then
        printf 'SYSTEMREADY-ACS-ARCHIVE-END\n'
        ACS_FAILURE="Cannot base64 encode $arda_archive"
        return 1
    fi
    printf 'SYSTEMREADY-ACS-ARCHIVE-END\n'
    log_info "Archived $1 as $arda_archive, $arda_bytes bytes, SHA256 $arda_sum"
    return 0
}

# acs_case_record <PASS|FAIL|SKIP> <case-or-dash> <detail> <cases-result-file>
# Record one ACS verdict. A named case also gets its own "<case> <verdict>"
# line in <cases-result-file>; "-" is a verdict of the suite as a whole.
acs_case_record() {
    acr_verdict=$1
    case "$acr_verdict" in
        PASS|FAIL|SKIP)
            ;;
        *)
            acr_verdict=FAIL
            set -- FAIL "$2" "unrecognized parser verdict $1: $3" "$4"
            ;;
    esac
    if [ "$2" = - ]; then
        test_result_record "$acr_verdict" "$3"
        return
    fi
    test_result_record "$acr_verdict" "$2: $3"
    printf '%s %s\n' "$2" "$acr_verdict" >>"$4"
}

# acs_report_import <output-dir> <cases-result-file> <parser arguments>...
# Run systemready_acs_report.py with a 300 s bound and record every case it
# reports. On failure set ACS_FAILURE to the parser's reason and return 1.
acs_report_import() {
    ari_out=$1
    ari_cases=$2
    shift 2
    run_with_bounded_timeout 300 python3 "$TOOLS/systemready_acs_report.py" "$@" >"$ari_out/parser.log" 2>&1
    ari_status=$?
    log_file_with_label ACS-report "$ari_out/parser.log"
    if [ "$ari_status" -ne 0 ] || [ ! -s "$ari_out/cases.tsv" ]; then
        ari_reason=$(tail -n 1 "$ari_out/parser.log" 2>/dev/null)
        [ "${BOUNDED_TIMEOUT_EXPIRED:-0}" = 1 ] && ari_reason="parser exceeded 300 s"
        ACS_FAILURE="${ari_reason:-parser status=$ari_status}, inspect $ari_out/parser.log"
        return 1
    fi
    ari_tab=$(printf '\t')
    while IFS="$ari_tab" read -r ari_verdict ari_name ari_detail; do
        acs_case_record "$ari_verdict" "$ari_name" "$ari_detail" "$ari_cases"
    done <"$ari_out/cases.tsv"
    log_file_with_label ACS-summary "$ari_out/summary.txt"
    return 0
}
