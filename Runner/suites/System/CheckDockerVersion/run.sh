#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    CDPATH='' cd "$(dirname "$0")" && pwd -P
)" || exit 1

INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH") || exit 1
done

if [ -z "$INIT_ENV" ]; then
    printf '[ERROR] Could not find init_env (starting at %s)\n' "$SCRIPT_DIR" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV" || exit 1
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || exit 1

TESTNAME="CheckDockerVersion"
RES_FILE="$PWD/${TESTNAME}.res"
LAVA_CASE_ID="$TESTNAME"
KERNEL_REGEX="docker|dockerd|containerd"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Could not create a unique diagnostics directory"

capture_kernel_diagnostics() {
    scan_dmesg_errors "$RUN_DIR/kernel" "$KERNEL_REGEX" "" || true
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
        log_warn "Kernel-log diagnostics unavailable (status=${DMESG_ACCESS_STATUS:-unavailable}); see $RUN_DIR/kernel/dmesg_access.log"
    fi
}

fail_test() {
    capture_kernel_diagnostics
    test_result_finish FAIL "$1"
}

if ! command -v grep >/dev/null 2>&1; then
    fail_test "grep command not found on the DUT"
fi

DOCKER_PATH=""
if [ -n "${DOCKER_BINARY:-}" ]; then
    DOCKER_PATH="$DOCKER_BINARY"
    if [ ! -f "$DOCKER_PATH" ] || [ ! -x "$DOCKER_PATH" ]; then
        fail_test "Configured Docker binary '$DOCKER_BINARY' is not an executable file"
    fi
else
    DOCKER_PATH=$(command -v docker 2>/dev/null) || DOCKER_PATH=""
    if [ -z "$DOCKER_PATH" ]; then
        for candidate in /usr/bin/docker /usr/local/bin/docker /bin/docker /usr/sbin/docker /sbin/docker /opt/docker/bin/docker /usr/libexec/docker/docker; do
            if [ -f "$candidate" ] && [ -x "$candidate" ]; then
                DOCKER_PATH="$candidate"
                break
            fi
        done
    fi
fi
if [ -z "$DOCKER_PATH" ]; then
    case "${REQUIRE_DOCKER:-false}" in
        1|true|TRUE|yes|YES)
            fail_test "Docker CLI is required by this plan but was not found in PATH or standard locations"
            ;;
        *)
            test_result_finish SKIP "Docker CLI was not found in PATH or standard locations; set DOCKER_BINARY to its path or REQUIRE_DOCKER=true when this plan requires Docker"
            ;;
    esac
fi
if [ ! -x "$DOCKER_PATH" ]; then
    fail_test "Docker CLI was found at $DOCKER_PATH but is not executable"
fi

log_info "Starting $TESTNAME"
log_info "Running docker --version with a 10-second deadline"

DOCKER_VERSION_LOG="$RUN_DIR/docker-version.log"
if ! : > "$DOCKER_VERSION_LOG"; then
    fail_test "Could not create the Docker version log"
fi

BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout 10 "$DOCKER_PATH" --version > "$DOCKER_VERSION_LOG" 2>&1
DOCKER_STATUS=$?
DOCKER_TIMED_OUT=${BOUNDED_TIMEOUT_EXPIRED:-0}
log_file_with_label_escaped DOCKER-VERSION "$DOCKER_VERSION_LOG"

if [ "$DOCKER_TIMED_OUT" -eq 1 ]; then
    fail_test "docker --version exceeded its 10-second deadline"
fi
if [ "$DOCKER_STATUS" -ne 0 ]; then
    fail_test "docker --version exited unsuccessfully (status=$DOCKER_STATUS)"
fi
if ! grep -Eiq '^Docker[[:space:]]+version[[:space:]]+v?[0-9]+([.][0-9]+)+([+-][0-9A-Za-z][0-9A-Za-z.+-]*)?([[:space:],]|$)' "$DOCKER_VERSION_LOG"; then
    fail_test "docker --version output did not contain a valid numeric version"
fi

capture_kernel_diagnostics
test_result_record PASS "docker --version returned a numeric Docker version"
test_result_finish
