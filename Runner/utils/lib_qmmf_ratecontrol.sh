#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runner/utils/lib_qmmf_ratecontrol.sh
#
# Helpers for camera-sourced rate-control encode suites: qtiqmmfsrc into
# v4l2h264enc or v4l2h265enc with CBR, VBR or MBR settings. A pipeline carries
# one identity element (silent=false) after the camera and one after the
# encoder. gst-launch -v prints one "last-message" line per buffer with its
# size and timestamp, so the console log alone gives the camera frame count,
# delivered rate and timestamp gaps, and the encoded frame count and bitrate.
#
# Needs functestlib.sh, lib_gstreamer.sh and lib_video.sh sourced first.
# POSIX sh; every variable is prefixed qrc_ or QRC_.

# The QRC_M_* measurements and QRC_VERDICT are read by the suites.
# shellcheck disable=SC2034

# Thresholds. They are parameters of the suites; the defaults are initial
# values that the first LAVA runs have to confirm (see the suite README).
QRC_FPS_MIN_PCT="${QRC_FPS_MIN_PCT:-95}"        # delivered fps >= this % of requested
QRC_FRAME_MIN_PCT="${QRC_FRAME_MIN_PCT:-95}"    # encoded frames >= this % of camera frames
QRC_GAP_FACTOR="${QRC_GAP_FACTOR:-2}"           # gap = timestamp step > N frame periods
QRC_WARMUP_FRAMES="${QRC_WARMUP_FRAMES:-5}"     # first camera steps ignored (3A start)
QRC_BR_HIGH_PCT="${QRC_BR_HIGH_PCT:-30}"        # average bitrate <= target + this %
QRC_CBR_LOW_PCT="${QRC_CBR_LOW_PCT:-50}"        # CBR average bitrate >= target - this %
QRC_STARTUP_SECS="${QRC_STARTUP_SECS:-15}"      # camera start allowance on top of DURATION
QRC_PROBE_SECS="${QRC_PROBE_SECS:-10}"          # bound of one probe pipeline
QRC_MEASURE_ONLY="${QRC_MEASURE_ONLY:-0}"       # 1: threshold misses are measurements, not FAIL
QRC_KEEP_OUTPUT="${QRC_KEEP_OUTPUT:-0}"         # 1: keep the encoded files
QRC_FAULT_RE="${QRC_FAULT_RE:-iris|venus|vidc|video-codec|camx|camss|qcom-cam|csid|csiphy|msm_cam}"
QRC_FIT_RANGE="${QRC_FIT_RANGE:-auto}"          # auto: fit sizes to the camera range; explicit: SKIP outside it
QRC_CAM_SERVICES="${QRC_CAM_SERVICES:-qti-cam-server cam-server}"

# Camera video range read from the qtiqmmfsrc video_%u template (empty: unknown).
QRC_MIN_W=""; QRC_MAX_W=""; QRC_MIN_H=""; QRC_MAX_H=""; QRC_MAX_FPS=""
QRC_CAM_FORMATS=""
QRC_FIT_NOTE=""
QRC_KFAULT_FIRST=""
QRC_SENSOR_OK=0
QRC_SENSOR_ABSENT=0
QRC_TIME_SYNC_WAIT="${QRC_TIME_SYNC_WAIT:-20}"

QRC_VERDICT=""
QRC_REASON=""
QRC_M_FPS_X100=0
QRC_M_BPS=0
QRC_M_DEV_X10=0
QRC_M_MAXGAP_MS=0
QRC_M_FRAMES_C=0
QRC_M_FRAMES_E=0

# qrc_is_uint <value>: true for a non-empty decimal number.
qrc_is_uint() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

# qrc_size <name|WxH>: print "<width> <height>". Names: qcif qvga cif vga
# 720p 1080p 4k (uhd, 2160p). Returns 1 for anything else.
qrc_size() {
  qs_in=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$qs_in" in
    qcif) printf '%s %s\n' 176 144 ;;
    qvga) printf '%s %s\n' 320 240 ;;
    cif) printf '%s %s\n' 352 288 ;;
    vga|480p) printf '%s %s\n' 640 480 ;;
    720p|hd) printf '%s %s\n' 1280 720 ;;
    1080p|fhd) printf '%s %s\n' 1920 1080 ;;
    4k|uhd|2160p) printf '%s %s\n' 3840 2160 ;;
    *x*)
      qs_w=${qs_in%%x*}
      qs_h=${qs_in#*x}
      qrc_is_uint "$qs_w" || return 1
      qrc_is_uint "$qs_h" || return 1
      [ "$qs_w" -gt 0 ] && [ "$qs_h" -gt 0 ] || return 1
      printf '%s %s\n' "$qs_w" "$qs_h"
      ;;
    *) return 1 ;;
  esac
}

# qrc_inspect_range <inspect-file> <field>: print "MIN MAX" of an integer or
# fraction field (width, height, framerate) of the first video/x-raw structure
# of the qtiqmmfsrc 'video_%u' SRC template in saved gst-inspect-1.0 output. A
# range "[ 64, 640 ]", a list "{ 640, 1280 }" and a single value are read; a
# fraction is rounded down. For the field "format" the listed formats are
# printed, space separated. Prints nothing when the template or field is absent.
qrc_inspect_range() {
  awk -v field="$2" -v q="'" '
    function num(x, p) {
      if (index(x, "/") > 0) {
        split(x, p, "/")
        return (p[2] + 0 > 0) ? int(p[1] / p[2]) : 0
      }
      return int(x)
    }
    /^[ \t]+(SRC|SINK) template:/ { intmpl = (index($0, q "video_%u" q) > 0); instruct = 0; next }
    !intmpl { next }
    /^[ \t]+[a-z]+\/[a-zA-Z0-9.+-]+/ {
      if (seen) exit
      s = $1
      sub(/\(.*$/, "", s)
      instruct = (s == "video/x-raw")
      if (instruct) seen = 1
      next
    }
    instruct && $1 == field ":" {
      v = $0
      sub(/^[^:]*:[ \t]*/, "", v)
      gsub(/\([a-z]+\)/, "", v)
      gsub(/[][{} \t]/, "", v)
      if (field == "format") {
        gsub(/,/, " ", v)
        if (v != "") print v
        exit
      }
      n = split(v, b, ",")
      lo = ""; hi = ""
      for (i = 1; i <= n; i++) {
        if (b[i] == "") continue
        x = num(b[i])
        if (lo == "" || x < lo) lo = x
        if (hi == "" || x > hi) hi = x
      }
      if (lo != "") print lo, hi
      exit
    }
  ' "$1" 2>/dev/null
}

# qrc_camera_range <dir> <label>: read the width, height and frame-rate range
# that qtiqmmfsrc accepts. Its video_%u template is built at class init from the
# cameras the camera service enumerated, so a size outside it cannot link.
# Sets QRC_MIN_W QRC_MAX_W QRC_MIN_H QRC_MAX_H QRC_MAX_FPS (empty when unknown)
# and prints them with the camera service "RAW range" / "Max FPS" lines.
# Always returns 0.
qrc_camera_range() {
  QRC_MIN_W=""; QRC_MAX_W=""; QRC_MIN_H=""; QRC_MAX_H=""; QRC_MAX_FPS=""; QRC_CAM_FORMATS=""
  mkdir -p "$1" 2>/dev/null || true
  qcr_f="$1/qtiqmmfsrc-inspect.txt"
  if ! gstreamer_run_bounded "${GST_PROBE_TIMEOUT:-60}" TERM "$GSTINSPECT" qtiqmmfsrc >"$qcr_f" 2>"$qcr_f.err"; then
    log_info "$2: $GSTINSPECT qtiqmmfsrc failed ($(head -n 1 "$qcr_f.err" 2>/dev/null)), stream sizes are not checked against the camera range"
    return 0
  fi
  qcr_r=$(qrc_inspect_range "$qcr_f" width)
  [ -n "$qcr_r" ] && QRC_MIN_W=${qcr_r% *} && QRC_MAX_W=${qcr_r#* }
  qcr_r=$(qrc_inspect_range "$qcr_f" height)
  [ -n "$qcr_r" ] && QRC_MIN_H=${qcr_r% *} && QRC_MAX_H=${qcr_r#* }
  qcr_r=$(qrc_inspect_range "$qcr_f" framerate)
  [ -n "$qcr_r" ] && QRC_MAX_FPS=${qcr_r#* }
  QRC_CAM_FORMATS=$(qrc_inspect_range "$qcr_f" format)
  if qrc_range_known; then
    log_info "$2: qtiqmmfsrc video range: $(qrc_range_text) formats: ${QRC_CAM_FORMATS:-not listed} (fit-range=$QRC_FIT_RANGE)"
  else
    log_info "$2: qtiqmmfsrc video range: not found in the video_%u template ($qcr_f), stream sizes are not checked against it"
  fi
  if command -v journalctl >/dev/null 2>&1; then
    for qcr_u in $QRC_CAM_SERVICES; do
      gstreamer_run_bounded 10 TERM journalctl --no-pager -b -u "$qcr_u" 2>/dev/null |
        grep -E 'RAW range|Max FPS|YUV range' | tail -n 8 |
        while IFS= read -r qcr_l; do log_info "$2: [$qcr_u] $qcr_l"; done
    done
  fi
  return 0
}

# qrc_range_text: the camera range as "WminxHmin..WmaxxHmax @<=F fps".
qrc_range_text() {
  printf '%sx%s..%sx%s @<=%s fps' "${QRC_MIN_W:-?}" "${QRC_MIN_H:-?}" "${QRC_MAX_W:-?}" "${QRC_MAX_H:-?}" "${QRC_MAX_FPS:-?}"
}

# qrc_range_known: true when the maximum width and height were read from the
# qtiqmmfsrc video_%u template.
qrc_range_known() {
  [ -n "$QRC_MAX_W" ] && [ -n "$QRC_MAX_H" ]
}

# qrc_format_name <nv12|ubwc>: the raw format name qtiqmmfsrc advertises.
qrc_format_name() {
  case "$1" in
    ubwc) printf 'NV12_Q08C' ;;
    *) printf 'NV12' ;;
  esac
}

# qrc_offer_class <format> <w> <h> <fps>: whether the qtiqmmfsrc video_%u
# template advertises the stream. 0: the range was read and the size and rate
# lie inside it, and the format is listed (or no format list was read); 1: the
# template does not advertise it (QRC_OFFER_TEXT says why); 2: the range was
# not read, so whether the camera offers the stream is unknown.
qrc_offer_class() {
  QRC_OFFER_TEXT=""
  qrc_range_known || return 2
  if ! qrc_in_range "$2" "$3" "$4"; then
    QRC_OFFER_TEXT="${2}x${3}@${4} is outside the qtiqmmfsrc video range $(qrc_range_text)"
    return 1
  fi
  qoc_fmt=$(qrc_format_name "$1")
  if [ -n "$QRC_CAM_FORMATS" ]; then
    case " $QRC_CAM_FORMATS " in
      *" $qoc_fmt "*) ;;
      *)
        QRC_OFFER_TEXT="format $qoc_fmt is not in the qtiqmmfsrc video_%u formats ($QRC_CAM_FORMATS)"
        return 1
        ;;
    esac
  fi
  QRC_OFFER_TEXT="$qoc_fmt ${2}x${3}@${4} is inside the advertised qtiqmmfsrc video range $(qrc_range_text) and formats (${QRC_CAM_FORMATS:-not listed})"
  return 0
}

# qrc_in_range <w> <h> <fps>: true when the stream fits the camera range. A
# bound that was not read is not checked.
qrc_in_range() {
  [ -z "$QRC_MIN_W" ] || [ "$1" -ge "$QRC_MIN_W" ] || return 1
  [ -z "$QRC_MAX_W" ] || [ "$1" -le "$QRC_MAX_W" ] || return 1
  [ -z "$QRC_MIN_H" ] || [ "$2" -ge "$QRC_MIN_H" ] || return 1
  [ -z "$QRC_MAX_H" ] || [ "$2" -le "$QRC_MAX_H" ] || return 1
  [ -z "$QRC_MAX_FPS" ] || [ "$QRC_MAX_FPS" -le 0 ] || [ "$3" -le "$QRC_MAX_FPS" ] || return 1
  return 0
}

# qrc_fit_stream <w> <h> <fps> [<avoid-WxH>]: print "<w> <h> <fps>" that fits
# the camera range. A fitting stream is kept (unless it is <avoid-WxH>, so two
# outputs of one camera keep different sizes); otherwise the fps is capped to
# the camera maximum and the largest standard size (2160p, 1080p, 720p, VGA,
# QVGA, QCIF) no larger than requested that fits is taken, then any standard
# size that fits. Returns 1 when none fits.
qrc_fit_stream() {
  qfs_w="$1"; qfs_h="$2"; qfs_fps="$3"; qfs_avoid="${4:-}"
  if [ -n "$QRC_MAX_FPS" ] && [ "$QRC_MAX_FPS" -gt 0 ] && [ "$qfs_fps" -gt "$QRC_MAX_FPS" ]; then
    qfs_fps=$QRC_MAX_FPS
  fi
  if [ "${qfs_w}x${qfs_h}" != "$qfs_avoid" ] && qrc_in_range "$qfs_w" "$qfs_h" "$qfs_fps"; then
    printf '%s %s %s\n' "$qfs_w" "$qfs_h" "$qfs_fps"
    return 0
  fi
  for qfs_pass in smaller any; do
    # test matrix: candidate sizes, each one checked against the camera range read from the DUT
    for qfs_std in 3840x2160 1920x1080 1280x720 640x480 320x240 176x144; do
      qfs_sw=${qfs_std%x*}
      qfs_sh=${qfs_std#*x}
      [ "$qfs_std" = "$qfs_avoid" ] && continue
      if [ "$qfs_pass" = smaller ] && { [ "$qfs_sw" -gt "$qfs_w" ] || [ "$qfs_sh" -gt "$qfs_h" ]; }; then
        continue
      fi
      if qrc_in_range "$qfs_sw" "$qfs_sh" "$qfs_fps"; then
        printf '%s %s %s\n' "$qfs_sw" "$qfs_sh" "$qfs_fps"
        return 0
      fi
    done
  done
  return 1
}

# qrc_fit_current <label> [<avoid-WxH>]: fit the parsed case (C_W C_H C_FPS
# C_BITRATE) to the camera range. With QRC_FIT_RANGE=auto a case outside the
# range takes the fitted size and rate, and its bitrate is scaled by the pixel
# rate ratio (at least 64000 bit/s); the change is printed and kept in
# QRC_FIT_NOTE. With explicit, or when nothing fits, returns 2 with QRC_REASON
# naming the range (the camera does not offer the stream). <avoid-WxH> (a
# second output of the same camera session whose fitted size collided with the
# first) is only applied when the range was read; a stream that is kept in
# range but clashes with it is reported as the clash, not as "not offered".
qrc_fit_current() {
  QRC_FIT_NOTE=""
  qfc_lab="$1"
  qfc_avoid="${2:-}"
  qrc_range_known || qfc_avoid=""
  if [ "${C_W}x${C_H}" != "$qfc_avoid" ] && qrc_in_range "$C_W" "$C_H" "$C_FPS"; then
    return 0
  fi
  if [ "$QRC_FIT_RANGE" != auto ]; then
    if [ "${C_W}x${C_H}" = "$qfc_avoid" ] && qrc_in_range "$C_W" "$C_H" "$C_FPS"; then
      QRC_REASON="${C_W}x${C_H}@${C_FPS} has the same size as the other output of this camera session (fit-range explicit)"
    else
      QRC_REASON="the camera does not offer ${C_W}x${C_H}@${C_FPS}: qtiqmmfsrc video range is $(qrc_range_text) (fit-range explicit)"
    fi
    return 2
  fi
  qfc_fit=$(qrc_fit_stream "$C_W" "$C_H" "$C_FPS" "$qfc_avoid") || {
    QRC_REASON="no standard stream size fits the qtiqmmfsrc video range $(qrc_range_text) for ${C_W}x${C_H}@${C_FPS}"
    return 2
  }
  # shellcheck disable=SC2086
  set -- $qfc_fit
  qfc_br=$(awk -v b="$C_BITRATE" -v a="$((C_W * C_H * C_FPS))" -v n="$(($1 * $2 * $3))" \
    'BEGIN { v = b * n / a; if (v < 64000) v = 64000; printf "%.0f", v }')
  QRC_FIT_NOTE="fitted ${C_W}x${C_H}@${C_FPS} ${C_BITRATE}bps to ${1}x${2}@${3} ${qfc_br}bps (camera range $(qrc_range_text))"
  log_info "$qfc_lab: $QRC_FIT_NOTE"
  C_W=$1; C_H=$2; C_FPS=$3; C_BITRATE=$qfc_br; C_RES="${1}x${2}"
  return 0
}

# qrc_sensor_evidence <dir> <label>: print the camera sensor probe results of
# the current boot (camera-driver cam_sensor "Probe success for" / "Probe failed
# for", CCI NACK lines), the last camera driver lines and the camera service
# journal tail. The probes run when the camera service starts; the console
# drops INFO lines after early boot, so they are read from the kernel log.
# Sets QRC_SENSOR_EVIDENCE. 0: a sensor answered, 1: probes ran and none
# answered, 2: no probe line in the kernel log. Sets QRC_SENSOR_OK (unique
# sensors that probed successfully) and QRC_SENSOR_ABSENT=1 when every failed
# probe NACKed on CCI within its own probe and no regulator or power failure
# was logged (qrc_sensor_nack_all); on return 0 this also holds with no failed
# probe at all. It is the only failed-probe case the callers SKIP as hardware
# absent.
qrc_sensor_evidence() {
  mkdir -p "$1" 2>/dev/null || true
  qse_f="$1/camera-driver.log"
  get_kernel_log 2>/dev/null | grep -E 'CAM_(ERR|WARN)|CAM-SENSOR|CAM-CCI|Probe (success|failed) for|read id|regulator|power' |
    grep -iE 'cam|cci|sensor|Probe (success|failed) for' >"$qse_f"
  qse_ok=$(grep -c 'Probe success for' "$qse_f" 2>/dev/null)
  qse_bad=$(grep -c 'Probe failed for' "$qse_f" 2>/dev/null)
  log_info "$2: camera sensor probes of the current boot: ${qse_ok:-0} succeeded, ${qse_bad:-0} failed"
  grep -E 'Probe (failed|success) for|NACK ERROR|ERROR with Slave|read id|regulator|power' "$qse_f" 2>/dev/null | head -n 32 |
    while IFS= read -r qse_l; do log_info "$2: [camera-probe] $qse_l"; done
  log_info "$2: camera driver lines of the current boot (last 15 of $(wc -l <"$qse_f" | tr -d ' ')):"
  tail -n 15 "$qse_f" | while IFS= read -r qse_l; do log_info "$2: [camera-driver] $qse_l"; done
  if command -v journalctl >/dev/null 2>&1; then
    for qse_u in $QRC_CAM_SERVICES; do
      gstreamer_run_bounded 10 TERM journalctl --no-pager -b -u "$qse_u" -n 20 2>/dev/null |
        grep -v -- '-- No entries --' | while IFS= read -r qse_l; do log_info "$2: [$qse_u] $qse_l"; done
    done
  fi
  QRC_SENSOR_OK=$(sed -n 's/^.*Probe success for \([^,]*\),.*$/\1/p' "$qse_f" | sed 's/[[:space:]]*$//' | sort -u | grep -c .)
  QRC_SENSOR_ABSENT=0
  if [ "${qse_ok:-0}" -gt 0 ]; then
    QRC_SENSOR_EVIDENCE="$(grep 'Probe success for' "$qse_f" | sed 's/^.*\(Probe success for[^,]*, *slave_addr:[^, ]*\).*$/\1/' | sort -u | head -n 4 | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
    qrc_sensor_nack_all "$qse_f" "$2" any && QRC_SENSOR_ABSENT=1
    return 0
  fi
  if [ "${qse_bad:-0}" -gt 0 ]; then
    QRC_SENSOR_EVIDENCE=$(grep 'Probe failed for' "$qse_f" | sed -n 's/^.*Probe failed for \([^,]*, *slave_addr:[^, ]*\).*$/\1/p' |
      sort -u | head -n 8 | tr '\n' ';' | sed 's/;$//; s/;/; /g')
    [ -n "$QRC_SENSOR_EVIDENCE" ] || QRC_SENSOR_EVIDENCE="$qse_bad failed probes"
    qrc_sensor_nack_all "$qse_f" "$2" && QRC_SENSOR_ABSENT=1
    return 1
  fi
  QRC_SENSOR_EVIDENCE="no cam_sensor probe line in the kernel log of this boot"
  return 2
}

# qrc_sensor_nack_all <camera-driver-log> <label> [any]: true when no device answers
# at the address of any sensor the camera service probed. The log is walked in
# order and each "Probe failed for <sensor> slot:N, slave_addr:A" is paired only
# with a CCI "ERROR with Slave A" logged inside its own probe (after the
# previous probe result line), so a NACK of one sensor never covers another
# sensor at the same address on a different CCI master. It needs at least one
# failed probe (none needed with "any", used when a probe succeeded), every
# failed probe paired this way, and no camera regulator or power failure line. Each probe and the line that decided it are printed. A
# probe without a parseable address, one that ACKed (read id mismatch, no
# NACK in its probe) or a power failure returns 1.
qrc_sensor_nack_all() {
  qsn_rc=0
  qsn_pw='fail|error|unable|timeout|rc *[=:]? *-[0-9]'
  if grep -iE 'regulator|power' "$1" 2>/dev/null | grep -iqE "$qsn_pw"; then
    log_info "$2: camera regulator/power failure lines found, not a no-device signature:"
    grep -iE 'regulator|power' "$1" | grep -iE "$qsn_pw" | head -n 6 |
      while IFS= read -r qsn_l; do log_info "$2: [camera-power] $qsn_l"; done
    qsn_rc=1
  fi
  awk '
    function reset() { split("", nack) }
    BEGIN { reset(); bad = 0; paired = 0 }
    /ERROR with Slave 0x[0-9a-fA-F]/ {
      a = $0; sub(/^.*ERROR with Slave /, "", a); sub(/[^0-9a-fA-Fx].*$/, "", a)
      c = $0; sub(/^.*CCI/, "CCI", c); sub(/[ \t]+$/, "", c)
      nack[tolower(a)] = c
      next
    }
    /Probe success for/ { reset(); next }
    /Probe failed for/ {
      bad++
      v = $0; sub(/^.*Probe failed for /, "", v)
      name = v; sub(/,.*$/, "", name); sub(/[ \t]+$/, "", name)
      addr = ""
      if (match(v, /slave_addr: *0x[0-9a-fA-F]+/)) {
        addr = substr(v, RSTART, RLENGTH); sub(/^slave_addr: */, "", addr); addr = tolower(addr)
      }
      if (addr == "") printf "NOADDR %s: probe line without slave_addr, absence not shown\n", name
      else if (addr in nack) { printf "NACK %s slave_addr:%s: NACK (%s)\n", name, addr, nack[addr]; paired++ }
      else printf "ACK %s slave_addr:%s: no NACK in its probe, ACKed or failed elsewhere\n", name, addr
      reset()
      next
    }
    END { printf "SUMMARY %d %d\n", bad, paired }
  ' "$1" >"$1.pairs"
  while IFS= read -r qsn_l; do
    case "$qsn_l" in
      SUMMARY*) ;;
      NACK*) log_info "$2: sensor ${qsn_l#NACK }" ;;
      *) log_info "$2: sensor ${qsn_l#* }"; qsn_rc=1 ;;
    esac
  done <"$1.pairs"
  qsn_sum=$(grep '^SUMMARY ' "$1.pairs" | tail -n 1)
  qsn_sum=${qsn_sum#SUMMARY }
  qsn_bad=${qsn_sum% *}
  qsn_ok=${qsn_sum#* }
  log_info "$2: failed probes ${qsn_bad:-0}, paired with a NACK of their own probe ${qsn_ok:-0}"
  qsn_min=1
  [ "${3:-}" = any ] && qsn_min=0
  if [ "${qsn_bad:-0}" -lt "$qsn_min" ] || [ "${qsn_ok:-0}" -ne "${qsn_bad:-0}" ]; then
    qsn_rc=1
  fi
  return "$qsn_rc"
}

# qrc_codec_info <h264|h265>: set QRC_ENC, QRC_PARSE, QRC_CAPS_NAME.
qrc_codec_info() {
  case "$1" in
    h264) QRC_ENC=v4l2h264enc; QRC_PARSE=h264parse; QRC_CAPS_NAME=video/x-h264 ;;
    h265|hevc) QRC_ENC=v4l2h265enc; QRC_PARSE=h265parse; QRC_CAPS_NAME=video/x-h265 ;;
    *) return 1 ;;
  esac
}

# qrc_profile_valid <codec> <profile>
qrc_profile_valid() {
  case "$1:$2" in
    h264:baseline|h264:constrained-baseline|h264:main|h264:high) return 0 ;;
    h265:main|h265:main-10) return 0 ;;
    hevc:main|hevc:main-10) return 0 ;;
  esac
  return 1
}

# qrc_parse_case <codec:mode:res:fps:profile:bitrate:format>
# Set C_CODEC C_MODE C_RES C_FPS C_PROFILE C_BITRATE C_FORMAT C_W C_H.
# Returns 1 with QRC_REASON set when a field is invalid.
qrc_parse_case() {
  IFS=: read -r qpc_1 qpc_2 qpc_3 qpc_4 qpc_5 qpc_6 qpc_7 <<EOF
$1
EOF
  set -- "$qpc_1" "$qpc_2" "$qpc_3" "$qpc_4" "$qpc_5" "$qpc_6" "$qpc_7"
  C_CODEC="${1:-}"; C_MODE="${2:-}"; C_RES="${3:-}"; C_FPS="${4:-}"
  C_PROFILE="${5:-}"; C_BITRATE="${6:-}"; C_FORMAT="${7:-nv12}"
  case "$C_CODEC" in hevc) C_CODEC=h265 ;; esac
  qrc_codec_info "$C_CODEC" || { QRC_REASON="invalid codec '$C_CODEC' (h264|h265)"; return 1; }
  case "$C_MODE" in
    cbr|vbr|mbr) ;;
    *) QRC_REASON="invalid mode '$C_MODE' (cbr|vbr|mbr)"; return 1 ;;
  esac
  if ! qrc_is_uint "$C_FPS" || [ "$C_FPS" -le 0 ]; then
    QRC_REASON="invalid fps '$C_FPS'"
    return 1
  fi
  if ! qrc_is_uint "$C_BITRATE" || [ "$C_BITRATE" -le 0 ]; then
    QRC_REASON="invalid bitrate '$C_BITRATE'"
    return 1
  fi
  qrc_profile_valid "$C_CODEC" "$C_PROFILE" || { QRC_REASON="invalid profile '$C_PROFILE' for $C_CODEC"; return 1; }
  case "$C_FORMAT" in nv12|ubwc) ;; *) QRC_REASON="invalid format '$C_FORMAT' (nv12|ubwc)"; return 1 ;; esac
  qpc_wh=$(qrc_size "$C_RES") || { QRC_REASON="invalid resolution '$C_RES'"; return 1; }
  C_W=${qpc_wh% *}
  C_H=${qpc_wh#* }
  return 0
}

# qrc_caps <format> <w> <h> <fps>: raw caps of the camera output.
qrc_caps() {
  if [ "$1" = ubwc ]; then
    printf 'video/x-raw,format=NV12_Q08C,width=%s,height=%s,framerate=%s/1,interlace-mode=progressive,colorimetry=bt601' "$2" "$3" "$4"
  else
    printf 'video/x-raw,format=NV12,width=%s,height=%s,framerate=%s/1' "$2" "$3" "$4"
  fi
}

# qrc_controls <mode> <bitrate>: V4L2 extra-controls string. cbr and vbr set
# video_bitrate_mode 1 and 0; mbr is VBR with video_bitrate_peak at 1.5x the
# target (the V4L2 bitrate-mode enum has no separate maximum-bitrate mode that
# the iris driver maps, see iris_ctrls.c BITRATE, BITRATE_PEAK, BITRATE_MODE).
qrc_controls() {
  case "$1" in
    cbr) printf 'controls,video_bitrate=%s,video_bitrate_mode=1' "$2" ;;
    vbr) printf 'controls,video_bitrate=%s,video_bitrate_mode=0' "$2" ;;
    mbr) printf 'controls,video_bitrate=%s,video_bitrate_mode=0,video_bitrate_peak=%s' "$2" "$(($2 * 3 / 2))" ;;
    *) return 1 ;;
  esac
}

# qrc_branch <idx> <codec> <mode> <format> <w> <h> <fps> <profile> <bitrate> <outfile>
# Print the pipeline text that follows the camera source: caps, camera
# identity camN, queue, encoder, profile caps, encoder identity encN, parser
# parN, mp4mux and filesink.
qrc_branch() {
  qb_io=4
  [ "$4" = ubwc ] && qb_io=5
  qrc_codec_info "$2" || return 1
  qb_ctl=$(qrc_controls "$3" "$9") || return 1
  qb_caps=$(qrc_caps "$4" "$5" "$6" "$7")
  printf '%s ! identity name=cam%s silent=false ! queue ! %s extra-controls="%s" capture-io-mode=4 output-io-mode=%s ! %s,profile=%s ! identity name=enc%s silent=false ! %s name=par%s ! mp4mux ! filesink location=%s' \
    "$qb_caps" "$1" "$QRC_ENC" "$qb_ctl" "$qb_io" "$QRC_CAPS_NAME" "$8" "$1" "$QRC_PARSE" "$1" "${10}"
}

# qrc_pipeline_single <camera> <codec> <mode> <format> <w> <h> <fps> <profile> <bitrate> <outfile>
qrc_pipeline_single() {
  qps_cam="$1"
  shift
  qps_b=$(qrc_branch 0 "$@") || return 1
  printf 'qtiqmmfsrc camera=%s name=camsrc ! %s' "$qps_cam" "$qps_b"
}

# qrc_pipeline_camera_probe <camera> <format> <w> <h> <fps>
qrc_pipeline_camera_probe() {
  printf 'qtiqmmfsrc camera=%s name=camsrc ! %s ! identity name=cam0 silent=false ! fakesink' \
    "$1" "$(qrc_caps "$2" "$3" "$4" "$5")"
}

# qrc_pipeline_encoder_probe <codec> <mode> <w> <h> <fps> <profile> <bitrate>
# Encoder only, from videotestsrc, to tell an encoder that does not offer the
# profile or size from a camera that does not offer them.
qrc_pipeline_encoder_probe() {
  qrc_codec_info "$1" || return 1
  qpe_ctl=$(qrc_controls "$2" "$7") || return 1
  printf 'videotestsrc num-buffers=15 ! video/x-raw,format=NV12,width=%s,height=%s,framerate=%s/1 ! %s extra-controls="%s" capture-io-mode=4 output-io-mode=4 ! %s,profile=%s ! identity name=enc0 silent=false ! fakesink' \
    "$3" "$4" "$5" "$QRC_ENC" "$qpe_ctl" "$QRC_CAPS_NAME" "$6"
}

# qrc_run <console-log> <rc-file> <seconds> <pipeline>
# Run gst-launch bounded (INT first, so -e finishes the file, then KILL).
# Writes "<normalised rc> <raw rc>" to <rc-file>. Always returns 0.
qrc_run() {
  qr_log="$1"; qr_rcf="$2"; qr_secs="$3"; qr_pipe="$4"
  # shellcheck disable=SC2086
  gstreamer_run_bounded "$qr_secs" INT "$GSTBIN" $GSTLAUNCHFLAGS $qr_pipe >"$qr_log" 2>&1
  qr_r=$?
  printf '%s %s\n' "$qr_r" "${GST_BOUNDED_RAW_RC:-$qr_r}" >"$qr_rcf"
  return 0
}

# qrc_stream_stats <console-log> <identity-name> <fps> <warmup> <gap-factor>
# Print "<frames> <bytes> <first-ns> <last-ns> <maxstep-ns> <gaps> <backsteps>"
# from the identity "last-message" lines. A gap is a timestep above
# gap-factor frame periods; the first <warmup> steps are not judged.
qrc_stream_stats() {
  awk -v n="GstIdentity:$2:" -v fps="$3" -v warm="$4" -v gf="$5" '
    BEGIN { lim = gf * 1000000000 / fps; frames = 0 }
    index($0, n) && index($0, "last-message = chain") {
      s = $0
      b = 0
      if (match(s, /\([0-9]+ bytes/)) { b = substr(s, RSTART + 1, RLENGTH - 7) + 0 }
      if (!match(s, /pts: [0-9]+:[0-9]+:[0-9]+\.[0-9]+/)) { frames++; bytes += b; next }
      t = substr(s, RSTART + 5, RLENGTH - 5)
      split(t, a, ":")
      ns = ((a[1] * 60 + a[2]) * 60 + a[3]) * 1000000000
      frames++
      bytes += b
      if (!have) { first = ns; have = 1 }
      else {
        d = ns - last
        k++
        if (d < 0) back++
        if (k > warm) {
          if (d > maxd) maxd = d
          if (d > lim) gaps++
        }
      }
      last = ns
    }
    END { printf "%d %d %.0f %.0f %.0f %d %d\n", frames, bytes, first, last, maxd, gaps, back }
  ' "$1"
}

# qrc_parser_caps <console-log> <parser-name> <field>: last value of a
# "<field>=(type)value" in the parser source caps, e.g. profile.
qrc_parser_caps() {
  grep -E "Parse:$2\.GstPad:src: caps = " "$1" 2>/dev/null | tail -n 1 |
    sed -n "s/.*[ ,]$3=([a-z]*)\([^,;]*\).*/\1/p"
}

# qrc_kernel_check <mark> <outdir> <label>
# Print the fault blocks logged since <mark> that name the camera or codec
# paths. Returns 1 when there are attributed blocks, 0 when none, 2 when the
# kernel log could not be read (nothing is claimed about it).
qrc_kernel_check() {
  [ -n "$1" ] || { log_warn "$3: no kernel log mark, kernel faults not checked"; return 2; }
  mkdir -p "$2" 2>/dev/null || true
  kernel_log_since "$1" "$2/kernel-window.log" 2>/dev/null || { log_warn "$3: kernel log unreadable, kernel faults not checked"; return 2; }
  kernel_log_filter_faults "$2/kernel-window.log" "$QRC_FAULT_RE" >"$2/kernel-faults.log" 2>/dev/null || true
  qk_lines=$(wc -l <"$2/kernel-window.log" | tr -d ' ')
  qk_hits=$(wc -l <"$2/kernel-faults.log" 2>/dev/null | tr -d ' ')
  log_info "$3: kernel fault scan: source=kernel log since mark $1, window=${qk_lines:-0} lines, filter=kernel_log_filter_faults fault blocks naming '$QRC_FAULT_RE', benign patterns=none, counted lines=${qk_hits:-0}"
  QRC_KFAULT_FIRST=""
  if [ -s "$2/kernel-faults.log" ]; then
    QRC_KFAULT_FIRST=$(head -n 1 "$2/kernel-faults.log" | tr -s ' \t' '  ' | cut -c1-200)
    log_fail "$3: kernel fault blocks naming camera/codec paths, first counted line: $QRC_KFAULT_FIRST"
    head -n 60 "$2/kernel-faults.log" | while IFS= read -r qk_line; do log_info "  $qk_line"; done
    return 1
  fi
  log_info "$3: kernel log window ${qk_lines:-0} lines, no camera/codec fault block"
  return 0
}

# qrc_pipeline_error <console-log>: print the first pipeline error lines.
qrc_pipeline_error() {
  grep -E 'ERROR: |Internal data stream error|streaming stopped, reason|not-negotiated' "$1" 2>/dev/null | head -n 6
}

# qrc_camera_probe <camera> <format> <w> <h> <fps> <dir> <label>
# Stream the camera alone for QRC_PROBE_SECS. Returns 0 when frames arrived,
# 1 when none did (console tail printed).
qrc_camera_probe() {
  mkdir -p "$6" 2>/dev/null || true
  qcp_pipe=$(qrc_pipeline_camera_probe "$1" "$2" "$3" "$4" "$5")
  log_info "$7: camera probe: $qcp_pipe"
  qrc_run "$6/probe-console.log" "$6/probe-rc" "$QRC_PROBE_SECS" "$qcp_pipe"
  qcp_st=$(qrc_stream_stats "$6/probe-console.log" cam0 "$5" 0 "$QRC_GAP_FACTOR")
  qcp_frames=${qcp_st%% *}
  log_info "$7: camera probe frames=$qcp_frames rc=$(cat "$6/probe-rc" 2>/dev/null)"
  if [ "${qcp_frames:-0}" -ge 1 ] 2>/dev/null; then
    return 0
  fi
  qrc_pipeline_error "$6/probe-console.log" | while IFS= read -r qcp_l; do log_info "$7: probe: $qcp_l"; done
  tail -n 15 "$6/probe-console.log" 2>/dev/null | while IFS= read -r qcp_l; do log_info "$7: probe tail: $qcp_l"; done
  return 1
}

# qrc_encoder_probe <codec> <mode> <w> <h> <fps> <profile> <bitrate> <dir> <label>
# 0: encoder accepted profile and size, 1: it did not.
qrc_encoder_probe() {
  mkdir -p "$8" 2>/dev/null || true
  qep_pipe=$(qrc_pipeline_encoder_probe "$1" "$2" "$3" "$4" "$5" "$6" "$7") || return 1
  log_info "$9: encoder probe: $qep_pipe"
  qrc_run "$8/encprobe-console.log" "$8/encprobe-rc" "$QRC_PROBE_SECS" "$qep_pipe"
  qep_st=$(qrc_stream_stats "$8/encprobe-console.log" enc0 "$5" 0 "$QRC_GAP_FACTOR")
  qep_frames=${qep_st%% *}
  log_info "$9: encoder probe encoded frames=$qep_frames rc=$(cat "$8/encprobe-rc" 2>/dev/null)"
  [ "${qep_frames:-0}" -ge 1 ] 2>/dev/null && return 0
  qrc_pipeline_error "$8/encprobe-console.log" | while IFS= read -r qep_l; do log_info "$9: encoder probe: $qep_l"; done
  return 1
}

# qrc_discover <file> <log>: print "<codec> <width> <height> <seconds>" from
# gst-discoverer-1.0, empty when it is missing or fails.
qrc_discover() {
  command -v gst-discoverer-1.0 >/dev/null 2>&1 || return 1
  gstreamer_run_bounded "${GST_PROBE_TIMEOUT:-60}" TERM gst-discoverer-1.0 "$1" >"$2" 2>&1 || return 1
  qd_w=$(sed -n 's/^[[:space:]]*Width:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$2" | head -n 1)
  qd_h=$(sed -n 's/^[[:space:]]*Height:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$2" | head -n 1)
  qd_c=none
  grep -q 'H\.264' "$2" && qd_c=h264
  grep -q 'H\.265\|HEVC' "$2" && qd_c=h265
  qd_s=$(sed -n 's/.*Duration: \([0-9:.]*\).*/\1/p' "$2" | head -n 1 |
    awk -F: '{ if (NF == 3) printf "%d", $1 * 3600 + $2 * 60 + $3; else if (NF == 2) printf "%d", $1 * 60 + $2; else printf "%d", $1 }')
  printf '%s %s %s %s\n' "$qd_c" "${qd_w:-0}" "${qd_h:-0}" "${qd_s:-0}"
}

# qrc_evaluate <idx> <dir> <rc-file> <codec> <mode> <w> <h> <fps> <profile> <bitrate> <outfile> <label>
# Judge one stream of a finished run from its console log. Prints the
# measured values and every failed check. Sets QRC_VERDICT (PASS|FAIL),
# QRC_REASON and the QRC_M_* measurements. With QRC_MEASURE_ONLY=1 the
# threshold checks (rate, frame ratio, gaps, bitrate) are logged but do not
# fail; invalid runs (pipeline error, no frames, wrong profile, size or codec)
# still do.
qrc_evaluate() {
  qe_idx="$1"; qe_dir="$2"; qe_rcf="$3"; qe_codec="$4"; qe_mode="$5"
  qe_w="$6"; qe_h="$7"; qe_fps="$8"; qe_prof="$9"; qe_br="${10}"
  qe_out="${11}"; qe_lab="${12}"
  qe_log="$qe_dir/console.log"
  qe_fail=""
  qe_thr=""
  QRC_VERDICT=PASS
  QRC_REASON=""

  qe_rc="" ; qe_raw=""
  # shellcheck disable=SC2162
  read qe_rc qe_raw <"$qe_rcf" 2>/dev/null || true
  if [ -z "$qe_rc" ]; then
    qe_fail="$qe_fail; no exit status recorded"
  elif [ "$qe_raw" = 137 ]; then
    qe_fail="$qe_fail; pipeline hung and needed SIGKILL (raw rc 137)"
  elif [ "$qe_rc" != 0 ] && [ "$qe_rc" != "$GST_RC_TIMEDOUT" ]; then
    qe_fail="$qe_fail; gst-launch exit status $qe_rc"
  fi
  qe_err=$(qrc_pipeline_error "$qe_log")
  if [ -n "$qe_err" ]; then
    qe_fail="$qe_fail; pipeline error: $(printf '%s' "$qe_err" | head -n 1)"
    printf '%s\n' "$qe_err" | while IFS= read -r qe_l; do log_info "$qe_lab: console: $qe_l"; done
  fi

  qe_cs=$(qrc_stream_stats "$qe_log" "cam$qe_idx" "$qe_fps" "$QRC_WARMUP_FRAMES" "$QRC_GAP_FACTOR")
  # shellcheck disable=SC2086
  set -- $qe_cs
  qe_cf="$1"; qe_cfirst="$3"; qe_clast="$4"; qe_cmax="$5"; qe_cgaps="$6"; qe_cback="$7"
  qe_es=$(qrc_stream_stats "$qe_log" "enc$qe_idx" "$qe_fps" 0 "$QRC_GAP_FACTOR")
  # shellcheck disable=SC2086
  set -- $qe_es
  qe_ef="$1"; qe_ebytes="$2"; qe_efirst="$3"; qe_elast="$4"

  QRC_M_FRAMES_C="$qe_cf"
  QRC_M_FRAMES_E="$qe_ef"
  QRC_M_MAXGAP_MS=$((qe_cmax / 1000000))
  QRC_M_FPS_X100=0
  QRC_M_BPS=0
  QRC_M_DEV_X10=0
  qe_period=$((1000000000 / qe_fps))

  if [ "$qe_cf" -lt 2 ]; then
    qe_fail="$qe_fail; camera delivered $qe_cf frames"
  else
    qe_span=$((qe_clast - qe_cfirst))
    if [ "$qe_span" -gt 0 ]; then
      QRC_M_FPS_X100=$(( (qe_cf - 1) * 100000000000 / qe_span ))
    fi
    if [ "$QRC_M_FPS_X100" -lt $((qe_fps * QRC_FPS_MIN_PCT)) ]; then
      qe_thr="$qe_thr; delivered fps $((QRC_M_FPS_X100 / 100)).$((QRC_M_FPS_X100 % 100)) < ${QRC_FPS_MIN_PCT}% of ${qe_fps}"
    fi
    if [ "$qe_cgaps" -gt 0 ]; then
      qe_thr="$qe_thr; $qe_cgaps camera timestamp gaps above ${QRC_GAP_FACTOR} frame periods (max step ${QRC_M_MAXGAP_MS} ms, period $((qe_period / 1000000)) ms)"
    fi
    if [ "$qe_cback" -gt 0 ]; then
      qe_fail="$qe_fail; $qe_cback camera timestamps went backwards"
    fi
  fi

  if [ "$qe_ef" -lt 2 ]; then
    qe_fail="$qe_fail; encoder produced $qe_ef frames"
  else
    if [ "$((qe_ef * 100))" -lt "$((qe_cf * QRC_FRAME_MIN_PCT))" ]; then
      qe_thr="$qe_thr; encoded $qe_ef of $qe_cf camera frames (< ${QRC_FRAME_MIN_PCT}%)"
    fi
    qe_edur=$((qe_elast - qe_efirst + qe_period))
    QRC_M_BPS=$(awk -v b="$qe_ebytes" -v d="$qe_edur" 'BEGIN { printf "%.0f", b * 8 * 1000000000 / d }')
    QRC_M_DEV_X10=$(( (QRC_M_BPS - qe_br) * 1000 / qe_br ))
    qe_high=$((qe_br + qe_br * QRC_BR_HIGH_PCT / 100))
    if [ "$QRC_M_BPS" -gt "$qe_high" ]; then
      qe_thr="$qe_thr; $qe_mode bitrate $QRC_M_BPS above target $qe_br + ${QRC_BR_HIGH_PCT}% ($qe_high)"
    fi
    if [ "$qe_mode" = cbr ]; then
      qe_low=$((qe_br - qe_br * QRC_CBR_LOW_PCT / 100))
      if [ "$QRC_M_BPS" -lt "$qe_low" ]; then
        qe_thr="$qe_thr; cbr bitrate $QRC_M_BPS below target $qe_br - ${QRC_CBR_LOW_PCT}% ($qe_low)"
      fi
    fi
  fi

  qe_gp=$(qrc_parser_caps "$qe_log" "par$qe_idx" profile)
  qe_gw=$(qrc_parser_caps "$qe_log" "par$qe_idx" width)
  qe_gh=$(qrc_parser_caps "$qe_log" "par$qe_idx" height)
  if [ -z "$qe_gp" ]; then
    qe_fail="$qe_fail; parser reported no profile"
  elif [ "$qe_gp" != "$qe_prof" ]; then
    qe_fail="$qe_fail; profile $qe_gp, requested $qe_prof"
  fi
  if [ "$qe_gw" != "$qe_w" ] || [ "$qe_gh" != "$qe_h" ]; then
    qe_fail="$qe_fail; encoded size ${qe_gw:-?}x${qe_gh:-?}, requested ${qe_w}x${qe_h}"
  fi

  qe_dsc="n/a"
  if [ -f "$qe_out" ]; then
    qe_dsc=$(qrc_discover "$qe_out" "$qe_dir/discover$qe_idx.log" 2>/dev/null) || qe_dsc="n/a"
    if [ "$qe_dsc" != "n/a" ]; then
      # shellcheck disable=SC2086
      set -- $qe_dsc
      if [ "$1" != "$qe_codec" ] || [ "$2" != "$qe_w" ] || [ "$3" != "$qe_h" ]; then
        qe_fail="$qe_fail; file is $1 ${2}x${3}, expected $qe_codec ${qe_w}x${qe_h}"
      fi
      if [ "$4" -lt 1 ]; then
        qe_fail="$qe_fail; file duration $4 s"
      fi
    fi
  else
    qe_fail="$qe_fail; output file missing"
  fi

  log_info "$qe_lab: camera frames=$qe_cf fps=$((QRC_M_FPS_X100 / 100)).$(printf '%02d' $((QRC_M_FPS_X100 % 100))) (requested $qe_fps) maxstep=${QRC_M_MAXGAP_MS}ms gaps=${qe_cgaps} back=${qe_cback}"
  log_info "$qe_lab: encoder frames=$qe_ef bytes=$qe_ebytes bitrate=${QRC_M_BPS}bps target=${qe_br}bps mode=$qe_mode deviation=$(awk -v d="$QRC_M_DEV_X10" 'BEGIN { printf "%.1f", d / 10 }')% profile=${qe_gp:-?} parser-size=${qe_gw:-?}x${qe_gh:-?} file=$qe_dsc"
  if [ -n "$qe_thr" ]; then
    if [ "$QRC_MEASURE_ONLY" = 1 ]; then
      log_info "$qe_lab: threshold misses (measurement run, not judged):${qe_thr#;}"
    else
      qe_fail="$qe_fail$qe_thr"
    fi
  fi
  if [ -n "$qe_fail" ]; then
    QRC_VERDICT=FAIL
    QRC_REASON="${qe_fail#; }"
    log_fail "$qe_lab: ${QRC_REASON}"
    tail -n 8 "$qe_log" 2>/dev/null | while IFS= read -r qe_l; do log_info "$qe_lab: console tail: $qe_l"; done
    return 1
  fi
  return 0
}

# qrc_camera_probe_reason <camera> <format> <w> <h> <fps>: verdict of a camera
# probe that gave no frames, with QRC_REASON. 1 (FAIL): the qtiqmmfsrc template
# advertises the stream, so the camera fails a stream it offers; 2 (SKIP): the
# template does not advertise it, or the range was not read (worded as such).
qrc_camera_probe_reason() {
  qcpr_rc=0
  qrc_offer_class "$2" "$3" "$4" "$5" || qcpr_rc=$?
  case "$qcpr_rc" in
    0)
      QRC_REASON="camera $1 gives no frames at $2 ${3}x${4}@${5} although $QRC_OFFER_TEXT, see the probe errors above"
      return 1
      ;;
    1)
      QRC_REASON="camera $1 does not offer $2 ${3}x${4}@${5}: $QRC_OFFER_TEXT"
      ;;
    *)
      QRC_REASON="camera $1 gives no frames at $2 ${3}x${4}@${5} and the qtiqmmfsrc video range was not read, so whether the camera offers this stream is unknown"
      ;;
  esac
  return 2
}

# qrc_case_run <camera> <case> <seconds> <dir> <label>
# One complete case: prerequisite probes, run, kernel window, evaluation.
# Returns 0 PASS, 1 FAIL, 2 SKIP; QRC_REASON holds the reason.
qrc_case_run() {
  qcr_cam="$1"; qcr_case="$2"; qcr_secs="$3"; qcr_dir="$4"; qcr_lab="$5"
  mkdir -p "$qcr_dir" || { QRC_REASON="cannot create $qcr_dir"; return 1; }
  qrc_parse_case "$qcr_case" || { log_fail "$qcr_lab: $QRC_REASON"; return 1; }
  qrc_fit_current "$qcr_lab" || return 2
  qcr_enc=$(gstreamer_v4l2_encoder_for_codec "$C_CODEC")
  if [ -z "$qcr_enc" ]; then
    QRC_REASON="$C_CODEC encoder element is not available"
    return 2
  fi
  qcr_mark=$(kernel_log_mark 2>/dev/null) || qcr_mark=""
  if ! qrc_camera_probe "$qcr_cam" "$C_FORMAT" "$C_W" "$C_H" "$C_FPS" "$qcr_dir/camprobe" "$qcr_lab"; then
    qcr_k=0
    qrc_kernel_check "$qcr_mark" "$qcr_dir/kernel-probe" "$qcr_lab" || qcr_k=$?
    if [ "$qcr_k" -eq 1 ]; then
      QRC_REASON="kernel fault during the camera probe of $qcr_case (first counted line: $QRC_KFAULT_FIRST)"
      return 1
    fi
    qrc_camera_probe_reason "$qcr_cam" "$C_FORMAT" "$C_W" "$C_H" "$C_FPS"
    return $?
  fi
  if ! qrc_encoder_probe "$C_CODEC" "$C_MODE" "$C_W" "$C_H" "$C_FPS" "$C_PROFILE" "$C_BITRATE" "$qcr_dir/encprobe" "$qcr_lab"; then
    QRC_REASON="$qcr_enc does not accept profile $C_PROFILE at ${C_W}x${C_H}@${C_FPS}"
    qcr_k=0
    qrc_kernel_check "$qcr_mark" "$qcr_dir/kernel-encprobe" "$qcr_lab" || qcr_k=$?
    if [ "$qcr_k" -eq 1 ]; then
      QRC_REASON="kernel fault during the encoder probe of $qcr_case (first counted line: $QRC_KFAULT_FIRST)"
      return 1
    fi
    return 2
  fi
  qcr_out="$qcr_dir/out0.mp4"
  rm -f "$qcr_out"
  qcr_pipe=$(qrc_pipeline_single "$qcr_cam" "$C_CODEC" "$C_MODE" "$C_FORMAT" "$C_W" "$C_H" "$C_FPS" "$C_PROFILE" "$C_BITRATE" "$qcr_out") || { QRC_REASON="cannot build pipeline for $qcr_case"; return 1; }
  qcr_mark=$(kernel_log_mark 2>/dev/null) || qcr_mark=""
  log_info "$qcr_lab: run ${qcr_secs}s: $qcr_pipe"
  qrc_run "$qcr_dir/console.log" "$qcr_dir/rc" "$qcr_secs" "$qcr_pipe"
  qcr_rc=0
  qrc_evaluate 0 "$qcr_dir" "$qcr_dir/rc" "$C_CODEC" "$C_MODE" "$C_W" "$C_H" "$C_FPS" "$C_PROFILE" "$C_BITRATE" "$qcr_out" "$qcr_lab" || qcr_rc=1
  qcr_k=0
  qrc_kernel_check "$qcr_mark" "$qcr_dir/kernel" "$qcr_lab" || qcr_k=$?
  if [ "$qcr_k" -eq 1 ]; then
    QRC_REASON="${QRC_REASON:+$QRC_REASON; }kernel fault blocks during the run (first counted line: $QRC_KFAULT_FIRST)"
    QRC_VERDICT=FAIL
    qcr_rc=1
  fi
  [ "$QRC_KEEP_OUTPUT" = 1 ] || rm -f "$qcr_out"
  return "$qcr_rc"
}

# qrc_clock_prepare: seed a sane wall clock (ensure_reasonable_clock: RTC, then
# the kernel build time) and wait once for time sync, so the console, kernel
# and journal timestamps this suite prints line up. Durations and verdicts use
# buffer timestamps and timeout(1), never the wall clock.
qrc_clock_prepare() {
  if command -v ensure_reasonable_clock >/dev/null 2>&1; then
    ensure_reasonable_clock || log_warn "wall clock was not set to a reasonable time; console timestamps may not line up"
  fi
  if command -v wait_for_time_sync >/dev/null 2>&1; then
    wait_for_time_sync "$QRC_TIME_SYNC_WAIT" || log_info "wall clock not synchronized after ${QRC_TIME_SYNC_WAIT}s, continuing"
  fi
  return 0
}

# qrc_prereq: common SKIP conditions. Returns 0 when the suite can run,
# 2 with QRC_REASON set otherwise.
qrc_prereq() {
  qp_rc=0
  has_element qtiqmmfsrc || qp_rc=$?
  if [ "$qp_rc" -ne 0 ]; then
    QRC_REASON="qtiqmmfsrc element is not available (gst-inspect rc=$qp_rc)"
    return 2
  fi
  # The video stack is not gated: v4l2h264enc/v4l2h265enc serve both the
  # upstream (qcom-iris) and the downstream driver, and video_stack_status
  # reports "upstream" for iris_vpu + qcom_iris overlay images. Camera_Tests
  # does not gate on it either; the encoder probe of each case decides.
  log_info "video stack (informational): $(video_stack_status "" 2>/dev/null || echo unknown)"
  return 0
}

# qrc_median_min_max <values...>: print "<median> <min> <max>" (integers).
qrc_median_min_max() {
  printf '%s\n' "$@" | sort -n | awk '{ v[NR] = $1 } END {
    if (NR == 0) exit 1
    m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
    printf "%.0f %s %s\n", m, v[1], v[NR] }'
}

# Case table used when no case list is given: codec:mode:resolution:fps:
# profile:bitrate:format. CBR for camcorder, VBR for video telephony and MBR
# for IP camera use, NV12 and UBWC (NV12_Q08C) camera output.
QRC_DEFAULT_CASES="${QRC_DEFAULT_CASES:-h264:vbr:qvga:30:main:500000:nv12 h265:vbr:qcif:30:main:250000:nv12 h264:cbr:720p:30:high:4000000:nv12 h265:cbr:1080p:30:main:8000000:ubwc h264:mbr:720p:30:high:3000000:nv12}"

QRC_CAMERA="${CAMERA_ID:-0}"
QRC_DURATION="${DURATION:-20}"
QRC_RESULT_NAME=""

# qrc_common_opt <option> <value>: handle an option shared by the suites.
# Returns 0 when handled (the caller shifts 2), 1 for an unknown option,
# 2 for a missing or invalid value with QRC_REASON set.
qrc_common_opt() {
  qco_opt="$1"
  if [ $# -lt 2 ] || [ -z "$2" ]; then
    case "$qco_opt" in
      --camera-id|--duration|--keep-output|--fps-min-pct|--frame-min-pct|--gap-factor|--warmup-frames|--br-high-pct|--cbr-low-pct|--startup-secs|--probe-secs|--measure-only|--fit-range|--lava-testcase-id)
        QRC_REASON="option $qco_opt needs a value"
        return 2
        ;;
    esac
    return 1
  fi
  qco_val="$2"
  case "$qco_opt" in
    --camera-id) qrc_common_num QRC_CAMERA "$qco_opt" "$qco_val" 0 ;;
    --duration) qrc_common_num QRC_DURATION "$qco_opt" "$qco_val" 1 ;;
    --keep-output) qrc_common_num QRC_KEEP_OUTPUT "$qco_opt" "$qco_val" 0 ;;
    --measure-only) qrc_common_num QRC_MEASURE_ONLY "$qco_opt" "$qco_val" 0 ;;
    --fps-min-pct) qrc_common_num QRC_FPS_MIN_PCT "$qco_opt" "$qco_val" 1 ;;
    --frame-min-pct) qrc_common_num QRC_FRAME_MIN_PCT "$qco_opt" "$qco_val" 1 ;;
    --gap-factor) qrc_common_num QRC_GAP_FACTOR "$qco_opt" "$qco_val" 1 ;;
    --warmup-frames) qrc_common_num QRC_WARMUP_FRAMES "$qco_opt" "$qco_val" 0 ;;
    --br-high-pct) qrc_common_num QRC_BR_HIGH_PCT "$qco_opt" "$qco_val" 0 ;;
    --cbr-low-pct) qrc_common_num QRC_CBR_LOW_PCT "$qco_opt" "$qco_val" 0 ;;
    --startup-secs) qrc_common_num QRC_STARTUP_SECS "$qco_opt" "$qco_val" 0 ;;
    --probe-secs) qrc_common_num QRC_PROBE_SECS "$qco_opt" "$qco_val" 1 ;;
    --fit-range)
      case "$qco_val" in
        auto|explicit) QRC_FIT_RANGE="$qco_val" ;;
        *) QRC_REASON="option --fit-range needs auto or explicit, got '$qco_val'"; return 2 ;;
      esac
      ;;
    --lava-testcase-id) QRC_RESULT_NAME="$qco_val" ;;
    *) return 1 ;;
  esac
}

# qrc_common_num <variable> <option> <value> <minimum>
qrc_common_num() {
  if ! qrc_is_uint "$3" || [ "$3" -lt "$4" ]; then
    QRC_REASON="option $2 needs a number >= $4, got '$3'"
    return 2
  fi
  eval "$1=\$3"
}

# qrc_baseline <dir> <label>: read the camera range, then the camera streams a
# plain NV12 capture at 1280x720@30 fitted to that range. Returns 0 (the fitted
# size is in QRC_BASE_W QRC_BASE_H QRC_BASE_FPS); 2 with QRC_REASON when it does
# not stream and the booted device tree has no CAMX camera (or cannot be read);
# or the CAMX tree is booted and every sensor the camera service probed NACKed
# on its CCI master within its own probe (hardware absent, qrc_sensor_nack_all); 1 when the kernel
# logged a fault block, or the device tree declares the CAMX camera and
# qtiqmmfsrc gives no frames otherwise. The sensor probe lines of the boot are
# printed as evidence in every case.
qrc_baseline() {
  qrc_camera_range "$1" "$2"
  QRC_BASE_W=1280; QRC_BASE_H=720; QRC_BASE_FPS=30
  if qb_fit=$(qrc_fit_stream 1280 720 30); then
    # shellcheck disable=SC2086
    set -- "$1" "$2" $qb_fit
    QRC_BASE_W=$3; QRC_BASE_H=$4; QRC_BASE_FPS=$5
  fi
  qb_spec="NV12 ${QRC_BASE_W}x${QRC_BASE_H}@${QRC_BASE_FPS}"
  qb_mark=$(kernel_log_mark 2>/dev/null) || qb_mark=""
  if qrc_camera_probe "$QRC_CAMERA" nv12 "$QRC_BASE_W" "$QRC_BASE_H" "$QRC_BASE_FPS" "$1" "$2"; then
    log_pass "$2: camera $QRC_CAMERA streams $qb_spec (baseline)"
    return 0
  fi
  qb_k=0
  qrc_kernel_check "$qb_mark" "$1/kernel" "$2" || qb_k=$?
  if [ "$qb_k" -eq 1 ]; then
    QRC_REASON="kernel fault while probing camera $QRC_CAMERA (first counted line: $QRC_KFAULT_FIRST)"
    return 1
  fi
  qrc_camera_dt_evidence "$2"
  qb_dt=$?
  if [ "$qb_dt" -eq 0 ]; then
    qb_s=0
    qrc_sensor_evidence "$1/sensor" "$2" || qb_s=$?
    if [ "$qb_s" -eq 1 ] && [ "$QRC_SENSOR_ABSENT" -eq 1 ]; then
      QRC_REASON="hardware absent: no camera sensor device answers on CCI on this unit (every sensor address the camera service probed NACKed on its CCI master within its own probe: $QRC_SENSOR_EVIDENCE; no probe succeeded, no regulator or power failure), so qtiqmmfsrc has no camera $QRC_CAMERA at $qb_spec; see the camera-probe lines above"
      return 2
    fi
    if [ "$qb_s" -eq 1 ]; then
      QRC_REASON="qtiqmmfsrc camera=$QRC_CAMERA gives no frames at $qb_spec: the booted device tree declares the CAMX camera ($QRC_CAMX_EVIDENCE) but no camera sensor probe of this boot succeeded (failed: $QRC_SENSOR_EVIDENCE) and not every failed probe NACKed on CCI within its own probe, see the camera-probe lines above"
      return 1
    fi
    QRC_REASON="qtiqmmfsrc camera=$QRC_CAMERA gives no frames at $qb_spec (camera range $(qrc_range_text)) although the booted device tree declares the CAMX camera ($QRC_CAMX_EVIDENCE) and $QRC_SENSOR_EVIDENCE, see the probe output above"
    return 1
  fi
  if [ "$qb_dt" -eq 1 ]; then
    QRC_REASON="the booted device tree ($QRC_DT_MODEL) declares no enabled qcom,cam-req-mgr node and /dev/cam_req_mgr is absent, so the CAMX camera that qtiqmmfsrc uses is not present on this boot (camx-dlkm binds only to qcom,cam-req-mgr, which only the *-camx DT overlays declare; UEFI boots them only when VendorDtbOverlays lists camx); no frames from qtiqmmfsrc camera=$QRC_CAMERA"
  else
    QRC_REASON="no frames from qtiqmmfsrc camera=$QRC_CAMERA and the device tree is not readable (/proc/device-tree and /sys/firmware/devicetree/base missing), CAMX camera presence cannot be shown"
  fi
  return 2
}

# qrc_camera_dt_evidence <label>: show whether the booted device tree carries
# the CAMX camera that qtiqmmfsrc (camera-service) needs. camx-dlkm creates
# /dev/cam_req_mgr and binds only to compatible qcom,cam-req-mgr, which only
# the <soc>-camera.dtsi of the *-camx overlays declares. Upstream CAMSS sensor
# nodes and /reserved-memory camera carve-outs are not a CAMX camera.
# Sets QRC_DT_MODEL and QRC_CAMX_EVIDENCE.
# 0: CAMX declared or bound, 1: readable tree without it, 2: tree not readable.
qrc_camera_dt_evidence() {
  QRC_DT_MODEL=unknown
  QRC_CAMX_EVIDENCE=""
  qd_root=""
  for qd_r in /proc/device-tree /sys/firmware/devicetree/base; do
    if [ -d "$qd_r" ]; then
      qd_root=$qd_r
      break
    fi
  done
  if [ -n "$qd_root" ]; then
    qd_model=$(dt_property_text "$qd_root" compatible 2>/dev/null | head -n 1)
    [ -n "$qd_model" ] && QRC_DT_MODEL="compatible $qd_model"
  fi
  qd_node=$(dt_list_compatible_nodes qcom,cam-req-mgr 2>/dev/null | head -n 1)
  qd_dev=absent
  [ -e /dev/cam_req_mgr ] && qd_dev=present
  qd_mods=$(awk '$1 ~ /^(camera|camx|cam_)/ { printf "%s%s", sep, $1; sep = " " }' /proc/modules 2>/dev/null)
  log_info "$1: booted device tree: $QRC_DT_MODEL"
  log_info "$1: CAMX request manager: dt_node=${qd_node:-none} /dev/cam_req_mgr=$qd_dev camera_modules=${qd_mods:-none}"
  if [ -n "$qd_node" ] || [ "$qd_dev" = present ]; then
    QRC_CAMX_EVIDENCE="qcom,cam-req-mgr node ${qd_node:-none}, /dev/cam_req_mgr $qd_dev, camera modules ${qd_mods:-none}"
    return 0
  fi
  [ -n "$qd_root" ] || return 2
  return 1
}

# qrc_leftover_pids <results-dir>: PIDs of gst-launch pipelines of this run.
# gstreamer_run_bounded wraps gst-launch in timeout(1), so it is a grandchild
# of the runner: match by the filesink path under the results directory.
qrc_leftover_pids() {
  pgrep -f "filesink location=$1/" 2>/dev/null
}

# qrc_leftover_kill <results-dir>: terminate those pipelines (none is fine).
qrc_leftover_kill() {
  pkill -f "filesink location=$1/" >/dev/null 2>&1 || true
  return 0
}
