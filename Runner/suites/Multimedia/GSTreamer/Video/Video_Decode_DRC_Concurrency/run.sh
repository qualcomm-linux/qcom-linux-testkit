#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Concurrency validation of dynamic resolution change: overlapping DRC decode
# sessions on the V4L2 hardware decoders, first idle and then under CPU load.
# Every session must keep its own ordered caps transitions and frame count.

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

TESTNAME="Video_Decode_DRC_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CODECS="h264,h265"
SESSIONS=auto
FRAMES=30
STACK="auto"
LOAD_WORKERS=auto
PACE_FPS=30
# Per-buffer delay (us) in the counting identity element: a session lasts about
# FRAMES x segments x 33 ms however fast the decoder is, so the sessions
# overlap (a 60 frame decode otherwise ends in ~100 ms, shorter than the
# start skew of the workers).
VDRC_IDENT_ARGS="sleep-time=33000"
export VDRC_IDENT_ARGS
TIMEOUT=240
SEQ_A="1080p_720p"
SEQ_B="720p_2160p"
# Used instead of the default SEQ_B on targets whose decoder or encoder stops
# below 2160p (the sessions still mix sizes and codecs). A sequence given with
# --seq-a/--seq-b has no fallback.
SEQ_A_FALLBACK=""
SEQ_B_FALLBACK="240p_720p_1080p"

usage() {
    cat <<EOF
Usage: $0 [--codecs LIST] [--sessions N] [--frames N] [--stack S]
          [--load-workers N] [--timeout SEC] [--seq-a NAME] [--seq-b NAME]

  --sessions N|auto
                  Overlapping decode sessions, 2 to 8 (default $SESSIONS: the
                  sessions of the largest sequence size the codec core admits
                  at $PACE_FPS fps each, from the frame rate its V4L2 node
                  reports for that size, at most 8; 2 when no node reports one).
  --codecs        Codecs the sessions rotate through (default $CODECS);
                  codecs without a decoder are left out.
  --load-workers N|auto
                  CPU burners of the second round, 0 disables it (default
                  $LOAD_WORKERS: one per online CPU).
  --seq-a/--seq-b Sequences the sessions alternate between (default $SEQ_A and
                  $SEQ_B, or $SEQ_B_FALLBACK where the target stops below 2160p).
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --codecs|--sessions|--frames|--stack|--load-workers|--timeout|--seq-a|--seq-b)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --codecs) CODECS=$2 ;;
                    --sessions) SESSIONS=$2 ;;
                    --frames) FRAMES=$2 ;;
                    --stack) STACK=$2 ;;
                    --load-workers) LOAD_WORKERS=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
                    --seq-a) SEQ_A=$2; SEQ_A_FALLBACK="" ;;
                    --seq-b) SEQ_B=$2; SEQ_B_FALLBACK="" ;;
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
    vdrc_positive_int "$FRAMES" || return 1
    vdrc_positive_int "$TIMEOUT" || return 1
    if [ "$SESSIONS" != auto ]; then
        vdrc_positive_int "$SESSIONS" || return 1
        [ "$SESSIONS" -ge 2 ] && [ "$SESSIONS" -le 8 ] || return 1
    fi
    case "$LOAD_WORKERS" in auto) ;; ''|*[!0-9]*) return 1 ;; esac
    case "$STACK" in upstream|downstream|auto) ;; *) return 1 ;; esac
    vdrc_sequence_sizes "$SEQ_A" >/dev/null || return 1
    vdrc_sequence_sizes "$SEQ_B" >/dev/null || return 1
    for pa_c in $(printf '%s' "$CODECS" | tr ',' ' '); do
        vdrc_codec_valid "$pa_c" || return 1
        [ "$pa_c" != vp9 ] || return 1
    done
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

STREAM_DIR="$OUT_DIR/streams"
mkdir -p "$STREAM_DIR"

# Codecs with a decoder and an encoder on this target.
usable=""
for c in $(printf '%s' "$CODECS" | tr ',' ' '); do
    vdrc_codec_ready "$c"
    crc=$?
    if [ "$crc" -eq 0 ]; then
        usable="$usable $c"
    elif [ "$crc" -eq 2 ]; then
        test_result_finish FAIL "$VDRC_REASON"
    else
        log_info "codec $c left out: $VDRC_REASON"
    fi
done
if [ -z "$usable" ]; then
    test_result_finish SKIP "no hardware decoder for $CODECS"
fi
if [ "$LOAD_WORKERS" = auto ]; then
    LOAD_WORKERS=$(online_cpu_count)
    log_info "load-workers=auto: $LOAD_WORKERS, one per online CPU"
fi
if [ "$SESSIONS" = auto ]; then
    # The sessions alternate between the two sequences, so each one can be at
    # the largest size of either; the core load budget is sized for that.
    cap_size=""
    cap_fps=""
    for cap_pair in "$SEQ_A $SEQ_B" "${SEQ_A_FALLBACK:-$SEQ_A} ${SEQ_B_FALLBACK:-$SEQ_B}"; do
        cap_all=""
        for cap_seq in $cap_pair; do
            cap_all="$cap_all $(vdrc_sequence_sizes "$cap_seq")"
        done
        # shellcheck disable=SC2086
        cap_size=$(vdrc_largest_size $cap_all)
        cap_fps=$(vdrc_core_max_fps "$cap_size")
        [ -z "$cap_fps" ] || break
    done
    if [ -z "$cap_fps" ]; then
        SESSIONS=2
        log_info "sessions=auto: no iris or msm_vidc V4L2 node reports a core frame rate at $cap_size, running 2 sessions (the minimum overlap)"
    else
        SESSIONS=$((cap_fps / PACE_FPS))
        log_info "sessions=auto: the codec core reports $cap_fps fps for one $cap_size stream, $PACE_FPS fps per session -> $SESSIONS sessions"
        if [ "$SESSIONS" -lt 2 ]; then
            test_result_finish SKIP "the codec core admits $SESSIONS session(s) of $cap_size at $PACE_FPS fps (it reports $cap_fps fps at that size), so no two sessions can overlap; give --seq-a/--seq-b sequences of smaller sizes"
        fi
        if [ "$SESSIONS" -gt 8 ]; then
            SESSIONS=8
            log_info "sessions=auto: capped at 8, the generic bound of this suite"
        fi
    fi
fi
log_info "sessions=$SESSIONS codecs:$usable frames=$FRAMES load-workers=$LOAD_WORKERS"

# Build one stream per distinct (codec, sequence) first, serially.
plan=""
i=0
while [ "$i" -lt "$SESSIONS" ]; do
    n=$(printf '%s\n' "$usable" | wc -w)
    idx=$((i % n + 1))
    codec=$(printf '%s\n' "$usable" | awk -v n="$idx" '{ print $n }')
    if [ $((i % 2)) -eq 0 ]; then
        seq="$SEQ_A"; fallback="$SEQ_A_FALLBACK"
    else
        seq="$SEQ_B"; fallback="$SEQ_B_FALLBACK"
    fi
    vdrc_codec_ready "$codec"
    vdrc_pick_sequence "$codec" "$seq" "$fallback" "$FRAMES" "$STREAM_DIR" "$TIMEOUT"
    brc=$?
    if [ "$brc" -eq 3 ]; then
        test_result_finish SKIP "session $i: $VDRC_REASON"
    elif [ "$brc" -ne 0 ]; then
        test_result_finish FAIL "session $i: cannot build the stream: $VDRC_REASON"
    fi
    plan="$plan $codec:$VDRC_SEQ"
    i=$((i + 1))
done
log_info "session plan:$plan"

run_round() {
    rr_name="$1"
    rr_pids=""
    rr_go="$OUT_DIR/${rr_name}.go"
    rm -f "$rr_go"
    rr_i=0
    for rr_p in $plan; do
        rr_codec=${rr_p%%:*}
        rr_seq=${rr_p#*:}
        vdrc_codec_ready "$rr_codec"
        rr_front=$(vdrc_front "$rr_codec" "$(vdrc_stream_file "$STREAM_DIR" "$rr_codec" "$rr_seq" "$FRAMES")" "$PACE_FPS")
        rr_log="$OUT_DIR/${rr_name}_s${rr_i}_${rr_codec}_${rr_seq}.log"
        (
            rr_dl=$(( $(get_monotonic_seconds) + 300 ))
            while [ ! -f "$rr_go" ] && [ "$(get_monotonic_seconds)" -lt "$rr_dl" ]; do
                sleep 0.05 2>/dev/null || sleep 1
            done
            rr_t0=$(vdrc_now_cs)
            vdrc_run_decode "$rr_front" "$VDRC_DEC" "$(gstreamer_v4l2_decoder_args "$STACK")" "$(vdrc_sink_element)" true "$rr_log" "$TIMEOUT"
            printf '%s\n' "$?" >"$rr_log.rc"
            printf '%s %s\n' "$rr_t0" "$(vdrc_now_cs)" >"$rr_log.t"
        ) >"$rr_log.cmd" 2>&1 &
        rr_pids="$rr_pids $!"
        rr_i=$((rr_i + 1))
    done
    : >"$rr_go"
    for rr_pid in $rr_pids; do
        wait "$rr_pid" 2>/dev/null || true
    done
    rr_ts=""
    rr_i=0
    for rr_p in $plan; do
        rr_ts="$rr_ts $OUT_DIR/${rr_name}_s${rr_i}_${rr_p%%:*}_${rr_p#*:}.log.t"
        rr_i=$((rr_i + 1))
    done
    # shellcheck disable=SC2086
    rr_ov=$(vdrc_overlap $rr_ts)
    rr_orc=$?
    # shellcheck disable=SC2086
    log_info "$rr_name session intervals (start end, centiseconds of uptime): $(cat $rr_ts 2>/dev/null | tr '\n' ';')"
    if [ "$rr_orc" -eq 0 ]; then
        test_result_record PASS "$rr_name: all $SESSIONS sessions ran at the same time (common interval $rr_ov: start end length, cs)"
    else
        test_result_record FAIL "$rr_name: the sessions did not overlap (rc=$rr_orc, $rr_ov): they ran one after another, so concurrent DRC was not exercised"
    fi
    rr_i=0
    for rr_p in $plan; do
        rr_codec=${rr_p%%:*}
        rr_seq=${rr_p#*:}
        rr_log="$OUT_DIR/${rr_name}_s${rr_i}_${rr_codec}_${rr_seq}.log"
        cat "$rr_log.cmd" 2>/dev/null
        rr_rc=$(cat "$rr_log.rc" 2>/dev/null || echo 255)
        if vdrc_analyze "$rr_log" "$rr_rc" "$(vdrc_sequence_sizes "$rr_seq")" "$FRAMES"; then
            test_result_record PASS "$rr_name session $rr_i $rr_codec $rr_seq: $VDRC_MSG"
        else
            tail -n 15 "$rr_log" | cut -c 1-300
            test_result_record FAIL "$rr_name session $rr_i $rr_codec $rr_seq: $VDRC_MSG"
        fi
        rr_i=$((rr_i + 1))
    done
}

run_round idle
if [ "$LOAD_WORKERS" -gt 0 ]; then
    vdrc_load_start "$LOAD_WORKERS"
    run_round loaded
    vdrc_load_stop
fi
vdrc_kernel_scan "$OUT_DIR"
test_result_finish
