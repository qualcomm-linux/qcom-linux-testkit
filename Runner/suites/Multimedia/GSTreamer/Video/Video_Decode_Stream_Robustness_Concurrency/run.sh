#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Concurrent V4L2 decode sessions: overlapping clean clients, and a clean client
# next to a damaged-stream client, optionally under CPU background load.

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
. "$TOOLS/lib_gstreamer.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_robustness.sh"
if [ -f "$TOOLS/lib_video.sh" ]; then
    # shellcheck disable=SC1091
    . "$TOOLS/lib_video.sh"
fi

TESTNAME="Video_Decode_Stream_Robustness_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
RESULTS_DIR="$PWD/results/$TESTNAME"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

CODECS="${VIDEO_CODECS:-h264,h265,vp9}"
CLIENTS="${VIDEO_CLIENTS:-auto}"
FRAMES="${VIDEO_FRAMES:-300}"
FPS="${VIDEO_FRAMERATE:-30}"
ROW_TIMEOUT="${VIDEO_ROW_TIMEOUT:-90}"
LOAD_WORKERS="${VIDEO_LOAD_WORKERS:-0}"
CLIP_PATH="${VIDEO_CLIP_PATH:-}"
DECODER_ARGS="${VIDEO_DECODER_ARGS:-auto}"
KEEP_WORK="${VIDEO_KEEP_WORK:-0}"
GST_DBG="${VIDEO_GST_DEBUG:-2}"
FAULT_MODULE_RE="${VIDEO_FAULT_MODULE_RE:-qcom-iris|iris_|qcom-venus|venus_core|venus|v4l2|vb2_|videobuf2|video-codec}"
CASES=""
SEEK_COUNT=0
SEEK_SEED=1
SEEK_HELPER="$TOOLS/video_stream_client.py"
WORK_DIR=""
LOAD_PIDS=""
CLIENT_PIDS=""

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --clients N|auto     overlapping decode sessions per round, 2..8; auto (default): the" \
        "                       decoder node's session capacity, generic bound 8 (VIDEO_CLIENTS)" \
        "  --codecs LIST        h264,h265,vp9 subset (VIDEO_CODECS)" \
        "  --frames N           frames per clip, played in real time (VIDEO_FRAMES)" \
        "  --framerate N        clip rate (VIDEO_FRAMERATE)" \
        "  --timeout SECONDS    per-pipeline bound (VIDEO_ROW_TIMEOUT)" \
        "  --load-workers N     busy-loop CPU workers during the run, 0 disables (VIDEO_LOAD_WORKERS)" \
        "  --clip-path PATH     lab clips (file, directory or tar archive): their VP9 stream stands" \
        "                       in for the VP9 rounds when the image has no VP9 encoder (VIDEO_CLIP_PATH)" \
        "  --decoder-args ARGS  auto, none or properties (VIDEO_DECODER_ARGS)" \
        "  --keep-work 0|1      keep generated clips (VIDEO_KEEP_WORK)" \
        "  -h, --help"
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage
        test_result_finish FAIL "option $1 needs a value"
    fi
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --clients) need_value "$1" "$#"; CLIENTS="$2"; shift 2 ;;
            --codecs) need_value "$1" "$#"; CODECS="$2"; shift 2 ;;
            --frames) need_value "$1" "$#"; FRAMES="$2"; shift 2 ;;
            --framerate) need_value "$1" "$#"; FPS="$2"; shift 2 ;;
            --timeout) need_value "$1" "$#"; ROW_TIMEOUT="$2"; shift 2 ;;
            --load-workers) need_value "$1" "$#"; LOAD_WORKERS="$2"; shift 2 ;;
            --clip-path) need_value "$1" "$#"; CLIP_PATH="$2"; shift 2 ;;
            --decoder-args) need_value "$1" "$#"; DECODER_ARGS="$2"; shift 2 ;;
            --keep-work) need_value "$1" "$#"; KEEP_WORK="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *) usage; test_result_finish FAIL "unknown option: $1" ;;
        esac
    done
    case "$CLIENTS" in
        auto|null) CLIENTS=auto ;;
    esac
    for pa_num in "$FRAMES" "$FPS" "$ROW_TIMEOUT" "$LOAD_WORKERS"; do
        if ! is_unsigned_number "$pa_num"; then
            usage
            test_result_finish FAIL "numeric option has invalid value: '$pa_num'"
        fi
    done
    if [ "$CLIENTS" != auto ] && ! is_unsigned_number "$CLIENTS"; then
        usage
        test_result_finish FAIL "--clients takes 2..8 or auto, got '$CLIENTS'"
    fi
    if { [ "$CLIENTS" != auto ] && { [ "$CLIENTS" -lt 2 ] || [ "$CLIENTS" -gt 8 ]; }; } || [ "$FRAMES" -eq 0 ] || [ "$FPS" -eq 0 ] || [ "$ROW_TIMEOUT" -eq 0 ]; then
        usage
        test_result_finish FAIL "out of range: clients=$CLIENTS (2..8), frames=$FRAMES, framerate=$FPS, timeout=$ROW_TIMEOUT"
    fi
}

stop_load() {
    for sl_pid in $LOAD_PIDS; do
        kill "$sl_pid" 2>/dev/null || true
        wait "$sl_pid" 2>/dev/null || true
    done
    LOAD_PIDS=""
}

# cleanup
# Stop the load workers and any session still running, drop generated clips.
cleanup() {
    stop_load
    # Each session subshell runs timeout and the pipeline below it: save its
    # descendants with their start times, so no pipeline keeps a decoder open
    # and no reused PID is signalled.
    for cl_pid in $CLIENT_PIDS; do
        cl_saved=$(process_descendants "$cl_pid" 2>/dev/null) || cl_saved=""
        kill "$cl_pid" 2>/dev/null || true
        process_kill_saved TERM "$cl_saved"
        wait "$cl_pid" 2>/dev/null || true
    done
    CLIENT_PIDS=""
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ] && [ "$KEEP_WORK" != 1 ]; then
        rm -rf "$WORK_DIR"
    fi
    gstreamer_reset_element_cache >/dev/null 2>&1 || true
    return 0
}

on_signal() {
    test_result_finalize FAIL "interrupted by signal"
    exit 1
}

start_load() {
    sl_i=0
    while [ "$sl_i" -lt "$LOAD_WORKERS" ]; do
        ( while :; do :; done ) &
        LOAD_PIDS="$LOAD_PIDS $!"
        sl_i=$((sl_i + 1))
    done
    if [ "$LOAD_WORKERS" -gt 0 ]; then
        log_info "background load: $LOAD_WORKERS busy-loop worker(s) ($LOAD_PIDS )"
    fi
}

# conc_client <name> <codec> <container> <file>
# One decode session in a background subshell: monotonic start/end seconds
# since boot and the pipeline status go to RESULTS_DIR/<name>.{t0,t1,rc}.
conc_client() {
    cc_name="$1"
    PLAY_SYNC=true
    export PLAY_SYNC
    get_monotonic_seconds >"$RESULTS_DIR/$cc_name.t0"
    play_exec "$cc_name" "$2" "$3" "$4" 0
    get_monotonic_seconds >"$RESULTS_DIR/$cc_name.t1"
    printf '%s\n' "$PR_RC" >"$RESULTS_DIR/$cc_name.rc"
}

# conc_round <round> <codec> <container> <good-file> <good-class> <second-file> <second-class>
# Start CLIENTS sessions at once: the first CLIENTS-1 play the clean clip
# (class clean, or cleanlab for the reference VP9 stream), the last plays
# <second-file>. Wait for every PID, require real overlap, judge each session
# by its own class.
conc_round() {
    cr_round="$1"; cr_codec="$2"; cr_cont="$3"; cr_good="$4"; cr_class1="$5"; cr_second="$6"; cr_class2="$7"
    ROW_COUNT=$((ROW_COUNT + 1))
    log_info "==== round $cr_round: $CLIENTS overlapping sessions ($cr_codec/$cr_cont), last one class=$cr_class2 ===="
    CLIENT_PIDS=""
    cr_i=1
    while [ "$cr_i" -le "$CLIENTS" ]; do
        rm -f "$RESULTS_DIR/$cr_round.c$cr_i."*
        cr_file="$cr_good"
        if [ "$cr_i" -eq "$CLIENTS" ]; then
            cr_file="$cr_second"
        fi
        conc_client "$cr_round.c$cr_i" "$cr_codec" "$cr_cont" "$cr_file" &
        CLIENT_PIDS="$CLIENT_PIDS $!"
        cr_i=$((cr_i + 1))
    done
    for cr_pid in $CLIENT_PIDS; do
        wait "$cr_pid" 2>/dev/null
    done
    CLIENT_PIDS=""
    cr_max_start=0
    cr_min_end=9999999999
    cr_clean_start=0; cr_clean_last=""
    cr_dmg_end=""
    cr_i=1
    while [ "$cr_i" -le "$CLIENTS" ]; do
        cr_name="$cr_round.c$cr_i"
        cr_t0=""; cr_t1=""; cr_rc=""
        read -r cr_t0 <"$RESULTS_DIR/$cr_name.t0" 2>/dev/null
        read -r cr_t1 <"$RESULTS_DIR/$cr_name.t1" 2>/dev/null
        read -r cr_rc <"$RESULTS_DIR/$cr_name.rc" 2>/dev/null
        if ! is_unsigned_number "$cr_t0" || ! is_unsigned_number "$cr_t1" || ! is_unsigned_number "$cr_rc"; then
            test_result_record FAIL "$cr_name: session left no status (t0='$cr_t0' t1='$cr_t1' rc='$cr_rc')"
            cr_i=$((cr_i + 1))
            continue
        fi
        log_info "[$cr_name] start=${cr_t0}s end=${cr_t1}s rc=$cr_rc"
        if [ "$cr_t0" -gt "$cr_max_start" ]; then
            cr_max_start="$cr_t0"
        fi
        cr_cls="$cr_class1"
        if [ "$cr_i" -eq "$CLIENTS" ]; then
            cr_cls="$cr_class2"
        fi
        # a damaged session may end early; only clean sessions bound the overlap
        if [ "$cr_cls" != survive ] && [ "$cr_t1" -lt "$cr_min_end" ]; then
            cr_min_end="$cr_t1"
        fi
        if [ "$cr_cls" != survive ] && [ "$cr_t0" -ge "$cr_clean_start" ]; then
            cr_clean_start="$cr_t0"; cr_clean_last="c$cr_i"
        fi
        if [ "$cr_cls" = survive ]; then
            cr_dmg_end="$cr_t1"
        fi
        play_judge "$cr_name" "$cr_cls" "$cr_rc"
        cr_i=$((cr_i + 1))
    done
    # An error exit of the damaged session is a valid outcome, so an early end
    # is logged, not judged: the round then did not decode it next to every
    # clean session.
    if [ -n "$cr_dmg_end" ] && [ -n "$cr_clean_last" ] && [ "$cr_dmg_end" -lt "$cr_clean_start" ]; then
        log_warn "round $cr_round: damaged session c$CLIENTS ended at ${cr_dmg_end}s before clean session $cr_clean_last started at ${cr_clean_start}s (monotonic): it did not run next to every clean session"
    fi
    if [ "$cr_max_start" -lt "$cr_min_end" ]; then
        test_result_record PASS "round $cr_round: sessions overlapped (last start ${cr_max_start}s < first end ${cr_min_end}s, monotonic)"
    else
        test_result_record FAIL "round $cr_round: sessions did not overlap (last start ${cr_max_start}s >= first end ${cr_min_end}s, monotonic); concurrency was not exercised, raise --frames (generated clips) or use a longer clip (--clip-path)"
    fi
}

parse_args "$@"
# shellcheck disable=SC2034 # consumed by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
trap on_signal HUP INT TERM
export SEEK_HELPER FAULT_MODULE_RE DECODER_ARGS GST_DBG CASES SEEK_COUNT SEEK_SEED
vdsr_setup "$CLIP_PATH"
# Seed the wall clock before the first test step so the console timestamps
# can be correlated; durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
# Session capacity of the decoder node, so the rounds run as many overlapping
# sessions as the driver accepts (generic bound 8, the --clients maximum).
if dec_node=$(vr_decoder_node) && cap_out=$(vr_open_capacity "$dec_node" 8); then
    cap_n=${cap_out%% *}
    log_info "decoder session capacity: node=$dec_node open_instances=$cap_n stop=${cap_out#* } (generic bound 8)"
else
    cap_n=""
    # One session is always within capacity: an open of the decoder node that
    # does not return within GST_PROBE_TIMEOUT is a FAIL, not "unmeasured".
    cap_rc=""
    case "${cap_out:-}" in
        *open-probe-rc=*) cap_rc=${cap_out##*open-probe-rc=} ;;
    esac
    if [ -n "$cap_rc" ] && gstreamer_bounded_timed_out "$cap_rc"; then
        vr_codec_evidence
        vr_probe_hang_evidence
        test_result_record FAIL "$dec_node: opening the decoder node did not return within ${GST_PROBE_TIMEOUT:-60}s (open-probe-rc=$cap_rc); video nodes, hung-task and codec kernel lines above"
    fi
    log_info "decoder session capacity: not measured (decoder node=${dec_node:-none}, probe='${cap_out:-}')"
fi
if [ "$CLIENTS" = auto ]; then
    if [ -z "$cap_n" ]; then
        CLIENTS=2
        log_info "clients: 2, the suite minimum, because the session capacity could not be measured"
    elif [ "$cap_n" -lt 2 ]; then
        test_result_finish SKIP "$dec_node accepts $cap_n open decoder instance(s) at once, overlapping sessions need 2 (explicit capability limit)"
    else
        CLIENTS=$cap_n
        log_info "clients: $CLIENTS, the detected session capacity (--clients auto)"
    fi
elif [ -n "$cap_n" ] && [ "$CLIENTS" -gt "$cap_n" ]; then
    test_result_finish SKIP "--clients $CLIENTS exceeds the $cap_n decoder instance(s) $dec_node accepts at once, pass --clients 2..$cap_n or auto"
else
    log_info "clients: $CLIENTS from --clients (detected capacity ${cap_n:-unmeasured})"
fi
log_info "selection: codecs=$CODECS clients=$CLIENTS frames=$FRAMES fps=$FPS timeout=${ROW_TIMEOUT}s load_workers=$LOAD_WORKERS clip_path=${CLIP_PATH:-none}"
vdsr_init
start_load

for cc_codec in h264 h265 vp9; do
    codec_enabled "$cc_codec" || continue
    if ! vdsr_clip_for "conc_good_$cc_codec" "$cc_codec" clean none; then
        continue
    fi
    cc_good="$CLIP_FILE"; cc_cont="$CLIP_CONT"; cc_class="$CLIP_CLASS"
    conc_round "same_$cc_codec" "$cc_codec" "$cc_cont" "$cc_good" "$cc_class" "$cc_good" "$cc_class"
    if vdsr_clip_for "conc_bad_$cc_codec" "$cc_codec" survive damage; then
        conc_round "mixed_$cc_codec" "$cc_codec" "$cc_cont" "$cc_good" "$cc_class" "$CLIP_FILE" survive
    fi
done
stop_load

log_info "rounds executed: $ROW_COUNT"
# The kernel-fault gate runs before the no-PASS exit, so the kernel lines that
# explain a run where every row FAILed are printed and counted.
kc_pass_before="$TEST_RESULT_PASS_COUNT"
kernel_check
if [ "$kc_pass_before" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no round ran ($TEST_RESULT_SKIP_COUNT skipped)"
fi
test_result_finish
