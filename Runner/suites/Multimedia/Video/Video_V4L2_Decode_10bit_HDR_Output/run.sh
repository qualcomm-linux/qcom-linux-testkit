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

TESTNAME="Video_V4L2_Decode_10bit_HDR_Output"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "Video 10-bit decode output validation interrupted"' HUP INT TERM

STREAMS=""
CODEC="hevc"
CLIP=""
NODE=""
EXPECT_HDR10="no"
EXPECT_QUANT="any"
TIMEOUT="30"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Verify that a V4L2 stateful decoder offers a 10-bit CAPTURE format (P010 or QC10C)
for a 10-bit stream after SOURCE_CHANGE, accepts each one, and reports the HDR
colorimetry that the stream signals.
  --streams <value>  Clip directory or tar archive holding the 10-bit streams
  --codec <value>  hevc, vp9 or av1
  --clip <value>  10-bit clip name or path, default the first 10-bit named clip of the codec
  --node <value>  /dev/videoN decoder node, default the first one offering the codec
  --expect-hdr10 <value>  yes requires BT.2020, ST 2084 and non-constant-luminance Y'CbCr, no skips the check
  --expect-quant <value>  any, limited or full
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
            --expect-hdr10) EXPECT_HDR10="$2" ;;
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 grep sed find sort head tar uname; then
    test_result_finish SKIP "python3 or a core tool is unavailable, the V4L2 ioctl client needs python3"
fi
case "$CODEC" in
    hevc|vp9|av1) ;;
    *) test_result_finish FAIL "--codec must be hevc, vp9 or av1, got $CODEC" ;;
esac
case "$EXPECT_HDR10" in
    yes|no) ;;
    *) test_result_finish FAIL "--expect-hdr10 must be yes or no, got $EXPECT_HDR10" ;;
esac
case "$EXPECT_QUANT" in
    any|limited|full) ;;
    *) test_result_finish FAIL "--expect-quant must be any, limited or full, got $EXPECT_QUANT" ;;
esac
if ! printf '%s\n' "$TIMEOUT" | grep -Eq '^[1-9][0-9]{0,2}$'; then
    test_result_finish FAIL "--timeout must be 1 to 999 seconds, got $TIMEOUT"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
# Seed the wall clock before the first step so console timestamps match the
# LAVA and kernel logs; durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; console timestamps are not the real time"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
CLIPS=""
if ! V10_WHY=$(v10_check_streams "$STREAMS" "$CLIP"); then
    test_result_finish FAIL "$V10_WHY"
fi
if [ -n "$STREAMS" ] && [ ! -e "$STREAMS" ]; then
    STREAMS=""
fi
if [ -n "$STREAMS" ]; then
    CLIPS=$(video_prepare_stream_dir "$STREAMS" "$OUT_DIR/clips") ||
        test_result_finish FAIL "Cannot use clips --streams=$STREAMS, provide a readable directory or tar archive"
fi
V10_HDR=sdr
[ "$EXPECT_HDR10" != "yes" ] || V10_HDR=hdr10
if ! CLIPFILE=$(v10_resolve_clip "$CLIPS" "$CODEC" "$CLIP" "$V10_HDR" "$OUT_DIR/gen"); then
    test_result_finish SKIP "No 10-bit $CODEC clip found (--clip=${CLIP:-unset}, searched ${CLIPS:-none} for 10b/main10/hdr names), only hevc has a generated fallback, pass --clip or a pack with a 10-bit stream"
fi
log_info "Test=$TESTNAME kernel=$(uname -r) codec=$CODEC clip=$CLIPFILE node=${NODE:-auto} hdr10=$EXPECT_HDR10 quant=$EXPECT_QUANT timeout=${TIMEOUT}s artifacts=$OUT_DIR"

VIDEO_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
mark=$(kernel_log_mark) || test_result_finish SKIP "Validation requires a readable kernel log"

PROBE="$OUT_DIR/probe"
v10_first_probe "$CODEC" "$CLIPFILE" "$TIMEOUT" "$NODE" "$PROBE"
test_result_record PASS "10-bit $CODEC stream negotiated CAPTURE format $V10_GFMT after SOURCE_CHANGE (G_FMT), offered [$V10_FORMATS]"
for f in $(printf '%s\n' "$V10_TEN" | tr ',' ' '); do
    got=$(v10_kv "$PROBE.log" "s_fmt.$f")
    if [ "$got" = "$f" ]; then
        test_result_record PASS "10-bit CAPTURE format $f accepted by S_FMT and read back"
    else
        test_result_record FAIL "10-bit CAPTURE format $f enumerated but S_FMT returned ${got:-nothing}"
    fi
done

v10_log_colorimetry "$PROBE.log"
if [ "$EXPECT_HDR10" = yes ]; then
    v10_assert_hdr10 "$PROBE.log"
fi
if [ "$EXPECT_QUANT" != any ]; then
    v10_assert_quant "$PROBE.log" "$EXPECT_QUANT"
fi

v10_fault_gate "$mark" "$OUT_DIR/kernel.log" "$VIDEO_FAULT_MODULES" "the format probe"
test_result_finish
