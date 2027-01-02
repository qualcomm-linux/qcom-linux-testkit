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
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_10bit.sh"

TESTNAME="Video_V4L2_Decode_10bit_HDR_Output_Colorimetry"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "Video 10-bit HDR10 colorimetry validation interrupted"' HUP INT TERM

STREAMS=""
CODEC="hevc"
CLIP=""
NODE=""
EXPECT_QUANT="limited"
TIMEOUT="30"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Verify that a V4L2 stateful decoder reports the HDR10 colorimetry of a 10-bit
stream on its CAPTURE queue after SOURCE_CHANGE: colorspace BT.2020, Y'CbCr
BT.2020 non-constant luminance, SMPTE ST 2084 transfer and the signalled range.
  --streams <value>  Clip directory or tar archive, used only to resolve --clip
  --codec <value>  hevc or av1 (only hevc has a generated HDR10 stream); VP9
                   carries no transfer characteristics, so no HDR10 signalling
  --clip <value>  HDR10 clip name or path, default the generated HDR10 Main10 stream
  --node <value>  /dev/videoN decoder node, default the first one offering the codec
  --expect-quant <value>  limited (default, as the generated stream signals), full or any
  --timeout <value>  Seconds to wait for SOURCE_CHANGE
EOF
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --streams) STREAMS="$2" ;;
            --codec) CODEC="$2" ;;
            --clip) CLIP="$2" ;;
            --node) NODE="$2" ;;
            --expect-quant) EXPECT_QUANT="$2" ;;
            --timeout) TIMEOUT="$2" ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 grep sed find sort head tar tr awk uname; then
    test_result_finish SKIP "python3 or a core tool is unavailable, the V4L2 ioctl client needs python3"
fi
case "$CODEC" in
    hevc|av1) ;;
    # The VP9 colour_config holds only color_space and color_range, with no
    # transfer characteristics, so a VP9 stream cannot signal SMPTE ST 2084.
    vp9) test_result_finish FAIL "--codec vp9 cannot be used: VP9 bitstreams carry no transfer characteristics, HDR10 colorimetry cannot be signalled; use hevc or av1" ;;
    *) test_result_finish FAIL "--codec must be hevc or av1, got $CODEC" ;;
esac
case "$EXPECT_QUANT" in
    any|limited|full) ;;
    *) test_result_finish FAIL "--expect-quant must be any, limited or full, got $EXPECT_QUANT" ;;
esac
v10_require_int "TIMEOUT" "$TIMEOUT" 1
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
# Seed the wall clock before the first step so console timestamps match the
# LAVA and kernel logs; durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; console timestamps are not the real time"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
if ! V10_WHY=$(v10_check_streams "$STREAMS" "$CLIP"); then
    test_result_finish FAIL "$V10_WHY"
fi
# The clip pack is searched only to resolve an explicit --clip: a staged
# 10-bit clip is not known to carry an HDR10 colour description, so without
# --clip the generated HDR10 stream is the stimulus.
CLIPS=""
if [ -n "$CLIP" ] && [ -n "$STREAMS" ] && [ -e "$STREAMS" ]; then
    CLIPS=$(video_prepare_stream_dir "$STREAMS" "$OUT_DIR/clips") ||
        test_result_finish FAIL "Cannot use clips --streams=$STREAMS, provide a readable directory or tar archive"
fi
if ! CLIPFILE=$(v10_resolve_clip "$CLIPS" "$CODEC" "$CLIP" hdr10 "$OUT_DIR/gen"); then
    test_result_finish SKIP "No HDR10 $CODEC clip (--clip=${CLIP:-unset}), only hevc has a generated HDR10 stream, pass --clip with an HDR10 stream"
fi
log_info "Test=$TESTNAME kernel=$(uname -r) codec=$CODEC clip=$CLIPFILE node=${NODE:-auto} quant=$EXPECT_QUANT timeout=${TIMEOUT}s artifacts=$OUT_DIR"

VIDEO_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
mark=$(kernel_log_mark) || test_result_finish SKIP "Validation requires a readable kernel log"

PROBE="$OUT_DIR/probe"
v10_first_probe "$CODEC" "$CLIPFILE" "$TIMEOUT" "$NODE" "$PROBE"
v10_log_colorimetry "$PROBE.log"
v10_assert_hdr10 "$PROBE.log"
if [ "$EXPECT_QUANT" != any ]; then
    v10_assert_quant "$PROBE.log" "$EXPECT_QUANT"
fi

v10_fault_gate "$mark" "$OUT_DIR/kernel.log" "$VIDEO_FAULT_MODULES" "the colorimetry probe"
test_result_finish
