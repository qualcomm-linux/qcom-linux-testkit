#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Runner/utils/lib_video_drc.sh
#
# Dynamic resolution change (DRC) helpers for the V4L2 hardware video
# decoders driven through GStreamer. Sourced after functestlib.sh and
# lib_gstreamer.sh. A DRC stream is built on the target from videotestsrc
# segments of different sizes, each encoded on its own and concatenated as an
# Annex-B elementary stream, so every segment starts with an IDR frame and its
# own parameter sets and the decoder must renegotiate its capture queue.
#
# The decoded pipeline is
#   filesrc ! <parser> ! v4l2*dec ! identity name=cnt silent=false ! <fakesink>
# and gst-launch -v prints, in one stream and from one streaming thread, the
# caps of the identity sink pad and one "chain" line per decoded frame, so the
# order of the size changes and the frames decoded at each size come from the
# console log alone (vdrc_analyze).
#
# POSIX only.

# shellcheck disable=SC2034 # Result variables are read by the suites.

VDRC_SEQUENCES="${VDRC_SEQUENCES:-720p_2160p 720p_4096x2160 1080p_720p 1080p_2160p 1080p_4096x2160 1080p_2160p_1080p 4096x2160_720p_1080p 240p_720p_1080p 2160p_240p 1080p_1024x768}"

VDRC_MSG=""
VDRC_TABLE=""
VDRC_DEC=""
VDRC_ENC=""
VDRC_REASON=""
VDRC_ELAPSED_MS=0
VDRC_FILE=""
VDRC_SEQ=""

# vdrc_sequence_sizes <name>: print the segment sizes of a sequence, in order.
vdrc_sequence_sizes() {
    case "$1" in
        720p_2160p) printf '%s\n' "1280x720 3840x2160" ;;
        720p_4096x2160) printf '%s\n' "1280x720 4096x2160" ;;
        1080p_720p) printf '%s\n' "1920x1080 1280x720" ;;
        1080p_2160p) printf '%s\n' "1920x1080 3840x2160" ;;
        1080p_4096x2160) printf '%s\n' "1920x1080 4096x2160" ;;
        1080p_2160p_1080p) printf '%s\n' "1920x1080 3840x2160 1920x1080" ;;
        4096x2160_720p_1080p) printf '%s\n' "4096x2160 1280x720 1920x1080" ;;
        240p_720p_1080p) printf '%s\n' "320x240 1280x720 1920x1080" ;;
        2160p_240p) printf '%s\n' "3840x2160 320x240" ;;
        1080p_1024x768) printf '%s\n' "1920x1080 1024x768" ;;
        720p_1080p_720p) printf '%s\n' "1280x720 1920x1080 1280x720" ;;
        *) return 1 ;;
    esac
}

# vdrc_codec_valid <h264|h265|vp9>
vdrc_codec_valid() {
    case "$1" in h264|h265|vp9) return 0 ;; esac
    return 1
}

# vdrc_positive_int <value>: true for a decimal number of at least 1.
vdrc_positive_int() {
    case "$1" in
        ''|*[!0-9]*|0*) return 1 ;;
    esac
    return 0
}

# vdrc_decoder_element <codec>: print the V4L2 decoder element name.
vdrc_decoder_element() {
    case "$1" in
        h264) printf '%s\n' v4l2h264dec ;;
        h265) printf '%s\n' v4l2h265dec ;;
        vp9) printf '%s\n' v4l2vp9dec ;;
        *) return 1 ;;
    esac
}

# vdrc_detect_stack <upstream|downstream|auto>: print the stack to use.
vdrc_detect_stack() {
    vds_stack="${1:-auto}"
    case "$vds_stack" in
        upstream|downstream) printf '%s\n' "$vds_stack"; return 0 ;;
    esac
    if command -v video_ensure_stack >/dev/null 2>&1; then
        vds_res=$(video_ensure_stack "$vds_stack" "" 2>&1)
        case "$vds_res" in
            *downstream*) printf '%s\n' downstream; return 0 ;;
            *upstream*) printf '%s\n' upstream; return 0 ;;
        esac
    fi
    printf '%s\n' upstream
}

# vdrc_evidence_init <out-dir>: keep the codec kernel log snapshot under the
# run's evidence directory. With it, a missing decoder element next to a codec
# driver fault (gstreamer_refine_codec_probe) is a broken codec, not a SKIP.
vdrc_evidence_init() {
    GST_CODEC_DMESG_DIR="$1/codec-dmesg"
    export GST_CODEC_DMESG_DIR
}

# vdrc_codec_evidence: print the video nodes and the codec driver's latest
# kernel lines to stderr (the LAVA console), for a codec that is present but
# unusable. Callers resolve codecs inside command substitution, so nothing may
# reach stdout. The downstream driver of the overlay image logs as msm_vidc
# (iris-video-dlkm), which the upstream module names of GST_CODEC_MODULE_RE
# do not match, so it is added here. With [mark] (kernel_log_mark taken before
# the failed operation) and a work file [file], it prints the codec driver
# lines logged since that mark, so the lines of the hung session are not
# lost behind older ones; otherwise the last lines of the whole log.
vdrc_codec_evidence() {
    vce_nodes=""
    for vce_n in /dev/video*; do
        [ -e "$vce_n" ] && vce_nodes="$vce_nodes $vce_n"
    done
    log_info "codec evidence: video nodes:${vce_nodes:- none}" >&2
    vce_re="$GST_CODEC_MODULE_RE|msm_vidc|iris_vpu"
    if [ -n "${1:-}" ] && [ -n "${2:-}" ] && kernel_log_since "$1" "$2" 2>/dev/null; then
        log_info "codec evidence: codec driver kernel lines since the operation started (window ${KERNEL_LOG_SINCE_STATUS:-unknown}, $(wc -l <"$2") lines):" >&2
        vce_lines=$(grep -E "$vce_re" "$2" 2>/dev/null | tail -n 40 | cut -c 1-300)
    else
        log_info "codec evidence: last codec driver kernel lines:" >&2
        vce_lines=$(get_kernel_log 2>/dev/null | grep -E "$vce_re" | tail -n 20 | cut -c 1-300)
    fi
    if [ -n "$vce_lines" ]; then
        printf '%s\n' "$vce_lines" >&2
    else
        log_info "codec evidence: no codec driver line in the kernel log" >&2
    fi
}

# vdrc_codec_ready <codec>: set VDRC_DEC. Returns 0 when the decoder is usable,
# 1 when it is absent (SKIP) and 2 when its probe shows a broken codec (FAIL).
# VDRC_REASON carries the sentence for the record.
vdrc_codec_ready() {
    vcr_elem=$(vdrc_decoder_element "$1") || {
        VDRC_REASON="unknown codec $1"
        return 1
    }
    VDRC_DEC=$(gstreamer_probe_codec_element "$vcr_elem")
    vcr_rc=$?
    if [ -n "$VDRC_DEC" ]; then
        return 0
    fi
    if gstreamer_probe_unhealthy "$vcr_rc"; then
        VDRC_REASON="$vcr_elem unusable: $(gstreamer_probe_reason "$vcr_rc")"
        vdrc_codec_evidence
        return 2
    fi
    # Every iris and venus generation decodes H.264, so a bound codec driver
    # with no v4l2h264dec is a codec that failed to come up, never an absent
    # feature (for example a failed runtime suspend at boot).
    if [ "$1" = h264 ] && command -v video_runtime_stack_status >/dev/null 2>&1 &&
        vcr_stack=$(video_runtime_stack_status); then
        VDRC_REASON="$vcr_elem is not registered although the $vcr_stack codec driver is bound to a video node: the codec is unusable"
        vdrc_codec_evidence
        return 2
    fi
    VDRC_REASON="$vcr_elem is not registered (no $1 hardware decoder)"
    return 1
}

# vdrc_pick_encoder <h264|h265>: set VDRC_ENC to the hardware encoder, else the
# software one. Returns 1 when neither exists.
vdrc_pick_encoder() {
    case "$1" in
        h264) vpe_hw=v4l2h264enc; vpe_sw=x264enc ;;
        h265) vpe_hw=v4l2h265enc; vpe_sw=x265enc ;;
        *) return 1 ;;
    esac
    VDRC_ENC=$(gstreamer_probe_codec_element "$vpe_hw")
    if [ -n "$VDRC_ENC" ]; then
        return 0
    fi
    if has_element "$vpe_sw"; then
        VDRC_ENC="$vpe_sw"
        return 0
    fi
    VDRC_ENC=""
    return 1
}

# vdrc_sink_element: print the fake video sink available on the target.
vdrc_sink_element() {
    if has_element fakevideosink; then
        printf '%s\n' fakevideosink
    else
        printf '%s\n' fakesink
    fi
}

# vdrc_size_limit <decoder-element>: print "<max-width> <max-height>" advertised
# by the element pad templates, nothing when it advertises no size range.
vdrc_size_limit() {
    gstreamer_run_bounded "${GST_PROBE_TIMEOUT:-60}" TERM "$GSTINSPECT" "$1" 2>/dev/null |
        awk '
            function top(s,   t) {
                t = s
                sub(/.*\[ */, "", t)
                sub(/ *\].*/, "", t)
                n = split(t, p, /, */)
                return p[n] + 0
            }
            /width: *\[/ { v = top($0); if (v > 0 && (w == 0 || v < w)) w = v }
            /height: *\[/ { v = top($0); if (v > 0 && (h == 0 || v < h)) h = v }
            END { if (w > 0 && h > 0) print w, h }
        '
}

# vdrc_sizes_fit <limit "W H"> <sizes> [<who>]: 0 when every size fits the
# limit. The first size that does not is left in VDRC_REASON, naming <who>
# (default "the decoder").
vdrc_sizes_fit() {
    vsf_limit="$1"
    [ -n "$vsf_limit" ] || return 0
    vsf_mw=${vsf_limit% *}
    vsf_mh=${vsf_limit#* }
    for vsf_s in $2; do
        vsf_w=${vsf_s%x*}
        vsf_h=${vsf_s#*x}
        if [ "$vsf_w" -gt "$vsf_mw" ] || [ "$vsf_h" -gt "$vsf_mh" ]; then
            VDRC_REASON="segment ${vsf_w}x${vsf_h} exceeds the ${3:-decoder} limit ${vsf_mw}x${vsf_mh}"
            return 1
        fi
    done
    return 0
}

# vdrc_max_level <element>: print the highest level the element's pad
# templates list, nothing when they list none. GStreamer's V4L2 codecs list
# every level from the driver's level control minimum to its maximum
# (gst_v4l2_codec_probe_levels), so the last one is the driver's maximum.
# Only a level token (1, 1b, 4.1, ...) is printed: gst-inspect may follow the
# list with a type name on the same line ("... (string)5.1 } GstValueList").
vdrc_max_level() {
    vdrc_level_line "$1" |
        awk '
            {
                s = $0
                sub(/^[ \t]*level: */, "", s)
                gsub(/\(string\)/, " ", s)
                gsub(/[{}(),<>;\t]/, " ", s)
                n = split(s, p, " ")
                last = ""
                for (i = 1; i <= n; i++)
                    if (match(p[i], /^[0-9](\.[0-9])?b?/)) last = substr(p[i], 1, RLENGTH)
                if (last != "") print last
            }
        '
}

# vdrc_level_line <element>: print the first "level:" line of the element's
# pad templates as gst-inspect shows it, nothing when there is none.
vdrc_level_line() {
    gstreamer_run_bounded "${GST_PROBE_TIMEOUT:-60}" TERM "$GSTINSPECT" "$1" 2>/dev/null |
        awk '/^[ \t]*level: / { print; exit }'
}

# vdrc_h264_fps <level> <sizes> <fps>: print the highest frame rate, at most
# <fps>, at which every size fits H.264 <level>: macroblocks per frame within
# MaxFS and macroblocks per second within MaxMBPS (ITU-T H.264 Table A-1).
# Prints <fps> for an unknown level and nothing when a size is larger than
# the level's MaxFS at any rate.
vdrc_h264_fps() {
    # shellcheck disable=SC2086 # One size per line.
    printf '%s\n' $2 | awk -v lvl="$1" -v fps="$3" '
        BEGIN {
            split("1 1b 1.1 1.2 1.3 2 2.1 2.2 3 3.1 3.2 4 4.1 4.2 5 5.1 5.2 6 6.1 6.2", L, " ")
            split("1485 1485 3000 6000 11880 11880 19800 20250 40500 108000 216000 245760 245760 522240 589824 983040 2073600 4177920 8355840 16711680", R, " ")
            split("99 99 396 396 396 396 792 1620 1620 3600 5120 8192 8192 8704 22080 36864 36864 139264 139264 139264", F, " ")
            for (i = 1; i <= 20; i++) if (L[i] == lvl) { mbps = R[i]; mfs = F[i] }
            best = fps + 0
        }
        NF {
            split($1, d, "x")
            mbs = int((d[1] + 15) / 16) * int((d[2] + 15) / 16)
            if (mbps == "") next
            if (mbs > mfs + 0) { best = 0; exit }
            r = int(mbps / mbs)
            if (r < best) best = r
        }
        END { if (best > 0) print best }
    '
}

# vdrc_stream_caps <decode-log>: print the parser output caps of a decode log
# as "<WxH> profile=<p> level=<l>" lines, one per distinct value.
vdrc_stream_caps() {
    grep -a 'parse0\.GstPad:src: caps = ' "$1" 2>/dev/null | awk '
        {
            o = ""
            if (match($0, /width=\(int\)[0-9]+/)) o = substr($0, RSTART + 11, RLENGTH - 11)
            if (match($0, /height=\(int\)[0-9]+/)) o = o "x" substr($0, RSTART + 12, RLENGTH - 12)
            if (match($0, /profile=\(string\)[^,]+/)) o = o " profile=" substr($0, RSTART + 16, RLENGTH - 16)
            if (match($0, /level=\(string\)[^,]+/)) o = o " level=" substr($0, RSTART + 14, RLENGTH - 14)
            if (o != "" && !seen[o]++) print o
        }
    '
}

# vdrc_encode_segment <codec> <encoder> <width> <height> <frames> <out> <secs>
# [fps]: encode one videotestsrc segment (default 30 fps) to an Annex-B file.
# Returns the status of the bounded gst-launch run.
vdrc_encode_segment() {
    ves_codec="$1"
    ves_enc="$2"
    ves_fmt=NV12
    case "$ves_enc" in
        x264enc) ves_enc="x264enc tune=zerolatency speed-preset=ultrafast bframes=0 key-int-max=$5"; ves_fmt=I420 ;;
        x265enc) ves_enc="x265enc tune=zerolatency speed-preset=ultrafast key-int-max=$5"; ves_fmt=I420 ;;
    esac
    ves_parse="${ves_codec}parse"
    ves_caps="video/x-${ves_codec}"
    ves_pipe="videotestsrc num-buffers=$5 pattern=ball ! video/x-raw,width=$3,height=$4,framerate=${8:-30}/1 ! videoconvert ! video/x-raw,format=$ves_fmt ! $ves_enc ! $ves_parse config-interval=-1 ! $ves_caps,stream-format=byte-stream,alignment=au ! filesink location=$6"
    rm -f "$6"
    log_info "encode ${3}x${4} x$5 with ${2}: $GSTBIN -q $ves_pipe"
    # shellcheck disable=SC2086
    gstreamer_run_bounded "$7" TERM "$GSTBIN" -q $ves_pipe >"$6.log" 2>&1
}

# vdrc_build_stream <h264|h265> <sequence> <frames> <out> <dir> <secs>
# Build the DRC elementary stream of a sequence. Returns 0 on success, 3 when
# the stream cannot be built on this target (no encoder, an encoder that
# refuses a size, or a size beyond the decoder's highest H.264 level;
# VDRC_REASON says which) and 1 for an encoder that hung or a harness error.
# The result is reused when the file already exists. H.264 segments are
# encoded at the highest rate, at most 30 fps, that the highest level listed by
# the decoder VDRC_DEC carries: an encoder that derives the level from size
# and rate (msm_vidc_adjust_h264_level) signals 4096x2160 at 30 fps as level
# 5.2, which a level 5.1 decoder rightly refuses.
vdrc_build_stream() {
    vbs_codec="$1"
    vbs_seq="$2"
    vbs_frames="$3"
    vbs_out="$4"
    vbs_dir="$5"
    vbs_secs="$6"
    if [ -s "$vbs_out" ]; then
        return 0
    fi
    vbs_sizes=$(vdrc_sequence_sizes "$vbs_seq") || {
        VDRC_REASON="unknown sequence $vbs_seq"
        return 1
    }
    if ! vdrc_pick_encoder "$vbs_codec"; then
        VDRC_REASON="no $vbs_codec encoder (v4l2 or software) to build the stream"
        return 3
    fi
    if ! vdrc_sizes_fit "$(vdrc_size_limit "$VDRC_ENC")" "$vbs_sizes" "$VDRC_ENC"; then
        return 3
    fi
    vbs_fps=30
    if [ "$vbs_codec" = h264 ] && [ -n "${VDRC_DEC:-}" ]; then
        vbs_lvl=$(vdrc_max_level "$VDRC_DEC")
        if [ -n "$vbs_lvl" ]; then
            vbs_fps=$(vdrc_h264_fps "$vbs_lvl" "$vbs_sizes" 30)
            if [ -z "$vbs_fps" ]; then
                VDRC_REASON="a segment of $vbs_sizes is larger than H.264 level $vbs_lvl allows, the highest level $VDRC_DEC lists"
                return 3
            fi
            if [ "$vbs_fps" -lt 30 ]; then
                log_info "H.264 level: $VDRC_DEC lists levels up to $vbs_lvl; $vbs_sizes at 30 fps need a higher level, so the segments are encoded at $vbs_fps fps"
            fi
        else
            log_info "H.264 level: no level read from the $VDRC_DEC pad templates ($(vdrc_level_line "$VDRC_DEC" | sed 's/^[[:space:]]*//' | cut -c 1-200)); the segments are encoded at 30 fps"
        fi
    fi
    mkdir -p "$vbs_dir" || return 1
    vbs_tmp="$vbs_out.part"
    : >"$vbs_tmp" || return 1
    vbs_i=0
    for vbs_s in $vbs_sizes; do
        vbs_i=$((vbs_i + 1))
        vbs_seg="$vbs_dir/seg_${vbs_codec}_${vbs_seq}_$vbs_i.bin"
        vbs_mark=$(kernel_log_mark 2>/dev/null) || vbs_mark=""
        vdrc_encode_segment "$vbs_codec" "$VDRC_ENC" "${vbs_s%x*}" "${vbs_s#*x}" "$vbs_frames" "$vbs_seg" "$vbs_secs" "$vbs_fps"
        vbs_rc=$?
        if [ "$vbs_rc" = "${GST_RC_TIMEDOUT:-124}" ]; then
            VDRC_REASON="$VDRC_ENC did not finish a $vbs_frames frame ${vbs_s} encode within ${vbs_secs}s (rc=$vbs_rc): the encoder hung (see $vbs_seg.log)"
            log_info "tail of $vbs_seg.log:"
            tail -n 5 "$vbs_seg.log" 2>/dev/null | cut -c 1-300
            vdrc_codec_evidence "$vbs_mark" "$vbs_seg.kernel.log"
            rm -f "$vbs_tmp"
            return 1
        fi
        if [ "$vbs_rc" -ne 0 ] || [ ! -s "$vbs_seg" ]; then
            VDRC_REASON="$VDRC_ENC cannot produce ${vbs_s} (rc=$vbs_rc, see $vbs_seg.log)"
            tail -n 5 "$vbs_seg.log" 2>/dev/null
            rm -f "$vbs_tmp"
            return 3
        fi
        cat "$vbs_seg" >>"$vbs_tmp" || return 1
        rm -f "$vbs_seg"
    done
    mv "$vbs_tmp" "$vbs_out" || return 1
    log_info "stream $vbs_out: $(wc -c <"$vbs_out") bytes, sizes: $vbs_sizes, $vbs_frames frames each at $vbs_fps fps"
    return 0
}

# vdrc_stream_file <dir> <codec> <sequence> <frames>: print the stream path.
vdrc_stream_file() {
    printf '%s\n' "$1/${2}_${3}_${4}.bin"
}

# vdrc_prepare_stream <codec> <sequence> <frames> <dir> <secs>: check the
# sequence against the size limit of the decoder VDRC_DEC and build (or reuse)
# its stream, path in VDRC_FILE. Returns as vdrc_build_stream.
vdrc_prepare_stream() {
    vps_sizes=$(vdrc_sequence_sizes "$2") || {
        VDRC_REASON="unknown sequence $2"
        return 1
    }
    if ! vdrc_sizes_fit "$(vdrc_size_limit "$VDRC_DEC")" "$vps_sizes"; then
        return 3
    fi
    VDRC_FILE=$(vdrc_stream_file "$4" "$1" "$2" "$3")
    vdrc_build_stream "$1" "$2" "$3" "$VDRC_FILE" "$4" "$5"
}

# vdrc_pick_sequence <codec> <sequence> <fallback|""> <frames> <dir> <secs>
# Prepare the stream of <sequence>; when this target cannot carry it (return 3
# of vdrc_prepare_stream) and a fallback is given, log why and prepare the
# fallback instead. The suites pass a fallback only for their default
# sequence, never for one the user chose. Sets VDRC_SEQ and VDRC_FILE and
# returns as vdrc_prepare_stream.
vdrc_pick_sequence() {
    VDRC_SEQ="$2"
    vdrc_prepare_stream "$1" "$2" "$4" "$5" "$6"
    vpq_rc=$?
    if [ "$vpq_rc" -ne 3 ] || [ -z "$3" ]; then
        return "$vpq_rc"
    fi
    log_info "default sequence $2 does not fit this target ($VDRC_REASON); using $3 ($(vdrc_sequence_sizes "$3"))"
    VDRC_SEQ="$3"
    vdrc_prepare_stream "$1" "$3" "$4" "$5" "$6"
}

# vdrc_front <codec> <file> [fps]: print the source and parser part of the
# decode pipeline. A fps value gives the raw stream a frame rate so that
# sync=true paces it.
vdrc_front() {
    vf_codec="$1"
    vf_file="$2"
    vf_fps="${3:-}"
    case "$vf_codec" in
        h264|h265)
            if [ -n "$vf_fps" ]; then
                printf '%s\n' "filesrc location=$vf_file ! video/x-$vf_codec,stream-format=byte-stream,alignment=au,framerate=$vf_fps/1 ! ${vf_codec}parse"
            else
                printf '%s\n' "filesrc location=$vf_file ! ${vf_codec}parse"
            fi
            ;;
        vp9)
            case "$vf_file" in
                *.ivf) printf '%s\n' "filesrc location=$vf_file ! ivfparse" ;;
                *)
                    if has_element vp9parse; then
                        printf '%s\n' "filesrc location=$vf_file ! matroskademux ! vp9parse"
                    else
                        printf '%s\n' "filesrc location=$vf_file ! matroskademux"
                    fi
                    ;;
            esac
            ;;
        *) return 1 ;;
    esac
}

# vdrc_run_decode <front> <decoder> <decoder-args> <sink> <sync> <log> <secs>
# Run one decode pipeline, console log in <log>. Returns the gst-launch status
# (GST_RC_TIMEDOUT when the bound stopped it). The sink runs with qos=false:
# fakevideosink enables QoS, and GstVideoDecoder then drops frames that are
# late (the renegotiation at a size change makes them late), so the frame
# counts would measure pipeline QoS instead of the decoder.
vdrc_run_decode() {
    vrd_pipe="$1 ! $2 $3 ! identity name=cnt silent=false ${VDRC_IDENT_ARGS:-} ! $4 sync=$5 qos=false"
    log_info "decode: $GSTBIN -e -v $vrd_pipe"
    # shellcheck disable=SC2086
    gstreamer_run_bounded "$7" TERM "$GSTBIN" -e -v $vrd_pipe >"$6" 2>&1
}

# vdrc_elapsed_ms <log>: print the "Execution ended after" time in ms, 0 when
# the line is missing.
vdrc_elapsed_ms() {
    grep -o 'Execution ended after [0-9:.]*' "$1" 2>/dev/null | tail -n 1 |
        awk '{
            n = split($4, p, ":")
            s = 0
            for (i = 1; i <= n; i++) s = s * 60 + p[i]
            printf "%d\n", s * 1000
        }' | awk 'NF { print; f = 1 } END { if (!f) print 0 }'
}

# vdrc_table <log>: print "<WxH> <frames>" for every size change, in order, of
# the identity element, counting the frames it saw at each size.
vdrc_table() {
    awk '
        /GstIdentity:cnt\.GstPad:sink: caps = / {
            w = ""; h = ""
            if (match($0, /width=\(int\)[0-9]+/)) w = substr($0, RSTART + 11, RLENGTH - 11)
            if (match($0, /height=\(int\)[0-9]+/)) h = substr($0, RSTART + 12, RLENGTH - 12)
            if (w == "" || h == "") next
            key = w "x" h
            if (key != cur) {
                if (cur != "") print cur, n
                cur = key
                n = 0
            }
            next
        }
        /GstIdentity:cnt: (last-message = )?chain/ { n++ }
        END { if (cur != "") print cur, n }
    ' "$1"
}

# vdrc_pts_gaps <log>: print one line per timestamp gap of the identity
# element, "<WxH> after pts=<t> next pts=<t> missing=<n>", where a gap is a
# step of more than 1.5 frame durations between consecutive frames (the parser
# stamps the segments as one stream, so a gap at a size change counts toward
# the new size). A first frame later than pts 0 (the built streams start at 0)
# prints "<WxH> first pts=<t> missing=<n> before it". Also prints
# "discont buffers=<n>" (buffers flagged DISCONT, as after a dropped frame).
vdrc_pts_gaps() {
    awk '
        function ns(t,    p) {
            if (split(t, p, ":") != 3) return -1
            return ((p[1] * 60 + p[2]) * 60 + p[3]) * 1000000000
        }
        BEGIN { prev = -1 }
        /GstIdentity:cnt\.GstPad:sink: caps = / {
            w = ""; h = ""
            if (match($0, /width=\(int\)[0-9]+/)) w = substr($0, RSTART + 11, RLENGTH - 11)
            if (match($0, /height=\(int\)[0-9]+/)) h = substr($0, RSTART + 12, RLENGTH - 12)
            if (w != "" && h != "") cur = w "x" h
            next
        }
        /GstIdentity:cnt: (last-message = )?chain/ {
            if ($0 ~ /flags: [0-9a-f]+ [^,]*discont/) disc++
            if (!match($0, /pts: [0-9]+:[0-9]+:[0-9.]+/)) next
            pt = substr($0, RSTART + 5, RLENGTH - 5)
            t = ns(pt)
            d = 0
            if (match($0, /duration: [0-9]+:[0-9]+:[0-9.]+/)) d = ns(substr($0, RSTART + 10, RLENGTH - 10))
            if (prev < 0 && d > 0 && t > 0.5 * d)
                printf "%s first pts=%s missing=%d before it\n", cur, pt, int(t / d + 0.5)
            if (prev >= 0 && d > 0 && t - prev > 1.5 * d)
                printf "%s after pts=%s next pts=%s missing=%d\n", cur, prevs, pt, int((t - prev) / d + 0.5) - 1
            prev = t; prevs = pt
        }
        END { printf "discont buffers=%d\n", disc + 0 }
    ' "$1"
}

# vdrc_analyze <log> <rc> <expected-sizes|""> <frames> [<reference-table-file>]
# Judge one decode. Sets VDRC_TABLE and VDRC_MSG, returns 0 for PASS.
# With expected sizes: the size changes must equal them in order and every
# segment must decode exactly <frames> frames. Without (a clip of unknown
# content): at least two sizes, frames after each change, and equality with the
# reference table of a software decode when one is given.
vdrc_analyze() {
    va_log="$1"
    va_rc="$2"
    va_expect="$3"
    va_frames="$4"
    va_ref="${5:-}"
    VDRC_TABLE=$(vdrc_table "$va_log")
    VDRC_ELAPSED_MS=$(vdrc_elapsed_ms "$va_log")
    log_info "caps/frames table (size frames), rc=$va_rc:"
    printf '%s\n' "$VDRC_TABLE" | sed 's/^/    /'
    if [ "$va_rc" = "${GST_RC_TIMEDOUT:-124}" ]; then
        VDRC_MSG="decode timed out (rc=$va_rc)"
        return 1
    fi
    va_err=$(grep -E '(^|[^A-Za-z])ERROR[: ]|not-negotiated|Internal data stream error' "$va_log" | head -n 3)
    if [ -n "$va_err" ]; then
        printf '%s\n' "$va_err"
        VDRC_MSG="pipeline error: $(printf '%s' "$va_err" | head -n 1)"
        return 1
    fi
    if [ "$va_rc" -ne 0 ]; then
        VDRC_MSG="gst-launch exited with $va_rc"
        return 1
    fi
    if ! grep -q 'Got EOS' "$va_log"; then
        VDRC_MSG="no EOS reached"
        return 1
    fi
    va_got=$(printf '%s\n' "$VDRC_TABLE" | awk 'NF { printf "%s%s", (c++ ? " " : ""), $1 }')
    va_total=$(printf '%s\n' "$VDRC_TABLE" | awk 'NF { t += $2 } END { print t + 0 }')
    va_zero=$(printf '%s\n' "$VDRC_TABLE" | awk 'NF && $2 == 0 { printf "%s ", $1 }')
    if [ -z "$va_got" ]; then
        VDRC_MSG="no caps seen on the decoder output"
        return 1
    fi
    if [ -n "$va_zero" ]; then
        VDRC_MSG="no frames after the change to ${va_zero%% }"
        return 1
    fi
    if [ -n "$va_expect" ]; then
        if [ "$va_got" != "$va_expect" ]; then
            VDRC_MSG="caps transitions '$va_got' differ from the expected '$va_expect'"
            return 1
        fi
        va_n=$(printf '%s\n' "$va_expect" | wc -w)
        va_bad=$(printf '%s\n' "$VDRC_TABLE" | awk -v f="$va_frames" 'NF && $2 != f { printf "%s=%s ", $1, $2 }')
        if [ -n "$va_bad" ]; then
            va_gaps=$(vdrc_pts_gaps "$va_log")
            log_info "decoder output timestamp gaps (sink qos=false):"
            printf '%s\n' "$va_gaps" | sed 's/^/    /'
            va_gap1=$(printf '%s\n' "$va_gaps" | grep -m 1 ' missing=')
            VDRC_MSG="frames per segment differ from $va_frames: ${va_bad}(${va_gap1:-no timestamp gap, frames missing at the end of the stream})"
            return 1
        fi
        if [ "$va_total" -ne $((va_n * va_frames)) ]; then
            VDRC_MSG="total frames $va_total, expected $((va_n * va_frames))"
            return 1
        fi
    else
        va_cnt=$(printf '%s\n' "$va_got" | wc -w)
        if [ "$va_cnt" -lt 2 ]; then
            VDRC_MSG="clip shows no resolution change (sizes: $va_got)"
            return 1
        fi
        if [ -n "$va_ref" ] && [ -s "$va_ref" ] && [ "$VDRC_TABLE" != "$(cat "$va_ref")" ]; then
            VDRC_MSG="hardware table differs from the software decode"
            printf 'reference:\n'
            sed 's/^/    /' "$va_ref"
            return 1
        fi
    fi
    VDRC_MSG="sizes $va_got, $va_total frames, ${VDRC_ELAPSED_MS}ms"
    return 0
}

# vdrc_find_vp9_clips <path>: print resize clips (webm or ivf) of a directory
# or the file itself, one per line.
vdrc_find_vp9_clips() {
    [ -n "$1" ] || return 0
    if [ -f "$1" ]; then
        case "$1" in *.webm|*.ivf) printf '%s\n' "$1" ;; esac
        return 0
    fi
    [ -d "$1" ] || return 0
    find "$1" -type f \( -name '*resiz*.webm' -o -name '*resiz*.ivf' -o -name '*drc*.webm' -o -name '*drc*.ivf' \) 2>/dev/null | sort
}

# vdrc_load_start <workers>: start CPU load workers, pids in VDRC_LOAD_PIDS.
vdrc_load_start() {
    VDRC_LOAD_PIDS=""
    vls_i=0
    while [ "$vls_i" -lt "$1" ]; do
        ( while :; do :; done ) &
        VDRC_LOAD_PIDS="$VDRC_LOAD_PIDS $!"
        vls_i=$((vls_i + 1))
    done
}

# vdrc_load_stop: stop the workers; already gone counts as clean.
vdrc_load_stop() {
    for vlp_p in ${VDRC_LOAD_PIDS:-}; do
        kill "$vlp_p" 2>/dev/null || true
        wait "$vlp_p" 2>/dev/null || true
    done
    VDRC_LOAD_PIDS=""
}

# vdrc_case <codec> <sequence> <frames> <dir> <sync> <fps> <secs> <stack>
# Build (or reuse) the stream of a sequence, decode it and judge it. Sets
# VDRC_STATUS to PASS, FAIL or SKIP and VDRC_MSG.
vdrc_case() {
    vc_codec="$1"
    vc_seq="$2"
    vc_frames="$3"
    vc_dir="$4"
    vc_sync="$5"
    vc_fps="$6"
    vc_secs="$7"
    vc_stack="$8"
    VDRC_STATUS=FAIL
    vdrc_codec_ready "$vc_codec"
    vc_rc=$?
    if [ "$vc_rc" -ne 0 ]; then
        VDRC_MSG="$VDRC_REASON"
        if [ "$vc_rc" -eq 1 ]; then VDRC_STATUS=SKIP; fi
        return 1
    fi
    vc_sizes=$(vdrc_sequence_sizes "$vc_seq") || { VDRC_MSG="unknown sequence $vc_seq"; return 1; }
    vdrc_prepare_stream "$vc_codec" "$vc_seq" "$vc_frames" "$vc_dir" "$vc_secs"
    vc_rc=$?
    if [ "$vc_rc" -eq 3 ]; then
        VDRC_STATUS=SKIP
        VDRC_MSG="$VDRC_REASON"
        return 1
    elif [ "$vc_rc" -ne 0 ]; then
        VDRC_MSG="cannot build the stream: $VDRC_REASON"
        return 1
    fi
    vc_file="$VDRC_FILE"
    vc_front=$(vdrc_front "$vc_codec" "$vc_file" "$vc_fps")
    vc_log="$vc_dir/decode_${vc_codec}_${vc_seq}.log"
    vdrc_run_decode "$vc_front" "$VDRC_DEC" "$(gstreamer_v4l2_decoder_args "$vc_stack")" "$(vdrc_sink_element)" "$vc_sync" "$vc_log" "$vc_secs"
    vc_rc=$?
    if vdrc_analyze "$vc_log" "$vc_rc" "$vc_sizes" "$vc_frames"; then
        VDRC_STATUS=PASS
        return 0
    fi
    VDRC_STATUS=FAIL
    log_info "tail of $vc_log:"
    tail -n 15 "$vc_log" | cut -c 1-300
    vc_caps=$(vdrc_stream_caps "$vc_log")
    if [ -n "$vc_caps" ]; then
        log_info "parser output caps; $VDRC_DEC lists levels up to $(vdrc_max_level "$VDRC_DEC" | awk 'NF { print; f = 1 } END { if (!f) print "(none listed)" }'):"
        printf '%s\n' "$vc_caps" | sed 's/^/    /'
        log_info "$VDRC_DEC pad template: $(vdrc_level_line "$VDRC_DEC" | sed 's/^[[:space:]]*//' | cut -c 1-300)"
    fi
    return 1
}

# vdrc_pick_codec <comma-list>: print the first H.264/HEVC codec of the list
# that has a decoder (and encoder) here. Returns 1 when none has, and 2 when a
# codec is present but unusable (its reason goes to stderr; run in a subshell,
# VDRC_REASON does not reach the caller).
vdrc_pick_codec() {
    vpc_rc=1
    for vpc_c in $(printf '%s' "$1" | tr ',' ' '); do
        vdrc_codec_valid "$vpc_c" || continue
        [ "$vpc_c" != vp9 ] || continue
        vdrc_codec_ready "$vpc_c"
        vpc_r=$?
        if [ "$vpc_r" -eq 0 ]; then
            printf '%s\n' "$vpc_c"
            return 0
        fi
        if [ "$vpc_r" -eq 2 ]; then
            log_warn "$VDRC_REASON" >&2
            vpc_rc=2
        fi
    done
    return "$vpc_rc"
}

# vdrc_kernel_begin: open the measurement window of the test. Call before the
# first encode or decode: it settles the wall clock, then marks the kernel log
# so boot-time and unrelated messages stay outside the window.
vdrc_kernel_begin() {
    # Settle the wall clock once before the first measurement: boards without an
    # RTC step from 1970 at NTP sync. Durations use the monotonic clock.
    ensure_reasonable_clock || true
    wait_for_time_sync || true
    VDRC_KMARK=$(kernel_log_mark 2>/dev/null) || VDRC_KMARK=""
}

# vdrc_kernel_scan <evidence-dir>: gate on codec driver faults logged since
# vdrc_kernel_begin. Only fault blocks attributed to the iris/venus/vidc
# modules and their fatal firmware or HFI error lines count; a v4l2 message
# of another device or an encoder refusal that the suite turns into a SKIP
# does not. Records PASS, FAIL (with the attributed lines on the console) or
# SKIP when the log cannot be read. The downstream msm_vidc driver (overlay
# image) reports a firmware watchdog or system error and the forced core
# deinit that follows in its own words, which the generic fault words miss.
vdrc_kernel_scan() {
    vks_re='(iris|venus|vidc)[^ ]*[: ].*(fatal|sys[_ ]?error|timed? ?out|firmware.*(fail|crash)|hfi.*(error|fail))|msm_vidc: .*(received watchdog interrupt|CPU WD error received|system error received|force deinit core)'
    if [ -z "${VDRC_KMARK:-}" ]; then
        test_result_record SKIP "kernel log window unavailable (dmesg unreadable at start)"
        return 0
    fi
    kernel_log_window_faults "$VDRC_KMARK" "$1/kernel-window.log" 'iris|venus|vidc' "$vks_re"
    vks_rc=$?
    case "$vks_rc" in
        0)
            log_info "codec driver faults since the test started (first 20 lines of $1/kernel-window.log.faults):"
            head -n 20 "$1/kernel-window.log.faults"
            test_result_record FAIL "kernel log reports codec driver faults during the run (see $1/kernel-window.log.faults)"
            ;;
        1) test_result_record PASS "no codec driver faults in the kernel log window ($(wc -l <"$1/kernel-window.log") lines)" ;;
        *) test_result_record SKIP "kernel log not readable for the test window" ;;
    esac
    return 0
}

# vdrc_now_cs: print the uptime in centiseconds (a clock for overlap checks).
vdrc_now_cs() {
    awk '{ printf "%d\n", $1 * 100 }' /proc/uptime
}

# vdrc_overlap <file>...: each file holds "<start-cs> <end-cs>" of one session.
# Print the common interval "<start> <end> <length-cs>" and return 0 when all
# sessions were running at one instant (latest start before earliest end),
# else print the intervals' bounds and return 1. Returns 2 for a missing or
# malformed file.
vdrc_overlap() {
    for vo_f in "$@"; do
        [ -r "$vo_f" ] || return 2
    done
    cat "$@" | awk '
        NF == 2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
            n++
            if (n == 1 || $1 > ls) ls = $1
            if (n == 1 || $2 < ee) ee = $2
        }
        END {
            if (n != ARGV_N) exit 2
            printf "%d %d %d\n", ls, ee, ee - ls
            exit (ls < ee) ? 0 : 1
        }' ARGV_N="$#" -
}

# vdrc_core_max_fps <WxH>: print the highest frame rate the codec core reports
# for one <WxH> stream, nothing when no codec node reports one. The iris
# driver answers VIDIOC_ENUM_FRAMEINTERVALS on its encoder node with
# max_core_mbps / macroblocks-per-frame (iris_vidc.c iris_enum_frameintervals),
# and msm_vidc with MAX_MBPS / macroblocks-per-frame capped at its frame-rate
# limit (msm_vidc.c msm_vidc_enum_frameintervals). Decode and encode sessions
# share that core budget (iris_check_core_mbps), so the rate over the session
# frame rate is the number of <WxH> sessions the core admits. Both drivers
# take the raw NV12 format there (msm_vidc only the raw one). venus reports
# its firmware frame-rate cap instead of a load budget, so its nodes and any
# other driver's are not asked. Each query is logged on stderr.
vdrc_core_max_fps() {
    command -v v4l2-ctl >/dev/null 2>&1 || {
        log_info "capacity: v4l2-ctl not on the image, the core frame rate at $1 is not readable" >&2
        return 0
    }
    vcm_best=""
    for vcm_sys in /sys/class/video4linux/video*; do
        [ -e "$vcm_sys" ] || continue
        vcm_node="/dev/${vcm_sys##*/}"
        [ -c "$vcm_node" ] || continue
        vcm_drv=$(readlink -f "$vcm_sys/device/driver" 2>/dev/null) || continue
        vcm_owner=${vcm_drv##*/}
        if [ -L "$vcm_drv/module" ]; then
            vcm_mod=$(readlink -f "$vcm_drv/module") && vcm_owner="$vcm_owner/${vcm_mod##*/}"
        fi
        case "$vcm_owner" in
            *iris*|*msm_vidc*|*msm-vidc*) ;;
            *) continue ;;
        esac
        vcm_out=$(gstreamer_run_bounded 10 TERM v4l2-ctl -d "$vcm_node" \
            "--list-frameintervals=width=${1%x*},height=${1#*x},pixelformat=NV12" 2>&1)
        vcm_fps=$(printf '%s\n' "$vcm_out" | awk '
            /Interval:/ {
                s = $0
                while (match(s, /[0-9]+(\.[0-9]+)?(-[0-9]+(\.[0-9]+)?)? fps/)) {
                    t = substr(s, RSTART, RLENGTH)
                    sub(/ fps/, "", t)
                    n = split(t, p, "-")
                    for (i = 1; i <= n; i++) if (p[i] + 0 > m) m = p[i] + 0
                    s = substr(s, RSTART + RLENGTH)
                }
            }
            END { if (m > 0) printf "%d\n", m }')
        if [ -z "$vcm_fps" ]; then
            log_info "capacity: $vcm_node ($vcm_owner) gives no frame interval at $1: $(printf '%s' "$vcm_out" | tr '\n' ' ' | cut -c 1-160)" >&2
            continue
        fi
        log_info "capacity: v4l2-ctl -d $vcm_node --list-frameintervals=width=${1%x*},height=${1#*x},pixelformat=NV12 ($vcm_owner) -> $vcm_fps fps" >&2
        if [ -z "$vcm_best" ] || [ "$vcm_fps" -gt "$vcm_best" ]; then
            vcm_best=$vcm_fps
        fi
    done
    [ -n "$vcm_best" ] && printf '%s\n' "$vcm_best"
    return 0
}

# vdrc_largest_size <sizes>: print the size with the most pixels.
vdrc_largest_size() {
    printf '%s\n' "$@" | tr ' ' '\n' | awk -F x '
        NF == 2 && $1 * $2 > best { best = $1 * $2; s = $0 }
        END { if (s != "") print s }'
}
