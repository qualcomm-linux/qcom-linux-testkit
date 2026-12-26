#!/bin/sh
# shellcheck disable=SC2034 # VDM_* results are read by the suites that source this library
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# lib_video_decode_matrix.sh: row, pipeline and log helpers of the V4L2
# hardware decode playback matrix (Video_Decode_Playback_Matrix). Needs
# functestlib.sh and lib_gstreamer.sh to be sourced first. POSIX only.
#
# A matrix row is one line of seven or more '|' separated fields:
#   id|codec|WxH|fps|frames|profile|container|audio|bitrate|file
# codec: h264|h265|vp9; fps: integer, decimal (23.976) or N/D; profile: a
# parser caps profile or '-'; container: mp4|mkv|webm; audio: 0|1;
# bitrate: bits per second or '-'; file: empty for a row generated with the
# V4L2 encoder, else the path of a lab clip.

# vdm_fps_frac <fps>: print "<num> <den>" for the frame rate. The broadcast
# rates 23.976, 29.97, 59.94 and 119.88 map to the exact NTSC fractions.
vdm_fps_frac() {
  case "$1" in
    */*)
      vdm_n=${1%%/*}
      vdm_d=${1##*/}
      ;;
    23.976|23.97|23.98) vdm_n=24000; vdm_d=1001 ;;
    29.97) vdm_n=30000; vdm_d=1001 ;;
    47.952) vdm_n=48000; vdm_d=1001 ;;
    59.94) vdm_n=60000; vdm_d=1001 ;;
    119.88) vdm_n=120000; vdm_d=1001 ;;
    239.76) vdm_n=240000; vdm_d=1001 ;;
    *.*)
      vdm_n=$(printf '%s' "$1" | awk '{printf "%d", ($1 * 1000) + 0.5}')
      vdm_d=1000
      ;;
    *)
      vdm_n=$1
      vdm_d=1
      ;;
  esac
  case "$vdm_n$vdm_d" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$vdm_n" -gt 0 ] && [ "$vdm_d" -gt 0 ] || return 1
  printf '%s %s\n' "$vdm_n" "$vdm_d"
}

# vdm_fps_milli <fps>: frame rate in milli-frames per second (30 -> 30000).
vdm_fps_milli() {
  vdm_fm=$(vdm_fps_frac "$1") || return 1
  # shellcheck disable=SC2086
  set -- $vdm_fm
  printf '%s\n' $(($1 * 1000 / $2))
}

# vdm_parser_for_codec <codec>
vdm_parser_for_codec() {
  case "$1" in
    h264) printf '%s\n' h264parse ;;
    h265|hevc) printf '%s\n' h265parse ;;
    vp9) printf '%s\n' vp9parse ;;
    *) return 1 ;;
  esac
}

# vdm_demux_for_container <container-or-file>
vdm_demux_for_container() {
  case "$1" in
    mp4|m4v|mov|*.mp4|*.m4v|*.mov) printf '%s\n' qtdemux ;;
    mkv|webm|*.mkv|*.webm) printf '%s\n' matroskademux ;;
    *) return 1 ;;
  esac
}

# vdm_container_of_file <file>: print mp4 or mkv or webm from the extension.
vdm_container_of_file() {
  case "$1" in
    *.mp4|*.m4v|*.mov) printf '%s\n' mp4 ;;
    *.mkv) printf '%s\n' mkv ;;
    *.webm) printf '%s\n' webm ;;
    *) return 1 ;;
  esac
}

# vdm_decoder_name <codec>: the V4L2 decoder element the row must select.
vdm_decoder_name() {
  case "$1" in
    h264) printf '%s\n' v4l2h264dec ;;
    h265|hevc) printf '%s\n' v4l2h265dec ;;
    vp9) printf '%s\n' v4l2vp9dec ;;
    *) return 1 ;;
  esac
}

# vdm_build_playback <file> <decoder> <parser> <demux> <dec-args> <audio 0|1> <sync true|false> <sink>
# Print the gst-launch pipeline: demux, parse and force the V4L2 decoder, count
# every decoded buffer with identity and publish render/drop statistics through
# fpsdisplaysink (or a plain sink named <sink>). Audio, when the clip has any,
# goes to fakesink without decoding.
vdm_build_playback() {
  vdm_pipe="filesrc location=$1 ! $4 name=d d.video_0 ! queue ! "
  if [ -n "$3" ]; then
    vdm_pipe="${vdm_pipe}$3 ! "
  fi
  vdm_pipe="${vdm_pipe}$2"
  if [ -n "$5" ]; then
    vdm_pipe="${vdm_pipe} $5"
  fi
  vdm_pipe="${vdm_pipe} ! identity silent=false ! "
  case "$8" in
    fpsdisplaysink)
      vdm_pipe="${vdm_pipe}fpsdisplaysink text-overlay=false fps-update-interval=100 video-sink=fakevideosink sync=$7"
      ;;
    *)
      vdm_pipe="${vdm_pipe}$8 sync=$7"
      ;;
  esac
  if [ "$6" = "1" ]; then
    vdm_pipe="${vdm_pipe} d.audio_0 ! queue ! fakesink sync=$7"
  fi
  printf '%s\n' "$vdm_pipe"
}

# vdm_build_encode <codec> <w> <h> <fps-num> <fps-den> <frames> <bitrate> <container> <aac-encoder|-> <out> <stack>
# Print the pipeline that generates one matrix clip with the V4L2 encoder.
vdm_build_encode() {
  vdm_enc=""
  vdm_parser=$(vdm_parser_for_codec "$1") || return 1
  case "$1" in
    h264) vdm_enc=v4l2h264enc ;;
    h265|hevc) vdm_enc=v4l2h265enc ;;
    *) return 1 ;;
  esac
  case "$8" in
    mp4) vdm_mux=mp4mux ;;
    mkv) vdm_mux=matroskamux ;;
    *) return 1 ;;
  esac
  vdm_eparams="extra-controls=\"controls,video_bitrate=$7\""
  if [ "${11}" = "downstream" ]; then
    vdm_eparams="$vdm_eparams capture-io-mode=4 output-io-mode=4"
  fi
  vdm_pipe="videotestsrc num-buffers=$6 pattern=smpte ! video/x-raw,width=$2,height=$3,format=NV12,framerate=$4/$5 ! $vdm_enc $vdm_eparams ! $vdm_parser ! $vdm_mux name=m ! filesink location=${10}"
  if [ "$9" != "-" ]; then
    vdm_abuf=$(( ($6 * $5 * 48000) / ($4 * 1024) + 1 ))
    vdm_pipe="${vdm_pipe} audiotestsrc num-buffers=$vdm_abuf samplesperbuffer=1024 ! audioconvert ! audioresample ! audio/x-raw,rate=48000,channels=2 ! $9 ! aacparse ! m."
  fi
  printf '%s\n' "$vdm_pipe"
}

# vdm_log_frames <log>: number of buffers that left the decoder (identity).
vdm_log_frames() {
  grep -c 'last-message = chain' "$1" 2>/dev/null || true
}

# vdm_log_caps_field <log> <element-regex> <field>: value of a caps field
# (width, height, profile, level) on the first src pad line of the element.
vdm_log_caps_field() {
  grep -E "$2[0-9]*\\.GstPad:src: caps = " "$1" 2>/dev/null | head -n 1 |
    sed -n "s/.*[ ,]$3=([a-z]*)\\([^,;]*\\).*/\\1/p" | head -n 1
}

# vdm_log_dropped <log>: last "dropped" value published by fpsdisplaysink,
# empty when no statistic line exists.
vdm_log_dropped() {
  grep -E 'rendered: *[0-9]+, *dropped: *[0-9]+' "$1" 2>/dev/null | tail -n 1 |
    sed -n 's/.*dropped: *\([0-9][0-9]*\).*/\1/p'
}

# vdm_log_rendered <log>: last "rendered" value, empty when absent.
vdm_log_rendered() {
  grep -E 'rendered: *[0-9]+, *dropped: *[0-9]+' "$1" 2>/dev/null | tail -n 1 |
    sed -n 's/.*rendered: *\([0-9][0-9]*\).*/\1/p'
}

# vdm_log_sw_decoder <log>: print the software decoder instances named in the
# log. The ":<name><n>" form keeps v4l2vp9dec from matching vp9dec.
vdm_log_sw_decoder() {
  grep -oE ':(avdec_[a-z0-9_]+|openh264dec|libde265dec|vp9dec|vp8dec|dav1ddec|x265dec|ffdec_[a-z0-9_]+)[0-9]+' "$1" 2>/dev/null |
    sort -u | tr '\n' ' '
}

# vdm_log_uses_decoder <log> <decoder>: true when the decoder instance appears.
vdm_log_uses_decoder() {
  grep -Eq ":$2[0-9]+[.: ]" "$1" 2>/dev/null
}

# vdm_log_eos <log>: true when the pipeline reached EOS and ended normally.
vdm_log_eos() {
  grep -Eq 'Got EOS from element|Execution ended after' "$1" 2>/dev/null
}

# vdm_log_late <log>: true when the log reports late or dropped buffers.
vdm_log_late() {
  grep -Eqi 'buffers are being dropped|too late|dropping late' "$1" 2>/dev/null
}

# vdm_decoder_max_width <decoder>: largest width in the element's caps ranges
# below 100000, empty when the element lists no bounded range.
vdm_decoder_max_width() {
  vdm_ins=$(gstreamer_run_bounded "$GST_PROBE_TIMEOUT" TERM "$GSTINSPECT" "$1" 2>/dev/null) || return 1
  printf '%s\n' "$vdm_ins" |
    sed -n 's/.*width: *\[ *[0-9]*, *\([0-9][0-9]*\) *\].*/\1/p' |
    awk '$1 < 100000 && $1 > m {m = $1} END {if (m) print m}'
}

# vdm_manifest_rows <manifest> <dir>: convert a clip manifest
# (file|codec|WxH|fps|frames[|profile[|audio]]) into matrix rows on stdout.
# A relative file is resolved against <dir>. Comment and empty lines are
# ignored; a malformed line is printed to stderr and makes the call fail.
vdm_manifest_rows() {
  vdm_bad=0
  vdm_n=0
  while IFS='|' read -r mf_file mf_codec mf_wh mf_fps mf_frames mf_prof mf_audio mf_rest; do
    vdm_n=$((vdm_n + 1))
    case "$mf_file" in ''|'#'*) continue ;; esac
    [ -n "$mf_prof" ] || mf_prof="-"
    [ -n "$mf_audio" ] || mf_audio=0
    mf_cont=$(vdm_container_of_file "$mf_file") || mf_cont=""
    case "$mf_file" in
      /*) mf_path=$mf_file ;;
      *) mf_path="$2/$mf_file" ;;
    esac
    if [ -z "$mf_cont" ] || [ -z "$mf_codec" ] || [ -n "$mf_rest" ] ||
       ! vdm_fps_frac "$mf_fps" >/dev/null 2>&1; then
      printf 'manifest line %s malformed: %s|%s|%s|%s|%s\n' "$vdm_n" "$mf_file" "$mf_codec" "$mf_wh" "$mf_fps" "$mf_frames" >&2
      vdm_bad=1
      continue
    fi
    case "$mf_wh" in
      [0-9]*x[0-9]*) : ;;
      *) printf 'manifest line %s malformed WxH: %s\n' "$vdm_n" "$mf_wh" >&2; vdm_bad=1; continue ;;
    esac
    case "$mf_frames$mf_audio" in
      ''|*[!0-9]*) printf 'manifest line %s malformed frames/audio: %s %s\n' "$vdm_n" "$mf_frames" "$mf_audio" >&2; vdm_bad=1; continue ;;
    esac
    mf_id=$(basename "$mf_file" | tr -c 'A-Za-z0-9_\n' '_')
    printf '%s|%s|%s|%s|%s|%s|%s|%s|-|%s\n' "$mf_id" "$mf_codec" "$mf_wh" "$mf_fps" "$mf_frames" "$mf_prof" "$mf_cont" "$mf_audio" "$mf_path"
  done <"$1"
  [ "$vdm_bad" -eq 0 ]
}

# vdm_builtin_rows <rowset>: generated rows. smoke is bounded for CI; full adds
# the larger sizes and the high and low frame rates of the matrix.
vdm_builtin_rows() {
  case "$1" in
    none) return 0 ;;
  esac
  cat <<'ROWS'
h264_480p_30_mp4|h264|640x480|30|60|-|mp4|1|-|
h264_720p_2997_mkv|h264|1280x720|29.97|60|-|mkv|1|-|
h264_720x1280_25_mp4|h264|720x1280|25|50|-|mp4|0|-|
h264_1080p_60_mp4|h264|1920x1080|60|120|-|mp4|0|-|
h265_720p_24_mp4|h265|1280x720|24|48|-|mp4|1|-|
h265_1080p_30_mkv|h265|1920x1080|30|60|-|mkv|0|-|
ROWS
  if [ "$1" = "full" ]; then
    cat <<'ROWS'
h264_480p_15_mp4|h264|640x480|15|30|-|mp4|0|-|
h264_1080p_24_mkv|h264|1920x1080|24|48|-|mkv|0|-|
h264_2048x1080_30_mp4|h264|2048x1080|30|60|-|mp4|0|-|
h264_2160p_30_mp4|h264|3840x2160|30|60|-|mp4|0|-|
h264_720p_50_mp4|h264|1280x720|50|100|-|mp4|0|-|
h264_1080p_5994_mp4|h264|1920x1080|59.94|120|-|mp4|0|-|
h264_720p_120_mp4|h264|1280x720|120|240|-|mp4|0|-|
h264_480p_240_mp4|h264|640x480|240|480|-|mp4|0|-|
h265_480p_30_mkv|h265|640x480|30|60|-|mkv|0|-|
h265_2160p_30_mp4|h265|3840x2160|30|60|-|mp4|0|-|
h265_4096x2160_30_mp4|h265|4096x2160|30|60|-|mp4|0|-|
h265_1080p_60_mp4|h265|1920x1080|60|120|-|mp4|0|-|
ROWS
  fi
}

# ---------------------------------------------------------------------------
# Row preparation and playback shared by the matrix, stability and KPI suites.
# ---------------------------------------------------------------------------

# vdm_now_ms: monotonic milliseconds from /proc/uptime.
vdm_now_ms() {
  awk '{printf "%d\n", $1 * 1000}' /proc/uptime
}

# vdm_show_tail <file>: print the last lines of a log to the console.
vdm_show_tail() {
  log_info "---- last lines of $1 ----"
  tail -n 25 "$1" 2>/dev/null | while IFS= read -r vdm_l; do
    log_info "  $vdm_l"
  done
}

# vdm_setup <out-dir> <stack>
# Resolve the video stack, the playback sink and the AAC encoder once. Sets
# VDM_OUT_DIR, VDM_CLIP_DIR, VDM_STACK, VDM_DEC_ARGS, VDM_SINK, VDM_AAC and
# VDM_MARGIN (default 40, seconds added to the stream duration as the bound).
vdm_setup() {
  VDM_OUT_DIR=$1
  VDM_CLIP_DIR="$1/clips"
  VDM_MARGIN="${VDM_MARGIN:-40}"
  mkdir -p "$VDM_CLIP_DIR" || return 1
  VDM_STACK=$2
  if command -v video_ensure_stack >/dev/null 2>&1; then
    vdm_so=$(video_ensure_stack "$2" "" 2>&1)
    case "$vdm_so" in
      *downstream*) VDM_STACK=downstream ;;
      *upstream*) VDM_STACK=upstream ;;
    esac
    log_info "Video stack: requested=$2 detected=$VDM_STACK"
  fi
  VDM_DEC_ARGS=$(gstreamer_v4l2_decoder_args "$VDM_STACK")
  VDM_SINK=fakesink
  if has_element fpsdisplaysink && has_element fakevideosink; then
    VDM_SINK=fpsdisplaysink
  fi
  VDM_AAC=-
  for vdm_e in avenc_aac voaacenc; do
    if [ "$VDM_AAC" = "-" ] && has_element "$vdm_e"; then
      VDM_AAC=$vdm_e
    fi
  done
  log_info "Playback sink: $VDM_SINK (drop statistics need fpsdisplaysink with fakevideosink); AAC encoder for generated audio: $VDM_AAC"
}

# vdm_prepare_row <id> <codec> <WxH> <fps> <frames> <container> <audio> <bitrate> <file> [max-width]
# Resolve decoder and parser, check the advertised width, and produce the clip
# when <file> is empty. Sets VDM_FILE, VDM_DEC, VDM_PARSER and VDM_AUDIO.
# Returns 0 ready, 1 SKIP, 2 FAIL; VDM_REASON carries the reason.
vdm_prepare_row() {
  vp_id=$1; vp_codec=$2; vp_wxh=$3; vp_fps=$4; vp_frames=$5
  vp_cont=$6; vp_audio=$7; vp_br=$8; vp_file=$9
  shift 9
  vp_maxw=${1:-}
  VDM_REASON=""
  VDM_DEC=$(gstreamer_v4l2_decoder_for_codec "$vp_codec")
  vp_prc=$?
  if [ -z "$VDM_DEC" ]; then
    if gstreamer_probe_unhealthy "$vp_prc"; then
      VDM_REASON="$vp_id: $vp_codec decoder unusable: $(gstreamer_probe_reason "$vp_prc")"
      return 2
    fi
    VDM_REASON="$vp_id: no V4L2 decoder element for $vp_codec (gst-inspect has none)"
    return 1
  fi
  vp_w=${vp_wxh%x*}
  vp_h=${vp_wxh#*x}
  if [ -z "$vp_maxw" ]; then
    vp_maxw=$(vdm_decoder_max_width "$VDM_DEC" 2>/dev/null)
  fi
  if [ -n "$vp_maxw" ] && [ "$vp_w" -gt "$vp_maxw" ]; then
    VDM_REASON="$vp_id: width $vp_w exceeds the $vp_maxw px $VDM_DEC advertises"
    return 1
  fi
  VDM_PARSER=$(vdm_parser_for_codec "$vp_codec")
  if [ -n "$VDM_PARSER" ] && ! has_element "$VDM_PARSER"; then
    if [ "$vp_codec" = "vp9" ]; then
      VDM_PARSER=""
    else
      VDM_REASON="$vp_id: parser $VDM_PARSER missing"
      return 1
    fi
  fi
  VDM_AUDIO=$vp_audio
  VDM_FILE=$vp_file
  if [ -n "$vp_file" ]; then
    if [ ! -s "$vp_file" ]; then
      VDM_REASON="$vp_id: clip $vp_file is missing or empty"
      return 1
    fi
    return 0
  fi
  VDM_FILE="$VDM_CLIP_DIR/$vp_id.$vp_cont"
  vp_fr=$(vdm_fps_frac "$vp_fps") || {
    VDM_REASON="$vp_id: invalid frame rate '$vp_fps'"
    return 2
  }
  # shellcheck disable=SC2086
  set -- $vp_fr
  vp_fn=$1
  vp_fd=$2
  if [ "$vp_br" = "-" ]; then
    vp_br=$(gstreamer_bitrate_for_resolution "$vp_w" "$vp_h")
  fi
  vp_aac=-
  VDM_AUDIO=0
  if [ "$vp_audio" = "1" ]; then
    if [ "$VDM_AAC" = "-" ]; then
      log_info "$vp_id: no AAC encoder (avenc_aac/voaacenc): generating video-only"
    else
      vp_aac=$VDM_AAC
      VDM_AUDIO=1
    fi
  fi
  vp_enc=$(gstreamer_v4l2_encoder_for_codec "$vp_codec")
  if [ -z "$vp_enc" ]; then
    VDM_REASON="$vp_id: no V4L2 encoder for $vp_codec to generate the clip; provide it through the clip manifest"
    return 1
  fi
  vp_epipe=$(vdm_build_encode "$vp_codec" "$vp_w" "$vp_h" "$vp_fn" "$vp_fd" "$vp_frames" "$vp_br" "$vp_cont" "$vp_aac" "$VDM_FILE" "$VDM_STACK")
  rm -f "$VDM_FILE"
  log_info "$vp_id: generating clip: $GSTBIN -e $vp_epipe"
  # shellcheck disable=SC2086
  gstreamer_run_bounded 120 INT "$GSTBIN" -e $vp_epipe >"$VDM_OUT_DIR/${vp_id}_encode.log" 2>&1
  vp_erc=$?
  if [ "$vp_erc" -ne 0 ] || [ ! -s "$VDM_FILE" ]; then
    vdm_show_tail "$VDM_OUT_DIR/${vp_id}_encode.log"
    VDM_REASON="$vp_id: clip generation with $vp_enc failed (rc=$vp_erc, size=$(gstreamer_file_size_bytes "$VDM_FILE")); the encoder is not this suite's objective, see ${vp_id}_encode.log"
    return 1
  fi
  log_info "$vp_id: clip $VDM_FILE ($(gstreamer_file_size_bytes "$VDM_FILE") bytes)"
  return 0
}

# vdm_play_once <tag> <logfile> <file> <codec> <WxH> <fps> <frames> <profile> <container> <sync true|false>
# Play one clip through VDM_DEC. Sets VDM_BAD (empty when every check holds),
# VDM_GOT, VDM_DROP, VDM_REND, VDM_MS and VDM_FPS_MILLI (decoded frames per
# second x 1000) and prints the values to the console.
vdm_play_once() {
  po_tag=$1; po_log=$2; po_file=$3; po_codec=$4; po_wxh=$5; po_fps=$6
  po_frames=$7; po_prof=$8; po_cont=$9
  shift 9
  po_sync=$1
  VDM_BAD=""
  po_demux=$(vdm_demux_for_container "$po_cont") || {
    VDM_BAD="unsupported container '$po_cont'"
    return 1
  }
  po_pipe=$(vdm_build_playback "$po_file" "$VDM_DEC" "$VDM_PARSER" "$po_demux" "$VDM_DEC_ARGS" "$VDM_AUDIO" "$po_sync" "$VDM_SINK")
  po_milli=$(vdm_fps_milli "$po_fps")
  po_secs=$((po_frames * 1000 / po_milli + VDM_MARGIN))
  log_info "$po_tag: pipeline: $GSTBIN $GSTLAUNCHFLAGS $po_pipe (bound ${po_secs}s)"
  po_t0=$(vdm_now_ms)
  # shellcheck disable=SC2086
  gstreamer_run_bounded "$po_secs" INT "$GSTBIN" $GSTLAUNCHFLAGS $po_pipe >"$po_log" 2>&1
  po_rc=$?
  VDM_MS=$(($(vdm_now_ms) - po_t0))
  # /proc/uptime has 10 ms resolution: never divide by a zero interval.
  if [ "$VDM_MS" -lt 1 ]; then
    VDM_MS=1
  fi
  VDM_GOT=$(vdm_log_frames "$po_log")
  VDM_DROP=$(vdm_log_dropped "$po_log")
  VDM_REND=$(vdm_log_rendered "$po_log")
  VDM_FPS_MILLI=0
  if [ "$VDM_MS" -gt 0 ]; then
    VDM_FPS_MILLI=$((VDM_GOT * 1000000 / VDM_MS))
  fi
  po_w=$(vdm_log_caps_field "$po_log" "$VDM_DEC" width)
  po_h=$(vdm_log_caps_field "$po_log" "$VDM_DEC" height)
  po_pprof=""
  po_plevel=""
  if [ -n "$VDM_PARSER" ]; then
    po_pprof=$(vdm_log_caps_field "$po_log" "$VDM_PARSER" profile)
    po_plevel=$(vdm_log_caps_field "$po_log" "$VDM_PARSER" level)
  fi
  po_sw=$(vdm_log_sw_decoder "$po_log")
  log_info "$po_tag: rc=$po_rc elapsed=${VDM_MS}ms decoded=$VDM_GOT/$po_frames rendered=${VDM_REND:-n/a} dropped=${VDM_DROP:-n/a} decode_fps_milli=$VDM_FPS_MILLI caps=${po_w:-?}x${po_h:-?} profile=${po_pprof:-n/a} level=${po_plevel:-n/a} sw_decoders=${po_sw:-none}"
  if gstreamer_bounded_timed_out "$po_rc"; then
    VDM_BAD="timed out after ${po_secs}s (decoded $VDM_GOT of $po_frames)"
  elif [ "$po_rc" -ne 0 ]; then
    VDM_BAD="gst-launch exited $po_rc"
  elif ! vdm_log_eos "$po_log"; then
    VDM_BAD="no EOS reached"
  elif ! gstreamer_check_errors "$po_log"; then
    VDM_BAD="GStreamer ERROR in output"
  elif ! vdm_log_uses_decoder "$po_log" "$VDM_DEC"; then
    VDM_BAD="selected decoder is not $VDM_DEC"
  elif [ -n "$po_sw" ]; then
    VDM_BAD="software decoder in the pipeline: $po_sw"
  elif [ "${po_w:-?}x${po_h:-?}" != "$po_wxh" ]; then
    VDM_BAD="decoder caps ${po_w:-?}x${po_h:-?} differ from stream $po_wxh"
  elif [ "$VDM_GOT" -ne "$po_frames" ]; then
    VDM_BAD="decoded $VDM_GOT frames, expected $po_frames"
  elif [ "$po_prof" != "-" ] && [ "$po_pprof" != "$po_prof" ]; then
    VDM_BAD="parser profile '${po_pprof:-none}' differs from expected '$po_prof'"
  elif [ -z "$po_pprof" ] && [ "$po_codec" != "vp9" ]; then
    VDM_BAD="parser caps carry no profile"
  fi
  if [ -z "$VDM_BAD" ] && [ "$po_sync" = "true" ]; then
    if vdm_log_late "$po_log"; then
      VDM_BAD="late or dropped buffer warning in realtime playback"
    elif [ "$VDM_SINK" != "fpsdisplaysink" ]; then
      log_skip "$po_tag: drop statistics unavailable (no fpsdisplaysink and fakevideosink); realtime dropped-frame check not made"
    elif [ -z "$VDM_DROP" ]; then
      VDM_BAD="fpsdisplaysink published no render/drop statistics"
    elif [ "$VDM_DROP" -ne 0 ]; then
      VDM_BAD="$VDM_DROP frame(s) dropped in realtime playback (rendered $VDM_REND)"
    fi
  fi
  if [ -n "$VDM_BAD" ]; then
    vdm_show_tail "$po_log"
    return 1
  fi
  return 0
}
