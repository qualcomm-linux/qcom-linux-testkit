#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/camera/lib_camera_rdi.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_gstreamer.sh"

usage() {
    printf '%s\n' \
      'Capture frames through discovered CAMSS TPG -> CSID -> RDI routes.' \
      'Usage: ./run.sh [--capture-method yavta|gstreamer] [--frames N]' \
      '                [--format MBUS] [--width N --height N] [--pattern N]' \
      '                [--timeout SECONDS] [--routes single|all]' \
      'Defaults: yavta, 5 frames, 60 seconds per operation, one route per CAMSS device.' \
      'Format and dimensions come from the active TPG pad.' \
      'Pattern defaults to the advertised Color bars menu entry.' \
      'GStreamer captures JPEGs from unpacked 8-bit Bayer formats.' \
      'Prefer an enabled route, otherwise select a compatible route from the graph.' \
      'Use --routes all for exhaustive coverage. Original state is always restored.'
}

parse_args() {
    ct_method=yavta
    ct_frames=5
    ct_timeout=60
    ct_routes=single
    ct_format=""
    ct_width=""
    ct_height=""
    ct_pattern=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            --capture-method|--frames|--format|--width|--height|--pattern|--timeout|--routes)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --capture-method) ct_method="$2" ;;
                    --frames) ct_frames="$2" ;;
                    --format) ct_format="$2" ;;
                    --width) ct_width="$2" ;;
                    --height) ct_height="$2" ;;
                    --pattern) ct_pattern="$2" ;;
                    --timeout) ct_timeout="$2" ;;
                    --routes)
                        ct_routes="$2"
                        ;;
                esac
                shift 2
                ;;
            *)
                log_error "Unknown option: $1"
                return 1
                ;;
        esac
    done
    case "$ct_method" in
        yavta|gstreamer) ;;
        *) return 1 ;;
    esac
    case "$ct_routes" in
        single|all)
            ;;
        *)
            return 1
            ;;
    esac
    for ct_number in "$ct_frames" "$ct_timeout" "${ct_width:-1}" "${ct_height:-1}" "${ct_pattern:-1}"; do
        case "$ct_number" in
            ''|0*|*[!0-9]*) return 1 ;;
        esac
        [ "${#ct_number}" -le 9 ] || return 1
    done
    if [ -n "$ct_width" ] && [ -z "$ct_height" ] ||
       [ -n "$ct_height" ] && [ -z "$ct_width" ]; then
        return 1
    fi
    if [ -n "$ct_format" ] && ! printf '%s\n' "$ct_format" | \
      grep -Eq '^S(RGGB|GRBG|GBRG|BGGR)(8_1X8|10_1X10|12_1X12|14_1X14)$'; then
        return 1
    fi
}

parse_args "$@"
ct_args_rc=$?
TESTNAME=Camera_TPG_RDI_RAW_FrameCapture
RES_FILE="$PWD/$TESTNAME.res"
if [ "$ct_method" = gstreamer ]; then
    TESTNAME=Camera_TPG_RDI_JPEG_FrameCapture
    RES_FILE="$PWD/$TESTNAME.res"
fi
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if [ "$ct_args_rc" -ne 0 ]; then
    usage
    test_result_finish FAIL "Invalid options, use --help and positive numeric values, width and height must be paired"
fi
ct_restore_pending=0
# shellcheck disable=SC2034 # Invoked by shared result finalization.
TEST_RESULT_CLEANUP=camera_tpg_restore
trap 'test_result_finish FAIL "TPG capture interrupted, restoring the owned route"' HUP INT TERM

ct_run_dir=$(test_create_run_directory "$PWD/tpg-capture") || \
    test_result_finish FAIL "Cannot create TPG artifacts under the invocation directory $PWD"
ct_parser=$(camera_rdi_find_parser)
[ -n "$ct_parser" ] || test_result_finish FAIL "Camera topology parser is missing from the testkit checkout"

# shellcheck disable=SC2034 # Shared dependency helper must return to this runner.
CHECK_DEPS_NO_EXIT=1
if ! check_dependencies media-ctl v4l2-ctl python3; then
    test_result_finish SKIP "TPG discovery needs media-ctl, v4l2-ctl and python3, provision these tools on the image"
fi
if [ "$ct_method" = yavta ]; then
    if ! check_dependencies yavta; then
        test_result_finish SKIP "RAW frame capture requires yavta, install or provision it before running this definition"
    fi
else
    if ! check_dependencies gst-launch-1.0 gst-inspect-1.0; then
        test_result_finish SKIP "JPEG capture requires gst-launch-1.0 and gst-inspect-1.0"
    fi
    ct_missing_plugins=0
    for ct_plugin in v4l2src bayer2rgb videoconvert jpegenc multifilesink; do
        if ! camera_tpg_run_logged "$ct_run_dir/$ct_plugin.log" gst-inspect-1.0 "$ct_plugin"; then
            if grep -qi 'No such element or plugin' "$ct_run_dir/$ct_plugin.log"; then
                ct_missing_plugins=1
            else
                test_result_finish FAIL "GStreamer inspection failed for $ct_plugin, check $ct_run_dir/$ct_plugin.log for timeout or plugin initialization faults"
            fi
        fi
    done
    if [ "$ct_missing_plugins" -eq 1 ]; then
        if [ "${CHECK_DEPS_RECOVER:-1}" = 1 ] && pkg_check_dependencies_recover_enabled; then
            if ! pkg_ensure_host_distro_package_set_present camera-tpg-gstreamer; then
                log_warn "TPG GStreamer package recovery was unavailable, checking image-provided elements again"
            fi
        fi
        for ct_plugin in v4l2src bayer2rgb videoconvert jpegenc multifilesink; do
            if ! camera_tpg_run_logged "$ct_run_dir/$ct_plugin-recheck.log" gst-inspect-1.0 "$ct_plugin"; then
                if grep -qi 'No such element or plugin' "$ct_run_dir/$ct_plugin-recheck.log"; then
                    test_result_finish SKIP "JPEG capture requires GStreamer element $ct_plugin, provision the corresponding plugin package or use the RAW definition"
                fi
                test_result_finish FAIL "GStreamer inspection failed for $ct_plugin after recovery, inspect $ct_run_dir/$ct_plugin-recheck.log"
            fi
        done
    fi
fi

ct_driver_regex='qcom[-_]camss|msm[-_]camss|camss|msm_csid[0-9]*|msm_tpg[0-9]*|msm_vfe[0-9]*|csid|tpg|vfe'
scan_dmesg_errors "$ct_run_dir/initial" "$ct_driver_regex" || true
ct_initial_dmesg_status="$DMESG_ACCESS_STATUS"
ct_seen_media=0
ct_media_names=" "
for ct_media_sys in /sys/bus/media/devices/media* /sys/class/media/media*; do
    if [ ! -d "$ct_media_sys" ]; then
        continue
    fi
    ct_media_name=${ct_media_sys##*/}
    case "$ct_media_names" in
        *" $ct_media_name "*)
            continue
            ;;
    esac
    ct_parent=$(camera_rdi_media_parent "$ct_media_sys") || {
        log_info "Media candidate=$ct_media_sys has no bound parent driver"
        continue
    }
    ct_driver=$(readlink -f "$ct_parent/driver" 2>/dev/null || true)
    log_info "Media candidate=$ct_media_sys parent=$ct_parent driver=${ct_driver:-unavailable}"
    ct_media_names="$ct_media_names$ct_media_name "
    if [ "${ct_driver##*/}" != qcom-camss ]; then
        continue
    fi
    ct_seen_media=$((ct_seen_media + 1))
    ct_media="/dev/$ct_media_name"
    ct_dt=$(readlink -f "$ct_parent/of_node" 2>/dev/null || true)
    log_info "CAMSS device=$ct_media driver=$ct_driver DT=${ct_dt:-unavailable} kernel=$(uname -r)"
    if [ -n "$ct_dt" ] && [ -d "$ct_dt" ]; then
        log_info "CAMSS compatible=$(dt_property_text "$ct_dt" compatible)"
        if ! dt_node_enabled "$ct_dt"; then
            test_result_record FAIL "Bound CAMSS device $ct_media has a disabled DT node $ct_dt"
            continue
        fi
    fi
    if ! camera_tpg_run_logged "$ct_run_dir/${ct_media##*/}-topology.log" media-ctl -d "$ct_media" -p; then
        test_result_record FAIL "Cannot read bound CAMSS topology $ct_media, check device permissions and driver state"
        continue
    fi
    set -- python3 "$ct_parser" "$ct_run_dir/${ct_media##*/}-topology.log" \
      --source tpg --routes "$ct_routes" --capture-method "$ct_method"
    [ -z "$ct_format" ] || set -- "$@" --format "$ct_format"
    [ -z "$ct_width" ] || set -- "$@" --width "$ct_width" --height "$ct_height"
    run_with_timeout "$ct_timeout" "$@" >"$ct_run_dir/${ct_media##*/}.plans" 2>"$ct_run_dir/${ct_media##*/}-parser.log"
    ct_parser_rc=$?
    log_file_with_label TPG-PARSER "$ct_run_dir/${ct_media##*/}-parser.log"
    case "$ct_parser_rc" in
        2)
            test_result_record SKIP "CAMSS $ct_media exposes no TPG entity, this image needs a driver with native TPG support"
            continue
            ;;
        0) ;;
        3)
            test_result_record SKIP "CAMSS $ct_media has no unpacked 8-bit Bayer TPG route for JPEG, use RAW capture or select an advertised 8-bit format with --format"
            continue
            ;;
        *)
            if camera_rdi_subdev_nodes_missing "$ct_run_dir/${ct_media##*/}-topology.log"; then
                camera_rdi_log_async_state || true
                test_result_record FAIL "CAMSS $ct_media registered no subdevice nodes, its async notifier is incomplete, see [ASYNC] for the devices it waits on"
                continue
            fi
            test_result_record FAIL "TPG exists on $ct_media but no restorable CSID/RDI capture route was discovered, inspect the topology artifact"
            continue
            ;;
    esac
    if ! awk -v directory="$ct_run_dir" -v media="${ct_media##*/}" '
      BEGIN { route = 0 }
      /^--$/ {
        if (file != "") {
          status = close(file)
          file = ""
          if (status != 0) exit 1
        }
        route++
        next
      }
      NF {
        file = directory "/" media "-route-" route ".plan"
        print > file
      }
      END { if (file != "" && close(file) != 0) exit 1 }
    ' "$ct_run_dir/${ct_media##*/}.plans"; then
        test_result_finish FAIL "Cannot generate complete TPG route files for $ct_media, no graph changes were made"
    fi
    for ct_plan in "$ct_run_dir/${ct_media##*/}"-route-*.plan; do
        [ -f "$ct_plan" ] || continue
        parse_pipeline_block "$ct_plan"
        ct_subdev=$(sed -n 's/^TPG_SUBDEV://p' "$ct_plan")
        ct_route_dir="${ct_plan%.plan}"
        mkdir "$ct_route_dir" || test_result_finish FAIL "Cannot create route artifacts $ct_route_dir"
        log_file_with_label TPG-ROUTE "$ct_plan"
        if [ ! -c "$VIDEO" ] || [ ! -c "$ct_subdev" ]; then
            test_result_record FAIL "Discovered TPG route lacks character devices, source=$ct_subdev video=$VIDEO"
            continue
        fi
        if [ "$ct_method" = gstreamer ]; then
            ct_gst_format=$(camera_bayer_format_to_gst_string "$YAVTA_FMT") || {
                test_result_record SKIP "JPEG route $SENSOR to $VIDEO uses $YAVTA_FMT, use the RAW definition or select an advertised unpacked 8-bit Bayer format"
                continue
            }
            log_info "GStreamer Bayer format=$ct_gst_format for $VIDEO"
        fi
        if ! camera_tpg_run_logged "$ct_route_dir/pattern-menu.log" \
            v4l2-ctl -d "$ct_subdev" --list-ctrls-menus ||
           ! camera_tpg_run_logged "$ct_route_dir/video-caps.log" \
            v4l2-ctl -d "$VIDEO" -D ||
           ! camera_tpg_run_logged "$ct_route_dir/video-before.log" \
            v4l2-ctl -d "$VIDEO" --get-fmt-video; then
            test_result_record FAIL "Cannot query TPG controls or capture state, source=$ct_subdev video=$VIDEO"
            continue
        fi
        ct_selected_pattern=$(camera_tpg_select_pattern "$ct_route_dir/pattern-menu.log" "$ct_pattern") || {
            test_result_record SKIP "TPG $ct_subdev does not advertise the requested pattern or Color bars, select a nonzero native menu entry with --pattern"
            continue
        }
        ct_original_pattern=$(camera_tpg_pattern_read "$ct_subdev" "$ct_route_dir/pattern-before.log") || \
            test_result_finish FAIL "Cannot snapshot test_pattern on $ct_subdev, no graph changes were made"
        ct_original_video=$(camera_tpg_video_state "$ct_route_dir/video-before.log") || \
            test_result_finish FAIL "Cannot snapshot the CAMSS video format on $VIDEO, no graph changes were made"
        log_info "Original pattern=$ct_original_pattern video-format=$ct_original_video"
        # shellcheck disable=SC2034 # Ownership is consumed by camera_tpg_restore.
        ct_restore_pending=1
        ct_setup_failed=0
        camera_tpg_apply_records "$ct_plan" TPG_DISABLE_LINK -l "$ct_route_dir" || ct_setup_failed=1
        if [ "$ct_setup_failed" -eq 0 ]; then
            camera_tpg_apply_records "$ct_plan" MEDIA_CTL_V -V "$ct_route_dir" || ct_setup_failed=1
        fi
        if [ "$ct_setup_failed" -eq 0 ]; then
            camera_tpg_apply_records "$ct_plan" MEDIA_CTL_L -l "$ct_route_dir" || ct_setup_failed=1
        fi
        if [ "$ct_setup_failed" -eq 0 ]; then
            camera_tpg_run_logged "$ct_route_dir/pattern-set.log" v4l2-ctl \
                -d "$ct_subdev" --set-ctrl="test_pattern=$ct_selected_pattern" || ct_setup_failed=1
            ct_active_pattern=$(camera_tpg_pattern_read "$ct_subdev" \
                "$ct_route_dir/pattern-active.log") || ct_setup_failed=1
            [ "$ct_active_pattern" = "$ct_selected_pattern" ] || ct_setup_failed=1
            camera_tpg_run_logged "$ct_route_dir/configured-topology.log" \
                media-ctl -d "$ct_media" -p || ct_setup_failed=1
            camera_tpg_run_logged "$ct_route_dir/configure-verify.log" python3 "$ct_parser" \
                "$ct_route_dir/configured-topology.log" --verify-configured "$ct_plan" || ct_setup_failed=1
        fi
        if [ "$ct_setup_failed" -ne 0 ]; then
            test_result_record FAIL "TPG route setup or readback failed, source=$SENSOR video=$VIDEO, native command logs are in $ct_route_dir"
        elif camera_tpg_capture "$ct_method" "$ct_frames" "$ct_route_dir/frames"; then
            test_result_record PASS "Captured $ct_frames frames, source=$SENSOR video=$VIDEO method=$ct_method pattern=$ct_selected_pattern format=$YAVTA_FMT size=${YAVTA_W}x${YAVTA_H}"
        else
            test_result_record FAIL "TPG frame capture failed or returned fewer than $ct_frames nonempty frames, source=$SENSOR video=$VIDEO, inspect $ct_route_dir/capture.log"
        fi
        if ! camera_tpg_restore; then
            test_result_finish FAIL "Original camera state could not be restored on $ct_media, stop before another route"
        fi
    done
done
if [ "$ct_seen_media" -eq 0 ]; then
    test_result_record SKIP "No media device is bound to qcom-camss, enable the CAMSS DT hardware and driver for TPG capture"
fi
scan_dmesg_errors "$ct_run_dir/final" "$ct_driver_regex" || true
if [ "$ct_initial_dmesg_status" = available ] && [ "$DMESG_ACCESS_STATUS" = available ]; then
    awk 'FILENAME == ARGV[1] { old[$0]++; next } old[$0] { old[$0]--; next } { print }' \
        "$ct_run_dir/initial/dmesg_errors.log" "$ct_run_dir/final/dmesg_errors.log" >"$ct_run_dir/new-driver-errors.log"
    if [ -s "$ct_run_dir/new-driver-errors.log" ]; then
        log_file_with_label TPG-DRIVER-ERROR "$ct_run_dir/new-driver-errors.log"
        test_result_record FAIL "New CAMSS/TPG/CSID/VFE faults appeared during capture, inspect $ct_run_dir/new-driver-errors.log"
    fi
else
    log_warn "Kernel-log delta is unavailable, native route readback and frame results remain authoritative"
fi
test_result_finish
