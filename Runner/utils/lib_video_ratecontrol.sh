#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Rate-control helpers for the V4L2 H.264/H.265 encoder suites
# (Video_Encode_RateControl*). Sourced after functestlib.sh and
# lib_gstreamer.sh.
#
# A case is encoded from videotestsrc (pattern=snow: full-frame noise) through v4l2h26xenc with
# extra-controls video_bitrate_mode / video_bitrate / video_gop_size and the
# profile and level as downstream caps (the v4l2 encoders take them from
# there). The elementary stream passes an identity element with silent=false,
# whose last-message notify (gst-launch -v) carries the size and flags of
# every access unit; the per-frame table is built from that, so no ffprobe is
# needed. Frame i belongs to the 1 s window i / fps.

VRC_KERNEL_RE="${VRC_KERNEL_RE:-iris|venus|vidc|vcodec|v4l2_m2m|video_codec}"

# vrc_res_wh <name|WxH>: prints "<w> <h>", returns 1 for an unknown name.
vrc_res_wh() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    qcif) echo "176 144" ;;
    qvga) echo "320 240" ;;
    cif) echo "352 288" ;;
    hvga) echo "480 320" ;;
    vga|480p) echo "640 480" ;;
    wvga) echo "800 480" ;;
    fwvga) echo "854 480" ;;
    d1) echo "720 480" ;;
    720p) echo "1280 720" ;;
    1080p|fhd) echo "1920 1080" ;;
    1440p|qhd) echo "2560 1440" ;;
    uhd|2160p) echo "3840 2160" ;;
    4k) echo "4096 2160" ;;
    *x*)
      vrw=${1%%x*}
      vrh=${1#*x}
      case "$vrw$vrh" in
        ''|*[!0-9]*) return 1 ;;
      esac
      echo "$vrw $vrh"
      ;;
    *) return 1 ;;
  esac
}

# vrc_now_cs: uptime in centiseconds (no fork of date inside timed regions).
vrc_now_cs() {
  awk '{ printf "%d\n", $1 * 100 }' /proc/uptime 2>/dev/null || echo 0
}

# vrc_is_uint <value>: 0 for a non-empty decimal integer.
vrc_is_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  return 0
}

# vrc_encoder_node <codec>: prints the /dev/videoN capture-side encoder node
# (H264 or HEVC in --list-formats and a video_bitrate_mode control). Returns
# 1 when v4l2-ctl is missing or no node matches; callers then use the
# UAPI menu values and skip what needs a discovered entry.
vrc_encoder_node() {
  command -v v4l2-ctl >/dev/null 2>&1 || return 1
  case "$1" in
    h264) ven_fmt="H264" ;;
    *) ven_fmt="HEVC" ;;
  esac
  for ven_dev in /dev/video*; do
    [ -c "$ven_dev" ] || continue
    ven_out=$(v4l2-ctl -d "$ven_dev" --list-formats 2>/dev/null) || continue
    printf '%s\n' "$ven_out" | grep -q "'$ven_fmt'" || continue
    v4l2-ctl -d "$ven_dev" -L 2>/dev/null | grep -q 'video_bitrate_mode' || continue
    echo "$ven_dev"
    return 0
  done
  return 1
}

# vrc_mode_value <node|""> <vbr|cbr|mbr>: prints the menu index of the
# bitrate mode. With a node the entry is looked up by name in
# "v4l2-ctl -L"; without one the V4L2 UAPI values VBR=0 and CBR=1 are used
# and MBR is reported absent. Returns 1 when the entry does not exist.
vrc_mode_value() {
  vmv_node="$1"
  vmv_mode="$2"
  if [ -z "$vmv_node" ]; then
    case "$vmv_mode" in
      vbr) echo 0; return 0 ;;
      cbr) echo 1; return 0 ;;
    esac
    return 1
  fi
  case "$vmv_mode" in
    vbr) vmv_re='Variable' ;;
    cbr) vmv_re='^Constant Bitrate|^Constant$' ;;
    mbr) vmv_re='Maximum|MBR' ;;
    *) return 1 ;;
  esac
  vmv_val=$(v4l2-ctl -d "$vmv_node" -L 2>/dev/null | awk -v re="$vmv_re" '
    /^[ \t]*[a-z0-9_]+ 0x[0-9a-f]+ \(/ { inblk = ($1 == "video_bitrate_mode"); next }
    inblk && /^[ \t]+[0-9]+: / {
      line = $0
      sub(/^[ \t]+/, "", line)
      idx = line; sub(/:.*/, "", idx)
      name = line; sub(/^[0-9]+: /, "", name)
      if (name ~ re) { print idx; exit }
    }')
  [ -n "$vmv_val" ] || return 1
  echo "$vmv_val"
}

# vrc_node_max_size <node> <codec>: prints "<w> <h>" of the largest coded
# frame size the node lists, or nothing when it cannot be determined.
vrc_node_max_size() {
  case "$2" in
    h264) vms_fmt="H264" ;;
    *) vms_fmt="HEVC" ;;
  esac
  v4l2-ctl -d "$1" --list-framesizes="$vms_fmt" 2>/dev/null | awk '
    /Stepwise/ { s = $0; sub(/.*- */, "", s); sub(/ .*/, "", s); split(s, a, "x"); print a[1], a[2]; exit }
    /Discrete/ { s = $3; split(s, a, "x"); if (a[1] * a[2] > m) { m = a[1] * a[2]; w = a[1]; h = a[2] } }
    END { if (m > 0) print w, h }' | head -n 1
}

# vrc_profile_token <codec> <HP|MP|LP|name>: prints the caps profile string.
vrc_profile_token() {
  case "$1:$2" in
    h264:HP|h264:hp|h264:high) echo high ;;
    h264:MP|h264:mp|h264:main) echo main ;;
    h264:LP|h264:lp|h264:constrained-baseline) echo constrained-baseline ;;
    h264:baseline) echo baseline ;;
    h265:*|hevc:*) echo main ;;
    *) return 1 ;;
  esac
}

# vrc_analyze <log> <fps>: reads the identity last-message lines of <log> and
# prints "SUM frames=N bytes=B keys=K firstkey=0|1 maxgap=G" and one
# "WIN <n> <bits> <complete 0|1>" line per second of video.
vrc_analyze() {
  awk -v fps="$2" '
    /last-message = chain/ {
      s = $0
      if (!match(s, /\([0-9]+ bytes/)) next
      b = substr(s, RSTART + 1, RLENGTH - 7) + 0
      i = n++
      w = int(i / fps)
      bits[w] += b * 8
      cnt[w]++
      total += b
      if (s !~ /delta-unit/) {
        keys++
        if (i == 0) first = 1
        if (i - lastkey > maxgap) maxgap = i - lastkey
        lastkey = i
      }
    }
    END {
      printf "SUM frames=%d bytes=%d keys=%d firstkey=%d maxgap=%d\n", n, total, keys, first, maxgap
      for (w = 0; w in bits; w++)
        printf "WIN %d %d %d\n", w, bits[w], (cnt[w] >= fps) ? 1 : 0
    }' "$1"
}

# vrc_field <summary-line> <key>: value of key=value in the SUM line.
vrc_field() {
  printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1
}

# vrc_parser_caps_field <log> <profile|level>: value of the field in the last
# caps line gst-launch -v printed for a parser source pad. The echoed
# "Final gst-launch command" text is never read, so a requested value cannot
# stand in for the stream's. Prints nothing when no such line exists.
vrc_parser_caps_field() {
  grep 'Parse:.*GstPad:src: caps = ' "$1" 2>/dev/null |
    grep -o "$2=(string)[a-z0-9.-]*" | tail -n 1 | sed 's/.*)//'
}

# vrc_run_case <name> <codec> <res> <fps> <mode> <bitrate> <profile> <level>
#              <gop> <duration> <outdir>
# Encodes one case and judges it. <profile> and <level> may be empty (not
# requested) and so may <gop>. Environment: VRC_CBR_TOL_PCT (10),
# VRC_VBR_TOL_PCT (20), VRC_MBR_TOL_PCT (0), VRC_TIMEOUT (duration * 3 + 60),
# VRC_CHECK_GOP (1 when gop is set), VRC_VERIFY (VIDEO_VERIFY).
# Returns 0 PASS, 1 FAIL, 2 SKIP. VRC_REASON holds the verdict reason and
# VRC_AVG_BPS, VRC_MAX_WIN_BPS, VRC_FRAMES, VRC_WALL_MS the measurements.
vrc_run_case() {
  vc_name="$1"; vc_codec="$2"; vc_res="$3"; vc_fps="$4"; vc_mode="$5"
  vc_rate="$6"; vc_prof="$7"; vc_level="$8"; vc_gop="$9"
  shift 9
  vc_dur="$1"; vc_out="$2"
  VRC_REASON=""; VRC_AVG_BPS=0; VRC_MAX_WIN_BPS=0; VRC_FRAMES=0; VRC_WALL_MS=0
  mkdir -p "$vc_out" || { VRC_REASON="cannot create $vc_out"; return 1; }

  if ! vrc_is_uint "$vc_fps" || ! vrc_is_uint "$vc_rate" || ! vrc_is_uint "$vc_dur" ||
     [ "$vc_fps" -eq 0 ] || [ "$vc_dur" -eq 0 ]; then
    VRC_REASON="$vc_name: invalid fps='$vc_fps' bitrate='$vc_rate' duration='$vc_dur'"
    return 1
  fi
  if ! vc_wh=$(vrc_res_wh "$vc_res"); then
    VRC_REASON="$vc_name: unknown resolution '$vc_res'"
    return 1
  fi
  vc_w=${vc_wh% *}
  vc_h=${vc_wh#* }
  case "$vc_codec" in
    h264) vc_elem_name="v4l2h264enc"; vc_parse="h264parse"; vc_caps="video/x-h264" ;;
    h265) vc_elem_name="v4l2h265enc"; vc_parse="h265parse"; vc_caps="video/x-h265" ;;
    *) VRC_REASON="$vc_name: unsupported codec '$vc_codec'"; return 1 ;;
  esac
  vc_enc=$(gstreamer_v4l2_encoder_for_codec "$vc_codec")
  vc_prc=$?
  if [ "$vc_prc" -ne 0 ]; then
    if gstreamer_probe_unhealthy "$vc_prc"; then
      VRC_REASON="$vc_name: $vc_elem_name unusable: $(gstreamer_probe_reason "$vc_prc")"
      return 1
    fi
    VRC_REASON="$vc_name: $vc_elem_name not registered"
    return 2
  fi
  [ -n "$vc_enc" ] || { VRC_REASON="$vc_name: $vc_elem_name not registered"; return 2; }

  vc_node=$(vrc_encoder_node "$vc_codec" 2>/dev/null || true)
  if ! vc_mval=$(vrc_mode_value "$vc_node" "$vc_mode"); then
    VRC_REASON="$vc_name: bitrate mode '$vc_mode' has no entry in video_bitrate_mode of ${vc_node:-the encoder (no v4l2-ctl node)}"
    return 2
  fi
  if [ -n "$vc_node" ]; then
    vc_max=$(vrc_node_max_size "$vc_node" "$vc_codec")
    if [ -n "$vc_max" ]; then
      vc_mw=${vc_max% *}
      vc_mh=${vc_max#* }
      if [ "$vc_w" -gt "$vc_mw" ] || [ "$vc_h" -gt "$vc_mh" ]; then
        VRC_REASON="$vc_name: ${vc_w}x${vc_h} exceeds the encoder maximum ${vc_mw}x${vc_mh} of $vc_node"
        return 2
      fi
    fi
  fi

  vc_ctl="controls,video_bitrate_mode=$vc_mval,video_bitrate=$vc_rate"
  if [ -n "$vc_gop" ]; then
    vc_ctl="$vc_ctl,video_gop_size=$vc_gop"
  fi
  vc_ocaps="$vc_caps,stream-format=(string)byte-stream,alignment=(string)au"
  vc_pcaps=""
  if [ -n "$vc_prof" ]; then
    if ! vc_ptok=$(vrc_profile_token "$vc_codec" "$vc_prof"); then
      VRC_REASON="$vc_name: unknown profile '$vc_prof'"
      return 1
    fi
    vc_pcaps="$vc_caps,profile=(string)$vc_ptok"
    if [ -n "$vc_level" ]; then
      vc_pcaps="$vc_pcaps,level=(string)$vc_level"
    fi
    vc_pcaps="$vc_pcaps ! "
  elif [ -n "$vc_level" ]; then
    vc_pcaps="$vc_caps,level=(string)$vc_level ! "
  fi
  vc_frames=$((vc_fps * vc_dur))
  vc_file="$vc_out/$vc_name.$vc_codec"
  vc_log="$vc_out/$vc_name.gst.log"
  vc_pipe="videotestsrc num-buffers=$vc_frames pattern=snow ! video/x-raw,width=$vc_w,height=$vc_h,format=NV12,framerate=$vc_fps/1 ! $vc_enc extra-controls=\"$vc_ctl\" ! ${vc_pcaps}$vc_parse ! $vc_ocaps ! identity silent=false ! filesink location=$vc_file"

  log_info "$vc_name: ${vc_w}x${vc_h}@$vc_fps $vc_codec mode=$vc_mode(menu $vc_mval) bitrate=$vc_rate profile=${vc_ptok:-any} level=${vc_level:-any} gop=${vc_gop:-default} frames=$vc_frames node=${vc_node:-none}"
  vc_mark=$(kernel_log_mark 2>/dev/null || true)
  vc_t0=$(vrc_now_cs)
  gstreamer_run_gstlaunch_timeout "${VRC_TIMEOUT:-$((vc_dur * 3 + 60))}" "$vc_pipe" >"$vc_log" 2>&1
  vc_rc=$?
  vc_t1=$(vrc_now_cs)
  VRC_WALL_MS=$(( (vc_t1 - vc_t0) * 10 ))
  export VRC_WALL_MS

  if [ -n "$vc_mark" ] && kernel_log_since "$vc_mark" "$vc_out/$vc_name.kernel.log" 2>/dev/null; then
    kernel_log_filter_faults "$vc_out/$vc_name.kernel.log" "$VRC_KERNEL_RE" >"$vc_out/$vc_name.faults.log" 2>/dev/null || true
  else
    : >"$vc_out/$vc_name.faults.log"
    log_warn "$vc_name: kernel log window unavailable, fault scan not applied"
  fi

  if [ "$vc_rc" -ne 0 ]; then
    log_info "$vc_name: gst-launch rc=$vc_rc, last log lines:"
    tail -n 12 "$vc_log" | while IFS= read -r vc_l; do log_info "  $vc_l"; done
    VRC_REASON="$vc_name: gst-launch failed rc=$vc_rc (${vc_w}x${vc_h} $vc_codec $vc_mode)"
    if grep -qi 'not-negotiated\|could not negotiate' "$vc_log"; then
      VRC_REASON="$VRC_REASON: caps negotiation failed (see $vc_log)"
    fi
    return 1
  fi
  if grep -Eq '^(ERROR|WARNING: from element .*(error|Internal data stream error))|Internal data stream error' "$vc_log"; then
    log_info "$vc_name: pipeline error lines:"
    grep -E 'ERROR|Internal data stream error' "$vc_log" | head -n 8 | while IFS= read -r vc_l; do log_info "  $vc_l"; done
    VRC_REASON="$vc_name: pipeline reported an error although gst-launch exited 0"
    return 1
  fi
  if [ -s "$vc_out/$vc_name.faults.log" ]; then
    log_info "$vc_name: kernel fault blocks attributed to $VRC_KERNEL_RE:"
    head -n 40 "$vc_out/$vc_name.faults.log" | while IFS= read -r vc_l; do log_info "  $vc_l"; done
    VRC_REASON="$vc_name: kernel fault in the codec driver during the encode"
    return 1
  fi

  vc_an=$(vrc_analyze "$vc_log" "$vc_fps")
  vc_sum=$(printf '%s\n' "$vc_an" | sed -n 's/^SUM //p')
  printf '%s\n' "$vc_an" >"$vc_out/$vc_name.analysis"
  VRC_FRAMES=$(vrc_field "$vc_sum" frames)
  vc_bytes=$(vrc_field "$vc_sum" bytes)
  vc_keys=$(vrc_field "$vc_sum" keys)
  vc_first=$(vrc_field "$vc_sum" firstkey)
  vc_gap=$(vrc_field "$vc_sum" maxgap)
  : "${VRC_FRAMES:=0}" "${vc_bytes:=0}" "${vc_keys:=0}" "${vc_first:=0}" "${vc_gap:=0}"
  log_info "$vc_name: per-second bitrate (second, bits, complete):"
  printf '%s\n' "$vc_an" | sed -n 's/^WIN //p' | head -n 20 | while IFS= read -r vc_l; do log_info "  $vc_l"; done
  if [ "$(printf '%s\n' "$vc_an" | grep -c '^WIN ')" -gt 20 ]; then
    log_info "  ... truncated, full table in $vc_out/$vc_name.analysis"
  fi

  if [ "$VRC_FRAMES" -ne "$vc_frames" ]; then
    VRC_REASON="$vc_name: $VRC_FRAMES access units for $vc_frames input frames ($vc_fps fps x ${vc_dur}s): frame loss or duplication"
    return 1
  fi
  VRC_AVG_BPS=$((vc_bytes * 8 * vc_fps / VRC_FRAMES))
  VRC_MAX_WIN_BPS=$(printf '%s\n' "$vc_an" | awk '$1 == "WIN" && $4 == 1 && $3 > m { m = $3 } END { print m + 0 }')
  log_info "$vc_name: frames=$VRC_FRAMES bytes=$vc_bytes avg=${VRC_AVG_BPS}bps max_1s_window=${VRC_MAX_WIN_BPS}bps keys=$vc_keys first_key=$vc_first max_key_gap=$vc_gap target=${vc_rate}bps"

  case "$vc_mode" in
    cbr)
      vc_tol="${VRC_CBR_TOL_PCT:-10}"
      vc_dev=$((VRC_AVG_BPS - vc_rate))
      [ "$vc_dev" -lt 0 ] && vc_dev=$((0 - vc_dev))
      if [ $((vc_dev * 100)) -gt $((vc_rate * vc_tol)) ]; then
        VRC_REASON="$vc_name: CBR average ${VRC_AVG_BPS}bps is not within ${vc_tol}% of ${vc_rate}bps"
        return 1
      fi
      ;;
    vbr)
      vc_tol="${VRC_VBR_TOL_PCT:-20}"
      if [ $((VRC_AVG_BPS * 100)) -gt $((vc_rate * (100 + vc_tol))) ]; then
        VRC_REASON="$vc_name: VBR average ${VRC_AVG_BPS}bps exceeds target ${vc_rate}bps + ${vc_tol}%"
        return 1
      fi
      ;;
    mbr)
      vc_tol="${VRC_MBR_TOL_PCT:-0}"
      if [ $((VRC_MAX_WIN_BPS * 100)) -gt $((vc_rate * (100 + vc_tol))) ]; then
        VRC_REASON="$vc_name: MBR 1 s window ${VRC_MAX_WIN_BPS}bps exceeds the maximum ${vc_rate}bps + ${vc_tol}%"
        return 1
      fi
      ;;
  esac

  # Profile and level as the parser read them from the stream.
  if [ -n "$vc_prof" ]; then
    vc_gp=$(vrc_parser_caps_field "$vc_log" profile)
    vc_ok=0
    case "$vc_ptok:$vc_gp" in
      constrained-baseline:constrained-baseline|constrained-baseline:baseline) vc_ok=1 ;;
      *) [ "$vc_ptok" = "$vc_gp" ] && vc_ok=1 ;;
    esac
    log_info "$vc_name: profile requested=$vc_ptok parsed=${vc_gp:-none}"
    if [ "$vc_ok" -ne 1 ]; then
      VRC_REASON="$vc_name: stream profile '${vc_gp:-none}' differs from requested '$vc_ptok'"
      return 1
    fi
  fi
  if [ -n "$vc_level" ]; then
    vc_gl=$(vrc_parser_caps_field "$vc_log" level)
    log_info "$vc_name: level requested=$vc_level parsed=${vc_gl:-none}"
    if [ "$vc_gl" != "$vc_level" ]; then
      VRC_REASON="$vc_name: stream level '${vc_gl:-none}' differs from requested '$vc_level'"
      return 1
    fi
  fi
  if [ -n "$vc_gop" ] && [ "${VRC_CHECK_GOP:-1}" = 1 ]; then
    vc_minkeys=$((vc_frames / vc_gop))
    [ "$vc_minkeys" -lt 1 ] && vc_minkeys=1
    if [ "$vc_first" -ne 1 ]; then
      VRC_REASON="$vc_name: first access unit is not a key frame"
      return 1
    fi
    if [ "$vc_keys" -lt "$vc_minkeys" ] || [ "$vc_gap" -gt "$vc_gop" ]; then
      VRC_REASON="$vc_name: GOP $vc_gop: $vc_keys key frames (need >= $vc_minkeys), longest key-to-key gap $vc_gap (limit $vc_gop)"
      return 1
    fi
  fi

  if [ "${VRC_VERIFY:-${VIDEO_VERIFY:-off}}" = on ]; then
    if video_verify_active 2>/dev/null; then
      if ! gstreamer_verify_encode "$vc_name" "$vc_file" "$vc_w" "$vc_h" "$vc_frames" "$vc_fps" "$vc_out"; then
        VRC_REASON="$vc_name: decode-back verification failed (see log above)"
        return 1
      fi
    else
      log_warn "$vc_name: VIDEO_VERIFY=on but ffmpeg is unavailable, decode-back skipped"
    fi
  fi
  rm -f "$vc_file"
  VRC_REASON="$vc_name: ${VRC_FRAMES} frames, avg ${VRC_AVG_BPS}bps (target ${vc_rate}bps $vc_mode)"
  return 0
}

# vrc_parse_case <spec>: spec is codec:res:fps:mode:bitrate[:profile[:level[:gop]]].
# Sets VRC_C_CODEC, _RES, _FPS, _MODE, _RATE, _PROF, _LEVEL, _GOP. Returns 1
# on a malformed spec.
vrc_parse_case() {
  vpc_old_ifs="$IFS"
  IFS=:
  # shellcheck disable=SC2086
  set -- $1
  IFS="$vpc_old_ifs"
  [ $# -ge 5 ] || return 1
  VRC_C_CODEC="$1"; VRC_C_RES="$2"; VRC_C_FPS="$3"; VRC_C_MODE="$4"; VRC_C_RATE="$5"
  VRC_C_PROF="${6:-}"; VRC_C_LEVEL="${7:-}"; VRC_C_GOP="${8:-}"
  case "$VRC_C_MODE" in
    cbr|vbr|mbr) ;;
    *) return 1 ;;
  esac
  return 0
}

# vrc_run_matrix <cases (space or comma separated)> <duration> <outdir>
# Runs every spec through vrc_run_case and records PASS/FAIL/SKIP with
# test_result_record. Returns 0.
vrc_run_matrix() {
  vm_cases=$(printf '%s' "$1" | tr ',' ' ')
  vm_dur="$2"
  vm_out="$3"
  vm_n=0
  for vm_spec in $vm_cases; do
    vm_n=$((vm_n + 1))
    if ! vrc_parse_case "$vm_spec"; then
      test_result_record FAIL "case '$vm_spec' malformed: need codec:res:fps:cbr|vbr|mbr:bitrate[:profile[:level[:gop]]]"
      continue
    fi
    vm_name=$(printf '%s' "${VRC_C_CODEC}_${VRC_C_RES}_${VRC_C_FPS}_${VRC_C_MODE}_${VRC_C_RATE}${VRC_C_PROF:+_$VRC_C_PROF}" | tr -c 'A-Za-z0-9_\n' '_')
    vrc_run_case "$vm_name" "$VRC_C_CODEC" "$VRC_C_RES" "$VRC_C_FPS" "$VRC_C_MODE" \
      "$VRC_C_RATE" "$VRC_C_PROF" "$VRC_C_LEVEL" "$VRC_C_GOP" "$vm_dur" "$vm_out"
    vm_rc=$?
    case "$vm_rc" in
      0) test_result_record PASS "$VRC_REASON" ;;
      2) test_result_record SKIP "$VRC_REASON" ;;
      *) test_result_record FAIL "$VRC_REASON" ;;
    esac
  done
  if [ "$vm_n" -eq 0 ]; then
    test_result_record FAIL "no cases selected"
  fi
  return 0
}
