#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared helpers of the V4L2 encoder temporal-layer (hierarchical-P) suites.
# Source after functestlib.sh and lib_video.sh. The NAL, config and V4L2
# control work is done by video_layers.py next to this file.

VL_PY_SCRIPT="${TOOLS:-$(dirname "$0")}/video_layers.py"
VL_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
# Codec kernel lines that name the cause of a session or core failure (msm_vidc
# and qcom-iris: firmware SFR message, system or session error, Err_Fatal, core
# state change and deinit, watchdog, failed property set).
VL_CODEC_ERROR_LINES='SFR|[Ss]ystem error|sys_error|[Ss]ession error|Err_Fatal|state changed to ERROR|force deinit|core not in valid state|[Ww]atchdog|WDOG|CPU WD error|Error in SetProperty'
# Codec kernel lines that always mean a firmware fault took the core down
# (msm_vidc venus_hfi: watchdog interrupt, CPU WD or system error response,
# core force deinit). vl_kernel_faults reports them as a codec fault even
# when no oops or warning block names the codec module.
VL_CODEC_FATAL_LINES='received watchdog interrupt|CPU WD error|system error received|force deinit core'

# vl_is_uint <value> [max]: 0 when <value> is a positive integer up to [max].
vl_is_uint() {
    printf '%s\n' "$1" | grep -Eq '^[1-9][0-9]{0,8}$' || return 1
    [ -z "${2:-}" ] || [ "$1" -le "$2" ]
}

# vl_valid_list <value> <regex-of-one-word>: 0 for a nonempty blank-separated
# list whose every word matches the regex.
vl_valid_list() {
    [ -n "$1" ] || return 1
    for vvl_word in $1; do
        printf '%s\n' "$vvl_word" | grep -Eq "^($2)\$" || return 1
    done
}

# vl_prepare <app-override> <app-dir>
# Resolve python3, iris_v4l2_test and the codec device. Finishes the test with
# SKIP when a provider is absent. Sets VL_PY, VIDEO_APP, VL_DEVICE.
vl_prepare() {
    vp_app=$1
    vp_dir=$2
    if ! command -v python3 >/dev/null 2>&1; then
        test_result_finish SKIP "python3 is not installed, the temporal-layer stream analyser needs it"
    fi
    VL_PY="python3 $VL_PY_SCRIPT"
    [ -r "$VL_PY_SCRIPT" ] || test_result_finish FAIL "Missing helper $VL_PY_SCRIPT"
    vp_status=0
    if [ -n "$vp_app" ]; then
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$vp_app") || vp_status=$?
    else
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test) || vp_status=$?
        if [ "$vp_status" -eq 1 ] && [ -n "$vp_dir" ] && [ -f "$vp_dir/iris_v4l2_test" ]; then
            vp_status=0
            VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$vp_dir/iris_v4l2_test") || vp_status=$?
        fi
    fi
    case "$vp_status" in
        0) ;;
        1) test_result_finish SKIP "iris_v4l2_test is not installed and no staged copy is in ${vp_dir:-an --app-dir}, provide --app or --app-dir" ;;
        *) test_result_finish FAIL "Cannot use iris_v4l2_test=${vp_app:-$vp_dir/iris_v4l2_test}, provide a readable executable" ;;
    esac
    export VIDEO_APP
    if ! VL_DEVICE=$(video_codec_device 2>"$VL_OUT/codec-device.log"); then
        log_file_with_label VIDEO-CODEC "$VL_OUT/codec-device.log"
        test_result_finish SKIP "No unique driver-bound codec device owns a registered V4L2 node, load the iris or venus codec driver"
    fi
    log_file_with_label VIDEO-CODEC "$VL_OUT/codec-device.log"
    # Settle the wall clock once before the first measurement: boards without an
    # RTC step from 1970 at NTP sync. Durations use the monotonic clock.
    ensure_reasonable_clock || true
    wait_for_time_sync || true
    log_info "Codec device=$VL_DEVICE app=$VIDEO_APP python=$(command -v python3)"
}

# vl_find_node <avc|hevc>
# Select the codec V4L2 node that exposes the hierarchical coding controls.
# Sets VL_NODE VL_LMIN VL_LMAX VL_LEVEL_MAX VL_MAXW VL_MAXH. Returns 0, or 3 when no node
# of the device exposes them (the message is in VL_NODE_MSG).
vl_find_node() {
    VL_NODE=""
    VL_LEVEL_MAX=""
    # shellcheck disable=SC2034 # read by the suites that call vl_find_node
    VL_NODE_MSG="no node of $VL_DEVICE exposes the $1 hierarchical coding type and layer controls"
    for vfn_node in $(video_device_nodes "$VL_DEVICE"); do
        vfn_out=$($VL_PY caps --dev "$vfn_node" --codec "$1" 2>&1) && vfn_rc=0 || vfn_rc=$?
        log_info "caps $1 $vfn_node rc=$vfn_rc: $(printf '%s' "$vfn_out" | tr '\n' ' ')"
        [ "$vfn_rc" -eq 0 ] || continue
        # shellcheck disable=SC2034 # read by the suites
        VL_NODE=$vfn_node
        VL_LMIN=$(printf '%s\n' "$vfn_out" | sed -n 's/.*layers_min=\([0-9-]*\).*/\1/p' | head -n 1)
        VL_LMAX=$(printf '%s\n' "$vfn_out" | sed -n 's/.*layers_max=\([0-9-]*\).*/\1/p' | head -n 1)
        VL_LEVEL_MAX=$(printf '%s\n' "$vfn_out" | sed -n 's/.*level_max=\([0-9-]*\).*/\1/p' | head -n 1)
        VL_MAXW=$(printf '%s\n' "$vfn_out" | sed -n 's/^max_width=\([0-9]*\).*/\1/p' | head -n 1)
        VL_MAXH=$(printf '%s\n' "$vfn_out" | sed -n 's/^max_height=\([0-9]*\).*/\1/p' | head -n 1)
        return 0
    done
    return 3
}

# vl_size_supported <width> <height>: 1 when the node reports a smaller maximum.
vl_size_supported() {
    [ -n "${VL_MAXW:-}" ] && [ -n "${VL_MAXH:-}" ] || return 0
    [ "$1" -le "$VL_MAXW" ] && [ "$2" -le "$VL_MAXH" ]
}

# vl_yuv <width> <height> <frames>: print the path of the generated NV12 input.
vl_yuv() {
    vy_file="$VL_OUT/in_$1x$2_$3.yuv"
    if [ ! -s "$vy_file" ]; then
        $VL_PY gen-yuv --width "$1" --height "$2" --frames "$3" --out "$vy_file" >&2 || return 1
    fi
    printf '%s\n' "$vy_file"
}

# vl_level <codec> <width> <height>: print the lowest level that carries the
# size at ${VL_FPS:-30} fps and the default bitrate, capped by the driver's
# level control range (VL_LEVEL_MAX from vl_find_node). Returns 3 with the
# reason on stdout when the driver maximum is below the needed level.
vl_level() {
    if [ -n "${VL_LEVEL_MAX:-}" ]; then
        $VL_PY level --codec "$1" --width "$2" --height "$3" --fps "${VL_FPS:-30}" --max "$VL_LEVEL_MAX"
    else
        $VL_PY level --codec "$1" --width "$2" --height "$3" --fps "${VL_FPS:-30}"
    fi
}

# vl_plan_total <plan>: sum of the frame counts of a layers:frames[,..] plan.
vl_plan_total() {
    printf '%s\n' "$1" | tr ',' '\n' | awk -F: '{ n += $2 } END { print n + 0 }'
}

# vl_plan_base <plan>: expected base-layer frames, sum of frames / 2^(layers-1).
vl_plan_base() {
    printf '%s\n' "$1" | tr ',' '\n' | awk -F: '{ n += $2 / 2 ^ ($1 - 1) } END { printf "%d\n", n }'
}

# vl_case <tag> <codec> <width> <height> <plan> <refresh> [flat]
# Encode with iris_v4l2_test, check the temporal-id cycle of the stream,
# extract the base layer, decode it and compare frame counts. Runs in a
# subshell, so several may overlap. The verdict is the return code (0 PASS,
# 1 FAIL, 3 SKIP) and the reason is in $VL_OUT/<tag>.msg. The encoder wall
# time in seconds is in $VL_OUT/<tag>.elapsed.
vl_case() (
    vc_tag=$1
    vc_codec=$2
    vc_w=$3
    vc_h=$4
    vc_plan=$5
    vc_refresh=$6
    vc_flat=${7:-}
    vc_msg="$VL_OUT/$vc_tag.msg"
    vc_kmark=$(kernel_log_mark 2>/dev/null) || vc_kmark=""
    vc_fail() {
        printf '%s\n' "$*" >"$vc_msg"
        # The codec drivers log session errors at KERN_INFO/KERN_ERR, which the
        # console may drop: print the codec lines of this case's kernel log window.
        # The firmware and core error lines (SFR message, system error, Err_Fatal,
        # core state change) come first: the teardown that follows them logs one
        # "removing input_timer" line per buffer and would push them out of a tail.
        if [ -n "$vc_kmark" ] && kernel_log_since "$vc_kmark" "$VL_OUT/$vc_tag.kernel.log"; then
            {
                grep -i -E "$VL_FAULT_MODULES" "$VL_OUT/$vc_tag.kernel.log" |
                    grep -E "$VL_CODEC_ERROR_LINES" | head -n 10
                grep -i -E "$VL_FAULT_MODULES" "$VL_OUT/$vc_tag.kernel.log" |
                    grep -v -E "removing input_timer|$VL_CODEC_ERROR_LINES" | tail -n 20
            } >"$VL_OUT/$vc_tag.kernel-codec.log" || true
            if [ -s "$VL_OUT/$vc_tag.kernel-codec.log" ]; then
                log_file_with_label_escaped "KERNEL-$vc_tag" "$VL_OUT/$vc_tag.kernel-codec.log" 30
            else
                log_info "[$vc_tag] no codec kernel line since the case started (window ${KERNEL_LOG_SINCE_STATUS:-unknown})"
            fi
        fi
        log_fail "[$vc_tag] $*"
        exit 1
    }
    vc_total=$(vl_plan_total "$vc_plan")
    vc_base=$(vl_plan_base "$vc_plan")
    if [ "$vc_codec" = avc ]; then vc_ext=h264; vc_ff=h264; else vc_ext=h265; vc_ff=hevc; fi
    if [ -z "$vc_flat" ]; then
        for vc_entry in $(printf '%s\n' "$vc_plan" | tr ',' ' '); do
            vc_layers=${vc_entry%%:*}
            # The control counts enhancement layers (see enh_layers in video_layers.py).
            vc_enh=$((vc_layers - 1))
            vc_range=0
            if [ -n "${VL_LMIN:-}" ] && [ "$vc_enh" -lt "$VL_LMIN" ]; then vc_range=1; fi
            if [ -n "${VL_LMAX:-}" ] && [ "$vc_enh" -gt "$VL_LMAX" ]; then vc_range=1; fi
            if [ "$vc_range" -eq 1 ]; then
                printf '%s\n' "$vc_layers temporal layers need layer control $vc_enh, outside the driver range $VL_LMIN..$VL_LMAX" >"$vc_msg"
                log_skip "[$vc_tag] $vc_layers temporal layers need layer control $vc_enh, outside the driver range $VL_LMIN..$VL_LMAX"
                exit 3
            fi
        done
    fi
    if ! vl_size_supported "$vc_w" "$vc_h"; then
        printf '%s\n' "${vc_w}x${vc_h} exceeds the encoder maximum ${VL_MAXW}x${VL_MAXH}" >"$vc_msg"
        log_skip "[$vc_tag] ${vc_w}x${vc_h} exceeds the encoder maximum ${VL_MAXW}x${VL_MAXH}"
        exit 3
    fi
    vc_level=$(vl_level "$vc_codec" "$vc_w" "$vc_h") && vc_lrc=0 || vc_lrc=$?
    if [ "$vc_lrc" -eq 3 ]; then
        printf '%s\n' "$vc_level" >"$vc_msg"
        log_skip "[$vc_tag] $vc_level"
        exit 3
    fi
    [ "$vc_lrc" -eq 0 ] || vc_fail "cannot choose the $vc_codec level for ${vc_w}x${vc_h} (video_layers.py level rc=$vc_lrc)"
    log_info "[$vc_tag] level $vc_level for ${vc_w}x${vc_h}@${VL_FPS:-30} (driver level maximum index ${VL_LEVEL_MAX:-not reported})"
    vc_in=$(vl_yuv "$vc_w" "$vc_h" "$vc_total") || vc_fail "cannot generate ${vc_w}x${vc_h} NV12 input, check free space under $VL_OUT"
    vc_cfg="$VL_OUT/$vc_tag.json"
    vc_bit="$VL_OUT/$vc_tag.$vc_ext"
    vc_log="$VL_OUT/$vc_tag.log"
    vc_args=""
    [ -z "$vc_flat" ] || vc_args="--no-layers"
    # shellcheck disable=SC2086 # vc_args is empty or one fixed flag.
    $VL_PY mkcfg --codec "$vc_codec" --width "$vc_w" --height "$vc_h" --plan "$vc_plan" \
        --input "$vc_in" --output "$vc_bit" --level "$vc_level" \
        --fps "${VL_FPS:-30}" --refresh "$vc_refresh" $vc_args --out "$vc_cfg" >/dev/null ||
        vc_fail "cannot write encoder config $vc_cfg"
    rm -f "$vc_bit"
    : >"$vc_log"
    vc_res=$($VL_PY timed --timeout "$VL_TIMEOUT" --log "$vc_log" -- "$VIDEO_APP" --config "$vc_cfg" --loglevel 15)
    vc_rc=$(printf '%s\n' "$vc_res" | sed -n 's/.*rc=\([0-9]*\).*/\1/p')
    vc_el=$(printf '%s\n' "$vc_res" | sed -n 's/.*elapsed=\([0-9.]*\).*/\1/p')
    printf '%s\n' "$vc_el" >"$VL_OUT/$vc_tag.elapsed"
    log_info "[$vc_tag] encode codec=$vc_codec ${vc_w}x${vc_h} plan=$vc_plan refresh=$vc_refresh frames=$vc_total rc=$vc_rc elapsed=${vc_el}s"
    if [ "${vc_rc:-1}" -ne 0 ] || video_iris_output_has_failure "$vc_log"; then
        log_file_tail_with_label "ENC-$vc_tag" "$vc_log" 25
        if [ "${vc_rc:-1}" -eq 124 ]; then
            vc_fail "encoder timed out after ${VL_TIMEOUT}s plan=$vc_plan"
        fi
        # Not the cause of a failure: "failed to open input dump file" is the
        # app's notice for the optional input dump (V4l2Codec::setDump), and
        # "this device is not for video(...)", "Failed to open video device:
        # <node>" and "Failed to query capabilities" come from the scan of
        # /dev/video* (V4l2Driver.cpp), which goes on to the next node.
        vc_err=$(grep -E '\[E\]|[Ee]rror|FAILED' "$vc_log" |
            grep -v -E 'input dump file|this device is not for video|Failed to open video device: |Failed to query capabilities' |
            head -n 3 | cut -c1-160 | awk '{ printf "%s%s", (NR > 1 ? " | " : ""), $0 } END { if (NR) print "" }')
        # The app's libav input parser writes to stderr unbuffered, so its
        # lines can split an [E] line; three lines keep the error readable.
        vc_fail "iris_v4l2_test encode failed rc=${vc_rc:-unknown} plan=$vc_plan, first app errors: ${vc_err:-none logged} (ENC-$vc_tag log tail above)"
    fi
    [ -s "$vc_bit" ] || vc_fail "encoder wrote no bitstream $vc_bit"
    printf '%s\n' "$(wc -c <"$vc_bit")" >"$VL_OUT/$vc_tag.bytes"
    vc_base_file="$VL_OUT/$vc_tag.base.$vc_ext"
    $VL_PY nals --codec "$vc_codec" --file "$vc_bit" --plan "$vc_plan" --base-out "$vc_base_file" \
        --expect-base "$vc_base" >"$VL_OUT/$vc_tag.nals" 2>&1 && vc_nrc=0 || vc_nrc=$?
    while IFS= read -r vc_line; do
        log_info "[$vc_tag] nals: $vc_line"
    done <"$VL_OUT/$vc_tag.nals"
    if [ "$vc_nrc" -eq 3 ]; then
        printf '%s\n' "plan=$vc_plan: $(grep '^UNVERIFIED' "$VL_OUT/$vc_tag.nals" | head -n 1)" >"$vc_msg"
        log_skip "[$vc_tag] $(cat "$vc_msg")"
        exit 3
    fi
    if [ "$vc_nrc" -ne 0 ]; then
        case "$vc_plan" in
            *,*)
                # A dynamic plan: show whether the app sent the layer change.
                # The static setup prints its own Hierarchical lines first, so
                # list the mid-stream ones (setDynamicControls and the layer
                # setControl calls) with their log line numbers.
                log_info "[$vc_tag] encoder app layer control lines (line: text):"
                grep -n -E 'setDynamicControls|setControl: .*([Ll]ayer|LAYER)' "$vc_log" | head -n 20 |
                    cut -c1-200 | sed 's/^/    /' | awk 'NF { print; n++ } END { if (!n) print "    (none logged)" }'
                if grep -q 'setDynamicControls' "$vc_log"; then
                    log_info "[$vc_tag] the app sent the mid-stream layer control (setDynamicControls above)"
                else
                    log_info "[$vc_tag] no setDynamicControls line: the app did not send the mid-stream layer control"
                fi
                ;;
        esac
        vc_fail "stream check failed plan=$vc_plan: $(grep '^FAIL' "$VL_OUT/$vc_tag.nals" | head -n 2 | tr '\n' ';')"
    fi
    [ -s "$vc_base_file" ] || vc_fail "base layer extraction produced no file"
    # Base layer decode: hardware decoder with the staged decoder config.
    vc_dec_out="$VL_OUT/$vc_tag.base.yuv"
    vc_dcfg="$VL_OUT/$vc_tag.dec.json"
    rm -f "$vc_dec_out"
    $VL_PY mkdeccfg --codec "$vc_codec" --width "$vc_w" --height "$vc_h" --input "$vc_base_file" \
        --output "$vc_dec_out" --out "$vc_dcfg" >/dev/null || vc_fail "cannot write decoder config"
    vc_dlog="$VL_OUT/$vc_tag.dec.log"
    : >"$vc_dlog"
    vc_res=$($VL_PY timed --timeout "$VL_TIMEOUT" --log "$vc_dlog" -- "$VIDEO_APP" --config "$vc_dcfg" --loglevel 15)
    vc_rc=$(printf '%s\n' "$vc_res" | sed -n 's/.*rc=\([0-9]*\).*/\1/p')
    if [ "${vc_rc:-1}" -ne 0 ] || video_iris_output_has_failure "$vc_dlog" || [ ! -s "$vc_dec_out" ]; then
        log_file_tail_with_label "DEC-$vc_tag" "$vc_dlog" 25
        vc_fail "base layer decode error rc=${vc_rc:-unknown} (bitstream $vc_base_file) or no output"
    fi
    vc_fs=$((vc_w * vc_h * 3 / 2))
    vc_ob=$(wc -c <"$vc_dec_out")
    vc_frames=""
    if video_exist_cmd "$VIDEO_FFMPEG"; then
        video_framemd5 "$VL_OUT/$vc_tag.base.framemd5" nv12 -1 -f "$vc_ff" -i "$vc_base_file" ||
            vc_fail "software decode of the base layer $vc_base_file failed, the extracted base layer is not a clean stream"
        vc_frames=$(video_frame_count "$VL_OUT/$vc_tag.base.framemd5")
        vc_src=ffmpeg
    elif [ $((vc_ob % vc_fs)) -eq 0 ]; then
        vc_frames=$((vc_ob / vc_fs))
        vc_src=decoder-output-size
    fi
    if [ -z "$vc_frames" ]; then
        log_info "[$vc_tag] base decode output $vc_ob bytes is not a multiple of the ${vc_w}x${vc_h} NV12 frame ($vc_fs bytes, padded output) and ffmpeg is absent: the decoded frame count is not verified"
        printf '%s\n' "temporal ids and base layer stream verified, decode succeeded, decoded frame count not verified (no ffmpeg, padded decoder output)" >"$vc_msg"
        log_pass "[$vc_tag] plan=$vc_plan ${vc_w}x${vc_h} $vc_codec: cycle matches, base layer decodes cleanly, decoded frame count not verified"
        rm -f "$vc_dec_out"
        exit 0
    fi
    log_info "[$vc_tag] base layer decode: $vc_frames frames via $vc_src, expected $vc_base (frames/2^(layers-1)), output $vc_ob bytes"
    [ "$vc_frames" -eq "$vc_base" ] ||
        vc_fail "base layer decodes to $vc_frames frames, expected $vc_base for plan=$vc_plan"
    rm -f "$vc_dec_out"
    printf '%s\n' "temporal ids and base layer verified, $vc_frames base frames of $vc_total" >"$vc_msg"
    log_pass "[$vc_tag] plan=$vc_plan ${vc_w}x${vc_h} $vc_codec: cycle matches, base layer $vc_frames of $vc_total frames decodes"
    exit 0
)

# vl_kernel_faults <mark> <tag>: 0 when the window since <mark> holds no codec
# fault, 1 when it does (printed), 2 when the log is unreadable.
vl_kernel_faults() {
    vkf_status=0
    kernel_log_window_faults "$1" "$VL_OUT/kernel-$2.log" "$VL_FAULT_MODULES" \
        "$VL_CODEC_FATAL_LINES" || vkf_status=$?
    case "$vkf_status" in
        0)
            log_file_with_label_escaped KERNEL-FAULT "$VL_OUT/kernel-$2.log.faults" 20
            return 1
            ;;
        1) return 0 ;;
        *) return 2 ;;
    esac
}

# vl_report_case <tag> <rc> <label>: record the verdict of a vl_case.
vl_report_case() {
    vrc_msg=$(cat "$VL_OUT/$1.msg" 2>/dev/null || printf 'no message')
    case "$2" in
        0) test_result_record PASS "$3: $vrc_msg" ;;
        3) test_result_record SKIP "$3: $vrc_msg" ;;
        *) test_result_record FAIL "$3: $vrc_msg" ;;
    esac
}

# vl_median <file-of-numbers>: print "min median max" of one number per line.
vl_median() {
    sort -n "$1" | awk '{ v[NR] = $1 } END {
        if (NR == 0) { print "0 0 0"; exit }
        m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
        printf "%.3f %.3f %.3f\n", v[1], m, v[NR] }'
}
