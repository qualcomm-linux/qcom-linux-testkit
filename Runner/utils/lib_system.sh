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
    # efivarfs files cannot seek (lseek gives ESPIPE), and a dd that does not
    # fall back to reading on skip= (uutils coreutils) returns nothing, so the
    # file is read as one stream and awk drops the four attribute bytes.
    ertv_bytes="$( { cat "$ertv_file"; } 2>/dev/null | head -c 4097 | od -An -tu1 -v)" || return 2
    printf '%s\n' "$ertv_bytes" | awk '
        { for (i = 1; i <= NF; i++) {
            n++
            if (n <= 4) continue
            if ($i == 0) { ended = 1; continue }
            if (ended || $i < 32 || $i > 126) { bad = 1; exit 1 }
            out = out sprintf("%c", $i)
        } }
        END { if (bad || n <= 4 || n > 4096) exit 1; printf "%s", out }
    ' || return 2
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

# efi_write_raw_variable <GUID-Name> <attributes> <text> <error-file>
# Create or replace an EFI variable through efivarfs without the efivar tool:
# the four little-endian attribute bytes of the kernel ABI, from the decimal
# mask <attributes> (1 to 255, such as 7 for NON_VOLATILE, BOOTSERVICE_ACCESS
# and RUNTIME_ACCESS), then <text>. The record is staged in
# <error-file>.data and written in one write(), as efivarfs requires. The
# caller makes efivarfs writable (efi_try_remount_rw) and restores it. Returns
# 0 when the variable reads back as <text> (efi_read_text_variable), 1 when
# the write failed (<error-file> holds the errno text), 2 when it reads back
# differently (<error-file> holds what was read and its size) and 3 for
# invalid input.
efi_write_raw_variable() {
    case "$2" in
        ''|*[!0-9]*) return 3 ;;
    esac
    [ "$2" -ge 1 ] && [ "$2" -le 255 ] && [ -n "$3" ] || return 3
    ewrv_file="$(efi_variable_file_path "$1")" || return 3
    # shellcheck disable=SC2059 # The format is the octal escape of the mask.
    printf "\\$(printf '%03o' "$2")\\000\\000\\000%s" "$3" >"$4.data" 2>/dev/null || return 1
    efi_remove_variable "$1" "$4" || return 1
    if ! ewrv_err=$( { cat "$4.data" >"$ewrv_file"; } 2>&1); then
        printf '%s\n' "$ewrv_err" | sed '$!d; s/.*: //' >"$4"
        return 1
    fi
    : >"$4"
    ewrv_name=${ewrv_file##*/}
    ewrv_value=$(efi_read_text_variable "${ewrv_name%-*-*-*-*-*}" "${EFIVARFS_PATH%/}" 2>/dev/null) || ewrv_value=""
    [ "$ewrv_value" = "$3" ] && return 0
    ewrv_size=$( { cat "$ewrv_file"; } 2>/dev/null | wc -c | tr -d ' ')
    printf "%s read back as '%s' (%s bytes with the attributes)\n" "$ewrv_file" "$ewrv_value" "${ewrv_size:-unknown}" >"$4"
    return 2
}

# efi_remove_variable <GUID-Name> <error-file>
# Delete an EFI variable through efivarfs. efivarfs makes every variable
# outside its short list of known removable ones immutable, including one
# created through it, so the flag is cleared with chattr -i first. Returns 0
# when it is gone or was never there, 1 otherwise with the reason in
# <error-file>, and 3 for an invalid name.
efi_remove_variable() {
    erv_file="$(efi_variable_file_path "$1")" || return 3
    : >"$2"
    [ -e "$erv_file" ] || return 0
    if command -v chattr >/dev/null 2>&1; then
        chattr -i "$erv_file" 2>/dev/null || true
    fi
    if ! erv_err=$(rm -f "${erv_file:?}" 2>&1); then
        printf '%s\n' "$erv_err" | sed '$!d; s/.*: //' >"$2"
    fi
    if [ -e "$erv_file" ]; then
        [ -s "$2" ] || printf '%s\n' "the variable is still present (chattr is unavailable or did not clear the immutable flag)" >"$2"
        return 1
    fi
    return 0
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
