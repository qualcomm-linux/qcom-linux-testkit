#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers for the Video_V4L2_Decode_Dynamic_Resolution* suites: segment
# building with the hardware encoder, scenario tables and one decode run
# through utils/v4l2_drc_client.py. Needs functestlib.sh sourced first.

# drcl_num_ok <value> [max]: positive decimal without leading zeros.
drcl_num_ok() {
    case "$1" in
        ''|*[!0-9]*|0[0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 7 ] || return 1
    [ -z "${2:-}" ] || [ "$1" -le "$2" ]
}

# drcl_init: select the client (DRC_CLIENT overrides) and python.
drcl_init() {
    DRC_PY="${DRC_PY:-python3}"
    DRC_CLIENT="${DRC_CLIENT:-$TOOLS/v4l2_drc_client.py}"
    DRCL_REASON=""
}

# drcl_prereq: 0 when python3, the client and /dev/video* exist, else 2 and
# DRCL_REASON names what is missing.
drcl_prereq() {
    if ! command -v "$DRC_PY" >/dev/null 2>&1; then
        DRCL_REASON="$DRC_PY not installed, the V4L2 decoder client is a python3 script"
        return 2
    fi
    if [ ! -r "$DRC_CLIENT" ]; then
        DRCL_REASON="client $DRC_CLIENT is not readable"
        return 2
    fi
    # shellcheck disable=SC2086 # glob pattern expanded on purpose
    set -- ${DRC_VIDEO_GLOB:-/dev/video*}
    if [ ! -e "$1" ]; then
        DRCL_REASON="no /dev/video* node, the iris/venus video driver is not bound"
        return 2
    fi
    return 0
}

# drcl_discover <codec> <dev>: set DRC_DEV, DRC_MAXW, DRC_MAXH. 2 = no
# decoder (SKIP), 1 = the video driver node is there but cannot be used
# (open refused) or the client failed (FAIL); DRCL_REASON names it.
drcl_discover() {
    log_info "Run: $DRC_PY $DRC_CLIENT caps --codec $1${2:+ --dev $2}"
    dd_out=$("$DRC_PY" "$DRC_CLIENT" caps --codec "$1" ${2:+--dev "$2"} 2>&1)
    dd_rc=$?
    printf '%s\n' "$dd_out" | sed -n '1,20p'
    if [ "$dd_rc" -eq 2 ]; then
        DRCL_REASON=$(printf '%s\n' "$dd_out" | sed -n 's/^DRC_RESULT=SKIP //p' | sed -n '1p')
        [ -n "$DRCL_REASON" ] || DRCL_REASON="client caps rc=2 printed no reason: $(printf '%s' "$dd_out" | sed -n '1p')"
        return 2
    fi
    if [ "$dd_rc" -ne 0 ]; then
        DRCL_REASON=$(printf '%s\n' "$dd_out" | sed -n 's/^DRC_RESULT=FAIL //p' | sed -n '1p')
        [ -n "$DRCL_REASON" ] || DRCL_REASON="client caps failed rc=$dd_rc: $(printf '%s\n' "$dd_out" | sed -n '$p')"
        return 1
    fi
    DRC_DEV=$(printf '%s\n' "$dd_out" | sed -n 's/^DEV=\([^ ]*\) .*/\1/p' | sed -n '1p')
    DRC_MAXW=$(printf '%s\n' "$dd_out" | sed -n 's/.* MAXW=\([0-9]*\) .*/\1/p' | sed -n '1p')
    DRC_MAXH=$(printf '%s\n' "$dd_out" | sed -n 's/.* MAXH=\([0-9]*\).*/\1/p' | sed -n '1p')
    [ -n "$DRC_DEV" ] || { DRCL_REASON="client caps printed no DEV= line"; return 1; }
    : "${DRC_MAXW:=0}" "${DRC_MAXH:=0}"
    return 0
}

# drcl_encoder_elements <codec>: gst encoder element name.
drcl_encoder_element() {
    case "$1" in
        h264) echo v4l2h264enc ;;
        hevc) echo v4l2h265enc ;;
        *) return 1 ;;
    esac
}

# drcl_have_encoder <codec>: 0 when gst-launch-1.0 and the HW encoder exist.
drcl_have_encoder() {
    he_el=$(drcl_encoder_element "$1") || return 1
    command -v gst-launch-1.0 >/dev/null 2>&1 || return 1
    command -v gst-inspect-1.0 >/dev/null 2>&1 || return 1
    gst-inspect-1.0 "$he_el" >/dev/null 2>&1
}

# drcl_scenario_sizes <name>: space separated WxH list, one entry per segment.
drcl_scenario_sizes() {
    case "$1" in
        ladder) echo "1920x1080 1280x720 3840x2160 640x480" ;;
        shrink) echo "1920x1080 1920x1072 1920x1080" ;;
        tenchange) echo "640x480 1280x720 320x240 640x480 1280x720 320x240 640x480 1280x720 320x240 640x480 1280x720" ;;
        small) echo "640x480 1280x720 320x240" ;;
        *) return 1 ;;
    esac
}

# drcl_scenario_fits <sizes>: 0 when no size exceeds DRC_MAXW x DRC_MAXH
# (0 means the driver reported no limit).
drcl_scenario_fits() {
    for sf_s in $1; do
        sf_w=${sf_s%x*}
        sf_h=${sf_s#*x}
        if [ "${DRC_MAXW:-0}" -gt 0 ] && [ "$sf_w" -gt "$DRC_MAXW" ]; then
            DRCL_REASON="segment ${sf_s} exceeds decoder frame-size cap ${DRC_MAXW}x${DRC_MAXH} reported by VIDIOC_ENUM_FRAMESIZES"
            return 1
        fi
        if [ "${DRC_MAXH:-0}" -gt 0 ] && [ "$sf_h" -gt "$DRC_MAXH" ]; then
            DRCL_REASON="segment ${sf_s} exceeds decoder frame-size cap ${DRC_MAXW}x${DRC_MAXH} reported by VIDIOC_ENUM_FRAMESIZES"
            return 1
        fi
    done
    return 0
}

# drcl_pick_scenario <scenario...>: set DRCL_PICK to the first scenario whose
# sizes fit the decoder cap (DRC_MAXW x DRC_MAXH from drcl_discover) and
# DRCL_PICK_WHY to the scenarios passed over and why. Returns 1 when none fits.
drcl_pick_scenario() {
    DRCL_PICK=""
    DRCL_PICK_WHY=""
    for ps_s in "$@"; do
        ps_sizes=$(drcl_scenario_sizes "$ps_s") || continue
        if drcl_scenario_fits "$ps_sizes"; then
            # shellcheck disable=SC2034 # Read by the suites.
            DRCL_PICK=$ps_s
            return 0
        fi
        DRCL_PICK_WHY="${DRCL_PICK_WHY:+$DRCL_PICK_WHY; }$ps_s: $DRCL_REASON"
    done
    DRCL_REASON="no scenario of '$*' fits the decoder cap: $DRCL_PICK_WHY"
    return 1
}

# drcl_build_segment <codec> <WxH> <frames> <outfile>: encode one Annex-B
# segment with the HW encoder. Reuses an existing non-empty file.
drcl_build_segment() {
    bs_codec="$1"
    bs_w=${2%x*}
    bs_h=${2#*x}
    bs_el=$(drcl_encoder_element "$bs_codec") || return 1
    if [ -s "$4" ]; then
        return 0
    fi
    case "$bs_codec" in
        h264) bs_parse="h264parse config-interval=-1 ! video/x-h264,stream-format=byte-stream,alignment=au" ;;
        *) bs_parse="h265parse config-interval=-1 ! video/x-h265,stream-format=byte-stream,alignment=au" ;;
    esac
    bs_wrap=""
    if [ "${DRC_ENC_TIMEOUT:-90}" != 0 ]; then
        bs_wrap="run_with_timeout ${DRC_ENC_TIMEOUT:-90}"
    fi
    log_info "Run (encode segment): ${bs_wrap:+$bs_wrap }gst-launch-1.0 -q videotestsrc num-buffers=$3 pattern=ball ! video/x-raw,format=NV12,width=$bs_w,height=$bs_h,framerate=30/1 ! $bs_el ! $bs_parse ! filesink location=$4"
    # shellcheck disable=SC2086 # wrapper and pipeline words are split on purpose
    $bs_wrap gst-launch-1.0 -q \
        videotestsrc num-buffers="$3" pattern=ball ! \
        "video/x-raw,format=NV12,width=$bs_w,height=$bs_h,framerate=30/1" ! \
        "$bs_el" ! $bs_parse ! filesink location="$4" >"$4.log" 2>&1
    bs_rc=$?
    if [ "$bs_rc" -ne 0 ] || [ ! -s "$4" ]; then
        log_warn "encode $bs_codec $2 failed rc=$bs_rc: $(sed -n '1,5p' "$4.log" 2>/dev/null | tr '\n' ' ')"
        rm -f "$4"
        return 1
    fi
    return 0
}

# drcl_run <codec> <scenario> <frames> <workdir> <label> [timeout] [clip]
# Builds the segments of the scenario and runs one DRC decode.
# Sets DRCL_REASON and DRCL_LOG. Returns 0 PASS, 1 FAIL (also an encoder that is present but fails), 2 SKIP, 3 build error.
drcl_run() {
    dr_codec="$1"; dr_scn="$2"; dr_n="$3"; dr_dir="$4"; dr_label="$5"
    dr_to="${6:-20}"
    DRCL_LOG="$dr_dir/drc_${dr_label}.log"
    DRCL_REASON=""
    mkdir -p "$dr_dir" || { DRCL_REASON="cannot create $dr_dir"; return 3; }
    if [ "$dr_codec" = vp9 ]; then
        dr_segs="$7"
        dr_sizes=""
        dr_extra="--expect-changes ${VP9_EXPECT_CHANGES:-1} --reference 0"
    else
        dr_sizes=$(drcl_scenario_sizes "$dr_scn") || { DRCL_REASON="unknown scenario $dr_scn"; return 3; }
        if ! drcl_scenario_fits "$dr_sizes"; then
            return 2
        fi
        dr_segs=""
        dr_extra="--seg-frames $dr_n"
        for dr_s in $dr_sizes; do
            dr_f="$dr_dir/seg_${dr_codec}_${dr_s}_${dr_n}.bin"
            if ! drcl_build_segment "$dr_codec" "$dr_s" "$dr_n" "$dr_f"; then
                # the encoder element exists (drcl_have_encoder) and the size
                # fits the decoder cap: an encode failure is a defect, not a SKIP
                DRCL_REASON="encoder $(drcl_encoder_element "$dr_codec") is present but failed to encode $dr_codec $dr_s: $(sed -n '1,8p' "$dr_f.log" 2>/dev/null | tr '\n' ' ')"
                log_error "$DRCL_REASON"
                return 1
            fi
            dr_segs="${dr_segs:+$dr_segs,}$dr_f"
        done
        dr_sizes=$(printf '%s' "$dr_sizes" | tr ' ' ',')
    fi
    log_info "run $dr_label: codec=$dr_codec scenario=$dr_scn dev=${DRC_DEV:-auto} segments=$dr_sizes frames/segment=$dr_n"
    log_info "Run ($dr_label): $DRC_PY $DRC_CLIENT drc --dev ${DRC_DEV:-} --codec $dr_codec --segments $dr_segs${dr_sizes:+ --sizes $dr_sizes} --timeout $dr_to${DRCL_START_FILE:+ --start-file $DRCL_START_FILE} $dr_extra"
    # shellcheck disable=SC2086 # dr_extra holds separate options
    "$DRC_PY" "$DRC_CLIENT" drc --dev "${DRC_DEV:-}" --codec "$dr_codec" \
        --segments "$dr_segs" ${dr_sizes:+--sizes "$dr_sizes"} \
        --timeout "$dr_to" ${DRCL_START_FILE:+--start-file "$DRCL_START_FILE"} $dr_extra >"$DRCL_LOG" 2>&1
    dr_rc=$?
    drcl_show "$DRCL_LOG"
    DRCL_REASON=$(sed -n 's/^DRC_RESULT=[A-Z]* //p' "$DRCL_LOG" | sed -n '$p')
    [ -n "$DRCL_REASON" ] || DRCL_REASON="client rc=$dr_rc printed no DRC_RESULT line, see $DRCL_LOG"
    case "$dr_rc" in
        0) return 0 ;;
        1) return 1 ;;
        2) return 2 ;;
        *) return 3 ;;
    esac
}

# drcl_show <log>: bounded console copy of one client log. The first 60
# lines, then every later verdict line (segment table rows, DRC_METRIC,
# "[drc] FAIL:" and DRC_RESULT), so no failing segment stays on the target.
drcl_show() {
    sed -n '1,60p' "$1"
    ds_n=$(wc -l <"$1" | tr -d '[:space:]')
    if [ "${ds_n:-0}" -gt 60 ]; then
        sed -n '61,$p' "$1" | grep -E '^(seg \||[0-9]+ \||DRC_METRIC |DRC_RESULT=|\[drc\] FAIL: )' | sed -n '1,200p'
        log_info "(client log lines 61-$ds_n: only the table, DRC_METRIC, FAIL and DRC_RESULT lines are printed above, full log: $1)"
    fi
}

# drcl_metric <log> <name>: comma list of a DRC_METRIC series.
drcl_metric() {
    sed -n "s/^DRC_METRIC $2=\\([^ ]*\\).*/\\1/p" "$1" | sed -n '1p'
}

# drcl_kmsg_begin <dir> / drcl_kmsg_end <dir>: video driver error delta.
# Module and fault regexes are the shared video driver prefixes (lib_video.sh).
# Benign rules, each printed as [DMESG-BENIGN] with the line it dropped:
# - regulator and supply lookup lines of the probe, not the decode;
# - "Error in SetProperty HFI_PROP_MAX_B_FRAMES": video firmware without
#   B-frame support (it logs "B frames are not supported" with it) refusing
#   the max-B-frames property that the encoder sets while the segments are
#   built; the decoder under test never sets it, and each segment encode is
#   checked on its own (drcl_build_segment).
DRCL_KMOD="${VIDEO_KLOG_MODULE_RE:-qcom-iris[^:]*|qcom-venus[^:]*|venus[^:]*|v4l2[^:]*}"
DRCL_KFAULT="${VIDEO_KLOG_FAULT_RE:-$DRCL_KMOD}"
DRCL_KBENIGN="dummy regulator|supply [^ ]+ not found|Error in SetProperty HFI_PROP_MAX_B_FRAMES"
drcl_kmsg_begin() {
    scan_dmesg_errors "$1/dmesg_before" "$DRCL_KMOD" "$DRCL_KBENIGN" "$DRCL_KFAULT"
    DRCL_KBASE="${DMESG_ACCESS_STATUS:-unknown}"
}

drcl_kmsg_end() {
    scan_dmesg_errors "$1/dmesg_after" "$DRCL_KMOD" "$DRCL_KBENIGN" "$DRCL_KFAULT"
    if [ "$DRCL_KBASE" != available ] || [ "${DMESG_ACCESS_STATUS:-unknown}" != available ]; then
        test_result_record SKIP "kernel log unavailable (before=$DRCL_KBASE after=${DMESG_ACCESS_STATUS:-unknown})"
        return 0
    fi
    ke_new="$1/new_errors.log"
    ke_before="$1/dmesg_before/dmesg_errors.log"
    ke_after="$1/dmesg_after/dmesg_errors.log"
    grep -vxFf "$ke_before" "$ke_after" >"$ke_new" 2>/dev/null || true
    ke_nb=$(sed -n '$=' "$ke_before" 2>/dev/null)
    ke_na=$(sed -n '$=' "$ke_after" 2>/dev/null)
    ke_nn=$(sed -n '$=' "$ke_new" 2>/dev/null)
    ke_nb=${ke_nb:-0}; ke_na=${ke_na:-0}; ke_nn=${ke_nn:-0}
    log_info "[DRC-KLOG] video driver error delta: source=scan_dmesg_errors before and after the decodes, module_regex='$DRCL_KMOD', fault_regex='$DRCL_KFAULT', benign_regex='$DRCL_KBENIGN', rule: an error line or fault block of the after-scan counts unless the same line was already in the before-scan"
    if [ "$ke_nb" -gt 0 ]; then
        log_info "[DRC-KLOG] pre-existing (logged before the run, not counted):"
        sed -n '1,20p' "$ke_before" | sed 's/<LAVA_/< LAVA_/g' | while IFS= read -r ke_l; do
            log_info "[DRC-KLOG]   pre-existing: $ke_l"
        done
    fi
    if [ "$ke_nn" -gt 0 ]; then
        sed -n '1,50p' "$ke_new" | sed 's/<LAVA_/< LAVA_/g' | while IFS= read -r ke_l; do
            log_info "[DRC-KLOG]   counted (new since the before-scan): $ke_l"
        done
    fi
    log_info "[DRC-KLOG] summary: collected=$ke_na pre_existing=$((ke_na - ke_nn)) counted=$ke_nn (before-scan lines=$ke_nb)"
    if [ "$ke_nn" -gt 0 ]; then
        log_file_with_label_escaped KERNEL-FAULT "$ke_new"
        test_result_record FAIL "new video driver kernel errors during the run ($ke_nn lines), first: $(sed -n '1{s/<LAVA_/< LAVA_/g;p;}' "$ke_new")"
    else
        test_result_record PASS "no new video driver kernel errors (collected=$ke_na, all pre-existing)"
    fi
}

# drcl_median <comma-list>: median, min, max as "med min max" (sorted numeric).
drcl_stats() {
    printf '%s\n' "$1" | tr ',' '\n' | sed '/^$/d' | sort -n | awk '
        {a[NR]=$1}
        END{ if(NR==0){print "0 0 0"; exit}
             m=(NR%2)?a[(NR+1)/2]:(a[NR/2]+a[NR/2+1])/2
             printf "%.2f %.2f %.2f\n", m, a[1], a[NR] }'
}
