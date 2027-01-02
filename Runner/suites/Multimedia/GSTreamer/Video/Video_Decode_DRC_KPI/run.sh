#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI of dynamic resolution change decoding: decode throughput in frames per
# second of a DRC stream with sync=true, warm-up run excluded, with median,
# minimum and maximum over the samples. Goals are optional.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_gstreamer.sh"
# shellcheck disable=SC1090,SC1091
[ -f "$TOOLS/lib_video.sh" ] && . "$TOOLS/lib_video.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_video_drc.sh"

TESTNAME="Video_Decode_DRC_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CODEC=""
SEQUENCE="1080p_720p"
SAMPLES=5
FRAMES=60
FPS=30
STACK="auto"
TIMEOUT=240
MIN_FPS=""
CODECS="h264,h265"

usage() {
    cat <<EOF
Usage: $0 [--codec h264|h265] [--sequence NAME] [--samples N] [--frames N]
          [--fps N] [--stack S] [--timeout SEC] [--min-fps F]

  Decodes the DRC stream with sync=true (raw stream stamped at --fps), one
  warm-up decode, then --samples measured decodes. Reports frames per second
  as median, min and max. --min-fps F makes a median below F a FAIL; without
  it nothing is judged beyond the measurement being valid.
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --codec|--sequence|--samples|--frames|--fps|--stack|--timeout|--min-fps)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --codec) CODEC=$2 ;;
                    --sequence) SEQUENCE=$2 ;;
                    --samples) SAMPLES=$2 ;;
                    --frames) FRAMES=$2 ;;
                    --fps) FPS=$2 ;;
                    --stack) STACK=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
                    --min-fps) MIN_FPS=$2 ;;
                esac
                shift 2
                ;;
            --help|-h)
                usage
                test_result_finish SKIP "usage requested"
                ;;
            *) return 1 ;;
        esac
    done
    vdrc_positive_int "$SAMPLES" || return 1
    vdrc_positive_int "$FRAMES" || return 1
    vdrc_positive_int "$FPS" || return 1
    vdrc_positive_int "$TIMEOUT" || return 1
    case "$STACK" in upstream|downstream|auto) ;; *) return 1 ;; esac
    case "$MIN_FPS" in *[!0-9.]*|.|*.*.*) return 1 ;; esac
    vdrc_sequence_sizes "$SEQUENCE" >/dev/null || return 1
    if [ -n "$CODEC" ]; then
        vdrc_codec_valid "$CODEC" || return 1
        [ "$CODEC" != vp9 ] || return 1
    fi
    return 0
}

on_signal() {
    vdrc_load_stop
    test_result_finish FAIL "$TESTNAME interrupted by signal"
}
trap on_signal HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi

if ! check_dependencies "$GSTBIN" "$GSTINSPECT" awk grep sed; then
    test_result_finish SKIP "missing GStreamer or shell tools"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
vdrc_evidence_init "$OUT_DIR"
STACK=$(vdrc_detect_stack "$STACK")
log_info "Test: $TESTNAME stack=$STACK evidence=$OUT_DIR"
vdrc_kernel_begin

if [ -z "$CODEC" ]; then
    CODEC=$(vdrc_pick_codec "$CODECS")
    pick_rc=$?
    if [ "$pick_rc" -eq 2 ]; then
        test_result_finish FAIL "hardware video decoder present but unusable (codec evidence above)"
    elif [ "$pick_rc" -ne 0 ]; then
        test_result_finish SKIP "no H.264 or HEVC hardware decoder"
    fi
fi
STREAM_DIR="$OUT_DIR/streams"
mkdir -p "$STREAM_DIR"
TABLE="$OUT_DIR/drc_kpi.csv"
printf 'sample,frames,elapsed_ms,fps\n' >"$TABLE"
log_info "KPI workload: $CODEC $SEQUENCE frames/segment=$FRAMES sync=true fps=$FPS samples=$SAMPLES (warm-up excluded); build: $(uname -r)"

# Warm-up decode, also builds the stream; its verdict gates the measurement.
if ! vdrc_case "$CODEC" "$SEQUENCE" "$FRAMES" "$STREAM_DIR" true "$FPS" "$TIMEOUT" "$STACK"; then
    if [ "$VDRC_STATUS" = SKIP ]; then
        test_result_finish SKIP "warm-up: $VDRC_MSG"
    fi
    test_result_finish FAIL "warm-up decode: $VDRC_MSG"
fi
nseg=$(vdrc_sequence_sizes "$SEQUENCE" | wc -w)
total=$((nseg * FRAMES))

s=0
while [ "$s" -lt "$SAMPLES" ]; do
    s=$((s + 1))
    if ! vdrc_case "$CODEC" "$SEQUENCE" "$FRAMES" "$STREAM_DIR" true "$FPS" "$TIMEOUT" "$STACK"; then
        test_result_finish FAIL "sample $s invalid: $VDRC_MSG"
    fi
    if [ "$VDRC_ELAPSED_MS" -le 0 ]; then
        test_result_finish FAIL "sample $s: no elapsed time in the gst-launch log"
    fi
    fps=$(awk -v f="$total" -v ms="$VDRC_ELAPSED_MS" 'BEGIN { printf "%.2f", f * 1000 / ms }')
    printf '%s,%s,%s,%s\n' "$s" "$total" "$VDRC_ELAPSED_MS" "$fps" >>"$TABLE"
    log_info "sample $s: $total frames in ${VDRC_ELAPSED_MS}ms = $fps fps"
done

stats=$(tail -n +2 "$TABLE" | cut -d, -f4 | sort -n | awk '
    { v[NR] = $1 }
    END {
        m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
        printf "%.2f %.2f %.2f", m, v[1], v[NR]
    }')
# shellcheck disable=SC2086
set -- $stats
log_info "KPI table ($TABLE):"
sed 's/^/    /' "$TABLE"
log_info "KPI decode_fps: median=$1 min=$2 max=$3 fps over $SAMPLES samples ($CODEC $SEQUENCE)"

# Unpaced throughput: sync=false and no stamped framerate, so the decoder and
# the renegotiation at the size change set the time, not the 30 fps pacing.
UTABLE="$OUT_DIR/drc_kpi_unpaced.csv"
printf 'sample,frames,elapsed_ms,fps\n' >"$UTABLE"
s=0
while [ "$s" -lt "$SAMPLES" ]; do
    s=$((s + 1))
    if ! vdrc_case "$CODEC" "$SEQUENCE" "$FRAMES" "$STREAM_DIR" false "" "$TIMEOUT" "$STACK"; then
        test_result_finish FAIL "unpaced sample $s invalid: $VDRC_MSG"
    fi
    if [ "$VDRC_ELAPSED_MS" -le 0 ]; then
        test_result_finish FAIL "unpaced sample $s: no elapsed time in the gst-launch log"
    fi
    ufps=$(awk -v f="$total" -v ms="$VDRC_ELAPSED_MS" 'BEGIN { printf "%.2f", f * 1000 / ms }')
    printf '%s,%s,%s,%s\n' "$s" "$total" "$VDRC_ELAPSED_MS" "$ufps" >>"$UTABLE"
    log_info "unpaced sample $s: $total frames in ${VDRC_ELAPSED_MS}ms = $ufps fps"
done
ustats=$(tail -n +2 "$UTABLE" | cut -d, -f4 | sort -n | awk '
    { v[NR] = $1 }
    END {
        m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
        printf "%.2f %.2f %.2f", m, v[1], v[NR]
    }')
# shellcheck disable=SC2086
set -- $ustats
log_info "KPI unpaced table ($UTABLE):"
sed 's/^/    /' "$UTABLE"
log_info "KPI decode_unpaced_fps: median=$1 min=$2 max=$3 fps over $SAMPLES samples (sync=false, includes the renegotiation at each size change; reported, no goal)"
# shellcheck disable=SC2086
set -- $stats
if [ -n "$MIN_FPS" ]; then
    if awk -v m="$1" -v g="$MIN_FPS" 'BEGIN { exit (m + 0 >= g + 0) ? 0 : 1 }'; then
        test_result_record PASS "median $1 fps meets the goal $MIN_FPS fps"
    else
        test_result_record FAIL "median $1 fps is below the goal $MIN_FPS fps (min $2, max $3)"
    fi
else
    test_result_record PASS "measured median $1 fps (min $2, max $3), no goal supplied"
fi
vdrc_kernel_scan "$OUT_DIR"
test_result_finish
