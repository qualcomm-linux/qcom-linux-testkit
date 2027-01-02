#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034 # VRF_* outputs are read by the suites.

# Shared helpers of the V4L2 encoder rotation and flip suites. Bitstream and
# control work is done by video_rf_client.py, the encode by iris_v4l2_test.
# Needs functestlib.sh and OUT_DIR, TIMEOUT, MIN_PSNR set by the suite.

# iris_v4l2_test failure markers and the hardware decode come from lib_video.sh.
# TOOLS is set by the suite's init_env; sourced on its own from the
# repository root (host checks), the library is found next to this one.
# shellcheck disable=SC1091
. "${TOOLS:-./Runner/utils}/lib_video.sh"

VRF_CID_ROTATE=0x980922
VRF_CID_HFLIP=0x980914
VRF_CID_VFLIP=0x980915
# iris_v4l2_test control names (its gV4l2KeyCIDMap keys: Rotate, HFlip, VFlip),
# overridable for tool builds that spell them differently.
VRF_NAME_ROTATE=${VRF_NAME_ROTATE:-Rotate}
VRF_NAME_HFLIP=${VRF_NAME_HFLIP:-HFlip}
VRF_NAME_VFLIP=${VRF_NAME_VFLIP:-VFlip}

# vrf_prepare <app-or-empty> <app-dir-or-empty>
vrf_prepare() {
    VRF_WHY=""
    VRF_PY=$(command -v python3 2>/dev/null || true)
    VRF_CLIENT="$TOOLS/video_rf_client.py"
    if [ -z "$VRF_PY" ] || [ ! -r "$VRF_CLIENT" ]; then
        VRF_WHY="python3 or $VRF_CLIENT is not available"
        return 1
    fi
    vrp_st=0
    if [ -n "$1" ]; then
        VRF_APP=$(test_resolve_executable iris_v4l2_test "$1") || vrp_st=$?
    else
        VRF_APP=$(test_resolve_executable iris_v4l2_test) || vrp_st=$?
        if [ "$vrp_st" -eq 1 ] && [ -n "$2" ] && [ -f "$2/iris_v4l2_test" ]; then
            vrp_st=0
            VRF_APP=$(test_resolve_executable iris_v4l2_test "$2/iris_v4l2_test") || vrp_st=$?
        fi
    fi
    if [ -z "$1" ] && [ "$vrp_st" -eq 1 ] && [ -f /data/vendor/iris_test_app/iris_v4l2_test ]; then
        vrp_st=0
        VRF_APP=$(test_resolve_executable iris_v4l2_test /data/vendor/iris_test_app/iris_v4l2_test) || vrp_st=$?
    fi
    if [ "$vrp_st" -ne 0 ]; then
        if [ -n "$2" ]; then
            if [ -d "$2" ]; then
                vrp_have="directory exists, iris_v4l2_test missing"
            else
                vrp_have="directory missing"
            fi
            log_info "iris_v4l2_test lookup: PATH none, $2 ($vrp_have), /data/vendor/iris_test_app none"
        fi
        VRF_WHY="iris_v4l2_test is not installed and no usable --app or --app-dir was given"
        return 1
    fi
    VRF_FFMPEG=$(command -v ffmpeg 2>/dev/null || true)
    if [ -n "$VRF_FFMPEG" ]; then
        VRF_DECODER="FFmpeg ($VRF_FFMPEG)"
    else
        VRF_DECODER="iris_v4l2_test hardware decode (no FFmpeg)"
    fi
    # Settle the wall clock once before the first measurement: boards without an
    # RTC step from 1970 at NTP sync. Durations use the monotonic clock.
    ensure_reasonable_clock || true
    wait_for_time_sync || true
    return 0
}

# vrf_find_node: first encoder node exposing rotate, hflip and vflip.
vrf_find_node() {
    "$VRF_PY" "$VRF_CLIENT" ctrl-nodes "$VRF_CID_ROTATE" "$VRF_CID_HFLIP" "$VRF_CID_VFLIP" 2>/dev/null | head -n 1
}

# vrf_no_node_verdict
# Called when no /dev/video node answers QUERYCTRL for the three controls.
# Sets VRF_WHY and returns 0 when that is a capability SKIP (every codec node
# opened and the bound codec lacks the controls, or the device tree enables
# no video-codec device), 1 when it is a FAIL:
#   - a video-codec device is enabled but no driver is bound to it; the
#     reason comes from device_unbound_reason (deferred supplier, probe
#     failure, driver present but not bound, no driver in the image);
#   - a node of a bound codec cannot be opened: the codec drivers load and
#     boot their firmware at the first open, so a firmware or core init
#     failure shows here; EACCES/EPERM names the permission; EBUSY with no
#     process holding a codec node means leaked sessions.
# EBUSY while another process holds a codec node is a SKIP naming the
# holders (the capacity belongs to that client).
# Prints the codec inventory and, on FAIL, the codec kernel lines.
# VRF_PLATFORM_DEVICES and VRF_V4L_CLASS override the sysfs directories for
# host checks.
vrf_no_node_verdict() {
    vn_ctl="ROTATE (0x980922), HFLIP (0x980914) and VFLIP (0x980915)"
    vn_plat=${VRF_PLATFORM_DEVICES:-/sys/bus/platform/devices}
    vn_v4l=${VRF_V4L_CLASS:-/sys/class/video4linux}
    vn_stack=$(video_runtime_stack_status 2>&1 >/dev/null | sed 's/^/  /')
    log_info "Codec nodes and bound drivers:"
    printf '%s\n' "${vn_stack:-  none}"
    # kernel log snapshot in the suite directory (OUT_DIR does not exist yet)
    vn_klog=$(mktemp "$PWD/vrf_klog.XXXXXX" 2>/dev/null) || vn_klog=""
    if [ -n "$vn_klog" ]; then
        dmesg >"$vn_klog" 2>/dev/null || true
    else
        log_warn "Kernel log snapshot unavailable (cannot create a file under $PWD): no probe-failure class, codec kernel lines come from live dmesg"
    fi
    # a bound platform device with a modalias, for device_driver_availability
    vn_ctrl=""
    for vn_dev in "$vn_plat"/*; do
        if [ -L "$vn_dev/driver" ] && [ -r "$vn_dev/modalias" ]; then
            vn_ctrl=$vn_dev
            break
        fi
    done
    vn_bound=""
    vn_unbound=""
    for vn_dev in "$vn_plat"/*video-codec*; do
        [ -e "$vn_dev" ] || continue
        vn_name=${vn_dev##*/}
        vn_compat=""
        if [ -r "$vn_dev/of_node/compatible" ]; then
            vn_compat=$(tr '\000' ' ' <"$vn_dev/of_node/compatible" | sed 's/ *$//')
        fi
        vn_why=$(device_unbound_reason "$vn_dev" "${vn_klog:-/dev/null}" "$vn_ctrl") || vn_why="unknown device_unbound_reason failed"
        case "$vn_why" in
            "bound "*)
                vn_bound="$vn_bound $vn_name (driver=${vn_why#bound }, compatible=${vn_compat:-unknown})"
                ;;
            *)
                vn_unbound="$vn_unbound $vn_name (compatible=${vn_compat:-unknown}, ${vn_why%% *}: ${vn_why#* })"
                ;;
        esac
    done
    log_info "video-codec platform devices: bound=[${vn_bound# }] unbound=[${vn_unbound# }]"
    # codec nodes, and the ones that exist but cannot be opened; the holders
    # are looked up over every node of the codec (the driver counts decoder
    # and encoder sessions together)
    vn_nodes=""
    for vn_cls in "$vn_v4l"/video*; do
        [ -e "$vn_cls" ] || continue
        case "$(readlink -f "$vn_cls/device" 2>/dev/null)" in
            *video-codec*) vn_nodes="$vn_nodes /dev/${vn_cls##*/}" ;;
        esac
    done
    vn_holders=""
    if [ -n "$vn_nodes" ]; then
        # shellcheck disable=SC2086 # one word per node
        vn_holders=$(device_node_holders $vn_nodes 2>/dev/null) || vn_holders=""
    fi
    vn_openerr=""
    vn_held=""
    for vn_line in $("$VRF_PY" "$VRF_CLIENT" ctrl-nodes "$VRF_CID_ROTATE" "$VRF_CID_HFLIP" "$VRF_CID_VFLIP" 2>&1 >/dev/null |
        awk '$1 == "OPENERR" { print $2 "=" $3 }'); do
        vn_node=${vn_line%%=*}
        vn_err=${vn_line#*=}
        case " $vn_nodes " in
            *" $vn_node "*) ;;
            *) continue ;;
        esac
        vn_parent=$(readlink -f "$vn_v4l/${vn_node##*/}/device" 2>/dev/null) || vn_parent=""
        case "$vn_err" in
            EBUSY)
                if [ -n "$vn_holders" ]; then
                    vn_held="$vn_held $vn_node (${vn_parent##*/}, EBUSY, held by $vn_holders)"
                else
                    vn_openerr="$vn_openerr $vn_node (${vn_parent##*/}): EBUSY with no process holding a codec node, the driver still counts closed sessions;"
                fi
                ;;
            EACCES|EPERM)
                vn_openerr="$vn_openerr $vn_node (${vn_parent##*/}): $vn_err, run as root or in the group owning the node;"
                ;;
            *)
                vn_openerr="$vn_openerr $vn_node (${vn_parent##*/}): $vn_err, the codec loads and boots its firmware at the first open, so a firmware or core init failure shows here;"
                ;;
        esac
    done
    log_info "codec nodes:${vn_nodes:- none} holders: ${vn_holders:-none visible}"
    [ -z "$vn_openerr" ] || log_info "codec nodes that cannot be opened:$vn_openerr"
    [ -z "$vn_held" ] || log_info "codec nodes held by another client:$vn_held"
    vn_rc=0
    if [ -n "$vn_unbound" ]; then
        VRF_WHY="The device tree enables the video codec${vn_unbound} but no driver is bound to it, so no V4L2 encoder node exists"
        vn_rc=1
    elif [ -n "$vn_openerr" ]; then
        VRF_WHY="A codec node cannot be opened, so its controls cannot be queried:${vn_openerr%;}"
        vn_rc=1
    elif [ -n "$vn_held" ]; then
        VRF_WHY="Another client holds every codec session, so the encoder controls cannot be queried:$vn_held"
    elif [ -n "$vn_bound" ]; then
        VRF_WHY="No /dev/video encoder node answers VIDIOC_QUERYCTRL for $vn_ctl; the bound codec${vn_bound} does not expose them"
    else
        VRF_WHY="No /dev/video encoder node answers VIDIOC_QUERYCTRL for $vn_ctl and the device tree enables no video-codec device"
    fi
    if [ "$vn_rc" -ne 0 ]; then
        log_info "Codec kernel lines:"
        if [ -n "$vn_klog" ]; then
            grep -iE 'iris|venus|vidc|video-codec|firmware' "$vn_klog" 2>/dev/null | tail -n 20
        else
            dmesg 2>/dev/null | grep -iE 'iris|venus|vidc|video-codec|firmware' | tail -n 20
        fi
    fi
    [ -z "$vn_klog" ] || rm -f "$vn_klog"
    return "$vn_rc"
}

# vrf_check_num <name> <value> <regex>: print the reason and return 1 when it does not match.
vrf_check_num() {
    if ! printf '%s\n' "$2" | grep -Eq "$3"; then
        echo "$1 must match $3, got '$2'"
        return 1
    fi
    return 0
}

# vrf_input <w> <h> <frames>: print the path of the (cached) NV12 input.
vrf_input() {
    vi_f="$OUT_DIR/in_$1x$2_$3.yuv"
    if [ ! -s "$vi_f" ]; then
        "$VRF_PY" "$VRF_CLIENT" yuv "$vi_f" "$1" "$2" "$3" || return 1
    fi
    printf '%s\n' "$vi_f"
}

# vrf_write_cfg <cfg> <codec> <profile> <w> <h> <frames> <input> <out> <rot> <hflip> <vflip> [<dyn-name> <dyn-frame>]
# Non-default rotate/flip are static controls; the optional dynamic control
# sets <dyn-name>=1 from frame <dyn-frame>.
vrf_write_cfg() {
    vw_codec=AVC
    if [ "$2" = hevc ]; then vw_codec=HEVC; fi
    # Level 5.0 covers every size up to 1920x1080 at 30 fps (H.264 needs 4.0,
    # HEVC 4.1) and is within the encoder level menu of every supported SoC;
    # the qcm6490 encoder offers H.264 and HEVC levels only up to 5.0, so a
    # fixed 5.1 is refused there (-ERANGE from the control core). Only
    # frames above 1920x1088 luma samples (3840x2160) need 5.1.
    vw_level=5.0
    if [ $(($4 * $5)) -gt 2228224 ]; then vw_level=5.1; fi
    {
        printf '{\n  "ExecutionMode": "Sequential",\n  "TestCases": [{\n'
        printf '    "Name": "Rotate flip %s",\n    "TestConfigs": {\n' "$vw_codec"
        printf '      "VideoDevice": "%s",\n      "Domain": "Encoder",\n' "$VRF_NODE"
        printf '      "InputPath": "%s",\n      "NumFrames": %s,\n' "$7" "$6"
        printf '      "CodecName": "%s",\n      "PixelFormat": "NV12",\n' "$vw_codec"
        printf '      "Width": %s,\n      "Height": %s,\n' "$4" "$5"
        printf '      "Outputpath": "%s",\n' "$8"
        printf '      "InputBufferCount": 32,\n      "OutputBufferCount": 32,\n'
        printf '      "OperatingRate": 30,\n      "FrameRate": 30,\n'
        printf '      "StaticControls": [\n'
        printf '                    {"Id": "Profile", "Vtype": "String", "Value": "%s"},\n' "$3"
        printf '                    {"Id": "Level", "Vtype": "String", "Value": "%s"},\n' "$vw_level"
        printf '                    {"Id": "FrameRC", "Vtype": "Int", "Value": 1},\n'
        printf '                    {"Id": "BitRate", "Vtype": "Int", "Value": 20000000},\n'
        printf '                    {"Id": "BitRateMode", "Vtype": "String", "Value": "CBR"},\n'
        printf '                    {"Id": "PrefixHeaderMode", "Vtype": "String", "Value": "JOINED"},\n'
        if [ "$9" -ne 0 ]; then
            printf '                    {"Id": "%s", "Vtype": "Int", "Value": %s},\n' "$VRF_NAME_ROTATE" "$9"
        fi
        if [ "${10}" -ne 0 ]; then
            printf '                    {"Id": "%s", "Vtype": "Int", "Value": 1},\n' "$VRF_NAME_HFLIP"
        fi
        if [ "${11}" -ne 0 ]; then
            printf '                    {"Id": "%s", "Vtype": "Int", "Value": 1},\n' "$VRF_NAME_VFLIP"
        fi
        printf '                    {"Id": "GOPSize", "Vtype": "Int", "Value": %s}\n' $(($6 * 4))
        printf '      ],\n      "DynamicControls": [\n'
        if [ -n "${12:-}" ]; then
            printf '                    {"Id": "%s", "Vtype": "Int", "Value": 1, "Fnum": %s}\n' "${12}" "${13}"
        fi
        printf '      ],\n      "MemoryType": "MMAP"\n    }\n  }]\n}\n'
    } >"$1"
}

# vrf_encode <cfg> <log>: 0 ok, 3 the tool rejects a control, 1 otherwise.
vrf_encode() {
    echo "CMD: $VRF_APP --config $1 --loglevel 15" >"$2"
    ve_rc=0
    run_with_timeout "$TIMEOUT" "$VRF_APP" --config "$1" --loglevel 15 >>"$2" 2>&1 || ve_rc=$?
    echo "END rc=$ve_rc" >>"$2"
    # iris_v4l2_test can exit 0 after printing a failure marker, so the exit
    # status alone is not a verdict.
    ve_marker=0
    if video_iris_output_has_failure "$2"; then
        ve_marker=1
    fi
    if [ "$ve_rc" -eq 0 ] && [ "$ve_marker" -eq 0 ]; then
        return 0
    fi
    # Only a rejection line that names one of the rotate/flip controls is a
    # SKIP; an unrelated control (Profile, GOPSize) rejection stays a failure.
    if grep -Ei 'unknown (control|id)|control .*(not (supported|found|exposed)|unsupported)|invalid (control|id)|unsupported control|not a valid control' "$2" |
        grep -Fqi -e "$VRF_NAME_ROTATE" -e "$VRF_NAME_HFLIP" -e "$VRF_NAME_VFLIP"; then
        return 3
    fi
    return 1
}

# VRF_FW_FAULT_RE: the codec core and firmware fault lines of msm_vidc and
# the Iris firmware (a firmware CPU watchdog, a firmware system error or
# Err_Fatal, the core force deinit that follows, and the sessions it drops).
# They mean the codec core failed, even when the case still produced output.
VRF_FW_FAULT_RE='received watchdog interrupt|CPU WD error received|system error received|received system error|Err_Fatal|force deinit core|session not available in core list|core not in valid state'

# vrf_kernel_faults <mark> <log> <tag>: the codec kernel fault scan of a case.
# Runs kernel_log_window_faults over the kernel log since kernel_log_mark
# printed <mark> (saved to <log>) and prints its parameters and result: the
# source, window status, lines read, the codec attribution filter, that no
# benign rule applies (every attributed fault block counts), the firmware
# fault rule VRF_FW_FAULT_RE (each matching line counts too), the counted line
# count and the counted lines. VRF_KFAULT_FIRST is the first counted line.
# Returns 0 when a fault was counted, 1 for a clean window, 2 when the kernel
# log could not be read.
vrf_kernel_faults() {
    vkf_re='iris|venus|vidc|v4l2|videobuf|vb2'
    VRF_KFAULT_FIRST=""
    vkf_rc=0
    kernel_log_window_faults "$1" "$2" "$vkf_re" "$VRF_FW_FAULT_RE" || vkf_rc=$?
    vkf_lines=$(wc -l 2>/dev/null <"$2" | tr -d ' ') || vkf_lines=0
    vkf_hits=$(grep -c . "$2.faults" 2>/dev/null) || vkf_hits=0
    case "$vkf_rc" in
        0) vkf_res=fault ;;
        1) vkf_res=clean ;;
        *) vkf_res="unreadable, no clean window claimed" ;;
    esac
    log_info "[KSCAN-$3] source=dmesg since the case start window=${KERNEL_LOG_SINCE_STATUS:-unknown} lines_read=${vkf_lines:-0} attribution='$vkf_re' blocks=oops/BUG/WARNING/panic/abort/lockup/RCU stall/hung task/UBSAN/refcount/SMMU fault fw_fault_rule='$VRF_FW_FAULT_RE' benign_rules=none counted_lines=$vkf_hits result=$vkf_res"
    if [ "$vkf_rc" -eq 0 ]; then
        log_file_with_label_escaped "KERNEL-FAULT-$3" "$2.faults" 20
        VRF_KFAULT_FIRST=$(head -n 1 "$2.faults" 2>/dev/null | tr '|' '/')
    fi
    return "$vkf_rc"
}

# vrf_fail_kernel_lines <mark> <tag>: after a failed encode or decode, print
# the codec kernel lines logged since kernel_log_mark printed <mark>, so the
# console carries the driver side of the failure (a stalled session, a
# firmware error) and not only the tool's output. It decides no verdict; it
# prints its source, window status, lines read, filter and matched count,
# then the first 15 and the last 25 matched lines (all of them up to 40), so
# the line that started a burst of teardown errors is not cut. Every line of
# the firmware fault rule VRF_FW_FAULT_RE is printed first (up to 20).
# VRF_KLINE_FIRST, for the FAIL reason, is the first firmware fault line;
# without one, the first matched line that reports an error (err, fail,
# fatal, watchdog, timeout) once the msm_vidc level prefix ("msm_vidc: err :",
# on every msm_vidc line) is removed, skipping the per-session note msm_vidc
# prints at every encode start (missing parent PIX_FMTS for LTR_COUNT).
# Always returns 0.
vrf_fail_kernel_lines() {
    VRF_KLINE_FIRST=""
    vfk_log="$OUT_DIR/$2.fail.kernel.log"
    vfk_re='iris|venus|vidc|video-codec|v4l2|videobuf|vb2|smmu|remoteproc'
    if [ -z "$1" ] || ! kernel_log_since "$1" "$vfk_log" 2>/dev/null; then
        log_info "[KERNEL-$2] codec kernel lines unavailable: no kernel log mark or dmesg unreadable"
        return 0
    fi
    grep -iE "$vfk_re" "$vfk_log" >"$vfk_log.codec" 2>/dev/null || true
    vfk_n=$(wc -l 2>/dev/null <"$vfk_log.codec" | tr -d ' ')
    vfk_n=${vfk_n:-0}
    vfk_err='err|fail|fatal|watchdog|timeout'
    vfk_benign='missing parent PIX_FMTS for LTR_COUNT'
    grep -E "$VRF_FW_FAULT_RE" "$vfk_log.codec" >"$vfk_log.fw" 2>/dev/null || true
    vfk_fw=$(grep -c . "$vfk_log.fw" 2>/dev/null) || vfk_fw=0
    if [ "$vfk_fw" -gt 0 ]; then
        vfk_rule=fw_fault
        VRF_KLINE_FIRST=$(head -n 1 "$vfk_log.fw" | tr '|' '/')
    else
        vfk_rule=error
        VRF_KLINE_FIRST=$(awk -v re="$vfk_err" -v benign="$vfk_benign" '
            {
                m = $0
                sub(/msm_vidc: [a-z]+ : /, "", m)
                if (index(m, benign)) next
                if (tolower(m) ~ re) { print; exit }
            }' "$vfk_log.codec" 2>/dev/null | tr '|' '/')
    fi
    if [ "$vfk_n" -le 40 ]; then
        vfk_shown="all $vfk_n"
        cp "$vfk_log.codec" "$vfk_log.shown" 2>/dev/null || : >"$vfk_log.shown"
    else
        vfk_shown="first 15 and last 25 of $vfk_n"
        {
            head -n 15 "$vfk_log.codec"
            printf '... %s matched lines omitted, all in %s\n' "$((vfk_n - 40))" "$vfk_log.codec"
            tail -n 25 "$vfk_log.codec"
        } >"$vfk_log.shown" 2>/dev/null || true
    fi
    log_info "[KERNEL-$2] source=dmesg since the case start window=${KERNEL_LOG_SINCE_STATUS:-unknown} lines_read=$(wc -l <"$vfk_log" | tr -d ' ') filter='$vfk_re' matched=$vfk_n shown=$vfk_shown fw_fault_rule='$VRF_FW_FAULT_RE' fw_fault_lines=$vfk_fw error_rule='$vfk_err' (after the msm_vidc level prefix) benign='$vfk_benign' first_error=${VRF_KLINE_FIRST:-none} (rule $vfk_rule)"
    log_file_with_label_escaped "KERNEL-FW-FAULT-$2" "$vfk_log.fw" 20
    log_file_with_label_escaped "KERNEL-$2" "$vfk_log.shown" 41
    return 0
}

# vrf_decode <codec> <bitstream> <w> <h> <frames> <out-nv12>: decode the stream
# into <frames> w x h NV12 frames with FFmpeg when installed, otherwise with
# iris_v4l2_test on the hardware decoder (video_iris_decode_output), whose
# output the client crops from the decoder's aligned size. The log is
# <out-nv12>.decode.log; 0 when <out-nv12> was written, 1 otherwise.
vrf_decode() {
    vd_log="$6.decode.log"
    rm -f "$6" "$6.raw"
    if [ -n "$VRF_FFMPEG" ]; then
        "$VRF_FFMPEG" -nostdin -hide_banner -v error -y -f "$(vrf_codec_fmt "$1")" -i "$2" \
            -pix_fmt nv12 -f rawvideo "$6" >"$vd_log" 2>&1 && [ -s "$6" ]
        return
    fi
    vd_codec=AVC
    if [ "$1" = hevc ]; then vd_codec=HEVC; fi
    {
        printf '{\n  "ExecutionMode": "Sequential",\n  "TestCases": [{\n'
        printf '    "Name": "Rotate flip %s decode",\n    "TestConfigs": {\n' "$vd_codec"
        printf '      "Domain": "Decoder",\n      "InputPath": "./%s",\n' "${2##*/}"
        printf '      "NumFrames": -1,\n      "CodecName": "%s",\n' "$vd_codec"
        printf '      "PixelFormat": "NV12",\n      "Width": %s,\n      "Height": %s,\n' "$3" "$4"
        printf '      "Outputpath": "",\n'
        printf '      "InputBufferCount": 16,\n      "OutputBufferCount": 16,\n'
        printf '      "MemoryType": "MMAP"\n    }\n  }]\n}\n'
    } >"$6.in.json"
    VIDEO_APP=$VRF_APP
    if ! video_iris_decode_output "$6.in.json" "$(dirname "$2")" "$6.raw" "$vd_log" "$TIMEOUT"; then
        rm -f "$6.raw"
        return 1
    fi
    vd_st=0
    "$VRF_PY" "$VRF_CLIENT" nv12-crop "$6.raw" "$6" "$3" "$4" "$5" >>"$vd_log" 2>&1 || vd_st=$?
    rm -f "$6.raw"
    [ "$vd_st" -eq 0 ] && [ -s "$6" ]
}

# vrf_stat <file> <key>
vrf_stat() {
    sed -n "s/^$2=//p" "$1" | head -n 1
}

# vrf_codec_fmt <avc|hevc>: FFmpeg demuxer name.
vrf_codec_fmt() {
    if [ "$1" = avc ]; then echo h264; else echo hevc; fi
}

# vrf_verdict <tag> <STATUS> <reason> [encode-cs] [psnr] [dir]
vrf_verdict() {
    printf '%s|%s|%s|%s|%s\n' "$2" "$3" "${4:-}" "${5:-}" "${6:-}" >"$OUT_DIR/$1.verdict"
}

# vrf_vfield <tag> <1..5>: field of the verdict file.
vrf_vfield() {
    [ -r "$OUT_DIR/$1.verdict" ] || return 1
    awk -F'|' -v n="$2" 'NR == 1 { print $n }' "$OUT_DIR/$1.verdict"
}

vrf_uptime_cs() {
    awk '{ printf "%d\n", $1 * 100 }' /proc/uptime
}

# vrf_pixels <tag> <codec> <w> <h> <frames> <rot> <hflip> <vflip> <encode-cs>
# Decode <tag>'s stream and compare its luma with the input transformed on the
# host. Sets VRF_PX_PSNR and VRF_PX_DIR and returns 0 when the PSNR goal is met;
# writes a FAIL verdict and returns 1 otherwise.
vrf_pixels() {
    vp_tag=$1 vp_codec=$2 vp_w=$3 vp_h=$4 vp_n=$5 vp_rot=$6 vp_hf=$7 vp_vf=$8 vp_cs=$9
    VRF_PX_PSNR=""
    VRF_PX_DIR=""
    vp_ew=$vp_w
    vp_eh=$vp_h
    if [ "$vp_rot" -eq 90 ] || [ "$vp_rot" -eq 270 ]; then
        vp_ew=$vp_h
        vp_eh=$vp_w
    fi
    if ! vp_in=$(vrf_input "$vp_w" "$vp_h" "$vp_n"); then
        vrf_verdict "$vp_tag" FAIL "cannot generate the ${vp_w}x${vp_h} input for the pixel check" "$vp_cs"
        return 1
    fi
    vp_dec="$OUT_DIR/$vp_tag.nv12"
    vp_mark=$(kernel_log_mark) || vp_mark=""
    if ! vrf_decode "$vp_codec" "$OUT_DIR/$vp_tag.bit" "$vp_ew" "$vp_eh" "$vp_n" "$vp_dec"; then
        log_file_tail_with_label "DECODE-$vp_tag" "$vp_dec.decode.log" 30
        vrf_fail_kernel_lines "$vp_mark" "$vp_tag.decode"
        vrf_verdict "$vp_tag" FAIL "$VRF_DECODER could not decode the ${vp_ew}x${vp_eh} $vp_codec stream${VRF_KLINE_FIRST:+, first codec kernel error: $VRF_KLINE_FIRST} (see $vp_dec.decode.log)" "$vp_cs"
        return 1
    fi
    vp_pr=0
    "$VRF_PY" "$VRF_CLIENT" psnr-xform "$vp_in" "$vp_dec" "$vp_w" "$vp_h" "$vp_rot" "$vp_hf" "$vp_vf" "$vp_n" "$OUT_DIR/rf_conv" \
        >"$OUT_DIR/$vp_tag.psnr" 2>&1 || vp_pr=$?
    log_file_with_label "PSNR-$vp_tag" "$OUT_DIR/$vp_tag.psnr" 20
    VRF_PX_PSNR=$(vrf_stat "$OUT_DIR/$vp_tag.psnr" psnr_min)
    VRF_PX_DIR=$(vrf_stat "$OUT_DIR/$vp_tag.psnr" psnr_dir)
    if [ "$vp_pr" -ne 0 ] || [ -z "$VRF_PX_PSNR" ]; then
        vrf_verdict "$vp_tag" FAIL "decoded output has no comparable frames against the transformed input (see $OUT_DIR/$vp_tag.psnr)" "$vp_cs"
        return 1
    fi
    if ! awk -v v="$VRF_PX_PSNR" -v m="$MIN_PSNR" 'BEGIN { exit !(v + 0 >= m + 0) }'; then
        vrf_verdict "$vp_tag" FAIL "luma PSNR min=$VRF_PX_PSNR dB below $MIN_PSNR dB against the input transformed with rotate=$vp_rot hflip=$vp_hf vflip=$vp_vf (best direction $VRF_PX_DIR)" "$vp_cs" "$VRF_PX_PSNR" "$VRF_PX_DIR"
        return 1
    fi
    return 0
}

# vrf_case_pixels <tag> <codec> <w> <h> <frames> <rot> <hflip> <vflip>
# The pixel check of a case vrf_case ran with check-pixels 2 (deferred, so a
# concurrent run holds only its encoder sessions while the encodes overlap).
# Leaves a non-PASS verdict as it is; otherwise rewrites it with the PSNR, or
# as FAIL when the check fails or the codec stack logged kernel faults.
vrf_case_pixels() {
    [ "$(vrf_vfield "$1" 1)" = PASS ] || return 0
    vcp_cs=$(vrf_vfield "$1" 3)
    vcp_note=$(vrf_vfield "$1" 2)
    vcp_mark=$(kernel_log_mark) || vcp_mark=""
    vrf_pixels "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$vcp_cs" || return 1
    if [ -n "$vcp_mark" ]; then
        vcp_k=0
        vrf_kernel_faults "$vcp_mark" "$OUT_DIR/$1.decode.kernel.log" "$1.decode" || vcp_k=$?
        if [ "$vcp_k" -eq 0 ]; then
            vrf_verdict "$1" FAIL "codec stack logged kernel faults during the pixel check decode, first: $VRF_KFAULT_FIRST" "$vcp_cs" "$VRF_PX_PSNR" "$VRF_PX_DIR"
            return 1
        fi
    fi
    vrf_verdict "$1" PASS "${vcp_note%, pixel check deferred}, PSNR min=$VRF_PX_PSNR dB >= $MIN_PSNR dB dir=$VRF_PX_DIR" "$vcp_cs" "$VRF_PX_PSNR" "$VRF_PX_DIR"
    return 0
}

# vrf_case <tag> <codec> <profile> <w> <h> <frames> <rot> <hflip> <vflip> <check-pixels 0|1|2>
# check-pixels 2 defers the pixel check to vrf_case_pixels.
# One encode and its checks. Needs VRF_NODE, OUT_DIR, TIMEOUT, MIN_PSNR. Always
# writes $OUT_DIR/<tag>.verdict and prints the evidence; safe in a subshell.
vrf_case() {
    vc_tag=${1:?} vc_codec=$2 vc_w=$4 vc_h=$5 vc_n=$6 vc_rot=$7 vc_hf=$8 vc_vf=$9
    vc_px=${10}
    vc_bit="$OUT_DIR/$vc_tag.bit"
    rm -f "$vc_bit" "${OUT_DIR:?}/$vc_tag.nv12"
    if ! vc_in=$(vrf_input "$vc_w" "$vc_h" "$vc_n"); then
        vrf_verdict "$vc_tag" FAIL "cannot generate the ${vc_w}x${vc_h} input"
        return 1
    fi
    vrf_write_cfg "$OUT_DIR/$vc_tag.json" "$vc_codec" "$3" "$vc_w" "$vc_h" "$vc_n" "$vc_in" "$vc_bit" "$vc_rot" "$vc_hf" "$vc_vf"
    vc_mark=$(kernel_log_mark) || vc_mark=""
    # printed before the timed window, so the KPI duration does not include it
    log_info "[run] $VRF_APP --config $OUT_DIR/$vc_tag.json --loglevel 15 (timeout ${TIMEOUT}s, log $OUT_DIR/$vc_tag.log)"
    vc_t0=$(vrf_uptime_cs)
    vc_rc=0
    vrf_encode "$OUT_DIR/$vc_tag.json" "$OUT_DIR/$vc_tag.log" || vc_rc=$?
    vc_cs=$(($(vrf_uptime_cs) - vc_t0))
    if [ "$vc_rc" -eq 3 ]; then
        log_file_tail_with_label "ENC-$vc_tag" "$OUT_DIR/$vc_tag.log" 15
        vrf_verdict "$vc_tag" SKIP "iris_v4l2_test does not accept $VRF_NAME_ROTATE/$VRF_NAME_HFLIP/$VRF_NAME_VFLIP, map them with VRF_NAME_* (see README)"
        return 3
    fi
    if [ "$vc_rc" -ne 0 ]; then
        # The tool's first error is often far above the replayed tail. Its
        # node scan logs every absent /dev/videoN as an error (ENOENT); those
        # lines are counted, not replayed, so the real error is shown.
        vc_scan=$(grep -c 'Failed to open video device: .*(No such file or directory)' \
            "$OUT_DIR/$vc_tag.log" 2>/dev/null) || vc_scan=0
        grep -n -E '\[E\]|[Ee]rror|FAILED|[Ff]ailed|[Uu]nsupported|not supported|[Ii]nvalid|need ' \
            "$OUT_DIR/$vc_tag.log" 2>/dev/null |
            grep -v 'Failed to open video device: .*(No such file or directory)' |
            head -n 20 >"$OUT_DIR/$vc_tag.errors" || true
        log_info "[APP-ERRORS-$vc_tag] skipped $vc_scan absent-node scan lines (Failed to open video device ... No such file or directory)"
        log_file_with_label "APP-ERRORS-$vc_tag" "$OUT_DIR/$vc_tag.errors" 20
        log_file_tail_with_label "ENC-$vc_tag" "$OUT_DIR/$vc_tag.log" 30
        vrf_fail_kernel_lines "$vc_mark" "$vc_tag"
        # The tool ORs its setup return codes and still encodes, so a refused
        # control or parameter is only named by its own line.
        vc_setup=$(grep -m 1 -E 'setCo[n]?trol failed|setParm failed' "$OUT_DIR/$vc_tag.log" 2>/dev/null | tr '|' '/') || vc_setup=""
        vrf_verdict "$vc_tag" FAIL "encode failed (rotate=$vc_rot hflip=$vc_hf vflip=$vc_vf ${vc_w}x${vc_h} $vc_codec)${vc_setup:+, tool setup: $vc_setup}${VRF_KLINE_FIRST:+, first codec kernel error: $VRF_KLINE_FIRST} on $VRF_NODE, see $OUT_DIR/$vc_tag.log" "$vc_cs"
        return 1
    fi
    if [ ! -s "$vc_bit" ] || ! "$VRF_PY" "$VRF_CLIENT" sps "$vc_bit" "$vc_codec" >"$OUT_DIR/$vc_tag.sps" 2>&1; then
        log_file_with_label "SPS-$vc_tag" "$OUT_DIR/$vc_tag.sps" 10
        log_file_tail_with_label "ENC-$vc_tag" "$OUT_DIR/$vc_tag.log" 40
        vrf_fail_kernel_lines "$vc_mark" "$vc_tag"
        vrf_verdict "$vc_tag" FAIL "$vc_bit is missing, empty or has no parsable $vc_codec SPS${VRF_KLINE_FIRST:+, first codec kernel error: $VRF_KLINE_FIRST}" "$vc_cs"
        return 1
    fi
    log_file_with_label "SPS-$vc_tag" "$OUT_DIR/$vc_tag.sps" 10
    vc_ew=$vc_w
    vc_eh=$vc_h
    if [ "$vc_rot" -eq 90 ] || [ "$vc_rot" -eq 270 ]; then
        vc_ew=$vc_h
        vc_eh=$vc_w
    fi
    vc_gw=$(vrf_stat "$OUT_DIR/$vc_tag.sps" width)
    vc_gh=$(vrf_stat "$OUT_DIR/$vc_tag.sps" height)
    vc_gn=$(vrf_stat "$OUT_DIR/$vc_tag.sps" frames)
    if [ "$vc_gw" != "$vc_ew" ] || [ "$vc_gh" != "$vc_eh" ]; then
        vrf_verdict "$vc_tag" FAIL "SPS size ${vc_gw}x${vc_gh}, expected ${vc_ew}x${vc_eh} for rotate=$vc_rot input ${vc_w}x${vc_h}" "$vc_cs"
        return 1
    fi
    if [ "$vc_gn" != "$vc_n" ]; then
        vrf_verdict "$vc_tag" FAIL "stream holds $vc_gn frames, expected $vc_n" "$vc_cs"
        return 1
    fi
    vc_psnr=""
    vc_dir=""
    vc_note="geometry ${vc_ew}x${vc_eh} frames=$vc_n"
    if [ "$vc_px" -eq 1 ]; then
        vrf_pixels "$vc_tag" "$vc_codec" "$vc_w" "$vc_h" "$vc_n" "$vc_rot" "$vc_hf" "$vc_vf" "$vc_cs" || return 1
        vc_psnr=$VRF_PX_PSNR
        vc_dir=$VRF_PX_DIR
        vc_note="$vc_note, PSNR min=$vc_psnr dB >= $MIN_PSNR dB dir=$vc_dir"
    elif [ "$vc_px" -eq 2 ]; then
        vc_note="$vc_note, pixel check deferred"
    fi
    if [ -n "$vc_mark" ]; then
        vc_k=0
        vrf_kernel_faults "$vc_mark" "$OUT_DIR/$vc_tag.kernel.log" "$vc_tag" || vc_k=$?
        if [ "$vc_k" -eq 0 ]; then
            vrf_verdict "$vc_tag" FAIL "codec stack logged kernel faults during the encode, first: $VRF_KFAULT_FIRST" "$vc_cs" "$vc_psnr" "$vc_dir"
            return 1
        fi
    fi
    vrf_verdict "$vc_tag" PASS "$vc_note" "$vc_cs" "$vc_psnr" "$vc_dir"
    return 0
}

# vrf_record <tag>: record the verdict of a case with its reason.
vrf_record() {
    vr_s=$(vrf_vfield "$1" 1) || vr_s=FAIL
    vr_r=$(vrf_vfield "$1" 2) || vr_r="no verdict file written"
    case "$vr_s" in
        PASS) test_result_record PASS "$1 $vr_r" ;;
        SKIP) test_result_record SKIP "$1 $vr_r" ;;
        *) test_result_record FAIL "$1 ${vr_r:-case did not complete}" ;;
    esac
}
