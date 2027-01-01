#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034 # VER_WHY and VER_ELAPSED_CS are outputs read by the suites.

# Shared helpers of the V4L2 encoder error-resilience suites (multi-slice,
# intra refresh, long-term reference). The bitstream and control work is done
# by video_er_client.py, the encode by iris_v4l2_test. Needs functestlib.sh
# and lib_video.sh.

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
VER_NAME_SLICE_MODE=${VER_NAME_SLICE_MODE:-MultiSliceMode}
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
    # Settle the wall clock once before the first measurement: boards without an
    # RTC step from 1970 at NTP sync. Durations use the monotonic clock.
    ensure_reasonable_clock || true
    wait_for_time_sync || true
    export VIDEO_APP
    return 0
}

# ver_find_node <control-id>...
# Print the first encoder node exposing every control, from VIDIOC_QUERYCTRL.
# Controls and ranges go to stderr-free stdout as "node ranges".
ver_find_node() {
    "$VER_PY" "$VER_CLIENT" ctrl-nodes "$@" | head -n 1
}

# ver_ctrl_range <node> <control-id>: print the queried "min max" of the
# control on that node. Returns 1 when the node does not answer for it.
ver_ctrl_range() {
    vcr_r=$("$VER_PY" "$VER_CLIENT" ctrl-nodes "$2" 2>/dev/null | awk -v n="$1" '$1 == n { split($2, a, "="); split(a[2], b, ","); print b[1] }')
    case "$vcr_r" in
        *..*) printf '%s %s\n' "${vcr_r%%..*}" "${vcr_r#*..}" ;;
        *) return 1 ;;
    esac
}

# ver_ctrl_menu <node> <control-id>: print one "index name" line per menu
# item the driver offers (VIDIOC_QUERYMENU). Returns 1 when the control
# cannot be queried on that node.
ver_ctrl_menu() {
    "$VER_PY" "$VER_CLIENT" menu "$1" "$2" 2>/dev/null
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

# ver_slice_expect <avc|hevc> <width> <height> <mb|bytes> [max-mb]
# Expected multi-slice outcome on the active codec stack. Sets VER_SLICE_EXP
# (slices per frame for mb mode; 1 for either mode when the driver applies
# no slicing at that size, else 0 for bytes mode) and VER_SLICE_RULE (the
# rule used, for the console). The downstream msm_vidc driver (video-driver
# driver/platform/common/src/msm_vidc_platform.c msm_vidc_adjust_slice_count,
# variant decide_slice_max_mb, msm_vidc_internal.h) counts HEVC slice units as
# 32x32 blocks (NUM_MBS_PER_FRAME_HEVC) and AVC as 16x16 MBs, raises the
# per-slice count to units/128 (MAX_SLICES_PER_FRAME), and silently falls back
# to a single slice below 384 (HEVC) or 192 (AVC) pixels wide, below 128
# lines, or above 4096 (MAX_MB) / 1920 (MAX_BYTES; height is compared with
# the same width limit there). Other stacks keep the 16x16 MB unit of the
# control definition.
ver_slice_expect() {
    vse2_stack=$(video_runtime_stack_status 2>/dev/null) || vse2_stack=""
    vse2_unit=16
    vse2_n=${5:-0}
    if [ "$vse2_stack" != downstream ]; then
        VER_SLICE_RULE="stack=${vse2_stack:-unknown}: 16x16 MB units"
        if [ "$4" = mb ]; then
            vse2_u=$(ver_mbs "$2" "$3")
            VER_SLICE_EXP=$(((vse2_u + vse2_n - 1) / vse2_n))
            VER_SLICE_RULE="$VER_SLICE_RULE, ceil($vse2_u / $vse2_n)"
        else
            VER_SLICE_EXP=0
        fi
        return 0
    fi
    vse2_minw=192
    if [ "$1" = hevc ]; then
        vse2_unit=32
        vse2_minw=384
    fi
    vse2_maxw=4096
    [ "$4" = bytes ] && vse2_maxw=1920
    if [ "$2" -lt "$vse2_minw" ] || [ "$3" -lt 128 ] || [ "$2" -gt "$vse2_maxw" ] || [ "$3" -gt "$vse2_maxw" ]; then
        VER_SLICE_EXP=1
        VER_SLICE_RULE="stack=msm_vidc: $1 slicing needs ${vse2_minw}..${vse2_maxw} wide and >=128 high, $2x$3 falls back to a single slice (msm_vidc_adjust_slice_count)"
        return 0
    fi
    if [ "$4" = bytes ]; then
        VER_SLICE_EXP=0
        VER_SLICE_RULE="stack=msm_vidc: $1 $2x$3 MAX_BYTES slicing applies"
        return 0
    fi
    vse2_u=$(((($2 + vse2_unit - 1) / vse2_unit) * (($3 + vse2_unit - 1) / vse2_unit)))
    vse2_floor=$((vse2_u / 128))
    [ "$vse2_n" -lt "$vse2_floor" ] && vse2_n=$vse2_floor
    VER_SLICE_EXP=$(((vse2_u + vse2_n - 1) / vse2_n))
    VER_SLICE_RULE="stack=msm_vidc: $vse2_u ${vse2_unit}x${vse2_unit} units / max($5, $vse2_u/128) = $VER_SLICE_EXP"
    return 0
}

# ver_level <node> <avc|hevc>
# Set VER_LEVEL to the iris_v4l2_test Level string: 5.0, or the highest level
# below it that the node's H.264/HEVC level menu offers (VIDIOC_QUERYMENU),
# e.g. 4.2 where the encoder stops there. VER_LEVEL_WHY says when it lowered
# the level (empty otherwise).
ver_level() {
    VER_LEVEL_WHY=""
    if [ "$2" = hevc ]; then
        vlv_cid=0x990b67
        vlv_tab="1.0 2.0 2.1 3.0 3.1 4.0 4.1 5.0"
        vlv_want=7
    else
        vlv_cid=0x990a67
        vlv_tab="1.0 1B 1.1 1.2 1.3 2.0 2.1 2.2 3.0 3.1 3.2 4.0 4.1 4.2 5.0"
        vlv_want=14
    fi
    vlv_idx=$(ver_ctrl_menu "$1" "$vlv_cid" | awk -v w="$vlv_want" '$1 ~ /^[0-9]+$/ && $1 <= w { if (!f || $1 > m) m = $1; f = 1 } END { if (f) print m }')
    [ -n "$vlv_idx" ] || vlv_idx=$vlv_want
    vlv_s=$(printf '%s\n' "$vlv_tab" | awk -v i="$vlv_idx" '{ print $(i + 1) }')
    if [ "$vlv_idx" -lt "$vlv_want" ]; then
        VER_LEVEL_WHY="$2 level menu on $1 stops at index $vlv_idx, using level $vlv_s instead of 5.0"
    fi
    VER_LEVEL=${vlv_s:-5.0}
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
    [ "$2" = hevc ] && vwc_codec=HEVC
    ver_level "$8" "$2"
    vwc_level=$VER_LEVEL
    if [ -n "$VER_LEVEL_WHY" ]; then
        log_info "[LEVEL] $VER_LEVEL_WHY"
    fi
    vwc_stat=$(cat "${11}" 2>/dev/null)
    vwc_dyn=""
    [ -n "${12:-}" ] && vwc_dyn=$(sed '$ s/,[[:space:]]*$//' "${12}" 2>/dev/null)
    {
        printf '{\n  "ExecutionMode": "Sequential",\n  "TestCases": [{\n'
        printf '    "Name": "Resilience %s",\n    "TestConfigs": {\n' "$vwc_codec"
        printf '      "VideoDevice": "%s",\n      "Domain": "Encoder",\n' "$8"
        printf '      "InputPath": "%s",\n      "NumFrames": %s,\n' "$9" "$6"
        printf '      "CodecName": "%s",\n      "PixelFormat": "NV12",\n' "$vwc_codec"
        printf '      "Width": %s,\n      "Height": %s,\n' "$4" "$5"
        printf '      "Outputpath": "%s",\n' "${10}"
        printf '      "InputBufferCount": 32,\n      "OutputBufferCount": 32,\n'
        if [ -n "${VER_MEMORY_TYPE:-}" ]; then
            printf '      "MemoryType": "%s",\n' "$VER_MEMORY_TYPE"
        fi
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
    log_info "[RUN] $VIDEO_APP --config $1 --loglevel 15 (timeout ${3}s, log $2)"
    VER_APP_ERR=""
    ve_rc=0
    if command -v run_with_timeout >/dev/null 2>&1; then
        run_with_timeout "$3" "$VIDEO_APP" --config "$1" --loglevel 15 >>"$2" 2>&1 || ve_rc=$?
    else
        "$VIDEO_APP" --config "$1" --loglevel 15 >>"$2" 2>&1 || ve_rc=$?
    fi
    echo "END rc=$ve_rc" >>"$2"
    # iris_v4l2_test exits 0 after "FAILED!", so its own verdict decides too.
    if [ "$ve_rc" -eq 0 ] && ! video_iris_output_has_failure "$2"; then
        return 0
    fi
    ver_log_app_errors "$2"
    if [ -z "$VER_APP_ERR" ]; then
        VER_APP_ERR="no error line in the tool log, exit status $ve_rc"
    fi
    if grep -Eqi 'unknown (control|id)|control .*(not (supported|found|exposed)|unsupported)|invalid (control|id)|unsupported control|not a valid control' "$2"; then
        return 3
    fi
    return 1
}

# ver_log_app_errors <log>
# Scan the whole iris_v4l2_test log for error lines and print the scan: its
# parameters, every line it treats as benign with the rule that dropped it,
# the first 20 counted lines with their line numbers, and the summary. The
# callers replay only the log's tail, and the tool's first error (a rejected
# control, format or buffer request) is often far above it. Path text is not
# matched, because the suite names in the paths contain "Error". Sets
# VER_APP_ERR to "line <n>: <text>" of the first counted line, or empty.
VER_APP_ERR_RE='[[]E[]]|[Ee]rror|FAILED|[Ff]ailed|[Uu]nsupported|not supported|[Ii]nvalid|need '
ver_log_app_errors() {
    vlae_tag=$(basename "$1" .log)
    VER_APP_ERR=""
    log_info "[APP-SCAN-$vlae_tag] source=$1 lines=$(awk 'END { print NR }' "$1" 2>/dev/null) error_regex='$VER_APP_ERR_RE' (path text ignored) benign rules: node-scan (the tool's probe of other /dev/video nodes), dump-file (optional input dump file not opened), warning ([W] line)"
    awk -v re="$VER_APP_ERR_RE" '
        {
            t = $0
            gsub(/\/[^ ,"]+/, "", t)
            if (t !~ re) next
            rule = ""
            if ($0 ~ /this device is not for video|is not for \(encoder\)|is not for encoder input/) rule = "node-scan"
            else if ($0 ~ /failed to open input dump file/) rule = "dump-file"
            else if ($0 ~ /^[[]W[]]/) rule = "warning"
            if (rule != "") print "B " rule " " NR ":" $0
            else print "C " NR ":" $0
        }
    ' "$1" >"$1.scan" 2>/dev/null || true
    sed -n 's/^B \([^ ]*\) /\1 /p' "$1.scan" | head -n 20 | while IFS= read -r vlae_l; do
        log_info "[APP-SCAN-$vlae_tag] benign (rule ${vlae_l%% *}): ${vlae_l#* }"
    done
    sed -n 's/^C //p' "$1.scan" >"$1.errors"
    vlae_n=$(awk 'END { print NR }' "$1.errors")
    vlae_b=$(grep -c '^B ' "$1.scan" 2>/dev/null) || vlae_b=0
    if [ -s "$1.errors" ]; then
        head -n 20 "$1.errors" | while IFS= read -r vlae_l; do
            log_info "[APP-SCAN-$vlae_tag] counted (rule error_regex): $vlae_l"
        done
        vlae_first=$(head -n 1 "$1.errors")
        VER_APP_ERR="line ${vlae_first%%:*}: ${vlae_first#*:}"
    fi
    log_info "[APP-HEAD-$vlae_tag] first 60 non-probe lines of the tool log (node-scan lines dropped, memory type ${VER_MEMORY_TYPE:-tool default})"
    grep -v 'is not for' "$1" 2>/dev/null | head -n 60 | while IFS= read -r vlae_h; do
        log_info "[APP-HEAD-$vlae_tag] $vlae_h"
    done
    log_info "[APP-SCAN-$vlae_tag] summary: collected=$((vlae_n + vlae_b)) benign=$vlae_b counted=$vlae_n first=${VER_APP_ERR:-none}"
}

# ver_stream_stats <stream> <avc|hevc> <out-file> [tail-from tail-out]
# Run the Annex B analyser, keep key=value lines in <out-file>.
ver_stream_stats() {
    log_info "[RUN] $VER_PY $VER_CLIENT nal $1 $2${4:+ --tail-from $4 --tail-out ${5:-}}"
    if [ -n "${4:-}" ]; then
        "$VER_PY" "$VER_CLIENT" nal "$1" "$2" --tail-from "$4" --tail-out "$5" >"$3" 2>&1
    else
        "$VER_PY" "$VER_CLIENT" nal "$1" "$2" >"$3" 2>&1
    fi
}

# ver_ltr_syntax <stream> <avc|hevc> <out-file>
# Read SPS reference capacity and long-term syntax from the parameter sets
# and slice headers (no FFmpeg needed), key=value lines in <out-file>.
# Returns non-zero when a header cannot be parsed.
ver_ltr_syntax() {
    log_info "[RUN] $VER_PY $VER_CLIENT ltr $1 $2"
    "$VER_PY" "$VER_CLIENT" ltr "$1" "$2" >"$3" 2>&1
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
    vdc_fmt=hevc
    [ "$3" = avc ] && vdc_fmt=h264
    log_info "[RUN] $1 -nostdin -hide_banner -v error -y -f $vdc_fmt -i $2 -f null -"
    "$1" -nostdin -hide_banner -v error -y -f "$vdc_fmt" -i "$2" -f null - >"$4" 2>&1 || return 1
    [ ! -s "$4" ]
}

# ver_kernel_window <mark> <out> : 0 clean, 1 faults (printed), 2 unreadable.
# Prints the scan parameters, the counted fault lines and the summary; sets
# VER_KFAULT to the first counted line (empty when clean).
VER_KFAULT_RE='iris|venus|vidc|v4l2|videobuf|vb2'
ver_kernel_window() {
    VER_KFAULT=""
    vkw_st=0
    kernel_log_window_faults "$1" "$2" "$VER_KFAULT_RE" || vkw_st=$?
    vkw_lines=$(awk 'END { print NR }' "$2" 2>/dev/null)
    log_info "[KSCAN] source=kernel log since mark $1 window=$2 lines=${vkw_lines:-0} rule: oops, BUG, WARNING, panic, abort, lockup, RCU stall, hung task or SMMU fault blocks attributed to '$VER_KFAULT_RE' (kernel_log_filter_faults); benign rules: none"
    case "$vkw_st" in
        0)
            log_file_with_label_escaped "KSCAN counted (rule fault block)" "$2.faults" 20
            VER_KFAULT=$(head -n 1 "$2.faults" | sed 's/<LAVA_/< LAVA_/g')
            log_info "[KSCAN] summary: collected=${vkw_lines:-0} benign=0 counted=$(awk 'END { print NR }' "$2.faults") first=$VER_KFAULT"
            return 1
            ;;
        2)
            log_info "[KSCAN] summary: kernel log window unreadable, nothing collected"
            return 2
            ;;
    esac
    log_info "[KSCAN] summary: collected=${vkw_lines:-0} benign=0 counted=0"
    return 0
}

# ver_input <dir> <w> <h> <frames>
# Generate (once per size) the deterministic NV12 input, print its path.
ver_input() {
    vi_file="$1/in_$2x$3.yuv"
    if [ ! -s "$vi_file" ]; then
        # stdout carries the path to the caller, so the launch line goes to stderr.
        log_info "[RUN] $VER_PY $VER_CLIENT yuv $vi_file $2 $3 $4" >&2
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
    ver_slice_expect "$2" "$4" "$5" mb "$8"
    vse_exp=$VER_SLICE_EXP
    vse_rule=$VER_SLICE_RULE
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
        log_info "[KERNEL-$vse_tag] context only (no verdict): last 15 dmesg lines matching iris|venus|vidc|vb2|v4l2"
        dmesg 2>/dev/null | grep -i -E 'iris|venus|vidc|vb2|v4l2' | tail -n 15 | while IFS= read -r vse_dl; do
            log_info "[KERNEL-$vse_tag] $vse_dl"
        done
        VER_WHY="iris_v4l2_test failed (rc class $vse_rc) with MaxMB=$8 on $7, first tool error $VER_APP_ERR"
        return "$vse_rc"
    fi
    if [ ! -s "$VER_BIT" ] || ! ver_stream_stats "$VER_BIT" "$2" "$OUT_DIR/$vse_tag.stats"; then
        log_file_tail_with_label "ENC-$vse_tag" "$OUT_DIR/$vse_tag.log" 20
        log_file_with_label "STATS-$vse_tag" "$OUT_DIR/$vse_tag.stats" 10
        VER_WHY="$VER_BIT is missing, empty or not an Annex B $2 stream"
        return 1
    fi
    vse_nf=$(ver_stat "$OUT_DIR/$vse_tag.stats" frames)
    vse_smin=$(ver_stat "$OUT_DIR/$vse_tag.stats" slices_min)
    vse_smax=$(ver_stat "$OUT_DIR/$vse_tag.stats" slices_max)
    case "$vse_rule" in
        stack=msm_vidc:*) vse_exact=1 ;;
        *) vse_exact=0 ;;
    esac
    if [ "$2" = hevc ] && [ "$vse_exact" -eq 0 ]; then
        # msm_vidc is checked exactly from its source model (ver_slice_expect).
        # For other stacks the HEVC slice unit is not established, so the
        # stream must be consistent on every frame, never exceed the 16x16 MB
        # model count, and a frame of 3000+ MBs must be split.
        vse_min_ok=1
        [ "$vse_mbs" -ge 3000 ] && vse_min_ok=2
        if [ "$vse_nf" != "$6" ] || [ -z "$vse_smin" ] || [ "$vse_smin" != "$vse_smax" ] ||
            [ "$vse_smin" -lt "$vse_min_ok" ] || [ "$vse_smin" -gt "$vse_exp" ]; then
            VER_WHY="frames=$vse_nf (expected $6), hevc slices per frame ${vse_smin:-?}..${vse_smax:-?} (need one constant count in $vse_min_ok..$vse_exp for $vse_mbs MBs / $8)"
            return 1
        fi
        log_info "[SLICES-$vse_tag] hevc $4x$5 MaxMB=$8: $vse_smin slices per frame on $vse_nf frames (model bound $vse_exp)"
        rm -f "$VER_BIT"
        return 0
    fi
    if [ "$vse_nf" != "$6" ] || [ "$vse_smin" != "$vse_exp" ] || [ "$vse_smax" != "$vse_exp" ]; then
        VER_WHY="frames=$vse_nf (expected $6), slices per frame $vse_smin..$vse_smax (expected $vse_exp: $vse_rule)"
        return 1
    fi
    rm -f "$VER_BIT"
    return 0
}
