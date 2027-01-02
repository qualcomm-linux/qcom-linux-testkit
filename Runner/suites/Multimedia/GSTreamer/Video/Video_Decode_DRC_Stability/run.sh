#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability validation of dynamic resolution change: repeated decodes of the
# same DRC stream, each judged for caps order and frame counts, with process,
# file handle and kernel memory health checked across the run.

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

TESTNAME="Video_Decode_DRC_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CODEC=""
SEQUENCE="1080p_2160p_1080p"
# Used instead of the default SEQUENCE on targets whose decoder or encoder
# stops below 2160p. A sequence given with --sequence has no fallback.
SEQUENCE_FALLBACK="720p_1080p_720p"
ITERATIONS=10
DURATION=0
FRAMES=30
STACK="auto"
TIMEOUT=180
FILE_GROWTH=256
TASK_GROWTH=64
MEM_GROWTH_KB=20480
CODECS="h264,h265"

usage() {
    cat <<EOF
Usage: $0 [--codec h264|h265] [--sequence NAME] [--iterations N] [--duration SEC]
          [--frames N] [--stack S] [--timeout SEC] [--mem-growth-kb KB]
          [--file-growth N] [--task-growth N]

  --iterations  Decodes to run (default $ITERATIONS).
  --duration    When above 0, keep decoding for this many seconds instead, at
                least one iteration (default $DURATION).
  --sequence    DRC sequence (default $SEQUENCE, or $SEQUENCE_FALLBACK
                where the target stops below 2160p).
  --codec       Codec, default the first of $CODECS with a decoder.
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --codec|--sequence|--iterations|--duration|--frames|--stack|--timeout|--mem-growth-kb|--file-growth|--task-growth)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --codec) CODEC=$2 ;;
                    --sequence) SEQUENCE=$2; SEQUENCE_FALLBACK="" ;;
                    --iterations) ITERATIONS=$2 ;;
                    --duration) DURATION=$2 ;;
                    --frames) FRAMES=$2 ;;
                    --stack) STACK=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
                    --mem-growth-kb) MEM_GROWTH_KB=$2 ;;
                    --file-growth) FILE_GROWTH=$2 ;;
                    --task-growth) TASK_GROWTH=$2 ;;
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
    vdrc_positive_int "$ITERATIONS" || return 1
    vdrc_positive_int "$FRAMES" || return 1
    vdrc_positive_int "$TIMEOUT" || return 1
    case "$DURATION" in ''|*[!0-9]*) return 1 ;; esac
    case "$FILE_GROWTH$TASK_GROWTH" in *[!0-9]*) return 1 ;; esac
    case "$MEM_GROWTH_KB" in ''|*[!0-9]*) return 1 ;; esac
    case "$STACK" in upstream|downstream|auto) ;; *) return 1 ;; esac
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

# Build the stream once, falling back from the default sequence when this
# target cannot carry it; every iteration then decodes the same stream.
vdrc_codec_ready "$CODEC"
ready_rc=$?
if [ "$ready_rc" -eq 2 ]; then
    test_result_finish FAIL "$VDRC_REASON"
elif [ "$ready_rc" -ne 0 ]; then
    test_result_finish SKIP "$VDRC_REASON"
fi
vdrc_pick_sequence "$CODEC" "$SEQUENCE" "$SEQUENCE_FALLBACK" "$FRAMES" "$STREAM_DIR" "$TIMEOUT"
build_rc=$?
if [ "$build_rc" -eq 3 ]; then
    test_result_finish SKIP "$CODEC $VDRC_SEQ: $VDRC_REASON"
elif [ "$build_rc" -ne 0 ]; then
    test_result_finish FAIL "$CODEC $VDRC_SEQ: cannot build the stream: $VDRC_REASON"
fi
SEQUENCE="$VDRC_SEQ"

# Count live gst-launch processes of this shell's children.
gst_procs() {
    pgrep gst-launch 2>/dev/null | wc -l
}

procs0=$(gst_procs)
snap0="$(system_resource_snapshot)"
RESOURCES="$OUT_DIR/resources.log"
: >"$RESOURCES"
BASE=""
log_info "start $snap0 gst-launch processes=$procs0"
log_info "codec=$CODEC sequence=$SEQUENCE iterations=$ITERATIONS duration=${DURATION}s frames=$FRAMES"

start=$(get_monotonic_seconds)
i=0
bad=0
while :; do
    i=$((i + 1))
    if vdrc_case "$CODEC" "$SEQUENCE" "$FRAMES" "$STREAM_DIR" true "" "$TIMEOUT" "$STACK"; then
        log_info "iteration $i: PASS $VDRC_MSG"
        snap_i="$(system_resource_snapshot)"
        printf '%s %s\n' "$i" "$snap_i" >>"$RESOURCES"
        # The first iteration is the warm-up: it loads firmware and fills the
        # driver and GStreamer caches, so growth is judged from its end.
        if [ "$i" -eq 1 ]; then BASE="$snap_i"; fi
    else
        if [ "$VDRC_STATUS" = SKIP ]; then
            test_result_finish SKIP "iteration $i: $VDRC_MSG"
        fi
        test_result_record FAIL "iteration $i: $VDRC_MSG (first failing iteration)"
        bad=1
        break
    fi
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(get_monotonic_seconds) - start)) -lt "$DURATION" ] || break
    elif [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
done
if [ "$bad" -eq 0 ]; then
    test_result_record PASS "$i iterations: ordered caps transitions and exact frame counts every time"
fi

procs1=$(gst_procs)
if [ "$procs1" -gt "$procs0" ]; then
    test_result_record FAIL "gst-launch processes left behind: $procs0 -> $procs1"
fi
snap1="$(system_resource_snapshot)"
log_info "final $snap1"
log_info "MemAvailable change $(( $(system_resource_field "$snap0" mem_available_kb) - $(system_resource_field "$snap1" mem_available_kb) ))kB (reported, not judged: page cache moves it)"
if [ -n "$BASE" ] && [ "$i" -ge 3 ]; then
    WINDOW="$OUT_DIR/resources-window.log"
    system_resource_series_from "$RESOURCES" 1 "$WINDOW" >/dev/null || : >"$WINDOW"
    log_info "Per iteration, iteration:kB, kernel_kb $(system_resource_series_field "$WINDOW" kernel_kb)"
    if growth="$(system_resource_growth "$BASE" "$snap1" "$FILE_GROWTH" "$TASK_GROWTH" - -)"; then
        test_result_record PASS "file handles and tasks stable from iteration 1 to $i: $(system_resource_summary "$BASE" "$snap1")"
    else
        test_result_record FAIL "resource growth from iteration 1 to $i: $(printf '%s' "$growth" | tr '\n' ';'), see $RESOURCES"
    fi
    trend=$(system_resource_trend_growth kernel_kb "$WINDOW" "$MEM_GROWTH_KB" iteration)
    case $? in
        0) test_result_record PASS "kernel-held memory has no steady growth from iteration 1 to $i: kernel_kb $trend, not both above +$MEM_GROWTH_KB kB" ;;
        1) test_result_record FAIL "kernel-held memory grew steadily from iteration 1 to $i: kernel_kb $trend, both above +$MEM_GROWTH_KB kB: the decoder may leak, see $RESOURCES" ;;
        *) log_info "kernel_kb trend not judged: fewer than 2 readable increments in $WINDOW" ;;
    esac
else
    log_info "Fewer than 3 iterations ran: resource growth was not judged (use --iterations 3 or more)"
fi
vdrc_kernel_scan "$OUT_DIR"
test_result_finish
