#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared helpers of the Video_V4L2_Decode_10bit_HDR_Output suites. The V4L2
# ioctl client is $TOOLS/v4l2_dec_formats.py.

# v10_find_clip <directory> <codec> <clip-option>
# Print the clip: <clip-option> as a path or name in <directory>, else the
# first stream in <directory> whose name has a whole 10-bit token (10b, 10bit,
# main10, profile2, vp92, b10 as in av1-1-b10-*, hdr10, hlg) of the codec's
# usual suffixes. An empty <directory> is not searched. Returns 1 if none.
v10_find_clip() {
    if [ -n "$3" ]; then
        if [ -f "$3" ]; then
            printf '%s\n' "$3"
        elif [ -n "$1" ] && [ -f "$1/$3" ]; then
            printf '%s\n' "$1/$3"
        else
            return 1
        fi
        return 0
    fi
    [ -n "$1" ] || return 1
    case "$2" in
        hevc) v10_suffix='\.(h265|265|hevc|bit|bin)$' ;;
        *) v10_suffix='\.ivf$' ;;
    esac
    # A 10-bit marker must be a whole token of the name (so 1080p24 or 720p25
    # never match); find only lists files, the filtering is done by grep.
    v10_token='(^|[^a-z0-9])(10b|10bit|main10|profile2|vp92|b10|hdr10|hlg)([^a-z0-9]|$)'
    v10_found=$(find "$1" -type f 2>/dev/null | grep -i -E "$v10_suffix" |
        while IFS= read -r v10_f; do
            v10_base=${v10_f##*/}
            if printf '%s\n' "$v10_base" | grep -i -E -q "$v10_token"; then
                printf '%s\n' "$v10_f"
            fi
        done | sort | head -n 1)
    [ -n "$v10_found" ] || return 1
    printf '%s\n' "$v10_found"
}

# v10_kv <probe-log> <key>
# Print the value of <key> from a v4l2_dec_formats.py output file.
v10_kv() {
    sed -n "s/^$2=//p" "$1" | head -n 1
}

# v10_ten_bit <format-list>
# Print the 10-bit formats (P010, Q10C, the QC10C fourcc) of a comma separated
# list, one per line.
v10_ten_bit() {
    printf '%s\n' "$1" | tr ',' '\n' | grep -E '^(P010|Q10C)$'
}

# v10_probe <codec> <clip> <timeout> <node> <output-prefix> [ready-file release-file]
# Print and run the client, writing <prefix>.log and <prefix>.err. The client
# waits at most <timeout> seconds for SOURCE_CHANGE; a client still running
# 30 seconds later is stuck in an ioctl and is stopped. With [ready-file
# release-file] the client holds its session after the probe until
# <release-file> exists (at most <timeout> seconds more). Returns its status,
# 124 when it was stopped.
v10_probe() {
    v10_pr_limit=$(($3 + 30))
    [ -z "${6:-}" ] || v10_pr_limit=$((2 * $3 + 30))
    log_info "RUN: timeout ${v10_pr_limit}s python3 $TOOLS/v4l2_dec_formats.py $1 $2 $3 ${4:-''}${6:+ $6 $7} >$5.log 2>$5.err"
    if [ -n "${6:-}" ]; then
        run_with_timeout "$v10_pr_limit" python3 "$TOOLS/v4l2_dec_formats.py" "$1" "$2" "$3" "$4" "$6" "$7" >"$5.log" 2>"$5.err"
    else
        run_with_timeout "$v10_pr_limit" python3 "$TOOLS/v4l2_dec_formats.py" "$1" "$2" "$3" "$4" >"$5.log" 2>"$5.err"
    fi
}

# v10_probe_logged <codec> <clip> <timeout> <node> <output-prefix>
# Run v10_probe and, when it fails, log <prefix>.log and <prefix>.err to
# stdout. Returns the probe status.
v10_probe_logged() {
    v10_pl_status=0
    v10_probe "$1" "$2" "$3" "$4" "$5" || v10_pl_status=$?
    if [ "$v10_pl_status" -ne 0 ]; then
        log_file_with_label PROBE "$5.log" 30
        log_file_with_label PROBE-ERR "$5.err" 20
    fi
    return "$v10_pl_status"
}

# v10_first_probe <codec> <clip> <timeout> <node> <output-prefix>
# Run the probe that selects the decoder node (<node> empty for the first one
# offering <codec>) and log its output. Publish SKIP through
# test_result_finish when no node offers <codec>, FAIL when the probe fails,
# when the clip is offered no 10-bit CAPTURE format, or when the format the
# driver negotiated after SOURCE_CHANGE (G_FMT on CAPTURE) is not P010 or
# QC10C. The enumerated list alone proves nothing: upstream iris lists P010
# and QC10C before any stream is queued. Sets V10_NODE, V10_FORMATS (every
# CAPTURE format), V10_TEN (the 10-bit ones, comma separated) and V10_GFMT
# (the negotiated format).
v10_first_probe() {
    v10_fp_status=0
    v10_probe "$1" "$2" "$3" "$4" "$5" || v10_fp_status=$?
    log_file_with_label PROBE "$5.log" 60
    if [ -s "$5.err" ]; then
        log_file_with_label PROBE-ERR "$5.err" 30
    fi
    case "$v10_fp_status" in
        0) ;;
        3) test_result_finish SKIP "No M2M multi-planar V4L2 node offers $1 on its OUTPUT queue and a CAPTURE queue, the codec is not enumerated" ;;
        124) test_result_finish FAIL "First probe did not exit within $(($3 + 30))s and was stopped, the decoder hung in an ioctl" ;;
        *) test_result_finish FAIL "First probe failed rc=$v10_fp_status status=$(v10_kv "$5.log" status), no SOURCE_CHANGE within ${3}s or an ioctl error, see the PROBE-ERR lines" ;;
    esac
    V10_FORMATS=$(v10_kv "$5.log" capture_formats)
    V10_NODE=$(v10_kv "$5.log" node)
    V10_TEN=$(v10_ten_bit "$V10_FORMATS" | tr '\n' ',')
    V10_TEN=${V10_TEN%,}
    V10_GFMT=$(v10_kv "$5.log" g_fmt.pixelformat)
    log_info "node=$V10_NODE driver=$(v10_kv "$5.log" driver) capture formats before SOURCE_CHANGE=[$(v10_kv "$5.log" capture_formats_before)] after=[$V10_FORMATS] 10-bit=[$V10_TEN] negotiated (G_FMT)=${V10_GFMT:-none}"
    if [ -z "$V10_TEN" ]; then
        test_result_finish FAIL "10-bit $1 clip $2 was offered only formats [$V10_FORMATS] after SOURCE_CHANGE, expected P010 or QC10C"
    fi
    case "$V10_GFMT" in
        P010|Q10C) ;;
        *) test_result_finish FAIL "10-bit $1 clip $2 negotiated CAPTURE format ${V10_GFMT:-none} after SOURCE_CHANGE (G_FMT), expected P010 or QC10C; offered [$V10_FORMATS]" ;;
    esac
}

# v10_log_colorimetry <probe-log>
# Log the G_FMT colorimetry of the CAPTURE queue after SOURCE_CHANGE with the
# V4L2 uAPI values it is compared against.
v10_log_colorimetry() {
    log_info "colorimetry colorspace=$(v10_kv "$1" g_fmt.colorspace) ycbcr_enc=$(v10_kv "$1" g_fmt.ycbcr_enc) xfer_func=$(v10_kv "$1" g_fmt.xfer_func) quantization=$(v10_kv "$1" g_fmt.quantization) (V4L2 COLORSPACE_BT2020=10 YCBCR_ENC_BT2020=6 XFER_FUNC_SMPTE2084=7 QUANTIZATION limited=2 full=1, 0 is DEFAULT)"
}

# v10_assert_hdr10 <probe-log>
# Record PASS through test_result_record when G_FMT on CAPTURE reports the
# HDR10 colorimetry: colorspace V4L2_COLORSPACE_BT2020 (10), ycbcr_enc
# V4L2_YCBCR_ENC_BT2020 non-constant luminance (6) and xfer_func
# V4L2_XFER_FUNC_SMPTE2084 (7); FAIL naming the reported values otherwise.
v10_assert_hdr10() {
    v10_ah_cs=$(v10_kv "$1" g_fmt.colorspace)
    v10_ah_enc=$(v10_kv "$1" g_fmt.ycbcr_enc)
    v10_ah_xfer=$(v10_kv "$1" g_fmt.xfer_func)
    if [ "$v10_ah_cs" = 10 ] && [ "$v10_ah_enc" = 6 ] && [ "$v10_ah_xfer" = 7 ]; then
        test_result_record PASS "HDR10 colorimetry reported: colorspace=10 (BT.2020), ycbcr_enc=6 (BT.2020 non-constant luminance), xfer_func=7 (SMPTE ST 2084)"
    else
        test_result_record FAIL "HDR10 stream reported colorspace=${v10_ah_cs:-none} ycbcr_enc=${v10_ah_enc:-none} xfer_func=${v10_ah_xfer:-none}, expected colorspace=10 (BT.2020), ycbcr_enc=6 (BT.2020 non-constant luminance) and xfer_func=7 (SMPTE ST 2084)"
    fi
}

# v10_assert_quant <probe-log> <limited|full>
# Record PASS through test_result_record when the G_FMT quantization is the
# expected range (V4L2_QUANTIZATION_LIM_RANGE 2, FULL_RANGE 1), FAIL
# naming the reported value otherwise.
v10_assert_quant() {
    case "$2" in
        limited) v10_aq_want=2 ;;
        *) v10_aq_want=1 ;;
    esac
    v10_aq_got=$(v10_kv "$1" g_fmt.quantization)
    if [ "$v10_aq_got" = "$v10_aq_want" ]; then
        test_result_record PASS "Quantization $v10_aq_got matches the expected $2 range"
    else
        test_result_record FAIL "Quantization ${v10_aq_got:-none}, expected $v10_aq_want ($2 range)"
    fi
}

# v10_fault_gate <mark> <kernel-log> <module-regex> <what>
# Record FAIL through test_result_record when modules matching <module-regex>
# logged kernel faults since kernel_log_mark printed <mark>, or when the
# kernel log became unreadable. kernel_log_since saves the window to
# <kernel-log>, and kernel_log_window_report prints the scan parameters, each
# window line as counted, another owner's fault or benign with its rule, and
# the summary, keeping its files in <kernel-log>.scan. <what> names the
# exercised step in the reason, which quotes the first counted line.
v10_fault_gate() {
    echo "[KERNEL-SCAN] step=$4 mark=$1 window-log=$2"
    if ! kernel_log_since "$1" "$2"; then
        test_result_record FAIL "Kernel evidence became unavailable during $4: dmesg since mark $1 could not be saved to $2"
        return 0
    fi
    v10_fg_status=0
    kernel_log_window_report "$2" "$3" "$2.scan" KERNEL || v10_fg_status=$?
    case "$v10_fg_status" in
        0)
            test_result_record FAIL "The codec stack logged kernel faults during $4, first counted line: $KERNEL_SCAN_FIRST"
            ;;
        2)
            test_result_record FAIL "Kernel evidence became unavailable during $4: the window $2 could not be scanned"
            ;;
    esac
}

# v10_session_capacity <node> <limit> <output-prefix>
# Set V10_CAPACITY to how many decoder instances of <node> the driver lets one
# process hold open at once, at most <limit>: the open that the driver refuses
# (EBUSY or EAGAIN at its session limit) ends the count, and V10_CAPACITY_STOP
# to that errno name ("limit" when <limit> was reached). The raw probe output
# is in <output-prefix>.log. Returns 1, after logging the probe output, when
# not even one open succeeded.
v10_session_capacity() {
    V10_CAPACITY=""
    V10_CAPACITY_STOP=""
    log_info "RUN: timeout 30s python3 $TOOLS/v4l2_dec_formats.py --sessions $1 $2 >$3.log 2>$3.err"
    if run_with_timeout 30 python3 "$TOOLS/v4l2_dec_formats.py" --sessions "$1" "$2" >"$3.log" 2>"$3.err"; then
        V10_CAPACITY=$(v10_kv "$3.log" sessions)
        # shellcheck disable=SC2034 # Read by the caller.
        V10_CAPACITY_STOP=$(v10_kv "$3.log" stop)
    fi
    if [ -z "$V10_CAPACITY" ] || [ "$V10_CAPACITY" = 0 ]; then
        log_file_with_label SESSIONS "$3.log" 10
        log_file_with_label SESSIONS-ERR "$3.err" 10
        return 1
    fi
    return 0
}

# v10_require_int <option> <value> <minimum>
# Publish FAIL through test_result_finish unless <value> is an integer of at
# most four digits that is not below <minimum>.
v10_require_int() {
    if ! printf '%s\n' "$2" | grep -Eq '^[0-9]{1,4}$' || [ "$2" -lt "$3" ]; then
        test_result_finish FAIL "$1 must be an integer from $3 to 9999, got $2"
    fi
}

# v10_require_max <option> <value> <maximum>
# Publish FAIL through test_result_finish when <value> exceeds <maximum>.
v10_require_max() {
    if [ "$2" -gt "$3" ]; then
        test_result_finish FAIL "$1 must not exceed $3 to keep the board responsive, got $2"
    fi
}

# v10_check_streams <streams> <clip>
# Return 0, or 2 (FAIL) with a reason when a user-supplied <streams> path is
# missing.
# The staged default packs hold no 10-bit stream, so their absence is not an
# error: v10_resolve_clip then falls back to the generated stream.
v10_check_streams() {
    [ -n "$1" ] || return 0
    [ ! -e "$1" ] || return 0
    case "$1" in
        /home/testkit-media/video_clips_iris.tar.gz|/home/testkit-media/video_clips_10bit.tar.gz)
            return 0
            ;;
    esac
    printf '%s\n' "--streams=$1 does not exist on the target, fix the path"
    return 2
}

# v10_resolve_clip <directory> <codec> <clip-option> <hdr10|sdr> <work-dir> [width height]
# Print the 10-bit clip: v10_find_clip in <directory> (empty: no staged clips,
# the suite directory and earlier results are never searched), else for hevc
# without an explicit clip a synthetic Main10 stream of [width]x[height]
# (default 1280x720) written to <work-dir> by gen_hevc_main10.py (valid
# parameter sets, filler slice, enough for SOURCE_CHANGE and format
# negotiation). The source and the generator command are reported on stderr.
# Returns 1 if none.
v10_resolve_clip() {
    if v10_rc_clip=$(v10_find_clip "$1" "$2" "$3") && [ -s "$v10_rc_clip" ]; then
        printf 'CLIP-SOURCE staged %s\n' "$v10_rc_clip" >&2
        printf '%s\n' "$v10_rc_clip"
        return 0
    fi
    [ -z "$3" ] || return 1
    [ "$2" = "hevc" ] || return 1
    mkdir -p "$5" || return 1
    v10_rc_clip="$5/generated_main10_$4.h265"
    printf 'RUN: python3 %s %s %s %s\n' "$TOOLS/gen_hevc_main10.py" "$v10_rc_clip" "$4" "${6:+$6 $7}" >&2
    if python3 "$TOOLS/gen_hevc_main10.py" "$v10_rc_clip" "$4" ${6:+"$6"} ${7:+"$7"} >&2 && [ -s "$v10_rc_clip" ]; then
        printf 'CLIP-SOURCE generated %s (%s bytes, %s)\n' "$v10_rc_clip" "$(wc -c <"$v10_rc_clip")" "$4" >&2
        printf '%s\n' "$v10_rc_clip"
        return 0
    fi
    return 1
}
