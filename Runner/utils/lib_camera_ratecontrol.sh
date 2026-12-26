#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Rate-control helpers for camera-sourced V4L2 H.264/H.265 encode suites
# (Camera_Encode_RateControl_Libcamera*). Sourced after functestlib.sh,
# lib_gstreamer.sh and camera/lib_camera.sh.
#
# A case is libcamerasrc -> videoconvert (NV12) -> v4l2h26xenc with
# extra-controls video_bitrate_mode/video_bitrate and the profile as
# downstream caps -> h26xparse -> identity (silent=false) -> fakesink. The
# identity last-message notify printed by gst-launch -v carries size, pts and
# flags of every access unit, so frame count, bitrate, delivery gaps and the
# first key frame are judged from the encoded stream itself. The profile comes
# from the parser's source pad caps, never from the echoed command line.
# All names use the lcr_ / LCR_ prefix.

# shellcheck disable=SC2034 # Result variables are consumed by the suite runners.

LCR_KERNEL_RE="${LCR_KERNEL_RE:-iris|venus|vidc|vcodec|v4l2_m2m|video_codec|camss|libcamera|qcom-cam|cam-ope|cam_}"

LCR_DURATION="${LCR_DURATION:-20}"
LCR_FPS="${LCR_FPS:-30}"
LCR_CASES="${LCR_CASES:-h264:cbr:vga:1000000:high h264:vbr:720p:3000000:high h265:cbr:720p:3000000:main h265:vbr:1080p:6000000:main h264:mbr:720p:3000000:high}"
LCR_CBR_TOL_PCT="${LCR_CBR_TOL_PCT:-25}"
LCR_VBR_TOL_PCT="${LCR_VBR_TOL_PCT:-30}"
LCR_MBR_TOL_PCT="${LCR_MBR_TOL_PCT:-10}"
LCR_FPS_TOL_PCT="${LCR_FPS_TOL_PCT:-15}"
LCR_MIN_FRAME_PCT="${LCR_MIN_FRAME_PCT:-80}"
LCR_GAP_FACTOR="${LCR_GAP_FACTOR:-3}"
LCR_ITERATIONS="${LCR_ITERATIONS:-5}"
LCR_SAMPLES="${LCR_SAMPLES:-5}"
LCR_WARMUP="${LCR_WARMUP:-1}"
LCR_MIN_FPS="${LCR_MIN_FPS:-}"
LCR_MAX_BITRATE_ERR_PCT="${LCR_MAX_BITRATE_ERR_PCT:-}"
LCR_DECODE_CLIENTS="${LCR_DECODE_CLIENTS:-1}"
LCR_PROBE_SECS="${LCR_PROBE_SECS:-4}"
LCR_INT_WAIT="${LCR_INT_WAIT:-8}"
LCR_REASON=""

# lcr_is_uint <value>: 0 for a non-empty decimal integer.
lcr_is_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  return 0
}

# lcr_usage <suite>: option help on stdout.
lcr_usage() {
  printf '%s\n' \
    "Usage: ./run.sh [options]" \
    "  --cases LIST       space/comma separated codec:mode:res:bitrate[:profile]" \
    "                     codec h264|h265, mode cbr|vbr|mbr, res vga|720p|1080p|uhd|WxH" \
    "  --duration SEC     seconds per case (default $LCR_DURATION)" \
    "  --fps N            requested frame rate (default $LCR_FPS)" \
    "  --cbr-tol PCT      CBR average bitrate tolerance, two-sided (default $LCR_CBR_TOL_PCT)" \
    "  --vbr-tol PCT      VBR average may exceed the target by at most (default $LCR_VBR_TOL_PCT)" \
    "  --mbr-tol PCT      MBR average may exceed the target by at most (default $LCR_MBR_TOL_PCT)" \
    "  --fps-tol PCT      delivered frame rate tolerance (default $LCR_FPS_TOL_PCT)" \
    "  --min-frame-pct P  frames needed as percent of duration*fps (default $LCR_MIN_FRAME_PCT)" \
    "  --gap-factor N     max pts gap in frame intervals (default $LCR_GAP_FACTOR)" \
    "  --iterations N     stability iterations (default $LCR_ITERATIONS)" \
    "  --samples N        KPI samples after warm-up (default $LCR_SAMPLES)" \
    "  --warmup N         KPI warm-up runs (default $LCR_WARMUP)" \
    "  --min-fps F        optional KPI goal: median delivered fps" \
    "  --max-bitrate-err P optional KPI goal: median bitrate error percent" \
    "  --decode-clients N parallel decode clients (concurrency, default $LCR_DECODE_CLIENTS)" \
    "  -h, --help"
}

# lcr_parse_opts "$@": fill the LCR_ variables. Returns 0, 1 for --help and 2
# for an invalid option or value (LCR_REASON says which).
lcr_parse_opts() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help) return 1 ;;
      --cases|--duration|--fps|--cbr-tol|--vbr-tol|--mbr-tol|--fps-tol|--min-frame-pct|--gap-factor|--iterations|--samples|--warmup|--min-fps|--max-bitrate-err|--decode-clients)
        if [ $# -lt 2 ] || [ -z "$2" ]; then
          LCR_REASON="option $1 needs a value"
          return 2
        fi
        case "$1" in
          --cases) LCR_CASES="$2" ;;
          --duration) LCR_DURATION="$2" ;;
          --fps) LCR_FPS="$2" ;;
          --cbr-tol) LCR_CBR_TOL_PCT="$2" ;;
          --vbr-tol) LCR_VBR_TOL_PCT="$2" ;;
          --mbr-tol) LCR_MBR_TOL_PCT="$2" ;;
          --fps-tol) LCR_FPS_TOL_PCT="$2" ;;
          --min-frame-pct) LCR_MIN_FRAME_PCT="$2" ;;
          --gap-factor) LCR_GAP_FACTOR="$2" ;;
          --iterations) LCR_ITERATIONS="$2" ;;
          --samples) LCR_SAMPLES="$2" ;;
          --warmup) LCR_WARMUP="$2" ;;
          --min-fps) LCR_MIN_FPS="$2" ;;
          --max-bitrate-err) LCR_MAX_BITRATE_ERR_PCT="$2" ;;
          --decode-clients) LCR_DECODE_CLIENTS="$2" ;;
        esac
        shift 2
        ;;
      *)
        LCR_REASON="unknown option: $1"
        return 2
        ;;
    esac
  done
  for lpo_v in "$LCR_DURATION" "$LCR_FPS" "$LCR_CBR_TOL_PCT" "$LCR_VBR_TOL_PCT" \
    "$LCR_MBR_TOL_PCT" "$LCR_FPS_TOL_PCT" "$LCR_MIN_FRAME_PCT" "$LCR_GAP_FACTOR" \
    "$LCR_ITERATIONS" "$LCR_SAMPLES" "$LCR_WARMUP" "$LCR_DECODE_CLIENTS"; do
    if ! lcr_is_uint "$lpo_v"; then
      LCR_REASON="numeric option has invalid value '$lpo_v'"
      return 2
    fi
  done
  if [ "$LCR_DURATION" -lt 3 ] || [ "$LCR_FPS" -lt 1 ] || [ "$LCR_ITERATIONS" -lt 1 ] ||
     [ "$LCR_SAMPLES" -lt 1 ] || [ "$LCR_DECODE_CLIENTS" -lt 1 ] || [ "$LCR_GAP_FACTOR" -lt 1 ]; then
    LCR_REASON="duration must be >= 3, fps, iterations, samples, decode-clients and gap-factor >= 1"
    return 2
  fi
  return 0
}

# lcr_res_wh <name|WxH>: prints "<w> <h>", returns 1 for an unknown name.
lcr_res_wh() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    vga|480p) echo "640 480" ;;
    720p) echo "1280 720" ;;
    1080p|fhd) echo "1920 1080" ;;
    uhd|2160p|4k) echo "3840 2160" ;;
    *x*)
      lrw_w=${1%%x*}
      lrw_h=${1#*x}
      lcr_is_uint "$lrw_w" || return 1
      lcr_is_uint "$lrw_h" || return 1
      echo "$lrw_w $lrw_h"
      ;;
    *) return 1 ;;
  esac
}

# lcr_encoder_node <h264|h265>: prints the /dev/videoN encoder node (capture
# format H264 or HEVC and a video_bitrate_mode control), return 1 if none.
lcr_encoder_node() {
  command -v v4l2-ctl >/dev/null 2>&1 || return 1
  case "$1" in
    h264) len_fmt="H264" ;;
    *) len_fmt="HEVC" ;;
  esac
  for len_dev in /dev/video*; do
    [ -c "$len_dev" ] || continue
    len_out=$(v4l2-ctl -d "$len_dev" --list-formats 2>/dev/null) || continue
    printf '%s\n' "$len_out" | grep -q "'$len_fmt'" || continue
    v4l2-ctl -d "$len_dev" -L 2>/dev/null | grep -q 'video_bitrate_mode' || continue
    echo "$len_dev"
    return 0
  done
  return 1
}

# lcr_mode_value <node|""> <vbr|cbr|mbr>: prints the video_bitrate_mode menu
# index. Without a node the V4L2 UAPI values VBR=0, CBR=1 are used and MBR is
# reported absent. Returns 1 when the entry is not in the menu.
lcr_mode_value() {
  lmv_node="$1"
  lmv_mode="$2"
  if [ -z "$lmv_node" ]; then
    case "$lmv_mode" in
      vbr) echo 0; return 0 ;;
      cbr) echo 1; return 0 ;;
    esac
    return 1
  fi
  case "$lmv_mode" in
    vbr) lmv_re='Variable' ;;
    cbr) lmv_re='^Constant Bitrate|^Constant$' ;;
    mbr) lmv_re='Maximum|MBR' ;;
    *) return 1 ;;
  esac
  lmv_val=$(v4l2-ctl -d "$lmv_node" -L 2>/dev/null | awk -v re="$lmv_re" '
    /^[ \t]*[a-z0-9_]+ 0x[0-9a-f]+ \(/ { inblk = ($1 == "video_bitrate_mode"); next }
    inblk && /^[ \t]+[0-9]+: / {
      line = $0
      sub(/^[ \t]+/, "", line)
      idx = line; sub(/:.*/, "", idx)
      name = line; sub(/^[0-9]+: /, "", name)
      if (name ~ re) { print idx; exit }
    }')
  [ -n "$lmv_val" ] || return 1
  echo "$lmv_val"
}

# lcr_prereq <h264|h265>: checks gst-launch, libcamerasrc, a listed camera
# and the encoder element. Returns 0 ready, 2 SKIP with LCR_REASON.
lcr_prereq() {
  if ! command -v gst-launch-1.0 >/dev/null 2>&1 || ! command -v gst-inspect-1.0 >/dev/null 2>&1; then
    LCR_REASON="gst-launch-1.0/gst-inspect-1.0 not installed"
    return 2
  fi
  if ! gst-inspect-1.0 libcamerasrc >/dev/null 2>&1; then
    LCR_REASON="GStreamer element libcamerasrc is not installed (gst-inspect-1.0 libcamerasrc failed)"
    return 2
  fi
  if ! command -v cam >/dev/null 2>&1; then
    LCR_REASON="libcamera 'cam' tool not installed, cannot list cameras"
    return 2
  fi
  lp_n=$(libcam_list_sensors_count)
  if [ "${lp_n:-0}" -lt 1 ]; then
    LCR_REASON="'cam -l' lists no camera"
    return 2
  fi
  case "$1" in
    h264) lp_enc=v4l2h264enc ;;
    *) lp_enc=v4l2h265enc ;;
  esac
  if ! gst-inspect-1.0 "$lp_enc" >/dev/null 2>&1; then
    LCR_REASON="GStreamer element $lp_enc is not available"
    return 2
  fi
  return 0
}

# lcr_build_pipeline <codec> <w> <h> <fps> <modeval> <bitrate> <profile>
# Prints the gst-launch pipeline (without the command name).
lcr_build_pipeline() {
  case "$1" in
    h264) lb_enc=v4l2h264enc; lb_par=h264parse; lb_caps=video/x-h264 ;;
    *) lb_enc=v4l2h265enc; lb_par=h265parse; lb_caps=video/x-h265 ;;
  esac
  lb_pcaps=""
  [ -z "$7" ] || lb_pcaps=" ! ${lb_caps},profile=$7"
  printf '%s' "libcamerasrc ! video/x-raw,width=$2,height=$3,framerate=$4/1 ! videoconvert ! video/x-raw,format=NV12 ! ${lb_enc} extra-controls=\"controls,video_bitrate_mode=$5,video_bitrate=$6\"${lb_pcaps} ! ${lb_par} name=parse ! identity name=meter silent=false ! fakesink sync=false"
}

# lcr_run_timed <log> <seconds> <pipeline>: runs gst-launch -e -v for about
# <seconds>, then ends it with SIGINT (EOS), escalating to KILL. Sets
# LCR_EARLY_EXIT=1 when it ended on its own before the time elapsed and
# LCR_PIPE_RC to its exit status when it did. Returns 0 always unless it
# could not be started (1).
lcr_run_timed() {
  lrt_log="$1"; lrt_secs="$2"; lrt_pipe="$3"
  LCR_EARLY_EXIT=0
  LCR_PIPE_RC=""
  sh -c "exec gst-launch-1.0 -e -v $lrt_pipe" >"$lrt_log" 2>&1 &
  lrt_pid=$!
  LCR_ACTIVE_PID="$lrt_pid"
  lrt_t=0
  while [ "$lrt_t" -lt "$lrt_secs" ]; do
    sleep 1
    lrt_t=$((lrt_t + 1))
    if ! kill -0 "$lrt_pid" 2>/dev/null; then
      LCR_EARLY_EXIT=1
      break
    fi
  done
  if [ "$LCR_EARLY_EXIT" -eq 0 ]; then
    kill -INT "$lrt_pid" 2>/dev/null
    lrt_t=0
    while [ "$lrt_t" -lt "$LCR_INT_WAIT" ] && kill -0 "$lrt_pid" 2>/dev/null; do
      sleep 1
      lrt_t=$((lrt_t + 1))
    done
    # EOS did not finish (or SIGINT was inherited as ignored): TERM, then KILL.
    if kill -0 "$lrt_pid" 2>/dev/null; then
      kill -TERM "$lrt_pid" 2>/dev/null
      lrt_t=0
      while [ "$lrt_t" -lt 10 ] && kill -0 "$lrt_pid" 2>/dev/null; do
        sleep 1
        lrt_t=$((lrt_t + 1))
      done
    fi
    if kill -0 "$lrt_pid" 2>/dev/null; then
      kill -KILL "$lrt_pid" 2>/dev/null
    fi
  fi
  wait "$lrt_pid"
  LCR_PIPE_RC=$?
  LCR_ACTIVE_PID=""
  return 0
}

# lcr_analyze <log>: reads the identity last-message lines and prints one
# "key=value" summary line: frames bytes keys firstkey span (s of pts) maxgap_ms
# nopts (buffers without pts).
lcr_analyze() {
  awk '
    function secs(t,   p) {
      split(t, p, ":")
      return p[1] * 3600 + p[2] * 60 + p[3]
    }
    /last-message = chain/ {
      s = $0
      if (!match(s, /\([0-9]+ bytes/)) next
      b = substr(s, RSTART + 1, RLENGTH - 7) + 0
      i = n++
      total += b
      if (s !~ /delta-unit/) {
        keys++
        if (i == 0) first = 1
      }
      if (match(s, /pts: [0-9]+:[0-9]+:[0-9]+\.[0-9]+/)) {
        t = secs(substr(s, RSTART + 5, RLENGTH - 5))
        if (!havep) { t0 = t; havep = 1 }
        else if (t - last > mg) mg = t - last
        last = t
      } else {
        nopts++
      }
    }
    END {
      printf "frames=%d bytes=%d keys=%d firstkey=%d span=%.6f maxgap_ms=%.1f nopts=%d\n", n, total, keys, first, (havep ? last - t0 : 0), mg * 1000, nopts
    }' "$1"
}

# lcr_field <summary> <key>: value of key=value.
lcr_field() {
  printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1
}

# lcr_parser_profile <log>: profile from the last caps line of the parser
# source pad ("parse"). Nothing when no such line exists. The echoed command
# line is never read.
lcr_parser_profile() {
  grep 'GstH26[45]Parse:parse/GstPad:src: caps = ' "$1" 2>/dev/null |
    grep -o 'profile=(string)[a-z0-9.-]*' | tail -n 1 | sed 's/.*)//'
}

# lcr_run_case <name> <codec> <mode> <res> <fps> <bitrate> <profile> <secs> <outdir>
# Encodes one case from the camera and judges it. Returns 0 PASS, 1 FAIL, 2 SKIP.
# Sets LCR_REASON and LCR_AVG_BPS, LCR_FPS_OBS, LCR_FRAMES, LCR_MAXGAP_MS,
# LCR_ERR_PCT (bitrate error vs target, signed percent), LCR_PROFILE.
lcr_run_case() {
  lc_name="$1"; lc_codec="$2"; lc_mode="$3"; lc_res="$4"; lc_fps="$5"
  lc_rate="$6"; lc_prof="$7"; lc_dur="$8"; lc_out="$9"
  LCR_REASON=""; LCR_AVG_BPS=0; LCR_FPS_OBS=0; LCR_FRAMES=0; LCR_MAXGAP_MS=0
  LCR_ERR_PCT=0; LCR_PROFILE=""
  mkdir -p "$lc_out" || { LCR_REASON="cannot create $lc_out"; return 1; }
  lc_log="$lc_out/$lc_name.log"

  case "$lc_codec" in
    h264|h265) : ;;
    *) LCR_REASON="$lc_name: unsupported codec '$lc_codec' (h264|h265)"; return 1 ;;
  esac
  case "$lc_mode" in
    cbr|vbr|mbr) : ;;
    *) LCR_REASON="$lc_name: unsupported bitrate mode '$lc_mode' (cbr|vbr|mbr)"; return 1 ;;
  esac
  if ! lcr_is_uint "$lc_rate" || [ "$lc_rate" -eq 0 ]; then
    LCR_REASON="$lc_name: invalid bitrate '$lc_rate'"
    return 1
  fi
  if ! lc_wh=$(lcr_res_wh "$lc_res"); then
    LCR_REASON="$lc_name: unknown resolution '$lc_res'"
    return 1
  fi
  lc_w=${lc_wh% *}; lc_h=${lc_wh#* }

  lcr_prereq "$lc_codec" || return 2
  lc_node=$(lcr_encoder_node "$lc_codec" || true)
  if ! lc_modeval=$(lcr_mode_value "$lc_node" "$lc_mode"); then
    if [ "$lc_mode" = mbr ]; then
      LCR_REASON="$lc_name: MBR is not in the video_bitrate_mode menu of ${lc_node:-the encoder}"
    else
      LCR_REASON="$lc_name: bitrate mode $lc_mode not found in video_bitrate_mode menu of $lc_node"
    fi
    return 2
  fi

  lc_pipe=$(lcr_build_pipeline "$lc_codec" "$lc_w" "$lc_h" "$lc_fps" "$lc_modeval" "$lc_rate" "$lc_prof")

  # Size offered? A short probe: a negotiation failure means the camera does
  # not offer WxH at this rate on this sensor.
  lc_probe="libcamerasrc ! video/x-raw,width=$lc_w,height=$lc_h,framerate=$lc_fps/1 ! fakesink"
  lcr_run_timed "$lc_out/$lc_name.probe.log" "$LCR_PROBE_SECS" "$lc_probe"
  if grep -qiE 'not-negotiated|no common|could not negotiate' "$lc_out/$lc_name.probe.log"; then
    LCR_REASON="$lc_name: camera does not offer ${lc_w}x${lc_h}@${lc_fps} (probe: $(grep -iE 'not-negotiated|no common|could not negotiate' "$lc_out/$lc_name.probe.log" | head -n 1))"
    return 2
  fi
  if grep -qiE 'could not link|Failed to (configure|start)|Invalid camera' "$lc_out/$lc_name.probe.log"; then
    log_info "probe log lines for $lc_name:"
    grep -iE 'could not link|Failed to|Invalid camera' "$lc_out/$lc_name.probe.log" | head -n 10
    LCR_REASON="$lc_name: camera pipeline failed to configure/start at ${lc_w}x${lc_h}@${lc_fps} (probe: $(grep -iE 'could not link|Failed to|Invalid camera' "$lc_out/$lc_name.probe.log" | head -n 1))"
    return 1
  fi

  lc_mark=$(kernel_log_mark 2>/dev/null || true)
  log_info "$lc_name: gst-launch-1.0 -e -v $lc_pipe  (${lc_dur}s, ${lc_w}x${lc_h}@${lc_fps}, mode=$lc_mode menu=$lc_modeval target=${lc_rate}bps profile=${lc_prof:-none})"
  lc_t0=$(awk '{ print $1 }' /proc/uptime 2>/dev/null)
  lcr_run_timed "$lc_log" "$lc_dur" "$lc_pipe"
  lc_t1=$(awk '{ print $1 }' /proc/uptime 2>/dev/null)
  lc_wall=$(awk -v a="${lc_t0:-0}" -v b="${lc_t1:-0}" 'BEGIN { printf "%.1f", b - a }')

  lc_sum=$(lcr_analyze "$lc_log")
  lc_n=$(lcr_field "$lc_sum" frames)
  lc_bytes=$(lcr_field "$lc_sum" bytes)
  lc_firstkey=$(lcr_field "$lc_sum" firstkey)
  lc_span=$(lcr_field "$lc_sum" span)
  lc_gap=$(lcr_field "$lc_sum" maxgap_ms)
  lc_nopts=$(lcr_field "$lc_sum" nopts)
  LCR_FRAMES="${lc_n:-0}"
  LCR_MAXGAP_MS="${lc_gap:-0}"
  LCR_PROFILE=$(lcr_parser_profile "$lc_log")
  log_info "$lc_name: exit=${LCR_PIPE_RC:-?} early=$LCR_EARLY_EXIT wall=${lc_wall}s summary: $lc_sum parser_profile=${LCR_PROFILE:-none}"

  lc_fail=""
  lc_errs=$(grep -E '^(ERROR|ERROR:)|Internal data stream error|streaming stopped, reason' "$lc_log" | head -n 5)
  if [ -n "$lc_errs" ]; then
    lc_fail="pipeline error: $(printf '%s' "$lc_errs" | head -n 1)"
    log_fail "$lc_name: pipeline errors:"
    printf '%s\n' "$lc_errs"
  elif [ "$LCR_EARLY_EXIT" -eq 1 ]; then
    lc_fail="pipeline ended after less than ${lc_dur}s without an error line (rc=${LCR_PIPE_RC:-?})"
    tail -n 15 "$lc_log"
  elif [ "${LCR_FRAMES:-0}" -lt 2 ]; then
    lc_fail="fewer than 2 encoded frames (frames=$LCR_FRAMES)"
    tail -n 15 "$lc_log"
  fi

  if [ -z "$lc_fail" ]; then
    if [ "${lc_nopts:-0}" -gt 0 ]; then
      lc_fail="$lc_nopts encoded buffers carry no pts, delivery cannot be judged"
    elif [ "$lc_firstkey" != 1 ]; then
      lc_fail="first encoded frame is not a key frame"
    fi
  fi

  if [ -z "$lc_fail" ]; then
    lc_calc=$(awk -v n="$LCR_FRAMES" -v by="$lc_bytes" -v sp="$lc_span" -v fps="$lc_fps" \
      -v tgt="$lc_rate" -v dur="$lc_dur" 'BEGIN {
        if (sp <= 0) { print "0 0 0 0"; exit }
        fo = (n - 1) / sp
        bps = by * 8 / (n / fo)
        printf "%.2f %.0f %.2f %.1f\n", fo, bps, (bps - tgt) * 100 / tgt, n * 100 / (dur * fps)
      }')
    # shellcheck disable=SC2086
    set -- $lc_calc
    LCR_FPS_OBS="$1"; LCR_AVG_BPS="$2"; LCR_ERR_PCT="$3"; lc_framepct="$4"
    case "$lc_mode" in
      cbr) lc_tol="$LCR_CBR_TOL_PCT" ;;
      vbr) lc_tol="$LCR_VBR_TOL_PCT" ;;
      *) lc_tol="$LCR_MBR_TOL_PCT" ;;
    esac
    log_info "$lc_name: measured fps=$LCR_FPS_OBS (requested $lc_fps, tol ${LCR_FPS_TOL_PCT}%) frames=$LCR_FRAMES (${lc_framepct}% of expected, need ${LCR_MIN_FRAME_PCT}%) avg=${LCR_AVG_BPS}bps target=${lc_rate}bps err=${LCR_ERR_PCT}% (tol ${lc_tol}%, $lc_mode) maxgap=${LCR_MAXGAP_MS}ms (limit $((LCR_GAP_FACTOR * 1000 / lc_fps))ms) span=${lc_span}s"
    if [ "$(awk -v sp="$lc_span" 'BEGIN { print (sp > 0) ? 1 : 0 }')" != 1 ]; then
      lc_fail="pts span is zero, cannot compute rate"
    elif [ "$(awk -v f="$LCR_FPS_OBS" -v r="$lc_fps" -v t="$LCR_FPS_TOL_PCT" 'BEGIN { d = (f - r) * 100 / r; if (d < 0) d = -d; print (d > t) ? 1 : 0 }')" = 1 ]; then
      lc_fail="delivered frame rate ${LCR_FPS_OBS} fps differs from requested $lc_fps by more than ${LCR_FPS_TOL_PCT}%"
    elif [ "$(awk -v p="$lc_framepct" -v m="$LCR_MIN_FRAME_PCT" 'BEGIN { print (p < m) ? 1 : 0 }')" = 1 ]; then
      lc_fail="only $LCR_FRAMES frames (${lc_framepct}% of ${lc_dur}s*${lc_fps}fps, need ${LCR_MIN_FRAME_PCT}%)"
    elif [ "$(awk -v g="$LCR_MAXGAP_MS" -v f="$lc_fps" -v k="$LCR_GAP_FACTOR" 'BEGIN { print (g > k * 1000 / f) ? 1 : 0 }')" = 1 ]; then
      lc_fail="camera frame gap ${LCR_MAXGAP_MS}ms exceeds $LCR_GAP_FACTOR frame intervals ($((LCR_GAP_FACTOR * 1000 / lc_fps))ms)"
    elif [ "$lc_mode" = cbr ] && [ "$(awk -v e="$LCR_ERR_PCT" -v t="$lc_tol" 'BEGIN { if (e < 0) e = -e; print (e > t) ? 1 : 0 }')" = 1 ]; then
      lc_fail="CBR average ${LCR_AVG_BPS}bps is ${LCR_ERR_PCT}% from target ${lc_rate}bps (tol ${lc_tol}%)"
    elif [ "$lc_mode" != cbr ] && [ "$(awk -v e="$LCR_ERR_PCT" -v t="$lc_tol" 'BEGIN { print (e > t) ? 1 : 0 }')" = 1 ]; then
      lc_fail="$lc_mode average ${LCR_AVG_BPS}bps exceeds target ${lc_rate}bps by ${LCR_ERR_PCT}% (tol ${lc_tol}%)"
    fi
  fi

  if [ -z "$lc_fail" ] && [ -n "$lc_prof" ]; then
    if [ -z "$LCR_PROFILE" ]; then
      lc_fail="no parser source caps line with a profile in the log, cannot verify requested profile $lc_prof"
    elif [ "$LCR_PROFILE" != "$lc_prof" ]; then
      lc_fail="stream profile '$LCR_PROFILE' differs from requested '$lc_prof'"
    fi
  fi

  # Kernel faults in the case window, attributed to codec and camera modules.
  if [ -n "$lc_mark" ]; then
    kernel_log_window_faults "$lc_mark" "$lc_out/$lc_name.dmesg" "$LCR_KERNEL_RE"
    lc_krc=$?
    if [ "$lc_krc" -eq 0 ] && [ -s "$lc_out/$lc_name.dmesg.faults" ]; then
      log_fail "$lc_name: kernel fault block(s) in the case window:"
      head -n 40 "$lc_out/$lc_name.dmesg.faults"
      [ -n "$lc_fail" ] || lc_fail="kernel fault attributed to codec/camera modules during the case (see block above)"
    elif [ "$lc_krc" -eq 2 ]; then
      log_warn "$lc_name: kernel log unreadable, kernel faults not checked"
    fi
  fi

  if [ -n "$lc_fail" ]; then
    LCR_REASON="$lc_name: $lc_fail"
    return 1
  fi
  LCR_REASON="$lc_name: ${LCR_FPS_OBS}fps ${LCR_AVG_BPS}bps (${LCR_ERR_PCT}% vs ${lc_rate}) maxgap=${LCR_MAXGAP_MS}ms profile=${LCR_PROFILE:-n/a}"
  return 0
}

# lcr_split_case <spec>: sets LCS_CODEC LCS_MODE LCS_RES LCS_RATE LCS_PROF.
# Returns 1 for a malformed spec.
lcr_split_case() {
  lsc_old_ifs="$IFS"
  IFS=:
  # shellcheck disable=SC2086
  set -- $1
  IFS="$lsc_old_ifs"
  [ $# -ge 4 ] && [ $# -le 5 ] || return 1
  LCS_CODEC="$1"; LCS_MODE="$2"; LCS_RES="$3"; LCS_RATE="$4"; LCS_PROF="${5:-}"
  return 0
}

# lcr_case_list <cases>: one spec per line (commas/blanks separate specs).
lcr_case_list() {
  printf '%s\n' "$1" | tr ',' ' ' | tr -s ' ' '\n' | grep -v '^$'
}

# lcr_case_name <index> <spec>: a result-safe case name.
lcr_case_name() {
  printf 'case%s_%s' "$1" "$2" | tr ':' '_' | tr -c 'A-Za-z0-9_\n' '_'
}

# lcr_median <values...> / lcr_min / lcr_max on numbers, one per argument.
lcr_stat() {
  ls_op="$1"; shift
  printf '%s\n' "$@" | sort -n | awk -v op="$ls_op" '
    { v[NR] = $1 }
    END {
      if (NR == 0) { print "n/a"; exit }
      if (op == "min") print v[1]
      else if (op == "max") print v[NR]
      else if (NR % 2) print v[(NR + 1) / 2]
      else printf "%.2f\n", (v[NR / 2] + v[NR / 2 + 1]) / 2
    }'
}

# lcr_make_decode_clip <codec> <file>: byte-stream clip from videotestsrc.
lcr_make_decode_clip() {
  case "$1" in
    h264) lmd_enc=v4l2h264enc; lmd_par=h264parse; lmd_caps=video/x-h264 ;;
    *) lmd_enc=v4l2h265enc; lmd_par=h265parse; lmd_caps=video/x-h265 ;;
  esac
  gst-inspect-1.0 "$lmd_enc" >/dev/null 2>&1 || return 2
  gstreamer_timeout_supported || return 3
  gstreamer_run_bounded 60 TERM gst-launch-1.0 -q videotestsrc num-buffers=300 ! video/x-raw,width=1280,height=720,framerate=30/1 ! \
    "$lmd_enc" ! "$lmd_par" ! "$lmd_caps",stream-format=byte-stream ! filesink location="$2" >"$2.log" 2>&1
}

# lcr_kill_active: stop the gst-launch started by lcr_run_timed, for traps.
lcr_kill_active() {
  [ -n "${LCR_ACTIVE_PID:-}" ] || return 0
  kill -INT "$LCR_ACTIVE_PID" 2>/dev/null || true
  sleep 1
  kill -KILL "$LCR_ACTIVE_PID" 2>/dev/null || true
  LCR_ACTIVE_PID=""
  return 0
}

# lcr_count_gst: number of gst-launch-1.0 processes that are children of this
# shell and still running (processes of other users of the camera or of an
# earlier run are not counted).
lcr_count_gst() {
  lcg_n=0
  for lcg_d in /proc/[0-9]*; do
    [ -r "$lcg_d/comm" ] || continue
    read -r lcg_c <"$lcg_d/comm" 2>/dev/null || continue
    [ "$lcg_c" = "gst-launch-1.0" ] || continue
    lcg_pp=$(awk '$1 == "PPid:" { print $2; exit }' "$lcg_d/status" 2>/dev/null)
    [ "$lcg_pp" = "$$" ] && lcg_n=$((lcg_n + 1))
  done
  echo "$lcg_n"
}
