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
# Requested camera frame rate: a chosen test value, not target-dependent; a
# camera that does not offer it at a case size SKIPs that case (size probe).
LCR_FPS="${LCR_FPS:-30}"
LCR_CASES="${LCR_CASES:-h264:cbr:vga:1000000:high h264:vbr:720p:3000000:high h265:cbr:720p:3000000:main h265:vbr:1080p:6000000:main}"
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
# Bound for the gst-inspect-1.0 libcamerasrc and cam -l prerequisite calls.
LCR_PREREQ_SECS=60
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
# and the encoder element. Returns 0 ready, 1 FAIL (a component the qcom-distro
# image ships is missing), 2 SKIP, with LCR_REASON.
lcr_prereq() {
  if ! command -v gst-launch-1.0 >/dev/null 2>&1 || ! command -v gst-inspect-1.0 >/dev/null 2>&1; then
    LCR_REASON="gst-launch-1.0/gst-inspect-1.0 not installed: not a multimedia image (gstreamer1.0 is installed by meta-qcom-distro qcom-multimedia-image.bb)"
    return 2
  fi
  # On a qcom-distro multimedia image gstreamer1.0, libcamera (cam) and
  # libcamera-gst (libcamerasrc) are installed together, so with GStreamer
  # present a missing libcamerasrc or cam is a packaging regression (FAIL);
  # elsewhere it is an inapplicable image (SKIP).
  lp_miss=2
  lcr_image_ships_libcamera && lp_miss=1
  # The first GStreamer call scans the plugin registry and libcamerasrc
  # enumerates cameras; both are bounded so a hang FAILs with evidence instead
  # of consuming the LAVA test-shell budget.
  lp_dir=${RESULTS_DIR:-.}
  log_info "[CMD] gst-inspect-1.0 libcamerasrc (bounded ${LCR_PREREQ_SECS}s, log $lp_dir/prereq_gst_inspect.log)"
  run_with_timeout_log "$LCR_PREREQ_SECS" "$lp_dir/prereq_gst_inspect.log" gst-inspect-1.0 libcamerasrc
  lp_rc=$?
  if [ "$lp_rc" -eq 124 ]; then
    lcr_prereq_hang "gst-inspect-1.0 libcamerasrc" "$lp_dir/prereq_gst_inspect.log"
    return 1
  fi
  if [ "$lp_rc" -ne 0 ]; then
    LCR_REASON="GStreamer element libcamerasrc is not installed (gst-inspect-1.0 libcamerasrc failed)"
    [ "$lp_miss" -eq 1 ] && LCR_REASON="$LCR_REASON although $LCR_OS_ID ships it (libcamera-gst in qcom-multimedia-image.bb)"
    return "$lp_miss"
  fi
  if ! command -v cam >/dev/null 2>&1; then
    LCR_REASON="libcamera 'cam' tool not installed, cannot list cameras"
    [ "$lp_miss" -eq 1 ] && LCR_REASON="$LCR_REASON although $LCR_OS_ID ships it (libcamera in qcom-multimedia-image.bb)"
    return "$lp_miss"
  fi
  log_info "[CMD] cam -l (bounded ${LCR_PREREQ_SECS}s, log $lp_dir/prereq_cam_list.log)"
  run_with_timeout_log "$LCR_PREREQ_SECS" "$lp_dir/prereq_cam_list.log" cam -l
  if [ "$?" -eq 124 ]; then
    lcr_prereq_hang "cam -l" "$lp_dir/prereq_cam_list.log"
    return 1
  fi
  # Same count as libcam_list_sensors_count (lib_camera.sh), from the bounded run.
  lp_n=$(awk '/^Available cameras:/ { l = 1; next } l && /^[[:space:]]*[0-9]+:[[:space:]]/ { c++ } END { print c + 0 }' "$lp_dir/prereq_cam_list.log")
  if [ "${lp_n:-0}" -lt 1 ]; then
    lp_media=""
    for lp_m in /dev/media*; do
      [ -c "$lp_m" ] && lp_media="$lp_media $lp_m"
    done
    lp_media=${lp_media# }
    # The DT decides between an absent camera (SKIP) and a declared sensor
    # that did not come up (FAIL).
    lcr_dt_camera_state
    case "$LCR_DT_CAM_RC" in
      0) LCR_REASON="'cam -l' lists no camera although the DT links an enabled sensor to CAMSS ($LCR_DT_CAM_SENSORS); the sensor did not probe or libcamera did not register it (media nodes: ${lp_media:-none})" ;;
      1) LCR_REASON="no camera on this board: $LCR_DT_CAM_WHY; 'cam -l' lists none (media nodes: ${lp_media:-none})" ;;
      *) LCR_REASON="'cam -l' lists no camera (media nodes: ${lp_media:-none}) and the device tree is not readable, so a wired sensor cannot be ruled out" ;;
    esac
    if [ -z "${LCR_NOCAM_SHOWN:-}" ]; then
      LCR_NOCAM_SHOWN=1
      log_info "camera inventory: DT CAMSS nodes: ${LCR_DT_CAMSS:-none}"
      log_info "camera inventory: DT sensor graph (state device driver parent node compatible):"
      printf '%s\n' "${LCR_DT_CAM_INV:-none}"
      log_info "camera inventory: 'cam -l' output:"
      head -n 20 "$lp_dir/prereq_cam_list.log"
      log_info "camera inventory: media nodes: ${lp_media:-none}"
      for lp_m in /dev/media*; do
        [ -c "$lp_m" ] || continue
        command -v media-ctl >/dev/null 2>&1 || break
        log_info "camera inventory: media-ctl -p -d $lp_m (entities):"
        media-ctl -p -d "$lp_m" 2>/dev/null | grep -E '^(Media controller API|driver|model)|^- entity' | head -n 25
      done
      log_info "camera inventory: kernel log lines for camss/sensors:"
      dmesg 2>/dev/null | grep -iE 'camss|cci|imx[0-9]|ov[0-9]{4}|sensor' | tail -n 10
    fi
    [ "$LCR_DT_CAM_RC" -eq 0 ] && return 1
    return 2
  fi
  case "$1" in
    h264) lp_enc=v4l2h264enc ;;
    *) lp_enc=v4l2h265enc ;;
  esac
  lcr_element_check "$lp_enc" "$lp_dir"
  return $?
}

# lcr_codec_nodes
# Print "videoN driver name" for every V4L2 node bound to a Qualcomm video
# codec driver (qcom-iris, venus, msm_vidc/iris_vidc); nothing when none is bound.
lcr_codec_nodes() {
  for lcn_n in /sys/class/video4linux/video*; do
    [ -e "$lcn_n/device/driver" ] || continue
    lcn_drv=$(basename "$(readlink -f "$lcn_n/device/driver")")
    case "$lcn_drv" in
      *iris*|*venus*|*vidc*) ;;
      *) continue ;;
    esac
    lcn_name=$(cat "$lcn_n/name" 2>/dev/null)
    printf '%s %s %s\n' "${lcn_n##*/}" "$lcn_drv" "${lcn_name:-?}"
  done
}

# lcr_element_check <element> <dir>
# Bounded gst-inspect of a v4l2 codec element. Returns 0 when it is registered;
# 1 (FAIL, LCR_REASON set) when the probe hangs, or when the element is missing
# although a codec device is bound (shipped but unusable); 2 (SKIP) when the
# element is missing and no codec device is bound.
lcr_element_check() {
  lec_log="$2/prereq_inspect_$1.log"
  log_info "[CMD] gst-inspect-1.0 $1 (bounded ${LCR_PREREQ_SECS}s, log $lec_log)"
  run_with_timeout_log "$LCR_PREREQ_SECS" "$lec_log" gst-inspect-1.0 "$1"
  lec_rc=$?
  if [ "$lec_rc" -eq 124 ]; then
    lcr_prereq_hang "gst-inspect-1.0 $1" "$lec_log"
    return 1
  fi
  [ "$lec_rc" -eq 0 ] && return 0
  lec_nodes=$(lcr_codec_nodes)
  if [ -n "$lec_nodes" ]; then
    LCR_REASON="GStreamer element $1 is not registered although a video codec device is bound ($(printf '%s' "$lec_nodes" | tr '\n' ';')): the codec is shipped but not usable from GStreamer"
    log_info "codec nodes (node driver name):"
    printf '%s\n' "$lec_nodes"
    log_info "gst-inspect-1.0 $1 output (last 10 lines):"
    tail -n 10 "$lec_log" 2>/dev/null
    log_info "recent video kernel lines:"
    dmesg 2>/dev/null | grep -iE 'vidc|iris|venus' | tail -n 10
    return 1
  fi
  LCR_REASON="GStreamer element $1 is not available and no video codec device is bound (no /sys/class/video4linux node of qcom-iris, venus or msm_vidc)"
  return 2
}

# lcr_prereq_hang <command> <log>
# A prerequisite command reached LCR_PREREQ_SECS: set the FAIL reason and print
# its output tail and the recent media kernel lines.
lcr_prereq_hang() {
  LCR_REASON="'$1' did not return within ${LCR_PREREQ_SECS}s (GStreamer registry scan or libcamera camera enumeration hang)"
  log_fail "$LCR_REASON"
  log_info "output of '$1' (last 15 lines):"
  tail -n 15 "$2" 2>/dev/null
  log_info "recent video/camera kernel lines:"
  dmesg 2>/dev/null | grep -iE 'vidc|iris|venus|camss|camx|cam_|v4l2|media|hung task|blocked for more' | tail -n 15
}

# lcr_dt_camera_state
# Decide from the runtime DT whether the board wires a camera, once per run.
# Walks the OF graph from every enabled CAMSS node (compatible containing
# "camss") with camera_rdi_sensor_inventory (lib_camera_rdi.sh). Sets
# LCR_DT_CAMSS (enabled CAMSS nodes), LCR_DT_CAM_INV (inventory lines),
# LCR_DT_CAM_SENSORS (enabled sensors: node, compatible, state) and
# LCR_DT_CAM_RC: 0 an enabled sensor is linked to CAMSS, 1 no camera: no
# enabled CAMSS node, no enabled sensor linked to one, or every linked sensor
# got no I2C ACK at probe (-ENXIO/-EREMOTEIO in the kernel log: not fitted on
# this unit); LCR_DT_CAM_WHY says which. 2 the DT is not readable.
lcr_dt_camera_state() {
  [ -z "${LCR_DT_CAM_RC:-}" ] || return 0
  LCR_DT_CAMSS=""; LCR_DT_CAM_INV=""; LCR_DT_CAM_SENSORS=""; LCR_DT_CAM_WHY=""
  if ! dt_runtime_root >/dev/null 2>&1; then
    LCR_DT_CAM_RC=2
    return 0
  fi
  LCR_DT_CAMSS=$(dt_list_compatible_nodes camss 2>/dev/null | sort -u | tr '\n' ' ')
  LCR_DT_CAMSS=${LCR_DT_CAMSS% }
  if [ -z "$LCR_DT_CAMSS" ]; then
    LCR_DT_CAM_WHY="the device tree has no enabled CAMSS node (compatible containing camss)"
    LCR_DT_CAM_RC=1
    return 0
  fi
  # shellcheck disable=SC2086 # one argument per CAMSS node
  LCR_DT_CAM_INV=$(camera_rdi_sensor_inventory $LCR_DT_CAMSS 2>/dev/null)
  LCR_DT_CAM_SENSORS=$(printf '%s\n' "$LCR_DT_CAM_INV" | awk '
    NF >= 5 && $1 !~ /^link:/ && $1 != "disabled" {
      n = $5; sub(/.*\//, "", n)
      printf "%s%s %s %s", sep, n, $6, $1; sep = "; "
    }')
  if [ -n "$LCR_DT_CAM_SENSORS" ]; then
    # A declared sensor whose I2C client got no ACK at probe (-ENXIO or
    # -EREMOTEIO) is not fitted on this unit: hardware absence, proven by the
    # kernel line. Any other state (bound, no device, another probe error) is
    # a declared camera that did not come up.
    lds_present=""; lds_absent=""
    lds_klog=$(dmesg 2>/dev/null)
    while read -r lds_st lds_dev lds_drv lds_par lds_node lds_compat; do
      [ -n "$lds_node" ] || continue
      case "$lds_st" in link:*|disabled) continue ;; esac
      lds_nack=""
      if [ "$lds_st" = unbound ] && [ "$lds_dev" != - ]; then
        lds_mine=$(printf '%s\n' "$lds_klog" | grep -F " $lds_dev: ")
        lds_nack=$(printf '%s\n' "$lds_mine" | grep -E -- '-ENXIO|-EREMOTEIO' | tail -n 1)
        [ -n "$lds_nack" ] || lds_nack=$(printf '%s\n' "$lds_mine" | grep -E -- ': -(6|121)$' | tail -n 1)
      fi
      if [ -n "$lds_nack" ]; then
        lds_absent="${lds_absent:+$lds_absent; }${lds_node##*/} ${lds_compat:--} (kernel: ${lds_nack#\[*\] })"
      else
        # A declared sensor that did not bind: quote its own probe error, so
        # the FAIL reason names it (an -ETIMEDOUT chip-id read is not a NACK).
        lds_perr=""
        if [ "$lds_st" = unbound ] && [ "$lds_dev" != - ]; then
          lds_perr=$(printf '%s\n' "$lds_mine" | grep -E 'failed|error' | grep -v 'supply .* not found' | tail -n 1)
        fi
        lds_present="${lds_present:+$lds_present; }${lds_node##*/} ${lds_compat:--} $lds_st${lds_perr:+ (kernel: ${lds_perr#\[*\] })}"
      fi
    done <<EOF_LDS
$LCR_DT_CAM_INV
EOF_LDS
    if [ -z "$lds_present" ] && [ -n "$lds_absent" ]; then
      LCR_DT_CAM_WHY="the device tree links $lds_absent to CAMSS, but the sensor gave no I2C ACK at probe, so it is not fitted on this unit"
      LCR_DT_CAM_RC=1
      return 0
    fi
    LCR_DT_CAM_SENSORS=${lds_present:-$LCR_DT_CAM_SENSORS}
    LCR_DT_CAM_RC=0
    return 0
  fi
  if [ -n "$LCR_DT_CAM_INV" ]; then
    LCR_DT_CAM_WHY="the device tree disables the sensor nodes linked to CAMSS ${LCR_DT_CAMSS##*/}"
  else
    LCR_DT_CAM_WHY="the device tree links no sensor to CAMSS ${LCR_DT_CAMSS##*/} (no port endpoint with a remote-endpoint)"
  fi
  LCR_DT_CAM_RC=1
}

# lcr_image_ships_libcamera
# Return 0 on a qcom-distro image (os-release ID qcom-distro*), whose multimedia
# images install libcamera and libcamera-gst next to gstreamer1.0
# (meta-qcom-distro qcom-multimedia-image.bb, required by
# qcom-multimedia-proprietary-image.bb). Sets LCR_OS_ID.
lcr_image_ships_libcamera() {
  LCR_OS_ID=$(sed -n 's/^ID=//p' "${LCR_OS_RELEASE:-/etc/os-release}" 2>/dev/null | head -n 1 | tr -d '"')
  case "$LCR_OS_ID" in
    qcom-distro*) return 0 ;;
  esac
  return 1
}

# lcr_encoder_name <codec>: the GStreamer encoder element for h264|h265.
lcr_encoder_name() {
  case "$1" in
    h264) printf 'v4l2h264enc' ;;
    *) printf 'v4l2h265enc' ;;
  esac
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
  printf '%s' "libcamerasrc ! video/x-raw,width=$2,height=$3,framerate=$4/1 ! videoconvert ! video/x-raw,format=NV12 ! identity name=camin silent=false ! ${lb_enc} extra-controls=\"controls,video_bitrate_mode=$5,video_bitrate=$6\"${lb_pcaps} ! ${lb_par} name=parse ! identity name=meter silent=false ! fakesink sync=false"
}

# lcr_pid_alive <pid>: 0 while the process runs. An exited child that nothing
# has reaped yet (dash, BusyBox ash) is a zombie, which kill -0 still accepts,
# so a state Z in /proc/PID/stat counts as gone.
lcr_pid_alive() {
  kill -0 "$1" 2>/dev/null || return 1
  lpa_st=$(sed -n 's/^[0-9]* (.*) \(.\) .*/\1/p' "/proc/$1/stat" 2>/dev/null)
  [ "$lpa_st" != Z ]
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
    if ! lcr_pid_alive "$lrt_pid"; then
      LCR_EARLY_EXIT=1
      break
    fi
  done
  if [ "$LCR_EARLY_EXIT" -eq 0 ]; then
    kill -INT "$lrt_pid" 2>/dev/null
    lrt_t=0
    while [ "$lrt_t" -lt "$LCR_INT_WAIT" ] && lcr_pid_alive "$lrt_pid"; do
      sleep 1
      lrt_t=$((lrt_t + 1))
    done
    # EOS did not finish (or SIGINT was inherited as ignored): TERM, then KILL.
    if lcr_pid_alive "$lrt_pid"; then
      kill -TERM "$lrt_pid" 2>/dev/null
      lrt_t=0
      while [ "$lrt_t" -lt 10 ] && lcr_pid_alive "$lrt_pid"; do
        sleep 1
        lrt_t=$((lrt_t + 1))
      done
    fi
    if lcr_pid_alive "$lrt_pid"; then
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
# nopts (buffers without pts) from the "meter" identity after the parser, and
# rawin, the raw frames the "camin" identity passed into the encoder.
lcr_analyze() {
  awk '
    function secs(t,   p) {
      split(t, p, ":")
      return p[1] * 3600 + p[2] * 60 + p[3]
    }
    /GstIdentity:camin: last-message = chain/ { rawin++; next }
    /GstIdentity:meter: last-message = chain/ {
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
      printf "frames=%d bytes=%d keys=%d firstkey=%d span=%.6f maxgap_ms=%.1f nopts=%d rawin=%d\n", n, total, keys, first, (havep ? last - t0 : 0), mg * 1000, nopts, rawin
    }' "$1"
}

# lcr_first_buffers <log>: flags, size and pts of the first three buffers the
# "meter" identity saw after the parser, on one line, for the FAIL reason.
lcr_first_buffers() {
  grep 'GstIdentity:meter: last-message = chain' "$1" 2>/dev/null | head -n 3 | awk '
    {
      f = "?"; b = "?"; p = "?"
      if (match($0, /flags: [^)]*/)) f = substr($0, RSTART + 7, RLENGTH - 7)
      if (match($0, /\([0-9]+ bytes/)) b = substr($0, RSTART + 1, RLENGTH - 1)
      if (match($0, /pts: [0-9:.]+/)) p = substr($0, RSTART + 5, RLENGTH - 5)
      printf "%s#%d[%s %s pts %s]", (NR > 1 ? " " : ""), NR, f, b, p
    }'
}

# lcr_field <summary> <key>: value of key=value.
lcr_field() {
  printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1
}

# lcr_parser_profile <log>: profile from the last caps line of the parser
# source pad ("parse"). gst-launch -v prints a pad path with a '.' before the
# pad ("/GstPipeline:pipeline0/GstH264Parse:parse.GstPad:src: caps = ...").
# Nothing when no such line exists. The echoed command line is never read.
lcr_parser_profile() {
  grep 'GstH26[45]Parse:parse[./]GstPad:src: caps = ' "$1" 2>/dev/null |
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

  lcr_prereq "$lc_codec"
  lc_prc=$?
  [ "$lc_prc" -eq 0 ] || return "$lc_prc"
  lc_node=$(lcr_encoder_node "$lc_codec" || true)
  log_info "$lc_name: encoder node ${lc_node:-none} (first /dev/video* whose 'v4l2-ctl --list-formats' lists the $lc_codec capture format and whose 'v4l2-ctl -L' has video_bitrate_mode)"
  if ! lc_modeval=$(lcr_mode_value "$lc_node" "$lc_mode"); then
    lc_menu=""
    [ -z "$lc_node" ] || lc_menu=$(v4l2-ctl -d "$lc_node" -L 2>/dev/null | awk '
      /^[ \t]*[a-z0-9_]+ 0x[0-9a-f]+ \(/ { inblk = ($1 == "video_bitrate_mode"); next }
      inblk && /^[ \t]+[0-9]+: / { sub(/^[ \t]+/, ""); printf "%s%s", sep, $0; sep = ", " }')
    if [ "$lc_mode" = mbr ]; then
      LCR_REASON="$lc_name: MBR is not in the video_bitrate_mode menu of ${lc_node:-the encoder} (menu: ${lc_menu:-unreadable})"
    else
      LCR_REASON="$lc_name: bitrate mode $lc_mode not found in video_bitrate_mode menu of ${lc_node:-the encoder} (menu: ${lc_menu:-unreadable})"
    fi
    return 2
  fi

  lc_pipe=$(lcr_build_pipeline "$lc_codec" "$lc_w" "$lc_h" "$lc_fps" "$lc_modeval" "$lc_rate" "$lc_prof")

  # Size offered? A short probe: a negotiation failure means the camera does
  # not offer WxH at this rate on this sensor.
  lc_probe="libcamerasrc ! video/x-raw,width=$lc_w,height=$lc_h,framerate=$lc_fps/1 ! fakesink"
  log_info "$lc_name: [CMD] gst-launch-1.0 -e -v $lc_probe  (size probe, ${LCR_PROBE_SECS}s)"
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
  lc_keys=$(lcr_field "$lc_sum" keys)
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
    lc_raw=$(lcr_field "$lc_sum" rawin)
    if [ "${lc_raw:-0}" -ge 2 ]; then
      lc_fail="fewer than 2 encoded frames (frames=$LCR_FRAMES) although the camera passed ${lc_raw} raw frames into $(lcr_encoder_name "$lc_codec"): the encoder produced no output"
    else
      lc_fail="fewer than 2 encoded frames (frames=$LCR_FRAMES): the camera passed ${lc_raw:-0} raw frames into the encoder, so camera delivery stalled"
    fi
    tail -n 15 "$lc_log"
    log_info "$lc_name: recent video/camera kernel lines:"
    dmesg 2>/dev/null | grep -iE 'vidc|iris|venus|camss|camx|cam_|v4l2' | tail -n 15
  fi

  if [ -z "$lc_fail" ]; then
    if [ "${lc_nopts:-0}" -gt 0 ]; then
      lc_fail="$lc_nopts encoded buffers carry no pts, delivery cannot be judged"
    elif [ "$lc_firstkey" != 1 ]; then
      lc_fail="first encoded frame is not a key frame (first buffers: $(lcr_first_buffers "$lc_log"))"
      log_fail "$lc_name: first buffers after the parser (flags decide key frame; keys=${lc_keys:-0} of $LCR_FRAMES):"
      grep 'GstIdentity:meter: last-message = chain' "$lc_log" | head -n 3 | cut -c1-400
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
  # Every parameter, collected and not-counted block and the counts are printed,
  # and a FAIL names the first counted fault line.
  if [ -z "$lc_mark" ]; then
    log_warn "$lc_name: kernel fault scan not run: no kernel log mark could be set before the case"
  elif ! kernel_log_since "$lc_mark" "$lc_out/$lc_name.dmesg" 2>/dev/null; then
    log_warn "$lc_name: kernel fault scan not run: the kernel log since mark $lc_mark is unreadable"
  else
    lc_kdir="$lc_out/$lc_name.kscan"
    mkdir -p "$lc_kdir" 2>/dev/null || true
    lc_klines=$(wc -l <"$lc_out/$lc_name.dmesg" 2>/dev/null | tr -d ' ')
    log_info "$lc_name: kernel fault scan: source=kernel log since mark $lc_mark, lines=${lc_klines:-0}, fault headers=/$KERNEL_FAULT_HEADER_ERE/, counted when attributed to /$LCR_KERNEL_RE/ (header, stack or workqueue), other fault blocks printed as KERNEL-OTHER-FAULT and not counted"
    kernel_fault_report "$lc_out/$lc_name.dmesg" "$LCR_KERNEL_RE" "$lc_kdir" "$lc_name (codec/camera modules)"
    lc_krc=$?
    lc_kcount=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$lc_kdir/kernel-faults.log" 2>/dev/null) || lc_kcount=0
    lc_kother=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$lc_kdir/kernel-other-faults.log" 2>/dev/null) || lc_kother=0
    log_info "$lc_name: kernel fault scan summary: collected=${lc_klines:-0} line(s), not counted (outside the codec/camera modules)=$lc_kother fault header(s), counted=$lc_kcount fault header(s)"
    if [ "$lc_krc" -eq 0 ]; then
      lc_kfirst=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$lc_kdir/kernel-faults.log" 2>/dev/null | cut -c1-200)
      [ -n "$lc_fail" ] || lc_fail="kernel fault attributed to codec/camera modules during the case: ${lc_kfirst:-see the KERNEL-FAULT lines above}"
    elif [ "$lc_krc" -eq 2 ]; then
      log_warn "$lc_name: kernel fault blocks could not be checked"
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
  lsc_n=$(printf '%s\n' "$1" | awk -F: '{ print NF; exit }')
  [ "${lsc_n:-0}" -ge 4 ] && [ "$lsc_n" -le 5 ] || return 1
  LCS_CODEC=$(printf '%s\n' "$1" | cut -d: -f1)
  LCS_MODE=$(printf '%s\n' "$1" | cut -d: -f2)
  LCS_RES=$(printf '%s\n' "$1" | cut -d: -f3)
  LCS_RATE=$(printf '%s\n' "$1" | cut -d: -f4)
  LCS_PROF=""
  [ "$lsc_n" -lt 5 ] || LCS_PROF=$(printf '%s\n' "$1" | cut -d: -f5)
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
  # 1280x720@30 videotestsrc clip: a chosen test value, not target-dependent
  # (a decode load well inside every supported codec level).
  log_info "[CMD] gst-launch-1.0 -q videotestsrc num-buffers=300 ! video/x-raw,width=1280,height=720,framerate=30/1 ! $lmd_enc ! $lmd_par ! $lmd_caps,stream-format=byte-stream ! filesink location=$2  (decode clip, bounded 60s, log $2.log)"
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
