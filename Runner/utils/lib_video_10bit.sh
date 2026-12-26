#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared helpers of the Video_V4L2_Decode_10bit_HDR_Output suites. The V4L2
# ioctl client is $TOOLS/v4l2_dec_formats.py.

# v10_find_clip <directory> <codec> <clip-option>
# Print the clip: <clip-option> as a path or name in <directory>, else the
# first stream whose name has a whole 10-bit token (10b, 10bit, main10, profile2, vp92, b10 as in av1-1-b10-*, hdr10, hlg) of the codec's usual suffixes. Returns 1 if none.
v10_find_clip() {
    if [ -n "$3" ]; then
        if [ -f "$3" ]; then
            printf '%s\n' "$3"
        elif [ -f "$1/$3" ]; then
            printf '%s\n' "$1/$3"
        else
            return 1
        fi
        return 0
    fi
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
# Print the 10-bit formats (P010, QC10) of a comma separated list, one per line.
v10_ten_bit() {
    printf '%s\n' "$1" | tr ',' '\n' | grep -E '^(P010|QC10)$'
}

# v10_probe <codec> <clip> <timeout> <node> <output-prefix>
# Run the client, writing <prefix>.log and <prefix>.err. The client waits at
# most <timeout> seconds for SOURCE_CHANGE; a client still running 30 seconds
# later is stuck in an ioctl and is stopped. Returns its status, 124 when it
# was stopped.
v10_probe() {
    run_with_timeout $(($3 + 30)) python3 "$TOOLS/v4l2_dec_formats.py" "$1" "$2" "$3" "$4" >"$5.log" 2>"$5.err"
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
# offering <codec>). Publish SKIP through test_result_finish when no node
# offers <codec>, FAIL when the probe fails or the clip is offered no 10-bit
# CAPTURE format. Sets V10_NODE, V10_FORMATS (every CAPTURE format) and
# V10_TEN (the 10-bit ones, comma separated).
v10_first_probe() {
    v10_fp_status=0
    v10_probe_logged "$1" "$2" "$3" "$4" "$5" || v10_fp_status=$?
    case "$v10_fp_status" in
        0) ;;
        3) test_result_finish SKIP "No M2M multi-planar V4L2 node offers $1 on its OUTPUT queue and a CAPTURE queue, the codec is not enumerated" ;;
        124) test_result_finish FAIL "First probe did not exit within $(($3 + 30))s and was stopped, the decoder hung in an ioctl" ;;
        *) test_result_finish FAIL "First probe failed rc=$v10_fp_status status=$(v10_kv "$5.log" status), no SOURCE_CHANGE within ${3}s or an ioctl error" ;;
    esac
    V10_FORMATS=$(v10_kv "$5.log" capture_formats)
    V10_NODE=$(v10_kv "$5.log" node)
    V10_TEN=$(v10_ten_bit "$V10_FORMATS" | tr '\n' ',')
    log_info "node=$V10_NODE capture formats=[$V10_FORMATS] 10-bit=[$V10_TEN]"
    if [ -z "$V10_TEN" ]; then
        test_result_finish FAIL "10-bit $1 clip $2 was offered only formats [$V10_FORMATS], expected P010 or QC10C"
    fi
}

# v10_fault_gate <mark> <kernel-log> <module-regex> <what>
# Record FAIL through test_result_record when modules matching <module-regex>
# logged kernel faults since kernel_log_mark printed <mark> (the blocks are
# logged as KERNEL-FAULT lines), or when the kernel log became unreadable.
# <what> names the exercised step in the reason.
v10_fault_gate() {
    v10_fg_status=0
    kernel_log_window_faults "$1" "$2" "$3" || v10_fg_status=$?
    case "$v10_fg_status" in
        0)
            log_file_with_label_escaped KERNEL-FAULT "$2.faults" 20
            test_result_record FAIL "The codec stack logged kernel faults during $4"
            ;;
        2)
            test_result_record FAIL "Kernel evidence became unavailable during $4"
            ;;
    esac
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
# Print a reason and return 1 (SKIP) when <streams> is the staged default pack
# that is absent and no explicit clip is given. Return 2 (FAIL) when a
# user-supplied <streams> path is missing. Return 0 when usable or empty.
v10_check_streams() {
    [ -n "$1" ] || return 0
    [ ! -e "$1" ] || return 0
    case "$1" in
        /home/testkit-media/video_clips_iris.tar.gz|/home/testkit-media/video_clips_10bit.tar.gz)
            if [ -n "$2" ]; then
                return 0
            fi
            printf '%s\n' "10-bit clip pack --streams=$1 (default) does not exist on the target, the job must stage it or pass --streams/--clip"
            return 1
            ;;
    esac
    printf '%s\n' "--streams=$1 does not exist on the target, fix the path"
    return 2
}
