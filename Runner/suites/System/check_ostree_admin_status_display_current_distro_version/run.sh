#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="check_ostree_admin_status_display_current_distro_version"
LAVA_CASE_ID="$TEST_NAME"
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

for command_name in awk cat; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        fail_test "$command_name command not found on the DUT"
    fi
done

log_info "Starting $TEST_NAME"
log_info "Running: ostree admin status (15-second limit)"

BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout_capture 15 "$TIMEOUT_LOG" ostree admin status > "$STATUS_LOG" 2>&1
OSTREE_STATUS=$?
if [ "$BOUNDED_TIMEOUT_EXPIRED" -eq 1 ]; then
    fail_test "ostree admin status exceeded the 15-second limit; see $TIMEOUT_LOG"
fi
OSTREE_OUTPUT=$(cat "$STATUS_LOG" 2>&1)
if [ $? -ne 0 ]; then
    fail_test "Could not read ostree admin status output from $STATUS_LOG"
fi

log_info "ostree admin status output:"
while IFS= read -r line || [ -n "$line" ]; do
    log_info "$line"
done <<EOF
$OSTREE_OUTPUT
EOF

if [ "$OSTREE_STATUS" -ne 0 ]; then
    fail_test "ostree admin status failed with exit status $OSTREE_STATUS"
fi

# Extract Version only from the active poky or nodistro deployment.
CURRENT_VERSION=$(
    printf '%s\n' "$OSTREE_OUTPUT" |
        awk '
            function valid_deployment_id(deployment_id, checksum) {
                if (deployment_id !~ /^[[:xdigit:]]+\.[0-9]+$/) {
                    return 0
                }
                checksum = deployment_id
                sub(/\.[0-9]+$/, "", checksum)
                return length(checksum) == 64
            }
            $1 == "*" {
                active_count++
                active = ($2 == "poky" || $2 == "nodistro") && valid_deployment_id($3)
                if (!active) {
                    bad_active = 1
                }
                next
            }
            ($1 == "poky" || $1 == "nodistro") && valid_deployment_id($2) {
                active = 0
                next
            }
            active {
                if ($0 ~ /^[[:space:]]*Version:[[:space:]]*/) {
                    version = $0
                    sub(/^[[:space:]]*Version:[[:space:]]*/, "", version)
                    sub(/[[:space:]]+$/, "", version)
                    if (version != "") {
                        version_count++
                        current_version = version
                    }
                }
            }
            END {
                if (active_count != 1 || bad_active || version_count != 1) {
                    exit 1
                }
                print current_version
            }
        '
)
PARSE_STATUS=$?

if [ "$PARSE_STATUS" -ne 0 ] || [ -z "$CURRENT_VERSION" ]; then
    fail_test "Expected exactly one active poky/nodistro deployment with one non-empty Version line"
fi

log_info "Active OSTree deployment version: $CURRENT_VERSION"
log_info "Completed $TEST_NAME"

test_result_record PASS "ostree admin status reports the active distro version: $CURRENT_VERSION"
test_result_finish
