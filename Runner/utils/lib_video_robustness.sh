#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Runner/utils/lib_video_robustness.sh
#
# Shared helpers of the Video_Decode_Stream_Robustness suites: stream
# generation, byte mutation, bounded decode pipelines with per-class verdicts,
# flush seeks and the codec-attributed kernel-fault gate.
#
# Expected from the caller: ROW_TIMEOUT RESULTS_DIR WORK_DIR FRAMES FPS CASES
# CODECS DECODER_ARGS SEEK_COUNT SEEK_SEED SEEK_HELPER FAULT_MODULE_RE
# GST_DBG, and lib_gstreamer.sh / functestlib.sh already sourced.
# POSIX only.

# want_case <row-name>
# True when no --cases filter is set or a filter word is part of the row name.
want_case() {
    [ -n "$CASES" ] || return 0
    wc_row="$1"
    wc_old="$IFS"
    IFS=','
    # shellcheck disable=SC2086
    set -- $CASES
    IFS="$wc_old"
    for wc_word in "$@"; do
        case "$wc_row" in
            *"$wc_word"*) return 0 ;;
        esac
    done
    return 1
}

# codec_enabled <codec>
codec_enabled() {
    case ",$CODECS," in
        *",$1,"*) return 0 ;;
    esac
    return 1
}

# missing_elements <element>...
# Print the names of elements that gst-inspect cannot find. Returns 0 when
# every element exists.
missing_elements() {
    me_missing=""
    for me_el in "$@"; do
        if ! has_element "$me_el"; then
            me_missing="$me_missing $me_el"
        fi
    done
    [ -z "$me_missing" ] && return 0
    printf '%s\n' "${me_missing# }"
    return 1
}

# decoder_for <codec>
# Print the V4L2 decoder element for a codec, nothing when unavailable.
decoder_for() {
    gstreamer_v4l2_decoder_for_codec "$1" 2>/dev/null
}

# parser_for <codec>
# Print the parser element (with trailing "! ") when present, else nothing.
parser_for() {
    case "$1" in
        h264) pf_el=h264parse ;;
        h265) pf_el=h265parse ;;
        vp9) pf_el=vp9parse ;;
        *) return 0 ;;
    esac
    if has_element "$pf_el"; then
        printf '%s ! ' "$pf_el"
    fi
}

# encoder_for <codec>
# Print the encoder with its properties. A software encoder is preferred so
# the stream under test does not depend on the hardware encoder.
encoder_for() {
    case "$1" in
        h264)
            if has_element x264enc; then
                printf '%s\n' "x264enc speed-preset=ultrafast key-int-max=10"
            elif has_element v4l2h264enc; then
                printf '%s\n' "v4l2h264enc"
            fi
            ;;
        h265)
            if has_element x265enc; then
                printf '%s\n' "x265enc speed-preset=ultrafast key-int-max=10"
            elif has_element v4l2h265enc; then
                printf '%s\n' "v4l2h265enc"
            fi
            ;;
        vp9)
            if has_element vp9enc; then
                printf '%s\n' "vp9enc deadline=1 cpu-used=5 keyframe-max-dist=10"
            fi
            ;;
    esac
}

# file_size <file>
file_size() {
    wc -c <"$1" 2>/dev/null | tr -d '[:space:]'
}

# gen_clip <codec> <container> <WxH> <out> [vfr] [offset] [audio]
# Encode a videotestsrc stream into the container (ts, mp4, webm, es).
# Returns 0 when the file exists and is not empty.
gen_clip() {
    gc_codec="$1"; gc_cont="$2"; gc_w="${3%x*}"; gc_h="${3#*x}"; gc_out="$4"
    gc_vfr="${5:-0}"; gc_off="${6:-0}"; gc_audio="${7:-0}"
    gc_enc=$(encoder_for "$gc_codec")
    [ -n "$gc_enc" ] || return 2
    gc_par=$(parser_for "$gc_codec")
    gc_mid=""
    if [ "$gc_vfr" = 1 ]; then
        gc_mid="identity drop-probability=0.3 ! "
    fi
    if [ "$gc_off" != 0 ]; then
        gc_mid="${gc_mid}identity ts-offset=$gc_off ! "
    fi
    gc_src="videotestsrc num-buffers=$FRAMES pattern=ball ! video/x-raw,width=$gc_w,height=$gc_h,framerate=$FPS/1 ! ${gc_mid}videoconvert ! $gc_enc !"
    case "$gc_cont" in
        ts) gc_pipe="$gc_src ${gc_par}queue ! mpegtsmux ! filesink location=$gc_out" ;;
        mp4) gc_pipe="$gc_src ${gc_par}qtmux ! filesink location=$gc_out" ;;
        webm)
            if [ "$gc_audio" = 1 ]; then
                gc_pipe="webmmux name=m ! filesink location=$gc_out $gc_src ${gc_par}queue ! m. audiotestsrc num-buffers=$((FRAMES * 30 / FPS + 1)) samplesperbuffer=1470 ! audioconvert ! vorbisenc ! queue ! m."
            else
                gc_pipe="$gc_src ${gc_par}webmmux ! filesink location=$gc_out"
            fi
            ;;
        es) gc_pipe="$gc_src h${gc_codec#h}parse ! video/x-h${gc_codec#h},stream-format=byte-stream,alignment=au ! filesink location=$gc_out" ;;
        *) return 2 ;;
    esac
    log_info "generate: $gc_pipe"
    # shellcheck disable=SC2086
    gstreamer_run_bounded "$ROW_TIMEOUT" TERM "$GSTBIN" -q $gc_pipe </dev/null >"$gc_out.gen.log" 2>&1
    gc_rc=$?
    if [ "$gc_rc" -ne 0 ] || [ ! -s "$gc_out" ]; then
        log_warn "generation rc=$gc_rc; log tail:"
        tail -n 8 "$gc_out.gen.log" 2>/dev/null | while IFS= read -r gc_l; do
            log_warn "  $gc_l"
        done
        return 1
    fi
    return 0
}

# build_play <codec> <container> <file> <sync> <audio>
# Set PIPE to the decode pipeline for the stream. The video branch ends in two
# identity elements (name=pre before the decoder, name=post after it) whose
# last-message output counts buffers on each side of the decoder.
build_play() {
    bp_codec="$1"; bp_cont="$2"; bp_file="$3"; bp_sync="$4"; bp_audio="$5"
    bp_dec=$(decoder_for "$bp_codec")
    bp_par=$(parser_for "$bp_codec")
    bp_args=""
    if [ "$DECODER_ARGS" = auto ]; then
        bp_args="$DEC_AUTO_ARGS"
    elif [ "$DECODER_ARGS" != none ]; then
        bp_args="$DECODER_ARGS"
    fi
    bp_tail="${bp_par}identity name=pre silent=false ! $bp_dec $bp_args ! identity name=post silent=false ! fakesink name=seeksink sync=$bp_sync"
    case "$bp_cont" in
        ts) PIPE="filesrc location=$bp_file ! tsdemux ! queue ! $bp_tail" ;;
        mp4) PIPE="filesrc location=$bp_file ! qtdemux ! queue ! $bp_tail" ;;
        webm)
            PIPE="filesrc location=$bp_file ! matroskademux name=d d.video_0 ! queue ! $bp_tail"
            if [ "$bp_audio" = 1 ]; then
                PIPE="$PIPE d.audio_0 ! queue ! vorbisdec ! audioconvert ! fakesink sync=$bp_sync"
            fi
            ;;
        es) PIPE="filesrc location=$bp_file ! $bp_tail" ;;
    esac
}

# count_buffers <log> <name>
# Count identity chain messages of the named element in a gst-launch -v log.
count_buffers() {
    cb_n=$(grep -c "GstIdentity:$2: last-message = chain" "$1" 2>/dev/null)
    printf '%s\n' "${cb_n:-0}"
}

# play_exec <row> <codec> <container> <file> <audio>
# PLAY_SYNC=true makes the sink clock-synchronised (real-time playback).
# Run the decode pipeline of one stream under the time bound and leave the
# status in PR_RC. The gst-launch log is RESULTS_DIR/<row>.log.
play_exec() {
    pe_row="$1"
    build_play "$2" "$3" "$4" "${PLAY_SYNC:-false}" "$5"
    log_info "[$pe_row] size=$(file_size "$4") bytes pipeline: $PIPE"
    # shellcheck disable=SC2086
    gstreamer_run_bounded "$ROW_TIMEOUT" TERM "$GSTBIN" $GSTLAUNCHFLAGS $PIPE </dev/null >"$RESULTS_DIR/$pe_row.log" 2>&1
    PR_RC=$?
}

# play_judge <row> <class> <rc>
# Judge one finished pipeline by class and record PASS or FAIL:
#   clean   - EOS, rc 0, no GStreamer errors, decoded buffers equal parsed ones
#             (generated low-latency clips: no B-frames, one output per input)
#   cleanlab - like clean for lab clips, but only decoded >= 1 is required:
#             B-frames, reordering or skipped leading frames can change the count
#   eos     - EOS and rc 0 (a truncated tail may log errors)
#   survive - no hang, no crash (decode errors and an error exit are allowed)
# Returns 0 on PASS.
play_judge() {
    pr_row="$1"; pr_class="$2"; pr_rc="$3"
    pr_log="$RESULTS_DIR/$pr_row.log"
    pr_pre=$(count_buffers "$pr_log" pre)
    pr_post=$(count_buffers "$pr_log" post)
    pr_eos=0
    if grep -q 'Got EOS from element' "$pr_log" 2>/dev/null; then
        pr_eos=1
    fi
    pr_errs=$(grep -c -E '^ERROR:|ERROR: from element|Caught SIG' "$pr_log" 2>/dev/null)
    log_info "[$pr_row] class=$pr_class rc=$pr_rc eos=$pr_eos parsed=$pr_pre decoded=$pr_post gst_errors=${pr_errs:-0}"
    if gstreamer_bounded_timed_out "$pr_rc"; then
        pr_fail_ctx "$pr_row" "hang: pipeline still running after ${ROW_TIMEOUT}s and stopped by the bound"
        return 1
    fi
    if gstreamer_bounded_no_timeout "$pr_rc"; then
        pr_fail_ctx "$pr_row" "no usable timeout(1); refusing to run unbounded"
        return 1
    fi
    if [ "$pr_rc" -ge 128 ] || grep -q -E 'Caught SIG(SEGV|ABRT|BUS|ILL)|Segmentation fault' "$pr_log" 2>/dev/null; then
        pr_fail_ctx "$pr_row" "crash: gst-launch exit status $pr_rc"
        return 1
    fi
    case "$pr_class" in
        survive)
            test_result_record PASS "$pr_row: no hang or crash (rc=$pr_rc eos=$pr_eos parsed=$pr_pre decoded=$pr_post)"
            return 0
            ;;
        eos)
            if [ "$pr_rc" -ne 0 ] || [ "$pr_eos" -ne 1 ]; then
                pr_fail_ctx "$pr_row" "truncated stream did not play to EOS (rc=$pr_rc eos=$pr_eos)"
                return 1
            fi
            test_result_record PASS "$pr_row: played to EOS (parsed=$pr_pre decoded=$pr_post)"
            return 0
            ;;
    esac
    if [ "$pr_rc" -ne 0 ] || [ "$pr_eos" -ne 1 ]; then
        pr_fail_ctx "$pr_row" "clean stream did not play to EOS (rc=$pr_rc eos=$pr_eos)"
        return 1
    fi
    if ! gstreamer_check_errors "$pr_log"; then
        pr_fail_ctx "$pr_row" "clean stream reported GStreamer errors"
        return 1
    fi
    if [ "$pr_pre" -lt 1 ]; then
        pr_fail_ctx "$pr_row" "no buffers reached the decoder (parsed=$pr_pre); evidence is not verified"
        return 1
    fi
    if [ "$pr_class" = cleanlab ]; then
        if [ "$pr_post" -lt 1 ]; then
            pr_fail_ctx "$pr_row" "decoder produced no output (parsed=$pr_pre decoded=$pr_post)"
            return 1
        fi
        test_result_record PASS "$pr_row: EOS, decoded=$pr_post parsed=$pr_pre, no errors (lab clip, counts informational)"
        return 0
    fi
    if [ "$pr_post" -ne "$pr_pre" ]; then
        pr_fail_ctx "$pr_row" "decoder output $pr_post buffers for $pr_pre parsed access units"
        return 1
    fi
    test_result_record PASS "$pr_row: EOS, $pr_post/$pr_pre frames decoded, no errors"
    return 0
}

# play_row <row> <class> <codec> <container> <file> <audio>
# Decode one stream and record its verdict. Returns 0 on PASS.
play_row() {
    play_exec "$1" "$3" "$4" "$5" "${6:-0}"
    play_judge "$1" "$2" "$PR_RC"
}

# pr_fail_ctx <row> <reason>
# Record FAIL and print the log tail that decided it.
pr_fail_ctx() {
    test_result_record FAIL "$1: $2"
    log_info "[$1] last log lines ($RESULTS_DIR/$1.log):"
    tail -n 15 "$RESULTS_DIR/$1.log" 2>/dev/null | cut -c1-240 | while IFS= read -r pfc_l; do
        log_info "  $pfc_l"
    done
}

# seek_row <row> <codec> <container> <file> <audio>
# Run the python3-gi flush-seek client on the stream; SKIP without gi.
seek_row() {
    sr_row="$1.seek"; sr_log="$RESULTS_DIR/$sr_row.log"
    if [ "$SEEK_COUNT" -eq 0 ]; then
        return 0
    fi
    if ! want_case "$sr_row"; then
        return 0
    fi
    if ! command -v python3 >/dev/null 2>&1 ||
       ! python3 -c 'import gi; gi.require_version("Gst", "1.0"); from gi.repository import Gst' >/dev/null 2>&1; then
        test_result_record SKIP "$sr_row: python3-gi with GStreamer bindings is not installed"
        return 0
    fi
    build_play "$2" "$3" "$4" true "$5"
    log_info "[$sr_row] $SEEK_COUNT flush seeks, seed=$SEEK_SEED pipeline: $PIPE"
    # shellcheck disable=SC2086
    gstreamer_run_bounded "$((ROW_TIMEOUT * 2))" TERM python3 "$SEEK_HELPER" \
        --count "$SEEK_COUNT" --seed "$SEEK_SEED" --timeout "$ROW_TIMEOUT" -- $PIPE </dev/null >"$sr_log" 2>&1
    sr_rc=$?
    tail -n 20 "$sr_log" | cut -c1-200 | while IFS= read -r sr_l; do
        log_info "  $sr_l"
    done
    case "$sr_rc" in
        0) test_result_record PASS "$sr_row: $SEEK_COUNT flush seeks completed and playback reached EOS" ;;
        77) test_result_record SKIP "$sr_row: stream is not seekable (no duration)" ;;
        78) test_result_record SKIP "$sr_row: python3-gi import failed inside the seek client" ;;
        "$GST_RC_TIMEDOUT") test_result_record FAIL "$sr_row: hang during seeking (bound ${ROW_TIMEOUT}s x2)" ;;
        *) test_result_record FAIL "$sr_row: seek client exit status $sr_rc (see log above)" ;;
    esac
}

# prepare_clip <row> <codec> <container> <size> <vfr> <offset> <audio> <mutation> <elements>
# Check the elements, generate the clip and apply the byte mutation. Sets
# CLIP_FILE and returns 0, or records SKIP with the reason and returns 1.
prepare_clip() {
    rr_row="$1"; rr_codec="$2"; rr_cont="$3"; rr_size="$4"
    rr_vfr="$5"; rr_off="$6"; rr_audio="$7"; rr_mut="$8"; rr_need="$9"
    CLIP_FILE=""
    rr_dec=$(decoder_for "$rr_codec")
    if [ -z "$rr_dec" ]; then
        test_result_record SKIP "$rr_row: no V4L2 decoder element for $rr_codec"
        return 1
    fi
    # shellcheck disable=SC2086
    if ! rr_miss=$(missing_elements $rr_need); then
        test_result_record SKIP "$rr_row: missing GStreamer element(s): $rr_miss"
        return 1
    fi
    if [ -z "$(encoder_for "$rr_codec")" ]; then
        test_result_record SKIP "$rr_row: no encoder element to generate a $rr_codec stream"
        return 1
    fi
    rr_file="$WORK_DIR/$rr_row.$rr_cont"
    gen_clip "$rr_codec" "$rr_cont" "$rr_size" "$rr_file" "$rr_vfr" "$rr_off" "$rr_audio"
    rr_grc=$?
    if [ "$rr_grc" -ne 0 ]; then
        test_result_record SKIP "$rr_row: could not generate the input stream (rc=$rr_grc, see log above)"
        return 1
    fi
    if [ "$rr_off" != 0 ] && ! grep -a -q elst "$rr_file"; then
        test_result_record SKIP "$rr_row: muxer wrote no edit list atom (elst) into $rr_file"
        return 1
    fi
    if ! mutate_clip "$rr_mut" "$rr_file"; then
        test_result_record SKIP "$rr_row: byte mutation '$rr_mut' impossible on $(file_size "$rr_file")-byte file"
        return 1
    fi
    CLIP_FILE="$rr_file"
    return 0
}

# run_row <row> <class> <codec> <container> <size> <vfr> <offset> <audio> <mutation> <seek> <elements>
# Generate one clip, apply the byte mutation, decode it, then seek if asked.
# mutation: none | trunc | damage | cut
run_row() {
    rn_row="$1"; rn_class="$2"; rn_codec="$3"; rn_cont="$4"; rn_audio="$8"; rn_seek="${10}"
    want_case "$rn_row" || return 0
    ROW_COUNT=$((ROW_COUNT + 1))
    log_info "==== row $rn_row ($rn_codec/$rn_cont $5 vfr=$6 mutation=$9) ===="
    prepare_clip "$rn_row" "$rn_codec" "$rn_cont" "$5" "$6" "$7" "$rn_audio" "$9" "${11}" || return 0
    if play_row "$rn_row" "$rn_class" "$rn_codec" "$rn_cont" "$CLIP_FILE" "$rn_audio" &&
       [ "$rn_seek" = 1 ]; then
        seek_row "$rn_row" "$rn_codec" "$rn_cont" "$CLIP_FILE" "$rn_audio"
    fi
}

# mutate_clip <none|trunc|damage|cut> <file>
# trunc: drop the last 5% (at least 100 bytes) so the last frame is incomplete.
# damage: overwrite 16 bytes at eight offsets between 20% and 90% of the file.
# cut: drop the first quarter so leading parameter sets are gone.
mutate_clip() {
    mc_mode="$1"; mc_f="$2"
    mc_size=$(file_size "$mc_f")
    case "$mc_mode" in
        none) return 0 ;;
    esac
    [ "${mc_size:-0}" -ge 2000 ] || return 1
    case "$mc_mode" in
        trunc)
            mc_drop=$((mc_size / 20))
            [ "$mc_drop" -ge 100 ] || mc_drop=100
            head -c $((mc_size - mc_drop)) "$mc_f" >"$mc_f.new" || return 1
            mv "$mc_f.new" "$mc_f" || return 1
            ;;
        cut)
            tail -c +$((mc_size / 4 + 1)) "$mc_f" >"$mc_f.new" || return 1
            mv "$mc_f.new" "$mc_f" || return 1
            ;;
        damage)
            mc_k=2
            while [ "$mc_k" -le 9 ]; do
                printf '\252\125\252\125\252\125\252\125\252\125\252\125\252\125\252\125' |
                    dd of="$mc_f" bs=1 seek=$((mc_size * mc_k / 10)) conv=notrunc 2>/dev/null || return 1
                mc_k=$((mc_k + 1))
            done
            ;;
    esac
    log_info "mutation $mc_mode: $mc_size -> $(file_size "$mc_f") bytes"
    return 0
}


# kernel_check
# Uses DMESG_BASE, the kernel-log line count taken by vdsr_init.
# Attribute kernel faults logged during the run to the video codec modules.
kernel_check() {
    kc_base="${DMESG_BASE:-0}"
    kc_new="$RESULTS_DIR/dmesg_run.log"
    if ! command -v dmesg >/dev/null 2>&1 || ! dmesg >"$RESULTS_DIR/dmesg_full.log" 2>/dev/null; then
        log_warn "kernel log unreadable; kernel-fault gate not evaluated"
        return 0
    fi
    kc_total=$(wc -l <"$RESULTS_DIR/dmesg_full.log" | tr -d '[:space:]')
    if [ "${kc_total:-0}" -ge "$kc_base" ]; then
        tail -n +$((kc_base + 1)) "$RESULTS_DIR/dmesg_full.log" >"$kc_new"
    else
        cp "$RESULTS_DIR/dmesg_full.log" "$kc_new"
    fi
    kc_faults=$(kernel_log_filter_faults "$kc_new" "$FAULT_MODULE_RE")
    log_info "kernel log window: $(wc -l <"$kc_new" | tr -d '[:space:]') new lines, module filter: $FAULT_MODULE_RE"
    if [ -n "$kc_faults" ]; then
        log_info "attributed kernel fault block(s):"
        printf '%s\n' "$kc_faults" | head -n 60 | while IFS= read -r kc_l; do
            log_info "  $kc_l"
        done
        test_result_record FAIL "kernel fault attributed to the video codec path during the run"
    else
        test_result_record PASS "no kernel fault attributed to the video codec path"
    fi
}


# vdsr_init
# Prepare the environment shared by the suites: tool presence, GST_DEBUG, the
# stack dependent decoder arguments (DEC_AUTO_ARGS) and the kernel-log baseline
# (DMESG_BASE). Finishes the suite with SKIP when GStreamer is absent and FAIL
# when pipelines cannot be bounded.
vdsr_init() {
    ROW_COUNT=0
    if ! command -v "$GSTBIN" >/dev/null 2>&1 || ! command -v "$GSTINSPECT" >/dev/null 2>&1; then
        test_result_finish SKIP "GStreamer tools ($GSTBIN, $GSTINSPECT) are not installed"
    fi
    if ! gstreamer_timeout_supported; then
        test_result_finish FAIL "no timeout(1) with -s/-k: pipelines cannot be bounded"
    fi
    vi_dbg="${GST_DBG:-2}"
    export GST_DEBUG="$vi_dbg"
    DEC_AUTO_ARGS=""
    if command -v video_resolve_stack >/dev/null 2>&1 && command -v gstreamer_v4l2_decoder_args >/dev/null 2>&1; then
        vi_plat=""
        if command -v video_detect_platform >/dev/null 2>&1; then
            vi_plat=$(video_detect_platform 2>/dev/null | tail -n 1)
        fi
        vi_stack=$(video_resolve_stack auto "$vi_plat" 2>/dev/null | tail -n 1)
        DEC_AUTO_ARGS=$(gstreamer_v4l2_decoder_args "$vi_stack" 2>/dev/null)
        log_info "video stack=${vi_stack:-unknown} decoder args='$DEC_AUTO_ARGS'"
    fi
    DMESG_BASE=0
    if command -v dmesg >/dev/null 2>&1; then
        DMESG_BASE=$(dmesg 2>/dev/null | wc -l | tr -d '[:space:]')
    fi
}

# vdsr_setup
# Create the result and work directories; finishes with FAIL when impossible.
vdsr_setup() {
    mkdir -p "$RESULTS_DIR" || test_result_finish FAIL "cannot create $RESULTS_DIR"
    WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vdsr.XXXXXX") || test_result_finish FAIL "cannot create a work directory"
}

# vdsr_clip_for <row> <codec> <class> <mutation>
# Generate the standard clip of a codec (TS for H.264/H.265, WebM for VP9) and
# apply the mutation; sets CLIP_FILE and CLIP_CONT, SKIP-records on failure.
vdsr_clip_for() {
    vc_row="$1"; vc_codec="$2"; vc_mut="$4"
    case "$vc_codec" in
        vp9) CLIP_CONT=webm; vc_need="matroskademux webmmux queue videoconvert videotestsrc identity fakesink" ;;
        h264) CLIP_CONT=ts; vc_need="tsdemux mpegtsmux queue videoconvert videotestsrc identity fakesink h264parse" ;;
        *) CLIP_CONT=ts; vc_need="tsdemux mpegtsmux queue videoconvert videotestsrc identity fakesink h265parse" ;;
    esac
    prepare_clip "$vc_row" "$vc_codec" "$CLIP_CONT" 352x288 0 0 0 "$vc_mut" "$vc_need"
}

# count_procs <comm>
# Number of processes whose /proc/<pid>/comm equals <comm>.
count_procs() {
    cp_n=0
    for cp_f in /proc/[0-9]*/comm; do
        [ -r "$cp_f" ] || continue
        read -r cp_c <"$cp_f" 2>/dev/null || continue
        if [ "$cp_c" = "$1" ]; then
            cp_n=$((cp_n + 1))
        fi
    done
    printf '%s\n' "$cp_n"
}
