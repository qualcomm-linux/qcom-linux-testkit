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

# vr_decoder_node
# Print the decoder node of the codec device that video_codec_device
# (lib_video.sh) selects: its registered node whose V4L2 name carries "dec"
# (iris, venus and msm_vidc name their decoder node that way). Returns 1 when
# lib_video.sh is not sourced or no such node exists.
vr_decoder_node() {
    command -v video_codec_device >/dev/null 2>&1 || return 1
    vr_dn_dev=$(video_codec_device 2>/dev/null) || return 1
    for vr_dn in $(video_device_nodes "$vr_dn_dev"); do
        case "$(cat "/sys/class/video4linux/${vr_dn##*/}/name" 2>/dev/null)" in
            *[Dd][Ee][Cc]*) printf '%s\n' "$vr_dn"; return 0 ;;
        esac
    done
    return 1
}

# vr_open_capacity <node> <limit>
# Open <node> up to <limit> times at once, holding every descriptor, and print
# "<count> <stop>": how many opens succeeded and the errno name of the open
# the driver refused ("limit" when <limit> was reached). iris refuses an open
# beyond max_session_count with EBUSY (iris_add_session), venus and msm_vidc
# with EAGAIN. Returns 1 when python3 is missing or no open succeeded; a probe
# that did not finish within GST_PROBE_TIMEOUT (default 60 s) prints
# "0 open-probe-rc=<rc>".
vr_open_capacity() {
    command -v python3 >/dev/null 2>&1 || return 1
    vr_oc_rc=0
    vr_oc_out=$(gstreamer_run_bounded "${GST_PROBE_TIMEOUT:-60}" TERM python3 - "$1" "$2" <<'PYEOF'
import errno
import os
import sys

fds, stop = [], "limit"
try:
    while len(fds) < int(sys.argv[2]):
        try:
            fds.append(os.open(sys.argv[1], os.O_RDWR | os.O_NONBLOCK))
        except OSError as e:
            stop = errno.errorcode.get(e.errno, str(e.errno))
            break
finally:
    for fd in fds:
        os.close(fd)
print("%d %s" % (len(fds), stop))
PYEOF
) || vr_oc_rc=$?
    if [ "$vr_oc_rc" -ne 0 ]; then
        printf '0 open-probe-rc=%s\n' "$vr_oc_rc"
        return 1
    fi
    printf '%s\n' "$vr_oc_out"
    case "$vr_oc_out" in
        0\ *|"") return 1 ;;
    esac
    return 0
}

# want_case <row-name>
# True when no --cases filter is set or a filter word is part of the row name.
want_case() {
    [ -n "$CASES" ] || return 0
    wc_row="$1"
    wc_rest="$CASES,"
    while [ -n "$wc_rest" ]; do
        wc_word="${wc_rest%%,*}"
        wc_rest="${wc_rest#*,}"
        if [ -n "$wc_word" ]; then
            case "$wc_row" in
                *"$wc_word"*) return 0 ;;
            esac
        fi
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
# The probe's own warning (gst-inspect timed out, codec wedged) goes to stderr,
# which reaches the console; only the element name is printed on stdout.
decoder_for() {
    gstreamer_v4l2_decoder_for_codec "$1"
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

# vr_media_codec <file>
# Print h264, h265 or vp9 for a lab clip: the FourCC of an IVF file (VP90),
# else the caps gst-discoverer-1.0 reports (bounded by GST_PROBE_TIMEOUT);
# nothing when unknown.
vr_media_codec() {
    if [ "$(dd if="$1" bs=1 count=4 2>/dev/null)" = DKIF ]; then
        case "$(dd if="$1" bs=1 skip=8 count=4 2>/dev/null)" in
            VP90) printf '%s\n' vp9 ;;
        esac
        return 0
    fi
    if [ -z "${GSTDISCOVER:-}" ] || ! command -v "$GSTDISCOVER" >/dev/null 2>&1; then
        return 0
    fi
    vmc_out=$(gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM "$GSTDISCOVER" -v "file://$1" </dev/null 2>/dev/null)
    case "$vmc_out" in
        *[Hh].265*|*HEVC*|*[Hh]265*) printf '%s\n' h265 ;;
        *[Hh].264*|*AVC*|*[Hh]264*) printf '%s\n' h264 ;;
        *VP9*|*VP-9*|*vp09*|*x-vp9*) printf '%s\n' vp9 ;;
    esac
}

# vr_clip_source <path>
# Resolve the lab clips of <path>: a directory (VR_CLIP_DIR), one clip file
# (VR_CLIP_FILE) or a tar archive such as the video_clips_iris.tar.gz clip
# pack, extracted with video_prepare_stream_dir (lib_video.sh) under WORK_DIR.
# An empty <path> sets neither. Returns 1 with the reason logged when <path>
# is missing, unreadable or cannot be extracted.
vr_clip_source() {
    VR_CLIP_DIR=""
    VR_CLIP_FILE=""
    [ -n "$1" ] || return 0
    if [ -d "$1" ]; then
        VR_CLIP_DIR="$1"
        return 0
    fi
    if [ ! -f "$1" ] || [ ! -r "$1" ]; then
        log_warn "lab clips $1: not a readable directory, clip or archive"
        return 1
    fi
    case "$1" in
        *.tar|*.tar.gz|*.tgz|*.tar.xz|*.txz|*.tar.bz2|*.tbz2)
            if ! command -v video_prepare_stream_dir >/dev/null 2>&1; then
                log_warn "lab clips $1: video_prepare_stream_dir (lib_video.sh) is not available to extract the archive"
                return 1
            fi
            if ! VR_CLIP_DIR=$(video_prepare_stream_dir "$1" "$WORK_DIR/clips") || [ ! -d "$VR_CLIP_DIR" ]; then
                log_warn "lab clips $1: the archive could not be extracted to $WORK_DIR/clips"
                VR_CLIP_DIR=""
                return 1
            fi
            log_info "lab clip archive $1 extracted to $VR_CLIP_DIR"
            ;;
        *) VR_CLIP_FILE="$1" ;;
    esac
    return 0
}

# vr_clip_list
# Print the lab clip files of vr_clip_source, one per line, sorted.
vr_clip_list() {
    if [ -n "${VR_CLIP_FILE:-}" ]; then
        printf '%s\n' "$VR_CLIP_FILE"
    elif [ -n "${VR_CLIP_DIR:-}" ]; then
        find "$VR_CLIP_DIR" -maxdepth 3 -type f 2>/dev/null | sort
    fi
}

# vr_ref_prepare
# Without a VP9 encoder on the image, the standard VP9 rows, rounds and
# iterations decode the VP9 stream of the lab clips instead of a generated
# one: the first IVF file with the VP90 FourCC (the clip pack carries one),
# remuxed with ivfparse ! vp9parse ! webmmux so that only real key frames are
# marked and indexed, or the first WebM/MKV clip that vr_media_codec reports
# as VP9, copied to WORK_DIR/ref_vp9.webm. Clips named like damaged or
# truncated streams (damag, corrupt, broken, noparam, trunc) are never the
# reference. Sets VR_REF_VP9 (empty when there is none), VR_REF_NOTE (why,
# for the SKIP of rows that need a generated stream), VR_REF_FAIL (the remux
# or the copy failed with every element present: those rows FAIL, and the
# reason names the step) and VR_REF_NOSEEK
# (remuxed without vp9parse: the key-frame index is not trustworthy, so the
# seek half of the reference rows is skipped), and logs the choice.
vr_ref_prepare() {
    VR_REF_VP9=""
    VR_REF_FAIL=""
    VR_REF_NOSEEK=""
    VR_REF_NOTE="a VP9 encoder generates the stream"
    codec_enabled vp9 || return 0
    [ -z "$(encoder_for vp9)" ] || return 0
    if [ -z "${VR_CLIP_DIR:-}${VR_CLIP_FILE:-}" ]; then
        VR_REF_NOTE="no VP9 encoder on the image and no lab clips (VIDEO_CLIP_PATH) to take a VP9 stream from"
        log_info "VP9 reference stream: none, $VR_REF_NOTE"
        return 0
    fi
    vrp_src=""
    vr_clip_list >"$WORK_DIR/ref.list"
    while IFS= read -r vrp_f; do
        case "$vrp_f" in
            *.ivf|*.webm|*.mkv) ;;
            *) continue ;;
        esac
        case "${vrp_f##*/}" in
            *damag*|*corrupt*|*broken*|*noparam*|*trunc*)
                log_info "VP9 reference stream: $vrp_f not considered (named like a damaged or truncated stream)"
                continue
                ;;
        esac
        if [ "$(vr_media_codec "$vrp_f")" = vp9 ]; then
            vrp_src="$vrp_f"
            break
        fi
    done <"$WORK_DIR/ref.list"
    if [ -z "$vrp_src" ]; then
        VR_REF_NOTE="no VP9 encoder on the image and no VP9 IVF or WebM clip in the lab clips"
        log_info "VP9 reference stream: none, $VR_REF_NOTE"
        return 0
    fi
    vrp_out="$WORK_DIR/ref_vp9.webm"
    case "$vrp_src" in
        *.ivf)
            if ! vrp_miss=$(missing_elements filesrc ivfparse webmmux filesink); then
                VR_REF_NOTE="no VP9 encoder on the image, and the element(s) $vrp_miss to remux the lab VP9 clip $vrp_src are missing"
                log_info "VP9 reference stream: none, $VR_REF_NOTE"
                return 0
            fi
            # ivfparse sets no delta-unit flag on VP9 frames; vp9parse does, so
            # webmmux marks and indexes only the real key frames and a seek
            # restarts on one.
            vrp_par="vp9parse ! "
            if ! has_element vp9parse; then
                vrp_par=""
                VR_REF_NOSEEK="vp9parse is not registered: the lab VP9 stream was remuxed without it, so its WebM marks every frame as a key frame and seeking it proves nothing"
                log_warn "VP9 reference stream: $VR_REF_NOSEEK"
            fi
            vrp_pipe="filesrc location=$vrp_src ! ivfparse ! ${vrp_par}webmmux ! filesink location=$vrp_out"
            log_info "VP9 reference stream: remux (bound ${ROW_TIMEOUT}s) $vrp_pipe"
            # shellcheck disable=SC2086
            gstreamer_run_bounded "$ROW_TIMEOUT" TERM "$GSTBIN" -q $vrp_pipe </dev/null >"$vrp_out.gen.log" 2>&1
            vrp_rc=$?
            vrp_step="remuxing the lab VP9 clip $vrp_src with every element present"
            vrp_logname="remux log"
            ;;
        *)
            cp "$vrp_src" "$vrp_out" >"$vrp_out.gen.log" 2>&1
            vrp_rc=$?
            vrp_step="copying the lab VP9 clip $vrp_src to $vrp_out"
            vrp_logname="cp output"
            ;;
    esac
    if [ "$vrp_rc" -ne 0 ] || [ ! -s "$vrp_out" ]; then
        # The clip is staged and every element registers, so a failed remux
        # or copy is a FAIL of the rows that need it, not a SKIP.
        if [ "$vrp_rc" -ne 0 ]; then
            VR_REF_FAIL="$vrp_step failed (rc=$vrp_rc; $vrp_logname under the 'VP9 reference stream' warning)"
        else
            VR_REF_FAIL="$vrp_step left $vrp_out empty (rc 0; $vrp_logname under the 'VP9 reference stream' warning)"
        fi
        VR_REF_NOTE="no VP9 encoder on the image, and $VR_REF_FAIL"
        log_warn "VP9 reference stream: none, $VR_REF_NOTE"
        tail -n 8 "$vrp_out.gen.log" 2>/dev/null | while IFS= read -r vrp_l; do
            log_warn "  $vrp_l"
        done
        return 0
    fi
    vr_clip_seconds "$vrp_src" >"$vrp_out.seconds"
    VR_REF_VP9="$vrp_out"
    VR_REF_NOTE="the lab VP9 stream $vrp_src stands in only for the standard WebM 352x288 rows"
    log_info "VP9 reference stream: $vrp_src -> $vrp_out ($(file_size "$vrp_out") bytes, $(cat "$vrp_out.seconds")s), used because the image has no VP9 encoder"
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
        ivf) PIPE="filesrc location=$bp_file ! ivfparse ! $bp_tail" ;;
    esac
}

# have_stream_client
# True when SEEK_HELPER exists and python3 can import the GStreamer bindings.
have_stream_client() {
    [ -n "${SEEK_HELPER:-}" ] && [ -f "$SEEK_HELPER" ] || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    python3 -c 'import gi; gi.require_version("Gst", "1.0"); from gi.repository import Gst' >/dev/null 2>&1
}

# count_exact <log>
# True when the log carries the exact pad-probe counts of the stream client.
count_exact() {
    grep -q '^COUNT pre=[0-9]* post=[0-9]*' "$1" 2>/dev/null
}

# count_buffers <log> <name>
# Exact pad-probe count ("COUNT pre=N post=M" from the stream client) when the
# log has one, else the identity chain messages of a gst-launch -v log. The
# latter are coalesced by the notify mechanism and can only be informational.
count_buffers() {
    if count_exact "$1"; then
        case "$2" in
            pre) cb_n=$(sed -n 's/^COUNT pre=\([0-9][0-9]*\) post=.*/\1/p' "$1" 2>/dev/null | tail -n 1) ;;
            *) cb_n=$(sed -n 's/^COUNT pre=[0-9][0-9]* post=\([0-9][0-9]*\).*/\1/p' "$1" 2>/dev/null | tail -n 1) ;;
        esac
    else
        cb_n=$(grep -c "GstIdentity:$2: last-message = chain" "$1" 2>/dev/null)
    fi
    printf '%s\n' "${cb_n:-0}"
}

# vr_le_uint <file> <offset> <bytes>
# Print the little-endian unsigned integer of <bytes> bytes at <offset>, or
# nothing when the file is shorter.
vr_le_uint() {
    dd if="$1" bs=1 skip="$2" count="$3" 2>/dev/null | od -An -v -tu1 |
        awk -v want="$3" '{ for (i = 1; i <= NF; i++) b[n++] = $i }
            END {
                if (n < want) exit
                v = 0
                for (i = n - 1; i >= 0; i--) v = v * 256 + b[i]
                printf "%.0f\n", v
            }'
}

# vr_clip_seconds <file>
# Print the play length of a clip in whole seconds, rounded up: from the
# <file>.seconds note prepare_clip writes for the clips it makes, else from
# gst-discoverer-1.0 ("Duration: H:MM:SS.fraction", bounded by
# GST_PROBE_TIMEOUT), else for an IVF file from its header, else 0 (unknown).
# IVF: the frame count times the frame period. The time base (rate/scale) is
# the frame rate only when it is plausible (at most 240); a finer time base
# such as 1/1000 takes the period from the pts of the first two frames. A
# length above an hour or an unreadable header gives 0.
vr_clip_seconds() {
    if [ -r "$1.seconds" ]; then
        vcs_n=""
        read -r vcs_n <"$1.seconds" 2>/dev/null
        case "$vcs_n" in
            ''|*[!0-9]*) ;;
            *) printf '%s\n' "$vcs_n"; return 0 ;;
        esac
    fi
    vcs_n=0
    if [ -n "${GSTDISCOVER:-}" ] && command -v "$GSTDISCOVER" >/dev/null 2>&1; then
        vcs_n=$(gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM "$GSTDISCOVER" "file://$1" </dev/null 2>/dev/null |
            awk '/Duration:/ { n = split($2, t, ":"); if (n == 3) { s = t[1] * 3600 + t[2] * 60 + t[3]; print (s == int(s)) ? s : int(s) + 1; exit } }')
    fi
    if [ "${vcs_n:-0}" = 0 ] && [ "$(dd if="$1" bs=1 count=4 2>/dev/null)" = DKIF ]; then
        # IVF header: time base rate and scale at bytes 16 and 20, frame count
        # at byte 24; frame 0 header at byte 32 (4-byte size, 8-byte pts),
        # frame 1 header right after frame 0. All little-endian.
        vcs_rate=$(vr_le_uint "$1" 16 4)
        vcs_scale=$(vr_le_uint "$1" 20 4)
        vcs_frames=$(vr_le_uint "$1" 24 4)
        vcs_size0=$(vr_le_uint "$1" 32 4)
        vcs_p0=$(vr_le_uint "$1" 36 8)
        vcs_p1=""
        if [ -n "$vcs_size0" ]; then
            vcs_p1=$(vr_le_uint "$1" $((32 + 12 + vcs_size0 + 4)) 8)
        fi
        vcs_n=$(awk -v r="${vcs_rate:-0}" -v sc="${vcs_scale:-0}" -v f="${vcs_frames:-0}" \
            -v p0="${vcs_p0:-x}" -v p1="${vcs_p1:-x}" 'BEGIN {
                if (r <= 0 || sc <= 0 || f <= 0) { print 0; exit }
                if (r / sc <= 240) per = 1
                else if (p0 ~ /^[0-9]+$/ && p1 ~ /^[0-9]+$/ && p1 > p0) per = p1 - p0
                else { print 0; exit }
                s = f * per * sc / r
                # A damaged header must not stretch the hang bounds.
                if (s > 3600) { print 0; exit }
                print (s == int(s)) ? s : int(s) + 1
            }')
    fi
    printf '%s\n' "${vcs_n:-0}"
}

# play_exec <row> <codec> <container> <file> <audio>
# PLAY_SYNC=true makes the sink clock-synchronised (real-time playback); the
# bound is then ROW_TIMEOUT plus the clip length (vr_clip_seconds), so a clip
# longer than the timeout is not reported as a hang.
# Run the decode pipeline of one stream under the time bound and leave the
# status in PR_RC. The pipeline log is RESULTS_DIR/<row>.log.
play_exec() {
    pe_row="$1"
    build_play "$2" "$3" "$4" "${PLAY_SYNC:-false}" "$5"
    pe_budget="$ROW_TIMEOUT"
    if [ "${PLAY_SYNC:-false}" = true ]; then
        pe_budget=$((ROW_TIMEOUT + $(vr_clip_seconds "$4")))
    fi
    log_info "[$pe_row] size=$(file_size "$4") bytes bound=${pe_budget}s pipeline: $PIPE"
    printf '%s\n' "$pe_budget" >"$RESULTS_DIR/$pe_row.bound"
    if have_stream_client; then
        # shellcheck disable=SC2086
        gstreamer_run_bounded "$((pe_budget + 30))" TERM python3 "$SEEK_HELPER" --play-count --timeout "$pe_budget" -- $PIPE </dev/null >"$RESULTS_DIR/$pe_row.log" 2>&1
        PR_RC=$?
        if [ "$PR_RC" -eq 2 ]; then
            PR_RC="$GST_RC_TIMEDOUT"
        fi
    else
        # shellcheck disable=SC2086
        gstreamer_run_bounded "$pe_budget" TERM "$GSTBIN" $GSTLAUNCHFLAGS $PIPE </dev/null >"$RESULTS_DIR/$pe_row.log" 2>&1
        PR_RC=$?
    fi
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
    pr_src=probe
    if ! count_exact "$pr_log"; then
        pr_src=notify
    fi
    log_info "[$pr_row] class=$pr_class rc=$pr_rc eos=$pr_eos parsed=$pr_pre decoded=$pr_post count_source=$pr_src gst_errors=${pr_errs:-0}"
    if gstreamer_bounded_timed_out "$pr_rc"; then
        pr_bound=""
        read -r pr_bound <"$RESULTS_DIR/$pr_row.bound" 2>/dev/null || pr_bound=""
        pr_fail_ctx "$pr_row" "hang: pipeline still running after its ${pr_bound:-$ROW_TIMEOUT}s bound and stopped"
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
            if [ "$pr_pre" -lt 1 ]; then
                log_warn "[$pr_row] no buffer reached the decoder (parsed=$pr_pre): the damaged stream was rejected before decoding, so this row only proves no hang or crash"
            fi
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
    if [ "$pr_src" = notify ] && [ "$pr_class" = clean ]; then
        # Without python3-gi only coalescing identity notifications exist:
        # require EOS and decoded output, never a count comparison.
        if [ "$pr_post" -lt 1 ]; then
            pr_fail_ctx "$pr_row" "decoder produced no output (parsed=$pr_pre decoded=$pr_post)"
            return 1
        fi
        test_result_record PASS "$pr_row: EOS, decoded=$pr_post parsed=$pr_pre, no errors (python3-gi missing: notify counts are not exact, comparison not made)"
        return 0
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

# seek_row <row> <codec> <container> <file> <audio> [lab]
# lab (any value) disables the generated-clip length fallback.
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
    sr_assume=$((FRAMES * 1000 / FPS))
    if [ -n "${6:-}" ]; then
        sr_assume=0
    fi
    # Each seek and the play-out may each take ROW_TIMEOUT plus the client's
    # 20 s watchdog grace, and the seeks play the clip in real time.
    sr_bound=$(((SEEK_COUNT + 2) * (ROW_TIMEOUT + 20) + $(vr_clip_seconds "$4")))
    log_info "[$sr_row] $SEEK_COUNT flush seeks, seed=$SEEK_SEED assumed_len_ms=$sr_assume bound=${sr_bound}s pipeline: $PIPE"
    # shellcheck disable=SC2086
    gstreamer_run_bounded "$sr_bound" TERM python3 "$SEEK_HELPER" \
        --count "$SEEK_COUNT" --seed "$SEEK_SEED" --timeout "$ROW_TIMEOUT" \
        --assume-duration-ms "$sr_assume" -- $PIPE </dev/null >"$sr_log" 2>&1
    sr_rc=$?
    log_info "[$sr_row] client progress (PHASE/SEEK/ELEMENT lines, last 40):"
    grep -E '^(PHASE|SEEK|ELEMENT)' "$sr_log" | tail -n 40 | cut -c1-200 | while IFS= read -r sr_l; do
        log_info "  $sr_l"
    done
    case "$sr_rc" in
        0) test_result_record PASS "$sr_row: $SEEK_COUNT flush seeks completed and playback reached EOS" ;;
        77)
            if [ -n "${6:-}" ]; then
                test_result_record SKIP "$sr_row: lab clip is not seekable (the demuxer reports no duration or refused the seek; client log above)"
            else
                test_result_record FAIL "$sr_row: demuxer or decoder refused a flush seek on a suite-generated stream of known length ${sr_assume}ms (client log above)"
            fi
            ;;
        78) test_result_record SKIP "$sr_row: python3-gi import failed inside the seek client" ;;
        2) log_info "[$sr_row] client thread states and stacks at the hang:"
           grep -E '^(THREAD|PYSTACKS|Thread 0x|Current thread 0x|  File )' "$sr_log" | head -n 120 | cut -c1-200 |
               while IFS= read -r sr_t; do
                   log_info "  $sr_t"
               done
           log_info "[$sr_row] kernel log tail after the hang:"
           dmesg 2>/dev/null | tail -n 20 | cut -c1-200 | while IFS= read -r sr_k; do
               log_info "  $sr_k"
           done
           seek_control "$sr_row" "$2" "$3" "$4" "$5" "${6:-}"
           test_result_record FAIL "$sr_row: hang during seeking, no progress for ${ROW_TIMEOUT}s+grace (last client phase in the log above)" ;;
        "$GST_RC_TIMEDOUT") test_result_record FAIL "$sr_row: hang during seeking (bound ${sr_bound}s, client gave no verdict; last client phase in the log above)" ;;
        *) test_result_record FAIL "$sr_row: seek client exit status $sr_rc (see log above)" ;;
    esac
}

# seek_control <row> <codec> <container> <file> <audio> [lab]
# After a hardware-decoder seek hang, repeat the same seeks with a software
# decoder so the console log shows whether the hang follows the V4L2 decoder.
# Informational: the row verdict stays FAIL.
seek_control() {
    sc_row="$1"; sc_dec=""
    case "$2" in
        h264) sc_try="avdec_h264 openh264dec" ;;
        h265) sc_try="avdec_h265 libde265dec" ;;
        *) sc_try="avdec_vp9 vp9dec" ;;
    esac
    for sc_e in $sc_try; do
        if has_element "$sc_e"; then
            sc_dec="$sc_e"
            break
        fi
    done
    build_play "$2" "$3" "$4" true "$5"
    sc_hw=$(decoder_for "$2")
    if [ -z "$sc_dec" ]; then
        # No software decoder on the image: seek the same stream through the
        # demuxer and parser only, which shows whether the hang needs the
        # V4L2 decoder.
        log_info "[$sc_row] control: no software decoder ($sc_try) registered for $2, seeking without a decoder"
        sc_dec="parse-only"
        sc_pipe=$(printf '%s' "$PIPE" | sed "s/! $sc_hw [^!]*!/!/")
    else
        sc_pipe=$(printf '%s' "$PIPE" | sed "s/! $sc_hw [^!]*!/! $sc_dec !/")
    fi
    sc_assume=$((FRAMES * 1000 / FPS))
    if [ -n "${6:-}" ]; then
        sc_assume=0
    fi
    log_info "[$sc_row] control with software decoder $sc_dec: $sc_pipe"
    # shellcheck disable=SC2086
    # Each seek and the play-out may each take ROW_TIMEOUT plus the client's
    # 20 s watchdog grace, and the seeks play the clip in real time.
    gstreamer_run_bounded "$(((SEEK_COUNT + 2) * (ROW_TIMEOUT + 20) + $(vr_clip_seconds "$4")))" TERM python3 "$SEEK_HELPER" \
        --count "$SEEK_COUNT" --seed "$SEEK_SEED" --timeout "$ROW_TIMEOUT" \
        --assume-duration-ms "$sc_assume" -- $sc_pipe </dev/null >"$RESULTS_DIR/$sc_row.control.log" 2>&1
    sc_rc=$?
    tail -n 6 "$RESULTS_DIR/$sc_row.control.log" | cut -c1-200 | while IFS= read -r sc_l; do
        log_info "  $sc_l"
    done
    log_info "[$sc_row] control exit status $sc_rc (0 = software decoder seeks fine, so the hang follows the V4L2 decoder path)"
}

# vr_codec_evidence
# Log the fatal video codec kernel lines (video_codec_fatal_lines) logged since
# vdsr_init took DMESG_MARK, so a FAIL caused by a dead codec shows its cause.
vr_codec_evidence() {
    command -v video_codec_fatal_lines >/dev/null 2>&1 || return 0
    command -v dmesg >/dev/null 2>&1 || return 0
    vce_log="$RESULTS_DIR/dmesg_codec.log"
    dmesg 2>/dev/null | DM="${DMESG_MARK:-}" awk 'ENVIRON["DM"] == "" || seen { print } $0 == ENVIRON["DM"] { seen = 1 }' >"$vce_log"
    vce_lines=$(video_codec_fatal_lines "$vce_log") || return 0
    log_info "video codec fatal kernel lines since the suite started:"
    printf '%s\n' "$vce_lines" | head -n 20 | while IFS= read -r vce_l; do
        log_info "  $vce_l"
    done
}

# vr_probe_hang_evidence
# After a probe that did not return: the /dev/video* nodes gst-inspect opens
# (name and bound driver) and the hung-task lines of the kernel-log window, so
# the console shows which node or driver blocked.
vr_probe_hang_evidence() {
    log_info "video nodes opened by the GStreamer video4linux2 scan:"
    for vph_n in /sys/class/video4linux/video*; do
        [ -e "$vph_n" ] || continue
        vph_name=""
        read -r vph_name <"$vph_n/name" 2>/dev/null || vph_name="?"
        vph_drv=$(readlink "$vph_n/device/driver" 2>/dev/null)
        log_info "  /dev/${vph_n##*/}: name='$vph_name' driver=${vph_drv##*/}"
    done
    command -v dmesg >/dev/null 2>&1 || return 0
    dmesg 2>/dev/null | DM="${DMESG_MARK:-}" awk 'ENVIRON["DM"] == "" || seen { print } $0 == ENVIRON["DM"] { seen = 1 }' |
        grep -E 'blocked for more than|hung_task|task .* state:D' | head -n 20 >"$RESULTS_DIR/dmesg_hung.log"
    if [ -s "$RESULTS_DIR/dmesg_hung.log" ]; then
        log_info "hung-task kernel lines since the suite started:"
        while IFS= read -r vph_l; do
            log_info "  $vph_l"
        done <"$RESULTS_DIR/dmesg_hung.log"
    else
        log_info "no hung-task kernel line since the suite started"
    fi
}

# vr_decoder_missing <row> <codec>
# Record the verdict for a codec without a V4L2 decoder element. FAIL when the
# element was registered when vdsr_init ran (VDSR_INIT_DECODERS), or when the
# codec driver is bound (VDSR_CODEC_DEV) and the GStreamer video4linux2 plugin
# is installed but registers no H.264/H.265 decoder: every supported driver
# (iris, venus, msm_vidc) decodes both, so the node does not open (for example
# a codec that crashed earlier in the boot). SKIP otherwise.
vr_decoder_missing() {
    # A probe that timed out or found the codec driver down is a FAIL, never a
    # missing element. The codec state is cached, so this asks no new probe.
    vdm_rc=0
    gstreamer_v4l2_decoder_for_codec "$2" >/dev/null 2>&1 || vdm_rc=$?
    if gstreamer_probe_unhealthy "$vdm_rc"; then
        vr_codec_evidence
        vr_probe_hang_evidence
        if [ "$vdm_rc" = "${GST_ELEM_TIMEOUT:-x}" ]; then
            vdm_why="$GSTINSPECT did not return within ${GST_PROBE_TIMEOUT}s"
        else
            vdm_why=$(gstreamer_probe_reason "$vdm_rc")
        fi
        test_result_record FAIL "$1: the V4L2 $2 decoder probe failed: $vdm_why (video nodes, hung-task and codec kernel lines above)"
        return 0
    fi
    case " ${VDSR_INIT_DECODERS:-} " in
        *" $2 "*)
            vr_codec_evidence
            test_result_record FAIL "$1: the V4L2 $2 decoder element registered at suite start is gone: the codec node no longer opens (codec kernel lines above)"
            return 0
            ;;
    esac
    case "$2" in
        h264|h265)
            if [ -n "${VDSR_CODEC_DEV:-}" ] && has_element video4linux2; then
                vr_codec_evidence
                test_result_record FAIL "$1: codec driver bound at $VDSR_CODEC_DEV, but GStreamer registers no V4L2 $2 decoder: the codec node does not open (codec kernel lines above)"
                return 0
            fi
            ;;
    esac
    test_result_record SKIP "$1: no V4L2 decoder element for $2"
}

# prepare_clip <row> <codec> <container> <size> <vfr> <offset> <audio> <mutation> <elements>
# Check the elements, generate the clip and apply the byte mutation. Sets
# CLIP_FILE and returns 0, or records SKIP (FAIL for a decoder that became
# unusable or a present encoder that failed) with the reason and returns 1.
# Without a VP9 encoder, a standard VP9 row (WebM, 352x288, constant rate, no
# offset) copies the reference stream of vr_ref_prepare instead, muxed with
# an audiotestsrc ! vorbisenc branch for a row with audio, and sets CLIP_REF=1: the caller judges a clean one as a lab clip (cleanlab, the
# stream may hold frames that are decoded but not shown). The play length of
# the clip goes to <clip>.seconds for vr_clip_seconds.
prepare_clip() {
    rr_row="$1"; rr_codec="$2"; rr_cont="$3"; rr_size="$4"
    rr_vfr="$5"; rr_off="$6"; rr_audio="$7"; rr_mut="$8"; rr_need="$9"
    CLIP_FILE=""
    CLIP_REF=0
    rr_dec=$(decoder_for "$rr_codec")
    if [ -z "$rr_dec" ]; then
        vr_decoder_missing "$rr_row" "$rr_codec"
        return 1
    fi
    # shellcheck disable=SC2086
    if ! rr_miss=$(missing_elements $rr_need); then
        test_result_record SKIP "$rr_row: missing GStreamer element(s): $rr_miss"
        return 1
    fi
    rr_file="$WORK_DIR/$rr_row.$rr_cont"
    if [ -z "$(encoder_for "$rr_codec")" ]; then
        rr_std=0
        if [ "$rr_codec" = vp9 ] && [ "$rr_cont" = webm ] && [ "$rr_size" = 352x288 ] &&
           [ "$rr_vfr" = 0 ] && [ "$rr_off" = 0 ]; then
            rr_std=1
        fi
        if [ "$rr_std" -eq 1 ] && [ -n "${VR_REF_FAIL:-}" ]; then
            test_result_record FAIL "$rr_row: no VP9 encoder, and the reference VP9 stream could not be made: $VR_REF_FAIL"
            return 1
        elif [ "$rr_std" -eq 1 ] && [ -n "${VR_REF_VP9:-}" ]; then
            if [ "$rr_audio" = 1 ]; then
                rr_secs=$(cat "$VR_REF_VP9.seconds" 2>/dev/null)
                case "$rr_secs" in ''|*[!0-9]*|0) rr_secs=10 ;; esac
                # 0.1 s of audio per buffer, as long as the video.
                rr_pipe="filesrc location=$VR_REF_VP9 ! matroskademux name=d d.video_0 ! queue ! webmmux name=m ! filesink location=$rr_file audiotestsrc num-buffers=$((rr_secs * 10)) samplesperbuffer=4410 ! audioconvert ! vorbisenc ! queue ! m."
                log_info "[$rr_row] no VP9 encoder: muxing the reference VP9 stream with a Vorbis branch (bound ${ROW_TIMEOUT}s): $rr_pipe"
                # shellcheck disable=SC2086
                gstreamer_run_bounded "$ROW_TIMEOUT" TERM "$GSTBIN" -q $rr_pipe </dev/null >"$rr_file.gen.log" 2>&1
                rr_mrc=$?
                if [ "$rr_mrc" -ne 0 ] || [ ! -s "$rr_file" ]; then
                    tail -n 8 "$rr_file.gen.log" 2>/dev/null | while IFS= read -r rr_l; do
                        log_warn "  $rr_l"
                    done
                    test_result_record FAIL "$rr_row: muxing the reference VP9 stream with Vorbis audio failed (rc=$rr_mrc) with every element present (log above)"
                    return 1
                fi
                cp "$VR_REF_VP9.seconds" "$rr_file.seconds" 2>/dev/null || :
            elif ! cp "$VR_REF_VP9" "$rr_file" || ! cp "$VR_REF_VP9.seconds" "$rr_file.seconds"; then
                test_result_record FAIL "$rr_row: cannot copy the reference VP9 stream $VR_REF_VP9 to $rr_file"
                return 1
            fi
            log_info "[$rr_row] no VP9 encoder: decoding the reference VP9 stream $VR_REF_VP9 instead of a generated $rr_size clip"
            CLIP_REF=1
        else
            test_result_record SKIP "$rr_row: no encoder element to generate the $rr_codec stream this row needs ($rr_cont $rr_size vfr=$rr_vfr offset=$rr_off audio=$rr_audio); ${VR_REF_NOTE:-no reference stream}"
            return 1
        fi
    fi
    rr_grc=0
    if [ "$CLIP_REF" -eq 0 ]; then
        gen_clip "$rr_codec" "$rr_cont" "$rr_size" "$rr_file" "$rr_vfr" "$rr_off" "$rr_audio"
        rr_grc=$?
        # Play length of the generated clip, for the real-time and seek bounds.
        printf '%s\n' $(((FRAMES + FPS - 1) / FPS)) >"$rr_file.seconds"
    fi
    if [ "$rr_grc" -eq 1 ]; then
        vr_codec_evidence
        test_result_record FAIL "$rr_row: the encoder $(encoder_for "$rr_codec" | cut -d' ' -f1) is present but generating the input stream failed (see the generation log and codec kernel lines above)"
        return 1
    elif [ "$rr_grc" -ne 0 ]; then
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
    rn_lab=""
    if [ "$CLIP_REF" -eq 1 ]; then
        # The reference stream's length comes from its .seconds note, not from
        # FRAMES/FPS, so the seek client takes the duration the demuxer reports.
        rn_lab=ref
        if [ "$rn_class" = clean ]; then
            rn_class=cleanlab
        fi
    fi
    if play_row "$rn_row" "$rn_class" "$rn_codec" "$rn_cont" "$CLIP_FILE" "$rn_audio" &&
       [ "$rn_seek" = 1 ]; then
        if [ "$CLIP_REF" -eq 1 ] && [ -n "${VR_REF_NOSEEK:-}" ] && [ "$SEEK_COUNT" -gt 0 ]; then
            test_result_record SKIP "$rn_row.seek: $VR_REF_NOSEEK"
        else
            seek_row "$rn_row" "$rn_codec" "$rn_cont" "$CLIP_FILE" "$rn_audio" $rn_lab
        fi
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
# Uses DMESG_MARK, the last kernel-log line taken by vdsr_init. The window is
# what follows the last occurrence of that line, so a wrapped ring buffer cannot
# hide new lines; when the marker was evicted the whole buffer is scanned.
# Attribute kernel faults logged during the run to the video codec modules.
kernel_check() {
    kc_new="$RESULTS_DIR/dmesg_run.log"
    if ! command -v dmesg >/dev/null 2>&1 || ! dmesg >"$RESULTS_DIR/dmesg_full.log" 2>/dev/null; then
        log_warn "kernel log unreadable; kernel-fault gate not evaluated"
        return 0
    fi
    kc_line=0
    if [ -n "${DMESG_MARK:-}" ]; then
        kc_line=$(DM="$DMESG_MARK" awk '$0 == ENVIRON["DM"] { n = NR } END { print n + 0 }' "$RESULTS_DIR/dmesg_full.log")
    fi
    if [ "${kc_line:-0}" -gt 0 ]; then
        tail -n +$((kc_line + 1)) "$RESULTS_DIR/dmesg_full.log" >"$kc_new"
    else
        log_info "kernel log marker not found (buffer wrapped or empty at start); scanning the whole buffer"
        cp "$RESULTS_DIR/dmesg_full.log" "$kc_new"
    fi
    kc_faults=$(kernel_log_filter_faults "$kc_new" "$FAULT_MODULE_RE")
    kc_fatal=""
    if command -v video_codec_fatal_lines >/dev/null 2>&1; then
        kc_fatal=$(video_codec_fatal_lines "$kc_new")
    fi
    # Annotated scan: parameters, each fault header left out as not attributed
    # to the codec path (benign here), each counted line, then the counts.
    # A fault header is what kernel_log_filter_faults opens a block on: the
    # text after the [time]/[Tn] prefixes starts with one of these words.
    kc_hdr_re='^(BUG:|WARNING:|Oops[: -]|Internal error:|Kernel panic|kernel BUG at|Unable to handle|Unhandled fault|invalid opcode:)'
    printf '%s\n' "$kc_faults" >"$RESULTS_DIR/dmesg_counted.log"
    printf '%s\n' "$kc_fatal" >>"$RESULTS_DIR/dmesg_counted.log"
    awk -v re="$kc_hdr_re" '{
            t = $0
            sub(/^[[:space:]]*/, "", t)
            while (t ~ /^\[[^]]*\]/) sub(/^\[[^]]*\][[:space:]]*/, "", t)
            if (t ~ re) print
        }' "$kc_new" >"$RESULTS_DIR/dmesg_headers.log"
    grep -vxF -f "$RESULTS_DIR/dmesg_counted.log" "$RESULTS_DIR/dmesg_headers.log" >"$RESULTS_DIR/dmesg_benign.log"
    kc_read=$(wc -l <"$kc_new" | tr -d '[:space:]')
    kc_collected=$(grep -c . "$RESULTS_DIR/dmesg_headers.log")
    kc_benign=$(grep -c . "$RESULTS_DIR/dmesg_benign.log")
    kc_nblock=$(printf '%s\n' "$kc_faults" | grep -c .)
    kc_nfatal=$(printf '%s\n' "$kc_fatal" | grep -c .)
    log_info "kernel-fault scan: source=dmesg window=lines after marker line $kc_line lines_read=$kc_read fault_headers='$kc_hdr_re' module_filter='$FAULT_MODULE_RE' codec_fatal_rules=video_codec_fatal_lines"
    head -n 40 "$RESULTS_DIR/dmesg_benign.log" | while IFS= read -r kc_l; do
        log_info "  benign (fault header not attributed to '$FAULT_MODULE_RE'): $kc_l"
    done
    if [ "$kc_benign" -gt 40 ]; then
        log_info "  ... $((kc_benign - 40)) more benign header(s) in $RESULTS_DIR/dmesg_benign.log"
    fi
    if [ -n "$kc_faults" ]; then
        log_info "attributed kernel fault block(s) (rule: fault block whose header or stack names '$FAULT_MODULE_RE'):"
        printf '%s\n' "$kc_faults" | head -n 60 | while IFS= read -r kc_l; do
            log_info "  counted: $kc_l"
        done
    fi
    if [ -n "$kc_fatal" ]; then
        log_info "video codec firmware or core fatal line(s) (rule: system error, watchdog, failed boot, SMMU fault on a codec stream ID):"
        printf '%s\n' "$kc_fatal" | head -n 40 | while IFS= read -r kc_l; do
            log_info "  counted: $kc_l"
        done
    fi
    log_info "kernel-fault scan summary: collected=$kc_collected fault header(s), benign=$kc_benign, counted=$kc_nblock attributed block line(s) + $kc_nfatal codec fatal line(s)"
    if [ -n "$kc_faults" ]; then
        test_result_record FAIL "kernel fault attributed to the video codec path during the run, first line: $(printf '%s\n' "$kc_faults" | head -n 1)"
    fi
    if [ -n "$kc_fatal" ]; then
        test_result_record FAIL "video codec firmware or core reported a fatal error during the run, first line: $(printf '%s\n' "$kc_fatal" | head -n 1)"
    fi
    if [ -z "$kc_faults" ] && [ -z "$kc_fatal" ]; then
        test_result_record PASS "no kernel fault attributed to the video codec path"
    fi
}


# vdsr_init
# Prepare the environment shared by the suites: tool presence, GST_DEBUG, the
# stack dependent decoder arguments (DEC_AUTO_ARGS), the kernel-log baseline
# (DMESG_MARK), the decoders registered at start and, after vdsr_setup
# resolved the lab clips, the VP9 reference stream (vr_ref_prepare). Finishes
# the suite with SKIP when GStreamer is absent and FAIL when pipelines cannot
# be bounded.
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
    # vdsr_setup took the baseline; take it here only when it could not.
    if [ -z "${DMESG_MARK:-}" ] && command -v dmesg >/dev/null 2>&1; then
        DMESG_MARK=$(dmesg 2>/dev/null | tail -n 1)
    fi
    VDSR_CODEC_DEV=""
    if command -v video_codec_device >/dev/null 2>&1; then
        VDSR_CODEC_DEV=$(video_codec_device 2>/dev/null) || VDSR_CODEC_DEV=""
    fi
    VDSR_INIT_DECODERS=""
    vi_probes=""
    for vi_codec in h264 h265 vp9; do
        vi_rc=0
        vi_dec=$(decoder_for "$vi_codec") || vi_rc=$?
        if [ -n "$vi_dec" ]; then
            VDSR_INIT_DECODERS="$VDSR_INIT_DECODERS $vi_codec"
        fi
        vi_probes="$vi_probes $vi_codec=$(gstreamer_probe_reason "$vi_rc")"
    done
    VDSR_INIT_DECODERS=${VDSR_INIT_DECODERS# }
    log_info "codec device=${VDSR_CODEC_DEV:-none} V4L2 decoders at start: ${VDSR_INIT_DECODERS:-none} (probes:$vi_probes)"
    vr_ref_prepare
}

# vdsr_setup [clip-path]
# Create the result and work directories, take the kernel-log baseline and
# resolve the lab clips of [clip-path] (vr_clip_source). Finishes with FAIL
# when a directory cannot be created or a given clip path is unusable.
vdsr_setup() {
    mkdir -p "$RESULTS_DIR" || test_result_finish FAIL "cannot create $RESULTS_DIR"
    # Generated clips stay under the invocation directory, not a shared or
    # small /tmp.
    WORK_DIR=$(mktemp -d "$RESULTS_DIR/work.XXXXXX") || test_result_finish FAIL "cannot create a work directory under $RESULTS_DIR"
    # Kernel-log baseline before the first codec open, so the kernel-fault
    # gate also covers the capacity and decoder probes.
    DMESG_MARK=""
    if command -v dmesg >/dev/null 2>&1; then
        DMESG_MARK=$(dmesg 2>/dev/null | tail -n 1)
    fi
    if ! vr_clip_source "${1:-}"; then
        test_result_finish FAIL "lab clip path ${1:-} (VIDEO_CLIP_PATH) is not a readable directory, clip or tar archive"
    fi
}

# vdsr_clip_for <row> <codec> <class> <mutation>
# Generate the standard clip of a codec (TS for H.264/H.265, WebM for VP9) and
# apply the mutation; sets CLIP_FILE, CLIP_CONT and CLIP_CLASS (<class>, or
# cleanlab for a clean reference VP9 stream), SKIP-records on failure.
vdsr_clip_for() {
    CLIP_CLASS="$3"
    vc_row="$1"; vc_codec="$2"; vc_mut="$4"
    case "$vc_codec" in
        vp9) CLIP_CONT=webm; vc_need="matroskademux webmmux queue videoconvert videotestsrc identity fakesink" ;;
        h264) CLIP_CONT=ts; vc_need="tsdemux mpegtsmux queue videoconvert videotestsrc identity fakesink h264parse" ;;
        *) CLIP_CONT=ts; vc_need="tsdemux mpegtsmux queue videoconvert videotestsrc identity fakesink h265parse" ;;
    esac
    prepare_clip "$vc_row" "$vc_codec" "$CLIP_CONT" 352x288 0 0 0 "$vc_mut" "$vc_need" || return 1
    if [ "$CLIP_REF" -eq 1 ] && [ "$CLIP_CLASS" = clean ]; then
        CLIP_CLASS=cleanlab
    fi
    return 0
}

# count_pipeline_procs
# Pipeline processes this suite starts: gst-launch-1.0, and the python3 stream
# client (video_stream_client.py) that play_exec uses when python3-gi imports.
count_pipeline_procs() {
    cpp_n=0
    for cpp_d in /proc/[0-9]*; do
        cpp_c=""
        read -r cpp_c <"$cpp_d/comm" 2>/dev/null || continue
        case "$cpp_c" in
            gst-launch-1.0) cpp_n=$((cpp_n + 1)) ;;
            python3*)
                if tr '\000' ' ' <"$cpp_d/cmdline" 2>/dev/null | grep -q 'video_stream_client\.py'; then
                    cpp_n=$((cpp_n + 1))
                fi
                ;;
        esac
    done
    printf '%s\n' "$cpp_n"
}

# vr_new_pids <baseline-file>
# Print the PIDs running now that are not listed in <baseline-file> (one PID
# per line), with one awk lookup instead of a search per PID. Returns 1 when
# the baseline is empty or unreadable.
vr_new_pids() {
    [ -s "$1" ] || return 1
    for vnp_p in /proc/[0-9]*; do
        printf '%s\n' "${vnp_p#/proc/}"
    done | awk 'FILENAME == ARGV[1] { base[$1] = 1; next } !($1 in base)' "$1" -
}

# vr_codec_handles <baseline-file>
# Number of open /dev/video* and /dev/media* handles held by processes that
# are not in <baseline-file>: handles of other components are not this
# suite's to judge. Only the new processes' fd directories are walked.
# Prints nothing and returns 1 when the baseline is empty or unreadable.
vr_codec_handles() {
    vch_n=0
    vch_new=$(vr_new_pids "$1") || return 1
    for vch_p in $vch_new; do
        for vch_f in /proc/"$vch_p"/fd/*; do
            case "$(readlink "$vch_f" 2>/dev/null)" in
                /dev/video*|/dev/media*) vch_n=$((vch_n + 1)) ;;
            esac
        done
    done
    printf '%s\n' "$vch_n"
}
