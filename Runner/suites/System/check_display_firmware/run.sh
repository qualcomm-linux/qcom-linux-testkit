#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    exit 1
fi

# shellcheck disable=SC1090
. "$INIT_ENV" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || exit 1

TESTNAME="check_display_framebuffer"
LAVA_CASE_ID="check_display_framebuffer"
RES_FILE="$PWD/${TESTNAME}.res"
FB_DEVICE="/dev/fb0"
FB_NAME_FILE="/sys/class/graphics/fb0/name"
EXPECTED_FB_NAME="msmdrmfb"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || \
    test_result_finish FAIL "Could not create a unique diagnostics directory"

log_info "Starting $TESTNAME"
log_info "Checking framebuffer device and reported framebuffer driver"

if [ ! -c "$FB_DEVICE" ]; then
    test_result_finish FAIL "$FB_DEVICE is missing or is not a character device"
fi
if [ ! -r "$FB_NAME_FILE" ]; then
    test_result_finish FAIL "Framebuffer name file is missing or unreadable: $FB_NAME_FILE"
fi

FB_NAME=$(cat "$FB_NAME_FILE" 2>"$RUN_DIR/framebuffer-name.error") || \
    test_result_finish FAIL "Could not read $FB_NAME_FILE"
FB_NAME=$(printf '%s' "$FB_NAME" | tr -d '\r')
log_info "Framebuffer driver name: $FB_NAME"

if [ "$FB_NAME" != "$EXPECTED_FB_NAME" ]; then
    test_result_finish FAIL "Expected framebuffer driver '$EXPECTED_FB_NAME', got '${FB_NAME:-empty}'"
fi

test_result_record PASS "$FB_DEVICE exists and reports framebuffer driver $EXPECTED_FB_NAME"
test_result_finish
