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

TESTNAME="check_video_device"
LAVA_CASE_ID="check_video_device"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || \
    test_result_finish FAIL "Could not create a unique diagnostics directory"

log_info "Starting $TESTNAME"
log_info "Checking for the /dev/video0 device"

VIDEO_LISTING="$RUN_DIR/video-devices.log"
ls -l /dev/video* >"$VIDEO_LISTING" 2>&1
log_file_with_label VIDEO-DEVICES "$VIDEO_LISTING" 40

if [ ! -c /dev/video0 ]; then
    test_result_finish FAIL "/dev/video0 is missing or is not a character device"
fi

VIDEO_DMESG_DIR="$RUN_DIR/video-dmesg"
VIDEO_SCAN_LOG="$RUN_DIR/video-dmesg-scan.log"
VIDEO_SCAN_DISPLAY="$RUN_DIR/video-dmesg-scan-display.log"
scan_dmesg_errors "$VIDEO_DMESG_DIR" 'video|v4l2|venus' >"$VIDEO_SCAN_LOG" 2>&1 || true
# Keep raw kernel evidence intact, but break angle-bracket protocol markers in
# the displayed copy so kernel text cannot forge LAVA signals.
tr '<>' '[]' <"$VIDEO_SCAN_LOG" >"$VIDEO_SCAN_DISPLAY"
log_file_with_label VIDEO-DMESG-SCAN "$VIDEO_SCAN_DISPLAY" 40

DMESG_LOG="$VIDEO_DMESG_DIR/dmesg_snapshot.log"
VIDEO_LOGS="$RUN_DIR/video-kernel-lines.log"
VIDEO_DISPLAY="$RUN_DIR/video-kernel-lines-display.log"
if [ -s "$DMESG_LOG" ]; then
    grep -i 'video' "$DMESG_LOG" >"$VIDEO_LOGS" 2>/dev/null || true
    if [ -s "$VIDEO_LOGS" ]; then
        tr '<>' '[]' <"$VIDEO_LOGS" >"$VIDEO_DISPLAY"
        log_file_with_label VIDEO-KERNEL "$VIDEO_DISPLAY" 40
    else
        log_info "No video-related lines found in dmesg"
    fi
else
    log_warn "Kernel-message collection is unavailable; this is diagnostic only"
fi
test_result_record PASS "/dev/video0 is present as a character device"
test_result_finish
