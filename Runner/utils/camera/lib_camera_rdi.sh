#!/bin/sh
# SPDX-License-Identifier: BSD-3-Clause
# Common helpers for physical-sensor and TPG RDI frame capture.

# This file is sourced by:
# Runner/suites/Multimedia/Camera/Camera_RDI_FrameCapture/run.sh
# Runner/suites/Multimedia/Camera/Camera_TPG_RDI_FrameCapture/run.sh
#
# Keep this file limited to RDI-specific helpers:
# - format preparation/restoration
# - V4L2 pixfmt to media-bus fmt conversion
# - yavta timeout/capture handling
# - stream-control cleanup
# - retry/result tracking helpers
# - native TPG controls, finite capture and owned media-state restoration

# shellcheck disable=SC2317
# Functions in this sourced helper are invoked by run.sh.

# camera_rdi_media_parent(media_sysfs_path)
# Print the nearest bound device owning a media node in bus or class sysfs.
# Return 1 with no output when no valid bound parent can be resolved.
camera_rdi_media_parent() {
  crmp_node=$(readlink -f "$1" 2>/dev/null) || return 1
  [ -d "$crmp_node" ] || return 1
  if [ -L "$crmp_node/device" ]; then
    crmp_node=$(readlink -f "$crmp_node/device" 2>/dev/null) || return 1
    [ -d "$crmp_node" ] || return 1
  fi
  while [ "$crmp_node" != / ]; do
    if [ -L "$crmp_node/driver" ] && [ -d "$crmp_node/driver" ]; then
      printf '%s\n' "$crmp_node"
      return 0
    fi
    crmp_node=$(dirname "$crmp_node")
  done
  return 1
}

# camera_rdi_camss_media_nodes
# Print each /dev/mediaN character device whose bound parent driver is
# qcom-camss, one per line. When sysfs exposes no media device at all, fall
# back to every /dev/mediaN character device. Stray /dev/media* paths that are
# not character devices are never printed. Return 1 when nothing is printed.
camera_rdi_camss_media_nodes() {
  crcm_seen=" "
  crcm_sysfs=0
  crcm_found=0

  for crcm_sys in /sys/bus/media/devices/media* /sys/class/media/media*; do
    [ -d "$crcm_sys" ] || continue
    crcm_name=${crcm_sys##*/}
    case "$crcm_seen" in
      *" $crcm_name "*) continue ;;
    esac
    crcm_seen="$crcm_seen$crcm_name "
    crcm_sysfs=1

    crcm_parent=$(camera_rdi_media_parent "$crcm_sys") || continue
    crcm_driver=$(readlink -f "$crcm_parent/driver" 2>/dev/null || true)
    [ "${crcm_driver##*/}" = qcom-camss ] || continue
    [ -c "/dev/$crcm_name" ] || continue

    printf '/dev/%s\n' "$crcm_name"
    crcm_found=1
  done

  if [ "$crcm_sysfs" -eq 0 ]; then
    for crcm_dev in /dev/media[0-9]*; do
      [ -c "$crcm_dev" ] || continue
      printf '%s\n' "$crcm_dev"
      crcm_found=1
    done
  fi

  [ "$crcm_found" -eq 1 ]
}

# camera_rdi_media_of_node(media_devnode)
# Print the resolved DT node of the device owning a /dev/mediaN node.
# Return 1 when sysfs or the DT node is unavailable.
camera_rdi_media_of_node() {
  crmo_name=${1##*/}
  for crmo_sys in "/sys/bus/media/devices/$crmo_name" "/sys/class/media/$crmo_name"; do
    [ -d "$crmo_sys" ] || continue
    crmo_parent=$(camera_rdi_media_parent "$crmo_sys") || continue
    crmo_of=$(readlink -f "$crmo_parent/of_node" 2>/dev/null) || continue
    [ -d "$crmo_of" ] || continue
    printf '%s\n' "$crmo_of"
    return 0
  done
  return 1
}

# camera_rdi_dt_device_map
# Print "<dt-path> <sysfs-device>" for every device on every bus that was
# instantiated from a DT node. dt-path is relative to the DT root. One
# listing replaces a per-device lookup.
camera_rdi_dt_device_map() {
  # shellcheck disable=SC2012
  ls -ld /sys/bus/*/devices/*/of_node 2>/dev/null | awk '
    $(NF - 1) == "->" {
      target = $NF
      if (sub(/^.*\/devicetree\/base/, "", target) == 0)
        next
      dev = $(NF - 2)
      sub(/\/of_node$/, "", dev)
      print target, dev
    }'
}

# camera_rdi_dt_device(device_map, dt_path)
# Print the sysfs device created from dt_path, using camera_rdi_dt_device_map
# output. A node can back several devices, such as a power-domain device next
# to the real one, so a device with a bound driver is preferred.
# Return 1 when no device was created for the node.
camera_rdi_dt_device() {
  crdd_first=""
  for crdd_dev in $(printf '%s\n' "$1" | awk -v want="$2" '$1 == want { print $2 }'); do
    if [ -L "$crdd_dev/driver" ]; then
      printf '%s\n' "$crdd_dev"
      return 0
    fi
    [ -n "$crdd_first" ] || crdd_first=$crdd_dev
  done
  [ -n "$crdd_first" ] || return 1
  printf '%s\n' "$crdd_first"
}

# camera_rdi_dt_device_driver(sysfs_device)
# Print the bound driver name of a device, or "unbound".
camera_rdi_dt_device_driver() {
  crddd_driver=""
  if [ -L "$1/driver" ]; then
    crddd_driver=$(readlink -f "$1/driver" 2>/dev/null || true)
    crddd_driver=${crddd_driver##*/}
  fi
  printf '%s\n' "${crddd_driver:-unbound}"
}

# camera_rdi_dt_device_blockers(sysfs_device)
# Explain why a device has no bound driver, using only sysfs and the module
# alias table. Print key=value lines:
#   waiting_for_supplier=<0|1>
#   supplier=<device>:<driver|unbound> link=<devlink status>
#   module=<name>:<loaded|not-loaded>   or   module=none
# module lines need a readable modules.alias. Always returns 0.
camera_rdi_dt_device_blockers() {
  crdb_dev=$1

  if [ -r "$crdb_dev/waiting_for_supplier" ]; then
    printf 'waiting_for_supplier=%s\n' "$(cat "$crdb_dev/waiting_for_supplier" 2>/dev/null)"
  fi

  for crdb_link in "$crdb_dev"/supplier:*; do
    [ -e "$crdb_link" ] || continue
    crdb_sup=$(readlink -f "$crdb_link/supplier" 2>/dev/null || true)
    [ -n "$crdb_sup" ] || continue
    crdb_status=$(cat "$crdb_link/status" 2>/dev/null || true)
    printf 'supplier=%s:%s link=%s\n' "${crdb_sup##*/}" \
      "$(camera_rdi_dt_device_driver "$crdb_sup")" "$(printf '%s' "${crdb_status:-unknown}" | tr ' ' '_')"
  done

  crdb_alias=$(cat "$crdb_dev/modalias" 2>/dev/null || true)
  crdb_table="/lib/modules/$(uname -r 2>/dev/null)/modules.alias"
  [ -n "$crdb_alias" ] && [ -r "$crdb_table" ] || return 0

  crdb_mods=""
  # Match every alias glob of the same bus type, so a modalias carrying
  # several compatibles is resolved like modprobe would.
  while read -r crdb_kw crdb_pattern crdb_mod; do
    [ "$crdb_kw" = alias ] || continue
    # shellcheck disable=SC2254
    case "$crdb_alias" in
      $crdb_pattern)
        case " $crdb_mods " in
          *" $crdb_mod "*) ;;
          *) crdb_mods="$crdb_mods $crdb_mod" ;;
        esac
        ;;
    esac
  done <<EOF_ALIAS
$(grep "^alias ${crdb_alias%%:*}:" "$crdb_table" 2>/dev/null)
EOF_ALIAS

  if [ -z "$crdb_mods" ]; then
    printf 'module=none\n'
    return 0
  fi
  for crdb_mod in $crdb_mods; do
    if [ -d "/sys/module/$(printf '%s' "$crdb_mod" | tr '-' '_')" ]; then
      printf 'module=%s:loaded\n' "$crdb_mod"
    else
      printf 'module=%s:not-loaded\n' "$crdb_mod"
    fi
  done
  return 0
}

# camera_rdi_dt_graph_owner(endpoint_dir)
# Print the DT node owning a graph endpoint: endpoint -> port -> [ports] -> node.
camera_rdi_dt_graph_owner() {
  crdgo_node=$(dirname "$(dirname "$1")")
  [ "${crdgo_node##*/}" != ports ] || crdgo_node=$(dirname "$crdgo_node")
  printf '%s\n' "$crdgo_node"
}

# camera_rdi_dt_graph_ports(dt_node)
# Print each graph port directory of a DT node.
camera_rdi_dt_graph_ports() {
  for crdgp_port in "$1"/port "$1"/port@* "$1"/ports/port "$1"/ports/port@*; do
    [ -d "$crdgp_port" ] && printf '%s\n' "$crdgp_port"
  done
  return 0
}

# camera_rdi_sensor_inventory(camss_dt_node...)
# Walk the DT media graph outward from CAMSS ports through remote-endpoint
# links, the same graph V4L2 async binding uses. No SoC, bus, sensor or
# module names are assumed. A node with #phy-cells or with ports beyond the
# one it was reached through is a link (PHY, bridge, deserializer) and the
# walk continues past it. Nodes at the far end are sensors.
# Print one line per node:
#   <state> <device|-> <driver|-> <parent|-> <dt-node> <compatible|->
# state is bound, unbound (device exists, no driver bound), no-device
# (nothing instantiated the node, parent is "<device>:<driver>" for the
# nearest bound ancestor, else the nearest unbound one) or disabled. Links
# carry a "link:" prefix on the same states.
# Return 1 when the DT is unavailable or CAMSS has no linked endpoint.
camera_rdi_sensor_inventory() {
  crsi_root=$(dt_runtime_root) || return 1
  crsi_nl='
'
  crsi_map=$(camera_rdi_dt_device_map)

  # Endpoint phandle -> endpoint directory, for following remote-endpoint.
  crsi_ephs=""
  crsi_handles=$(find "$crsi_root" -name phandle 2>/dev/null)
  for crsi_ph in $crsi_handles; do
    crsi_ep=${crsi_ph%/phandle}
    case "${crsi_ep##*/}" in
      endpoint|endpoint@*) ;;
      *) continue ;;
    esac
    crsi_val=$(dt_property_hex "$crsi_ep" phandle 2>/dev/null) || continue
    crsi_ephs="$crsi_ephs$crsi_val $crsi_ep$crsi_nl"
  done

  crsi_visited=" "
  crsi_queue=""
  for crsi_camss in "$@"; do
    crsi_camss=$(readlink -f "$crsi_camss" 2>/dev/null) || continue
    [ -d "$crsi_camss" ] || continue
    crsi_visited="$crsi_visited$crsi_camss "
    for crsi_port in $(camera_rdi_dt_graph_ports "$crsi_camss"); do
      crsi_queue="$crsi_queue$crsi_port$crsi_nl"
    done
  done

  # Queue entries are local ports whose endpoints lead outward.
  crsi_found=0
  crsi_steps=0
  while [ -n "$crsi_queue" ] && [ "$crsi_steps" -lt 512 ]; do
    crsi_steps=$((crsi_steps + 1))
    crsi_port=${crsi_queue%%"$crsi_nl"*}
    crsi_queue=${crsi_queue#*"$crsi_nl"}

    for crsi_ep in "$crsi_port"/endpoint "$crsi_port"/endpoint@*; do
      [ -r "$crsi_ep/remote-endpoint" ] || continue
      crsi_val=$(dt_property_hex "$crsi_ep" remote-endpoint 2>/dev/null) || continue
      crsi_rep=$(printf '%s' "$crsi_ephs" | awk -v want="$crsi_val" '$1 == want { print $2; exit }')
      [ -n "$crsi_rep" ] || continue
      crsi_node=$(camera_rdi_dt_graph_owner "$crsi_rep")
      case "$crsi_visited" in
        *" $crsi_node "*) continue ;;
      esac
      crsi_visited="$crsi_visited$crsi_node "
      crsi_arrival=$(dirname "$crsi_rep")

      crsi_onward=""
      for crsi_other in $(camera_rdi_dt_graph_ports "$crsi_node"); do
        [ "$crsi_other" = "$crsi_arrival" ] || crsi_onward="$crsi_onward$crsi_other$crsi_nl"
      done

      crsi_compat=$(dt_property_text "$crsi_node" compatible 2>/dev/null || true)
      crsi_state=disabled
      crsi_name=-
      crsi_driver=-
      crsi_parent=-
      if dt_node_enabled "$crsi_node"; then
        if crsi_dev=$(camera_rdi_dt_device "$crsi_map" "${crsi_node#"$crsi_root"}"); then
          crsi_name=${crsi_dev##*/}
          crsi_driver=$(camera_rdi_dt_device_driver "$crsi_dev")
          crsi_state=bound
          [ "$crsi_driver" != unbound ] || { crsi_state=unbound; crsi_driver=-; }
        else
          crsi_state=no-device
          crsi_unbound=""
          crsi_up=$(dirname "$crsi_node")
          while [ "$crsi_up" != "$crsi_root" ] && [ "$crsi_up" != / ]; do
            if crsi_pdev=$(camera_rdi_dt_device "$crsi_map" "${crsi_up#"$crsi_root"}"); then
              crsi_pdrv=$(camera_rdi_dt_device_driver "$crsi_pdev")
              if [ "$crsi_pdrv" != unbound ]; then
                crsi_parent="${crsi_pdev##*/}:$crsi_pdrv"
                break
              fi
              [ -n "$crsi_unbound" ] || crsi_unbound="${crsi_pdev##*/}:unbound"
            fi
            crsi_up=$(dirname "$crsi_up")
          done
          [ "$crsi_parent" != - ] || crsi_parent=${crsi_unbound:--}
        fi
      fi

      if [ -e "$crsi_node/#phy-cells" ] || [ -n "$crsi_onward" ]; then
        [ "$crsi_state" = disabled ] || crsi_queue="$crsi_queue$crsi_onward"
        crsi_state="link:$crsi_state"
      fi

      printf '%s %s %s %s %s %s\n' "$crsi_state" "$crsi_name" "$crsi_driver" \
        "$crsi_parent" "${crsi_node#"$crsi_root"}" "${crsi_compat:--}"
      crsi_found=1
    done
  done

  [ "$crsi_found" -eq 1 ]
}

# camera_rdi_log_async_state
# Log the kernel's pending V4L2 async subdevices and deferred probes when
# debugfs is already readable. debugfs is never mounted here. Return 0 when
# at least one async subdevice is still pending, 1 otherwise or when the
# state is unavailable.
camera_rdi_log_async_state() {
  crlas_pending=/sys/kernel/debug/v4l2-async/pending_async_subdevices
  crlas_deferred=/sys/kernel/debug/devices_deferred
  crlas_count=0

  if [ -r "$crlas_pending" ]; then
    while IFS= read -r crlas_line; do
      [ -n "$crlas_line" ] || continue
      log_info "[ASYNC] $crlas_line"
      case "$crlas_line" in
        " "*|"	"*) crlas_count=$((crlas_count + 1)) ;;
      esac
    done <"$crlas_pending"
    log_info "[ASYNC] pending_subdevices=$crlas_count"
  else
    log_info "[ASYNC] $crlas_pending unavailable, mount debugfs for async binding evidence"
  fi

  if [ -r "$crlas_deferred" ]; then
    while IFS= read -r crlas_line; do
      [ -n "$crlas_line" ] && log_info "[DEFERRED] $crlas_line"
    done <"$crlas_deferred"
  fi

  [ "$crlas_count" -gt 0 ]
}

# camera_rdi_subdev_nodes_missing(topology_file)
# Return 0 when the media-ctl -p topology has V4L2 subdev entities but none
# exposes a device node, the state CAMSS stays in until its async notifier
# completes.
camera_rdi_subdev_nodes_missing() {
  [ -r "$1" ] || return 1
  grep -q 'type V4L2 subdev' "$1" 2>/dev/null || return 1
  ! grep -q 'device node name /dev/v4l-subdev' "$1" 2>/dev/null
}

camera_rdi_trim() {
  printf '%s' "${1:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

camera_rdi_current_mbus_fmt() {
  printf '%s\n' "${MEDIA_CTL_V_LIST:-}" \
    | sed -n 's/.*fmt:\([^/]]*\)\/.*/\1/p' \
    | head -n 1
}

camera_rdi_video_fmt_to_mbus_fmt() {
  v4l2_fmt="$(camera_rdi_trim "$1")"
  current_mbus="$(camera_rdi_current_mbus_fmt)"

  if [ -z "$v4l2_fmt" ]; then
    printf '%s\n' "${current_mbus:-auto}"
    return 0
  fi

  # If caller already passed an mbus-style format, keep it.
  case "$v4l2_fmt" in
    *_1X[0-9]*|*_2X[0-9]*)
      printf '%s\n' "$v4l2_fmt"
      return 0
      ;;
  esac

  # Generic RAW Bayer rule:
  # SGRBG10P -> SGRBG10_1X10
  # SGRBG10 -> SGRBG10_1X10
  # SRGGB12P -> SRGGB12_1X12
  # SBGGR8 -> SBGGR8_1X8
  bayer_mbus="$(
    printf '%s\n' "$v4l2_fmt" | awk '
      {
        f = $1
        sub(/P$/, "", f)

        if (length(f) < 6) {
          exit
        }

        prefix = substr(f, 1, 1)
        order = substr(f, 2, 4)
        bits = substr(f, 6)

        if (prefix != "S") {
          exit
        }

        if (order != "RGGB" && order != "GRBG" && order != "GBRG" && order != "BGGR") {
          exit
        }

        if (bits != "8" && bits != "10" && bits != "12" && bits != "14" && bits != "16") {
          exit
        }

        printf "S%s%s_1X%s\n", order, bits, bits
      }
    '
  )"

  if [ -n "$bayer_mbus" ]; then
    printf '%s\n' "$bayer_mbus"
    return 0
  fi

  # Small generic YUV mappings. These are not sensor-specific.
  case "$v4l2_fmt" in
    UYVY) printf '%s\n' "UYVY8_1X16"; return 0 ;;
    YUYV) printf '%s\n' "YUYV8_1X16"; return 0 ;;
    YVYU) printf '%s\n' "YVYU8_1X16"; return 0 ;;
    VYUY) printf '%s\n' "VYUY8_1X16"; return 0 ;;
  esac

  # For formats like NV12, there may not be a direct sensor pad mbus code.
  # Keep the discovered media-bus format instead of guessing wrongly.
  if [ -n "$current_mbus" ]; then
    printf '%s\n' "$current_mbus"
  else
    printf '%s\n' "$v4l2_fmt"
  fi
}

camera_rdi_prepare_format_iteration() {
  fmt_override="$1"
  default_yavta_fmt="$2"

  CAMERA_RDI_SAVE_MEDIA_CTL_V_LIST="${MEDIA_CTL_V_LIST:-}"
  CAMERA_RDI_SAVE_YAVTA_W="${YAVTA_W:-}"
  CAMERA_RDI_SAVE_YAVTA_H="${YAVTA_H:-}"

  fmt_override="$(camera_rdi_trim "$fmt_override")"
  default_yavta_fmt="$(camera_rdi_trim "$default_yavta_fmt")"

  TARGET_FORMAT="$fmt_override"
  [ -n "$TARGET_FORMAT" ] || TARGET_FORMAT="$default_yavta_fmt"

  PAD_MBUS_FMT="$(camera_rdi_video_fmt_to_mbus_fmt "$TARGET_FORMAT")"
  [ -n "$PAD_MBUS_FMT" ] || PAD_MBUS_FMT="$(camera_rdi_current_mbus_fmt)"
  [ -n "$PAD_MBUS_FMT" ] || PAD_MBUS_FMT="auto"

  # Keep the video node format as V4L2 pixfmt, but configure pads with mbus fmt.
  if [ "$PAD_MBUS_FMT" != "auto" ]; then
    MEDIA_CTL_V_LIST="$(
      printf '%s\n' "${MEDIA_CTL_V_LIST:-}" \
        | sed -E "s/fmt:[^/]+\//fmt:${PAD_MBUS_FMT}\//g"
    )"
  fi

  export TARGET_FORMAT PAD_MBUS_FMT MEDIA_CTL_V_LIST
}

camera_rdi_restore_format_iteration() {
  if [ -n "${CAMERA_RDI_SAVE_MEDIA_CTL_V_LIST+x}" ]; then
    MEDIA_CTL_V_LIST="$CAMERA_RDI_SAVE_MEDIA_CTL_V_LIST"
  fi

  if [ -n "${CAMERA_RDI_SAVE_YAVTA_W+x}" ]; then
    YAVTA_W="$CAMERA_RDI_SAVE_YAVTA_W"
  fi

  if [ -n "${CAMERA_RDI_SAVE_YAVTA_H+x}" ]; then
    YAVTA_H="$CAMERA_RDI_SAVE_YAVTA_H"
  fi

  unset CAMERA_RDI_SAVE_MEDIA_CTL_V_LIST
  unset CAMERA_RDI_SAVE_YAVTA_W
  unset CAMERA_RDI_SAVE_YAVTA_H

  export MEDIA_CTL_V_LIST YAVTA_W YAVTA_H
}

camera_rdi_shell_quote_arg() {
  arg="${1:-}"

  case "$arg" in
    "")
      printf "''"
      return 0
      ;;
    *[!A-Za-z0-9_./:=,+%@#-]*)
      printf "'%s'" "$(printf '%s' "$arg" | sed "s/'/'\\\\''/g")"
      return 0
      ;;
    *)
      printf '%s' "$arg"
      return 0
      ;;
  esac
}

camera_rdi_log_cmd() {
  msg=""

  for arg in "$@"; do
    qarg="$(camera_rdi_shell_quote_arg "$arg")"

    if [ -n "$msg" ]; then
      msg="$msg $qarg"
    else
      msg="$qarg"
    fi
  done

  log_info "RUN: $msg"
}

camera_rdi_timeout_cmd() {
  timeout_secs="$1"
  shift

  case "$timeout_secs" in
    ''|*[!0-9]*)
      timeout_secs=45
      ;;
  esac

  if [ "$timeout_secs" -lt 1 ] 2>/dev/null; then
    timeout_secs=45
  fi

  # Use our own watchdog instead of external timeout because BusyBox/coreutils
  # timeout options differ across images.
  timeout_tag="$(date +%s 2>/dev/null || echo 0)"
  timed_out_file="${TMPDIR:-/tmp}/camera_rdi_timeout.$$.$timeout_tag"
  rm -f "$timed_out_file" 2>/dev/null || true

  "$@" &
  cmd_pid=$!

  (
    sleep "$timeout_secs" 2>/dev/null || true

    if kill -0 "$cmd_pid" 2>/dev/null; then
      echo "1" >"$timed_out_file" 2>/dev/null || true
      kill -TERM "$cmd_pid" 2>/dev/null || true
      sleep 3 2>/dev/null || true

      if kill -0 "$cmd_pid" 2>/dev/null; then
        kill -KILL "$cmd_pid" 2>/dev/null || true
      fi
    fi
  ) &
  watchdog_pid=$!

  wait "$cmd_pid"
  rc=$?

  kill "$watchdog_pid" 2>/dev/null || true
  wait "$watchdog_pid" 2>/dev/null || true

  if [ -f "$timed_out_file" ]; then
    rm -f "$timed_out_file" 2>/dev/null || true
    return 124
  fi

  rm -f "$timed_out_file" 2>/dev/null || true
  return "$rc"
}

camera_rdi_exit_if_interrupted() {
  rc="$1"

  case "$rc" in
    130|131|143)
      log_warn "Interrupted by user or signal, stopping ${TESTNAME:-Camera_RDI_FrameCapture}"
      echo "${TESTNAME:-Camera_RDI_FrameCapture} FAIL" >"${RES_FILE:-./Camera_RDI_FrameCapture.res}" 2>/dev/null || true
      exit 1
      ;;
  esac

  return 0
}

camera_rdi_reset_media_graph() {
  media_node="$1"

  [ -n "$media_node" ] || return 0

  log_info " media-ctl -d $media_node -r"
  media-ctl -d "$media_node" -r >/dev/null 2>&1 || true
  sleep 0.1

  return 0
}

camera_rdi_begin_result_tracking() {
  CAMERA_RDI_SEEN_CAPTURE_FAIL=0
  CAMERA_RDI_SEEN_UNSUPPORTED=0
  CAMERA_RDI_SEEN_MISSING=0

  export CAMERA_RDI_SEEN_CAPTURE_FAIL
  export CAMERA_RDI_SEEN_UNSUPPORTED
  export CAMERA_RDI_SEEN_MISSING
}

camera_rdi_note_ret() {
  ret="$1"

  case "$ret" in
    0)
      return 0
      ;;
    1)
      CAMERA_RDI_SEEN_CAPTURE_FAIL=1
      ;;
    2)
      CAMERA_RDI_SEEN_UNSUPPORTED=1
      ;;
    3)
      CAMERA_RDI_SEEN_MISSING=1
      ;;
  esac

  export CAMERA_RDI_SEEN_CAPTURE_FAIL
  export CAMERA_RDI_SEEN_UNSUPPORTED
  export CAMERA_RDI_SEEN_MISSING

  return 0
}

camera_rdi_final_ret() {
  last_ret="$1"

  if [ "$last_ret" = "0" ]; then
    printf '0\n'
    return 0
  fi

  if [ "${CAMERA_RDI_SEEN_CAPTURE_FAIL:-0}" = "1" ]; then
    printf '1\n'
    return 0
  fi

  if [ "${CAMERA_RDI_SEEN_UNSUPPORTED:-0}" = "1" ]; then
    printf '2\n'
    return 0
  fi

  if [ "${CAMERA_RDI_SEEN_MISSING:-0}" = "1" ]; then
    printf '3\n'
    return 0
  fi

  printf '%s\n' "${last_ret:-1}"
}

camera_rdi_capture_attempt() {
  frames="$1"
  fmt="$2"

  execute_capture_block "$frames" "$fmt"
  ret=$?

  camera_rdi_exit_if_interrupted "$ret"
  camera_rdi_note_ret "$ret"

  return "$ret"
}

camera_rdi_replace_pad_size() {
  input="$1"
  old_size="$2"
  new_size="$3"

  if [ -z "$input" ]; then
    printf '\n'
    return 0
  fi

  if [ -z "$old_size" ] || [ -z "$new_size" ]; then
    printf '%s\n' "$input"
    return 0
  fi

  # Replace only media format sizes after "/", not entity names.
  # This avoids corrupting sensor names such as "ov08x40".
  printf '%s\n' "$input" | sed "s#/${old_size} #/${new_size} #g; s#/${old_size}]#/${new_size}]#g"
}

camera_rdi_try_set_stream_control() {
  subdev="$1"
  value="$2"

  [ -n "$subdev" ] || return 0
  [ "$subdev" != "None" ] || return 0
  [ -e "$subdev" ] || return 0

  timeout_secs="${YAVTA_CTRL_TIMEOUT_SECS:-10}"

  camera_rdi_log_cmd yavta --no-query -w "0x009f0903 $value" "$subdev"
  camera_rdi_timeout_cmd "$timeout_secs" \
    yavta --no-query -w "0x009f0903 $value" "$subdev"
  rc=$?

  case "$rc" in
    0)
      return 0
      ;;
    124|137|143)
      log_warn "yavta stream-control timed out on $subdev after ${timeout_secs}s"
      return 1
      ;;
    *)
      log_warn "yavta stream-control failed on $subdev rc=$rc"
      return 1
      ;;
  esac
}

camera_rdi_cleanup_stream_control() {
  subdev="$1"

  [ -n "$subdev" ] || return 0
  [ "$subdev" != "None" ] || return 0
  [ -e "$subdev" ] || return 0

  camera_rdi_try_set_stream_control "$subdev" 0 >/dev/null 2>&1 || true
  return 0
}

camera_rdi_find_parser() {
  parser=""
 
  if [ -n "${TOOLS:-}" ] && [ -f "$TOOLS/camera/parse_media_topology.py" ]; then
    parser="$TOOLS/camera/parse_media_topology.py"
  elif [ -n "${ROOT_DIR:-}" ] && [ -f "$ROOT_DIR/utils/camera/parse_media_topology.py" ]; then
    parser="$ROOT_DIR/utils/camera/parse_media_topology.py"
  elif [ -n "${REPO_ROOT:-}" ] && [ -f "$REPO_ROOT/utils/camera/parse_media_topology.py" ]; then
    parser="$REPO_ROOT/utils/camera/parse_media_topology.py"
  fi
 
  printf '%s\n' "$parser"
}
 
run_camera_pipeline_parser() {
  topo_file="${1:-}"
  parser="$(camera_rdi_find_parser)"
 
  if [ -z "$parser" ]; then
    log_warn "Camera topology parser not found: parse_media_topology.py"
    return 1
  fi
 
  if [ -z "$topo_file" ]; then
    log_warn "Topology file argument missing for parse_media_topology.py"
    return 1
  fi
 
  if [ ! -f "$topo_file" ]; then
    log_warn "Topology file not found: $topo_file"
    return 1
  fi
 
  python3 "$parser" "$topo_file"
}

execute_capture_block() {
  frames="$1"
  fmt="$2"

  case "$frames" in
    ''|*[!0-9]*)
      frames=10
      ;;
  esac

  [ -n "$fmt" ] || fmt="${YAVTA_FMT:-}"

  if [ -z "${YAVTA_DEV:-}" ] || [ "$YAVTA_DEV" = "None" ]; then
    log_skip "Missing yavta video device"
    return 3
  fi

  if [ ! -e "$YAVTA_DEV" ]; then
    log_skip "YAVTA device not found: $YAVTA_DEV"
    return 3
  fi

  if [ -z "$fmt" ] || [ "$fmt" = "None" ]; then
    log_skip "Missing YAVTA pixel format for $YAVTA_DEV"
    return 2
  fi

  capture_timeout="${CAPTURE_TIMEOUT_SECS:-45}"
  case "$capture_timeout" in
    ''|*[!0-9]*)
      capture_timeout=45
      ;;
  esac

  if [ "$capture_timeout" -lt 1 ] 2>/dev/null; then
    capture_timeout=45
  fi

  capture_dir="${CAMERA_RDI_CAPTURE_DIR:-./frames_${COUNT:-0}_$(basename "$YAVTA_DEV")_${fmt}}"
  mkdir -p "$capture_dir" 2>/dev/null || true
  capture_pattern="$capture_dir/frame-#.bin"

  # Avoid stale files from previous attempt/retry.
  rm -f "$capture_dir"/frame-*.bin 2>/dev/null || true

  # Best-effort cleanup before capture.
  camera_rdi_cleanup_stream_control "${YAVTA_SENSOR_SUBDEV:-}"

  if [ -n "${YAVTA_W:-}" ] && [ -n "${YAVTA_H:-}" ]; then
    camera_rdi_log_cmd yavta -B capture-mplane -c -I -n "$frames" -f "$fmt" \
      -s "${YAVTA_W}x${YAVTA_H}" -F "$YAVTA_DEV" --capture="$frames" --file="$capture_pattern"

    camera_rdi_timeout_cmd "$capture_timeout" \
      yavta -B capture-mplane -c -I -n "$frames" -f "$fmt" \
      -s "${YAVTA_W}x${YAVTA_H}" -F "$YAVTA_DEV" --capture="$frames" --file="$capture_pattern"
    rc=$?
  else
    camera_rdi_log_cmd yavta -B capture-mplane -c -I -n "$frames" -f "$fmt" \
      -F "$YAVTA_DEV" --capture="$frames" --file="$capture_pattern"

    camera_rdi_timeout_cmd "$capture_timeout" \
      yavta -B capture-mplane -c -I -n "$frames" -f "$fmt" \
      -F "$YAVTA_DEV" --capture="$frames" --file="$capture_pattern"
    rc=$?
  fi

  # Always try to leave the sensor/subdev in a sane state.
  camera_rdi_cleanup_stream_control "${YAVTA_SENSOR_SUBDEV:-}"

  case "$rc" in
    0)
      captured_count="$(
        find "$capture_dir" -type f -name 'frame-*.bin' -size +0c 2>/dev/null \
          | wc -l \
          | awk '{print $1}'
      )"

      log_info "Captured non-empty frame files in $capture_dir: ${captured_count:-0}"

      if [ "${captured_count:-0}" -gt 0 ]; then
        return 0
      fi

      log_warn "yavta returned success but no non-empty frame files were found in $capture_dir"
      return 1
      ;;

    130)
      log_warn "yavta capture interrupted by user on $YAVTA_DEV"
      return 130
      ;;

    124|137|143)
      log_fail "yavta capture timed out after ${capture_timeout}s on $YAVTA_DEV fmt=$fmt size=${YAVTA_W:-auto}x${YAVTA_H:-auto}"
      return 1
      ;;

    *)
      log_warn "yavta capture failed rc=$rc on $YAVTA_DEV fmt=$fmt size=${YAVTA_W:-auto}x${YAVTA_H:-auto}"

      # Only mark unsupported if v4l2-ctl successfully lists formats and fmt is absent.
      # If v4l2-ctl cannot list due to busy/bad state, keep it as capture failure.
      formats_out="$(v4l2-ctl -d "$YAVTA_DEV" --list-formats 2>/dev/null || true)"
      if [ -n "$formats_out" ]; then
        if printf '%s\n' "$formats_out" | grep -q "'$fmt'"; then
          return 1
        fi

        return 2
      fi

      return 1
      ;;
  esac
}

# camera_tpg_run_logged <log> <command> [arguments...]
# Bound a native media operation and replay its output without losing status.
camera_tpg_run_logged() {
  : "${ct_timeout:?TPG timeout is required}"
  ct_log_file="$1"
  shift
  camera_rdi_log_cmd "$@"
  run_with_timeout "$ct_timeout" "$@" >"$ct_log_file" 2>&1
  ct_command_rc=$?
  log_file_with_label "TPG" "$ct_log_file"
  if [ "$ct_command_rc" -ne 0 ]; then
    log_error "Native TPG operation failed with status $ct_command_rc, log=$ct_log_file"
  fi
  return "$ct_command_rc"
}

# camera_tpg_pattern_read <subdev> <log>
# Retain native readback and print only its numeric value, diagnostics go to stderr.
camera_tpg_pattern_read() (
  camera_tpg_run_logged "$2" v4l2-ctl -d "$1" \
    --get-ctrl=test_pattern >&2 || return 1
  ct_read_value=$(awk '
    /^[[:space:]]*test_pattern[[:space:]]*:/ {
      count++
      value = $0
      sub(/^[[:space:]]*test_pattern[[:space:]]*:[[:space:]]*/, "", value)
      sub(/[[:space:]]+\([^\r\n]*\)[[:space:]]*$/, "", value)
      sub(/[[:space:]]*$/, "", value)
      if (value !~ /^[0-9]+$/) invalid = 1
    }
    END {
      if (count != 1 || invalid) exit 1
      print value
    }
  ' "$2") || {
    log_error "Cannot parse a unique numeric test_pattern readback from $1, log=$2" >&2
    return 1
  }
  printf '%s\n' "$ct_read_value"
)

# camera_tpg_select_pattern <menu-log> <requested-index>
# Select Color bars by its advertised name or verify an explicit menu index.
camera_tpg_select_pattern() (
  awk -v wanted="$2" '
    /^[[:space:]]*test_pattern[[:space:]]/ { in_menu = 1; next }
    in_menu && /^[[:space:]]*[A-Za-z_][A-Za-z_0-9]*[[:space:]]+0x/ { in_menu = 0 }
    in_menu && /^[[:space:]]*[0-9]+:/ {
      index_value = $1
      sub(/:$/, "", index_value)
      if (index_value == 0) next
      if (wanted != "" && index_value == wanted) {
        print index_value
        found = 1
        exit
      }
      label = tolower($0)
      if (wanted == "" && label ~ /color[[:space:]_-]*bars/) {
        print index_value
        found = 1
        exit
      }
    }
    END { if (!found) exit 1 }
  ' "$1"
)

# camera_tpg_apply_records <plan> <key> <-V|-l> <log-directory>
# Apply every saved media record, collecting all failures for restoration.
camera_tpg_apply_records() (
  : "${ct_media:?TPG media node is required}"
  ct_records_failed=0
  ct_record_index=0
  while IFS= read -r ct_record; do
    case "$ct_record" in
      "$2":*)
        ct_record_index=$((ct_record_index + 1))
        if ! camera_tpg_run_logged "$4/$2-$ct_record_index.log" \
          media-ctl -d "$ct_media" "$3" "${ct_record#*:}"; then
          ct_records_failed=1
        fi
        ;;
    esac
  done <"$1"
  return "$ct_records_failed"
)

# camera_tpg_video_state <v4l2-format-log>
# Print restorable S_FMT arguments from the native CAMSS capture format.
camera_tpg_video_state() (
  awk '
    /Width\/Height[[:space:]]*:/ {
      split($NF, dimensions, "/")
      width = dimensions[1]
      height = dimensions[2]
    }
    /Pixel Format[[:space:]]*:/ { split($0, parts, "\047"); format = parts[2] }
    /Field[[:space:]]*:/ { field = $NF }
    END {
      if (width !~ /^[0-9]+$/ || height !~ /^[0-9]+$/ ||
          length(format) != 4 || format ~ /[^A-Za-z0-9 ]/ || field != "None") exit 1
      printf "width=%s,height=%s,pixelformat=%s,field=none\n", width, height, format
    }
  ' "$1"
)

# camera_tpg_restore
# Restore only owned control, pad, link and video state, then verify readback.
camera_tpg_restore() {
  [ "${ct_restore_pending:-0}" -eq 1 ] || return 0
  : "${ct_media:?}" "${ct_plan:?}" "${ct_route_dir:?}" "${ct_subdev:?}"
  : "${ct_original_pattern:?}" "${ct_original_video:?}" "${ct_parser:?}"
  ct_restore_failed=0
  log_info "Restoring TPG route on $ct_media, source=$SENSOR video=$VIDEO"
  # Disconnect the selected links before restoring propagated pad formats.
  sed -n 's/^MEDIA_CTL_L:\(.*\)\[1\]$/TPG_STOP_LINK:\1[0]/p' \
    "$ct_plan" >"$ct_route_dir/stop.plan"
  camera_tpg_apply_records "$ct_route_dir/stop.plan" TPG_STOP_LINK -l \
    "$ct_route_dir" || ct_restore_failed=1
  camera_tpg_run_logged "$ct_route_dir/pattern-restore.log" \
    v4l2-ctl -d "$ct_subdev" --set-ctrl="test_pattern=$ct_original_pattern" || ct_restore_failed=1
  camera_tpg_apply_records "$ct_plan" TPG_RESTORE_FORMAT -V \
    "$ct_route_dir" || ct_restore_failed=1
  camera_tpg_run_logged "$ct_route_dir/video-restore.log" \
    v4l2-ctl -d "$VIDEO" --set-fmt-video="$ct_original_video" || ct_restore_failed=1
  camera_tpg_apply_records "$ct_plan" TPG_RESTORE_LINK -l \
    "$ct_route_dir" || ct_restore_failed=1
  camera_tpg_run_logged "$ct_route_dir/restored-topology.log" \
    media-ctl -d "$ct_media" -p || ct_restore_failed=1
  camera_tpg_run_logged "$ct_route_dir/restore-verify.log" python3 "$ct_parser" \
    "$ct_route_dir/restored-topology.log" --verify-restored "$ct_plan" || ct_restore_failed=1
  ct_restored_pattern=$(camera_tpg_pattern_read "$ct_subdev" \
    "$ct_route_dir/pattern-restored-state.log") || ct_restore_failed=1
  [ "$ct_restored_pattern" = "$ct_original_pattern" ] || ct_restore_failed=1
  camera_tpg_run_logged "$ct_route_dir/video-restored-state.log" \
    v4l2-ctl -d "$VIDEO" --get-fmt-video || ct_restore_failed=1
  ct_restored_video=$(camera_tpg_video_state "$ct_route_dir/video-restored-state.log") || ct_restore_failed=1
  [ "$ct_restored_video" = "$ct_original_video" ] || ct_restore_failed=1
  if [ "$ct_restore_failed" -eq 0 ]; then
    ct_restore_pending=0
    log_info "Original TPG control, pad formats, links and video format restored"
  else
    log_error "TPG state restoration failed, inspect $ct_route_dir before reusing the camera"
  fi
  return "$ct_restore_failed"
}

# camera_tpg_capture <yavta|gstreamer> <frames> <output-directory>
# Capture a finite frame set and require all requested nonempty frame files.
camera_tpg_capture() (
  : "${ct_route_dir:?TPG route directory is required}"
  ct_capture_method="$1"
  ct_frames="$2"
  ct_capture_dir="$3"
  mkdir "$ct_capture_dir" || return 1
  if [ "$ct_capture_method" = yavta ]; then
    if grep -Eq 'Video Capture Multiplanar|Video Capture MPlane' "$ct_route_dir/video-caps.log"; then
      ct_buffer_type=capture-mplane
    else
      ct_buffer_type=capture
    fi
    camera_tpg_run_logged "$ct_route_dir/capture.log" yavta \
      -B "$ct_buffer_type" --capture="$ct_frames" -f "$YAVTA_FMT" \
      -s "${YAVTA_W}x${YAVTA_H}" --file="$ct_capture_dir/frame-#.bin" "$VIDEO" || return 1
    ct_file_glob='frame-*.bin'
  else
    : "${ct_gst_format:?GStreamer Bayer format is required}"
    camera_tpg_run_logged "$ct_route_dir/capture.log" gst-launch-1.0 -e -v \
      v4l2src "device=$VIDEO" "num-buffers=$ct_frames" \
      '!' "video/x-bayer,format=$ct_gst_format,width=$YAVTA_W,height=$YAVTA_H" \
      '!' bayer2rgb '!' videoconvert '!' jpegenc '!' multifilesink \
      "location=\"$ct_capture_dir/frame-%02d.jpg\"" || return 1
    ct_file_glob='frame-*.jpg'
  fi
  ct_count=$(find "$ct_capture_dir" -type f -name "$ct_file_glob" -size +0c | wc -l | tr -d '[:space:]')
  log_info "Captured $ct_count/$ct_frames nonempty frames, source=$SENSOR video=$VIDEO format=$YAVTA_FMT size=${YAVTA_W}x${YAVTA_H} directory=$ct_capture_dir"
  [ "$ct_count" -eq "$ct_frames" ]
)
