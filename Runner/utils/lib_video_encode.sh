#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared helpers of the Video_V4L2_Encode_Param_Matrix suites. The caller sets
# FRAMES FPS (a number, or auto for the rate the encoder reports) BPP_MILLI
# CBR_TOL VBR_OVER MIN_PSNR DEVICE TIMEOUT VENC_OUT and VENC_HELPER
# (video_enc_probe.py). VENC_CHECK_BITRATE=0 prints the bitrate without
# judging it (suites whose assertion is not rate control). Optional: MIN_FRAME_BYTES (default 16, a
# slice NAL cannot be smaller). PSNR needs ffmpeg and NV12 input; otherwise the
# row message says psnr=not-evaluated. Bitrate bounds are provisional defaults
# (CBR +/-10%, VBR +20% over, from the encode-matrix spec), tune per board with
# --cbr-tol/--vbr-over once LAVA data exists.

# venc_set <PASS|FAIL|SKIP> <message>: publish the verdict of venc_row.
# shellcheck disable=SC2034
venc_set() {
    VENC_STATUS="$1"
    VENC_MSG="$2"
}

# venc_uptime_cs: system uptime in hundredths of a second.
venc_uptime_cs() {
    awk '{ printf "%d\n", $1 * 100 }' /proc/uptime
}

# venc_is_uint <value>: succeed for a non-empty decimal integer.
venc_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# venc_find_encoder <codec-fourcc> <raw-fourcc>: first node whose capture side lists
# the codec and whose output side lists the raw format.
venc_find_encoder() {
    fe_codec="$1"
    fe_raw="$2"
    for fe_node in /dev/video*; do
        [ -e "$fe_node" ] || continue
        fe_cap=$(v4l2-ctl -d "$fe_node" --list-formats 2>/dev/null) || continue
        fe_out=$(v4l2-ctl -d "$fe_node" --list-formats-out 2>/dev/null) || continue
        if printf '%s\n' "$fe_cap" | grep -q "'$fe_codec'" &&
           printf '%s\n' "$fe_out" | grep -q "'$fe_raw'"; then
            printf '%s\n' "$fe_node"
            return 0
        fi
    done
    return 1
}

# venc_node_holders <node>: print "pid comm" for every visible process with an
# open descriptor on the node (symlinks such as /dev/v4l/by-path are resolved).
venc_node_holders() {
    nh_node=$(readlink -f "$1" 2>/dev/null) || nh_node=""
    if [ -z "$nh_node" ]; then nh_node="$1"; fi
    for nh_dir in /proc/[0-9]*; do
        nh_pid=${nh_dir#/proc/}
        for nh_fd in "$nh_dir"/fd/*; do
            if [ "$(readlink "$nh_fd" 2>/dev/null)" = "$nh_node" ]; then
                nh_comm=$(cat "$nh_dir/comm" 2>/dev/null) || nh_comm="?"
                printf '%s %s\n' "$nh_pid" "${nh_comm:-?}"
                break
            fi
        done
    done
}

# venc_menu_index <node> <ctrl> <name-regex>: print the menu value whose label
# matches, return 1 when the control or label is not enumerated.
venc_menu_index() {
    v4l2-ctl -d "$1" -L 2>/dev/null | awk -v ctl="$2" -v re="$3" '
        $1 == ctl { inb = 1; next }
        inb && /^[ \t]*[a-z0-9_]+ +0x/ { inb = 0 }
        inb && match($0, /^[ \t]*[0-9]+: /) {
            line = $0; sub(/^[ \t]*/, "", line)
            idx = line; sub(/:.*/, "", idx)
            lab = line; sub(/^[0-9]+: /, "", lab)
            if (tolower(lab) ~ re) { print idx; found = 1; exit }
        }
        END { exit(found ? 0 : 1) }'
}

venc_profile_regex() {
    case "$1" in
        baseline) printf '%s\n' '^(constrained )?baseline' ;;
        main) printf '%s\n' '^main$' ;;
        main10) printf '%s\n' '^main ?10$' ;;
        high) printf '%s\n' '^high$' ;;
        *) return 1 ;;
    esac
}

venc_expected_profile_idc() {
    case "$1:$2" in
        h264:baseline) echo 66 ;;
        h264:main) echo 77 ;;
        h264:high) echo 100 ;;
        hevc:main) echo 1 ;;
        hevc:main10) echo 2 ;;
        *) return 1 ;;
    esac
}

# venc_detect_fps <node>
# Set VENC_FPS to the frame rate the encoder reports (VIDIOC_G_PARM on its
# CAPTURE queue, the rate its rate control uses; the OUTPUT queue gives the
# operating rate) and VENC_FPS_SOURCE to how it was found. When the driver does
# not report one, 30 fps, the V4L2 m2m encoder default rate, is assumed and
# the source says so.
venc_detect_fps() {
    df_line=$(python3 "$VENC_HELPER" parm "$1" 2>&1) || df_line=${df_line:-fps=unknown}
    df_fps=${df_line#fps=}; df_fps=${df_fps%% *}
    if venc_is_uint "$df_fps" && [ "$df_fps" -gt 0 ]; then
        VENC_FPS=$df_fps
        VENC_FPS_SOURCE="detected, VIDIOC_G_PARM $df_line"
    else
        VENC_FPS=30
        VENC_FPS_SOURCE="assumed default, VIDIOC_G_PARM gave $df_line"
    fi
}

# venc_fps_offered <node> <raw-fourcc> <WxH> <fps>
# Succeed when <fps> is inside the frame rates <node> offers for the raw
# format at <WxH> (VIDIOC_ENUM_FRAMEINTERVALS), or the node enumerates none;
# the offered rates are left in VENC_FPS_RANGE.
venc_fps_offered() {
    VENC_FPS_RANGE=$(python3 "$VENC_HELPER" intervals "$1" "$2" "${3%x*}" "${3#*x}" 2>&1) || true
    VENC_FPS_RANGE=${VENC_FPS_RANGE#offered=}
    case "$VENC_FPS_RANGE" in
        range:*)
            fo_r=${VENC_FPS_RANGE#range:}
            [ "$4" -ge "${fo_r%-*}" ] && [ "$4" -le "${fo_r#*-}" ]
            ;;
        discrete:*)
            case ",${VENC_FPS_RANGE#discrete:}," in *",$4,"*) return 0 ;; esac
            return 1
            ;;
        *) return 0 ;;
    esac
}

# venc_rc_ctrls <node> <h264|hevc>
# Print, comma-separated, the rate-control controls the node registers among
# bitrate, bitrate mode, frame-level RC enable, min and max QP, entropy mode,
# GOP size, B-frames, profile and level of <codec>.
venc_rc_ctrls() {
    rc_want="video_bitrate video_bitrate_mode frame_level_rate_control_enable video_gop_size video_b_frames"
    if [ "$2" = h264 ]; then
        rc_want="$rc_want h264_minimum_qp_value h264_maximum_qp_value h264_entropy_mode h264_profile h264_level"
    else
        rc_want="$rc_want hevc_minimum_qp_value hevc_maximum_qp_value hevc_profile hevc_level"
    fi
    rc_have=$(v4l2-ctl -d "$1" -l 2>/dev/null | awk '/^[ \t]*[a-z0-9_]+ +0x/ { print $1 }')
    rc_out=""
    for rc_c in $rc_want; do
        if printf '%s\n' "$rc_have" | grep -qx "$rc_c"; then
            rc_out="${rc_out:+$rc_out,}$rc_c"
        fi
    done
    printf '%s\n' "$rc_out"
}

# venc_readback <v4l2-ctl log> <comma-separated controls>
# Print "name=value ..." for the controls v4l2-ctl --get-ctrl printed.
venc_readback() {
    rb_out=""
    rb_list=$(printf '%s\n' "$2" | tr ',' ' ')
    for rb_c in $rb_list; do
        rb_v=$(sed -n "s/^$rb_c: //p" "$1" | head -n 1)
        [ -n "$rb_v" ] && rb_out="$rb_out $rb_c=$rb_v"
    done
    printf '%s\n' "${rb_out# }"
}

# venc_bitrate_verdict <target bps>
# Judge the bitrate of the last venc_encode_once against <target> with the
# CBR (+/-CBR_TOL) or VBR (+VBR_OVER) bound. Sets VENC_ACTUAL, VENC_RATE_PCT,
# VENC_RATE_BAD (empty when within bounds), VENC_RATE_HI (the upper bound in
# percent), VENC_QP_NOTE, VENC_QMIN and VENC_QMAX (the QP limits used) and
# VENC_SATURATED:
# when the bitrate misses the target in the direction the QP cannot move
# further, the target is not reachable on this content and VENC_SATURATED
# says why. An overshoot is saturated when most P and B slices sit at the
# maximum QP (the share, not the average: a few lower slices pull the average
# down while the rest cannot go higher); an undershoot when the P/B slice QP
# average is within 1 of the minimum. The limits come from the QP controls
# read back, else 0 and 51 of the 0-51 range of H.264 and 8-bit HEVC. Slice
# QP is parsed from the H.264 and HEVC slice headers; a miss without parsed
# QP says that no QP evidence exists.
venc_bitrate_verdict() {
    bv_target=$1
    VENC_ACTUAL=$((VENC_BYTES * 8 * rr_fps / FRAMES))
    VENC_RATE_PCT=$((VENC_ACTUAL * 100 / bv_target))
    VENC_RATE_BAD=""
    VENC_SATURATED=""
    if [ "$rr_rc" = cbr ]; then
        bv_lo=$((100 - CBR_TOL)); bv_hi=$((100 + CBR_TOL))
        if [ "$VENC_RATE_PCT" -lt "$bv_lo" ] || [ "$VENC_RATE_PCT" -gt "$bv_hi" ]; then
            VENC_RATE_BAD=" bitrate=${VENC_ACTUAL}bps(${VENC_RATE_PCT}% of target $bv_target, allowed $bv_lo-$bv_hi%)"
        fi
    else
        bv_lo=0; bv_hi=$((100 + VBR_OVER))
        if [ "$VENC_RATE_PCT" -gt "$bv_hi" ]; then
            VENC_RATE_BAD=" bitrate=${VENC_ACTUAL}bps(${VENC_RATE_PCT}% of target $bv_target, max $bv_hi%)"
        fi
    fi
    VENC_RATE_HI=$bv_hi
    bv_qmin=$(printf '%s\n' "$VENC_READBACK" | tr ' ' '\n' | sed -n 's/^[a-z0-9]*_minimum_qp_value=\([0-9]*\)$/\1/p' | head -n 1)
    bv_qmax=$(printf '%s\n' "$VENC_READBACK" | tr ' ' '\n' | sed -n 's/^[a-z0-9]*_maximum_qp_value=\([0-9]*\)$/\1/p' | head -n 1)
    bv_qsrc="read back"
    if [ -z "$bv_qmin" ] || [ -z "$bv_qmax" ]; then
        bv_qmin=${bv_qmin:-0} bv_qmax=${bv_qmax:-51} bv_qsrc="0-51 of H.264 and 8-bit HEVC, no QP control read back"
    fi
    VENC_QMIN=$bv_qmin VENC_QMAX=$bv_qmax
    bv_avg=$(printf '%s\n' "$VENC_PROBE" | sed -n 's/.*qp_inter_avg=\([0-9.]*\).*/\1/p')
    bv_imax=$(printf '%s\n' "$VENC_PROBE" | sed -n 's/.*qp_inter_max=\([0-9]*\).*/\1/p')
    bv_at=$(printf '%s\n' "$VENC_PROBE" | sed -n 's/.*qp_inter_at_max=\([0-9]*\/[0-9]*\).*/\1/p')
    bv_atn=${bv_at%/*} bv_atm=${bv_at#*/}
    if [ -z "$bv_avg" ]; then
        VENC_QP_NOTE="qp=not-parsed"
        if [ -n "$VENC_RATE_BAD" ]; then
            VENC_RATE_BAD="$VENC_RATE_BAD, no slice QP evidence (no slice header parsed), so a QP limit cannot be told from a rate-control miss"
        fi
    else
        VENC_QP_NOTE="qp_inter_avg=$bv_avg qp_inter_max=$bv_imax qp_inter_at_max=$bv_at qp_limits=$bv_qmin-$bv_qmax($bv_qsrc)"
        if [ -n "$VENC_RATE_BAD" ]; then
            if [ "$VENC_RATE_PCT" -gt "$bv_hi" ] && venc_is_uint "$bv_imax" && venc_is_uint "$bv_atn" && venc_is_uint "$bv_atm" \
                && [ "$bv_imax" -ge "$bv_qmax" ] && [ $((bv_atn * 2)) -gt "$bv_atm" ]; then
                VENC_SATURATED="$bv_atn of $bv_atm P/B slices are at the maximum QP $bv_qmax"
            elif [ "$VENC_RATE_PCT" -lt "$bv_lo" ] && awk -v a="$bv_avg" -v m="$bv_qmin" 'BEGIN { exit !(a <= m + 1) }'; then
                VENC_SATURATED="P/B slice QP average $bv_avg is at the minimum QP $bv_qmin"
            else
                VENC_RATE_BAD="$VENC_RATE_BAD with QP headroom (P/B slice QP average $bv_avg, $bv_at at the largest P/B slice QP $bv_imax, limits $bv_qmin-$bv_qmax)"
            fi
        fi
    fi
    echo "[BITRATE] $rr_tag target=$bv_target actual=$VENC_ACTUAL pct=$VENC_RATE_PCT $VENC_QP_NOTE${VENC_SATURATED:+ saturated: $VENC_SATURATED}"
}

# venc_floor_check <target bps>
# For an overshoot with QP headroom (called after venc_bitrate_verdict):
# encode venc_row's row once with frame-level rate control off and the I and
# P frame QP at VENC_QMAX, the fewest bits this encoder spends on the clip.
# The floor counts only when every P/B slice of that stream is at VENC_QMAX
# (the driver applied the constant QP). A floor above the upper bound means
# the target is not reachable: VENC_SATURATED says so and VENC_FLOOR is the
# floor in bps. Otherwise VENC_FLOOR_NOTE says why the miss stands (no
# floor controls, floor encode failed or not applied, or floor within
# reach). The row's encode results (VENC_PROBE VENC_BYTES VENC_READBACK and
# the timing) are restored.
venc_floor_check() {
    fc_target=$1
    VENC_FLOOR=""
    VENC_FLOOR_NOTE=""
    fc_q=$VENC_QMAX
    fc_have=$(v4l2-ctl -d "$rr_dev" -l 2>/dev/null | awk '/^[ \t]*[a-z0-9_]+ +0x/ { print $1 }')
    for fc_c in frame_level_rate_control_enable "${rr_codec}_i_frame_qp_value" "${rr_codec}_p_frame_qp_value"; do
        if ! printf '%s\n' "$fc_have" | grep -qx "$fc_c"; then
            VENC_FLOOR_NOTE="no rate-control-off floor measured: $rr_dev does not register $fc_c"
            echo "[FLOOR] $rr_tag $VENC_FLOOR_NOTE"
            return 0
        fi
    done
    fc_probe=$VENC_PROBE fc_bytes=$VENC_BYTES fc_rb=$VENC_READBACK
    fc_el=$VENC_ELAPSED_CS fc_fx=$VENC_FPS_X100 fc_log=$rr_log
    rr_log=${fc_log%.log}_floor.log
    echo "[FLOOR] $rr_tag overshoot with QP headroom: encoding with rate control off at QP $fc_q to measure the fewest bits on this clip"
    fc_ok=1
    venc_encode_once "$fc_target" "video_bitrate_mode=$rr_midx,video_bitrate=$fc_target,frame_level_rate_control_enable=0,${rr_codec}_i_frame_qp_value=$fc_q,${rr_codec}_p_frame_qp_value=$fc_q$rr_pset" || fc_ok=0
    fc_fprobe=$VENC_PROBE fc_fbytes=$VENC_BYTES
    rr_log=$fc_log
    VENC_PROBE=$fc_probe VENC_BYTES=$fc_bytes VENC_READBACK=$fc_rb
    VENC_ELAPSED_CS=$fc_el VENC_FPS_X100=$fc_fx
    if [ "$fc_ok" != 1 ]; then
        VENC_FLOOR_NOTE="no rate-control-off floor measured: that encode failed ($VENC_MSG)"
        echo "[FLOOR] $rr_tag $VENC_FLOOR_NOTE"
        return 0
    fi
    fc_bps=$((fc_fbytes * 8 * rr_fps / FRAMES))
    fc_pct=$((fc_bps * 100 / fc_target))
    fc_imin=$(printf '%s\n' "$fc_fprobe" | sed -n 's/.*qp_inter_min=\([0-9]*\).*/\1/p')
    if ! venc_is_uint "$fc_imin" || [ "$fc_imin" -lt "$fc_q" ]; then
        VENC_FLOOR_NOTE="rate-control-off floor not established: its P/B slice QP minimum is ${fc_imin:-not parsed}, not the QP $fc_q set"
    elif [ "$fc_pct" -gt "$VENC_RATE_HI" ]; then
        VENC_FLOOR=$fc_bps
        VENC_SATURATED="the rate-control-off encode at QP $fc_q gives ${fc_bps}bps (${fc_pct}% of target $fc_target, above $VENC_RATE_HI%)"
    else
        VENC_FLOOR_NOTE="the rate-control-off encode at QP $fc_q gives ${fc_bps}bps (${fc_pct}% of target $fc_target), so the target is reachable and the rate control missed it"
    fi
    echo "[FLOOR] $rr_tag floor=${fc_bps}bps pct=$fc_pct ${VENC_SATURATED:+saturated: $VENC_SATURATED}${VENC_FLOOR_NOTE}"
    return 0
}

# venc_dmesg_new <before-dir> <after-dir> <out-file>
# Keep the codec-driver error lines of the scan_dmesg_errors scan in
# <after-dir> that its scan in <before-dir> did not have, so errors logged
# before the run are not counted. Prints both counts, each line it drops
# (already in the before scan) with that rule, each new line and the
# summary, and sets VENC_DMESG_FIRST to the first new line. Returns 0 when
# there is a new line.
venc_dmesg_new() {
    vdn_before="$1/dmesg_errors.log"
    vdn_after="$2/dmesg_errors.log"
    : >"$3"
    if [ -s "$vdn_before" ]; then
        grep -vxFf "$vdn_before" "$vdn_after" >"$3" 2>/dev/null || true
    else
        cat "$vdn_after" >"$3" 2>/dev/null || true
    fi
    vdn_b=$(awk 'END { print NR }' "$vdn_before" 2>/dev/null)
    vdn_a=$(awk 'END { print NR }' "$vdn_after" 2>/dev/null)
    vdn_n=$(awk 'END { print NR }' "$3" 2>/dev/null)
    echo "[DMESG-NEW] before=$vdn_before (${vdn_b:-0} error lines) after=$vdn_after (${vdn_a:-0} error lines); rule: an after line that is also in the before scan is older than the run and not counted"
    if [ -s "$vdn_before" ]; then
        grep -xFf "$vdn_before" "$vdn_after" 2>/dev/null | awk '{ gsub(/<LAVA_/, "< LAVA_"); print "[DMESG-NEW-BENIGN] rule=in-before-scan " $0 }' | head -n 30
    fi
    kernel_log_scan_annotate DMESG-NEW-COUNTED '' "$3" 30 ''
    VENC_DMESG_FIRST=$(sed -n '1{s/<LAVA_/< LAVA_/g;p;q;}' "$3" 2>/dev/null | cut -c1-300)
    echo "[DMESG-NEW] summary: collected=${vdn_a:-0} benign=$(( ${vdn_a:-0} - ${vdn_n:-0} )) counted=${vdn_n:-0}${VENC_DMESG_FIRST:+ first: $VENC_DMESG_FIRST}"
    [ -s "$3" ]
}

# venc_size_offered <node> <codec-fourcc> <WxH>
# Succeed when ENUM_FRAMESIZES of <node> for the fourcc includes <WxH>; the
# offered range is left in VENC_SIZES (v4l2-ctl --list-framesizes lines).
venc_size_offered() {
    so_fs="$VENC_OUT/work.framesizes"
    v4l2-ctl -d "$1" --list-framesizes="$2" >"$so_fs" 2>&1 || true
    VENC_SIZES=$(grep -o 'Size: .*' "$so_fs" | tr '\n' ';')
    python3 "$VENC_HELPER" sizes "$so_fs" "${3%x*}" "${3#*x}"
}

# venc_auto_codecs
# Print the codecs (h264, hevc) an encoder node lists on its capture queue
# with NV12 on its output queue.
venc_auto_codecs() {
    ac_out=""
    for ac_c in h264 hevc; do
        ac_f=H264
        [ "$ac_c" = hevc ] && ac_f=HEVC
        if venc_find_encoder "$ac_f" NV12 >/dev/null; then
            ac_out="${ac_out:+$ac_out }$ac_c"
        fi
    done
    printf '%s\n' "$ac_out"
}

# venc_auto_profiles <h264|hevc> <node>
# Print the profiles of the matrix the node offers in its profile menu
# (QUERYMENU through v4l2-ctl -L): baseline, main and high for H.264; main,
# and main10 when the node also takes P010 input, for HEVC. An HEVC encoder
# without a profile control is listed as main, encoded with the driver
# default and checked from the SPS.
venc_auto_profiles() {
    ap_out=""
    if [ "$1" = h264 ]; then
        for ap_p in baseline main high; do
            if venc_menu_index "$2" h264_profile "$(venc_profile_regex "$ap_p")" >/dev/null; then
                ap_out="${ap_out:+$ap_out }$ap_p"
            fi
        done
    elif ! v4l2-ctl -d "$2" -L 2>/dev/null | awk '$1 == "hevc_profile" { f = 1 } END { exit(f ? 0 : 1) }'; then
        ap_out=main
    else
        for ap_p in main main10; do
            if venc_menu_index "$2" hevc_profile "$(venc_profile_regex "$ap_p")" >/dev/null; then
                if [ "$ap_p" = main10 ] && ! venc_find_encoder HEVC P010 >/dev/null; then
                    continue
                fi
                ap_out="${ap_out:+$ap_out }$ap_p"
            fi
        done
    fi
    printf '%s\n' "$ap_out"
}

# venc_row <codec> <profile> <WxH> <cbr|vbr> [fps|auto]
# Encode one generated clip and check it. [fps] defaults to FPS: auto is the
# rate the encoder reports (VIDIOC_G_PARM), a number must be inside the rates
# the encoder offers at the size (VIDIOC_ENUM_FRAMEINTERVALS) and is set on
# the encode's own handle. Sets VENC_STATUS and VENC_MSG, plus
# VENC_ELAPSED_CS, VENC_FPS_X100 (encode frames per second x100) and
# VENC_ROW_FPS (the frame rate the row encoded at and the bitrate maths used)
# and VENC_CLIENT (v4l2-ctl, or video_enc_probe.py for a requested rate).
venc_row() {
    rr_codec="$1"
    rr_prof="$2"
    rr_res="$3"
    rr_rc="$4"
    rr_want=${5:-$FPS}
    rr_w=${rr_res%x*}
    rr_h=${rr_res#*x}
    rr_tag="$rr_codec/$rr_prof/$rr_res/$rr_rc"
    [ "$rr_want" = auto ] || rr_tag="$rr_tag/${rr_want}fps"
    if ! venc_is_uint "$rr_w" || ! venc_is_uint "$rr_h" || [ "$rr_w" -lt 16 ] || [ "$rr_h" -lt 16 ]; then
        venc_set FAIL "$rr_tag: invalid resolution $rr_res"
        return 0
    fi
    VENC_ELAPSED_CS=0
    VENC_FPS_X100=0
    rr_raw=NV12
    if [ "$rr_prof" = main10 ]; then rr_raw=P010; fi
    if [ "$rr_codec" = h264 ]; then rr_fcc=H264; rr_pctl=h264_profile; else rr_fcc=HEVC; rr_pctl=hevc_profile; fi
    if [ -n "$DEVICE" ]; then rr_dev="$DEVICE"; else rr_dev=$(venc_find_encoder "$rr_fcc" "$rr_raw") || rr_dev=""; fi
    if [ -z "$rr_dev" ]; then
        venc_set SKIP "$rr_tag: no encoder node lists capture $rr_fcc with output $rr_raw"
        return 0
    fi
    if ! venc_size_offered "$rr_dev" "$rr_fcc" "$rr_res"; then
        venc_set SKIP "$rr_tag: $rr_res is outside ENUM_FRAMESIZES of $rr_dev for $rr_fcc (offered: ${VENC_SIZES:-none listed})"
        return 0
    fi
    rr_re=$(venc_profile_regex "$rr_prof") || { venc_set FAIL "$rr_tag: unknown profile $rr_prof"; return 0; }
    rr_pset=""
    if rr_pidx=$(venc_menu_index "$rr_dev" "$rr_pctl" "$rr_re"); then
        rr_pset=",$rr_pctl=$rr_pidx"
    else
        echo "[EVIDENCE] $rr_dev $rr_pctl as listed by v4l2-ctl -L (profile and level controls with their menus; none printed means the control is not registered):"
        v4l2-ctl -d "$rr_dev" -L 2>&1 | awk '/^[ \t]*[a-z0-9_]+ +0x/ { p = ($1 ~ /profile|level/) } p { print }' | head -n 40
        if v4l2-ctl -d "$rr_dev" -L 2>/dev/null | awk -v ctl="$rr_pctl" '$1 == ctl { f = 1 } END { exit(f ? 0 : 1) }'; then
            venc_set SKIP "$rr_tag: $rr_dev: the $rr_pctl menu has no $rr_prof entry"
            return 0
        fi
        if [ "$rr_codec:$rr_prof" = hevc:main ]; then
            # HEVC Main is the only 8-bit profile, so the stream is still checked:
            # the SPS general_profile_idc must be Main (1) after encoding with the
            # driver default (overlay iris-video-dlkm registers no hevc_profile).
            echo "[INFO] $rr_tag: $rr_dev: $rr_pctl is not registered (QUERYCTRL), encoding with the driver default and verifying SPS profile_idc=1"
            rr_pidx=driver-default
        else
            venc_set SKIP "$rr_tag: $rr_dev: the $rr_pctl control is not registered by the driver (QUERYCTRL)"
            return 0
        fi
    fi
    if [ "$rr_rc" = cbr ]; then rr_mre='^constant'; else rr_mre='^variable'; fi
    if ! rr_midx=$(venc_menu_index "$rr_dev" video_bitrate_mode "$rr_mre"); then
        venc_set SKIP "$rr_tag: $rr_dev does not enumerate video_bitrate_mode $rr_rc"
        return 0
    fi
    rr_exp=$(venc_expected_profile_idc "$rr_codec" "$rr_prof")
    # The rate maths use the rate the encode runs at: the one the encoder
    # reports (VIDIOC_G_PARM) for auto, or a requested rate the encoder
    # offers at this size. v4l2-ctl cannot set a rate on a multiplanar
    # encoder (it sends VIDIOC_S_PARM with the single-plane types, see
    # v4l-utils v4l2-ctl-misc.cpp misc_set), and the rate belongs to the open
    # file, so such a row is encoded by video_enc_probe.py encode, which sets
    # it with the MPLANE types on the handle that encodes.
    venc_detect_fps "$rr_dev"
    rr_fps=$VENC_FPS
    rr_client=v4l2-ctl
    if [ "$rr_want" != auto ]; then
        if ! venc_fps_offered "$rr_dev" "$rr_raw" "$rr_res" "$rr_want"; then
            venc_set SKIP "$rr_tag: $rr_want fps is not offered by $rr_dev for $rr_raw at $rr_res (VIDIOC_ENUM_FRAMEINTERVALS $VENC_FPS_RANGE), pick a rate in the offered range"
            return 0
        fi
        if [ "$rr_want" != "$rr_fps" ]; then
            rr_client=video_enc_probe.py
            VENC_FPS_SOURCE="requested, offered $VENC_FPS_RANGE, set on the encode handle with VIDIOC_S_PARM CAPTURE_MPLANE and OUTPUT_MPLANE"
        else
            VENC_FPS_SOURCE="requested, equal to the encoder rate ($VENC_FPS_SOURCE)"
        fi
        rr_fps=$rr_want
    fi
    VENC_ROW_FPS=$rr_fps
    VENC_CLIENT=$rr_client
    rr_bitrate=$((rr_w * rr_h * rr_fps * BPP_MILLI / 1000))
    rr_in="$VENC_OUT/work.in.$rr_raw"
    rr_out="$VENC_OUT/work.out.$rr_codec"
    rm -f "$rr_in" "$rr_out"
    if ! python3 "$VENC_HELPER" gen "$rr_in" "$rr_w" "$rr_h" "$FRAMES" "$rr_raw"; then
        venc_set FAIL "$rr_tag: input generation failed"
        return 0
    fi
    VENC_DEV="$rr_dev"
    rr_get=$(venc_rc_ctrls "$rr_dev" "$rr_codec")
    echo "[ROW] $rr_tag dev=$rr_dev raw=$rr_raw $rr_pctl=$rr_pidx rcmode=$rr_midx bitrate=$rr_bitrate frames=$FRAMES fps=$rr_fps ($VENC_FPS_SOURCE) client=$rr_client"
    rr_log="$VENC_OUT/encode_$(printf '%s' "$rr_tag" | tr '/' '_').log"
    if ! venc_encode_once "$rr_bitrate"; then
        return 0
    fi
    rr_info=$VENC_PROBE
    rr_frames=${rr_info#frames=}; rr_frames=${rr_frames%% *}
    rr_pi=${rr_info#*profile=}; rr_pi=${rr_pi%% *}
    rr_depth=${rr_info#*depth=}; rr_depth=${rr_depth%% *}
    rr_bad=""
    if [ "$rr_frames" != "$FRAMES" ]; then rr_bad="$rr_bad frames=$rr_frames(expected $FRAMES)"; fi
    if [ "$rr_pi" != "$rr_exp" ]; then rr_bad="$rr_bad profile_idc=$rr_pi(expected $rr_exp)"; fi
    if [ "$rr_prof" = main10 ] && [ "$rr_depth" != 10 ]; then rr_bad="$rr_bad bit_depth=$rr_depth(expected 10)"; fi
    if [ "$rr_prof" != main10 ] && [ "$rr_depth" != 8 ]; then rr_bad="$rr_bad bit_depth=$rr_depth(expected 8)"; fi
    # H.264 A.2.1: a Baseline (profile_idc 66) stream has
    # entropy_coding_mode_flag 0 in every PPS; CABAC there is non-conformant.
    rr_ent=${rr_info##*entropy=}; rr_ent=${rr_ent%% *}
    case "$rr_info" in *entropy=*) ;; *) rr_ent=unknown ;; esac
    if [ "$rr_codec" = h264 ] && [ "$rr_pi" = 66 ]; then
        case "$rr_ent" in
            *cabac*) rr_bad="$rr_bad entropy=$rr_ent(profile_idc 66 needs CAVLC in every PPS, H.264 A.2.1)" ;;
        esac
    fi
    rr_bpf=$((VENC_BYTES / FRAMES))
    if [ "$rr_bpf" -lt "${MIN_FRAME_BYTES:-16}" ]; then rr_bad="$rr_bad bytes_per_frame=$rr_bpf(below structural floor ${MIN_FRAME_BYTES:-16}, near-empty slices)"; fi
    rr_rate_note=""
    venc_bitrate_verdict "$rr_bitrate"
    # Same row, same target, two modes: a VBR stream identical to the CBR
    # stream before it means the driver did not apply the rate-control mode,
    # unless every P/B slice sits at one QP limit (both modes clamp there).
    rr_key="$rr_codec/$rr_prof/$rr_res/$rr_want"
    rr_sum=$(cksum <"$rr_out" 2>/dev/null | awk '{ print $1 "-" $2 }')
    rr_imin=${rr_info#*qp_inter_min=}; rr_imin=${rr_imin%% *}
    rr_imax=${rr_info#*qp_inter_max=}; rr_imax=${rr_imax%% *}
    rr_same=""
    if [ "$rr_rc" = cbr ]; then
        VENC_CBR_KEY=$rr_key VENC_CBR_SUM=$rr_sum
    elif [ -n "$rr_sum" ] && [ "${VENC_CBR_KEY:-}" = "$rr_key" ] && [ "${VENC_CBR_SUM:-}" = "$rr_sum" ]; then
        if [ "$rr_imin" = "$rr_imax" ] && { [ "$rr_imin" = "$VENC_QMIN" ] || [ "$rr_imin" = "$VENC_QMAX" ]; }; then
            echo "[INFO] $rr_tag CBR and VBR streams are identical with every P/B slice at the QP limit $rr_imin, so both modes clamp there"
        else
            echo "[EVIDENCE] $rr_tag CBR and VBR streams are identical (cksum-bytes $rr_sum at target $rr_bitrate bps, P/B slice QP $rr_imin-$rr_imax): the rate-control mode was not applied"
            rr_same=" rate_control_mode_not_applied(the VBR stream is identical to the CBR stream of this row, $VENC_BYTES bytes)"
        fi
    fi
    VENC_FLOOR=""
    if [ -n "$VENC_RATE_BAD" ] && [ "${VENC_CHECK_BITRATE:-1}" = 1 ] && [ -z "$VENC_SATURATED" ] && [ "$VENC_RATE_PCT" -gt "$VENC_RATE_HI" ]; then
        venc_floor_check "$rr_bitrate"
        if [ -n "$VENC_FLOOR_NOTE" ]; then VENC_RATE_BAD="$VENC_RATE_BAD; $VENC_FLOOR_NOTE"; fi
    fi
    if [ -n "$VENC_RATE_BAD" ] && [ "${VENC_CHECK_BITRATE:-1}" = 1 ] && [ -n "$VENC_SATURATED" ]; then
        # The target is not reachable on this content, so the rate control is
        # checked at a target this encoder reaches: twice the rate-control-off
        # floor when it was measured, else the bitrate produced at the QP limit.
        if [ -n "$VENC_FLOOR" ]; then
            rr_cal=$((VENC_FLOOR * 2)) rr_why="twice the rate-control-off floor $VENC_FLOOR bps"
        else
            rr_cal=$VENC_ACTUAL rr_why="the bitrate measured at that QP limit"
        fi
        rr_sat=$VENC_SATURATED
        echo "[CALIBRATE] $rr_tag the $rr_bitrate bps target is out of reach: $VENC_SATURATED; encoding again with the reachable target $rr_cal bps ($rr_why)"
        if ! venc_encode_once "$rr_cal"; then
            return 0
        fi
        venc_bitrate_verdict "$rr_cal"
        rr_rate_note=" calibrated_target=$rr_cal(first target $rr_bitrate unreachable: $rr_sat)"
    fi
    if [ "${VENC_CHECK_BITRATE:-1}" != 1 ]; then
        echo "[BITRATE] $rr_tag not judged by this suite (the encoder matrix suite judges it): ${VENC_RATE_BAD:-within tolerance}"
    elif [ -n "$VENC_RATE_BAD$rr_same" ]; then
        rr_bad="$rr_bad$rr_same${VENC_RATE_BAD:+$VENC_RATE_BAD$rr_rate_note}"
    fi
    if [ -n "$rr_bad" ]; then
        venc_set FAIL "$rr_tag:$rr_bad"
        return 0
    fi
    rr_psnr_note="psnr=not-evaluated"
    # Frames are paired by index (one time base, then setpts=N): the decoded
    # stream carries the encoder's VUI frame rate and time base while the raw
    # input gets ffmpeg's 25 fps, so pairing by timestamp compares different
    # frames whenever the encoder writes a rate other than 25.
    if [ "$rr_raw" = NV12 ] && command -v ffmpeg >/dev/null 2>&1; then
        rr_fmt=h264; if [ "$rr_codec" = hevc ]; then rr_fmt=hevc; fi
        rr_ps=$(ffmpeg -hide_banner -nostdin -f "$rr_fmt" -i "$rr_out" \
            -f rawvideo -video_size "${rr_w}x${rr_h}" -pixel_format nv12 -i "$rr_in" \
            -lavfi "[0:v]format=nv12,settb=1/25,setpts=N[a];[1:v]format=nv12,settb=1/25,setpts=N[b];[a][b]psnr" -f null - 2>&1 | grep -o 'average:[0-9.a-z]*' | tail -n 1)
        rr_val=${rr_ps#average:}
        rr_psnr_note="psnr=${rr_val:-none}"
        if [ -z "$rr_val" ]; then
            echo "[WARN] $rr_tag PSNR could not be computed"
        elif [ "$rr_val" != inf ]; then
            rr_int=${rr_val%%.*}
            if venc_is_uint "$rr_int" && [ "$rr_int" -lt "$MIN_PSNR" ]; then
                venc_set FAIL "$rr_tag: decode-back PSNR $rr_val dB below $MIN_PSNR dB"
                return 0
            fi
        fi
    fi
    venc_set PASS "$rr_tag: frames=$rr_frames profile_idc=$rr_pi depth=$rr_depth entropy=$rr_ent bitrate=${VENC_RATE_PCT}%$rr_rate_note $VENC_QP_NOTE $rr_psnr_note"
}

# venc_encode_once <target bps> [controls]
# One encode of venc_row's row (rr_* variables) at <target> (or with the
# comma-separated [controls] instead of the rate-control ones), by v4l2-ctl or,
# for a requested frame rate, by video_enc_probe.py encode (same formats,
# crop and controls, plus the rate set on its handle). Prints the controls it
# sets, the rate-control controls read back from the same file handle after
# S_FMT and the control writes (both clients read them before streaming; the
# driver applies them to the firmware at STREAMON), and the probe of the
# stream. Sets VENC_ELAPSED_CS, VENC_FPS_X100, VENC_PROBE,
# VENC_BYTES and VENC_READBACK. Returns 1 after venc_set FAIL (or SKIP for a
# rate refused by a node that enumerates no frame intervals).
venc_encode_once() {
    eo_target=$1
    rm -f "$rr_out"
    eo_set=${2:-video_bitrate_mode=$rr_midx,video_bitrate=$eo_target$rr_pset}
    echo "[SET] $rr_tag VIDIOC_S_EXT_CTRLS $eo_set (menus: video_bitrate_mode $rr_midx=$rr_rc, $rr_pctl ${rr_pidx})"
    if [ "$rr_client" = video_enc_probe.py ]; then
        set -- python3 "$VENC_HELPER" encode "$rr_dev" "$rr_raw" "$rr_fcc" "$rr_w" "$rr_h" \
            "$rr_in" "$rr_out" "$FRAMES" "$rr_fps" "$eo_set" "$rr_get"
    else
        # The driver pads the OUTPUT format to 128x32 (iris_venc_s_fmt_input) and v4l2-ctl
        # reads the CROP rectangle from the file, so the crop is set to the real size.
        set -- v4l2-ctl -d "$rr_dev" \
            --set-fmt-video-out="width=$rr_w,height=$rr_h,pixelformat=$rr_raw" \
            --set-fmt-video="width=$rr_w,height=$rr_h,pixelformat=$rr_fcc" \
            --set-selection-output="target=crop,top=0,left=0,width=$rr_w,height=$rr_h" \
            --set-ctrl="$eo_set"
        if [ -n "$rr_get" ]; then
            set -- "$@" --get-ctrl="$rr_get"
        fi
        set -- "$@" --stream-mmap --stream-out-mmap --stream-from="$rr_in" --stream-to="$rr_out"
    fi
    echo "[CMD] timeout $TIMEOUT $*"
    eo_t0=$(venc_uptime_cs)
    timeout "$TIMEOUT" "$@" >"$rr_log" 2>&1
    eo_rc=$?
    VENC_ELAPSED_CS=$(( $(venc_uptime_cs) - eo_t0 ))
    if [ "$VENC_ELAPSED_CS" -lt 1 ]; then VENC_ELAPSED_CS=1; fi
    # shellcheck disable=SC2034
    VENC_FPS_X100=$((FRAMES * 10000 / VENC_ELAPSED_CS))
    VENC_READBACK=$(venc_readback "$rr_log" "$rr_get")
    if [ "$eo_rc" -ne 0 ]; then
        echo "[READBACK] $rr_tag ${VENC_READBACK:-none, the encode stopped before reading the controls back}"
    else
        echo "[READBACK] $rr_tag ${VENC_READBACK:-no rate-control control is registered}"
        if [ "$rr_client" = video_enc_probe.py ]; then
            grep 'VIDIOC_S_PARM' "$rr_log"
        fi
    fi
    if [ "$eo_rc" -ne 0 ]; then
        echo "[EVIDENCE] encode exit=$eo_rc, tail of $rr_log:"
        tail -n 15 "$rr_log"
        eo_why=$(grep -m 1 '^encode failed: ' "$rr_log")
        case "$eo_why:$VENC_FPS_RANGE" in
            *'VIDIOC_S_PARM'*:range:*|*'VIDIOC_S_PARM'*:discrete:*|*'kept '*' fps'*:range:*|*'kept '*' fps'*:discrete:*)
                venc_set FAIL "$rr_tag: $rr_dev offers $rr_fps fps at $rr_res (VIDIOC_ENUM_FRAMEINTERVALS $VENC_FPS_RANGE) but did not take it: ${eo_why#encode failed: }" ;;
            *'VIDIOC_S_PARM'*|*'kept '*' fps'*)
                venc_set SKIP "$rr_tag: $rr_dev enumerates no frame intervals (VIDIOC_ENUM_FRAMEINTERVALS $VENC_FPS_RANGE) and did not take $rr_fps fps: ${eo_why#encode failed: }; --fps auto runs at the rate it reports"
                return 1 ;;
            *)
                venc_set FAIL "$rr_tag: $rr_client encode exited $eo_rc${eo_why:+: ${eo_why#encode failed: }}" ;;
        esac
        return 1
    fi
    VENC_PROBE=$(python3 "$VENC_HELPER" probe "$rr_out" "$rr_codec") || VENC_PROBE=""
    echo "[PROBE] $rr_tag $VENC_PROBE"
    if [ -z "$VENC_PROBE" ]; then
        venc_set FAIL "$rr_tag: bitstream parse failed for $rr_out"
        return 1
    fi
    VENC_BYTES=${VENC_PROBE#*bytes=}; VENC_BYTES=${VENC_BYTES%% *}
    return 0
}
