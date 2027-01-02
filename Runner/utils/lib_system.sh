#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Common helpers for System/Yocto userspace validation tests.
#
# This library intentionally keeps framework-level helpers in functestlib.sh
# and provides System-suite specific helpers here. Current users include
# EFI_Variable_Validation.

# ---------------------------------------------------------------------------
# Default EFI constants
# ---------------------------------------------------------------------------

: "${EFI_GLOBAL_GUID:=8be4df61-93ca-11d2-aa0d-00e098032b8c}"
: "${OS_TRIAL_BOOT_STATUS_VAR:=${EFI_GLOBAL_GUID}-OsTrialBootStatus}"
: "${OS_INDICATIONS_SUPPORTED_VAR:=${EFI_GLOBAL_GUID}-OsIndicationsSupported}"
: "${EFIVARFS_PATH:=/sys/firmware/efi/efivars}"
: "${EFIVARFS_RESTORE_RO:=0}"

# ---------------------------------------------------------------------------
# Generic System-suite result helpers
# ---------------------------------------------------------------------------

# Return the active result file path.
# Prefer RES_FILE from the testcase; fallback to TESTNAME.res when available.
system_result_file() {
    if [ -n "${RES_FILE:-}" ]; then
        printf '%s\n' "$RES_FILE"
        return 0
    fi

    if [ -n "${TESTNAME:-}" ]; then
        printf './%s.res\n' "$TESTNAME"
        return 0
    fi

    printf './UnknownTest.res\n'
    return 0
}

# Write the final testcase result and exit cleanly.
# This keeps PASS/FAIL/SKIP exits consistent across System-suite tests.
system_write_result_and_exit() {
    result="$1"
    message="$2"
    result_file="$(system_result_file)"

    case "$result" in
        PASS)
            log_pass "$message"
            ;;
        FAIL)
            log_fail "$message"
            ;;
        SKIP)
            log_skip "$message"
            ;;
        *)
            log_fail "${TESTNAME:-UnknownTest}, invalid result requested: $result"
            result="FAIL"
            ;;
    esac

    echo "${TESTNAME:-UnknownTest} $result" > "$result_file"
    exit 0
}

# Complete the test as PASS with the common completion log.
# Used when mandatory validation passed and only optional platform-specific
# checks are unavailable.
system_finish_pass() {
    message="$1"
    result_file="$(system_result_file)"

    log_pass "$message"
    echo "${TESTNAME:-UnknownTest} PASS" > "$result_file"

    if [ -n "${TESTNAME:-}" ]; then
        log_info "------------------- Completed ${TESTNAME} Testcase ----------------------------"
    fi

    exit 0
}

# ---------------------------------------------------------------------------
# Generic System-suite log helpers
# ---------------------------------------------------------------------------

# Return success when the given value is an unsigned integer.
system_is_uint() {
    case "$1" in
        ""|*[!0-9]*)
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

# Log the first N lines from a file with a stable prefix.
# Usage:
# system_log_file_excerpt "efivar-list" "./efi_vars.list" 40
system_log_file_excerpt() {
    log_prefix="$1"
    log_file="$2"
    log_lines="${3:-40}"

    if ! system_is_uint "$log_lines"; then
        log_lines=40
    fi

    if [ ! -f "$log_file" ]; then
        log_warn "Log file not found for excerpt: $log_file"
        return 1
    fi

    sed -n "1,${log_lines}p" "$log_file" | while IFS= read -r line; do
        [ -n "$line" ] || continue
        log_info "[${log_prefix}] $line"
    done

    return 0
}

# Require a fixed string to be present in a file.
system_require_grep_in_file() {
    pattern="$1"
    file_path="$2"
    fail_msg="$3"

    if grep -Fq "$pattern" "$file_path"; then
        return 0
    fi

    log_fail "$fail_msg"
    return 1
}

# ---------------------------------------------------------------------------
# EFI variable validation helpers
# ---------------------------------------------------------------------------

# efi_variable_file_path <GUID-Name>
# Return the Name-GUID efivarfs path. Preserve hyphens in variable names and
# keep diagnostics on stderr for command-substitution callers.
efi_variable_file_path() {
    evfp_variable="$1"

    case "$evfp_variable" in
        ????????-????-????-????-????????????-?*)
            ;;
        *)
            printf '%s\n' "Expected an EFI variable in GUID-Name format" >&2
            return 1
            ;;
    esac

    evfp_name="${evfp_variable#????????-????-????-????-????????????-}"
    evfp_guid="${evfp_variable%"-$evfp_name"}"
    case "$evfp_guid" in
        *[!0-9a-fA-F-]*)
            printf '%s\n' "Invalid EFI variable GUID: $evfp_guid" >&2
            return 1
            ;;
    esac
    case "$evfp_name" in
        */*)
            printf '%s\n' "EFI variable names cannot contain a path separator" >&2
            return 1
            ;;
    esac

    printf '%s/%s-%s\n' "${EFIVARFS_PATH%/}" "$evfp_name" "$evfp_guid"
}

# efi_log_variable_file_state <GUID-Name> [raw-log]
# Log the actual efivarfs node and optional bounded raw read, including the
# four attribute bytes. Diagnostic failures never replace the suite verdict.
efi_log_variable_file_state() {
    elvfs_variable="$1"
    elvfs_raw_log="${2:-}"
    elvfs_file="$(efi_variable_file_path "$elvfs_variable")" || return 0

    if [ -e "$elvfs_file" ]; then
        log_info "efivarfs node exists: $elvfs_file"

        if command -v print_path_meta >/dev/null 2>&1; then
            print_path_meta "$elvfs_file" 2>/dev/null |
                while IFS= read -r elvfs_line || [ -n "$elvfs_line" ]; do
                    [ -n "$elvfs_line" ] || continue
                    log_info "[efivarfs-node] $elvfs_line"
                done
        fi

        if command -v lsattr >/dev/null 2>&1; then
            lsattr "$elvfs_file" 2>/dev/null |
                while IFS= read -r elvfs_line || [ -n "$elvfs_line" ]; do
                    [ -n "$elvfs_line" ] || continue
                    log_info "[efivarfs-attr] $elvfs_line"
                done
        fi
    else
        log_info "efivarfs node is absent: $elvfs_file"
    fi

    [ -n "$elvfs_raw_log" ] || return 0
    if ! printf 'variable=%s\nnode=%s\n' \
            "$elvfs_variable" "$elvfs_file" > "$elvfs_raw_log"; then
        log_warn "Could not retain EFI raw diagnostics: $elvfs_raw_log"
        return 0
    fi

    if [ ! -e "$elvfs_file" ]; then
        printf '%s\n' "raw_read=unavailable, efivarfs node is absent" >> "$elvfs_raw_log"
    elif ! command -v od >/dev/null 2>&1; then
        printf '%s\n' "raw_read=unavailable, optional od tool is missing" >> "$elvfs_raw_log"
    else
        printf '%s\n' "Raw bytes include four attribute bytes, capped at 256 bytes:" >> "$elvfs_raw_log"
        if run_with_managed_timeout 5 . efi-variable-raw \
                od -An -tx1 -v -N 256 "$elvfs_file" >> "$elvfs_raw_log" 2>&1; then
            elvfs_raw_status=0
        else
            elvfs_raw_status=$?
        fi
        printf 'raw_read_exit_status=%s\n' "$elvfs_raw_status" >> "$elvfs_raw_log"
    fi

    system_log_file_excerpt "efivarfs-raw" "$elvfs_raw_log" 40
    return 0
}

# Prepare OsTrialBootStatus payload.
# Expected payload:
# 01 77 01 00 00 00 00 00
#
# Caller must define:
# EFI_DATA_FILE
efi_write_trial_boot_status_payload() {
    if [ -z "${EFI_DATA_FILE:-}" ]; then
        log_fail "EFI_DATA_FILE is not set"
        return 1
    fi

    : > "$EFI_DATA_FILE" || return 1
    printf '\001\167\001\000\000\000\000\000' > "$EFI_DATA_FILE" || return 1

    return 0
}

# Require OsTrialBootStatus payload bytes in efivar print output.
efi_require_trial_boot_status_payload() {
    file_path="$1"
    expected_desc="$2"

    if grep -Eq '01[[:space:]]+77[[:space:]]+01[[:space:]]+00[[:space:]]+00[[:space:]]+00[[:space:]]+00[[:space:]]+00' "$file_path"; then
        return 0
    fi

    log_fail "EFI variable payload does not match expected value, required ${expected_desc}"
    return 1
}

# Require OsIndicationsSupported expected value.
# Current expected value:
# 04 00 00 00 00 00 00 00
#
# This helper returns failure but does not write testcase result. Callers can
# decide whether a mismatch is fatal or only a warning.
efi_require_os_indications_supported_value() {
    file_path="$1"

    if grep -Eq '04[[:space:]]+00[[:space:]]+00[[:space:]]+00[[:space:]]+00[[:space:]]+00[[:space:]]+00[[:space:]]+00' "$file_path"; then
        return 0
    fi

    log_fail "OsIndicationsSupported value does not match expected value, required 04 00 00 00 00 00 00 00"
    return 1
}

# Detect efivar command failures that indicate firmware/runtime EFI variable
# services are not implemented or not supported on this platform.
efi_error_is_unsupported() {
    log_file="$1"

    grep -Eiq \
        'Function not implemented|Operation not supported|not supported|Invalid argument' \
        "$log_file"
}

# Detect efivar write failures that indicate the platform exposes EFI variables
# in read-only or write-restricted mode.
efi_error_is_write_restricted() {
    log_file="$1"

    grep -Eiq \
        'Read-only file system|Permission denied|Operation not permitted|write protected' \
        "$log_file"
}

# Check whether efivarfs is currently mounted.
# Prefer partition_mount_exists from functestlib.sh when available, with a
# /proc/mounts fallback.
efi_mount_exists() {
    if command -v partition_mount_exists >/dev/null 2>&1; then
        partition_mount_exists "$EFIVARFS_PATH"
        return $?
    fi

    awk -v p="$EFIVARFS_PATH" '
        $2 == p { found=1; exit }
        END { exit(found ? 0 : 1) }
    ' /proc/mounts 2>/dev/null
}

# Return efivarfs mount options.
# Prefer partition_get_mount_options from functestlib.sh when available.
efi_mount_options() {
    opts=""

    if command -v partition_get_mount_options >/dev/null 2>&1; then
        opts="$(partition_get_mount_options "$EFIVARFS_PATH" 2>/dev/null || true)"
    fi

    if [ -z "$opts" ]; then
        opts="$(
            awk -v p="$EFIVARFS_PATH" '$2 == p { print $4; exit }' /proc/mounts 2>/dev/null
        )"
    fi

    printf '%s\n' "$opts"
}

# Check whether efivarfs is mounted read-write.
efi_mount_is_rw() {
    opts="$(efi_mount_options)"

    printf '%s\n' "$opts" | grep -Eq '(^|,)rw(,|$)'
}

# Restore efivarfs to read-only when this test temporarily remounted it
# read-write. This prevents leaving the target in a different mount state.
efi_restore_efivarfs_ro() {
    if [ "$EFIVARFS_RESTORE_RO" != "1" ]; then
        return 0
    fi

    log_info "Restoring efivarfs mount to read-only"

    if mount -o remount,ro "$EFIVARFS_PATH" >/dev/null 2>&1; then
        log_info "efivarfs restored to read-only"
        EFIVARFS_RESTORE_RO=0
        return 0
    fi

    if mount -t efivarfs -o remount,ro efivarfs "$EFIVARFS_PATH" >/dev/null 2>&1; then
        log_info "efivarfs restored to read-only"
        EFIVARFS_RESTORE_RO=0
        return 0
    fi

    log_warn "Could not restore efivarfs to read-only"
    return 1
}

# Install cleanup trap for efivarfs remount restore.
# Call this from EFI tests before attempting temporary remount,rw.
efi_install_restore_trap() {
    trap efi_restore_efivarfs_ro EXIT HUP INT TERM
}

# Try to temporarily remount efivarfs read-write.
#
# Return 0 only if efivarfs becomes read-write.
# If this function changes efivarfs from ro to rw, it sets EFIVARFS_RESTORE_RO=1
# so efi_restore_efivarfs_ro can restore the original read-only state.
#
# Caller may define:
# EFI_REMOUNT_LOG
efi_try_remount_rw() {
    remount_log="${EFI_REMOUNT_LOG:-./efi_efivarfs_remount.log}"

    : > "$remount_log" 2>/dev/null || true

    if efi_mount_is_rw; then
        log_info "efivarfs is already mounted read-write"
        return 0
    fi

    if ! efi_mount_exists; then
        log_warn "efivarfs is not listed as a mounted filesystem"
        return 1
    fi

    log_warn "efivarfs is mounted read-only, attempting temporary remount as read-write"

    if mount -o remount,rw "$EFIVARFS_PATH" > "$remount_log" 2>&1; then
        if efi_mount_is_rw; then
            EFIVARFS_RESTORE_RO=1
            log_pass "efivarfs remounted read-write"
            return 0
        fi
    fi

    if mount -t efivarfs -o remount,rw efivarfs "$EFIVARFS_PATH" >> "$remount_log" 2>&1; then
        if efi_mount_is_rw; then
            EFIVARFS_RESTORE_RO=1
            log_pass "efivarfs remounted read-write"
            return 0
        fi
    fi

    log_warn "efivarfs remount read-write failed"
    system_log_file_excerpt "efivarfs-remount" "$remount_log" 40
    return 1
}

# Check whether an EFI variable was reported by efivar -l.
#
# Caller must define:
# EFI_LIST_LOG
efi_variable_list_contains() {
    var_name="$1"

    if [ -z "${EFI_LIST_LOG:-}" ]; then
        log_warn "EFI_LIST_LOG is not set"
        return 1
    fi

    grep -Fxq "$var_name" "$EFI_LIST_LOG" 2>/dev/null
}

# efi_read_text_variable <name> <efivarfs-directory>
# Read one text variable without mounting or writing efivarfs. Skip the four
# attribute bytes from the kernel ABI, not a formatted efivar hexdump. Return
# 2 for absent/ambiguous/unreadable or non-text data. Stdout is payload only.
efi_read_text_variable() {
    ertv_name="$1"
    ertv_root="$2"
    ertv_file=""
    ertv_count=0
    for ertv_candidate in "$ertv_root/$ertv_name"-*; do
        [ -f "$ertv_candidate" ] || continue
        ertv_file="$ertv_candidate"
        ertv_count=$((ertv_count + 1))
    done
    [ "$ertv_count" -eq 1 ] && [ -r "$ertv_file" ] || return 2
    # Bound reads and reject oversized, truncated or binary payloads rather
    # than interpreting them as boot selectors. No UTF-16 guessing.
    ertv_size="$(wc -c <"$ertv_file")" || return 2
    [ "$ertv_size" -gt 4 ] && [ "$ertv_size" -le 4096 ] || return 2
    ertv_bytes="$(dd if="$ertv_file" bs=1 skip=4 count=4092 2>/dev/null | od -An -tu1 -v)" || return 2
    printf '%s\n' "$ertv_bytes" | awk '
        { for (i = 1; i <= NF; i++) {
            if ($i == 0) { ended = 1; continue }
            if (ended || $i < 32 || $i > 126) exit 1
        } }
    ' || return 2
    dd if="$ertv_file" bs=1 skip=4 count=4092 2>/dev/null | tr -d '\000'
}

# Find one EFI variable by its name suffix and print its GUID-qualified name.
# Args:
#   $1 - EFI variable name without the GUID, for example VendorDtbOverlays
#   $2 - file that receives efivar list output
# Diagnostic output is written to stderr so command-substitution callers only
# receive the variable name.
efi_find_variable_by_name() {
    efvbn_name="$1"
    efvbn_log_file="$2"
    efvbn_matches=""
    efvbn_count=0

    if [ -z "$efvbn_name" ] || [ -z "$efvbn_log_file" ]; then
        printf '%s\n' "efi_find_variable_by_name requires variable name and log file" >&2
        return 1
    fi

    if ! command -v efivar >/dev/null 2>&1; then
        printf '%s\n' "efivar command is unavailable" >&2
        return 1
    fi

    if ! efivar -l > "$efvbn_log_file" 2>&1; then
        printf '%s\n' "efivar could not list EFI variables" >&2
        return 1
    fi

    efvbn_matches="$(awk -v suffix="-$efvbn_name" '
        length($0) > length(suffix) && substr($0, length($0) - length(suffix) + 1) == suffix {
            print
        }
    ' "$efvbn_log_file")"
    efvbn_count="$(printf '%s\n' "$efvbn_matches" | awk 'NF { count++ } END { print count + 0 }')"

    if [ "$efvbn_count" -ne 1 ]; then
        printf '%s\n' "Expected one EFI variable named $efvbn_name, found $efvbn_count" >&2
        return 1
    fi

    printf '%s\n' "$efvbn_matches"
    return 0
}

# Return success when an EFI variable printout contains a text payload.
# Args:
#   $1 - EFI variable name in GUID-Name form
#   $2 - expected text payload, without a trailing newline
#   $3 - file that receives efivar print output
efi_text_variable_matches() {
    etvm_var_name="$1"
    etvm_value="$2"
    etvm_log_file="$3"
    etvm_data_file=""
    etvm_expected_bytes=""
    etvm_expected_pattern=""

    if [ -z "$etvm_var_name" ] || [ -z "$etvm_value" ] || [ -z "$etvm_log_file" ]; then
        log_warn "efi_text_variable_matches requires variable name, value, and log file"
        return 1
    fi

    if ! command -v efivar >/dev/null 2>&1; then
        log_warn "efivar command is unavailable"
        return 1
    fi

    if ! efivar -n "$etvm_var_name" -p > "$etvm_log_file" 2>&1; then
        return 1
    fi

    etvm_data_file="$(mktemp "${TMPDIR:-/tmp}/efivar_payload.XXXXXX" 2>/dev/null || true)"
    if [ -z "$etvm_data_file" ]; then
        log_warn "Could not create temporary EFI variable payload"
        return 1
    fi

    if ! printf '%s' "$etvm_value" > "$etvm_data_file"; then
        log_warn "Could not write temporary EFI variable payload"
        rm -f "$etvm_data_file"
        return 1
    fi

    etvm_expected_bytes="$(od -An -tx1 -v "$etvm_data_file" 2>/dev/null | tr '\n' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')"
    rm -f "$etvm_data_file"

    if [ -z "$etvm_expected_bytes" ]; then
        log_warn "Could not derive EFI variable payload bytes"
        return 1
    fi

    etvm_expected_pattern="$(printf '%s\n' "$etvm_expected_bytes" | sed 's/ /[[:space:]][[:space:]]*/g')"
    grep -Eq "$etvm_expected_pattern" "$etvm_log_file"
}

# Write a text payload to an EFI variable and verify its printed byte value.
# Args:
#   $1 - EFI variable name in GUID-Name form
#   $2 - text payload, written without a trailing newline
#   $3 - file that receives efivar write and print output
# The caller is responsible for arranging efi_restore_efivarfs_ro during
# cleanup when efi_try_remount_rw changes the mount state.
efi_write_text_variable() {
    ewtv_var_name="$1"
    ewtv_value="$2"
    ewtv_log_file="$3"
    ewtv_data_file=""

    if [ -z "$ewtv_var_name" ] || [ -z "$ewtv_value" ] || [ -z "$ewtv_log_file" ]; then
        log_warn "efi_write_text_variable requires variable name, value, and log file"
        return 1
    fi

    if ! command -v efivar >/dev/null 2>&1; then
        log_warn "efivar command is unavailable"
        return 1
    fi

    if ! efi_mount_is_rw && ! efi_try_remount_rw; then
        log_warn "efivarfs is not writable"
        return 1
    fi

    ewtv_data_file="$(mktemp "${TMPDIR:-/tmp}/efivar_payload.XXXXXX" 2>/dev/null || true)"
    if [ -z "$ewtv_data_file" ]; then
        log_warn "Could not create temporary EFI variable payload"
        return 1
    fi

    if ! printf '%s' "$ewtv_value" > "$ewtv_data_file"; then
        log_warn "Could not write temporary EFI variable payload"
        rm -f "$ewtv_data_file"
        return 1
    fi

    if ! efivar -n "$ewtv_var_name" -w -f "$ewtv_data_file" > "$ewtv_log_file" 2>&1; then
        log_warn "efivar write failed for $ewtv_var_name"
        rm -f "$ewtv_data_file"
        return 1
    fi

    rm -f "$ewtv_data_file"

    if ! efi_text_variable_matches \
        "$ewtv_var_name" \
        "$ewtv_value" \
        "$ewtv_log_file"; then
        log_warn "EFI variable printout does not contain the requested payload"
        return 1
    fi

    sync
    log_info "EFI variable updated and verified: $ewtv_var_name"
    return 0
}

# ---------------------------------------------------------------------------
# Boot identity, systemd-boot loader interface and one-shot boot entries
# ---------------------------------------------------------------------------
# systemd-boot publishes the Boot Loader Interface variables under this vendor
# GUID as UTF-16LE strings (LoaderInfo, LoaderEntrySelected,
# LoaderDevicePartUUID) and consumes LoaderEntryOneShot on the next boot.

: "${SDBOOT_LOADER_GUID:=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f}"
: "${ESP_PARTTYPE_GUID:=c12a7328-f81f-11d2-ba4b-00a0c93ec93b}"

# system_boot_id
# Print the kernel boot_id of the current boot. Returns 1 when unavailable.
system_boot_id() {
    [ -r /proc/sys/kernel/random/boot_id ] || return 1
    sbi_value="$(tr -d '\n' </proc/sys/kernel/random/boot_id 2>/dev/null)" || return 1
    [ -n "$sbi_value" ] || return 1
    printf '%s\n' "$sbi_value"
}

# system_schedule_reboot <delay-seconds> <log-file>
# Request an orderly reboot from a background subshell after the delay and
# return at once, so the caller's step (and a LAVA test action) can finish
# before the target goes down. The reboot outcome is appended to the log.
system_schedule_reboot() {
    ssr_delay="$1"
    ssr_log="$2"
    case "$ssr_delay" in
        ''|*[!0-9]*)
            log_warn "system_schedule_reboot needs a decimal delay, got '$ssr_delay'"
            return 1
            ;;
    esac
    : >"$ssr_log" || return 1
    (
        sleep "$ssr_delay"
        sync
        printf '%s\n' "reboot requested after ${ssr_delay}s"
        if command -v systemctl >/dev/null 2>&1 && systemctl reboot; then
            printf '%s\n' "systemctl reboot returned 0"
        elif reboot; then
            printf '%s\n' "reboot returned 0"
        else
            printf '%s\n' "reboot request FAILED rc=$?"
        fi
    ) </dev/null >>"$ssr_log" 2>&1 &
    log_info "Reboot scheduled in ${ssr_delay}s (background pid $!), log $ssr_log"
    return 0
}

# efi_read_utf16_variable <GUID-Name>
# Print a UTF-16LE string variable (Boot Loader Interface style) as text,
# stopping at the NUL terminator. Only printable ASCII code units are
# accepted. Returns 1 when the variable is absent, 2 when it is unreadable,
# oversized or not such a string. Stdout is the payload only.
efi_read_utf16_variable() {
    eruv_file="$(efi_variable_file_path "$1")" || return 2
    [ -e "$eruv_file" ] || return 1
    [ -r "$eruv_file" ] || return 2
    eruv_size="$(wc -c <"$eruv_file" | tr -d ' ')" || return 2
    case "$eruv_size" in
        ''|*[!0-9]*)
            return 2
            ;;
    esac
    [ "$eruv_size" -gt 5 ] && [ "$eruv_size" -le 4096 ] || return 2
    dd if="$eruv_file" bs=4096 count=1 2>/dev/null | od -An -tu1 -v | awk '
        { for (i = 1; i <= NF; i++) byte[n++] = $i }
        END {
            if (n < 6 || n % 2) exit 2
            out = ""
            for (i = 4; i + 1 < n; i += 2) {
                if (byte[i] == 0 && byte[i + 1] == 0) break
                if (byte[i + 1] != 0 || byte[i] < 32 || byte[i] > 126) exit 2
                out = out sprintf("%c", byte[i] + 0)
            }
            if (out == "") exit 2
            print out
        }
    '
}

# efi_write_utf16_variable <GUID-Name> <value> <scratch-file>
# Write a non-volatile, boot and runtime accessible UTF-16LE string variable
# through efivarfs (attributes 0x07, NUL terminated) and read it back. The
# value is limited to [A-Za-z0-9._-]. The payload is staged in <scratch-file>
# so efivarfs receives it in one write. Returns 0 only when the readback
# matches. The caller arranges efi_restore_efivarfs_ro when it remounted.
efi_write_utf16_variable() {
    ewuv_file="$(efi_variable_file_path "$1")" || return 1
    ewuv_value="$2"
    ewuv_scratch="$3"
    case "$ewuv_value" in
        ''|*[!A-Za-z0-9._-]*)
            log_warn "efi_write_utf16_variable accepts only [A-Za-z0-9._-], got '$ewuv_value'"
            return 1
            ;;
    esac
    [ -n "$ewuv_scratch" ] || return 1
    if ! efi_mount_is_rw && ! efi_try_remount_rw; then
        log_warn "efivarfs is not writable"
        return 1
    fi
    {
        printf '\007\000\000\000'
        ewuv_rest="$ewuv_value"
        while [ -n "$ewuv_rest" ]; do
            ewuv_char="${ewuv_rest%"${ewuv_rest#?}"}"
            ewuv_rest="${ewuv_rest#?}"
            printf '%s\000' "$ewuv_char"
        done
        printf '\000\000'
    } >"$ewuv_scratch" || return 1
    # efivarfs nodes are created immutable; an existing one must be unlocked.
    if [ -e "$ewuv_file" ] && command -v chattr >/dev/null 2>&1; then
        chattr -i "$ewuv_file" 2>/dev/null || true
    fi
    if ! cat "$ewuv_scratch" >"$ewuv_file"; then
        log_warn "efivarfs write failed for $1"
        rm -f "$ewuv_scratch"
        return 1
    fi
    rm -f "$ewuv_scratch"
    [ "$(efi_read_utf16_variable "$1")" = "$ewuv_value" ]
}

# efi_secure_boot_state
# Print "enabled" or "disabled" from the SecureBoot global variable.
# Returns 2 when the variable is absent or not a one-byte boolean.
efi_secure_boot_state() {
    esbs_file="$(efi_variable_file_path "${EFI_GLOBAL_GUID}-SecureBoot")" || return 2
    [ -r "$esbs_file" ] || return 2
    esbs_byte="$(dd if="$esbs_file" bs=8 count=1 2>/dev/null | od -An -tu1 -v |
        awk '{ for (i = 1; i <= NF; i++) b[n++] = $i } END { if (n == 5) print b[4] }')"
    case "$esbs_byte" in
        0) printf '%s\n' disabled ;;
        1) printf '%s\n' enabled ;;
        *) return 2 ;;
    esac
}

# sdboot_esp_resolve <mount-directory>
# Find the EFI system partition systemd-boot was started from and set
# SDBOOT_ESP_PATH to a mounted path. LoaderDevicePartUUID names the partition;
# when it is not mounted it is mounted on <mount-directory> and
# SDBOOT_ESP_MOUNTED=1 records that sdboot_esp_release must unmount it.
# Falls back to bootctl --print-esp-path. Returns 1 when no ESP is found.
sdboot_esp_resolve() {
    ser_dir="$1"
    SDBOOT_ESP_PATH=""
    SDBOOT_ESP_MOUNTED=0
    SDBOOT_ESP_DEVICE=""
    ser_uuid="$(efi_read_utf16_variable "${SDBOOT_LOADER_GUID}-LoaderDevicePartUUID" 2>/dev/null |
        tr 'A-F' 'a-f')" || ser_uuid=""
    if [ -n "$ser_uuid" ] && [ -e "/dev/disk/by-partuuid/$ser_uuid" ]; then
        SDBOOT_ESP_DEVICE="$(readlink -f "/dev/disk/by-partuuid/$ser_uuid" 2>/dev/null)" ||
            SDBOOT_ESP_DEVICE=""
    fi
    if [ -n "$SDBOOT_ESP_DEVICE" ]; then
        SDBOOT_ESP_PATH="$(awk -v dev="$SDBOOT_ESP_DEVICE" '$1 == dev { print $2; exit }' /proc/mounts 2>/dev/null)"
        if [ -z "$SDBOOT_ESP_PATH" ] && [ -n "$ser_dir" ] && mkdir -p "$ser_dir" &&
            mount -t vfat "$SDBOOT_ESP_DEVICE" "$ser_dir"; then
            SDBOOT_ESP_PATH="$ser_dir"
            SDBOOT_ESP_MOUNTED=1
        fi
    fi
    if [ -z "$SDBOOT_ESP_PATH" ] && command -v bootctl >/dev/null 2>&1; then
        SDBOOT_ESP_PATH="$(bootctl --print-esp-path 2>/dev/null)" || SDBOOT_ESP_PATH=""
    fi
    log_info "ESP: partuuid=${ser_uuid:-unknown} device=${SDBOOT_ESP_DEVICE:-unknown} path=${SDBOOT_ESP_PATH:-none} mounted_here=$SDBOOT_ESP_MOUNTED"
    [ -n "$SDBOOT_ESP_PATH" ] && [ -d "$SDBOOT_ESP_PATH" ]
}

# sdboot_esp_release
# Unmount the ESP when sdboot_esp_resolve mounted it. The path is cleared, so
# the next lookup resolves (and mounts) the ESP again instead of using the
# empty mount point.
sdboot_esp_release() {
    [ "${SDBOOT_ESP_MOUNTED:-0}" = 1 ] || return 0
    sync
    if umount "$SDBOOT_ESP_PATH"; then
        SDBOOT_ESP_MOUNTED=0
        SDBOOT_ESP_PATH=""
        SDBOOT_ESP_DEVICE=""
        return 0
    fi
    log_warn "Could not unmount the ESP from $SDBOOT_ESP_PATH"
    return 1
}

# sdboot_write_options_entry <esp> <new-entry-id> <booted-entry-id> <options>
# Write the Type #1 entry loader/entries/<new-entry-id> that boots the same
# image as <booted-entry-id> with <options> as its whole command line. A
# booted Type #1 entry keeps its linux, initrd, efi and devicetree lines; a
# booted Type #2 UKI (EFI/Linux/<id>) becomes an efi line. Returns 2 when the
# booted entry is not found on the ESP, 1 on a write error.
sdboot_write_options_entry() {
    swoe_esp="$1"
    swoe_id="$2"
    swoe_from="$3"
    swoe_options="$4"
    case "$swoe_id/$swoe_from" in
        */*/*|*..*|/*|*/)
            log_warn "Boot entry ids must be plain file names: '$swoe_id' '$swoe_from'"
            return 1
            ;;
    esac
    swoe_dir="$swoe_esp/loader/entries"
    swoe_file="$swoe_dir/$swoe_id"
    if [ -f "$swoe_dir/$swoe_from" ]; then
        swoe_source="type1:$swoe_dir/$swoe_from"
    elif [ -f "$swoe_esp/EFI/Linux/$swoe_from" ]; then
        swoe_source="type2:/EFI/Linux/$swoe_from"
    else
        log_warn "Booted entry '$swoe_from' is neither loader/entries/$swoe_from nor EFI/Linux/$swoe_from on $swoe_esp"
        return 2
    fi
    mkdir -p "$swoe_dir" || return 1
    {
        printf 'title %s\n' "${swoe_id%.conf}"
        case "$swoe_source" in
            type1:*)
                grep -Ev '^[[:space:]]*(title|options|sort-key|version)([[:space:]]|$)' "${swoe_source#type1:}"
                ;;
            *)
                printf 'efi %s\n' "${swoe_source#type2:}"
                ;;
        esac
        printf 'options %s\n' "$swoe_options"
    } >"$swoe_file.tmp" || {
        rm -f "$swoe_file.tmp"
        return 1
    }
    if ! mv -f "$swoe_file.tmp" "$swoe_file"; then
        rm -f "$swoe_file.tmp"
        return 1
    fi
    sync
    log_info "Wrote boot entry $swoe_file from $swoe_source"
    return 0
}

# sdboot_set_oneshot <entry-id> <scratch-file> <log-file>
# Select <entry-id> for the next boot only. Uses bootctl set-oneshot when it
# is available, otherwise writes LoaderEntryOneShot through efivarfs, and
# requires the variable to read back as <entry-id>.
sdboot_set_oneshot() {
    sso_id="$1"
    sso_var="${SDBOOT_LOADER_GUID}-LoaderEntryOneShot"
    sso_log="$3"
    sso_dir="${sso_log%/*}"
    [ "$sso_dir" != "$sso_log" ] || sso_dir="$PWD"
    : >"$sso_log" || return 1
    if command -v bootctl >/dev/null 2>&1; then
        if run_with_managed_timeout 30 "$sso_dir" bootctl-set-oneshot \
                bootctl set-oneshot "$sso_id" >>"$sso_log" 2>&1 &&
            [ "$(efi_read_utf16_variable "$sso_var")" = "$sso_id" ]; then
            log_info "LoaderEntryOneShot=$sso_id set with bootctl"
            return 0
        fi
        log_warn "bootctl set-oneshot did not select $sso_id, writing efivarfs directly"
        system_log_file_excerpt "bootctl-set-oneshot" "$sso_log" 20
    fi
    if efi_write_utf16_variable "$sso_var" "$sso_id" "$2" >>"$sso_log" 2>&1; then
        log_info "LoaderEntryOneShot=$sso_id written through efivarfs"
        return 0
    fi
    system_log_file_excerpt "efivarfs-oneshot" "$sso_log" 20
    return 1
}

# ---------------------------------------------------------------------------
# Compatibility wrappers for existing EFI_Variable_Validation/run.sh names
# ---------------------------------------------------------------------------
# These wrappers let existing tests move helpers to lib_system.sh with minimal
# run.sh churn. New callers should prefer the prefixed function names above.

write_trial_boot_status_payload() {
    efi_write_trial_boot_status_payload "$@"
}

log_file_excerpt() {
    system_log_file_excerpt "$@"
}

require_grep_in_file() {
    system_require_grep_in_file "$@"
}

require_hex_payload_in_file() {
    efi_require_trial_boot_status_payload "$@"
}

require_os_indications_supported_value() {
    efi_require_os_indications_supported_value "$@"
}
