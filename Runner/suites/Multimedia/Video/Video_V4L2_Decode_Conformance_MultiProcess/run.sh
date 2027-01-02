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

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_conformance.sh"

TESTNAME="Video_V4L2_Decode_Conformance_MultiProcess"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by vc_setup
VC_DEFAULT_MANIFEST="$SCRIPT_DIR/../Video_V4L2_Decode_Conformance/conformance_manifest.txt"
CONCURRENT="4"
SIZE="1920x1080"

# usage: print the supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
CONCURRENT separate iris_v4l2_test processes, one codec session each, released
together by a start gate on one stream. Overlap is proven from per-worker start and
end times, and every output must be bit-exact against the reference.
  --concurrent <n>  Parallel decoder processes, 2 to 16, default 4
  --size <WxH>  Preferred stream size, default 1920x1080, else the largest runnable stream
EOF
    vc_usage_common
}

# parse_args <arguments>...: explicit values are validated before any evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        vc_need_value "$1" "$#" "${2:-}"
        case "$1" in
            --concurrent) CONCURRENT="$2" ;;
            --size) SIZE="$2" ;;
            *)
                if ! vc_parse_option "$1" "$2"; then
                    test_result_finish FAIL "Unknown option=$1"
                fi
                ;;
        esac
        shift 2
    done
}

parse_args "$@"
if ! vc_is_uint "$CONCURRENT" 2 16; then
    test_result_finish FAIL "--concurrent must be between 2 and 16, got $CONCURRENT"
fi
if ! printf '%s\n' "$SIZE" | grep -Eq '^[1-9][0-9]*x[1-9][0-9]*$'; then
    test_result_finish FAIL "--size must be WxH, got $SIZE"
fi
vc_setup "$TESTNAME"
vc_prepare_rows
if [ "$VC_ROWS" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No conformance stream is runnable, see the per-stream SKIP reasons above"
fi
rows=$(vc_select_rows_per_codec "$SIZE") || test_result_finish SKIP "No runnable stream to run in parallel processes"
printf '%s\n' "$rows" >"$VC_OUT_DIR/rows.par"
nrows=$(wc -l <"$VC_OUT_DIR/rows.par" | tr -d ' ')
log_info "Multi-process streams, one per codec ($nrows), processes=$CONCURRENT:"
log_file_with_label ROWS "$VC_OUT_DIR/rows.par" 20
executed=""
i=1
while [ "$i" -le "$nrows" ]; do
    row=$(sed -n "${i}p" "$VC_OUT_DIR/rows.par")
    i=$((i + 1))
    codec=$(vc_field "$row" 2)
    base=$(basename "$(vc_field "$row" 1)")
    log_info "Multi-process clip=$base codec=$codec size=$(vc_field "$row" 3)x$(vc_field "$row" 4) processes=$CONCURRENT"

    # Baseline: one instance must be bit-exact, so a parallel mismatch is
    # attributed to the overlap and not to the stream. A failed baseline of one
    # codec does not stop the rounds of the other codecs.
    rc=0
    vc_decode_one "$row" "single-$codec" eos 1 || rc=$?
    if [ "$rc" -eq 2 ]; then
        test_result_record SKIP "$base ($codec) single-instance baseline: $VC_REASON"
        continue
    elif [ "$rc" -ne 0 ]; then
        test_result_record FAIL "$base ($codec) single-instance baseline failed before any overlap: $VC_REASON"
        executed="$executed $codec"
        if vc_codec_device_lost; then
            test_result_record FAIL "Codec device $VC_DEVICE lost its driver after the single-instance baseline of $base"
            break
        fi
        continue
    fi
    single_fps=$VC_FPS
    log_info "Baseline $base single instance: $VC_FRAMES frames, $single_fps fps"

    # Separate processes, one codec session each, started together.
    rc=0
    vc_decode_parallel "$row" "par-$codec-" "$CONCURRENT" || rc=$?
    if [ "$rc" -eq 0 ]; then
        test_result_record PASS "$CONCURRENT parallel iris_v4l2_test processes on $base ($codec) released together by a start gate, run intervals overlapped, each decoded $VC_FRAMES frames bit-exact"
    else
        test_result_record FAIL "$CONCURRENT parallel iris_v4l2_test processes on $base ($codec): $VC_REASON"
    fi
    executed="$executed $codec"
    if vc_codec_device_lost; then
        test_result_record FAIL "Codec device $VC_DEVICE lost its driver after the parallel decode of $base"
        break
    fi
done
vc_codec_gate "$executed"
test_result_finish
