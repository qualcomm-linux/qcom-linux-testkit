#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1

TEST_NAME="check_ostree_version"
LAVA_CASE_ID="$TEST_NAME"
RES_FILE="$SCRIPT_DIR/$TEST_NAME.res"
OSTREE_LOG="$SCRIPT_DIR/$TEST_NAME.version.log"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

if ! command -v ostree >/dev/null 2>&1; then
    test_result_finish FAIL "ostree command not found on the DUT"
fi

log_info "Starting $TEST_NAME"
log_info "Running ostree --version locally on the DUT"

if ! : > "$OSTREE_LOG"; then
    test_result_finish FAIL "Could not create OSTree version log: $OSTREE_LOG"
fi

OSTREE_BIN="$(command -v ostree)"
BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout 5 "$OSTREE_BIN" --version > "$OSTREE_LOG" 2>&1
OSTREE_STATUS=$?
OSTREE_TIMED_OUT="$BOUNDED_TIMEOUT_EXPIRED"
log_file_with_label "OSTREE-VERSION" "$OSTREE_LOG"

if [ "$OSTREE_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "ostree --version exceeded its 5-second deadline"
fi

if [ "$OSTREE_STATUS" -ne 0 ]; then
    test_result_finish FAIL "ostree --version failed with exit status $OSTREE_STATUS"
fi

if ! OSTREE_VERSION=$(get_version_from_output "$OSTREE_LOG" "OSTree"); then
    test_result_finish FAIL "Could not parse a major.minor version from ostree --version output"
fi

log_info "Detected OSTree version: $OSTREE_VERSION"
version_at_least "$OSTREE_VERSION" "2024.0"
VERSION_COMPARE_STATUS=$?
case "$VERSION_COMPARE_STATUS" in
    0)
        ;;
    1)
        test_result_finish FAIL "OSTree version $OSTREE_VERSION is older than the required 2024.x baseline"
        ;;
    *)
        test_result_finish FAIL "Could not compare OSTree version '$OSTREE_VERSION' against the 2024.0 baseline"
        ;;
esac
test_result_record PASS "OSTree version $OSTREE_VERSION is 2024.x or later"
test_result_finish