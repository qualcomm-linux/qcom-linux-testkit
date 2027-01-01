#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Video_V4L2_Decode_Dynamic_Resolution: functional validation of driver-level dynamic resolution change. One stateful decoder instance decodes streams that change resolution mid-stream (built on target with the HW encoder); every change must raise V4L2_EVENT_SOURCE_CHANGE, the capture queue is reconfigured, each segment matches the reference decode of that segment alone and the frame counts add up.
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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_drc.sh"

TESTNAME="Video_V4L2_Decode_Dynamic_Resolution"
RES_FILE="${RES_FILE:-$SCRIPT_DIR/$TESTNAME.res}"
OUT_BASE="${OUT_BASE:-$SCRIPT_DIR/results}"
DEV="${DEV:-}"
CODECS="${CODECS:-h264 hevc}"
SCENARIOS="${SCENARIOS:-ladder shrink}"
SEG_FRAMES="${SEG_FRAMES:-10}"
TIMEOUT="${TIMEOUT:-20}"
VP9_CLIP="${VP9_CLIP:-}"
VP9_EXPECT_CHANGES="${VP9_EXPECT_CHANGES:-1}"
REQUIRE="${REQUIRE:-0}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    echo "Usage: $0 [--dev /dev/videoN] [--codecs \"h264 hevc\"] [--scenarios \"ladder shrink\"] [--seg-frames N] [--timeout S] [--vp9-clip IVF] [--vp9-expect-changes N] [--require 0|1]"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dev|--codecs|--scenarios|--seg-frames|--timeout|--vp9-clip|--vp9-expect-changes|--require)
            [ $# -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --dev) DEV="$2" ;;
                --codecs) CODECS="$2" ;;
                --scenarios) SCENARIOS="$2" ;;
                --seg-frames) SEG_FRAMES="$2" ;;
                --timeout) TIMEOUT="$2" ;;
                --vp9-clip) VP9_CLIP="$2" ;;
                --vp9-expect-changes) VP9_EXPECT_CHANGES="$2" ;;
                --require) REQUIRE="$2" ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "help requested, no test run"
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done
case "$REQUIRE" in
    0|1) ;;
    *) test_result_finish FAIL "--require must be 0 or 1, got '$REQUIRE'" ;;
esac
for v in "$SEG_FRAMES" "$TIMEOUT" "$VP9_EXPECT_CHANGES"; do
    drcl_num_ok "$v" 3600 || test_result_finish FAIL "numeric options must be decimals 1-3600 without leading zeros, got '$v'"
done
for c in $CODECS; do
    case "$c" in
        h264|hevc) ;;
        *) test_result_finish FAIL "--codecs accepts h264 and hevc (vp9 via --vp9-clip), got '$c'" ;;
    esac
done
for s in $SCENARIOS; do
    drcl_scenario_sizes "$s" >/dev/null || test_result_finish FAIL "unknown scenario '$s' (ladder shrink tenchange small)"
done

OUT_DIR=$(test_create_run_directory "$OUT_BASE/$TESTNAME") ||
    test_result_finish FAIL "cannot create evidence directory under $OUT_BASE"
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

# Seed and settle the wall clock before the first step so the console
# timestamps correlate with the LAVA log; durations stay monotonic.
ensure_reasonable_clock || log_warn "system clock still looks invalid, durations stay monotonic"
wait_for_time_sync || log_warn "system clock not synchronized, durations stay monotonic"
drcl_init
DEC_PASS=0
log_info "Selection: dev=${DEV:-auto} codecs='$CODECS' scenarios='$SCENARIOS' seg_frames=$SEG_FRAMES timeout=${TIMEOUT}s vp9_clip='${VP9_CLIP:-none}' require=$REQUIRE out=$OUT_DIR"

if ! drcl_prereq; then
    test_result_finish_unavailable "$REQUIRE" "$DRCL_REASON"
fi
drcl_kmsg_begin "$OUT_DIR"

for codec in $CODECS; do
    # --require 1: a selected codec without its provider is a FAIL
    ABSENT=SKIP
    [ "$REQUIRE" = 1 ] && ABSENT=FAIL
    drcl_discover "$codec" "$DEV"
    case $? in
        0) ;;
        1) test_result_record FAIL "$codec decoder unusable: $DRCL_REASON"; continue ;;
        *) test_result_record "$ABSENT" "$codec: $DRCL_REASON (require=$REQUIRE)"; continue ;;
    esac
    log_info "$codec decoder: dev=$DRC_DEV max=${DRC_MAXW}x${DRC_MAXH}"
    if ! drcl_have_encoder "$codec"; then
        test_result_record "$ABSENT" "$codec: no GStreamer HW encoder $(drcl_encoder_element "$codec") or gst-launch-1.0, the dynamic-resolution stream cannot be built on target (require=$REQUIRE)"
        continue
    fi
    for scn in $SCENARIOS; do
        drcl_run "$codec" "$scn" "$SEG_FRAMES" "$OUT_DIR/$codec" "${codec}_$scn" "$TIMEOUT"
        case "$?" in
            0) DEC_PASS=$((DEC_PASS + 1)); test_result_record PASS "$codec $scn: $DRCL_REASON" ;;
            1) test_result_record FAIL "$codec $scn: $DRCL_REASON" ;;
            2) test_result_record SKIP "$codec $scn: $DRCL_REASON" ;;
            *) test_result_record FAIL "$codec $scn: stream build or client error: $DRCL_REASON" ;;
        esac
    done
done

if [ -n "$VP9_CLIP" ]; then
    VP9_RC=3
    if [ -r "$VP9_CLIP" ]; then
        drcl_discover vp9 "$DEV"
        VP9_RC=$?
    fi
    if [ "$VP9_RC" -eq 3 ]; then
        test_result_record FAIL "vp9: requested clip $VP9_CLIP is not readable"
    elif [ "$VP9_RC" -eq 1 ]; then
        test_result_record FAIL "vp9 decoder unusable: $DRCL_REASON"
    elif [ "$VP9_RC" -ne 0 ]; then
        test_result_record SKIP "vp9: $DRCL_REASON"
    else
        drcl_run vp9 clip 0 "$OUT_DIR/vp9" vp9_clip "$TIMEOUT" "$VP9_CLIP"
        case "$?" in
            0) DEC_PASS=$((DEC_PASS + 1)); test_result_record PASS "vp9 clip: $DRCL_REASON" ;;
            1) test_result_record FAIL "vp9 clip: $DRCL_REASON" ;;
            2) test_result_record SKIP "vp9 clip: $DRCL_REASON" ;;
            *) test_result_record FAIL "vp9 clip: client error: $DRCL_REASON" ;;
        esac
    fi
fi

drcl_kmsg_end "$OUT_DIR"
if [ "$DEC_PASS" -eq 0 ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    # only the kernel-log record may have passed: no decode ran
    test_result_finish_unavailable "$REQUIRE" "no dynamic-resolution decode ran: ${TEST_RESULT_FIRST_SKIP:-nothing selected}"
fi
test_result_finish
