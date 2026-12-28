#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="check_ostree_admin_status"
LAVA_CASE_ID="check_ostree_admin_status"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"
STATUS_LOG="$SCRIPT_DIR/${TEST_NAME}.status.log"
TIMEOUT_LOG="$SCRIPT_DIR/${TEST_NAME}.timeout.log"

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
}

if ! command -v ostree >/dev/null 2>&1; then
    test_result_finish SKIP "ostree not found in PATH; this is not an OSTree image"
fi

if [ ! -d /ostree ]; then
    test_result_finish SKIP "/ostree is missing; this image does not expose an OSTree deployment layout"
fi

for command_name in ls grep cat; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        fail_test "$command_name command not found on the DUT"
    fi
done

log_info "Starting $TEST_NAME"
log_info "Running ostree admin status with a 15-second limit"

BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout_capture 15 "$TIMEOUT_LOG" ostree admin status > "$STATUS_LOG" 2>&1
OSTREE_STATUS_RC=$?
if [ "$BOUNDED_TIMEOUT_EXPIRED" -eq 1 ]; then
    fail_test "ostree admin status exceeded the 15-second limit; see $TIMEOUT_LOG"
fi
if ! OSTREE_STATUS=$(cat "$STATUS_LOG" 2>&1); then
    fail_test "Could not read ostree admin status output from $STATUS_LOG"
fi

log_info "ostree admin status output:"
log_info "$OSTREE_STATUS"

if [ "$OSTREE_STATUS_RC" -ne 0 ]; then
    fail_test "ostree admin status failed with exit code $OSTREE_STATUS_RC"
fi

# Find exactly one active deployment and parse it with POSIX shell so the
# check does not depend on target-specific awk syntax support.
ACTIVE_COUNT=$(printf '%s\n' "$OSTREE_STATUS" | grep -c '^\* ')
if [ "$ACTIVE_COUNT" -ne 1 ]; then
    fail_test "Could not identify exactly one active poky or nodistro deployment with a 64-character checksum"
fi

ACTIVE_LINE=$(printf '%s\n' "$OSTREE_STATUS" | grep '^\* ')
ACTIVE_IFS=$IFS
ACTIVE_MARKER=""
ACTIVE_NAME=""
ACTIVE_DEPLOYMENT_ID=""
ACTIVE_EXTRA=""
IFS=' '
read -r ACTIVE_MARKER ACTIVE_NAME ACTIVE_DEPLOYMENT_ID ACTIVE_EXTRA <<EOF
$ACTIVE_LINE
EOF
IFS=$ACTIVE_IFS
if [ "$ACTIVE_MARKER" != "*" ] || [ -z "$ACTIVE_NAME" ] ||
   [ -z "$ACTIVE_DEPLOYMENT_ID" ] || [ -n "$ACTIVE_EXTRA" ]; then
    fail_test "Could not parse the active deployment line from ostree admin status"
fi

OS_NAME=$ACTIVE_NAME
DEPLOYMENT_ID=$ACTIVE_DEPLOYMENT_ID
case "$OS_NAME" in
    poky|nodistro) ;;
    *) fail_test "Unsupported active OSTree deployment name: $OS_NAME" ;;
esac

if ! printf '%s\n' "$DEPLOYMENT_ID" | grep -Eq '^[[:xdigit:]]{64}\.[0-9]+$'; then
    fail_test "Active OSTree deployment ID is not a 64-character checksum plus deployment index: $DEPLOYMENT_ID"
fi
DEPLOY_DIR="/ostree/deploy/$OS_NAME/deploy"

log_info "OSTree OS name: $OS_NAME"
log_info "OSTree deployment ID: $DEPLOYMENT_ID"
log_info "Checking deployment directory: $DEPLOY_DIR"

if [ ! -d "$DEPLOY_DIR" ]; then
    fail_test "OSTree deployment directory does not exist: $DEPLOY_DIR"
fi

DEPLOY_LISTING=$(ls -1 "$DEPLOY_DIR" 2>&1)
DEPLOY_LISTING_RC=$?

log_info "Deployment directory listing:"
log_info "$DEPLOY_LISTING"

if [ "$DEPLOY_LISTING_RC" -ne 0 ]; then
    fail_test "Could not list $DEPLOY_DIR"
fi

if ! printf '%s\n' "$DEPLOY_LISTING" | grep -Fqx "$DEPLOYMENT_ID"; then
    fail_test "Deployment ID $DEPLOYMENT_ID from ostree admin status was not found in $DEPLOY_DIR"
fi

log_info "Verified deployment ID matches: $DEPLOYMENT_ID"
log_pass "$LAVA_CASE_ID: OSTree status deployment ID matches the deploy directory"

test_result_record PASS "OSTree admin status deployment ID matches the directory entry"
test_result_finish
