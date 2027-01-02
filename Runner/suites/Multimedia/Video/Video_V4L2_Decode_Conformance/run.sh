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

TESTNAME="Video_V4L2_Decode_Conformance"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by vc_setup
VC_DEFAULT_MANIFEST="$SCRIPT_DIR/conformance_manifest.txt"

# usage: print the supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Bit-exact decode of conformance streams through iris_v4l2_test, per-frame MD5
and frame count against the reference, in the end-of-stream drain variant (queued drain opt-in).
Streams below the decoder's VIDIOC_ENUM_FRAMESIZES minimum must be rejected cleanly.
EOF
    vc_usage_common
    vc_usage_variants
}

# parse_args <arguments>...: explicit values are validated before any evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        vc_need_value "$1" "$#" "${2:-}"
        if ! vc_parse_option "$1" "$2" && ! vc_parse_variant_option "$1" "$2"; then
            test_result_finish FAIL "Unknown option=$1"
        fi
        shift 2
    done
}

parse_args "$@"
vc_setup "$TESTNAME"
vc_prepare_rows
vc_note_unrunnable_variants
if [ "$VC_ROWS" -eq 0 ] && [ "$VC_REJECT_ROWS" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No conformance stream is runnable, see the per-stream SKIP reasons above"
fi

EXECUTED=""
# Streams below the decoder's minimum frame size run first: each must be
# rejected cleanly, and the conformance rows decoded after them show that the
# decoder still works.
n=$VC_REJECT_ROWS
i=1
while [ "$i" -le "$n" ]; do
    row=$(sed -n "${i}p" "$VC_OUT_DIR/rows.reject")
    codec=$(vc_field "$row" 2)
    base=$(basename "$(vc_field "$row" 1)")
    log_info "Below-minimum stream $i/$n clip=$base codec=$codec size=$(vc_field "$row" 3)x$(vc_field "$row" 4), expecting a clean rejection"
    rc=0
    vc_decode_reject "$row" "r$i" || rc=$?
    case "$rc" in
        0) test_result_record PASS "$base ($codec, below minimum size): $VC_REASON" ;;
        2) test_result_record SKIP "$base ($codec, below minimum size): $VC_REASON" ;;
        *) test_result_record FAIL "$base ($codec, below minimum size): not a clean rejection, $VC_REASON" ;;
    esac
    i=$((i + 1))
done

n=$(wc -l <"$VC_OUT_DIR/rows.run" | tr -d ' ')
i=1
while [ "$i" -le "$n" ]; do
    row=$(sed -n "${i}p" "$VC_OUT_DIR/rows.run")
    clip=$(vc_field "$row" 1)
    codec=$(vc_field "$row" 2)
    base=$(basename "$clip")
    for variant in $(vc_variants_list); do
        tag="s$i-$variant"
        log_info "Stream $i/$n clip=$base codec=$codec size=$(vc_field "$row" 3)x$(vc_field "$row" 4) frames=$(vc_field "$row" 5) variant=$variant"
        rc=0
        vc_decode_one "$row" "$tag" "$variant" 1 || rc=$?
        case "$rc" in
            0)
                test_result_record PASS "$base ($codec, $variant): $VC_FRAMES frames bit-exact against the reference, $VC_FPS fps"
                case " $EXECUTED " in
                    *" $codec "*) ;;
                    *) EXECUTED="$EXECUTED $codec" ;;
                esac
                ;;
            2)
                test_result_record SKIP "$base ($codec, $variant): $VC_REASON"
                ;;
            *)
                test_result_record FAIL "$base ($codec, $variant): $VC_REASON"
                case " $EXECUTED " in
                    *" $codec "*) ;;
                    *) EXECUTED="$EXECUTED $codec" ;;
                esac
                ;;
        esac
    done
    i=$((i + 1))
done
vc_codec_gate "$EXECUTED"
test_result_finish
