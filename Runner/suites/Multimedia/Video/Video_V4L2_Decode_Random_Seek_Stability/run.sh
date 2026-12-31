#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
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
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_seek.sh"

TESTNAME="Video_V4L2_Decode_Random_Seek_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

vseek_defaults
vseek_parse_args "$@"
vseek_setup
# shellcheck disable=SC2034 # Read by test_result_finalize.
TEST_RESULT_CLEANUP=vseek_cleanup
trap vseek_interrupted HUP INT TERM

ran=0
for VS_CODEC in $CODECS; do
    if ! vseek_prepare_codec "$VS_CODEC"; then
        test_result_record SKIP "[$VS_CODEC] $VS_SKIP"
        continue
    fi
    if ! vseek_baseline; then
        test_result_record FAIL "[$VS_CODEC] plain decode of $VS_STREAM failed, no seek was attempted: $VS_WHY"
        continue
    fi
    ran=$((ran + 1))
    it=1
    while [ "$it" -le "$ITERATIONS" ]; do
        it_seed=$((SEED + it * 7))
        why=""
        if ! vseek_plan "it$it" idr "$SEEK_COUNT" "$it_seed"; then
            why="cannot build the IDR seek plan"
        elif ! vseek_seek_case "it$it" idr "$VS_DIR/it$it.plan"; then
            why="IDR seeks: $VS_WHY"
        elif ! vseek_plan "rn$it" random "$SEEK_COUNT" "$it_seed"; then
            why="cannot build the random seek plan"
        elif ! vseek_seek_case "rn$it" random "$VS_DIR/rn$it.plan"; then
            why="random seeks: $VS_WHY"
        fi
        log_info "[$VS_CODEC] iteration $it/$ITERATIONS seed=$it_seed MemAvailable=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)kB"
        if [ -n "$why" ]; then
            break
        fi
        # Every app run has exited, none may still hold a video node.
        log_info "[$VS_CODEC] iteration $it: scanning /proc for $VIDEO_APP instances holding a /dev/video* node"
        users_rc=0
        vseek_app_video_users "$VS_DIR/users-$it.txt" || users_rc=$?
        if [ "$users_rc" -eq 0 ]; then
            log_file_with_label "$VS_CODEC-still-open" "$VS_DIR/users-$it.txt"
            why="an $VIDEO_APP instance still holds a video node after the runs exited ($(head -n 1 "$VS_DIR/users-$it.txt"))"
            break
        elif [ "$users_rc" -eq 2 ]; then
            log_file_with_label "$VS_CODEC-users-scan" "$VS_DIR/users-$it.txt"
            log_file_with_label "$VS_CODEC-blocked-tasks" "$VS_DIR/users-$it.txt.blocked"
            why="the /proc scan for $VIDEO_APP instances holding a video node did not finish within 30s ($(head -n 1 "$VS_DIR/users-$it.txt.blocked" 2>/dev/null || echo 'no task in uninterruptible sleep'))"
            break
        elif [ "$users_rc" -eq 3 ]; then
            log_file_with_label "$VS_CODEC-users-scan" "$VS_DIR/users-$it.txt"
            why="the /proc scan for $VIDEO_APP instances holding a video node failed: $(head -n 1 "$VS_DIR/users-$it.txt")"
            break
        fi
        it=$((it + 1))
    done
    if [ -n "$why" ]; then
        test_result_record FAIL "[$VS_CODEC] iteration $it of $ITERATIONS seed=$it_seed failed: $why"
    else
        test_result_record PASS "[$VS_CODEC] $ITERATIONS iterations of IDR and random seeks verified, no app instance left holding a video node"
    fi
done
[ "$ran" -gt 0 ] || test_result_finish_skip_unless_failed "No codec of [$CODECS] could be prepared, see the per-codec SKIP lines"
vseek_kernel_gate stability
test_result_finish
