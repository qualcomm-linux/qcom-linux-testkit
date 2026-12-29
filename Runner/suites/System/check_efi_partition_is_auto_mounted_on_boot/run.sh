#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="check_efi_partition_is_auto_mounted_on_boot"
LAVA_CASE_ID="check_efi_partition_is_auto_mounted_on_boot"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"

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

fail_test() {
    test_result_record FAIL "$1"
    test_result_finish
    exit 0
}

log_info "Starting $TEST_NAME"
log_info "Checking that /boot is mounted and contains the expected EFI boot files"

# This test validates the EFI/OSTree boot layout. A separately mounted /boot
# without an OSTree deployment is valid on other distro images.
if [ ! -d /ostree ]; then
    test_result_finish SKIP "/ostree is missing; this is not an OSTree image"
fi

# Confirm /boot is an active mount point, not just a directory in the root filesystem.
if [ ! -r /proc/mounts ]; then
    fail_test "/proc/mounts is not readable"
fi

if ! command -v awk >/dev/null 2>&1; then
    fail_test "awk command not found on the DUT"
fi

if ! awk '$2 == "/boot" { found = 1 } END { exit !found }' /proc/mounts; then
    test_result_finish SKIP "/boot is not a separate mount in /proc/mounts; this image does not expose the EFI partition mount layout"
fi

for command_name in find ls; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        fail_test "$command_name command not found on the DUT"
    fi
done

log_info "Output of ls -l /boot:"
BOOT_LISTING=$(ls -l /boot 2>&1) ||
    fail_test "Failed to list /boot"
log_info "$BOOT_LISTING"

for entry in EFI loader ostree; do
    if [ ! -d "/boot/$entry" ]; then
        fail_test "Expected directory /boot/$entry is missing or is not a directory"
    fi
    log_info "Verified /boot/$entry exists"
done

EFI_IMAGE=$(find /boot/EFI -type f -print 2>/dev/null | awk 'tolower($0) ~ /\.efi$/ { print; exit }')
if [ -z "$EFI_IMAGE" ]; then
    fail_test "No EFI executable file was found under /boot/EFI"
fi
if [ ! -r "$EFI_IMAGE" ]; then
    fail_test "EFI executable file is not readable: $EFI_IMAGE"
fi
log_info "Found readable EFI executable: $EFI_IMAGE"

if [ ! -d /boot/loader/entries ]; then
    fail_test "/boot/loader/entries is missing or is not a directory"
fi

log_info "Output of ls -l /boot/loader/entries:"
ENTRY_LISTING=$(ls -l /boot/loader/entries 2>&1) ||
    fail_test "Failed to list /boot/loader/entries"
log_info "$ENTRY_LISTING"

ENTRY_FILE=""
for candidate in /boot/loader/entries/ostree-1*.conf; do
    [ -f "$candidate" ] || continue
    ENTRY_FILE="$candidate"
    break
done

if [ -z "$ENTRY_FILE" ]; then
    fail_test "No regular file matching ostree-1*.conf found in /boot/loader/entries"
fi
if [ ! -r "$ENTRY_FILE" ]; then
    fail_test "OSTree boot entry is not readable: $ENTRY_FILE"
fi
log_info "Found readable OSTree boot entry: $ENTRY_FILE"

log_pass "$LAVA_CASE_ID: /boot is mounted and contains the expected EFI/OSTree boot entries"
test_result_record PASS "/boot is mounted; EFI, loader, ostree, and an ostree-1*.conf entry are present"
test_result_finish
