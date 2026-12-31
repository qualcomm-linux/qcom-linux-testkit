#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="check_efivars_runtime_variables"
LAVA_CASE_ID="check_efivars_runtime_variables"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"
EFIVARS_DIR="/sys/firmware/efi/efivars"
REQUIRED_VARIABLES=${REQUIRED_VARIABLES:-"BootCurrent"}
OPTIONAL_VARIABLES=${OPTIONAL_VARIABLES:-"OsIndications CapsuleMax"}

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

if [ ! -d "$EFIVARS_DIR" ]; then
    test_result_finish SKIP "$EFIVARS_DIR is absent; this target is not exposing EFI runtime variables"
fi

if [ ! -r "$EFIVARS_DIR" ]; then
    fail_test "$EFIVARS_DIR is not readable"
fi

for command_name in ls tr grep; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        fail_test "$command_name command not found on the DUT"
    fi
done

log_info "Starting $TEST_NAME"
if [ -z "$(printf '%s' "$REQUIRED_VARIABLES" | tr -d '[:space:]')" ]; then
    fail_test "At least one REQUIRED_VARIABLES entry must be configured"
fi

set -f

log_info "Listing EFI runtime variables in $EFIVARS_DIR"

EFIVARS_LISTING=$(ls -1 "$EFIVARS_DIR" 2>&1) || {
    log_info "EFI variable listing: $EFIVARS_LISTING"
    fail_test "Failed to list $EFIVARS_DIR"
}

log_info "EFI variable listing:"
log_info "$EFIVARS_LISTING"

# Some firmware exposes EFI runtime variables without boot-manager entries.
# In that case BootCurrent is not applicable, so do not fail a healthy image.
if ! printf '%s\n' "$EFIVARS_LISTING" | grep -Eq '^Boot(Current|[[:xdigit:]]{4})-[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$'; then
    test_result_finish SKIP "No BootCurrent or Boot#### EFI variables found in $EFIVARS_DIR; firmware did not expose a boot-manager option"
fi

check_variable() {
    variable="$1"
    required="$2"

    case "$variable" in
        BootCurrent|CapsuleMax|OsIndications) ;;
        *) fail_test "Unsupported EFI variable name in test parameters: $variable" ;;
    esac

    FOUND=0
    if printf '%s\n' "$EFIVARS_LISTING" | grep -Eq "^${variable}-[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$"; then
        FOUND=1
        log_info "Found EFI variable: $variable with a valid GUID suffix"
    fi

    if [ "$FOUND" -eq 1 ]; then
        return 0
    fi

    if [ "$required" = "required" ]; then
        fail_test "EFI variable $variable with a GUID suffix was not found"
    fi
    log_info "Optional EFI variable $variable is not present"
}

for variable in $REQUIRED_VARIABLES; do
    check_variable "$variable" required
done

for variable in $OPTIONAL_VARIABLES; do
    check_variable "$variable" optional
done

log_info "Completed $TEST_NAME"
test_result_record PASS "EFI variable directory and configured required runtime variables are present"
test_result_finish
exit 0
