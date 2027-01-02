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

TESTNAME="Video_V4L2_Decode_Random_Seek"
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
    if ! vseek_plan random random "$SEEK_COUNT" "$SEED"; then
        test_result_record FAIL "[$VS_CODEC] cannot build the random seek plan seed=$SEED"
        continue
    fi
    if vseek_seek_case random random "$VS_DIR/random.plan"; then
        test_result_record PASS "[$VS_CODEC] ${VS_PERFORMED:-?} of $SEEK_COUNT issued random seeks performed (positions seed=$SEED, targets chosen by the app), restarts only at key frames or seek targets, no stale frames, decode reached end of stream"
    else
        test_result_record FAIL "[$VS_CODEC] random seeks seed=$SEED: $VS_WHY"
    fi
done
[ "$ran" -gt 0 ] || test_result_finish_skip_unless_failed "No codec of [$CODECS] could be prepared, see the per-codec SKIP lines"
vseek_kernel_gate random
test_result_finish
