#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034 # VER_WHY and VER_ELAPSED_CS are outputs read by the suites.

# Shared helpers of the V4L2 encoder error-resilience suites (multi-slice,
# intra refresh, long-term reference). The bitstream and control work is done
# by video_er_client.py, the encode by iris_v4l2_test. Needs functestlib.sh.

# ver_cid <slice-bytes|slice-mb|slice-mode|ltr-count|ltr-index|use-ltr|ir-period|ir-type>
# Print the V4L2 control id: V4L2_CID_CODEC_BASE (0x990900) plus the uapi offset.
ver_cid() {
    case "$1" in
        slice-bytes) echo 0x9909db ;;
        slice-mb) echo 0x9909dc ;;
        slice-mode) echo 0x9909dd ;;
        ltr-count) echo 0x9909e8 ;;
        ltr-index) echo 0x9909e9 ;;
        use-ltr) echo 0x9909ea ;;
        ir-period) echo 0x9909ec ;;
        ir-type) echo 0x9909ed ;;
        *) return 1 ;;
    esac
}

# iris_v4l2_test control names, overridable for tool builds that spell them
# differently (see the suite README).
VER_NAME_SLICE_MODE=${VER_NAME_SLICE_MODE:-SliceMode}
VER_NAME_SLICE_MB=${VER_NAME_SLICE_MB:-MaxMacroBlocksPerSlice}
VER_NAME_SLICE_BYTES=${VER_NAME_SLICE_BYTES:-MaxBytesPerSlice}
VER_NAME_IR_TYPE=${VER_NAME_IR_TYPE:-IntraRefreshType}
VER_NAME_IR_PERIOD=${VER_NAME_IR_PERIOD:-IntraRefreshPeriod}
VER_NAME_LTR_COUNT=${VER_NAME_LTR_COUNT:-LTRCount}
VER_NAME_LTR_INDEX=${VER_NAME_LTR_INDEX:-LTRIndex}
VER_NAME_USE_LTR=${VER_NAME_USE_LTR:-UseLTR}

# ver_prepare <app-or-empty> <app-dir-or-empty>
# Resolve python3, the client and iris_v4l2_test. Sets VER_PY, VER_CLIENT and
# VIDEO_APP. Returns 0 ready, 1 when something is absent (VER_WHY says what).
ver_prepare() {
    # shellcheck disable=SC2034 # Read by the calling suite.
    VER_WHY=""
    VER_PY=$(command -v python3 2>/dev/null || true)
    VER_CLIENT="$TOOLS/video_er_client.py"
    if [ -z "$VER_PY" ] || [ ! -r "$VER_CLIENT" ]; then
        VER_WHY="python3 or $VER_CLIENT is not available"
        return 1
    fi
    vp_status=0
    if [ -n "$1" ]; then
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$1") || vp_status=$?
    else
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test) || vp_status=$?
        if [ "$vp_status" -eq 1 ] && [ -n "$2" ] && [ -f "$2/iris_v4l2_test" ]; then
            vp_status=0
            VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$2/iris_v4l2_test") || vp_status=$?
        fi
    fi
    if [ "$vp_status" -ne 0 ]; then
        # shellcheck disable=SC2034 # Read by the calling suite.
        VER_WHY="iris_v4l2_test is not installed and no usable --app or --app-dir was given"
        return 1
    fi
    export VIDEO_APP
    return 0
}

# ver_find_node <control-id>...
# Print the first encoder node exposing every control, from VIDIOC_QUERYCTRL.
# Controls and ranges go to stderr-free stdout as "node ranges".
ver_find_node() {
    "$VER_PY" "$VER_CLIENT" ctrl-nodes "$@" | head -n 1
}

# ver_ctrl_in_range <node> <control-id> <value>
# Return 0 when value is inside the node's queried min..max (or the range is
# unknown), 1 when outside. VER_RANGE holds the queried "min..max".
ver_ctrl_in_range() {
    VER_RANGE=$("$VER_PY" "$VER_CLIENT" ctrl-nodes "$2" 2>/dev/null | awk -v n="$1" '$1 == n { split($2, a, "="); split(a[2], b, ","); print b[1] }')
    case "$VER_RANGE" in
        *..*) ;;
        *) return 0 ;;
    esac
    vr_min=${VER_RANGE%%..*}
    vr_max=${VER_RANGE#*..}
    if [ "$3" -lt "$vr_min" ] || [ "$3" -gt "$vr_max" ]; then
        return 1
    fi
    return 0
}

# ver_mbs <width> <height>: 16x16 macroblocks of a frame.
ver_mbs() {
    vm_w=$((($1 + 15) / 16))
    vm_h=$((($2 + 15) / 16))
    echo $((vm_w * vm_h))
}

# ver_ctrl_json <name> <String|Int> <value>
ver_ctrl_json() {
    if [ "$2" = String ]; then
        printf '                    {"Id": "%s", "Vtype": "String", "Value": "%s"},\n' "$1" "$3"
    else
        printf '                    {"Id": "%s", "Vtype": "Int", "Value": %s},\n' "$1" "$3"
    fi
}

# ver_write_cfg <cfg> <codec avc|hevc> <profile> <w> <h> <frames> <gop> <node> <in.yuv> <out.bit> <static-controls-file> [dynamic-controls-file]
# Write an iris_v4l2_test encoder JSON. The control files hold JSON objects
# one per line, each ending with a comma (see ver_ctrl_json); the last comma is
# removed here.
ver_write_cfg() {
    vwc_codec=AVC
    vwc_level=5.0
    [ "$2" = hevc ] && vwc_codec=HEVC
    vwc_stat=$(cat "${11}" 2>/dev/null)
    vwc_dyn=""
    [ -n "${12:-}" ] && vwc_dyn=$(sed '$ s/,[[:space:]]*$//' "${12}" 2>/dev/null)
    {
        printf '{\n  "ExecutionMode": "Sequential",\n  "TestCases": [{\n'
        printf '    "Name": "Error resilience %s",\n    "TestConfigs": {\n' "$vwc_codec"
        printf '      "VideoDevice": "%s",\n      "Domain": "Encoder",\n' "$8"
        printf '      "InputPath": "%s",\n      "NumFrames": %s,\n' "$9" "$6"
        printf '      "CodecName": "%s",\n      "PixelFormat": "NV12",\n' "$vwc_codec"
        printf '      "Width": %s,\n      "Height": %s,\n' "$4" "$5"
        printf '      "Outputpath": "%s",\n' "${10}"
        printf '      "InputBufferCount": 8,\n      "OutputBufferCount": 8,\n'
        printf '      "OperatingRate": 30,\n      "FrameRate": 30,\n'
        printf '      "StaticControls": [\n'
        printf '                    {"Id": "Profile", "Vtype": "String", "Value": "%s"},\n' "$3"
        printf '                    {"Id": "Level", "Vtype": "String", "Value": "%s"},\n' "$vwc_level"
        printf '                    {"Id": "FrameRC", "Vtype": "Int", "Value": 1},\n'
        printf '                    {"Id": "BitRate", "Vtype": "Int", "Value": 4000000},\n'
        printf '                    {"Id": "BitRateMode", "Vtype": "String", "Value": "CBR"},\n'
        printf '                    {"Id": "PrefixHeaderMode", "Vtype": "String", "Value": "JOINED"},\n'
        if [ -n "$vwc_stat" ]; then
            printf '%s\n' "$vwc_stat"
        fi
        printf '                    {"Id": "GOPSize", "Vtype": "Int", "Value": %s}\n' "$7"
        printf '      ],\n      "DynamicControls": [\n'
        [ -n "$vwc_dyn" ] && printf '%s\n' "$vwc_dyn"
        printf '      ]\n    }\n  }]\n}\n'
    } >"$1"
}

# ver_encode <cfg> <log> <timeout-s>
# Run iris_v4l2_test. Returns 0 on success, 3 when the log says the tool or
# driver does not accept a control, 1 otherwise.
ver_encode() {
    echo "CMD: $VIDEO_APP --config $1 --loglevel 15" >"$2"
    ve_rc=0
    if command -v run_with_timeout >/dev/null 2>&1; then
        run_with_timeout "$3" "$VIDEO_APP" --config "$1" --loglevel 15 >>"$2" 2>&1 || ve_rc=$?
    else
        "$VIDEO_APP" --config "$1" --loglevel 15 >>"$2" 2>&1 || ve_rc=$?
    fi
    echo "END rc=$ve_rc" >>"$2"
    if [ "$ve_rc" -eq 0 ]; then
        return 0
    fi
    if grep -Eqi 'unknown (control|id)|control .*(not (supported|found|exposed)|unsupported)|invalid (control|id)|unsupported control|not a valid control' "$2"; then
        return 3
    fi
    return 1
}

# ver_stream_stats <stream> <avc|hevc> <out-file> [tail-from tail-out]
# Run the Annex B analyser, keep key=value lines in <out-file>.
ver_stream_stats() {
    if [ -n "${4:-}" ]; then
        "$VER_PY" "$VER_CLIENT" nal "$1" "$2" --tail-from "$4" --tail-out "$5" >"$3" 2>&1
    else
        "$VER_PY" "$VER_CLIENT" nal "$1" "$2" >"$3" 2>&1
    fi
}

# ver_stat <file> <key>: value of key=value.
ver_stat() {
    sed -n "s/^$2=//p" "$1" | head -n 1
}

# ver_ffmpeg_bin: print a usable ffmpeg, or nothing.
ver_ffmpeg_bin() {
    if [ -n "${VIDEO_FFMPEG:-}" ] && command -v "$VIDEO_FFMPEG" >/dev/null 2>&1; then
        command -v "$VIDEO_FFMPEG"
    else
        command -v ffmpeg 2>/dev/null || true
    fi
}

# ver_decode_check <ffmpeg> <stream> <avc|hevc> <log>
# Decode with FFmpeg and fail on any decoder error line. Returns 0 clean.
ver_decode_check() {
    "$1" -nostdin -hide_banner -v error -y -f "$([ "$3" = avc ] && echo h264 || echo hevc)" \
        -i "$2" -f null - >"$4" 2>&1 || return 1
    [ ! -s "$4" ]
}

# ver_kernel_window <mark> <out> : 0 clean, 1 faults (printed), 2 unreadable.
ver_kernel_window() {
    vkw_st=0
    kernel_log_window_faults "$1" "$2" 'iris|venus|vidc|v4l2|videobuf|vb2' || vkw_st=$?
    case "$vkw_st" in
        0)
            log_file_with_label_escaped KERNEL-FAULT "$2.faults" 20
            return 1
            ;;
        2)
            return 2
            ;;
    esac
    return 0
}

# ver_input <dir> <w> <h> <frames>
# Generate (once per size) the deterministic NV12 input, print its path.
ver_input() {
    vi_file="$1/in_$2x$3.yuv"
    if [ ! -s "$vi_file" ]; then
        "$VER_PY" "$VER_CLIENT" yuv "$vi_file" "$2" "$3" "$4" || return 1
    fi
    printf '%s\n' "$vi_file"
}

# ver_prepare_case <tag> <codec> <profile> <w> <h> <frames> <gop> <node> <input> <static-file> [dynamic-file]
# Write the config of a case to $OUT_DIR/<tag>.json and set VER_BIT.
ver_prepare_case() {
    VER_BIT="$OUT_DIR/$1.bit"
    rm -f "$VER_BIT"
    ver_write_cfg "$OUT_DIR/$1.json" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "$VER_BIT" "${10}" "${11:-}"
}

# ver_uptime_cs: uptime in centiseconds (BusyBox date has no sub-second field).
ver_uptime_cs() {
    awk '{ printf "%d\n", $1 * 100 }' /proc/uptime
}

# ver_slice_encode <tag> <codec> <profile> <w> <h> <frames> <node> <mb-per-slice>
# One multi-slice (MAX_MB) encode with its bitstream checked. Needs OUT_DIR,
# TIMEOUT. Sets VER_ELAPSED_CS (encode wall time) and VER_WHY (reason).
# Returns 0 pass, 1 fail, 3 the tool does not accept the controls.
ver_slice_encode() {
    vse_tag=$1
    vse_mbs=$(ver_mbs "$4" "$5")
    vse_exp=$(((vse_mbs + $8 - 1) / $8))
    if ! vse_in=$(ver_input "$OUT_DIR" "$4" "$5" "$6"); then
        VER_WHY="cannot generate the $4x$5 input"
        return 1
    fi
    {
        ver_ctrl_json "$VER_NAME_SLICE_MODE" String MAX_MB
        ver_ctrl_json "$VER_NAME_SLICE_MB" Int "$8"
    } >"$OUT_DIR/$vse_tag.ctrl"
    ver_prepare_case "$vse_tag" "$2" "$3" "$4" "$5" "$6" $(($6 * 4)) "$7" "$vse_in" "$OUT_DIR/$vse_tag.ctrl"
    vse_t0=$(ver_uptime_cs)
    vse_rc=0
    ver_encode "$OUT_DIR/$vse_tag.json" "$OUT_DIR/$vse_tag.log" "$TIMEOUT" || vse_rc=$?
    VER_ELAPSED_CS=$(($(ver_uptime_cs) - vse_t0))
    if [ "$vse_rc" -ne 0 ]; then
        log_file_tail_with_label "ENC-$vse_tag" "$OUT_DIR/$vse_tag.log" 20
        VER_WHY="iris_v4l2_test failed (rc class $vse_rc) with MaxMB=$8 on $7"
        return "$vse_rc"
    fi
    if [ ! -s "$VER_BIT" ] || ! ver_stream_stats "$VER_BIT" "$2" "$OUT_DIR/$vse_tag.stats"; then
        VER_WHY="$VER_BIT is missing, empty or not an Annex B $2 stream"
        return 1
    fi
    vse_nf=$(ver_stat "$OUT_DIR/$vse_tag.stats" frames)
    vse_smin=$(ver_stat "$OUT_DIR/$vse_tag.stats" slices_min)
    vse_smax=$(ver_stat "$OUT_DIR/$vse_tag.stats" slices_max)
    if [ "$vse_nf" != "$6" ] || [ "$vse_smin" != "$vse_exp" ] || [ "$vse_smax" != "$vse_exp" ]; then
        VER_WHY="frames=$vse_nf (expected $6), slices per frame $vse_smin..$vse_smax (expected $vse_exp for $vse_mbs MBs / $8)"
        return 1
    fi
    rm -f "$VER_BIT"
    return 0
}
