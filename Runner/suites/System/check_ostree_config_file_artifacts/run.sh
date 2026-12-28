#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="check_ostree_config_file_artifacts"
LAVA_CASE_ID="check_ostree_config_file_artifacts"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"
CONFIG_LOG="$SCRIPT_DIR/${TEST_NAME}.log"

write_early_fail() {
    echo "$LAVA_CASE_ID FAIL" > "$RES_FILE"
    echo "[FAIL] $1" >&2
    exit 0
}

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
    write_early_fail "Could not find init_env, starting at $SCRIPT_DIR"
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

fail_test() {
    test_result_record FAIL "$1"
    test_result_finish
    exit 0
}

if ! command -v ostree >/dev/null 2>&1; then
    test_result_finish SKIP "ostree not found in PATH; this is not an OSTree image"
fi

if [ ! -d /ostree ]; then
    test_result_finish SKIP "/ostree is missing; this image does not expose an OSTree deployment layout"
fi

for command_name in awk cat grep; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        fail_test "$command_name command not found on the DUT"
    fi
done

log_info "Starting $TEST_NAME"
log_info "Reading /boot/loader/entries/ostree-1* boot-entry files"

: > "$CONFIG_LOG" || fail_test "Could not create config log: $CONFIG_LOG"

FOUND_CONFIG=0
MATCHED_CONFIG=""

validate_config_entry() {
    config_file="$1"
    log_info "Validating boot entry: $config_file"

    if ! grep -Eiq '(^|[[:space:]])ostree=/ostree/boot(\.[0-9]+)?/(poky|nodistro)/[[:xdigit:]]{64}/[0-9]+([[:space:]]|$)' "$config_file"; then
        log_info "No supported OSTree deployment checksum found in $config_file"
        return 1
    fi

    linux_path=$(awk '$1 == "linux" { print $2; exit }' "$config_file")
    initrd_paths=$(awk '$1 == "initrd" { print $2 }' "$config_file")
    uki_path=$(awk '$1 == "uki" { print $2; exit }' "$config_file")
    efi_path=$(awk '$1 == "efi" { print $2; exit }' "$config_file")
    if [ -n "$uki_path" ]; then
        efi_path=$uki_path
    fi

    if [ -n "$efi_path" ]; then
        case "$efi_path" in
            /ostree/*|/EFI/*) ;;
            *) log_info "EFI image path is outside /ostree and /EFI: $efi_path"; return 1 ;;
        esac
        case "/$efi_path/" in
            */../*) log_info "EFI image path contains a parent-directory component: $efi_path"; return 1 ;;
        esac
        artifact="/boot$efi_path"
        if [ -f "$artifact" ] && [ -r "$artifact" ]; then
            log_info "EFI image artifact exists and is readable: $artifact"
            return 0
        fi
        log_info "EFI image artifact is missing or unreadable: $artifact"
        return 1
    fi

    if [ -z "$linux_path" ] || [ -z "$initrd_paths" ]; then
        log_info "Boot entry lacks a kernel or initramfs directive: $config_file"
        return 1
    fi

    case "$linux_path" in
        /ostree/*) ;;
        *) log_info "Kernel path is outside /ostree: $linux_path"; return 1 ;;
    esac
    case "/$linux_path/" in
        */../*) log_info "Kernel path contains a parent-directory component: $linux_path"; return 1 ;;
    esac
    artifact="/boot$linux_path"
    if [ ! -f "$artifact" ] || [ ! -r "$artifact" ]; then
        log_info "Kernel artifact is missing or unreadable: $artifact"
        return 1
    fi
    log_info "Kernel artifact exists and is readable: $artifact"

    for initrd_path in $initrd_paths; do
        case "$initrd_path" in
            /ostree/*) ;;
            *) log_info "Initramfs path is outside /ostree: $initrd_path"; return 1 ;;
        esac
        case "/$initrd_path/" in
            */../*) log_info "Initramfs path contains a parent-directory component: $initrd_path"; return 1 ;;
        esac
        artifact="/boot$initrd_path"
        if [ ! -f "$artifact" ] || [ ! -r "$artifact" ]; then
            log_info "Initramfs artifact is missing or unreadable: $artifact"
            return 1
        fi
        log_info "Initramfs artifact exists and is readable: $artifact"
    done
    return 0
}

for config_file in /boot/loader/entries/ostree-1*; do
    [ -f "$config_file" ] || continue

    FOUND_CONFIG=1
    if [ ! -r "$config_file" ]; then
        log_info "Skipping unreadable boot entry: $config_file"
        continue
    fi
    {
        printf '\n===== %s =====\n' "$config_file"
        cat "$config_file"
    } >> "$CONFIG_LOG" 2>&1 || fail_test "Could not read $config_file"
    if validate_config_entry "$config_file"; then
        MATCHED_CONFIG="$config_file"
        break
    fi
done

if [ "$FOUND_CONFIG" -ne 1 ]; then
    test_result_finish SKIP "No /boot/loader/entries/ostree-1* boot entries were found; this image does not expose the OSTree systemd-boot entry layout"
fi

CONFIG_OUTPUT=$(cat "$CONFIG_LOG")
log_info "OSTree boot-entry contents:"
log_info "$CONFIG_OUTPUT"

if [ -z "$MATCHED_CONFIG" ]; then
    fail_test "No single OSTree boot entry has a valid deployment path and readable kernel/initramfs or EFI image artifacts; see $CONFIG_LOG"
fi

log_info "Validated OSTree boot entry: $MATCHED_CONFIG"

log_pass "$LAVA_CASE_ID: OSTree deployment checksum and kernel/initramfs or EFI image entries are present"
test_result_record PASS "One OSTree boot entry has a valid deployment checksum and readable referenced boot artifacts"
test_result_finish
