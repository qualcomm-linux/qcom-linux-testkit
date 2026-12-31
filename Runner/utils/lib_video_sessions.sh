#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# shellcheck disable=SC2034  # State shared with the suites that source this file.

# Shared helpers of the Video_V4L2_Max_Sessions_* suites. Needs functestlib.sh,
# lib_pkg_provider.sh and lib_video.sh sourced first. Sessions of the mixed
# workload alternate a decoder of --dec-size (HEVC, then AVC, or AVC alone
# when the nodes do not both offer HEVC) and an AVC encoder of --enc-size, by
# session index: even indexes decode, odd indexes encode. The session limit,
# the codecs, the frame size ranges, the encoder profile and level menus and
# the encoder frame rate range come from the running driver; nothing in here
# is a value of one SoC.

VSESS_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
VSESS_CLIENT=""
VSESS_DIR=""
VSESS_PIDS=""
VSESS_LIMIT=0
VSESS_REFUSAL=""
VSESS_NODE_SPECS=""
VSESS_SESSION_BT=1
VSESS_CLIENT_BT=1
VSESS_CLIENT_RC=0
VSESS_CLIENT_PID=""
# Hang guard of one video_session_client.py call, in seconds.
VSESS_CLIENT_DEADLINE=3600
# Detected configuration of the DUT (vsess_bootstrap, vsess_discover).
VSESS_CAP=""
VSESS_CAP_SOURCE=""
VSESS_OPEN_CAP=""
VSESS_SAFETY_BOUND=""
VSESS_DEC_CODECS=""
VSESS_ENC_NODE=""
VSESS_H264_LEVEL=""
VSESS_HEVC_LEVEL=""
# Encoder profiles (iris_v4l2_test names, empty: the profile control is not
# registered and the driver picks it) and frame rate (vsess_detect_config).
VSESS_AVC_PROFILE=""
VSESS_HEVC_PROFILE=""
VSESS_ENC_FPS=30
VSESS_ENC_FPS_SRC=default
VSESS_ENC_DRIVER_FPS=""
# Encoder client of the run: iris_v4l2_test or v4l2-ctl (vsess_solo_enc).
VSESS_ENC_ENGINE=iris_v4l2_test
# Controls v4l2-ctl lists on the encoder node (vsess_v4l2ctl_controls).
VSESS_V4L2CTL_CTRLS=""
# Limit of the real streams (vsess_settle_set): the idle discovery limit,
# the set directory and the rounds of the judged set, and the generic bound
# of the rounds that raise the set.
VSESS_IDLE_LIMIT=""
VSESS_SET_DIR=""
VSESS_SET_ROUNDS=0
VSESS_GROW_ROUNDS=4
VSESS_PROBE_EXTRA=0
VSESS_PROBE_INDEX=0

# Defaults, overridden by vsess_set_option.
VSESS_APP_OPT=""
VSESS_APP_DIR=""
VSESS_TIMEOUT=180
VSESS_MAX_SESSIONS=auto
VSESS_ENC_CLIENT=auto
VSESS_FRAMES=30
VSESS_HD_FRAMES=20
VSESS_DEC_SIZE=1920x1080
VSESS_ENC_SIZE=1280x720
VSESS_DEC_SIZE_SRC=default
VSESS_ENC_SIZE_SRC=default
VSESS_ENC_PROFILE=auto
VSESS_FPS=auto

# vsess_set_option <option> <value>
# Apply one option shared by every suite. Returns 1 for an unknown option.
vsess_set_option() {
    case "$1" in
        --app) VSESS_APP_OPT="$2" ;;
        --app-dir) VSESS_APP_DIR="$2" ;;
        --timeout) VSESS_TIMEOUT="$2" ;;
        --max-sessions) VSESS_MAX_SESSIONS="$2" ;;
        --frames) VSESS_FRAMES="$2" ;;
        --hd-frames) VSESS_HD_FRAMES="$2" ;;
        --dec-size) VSESS_DEC_SIZE="$2" VSESS_DEC_SIZE_SRC=cli ;;
        --enc-size) VSESS_ENC_SIZE="$2" VSESS_ENC_SIZE_SRC=cli ;;
        --enc-client) VSESS_ENC_CLIENT="$2" ;;
        --enc-profile) VSESS_ENC_PROFILE="$2" ;;
        --fps) VSESS_FPS="$2" ;;
        *) return 1 ;;
    esac
}

# vsess_usage_common
# Print the options handled by vsess_set_option.
vsess_usage_common() {
    cat <<EOT
  --app <value>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <value>  Directory with a staged iris_v4l2_test, used when none is installed
  --timeout <value>  Per-session deadline in seconds
  --max-sessions <value>  auto (default): find the driver's own limit, an
                 open-only probe first, then the mixed workload; N: search up
                 to N sessions only (operator override)
  --frames <value>  Frames of each encoder session
  --hd-frames <value>  Frames of each decoder session
  --dec-size <value>  Decoder frame size WxH, default 1920x1080, must be in
                 the ENUM_FRAMESIZES range of the codec nodes
  --enc-size <value>  Encoder frame size WxH, default 1280x720, same check
  --enc-client <value>  auto (default), iris_v4l2_test or v4l2-ctl: the
                 encoder client, auto uses v4l2-ctl when iris_v4l2_test cannot
                 allocate its encoder buffers on this driver (QUERYBUF refused)
                 and v4l2-ctl encodes the same input
  --enc-profile <value>  auto (default): the first of high, main and baseline
                 in the AVC profile menu of the encoder; high, main or
                 baseline: that profile, SKIP when the menu does not offer it
  --fps <value>  auto (default): 30 when the encoder offers it at both sizes
                 (ENUM_FRAMEINTERVALS), else the nearest offered rate; N: that
                 rate, SKIP when it is outside the offered range
EOT
}

# vsess_is_uint <value> <min> <max>
vsess_is_uint() {
    printf '%s\n' "$1" | grep -Eq '^[0-9]{1,6}$' || return 1
    [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

# vsess_validate_common
# Reject malformed shared option values with FAIL before touching the target.
vsess_validate_common() {
    vsess_is_uint "$VSESS_TIMEOUT" 10 3600 ||
        test_result_finish FAIL "--timeout must be 10 to 3600 seconds, got $VSESS_TIMEOUT"
    if [ "$VSESS_MAX_SESSIONS" != auto ]; then
        vsess_is_uint "$VSESS_MAX_SESSIONS" 1 1024 ||
            test_result_finish FAIL "--max-sessions must be auto or 1 to 1024, got $VSESS_MAX_SESSIONS"
    fi
    case "$VSESS_ENC_CLIENT" in
        auto|iris_v4l2_test|v4l2-ctl) ;;
        *) test_result_finish FAIL "--enc-client must be auto, iris_v4l2_test or v4l2-ctl, got $VSESS_ENC_CLIENT" ;;
    esac
    case "$VSESS_ENC_PROFILE" in
        auto|high|main|baseline) ;;
        *) test_result_finish FAIL "--enc-profile must be auto, high, main or baseline, got $VSESS_ENC_PROFILE" ;;
    esac
    if [ "$VSESS_FPS" != auto ]; then
        vsess_is_uint "$VSESS_FPS" 1 960 ||
            test_result_finish FAIL "--fps must be auto or 1 to 960, got $VSESS_FPS"
    fi
    vsess_is_uint "$VSESS_FRAMES" 2 3600 ||
        test_result_finish FAIL "--frames must be 2 to 3600, got $VSESS_FRAMES"
    vsess_is_uint "$VSESS_HD_FRAMES" 2 3600 ||
        test_result_finish FAIL "--hd-frames must be 2 to 3600, got $VSESS_HD_FRAMES"
    for vvc_size in "$VSESS_DEC_SIZE" "$VSESS_ENC_SIZE"; do
        printf '%s\n' "$vvc_size" | grep -Eq '^[1-9][0-9]{1,4}x[1-9][0-9]{1,4}$' ||
            test_result_finish FAIL "Frame sizes must be WxH with even numbers, got $vvc_size"
        if [ $((${vvc_size%x*} % 2)) -ne 0 ] || [ $((${vvc_size#*x} % 2)) -ne 0 ]; then
            test_result_finish FAIL "Frame sizes must be WxH with even numbers, got $vvc_size"
        fi
    done
}

# vsess_now
# Print the uptime in seconds with centisecond resolution.
vsess_now() {
    awk '{ print $1 }' /proc/uptime
}

# vsess_plan <index>
# Set P_ROLE, P_CODEC, P_W and P_H of session <index>.
vsess_plan() {
    if [ $(($1 % 2)) -eq 0 ]; then
        P_ROLE=dec
        vp_idx=$(($1 / 2))
        # shellcheck disable=SC2086  # A word list of codec names.
        set -- ${VSESS_DEC_CODECS:-hevc h264}
        vp_idx=$((vp_idx % $#))
        for P_CODEC in "$@"; do
            [ "$vp_idx" -eq 0 ] && break
            vp_idx=$((vp_idx - 1))
        done
        P_W=${VSESS_DEC_SIZE%x*}
        P_H=${VSESS_DEC_SIZE#*x}
    else
        P_ROLE=enc
        P_CODEC=h264
        P_W=${VSESS_ENC_SIZE%x*}
        P_H=${VSESS_ENC_SIZE#*x}
    fi
}

# vsess_bootstrap <suite-dir-relative-to-Runner/suites>
# Resolve the tools and the codec nodes. Finishes SKIP when python3,
# iris_v4l2_test or a decoder and an encoder node are absent. Sets VSESS_APP,
# VSESS_CLIENT, VSESS_OUT (run directory) and VSESS_DIR (working files).
vsess_bootstrap() {
    pkg_apply_runtime_dependency_policy
    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr sort uname mkdir mktemp date wc md5sum cut head; then
        test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        test_result_finish SKIP "python3 is not installed, the bundled V4L2 session client video_session_client.py needs it"
    fi
    VSESS_CLIENT="$TOOLS/video_session_client.py"
    [ -r "$VSESS_CLIENT" ] || test_result_finish FAIL "Bundled session client $VSESS_CLIENT is missing"
    vb_status=0
    if [ -n "$VSESS_APP_OPT" ]; then
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$VSESS_APP_OPT") || vb_status=$?
    else
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test) || vb_status=$?
        if [ "$vb_status" -eq 1 ] && [ -n "$VSESS_APP_DIR" ] && [ -f "$VSESS_APP_DIR/iris_v4l2_test" ]; then
            vb_status=0
            VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$VSESS_APP_DIR/iris_v4l2_test") || vb_status=$?
        fi
    fi
    case "$vb_status" in
        0) ;;
        1) test_result_finish SKIP "iris_v4l2_test is not installed and no staged copy is in ${VSESS_APP_DIR:-an --app-dir}, provide --app or --app-dir" ;;
        *) test_result_finish FAIL "Cannot use iris_v4l2_test=${VSESS_APP_OPT:-$VSESS_APP_DIR/iris_v4l2_test}, provide a readable executable" ;;
    esac
    export VIDEO_APP
    VSESS_OUT=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
        test_result_finish FAIL "Cannot create results under CWD=$PWD"
    VSESS_DIR="$VSESS_OUT/work"
    mkdir -p "$VSESS_DIR" || test_result_finish FAIL "Cannot create $VSESS_DIR"
    log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) app=$VIDEO_APP client=$VSESS_CLIENT artifacts=$VSESS_OUT"
    log_info "Parameters: dec=$VSESS_DEC_SIZE enc=$VSESS_ENC_SIZE hd_frames=$VSESS_HD_FRAMES frames=$VSESS_FRAMES max_sessions=$VSESS_MAX_SESSIONS enc_client=$VSESS_ENC_CLIENT enc_profile=$VSESS_ENC_PROFILE fps=$VSESS_FPS timeout=${VSESS_TIMEOUT}s"
    vb_rc=0
    vsess_client "$VSESS_OUT/nodes.log" nodes --dec-size "$VSESS_DEC_SIZE" --enc-size "$VSESS_ENC_SIZE" || vb_rc=$?
    log_file_with_label NODES "$VSESS_OUT/nodes.log" 40
    if [ "$vb_rc" -ne 0 ]; then
        test_result_finish SKIP "No V4L2 memory-to-memory codec node with an H.264 or HEVC queue is enumerated, load the iris or venus driver"
    fi
    VSESS_NODE_SPECS=$(sed -n 's/^NODE \([^ ]*\) role=\([a-z]*\) .*/\1:\2/p' "$VSESS_OUT/nodes.log" | tr '\n' ' ')
    if ! grep -q 'role=dec' "$VSESS_OUT/nodes.log" || ! grep -q 'role=enc' "$VSESS_OUT/nodes.log"; then
        test_result_finish SKIP "The mixed decode and encode workload needs a decoder and an encoder node, see $VSESS_OUT/nodes.log"
    fi
    vsess_detect_config "$VSESS_OUT/nodes.log"
    if [ "$VSESS_ENC_CLIENT" = v4l2-ctl ]; then
        command -v v4l2-ctl >/dev/null 2>&1 ||
            test_result_finish SKIP "--enc-client v4l2-ctl was requested but v4l2-ctl (v4l-utils) is not installed"
        VSESS_ENC_ENGINE=v4l2-ctl
        vsess_v4l2ctl_controls
        vsess_v4l2ctl_rate
    fi
    VSESS_MARK=$(kernel_log_mark) || test_result_finish SKIP "Session validation requires a readable kernel log"
}

# vsess_node_codecs <nodes.log> <node>
# Print the codecs (h264, hevc) the client listed for <node>, one per line.
vsess_node_codecs() {
    sed -n "s|^NODE $2 .* codecs=\([a-z0-9,]*\).*|\1|p" "$1" | head -n 1 | tr ',' '\n'
}

# vsess_size_line <nodes.log> <node> <codec> <WxH>
# Print the "SIZE ..." line of <node>, <codec> and the wanted size <WxH>.
vsess_size_line() {
    grep "^SIZE node=$2 .* codec=$3 want=$4 " "$1" | head -n 1
}

# vsess_level_menu <nodes.log> <node> <codec>
# Print the comma-separated level menu the client listed for <codec> on
# <node>, or "not-registered".
vsess_level_menu() {
    sed -n "s|^LEVEL node=$2 codec=$3 levels=\(.*\)|\1|p" "$1" | head -n 1
}

# vsess_profile_menu <nodes.log> <node> <codec>
# Print the comma-separated profile menu the client listed for <codec> on
# <node>, or "not-registered".
vsess_profile_menu() {
    sed -n "s|^PROFILE node=$2 codec=$3 profiles=\(.*\)|\1|p" "$1" | head -n 1
}

# vsess_fps_range <nodes.log> <node> <WxH>
# Print the frame rates the client listed for <node> at <WxH>
# ("range:MIN-MAX", "discrete:A,B" or "not-enumerated(ERR)").
vsess_fps_range() {
    sed -n "s|^FPS node=$2 size=$3 pixfmt=NV12 offered=\(.*\)|\1|p" "$1" | head -n 1
}

# vsess_fps_offered <offered> <fps>
# Return 0 when <fps> is inside an offered range or list, or the node does
# not enumerate rates (not-enumerated), 1 otherwise.
vsess_fps_offered() {
    case "$1" in
        range:*)
            vfo_r=${1#range:}
            [ "$2" -ge "${vfo_r%-*}" ] && [ "$2" -le "${vfo_r#*-}" ]
            ;;
        discrete:*)
            case ",${1#discrete:}," in *",$2,"*) return 0 ;; esac
            return 1
            ;;
        *) return 0 ;;
    esac
}

# vsess_fps_nearest <offered> <fps>
# Print the offered rate nearest to <fps>: <fps> clamped into a range, or the
# closest entry of a list.
vsess_fps_nearest() {
    case "$1" in
        range:*)
            vfn_r=${1#range:}
            vfn_v=$2
            [ "$vfn_v" -lt "${vfn_r%-*}" ] && vfn_v=${vfn_r%-*}
            [ "$vfn_v" -gt "${vfn_r#*-}" ] && vfn_v=${vfn_r#*-}
            printf '%s\n' "$vfn_v"
            ;;
        discrete:*)
            printf '%s\n' "${1#discrete:}" | tr ',' '\n' |
                awk -v w="$2" 'NF { d = $1 - w; if (d < 0) d = -d; if (best == "" || d < bd) { best = $1; bd = d } } END { print best }'
            ;;
        *) printf '%s\n' "$2" ;;
    esac
}

# vsess_detect_config <nodes.log>
# Derive the workload from what the codec nodes enumerate: the decoder and
# encoder nodes, the decoder codecs both offer (AVC is required, HEVC is used
# when both list it and the sizes fit), the frame sizes against
# ENUM_FRAMESIZES and the encoder level controls. A size the nodes do not
# offer finishes SKIP with the offered range. Prints the result.
vsess_detect_config() {
    vdc_log=$1
    vdc_dec=$(sed -n 's/^NODE \([^ ]*\) role=dec .*/\1/p' "$vdc_log" | head -n 1)
    VSESS_ENC_NODE=$(sed -n 's/^NODE \([^ ]*\) role=enc .*/\1/p' "$vdc_log" | head -n 1)
    VSESS_DEC_CODECS=""
    for vdc_codec in hevc h264; do
        vsess_node_codecs "$vdc_log" "$vdc_dec" | grep -qx "$vdc_codec" || continue
        vsess_node_codecs "$vdc_log" "$VSESS_ENC_NODE" | grep -qx "$vdc_codec" || continue
        vdc_bad=""
        for vdc_check in "$vdc_dec $VSESS_DEC_SIZE" "$VSESS_ENC_NODE $VSESS_DEC_SIZE"; do
            vdc_line=$(vsess_size_line "$vdc_log" "${vdc_check% *}" "$vdc_codec" "${vdc_check#* }")
            case "$vdc_line" in
                *" ok=1") ;;
                *) vdc_bad="${vdc_bad:+$vdc_bad; }${vdc_line:-no SIZE line for ${vdc_check% *} $vdc_codec ${vdc_check#* }}" ;;
            esac
        done
        if [ -n "$vdc_bad" ]; then
            if [ "$vdc_codec" = h264 ]; then
                test_result_finish SKIP "--dec-size $VSESS_DEC_SIZE is not offered for AVC by the codec nodes ($vdc_bad), pick a size in the offered range"
            fi
            log_info "[config] HEVC is left out of the decoders: $vdc_bad"
            continue
        fi
        VSESS_DEC_CODECS="${VSESS_DEC_CODECS:+$VSESS_DEC_CODECS }$vdc_codec"
    done
    case " $VSESS_DEC_CODECS " in
        *" h264 "*) ;;
        *) test_result_finish SKIP "The mixed workload needs AVC on both the decoder $vdc_dec and the encoder $VSESS_ENC_NODE, they list $(vsess_node_codecs "$vdc_log" "$vdc_dec" | tr '\n' ' ')and $(vsess_node_codecs "$vdc_log" "$VSESS_ENC_NODE" | tr '\n' ' ')" ;;
    esac
    vdc_line=$(vsess_size_line "$vdc_log" "$VSESS_ENC_NODE" h264 "$VSESS_ENC_SIZE")
    case "$vdc_line" in
        *" ok=1") ;;
        *) test_result_finish SKIP "--enc-size $VSESS_ENC_SIZE is not offered for AVC by the encoder ($vdc_line), pick a size in the offered range" ;;
    esac
    # AVC profile: the first of high, main and baseline the menu offers, or
    # the --enc-profile one. A menu that is not registered leaves the profile
    # to the driver (the control is not set).
    vdc_avc_menu=$(vsess_profile_menu "$vdc_log" "$VSESS_ENC_NODE" h264)
    VSESS_AVC_PROFILE=""
    vdc_psrc=detected
    if [ "$VSESS_ENC_PROFILE" != auto ]; then
        vdc_psrc=cli
        case ",$vdc_avc_menu," in
            *",$VSESS_ENC_PROFILE,"*) VSESS_AVC_PROFILE=$VSESS_ENC_PROFILE ;;
            *) test_result_finish SKIP "--enc-profile $VSESS_ENC_PROFILE is not offered by the AVC profile menu of $VSESS_ENC_NODE (menu: ${vdc_avc_menu:-not-listed}), pick one it offers or use auto" ;;
        esac
    elif [ "${vdc_avc_menu:-not-registered}" != not-registered ]; then
        for vdc_p in high main baseline; do
            case ",$vdc_avc_menu," in *",$vdc_p,"*) VSESS_AVC_PROFILE=$vdc_p; break ;; esac
        done
        [ -n "$VSESS_AVC_PROFILE" ] ||
            test_result_finish SKIP "The AVC profile menu of $VSESS_ENC_NODE offers none of high, main and baseline ($vdc_avc_menu), the encoder sessions cannot be configured"
    else
        vdc_psrc="driver (profile control not registered)"
    fi
    # HEVC profile: main, the 8-bit profile of the NV12 input. An HEVC
    # encoder without it cannot make the HEVC decoder references.
    vdc_hevc_pmenu=$(vsess_profile_menu "$vdc_log" "$VSESS_ENC_NODE" hevc)
    VSESS_HEVC_PROFILE=""
    case "${vdc_hevc_pmenu:-not-registered}" in
        not-registered) ;;
        *)
            case ",$vdc_hevc_pmenu," in
                *,main,*) VSESS_HEVC_PROFILE=main ;;
                *)
                    case " $VSESS_DEC_CODECS " in
                        *" hevc "*)
                            log_info "[config] HEVC is left out of the decoders: the HEVC profile menu of $VSESS_ENC_NODE ($vdc_hevc_pmenu) has no main profile for the NV12 reference encode"
                            VSESS_DEC_CODECS=h264
                            ;;
                    esac
                    ;;
            esac
            ;;
    esac
    # The iris_v4l2_test encoder config asks for level 5.0, which covers
    # 1080p; a menu without it leaves the level to the driver.
    vdc_h264_menu=$(vsess_level_menu "$vdc_log" "$VSESS_ENC_NODE" h264)
    vdc_hevc_menu=$(vsess_level_menu "$vdc_log" "$VSESS_ENC_NODE" hevc)
    VSESS_H264_LEVEL="" VSESS_HEVC_LEVEL=""
    case ",$vdc_h264_menu," in *,5.0,*) VSESS_H264_LEVEL=5.0 ;; esac
    case ",$vdc_hevc_menu," in *,5.0,*) VSESS_HEVC_LEVEL=5.0 ;; esac
    # Encoder frame rate: it sets the encoder load the driver admits
    # (macroblocks per second), so it must be one the encoder offers at both
    # encoder sizes (the session size and the reference size).
    vdc_fr_enc=$(vsess_fps_range "$vdc_log" "$VSESS_ENC_NODE" "$VSESS_ENC_SIZE")
    vdc_fr_dec=$(vsess_fps_range "$vdc_log" "$VSESS_ENC_NODE" "$VSESS_DEC_SIZE")
    if [ "$VSESS_FPS" != auto ]; then
        if ! vsess_fps_offered "$vdc_fr_enc" "$VSESS_FPS" || ! vsess_fps_offered "$vdc_fr_dec" "$VSESS_FPS"; then
            test_result_finish SKIP "--fps $VSESS_FPS is not offered by the encoder $VSESS_ENC_NODE (ENUM_FRAMEINTERVALS NV12: $VSESS_ENC_SIZE ${vdc_fr_enc:-not-listed}, $VSESS_DEC_SIZE ${vdc_fr_dec:-not-listed}), pick a rate in the offered range"
        fi
        VSESS_ENC_FPS=$VSESS_FPS
        vdc_fsrc=cli
    else
        VSESS_ENC_FPS=$(vsess_fps_nearest "$vdc_fr_enc" 30)
        VSESS_ENC_FPS=$(vsess_fps_nearest "$vdc_fr_dec" "$VSESS_ENC_FPS")
        case "$vdc_fr_enc" in
            not-enumerated*|"") vdc_fsrc="default 30 (the encoder enumerates no frame intervals: ${vdc_fr_enc:-not-listed})" ;;
            *) vdc_fsrc="detected (30 or the nearest rate the encoder offers)" ;;
        esac
        if ! vsess_fps_offered "$vdc_fr_enc" "$VSESS_ENC_FPS"; then
            test_result_finish SKIP "The encoder $VSESS_ENC_NODE offers no common frame rate at $VSESS_ENC_SIZE ($vdc_fr_enc) and $VSESS_DEC_SIZE ($vdc_fr_dec)"
        fi
    fi
    log_info "[config] detected: decoder=$vdc_dec encoder=$VSESS_ENC_NODE decoder_codecs=\"$VSESS_DEC_CODECS\" (from the codec and size lists above)"
    log_info "[config] dec_size=$VSESS_DEC_SIZE source=$VSESS_DEC_SIZE_SRC enc_size=$VSESS_ENC_SIZE source=$VSESS_ENC_SIZE_SRC (both inside the ENUM_FRAMESIZES ranges above)"
    log_info "[config] avc_profile=${VSESS_AVC_PROFILE:-driver} source=$vdc_psrc (menu: ${vdc_avc_menu:-not-listed}); hevc_profile=${VSESS_HEVC_PROFILE:-driver} (menu: ${vdc_hevc_pmenu:-not-listed})"
    log_info "[config] h264 level menu=${vdc_h264_menu:-not-listed} -> config level ${VSESS_H264_LEVEL:-left to the driver}; hevc level menu=${vdc_hevc_menu:-not-listed} -> config level ${VSESS_HEVC_LEVEL:-left to the driver}"
    VSESS_ENC_FPS_SRC=$vdc_fsrc
    VSESS_ENC_DRIVER_FPS=$(sed -n "s|^PARM node=$VSESS_ENC_NODE frame_rate=\(.*\)|\1|p" "$vdc_log" | head -n 1)
    log_info "[config] fps=$VSESS_ENC_FPS source=$vdc_fsrc (ENUM_FRAMEINTERVALS NV12: $VSESS_ENC_SIZE ${vdc_fr_enc:-not-listed}, $VSESS_DEC_SIZE ${vdc_fr_dec:-not-listed}; a fresh handle runs at ${VSESS_ENC_DRIVER_FPS:-not-listed}, VIDIOC_G_PARM); encoder client=$VSESS_ENC_CLIENT"
}

# vsess_v4l2ctl_rate
# v4l2-ctl cannot set the encoder frame rate (it sends VIDIOC_S_PARM with the
# single-plane types, which a multiplanar encoder refuses), so its sessions
# run at the rate of a fresh handle. When that differs from the configured
# rate, a rate given with --fps cannot be exercised with v4l2-ctl: SKIP
# naming both. A detected rate is replaced by the driver's and printed.
vsess_v4l2ctl_rate() {
    if [ "$VSESS_ENC_DRIVER_FPS" = "$VSESS_ENC_FPS" ]; then
        log_info "[config] fps=$VSESS_ENC_FPS source=$VSESS_ENC_FPS_SRC: the v4l2-ctl encoder sessions run at the same rate (a fresh handle reports $VSESS_ENC_DRIVER_FPS fps, VIDIOC_G_PARM)"
        return 0
    fi
    if [ "$VSESS_FPS" != auto ]; then
        test_result_finish SKIP "--fps $VSESS_FPS cannot be set with the v4l2-ctl encoder client (single-plane VIDIOC_S_PARM, refused by a multiplanar encoder); its sessions would run at the driver's ${VSESS_ENC_DRIVER_FPS:-unreported} fps (VIDIOC_G_PARM). Use --fps auto, or an iris_v4l2_test that encodes on this image"
    fi
    case "$VSESS_ENC_DRIVER_FPS" in
        ''|*[!0-9]*)
            log_info "[config] fps=driver source=driver (v4l2-ctl cannot set $VSESS_ENC_FPS fps and the encoder reports no rate: ${VSESS_ENC_DRIVER_FPS:-not-listed}); the encoder sessions run at the driver's rate" ;;
        *)
            log_info "[config] fps=$VSESS_ENC_DRIVER_FPS source=driver (VIDIOC_G_PARM of a fresh handle; v4l2-ctl cannot set the detected $VSESS_ENC_FPS fps)"
            VSESS_ENC_FPS=$VSESS_ENC_DRIVER_FPS ;;
    esac
}

# vsess_kernel_check <mark> <label>
# Record FAIL when the codec stack logged a kernel fault since <mark>, or when
# the kernel log is unreadable. Driver error lines are printed, not judged: a
# refused session may log one by design.
vsess_kernel_check() {
    vkc_status=0
    kernel_log_window_faults "$1" "$VSESS_OUT/kernel-$2.log" "$VSESS_FAULT_MODULES" || vkc_status=$?
    case "$vkc_status" in
        0)
            log_file_with_label_escaped KERNEL-FAULT "$VSESS_OUT/kernel-$2.log.faults" 20
            test_result_record FAIL "The codec stack logged kernel faults during $2"
            return 1
            ;;
        2)
            test_result_record FAIL "Kernel evidence of $2 is unavailable"
            return 1
            ;;
    esac
    grep -Ei '(iris|venus|vidc).*(fail|error|timed out)' "$VSESS_OUT/kernel-$2.log" >"$VSESS_OUT/kernel-$2.errors" 2>/dev/null || true
    log_file_with_label_escaped "KERNEL-ERRORS-$2" "$VSESS_OUT/kernel-$2.errors" 10
    test_result_record PASS "No codec kernel fault during $2"
    return 0
}

# vsess_write_cfg <role> <codec> <w> <h> <frames> <input> <output> <cfg>
# Write an iris_v4l2_test JSON with one test case.
vsess_write_cfg() {
    vwc_role=$1 vwc_codec=$2 vwc_w=$3 vwc_h=$4 vwc_frames=$5 vwc_in=$6 vwc_out=$7 vwc_cfg=$8
    if [ "$vwc_codec" = hevc ]; then
        vwc_name=HEVC
    else
        vwc_name=AVC
    fi
    if [ "$vwc_role" = dec ]; then
        cat >"$vwc_cfg" <<EOT
{
    "ExecutionMode": "Sequential",
    "TestCases": [
        {
            "Name": "$vwc_name Decoder Testcase",
            "TestConfigs": {
                "Domain": "Decoder",
                "InputPath": "$vwc_in",
                "NumFrames": -1,
                "CodecName": "$vwc_name",
                "PixelFormat": "NV12",
                "Width": $vwc_w,
                "Height": $vwc_h,
                "Outputpath": "$vwc_out",
                "InputBufferCount": 16,
                "OutputBufferCount": 16,
                "MemoryType": "MMAP"
            }
        }
    ]
}
EOT
        return 0
    fi
    if [ "$vwc_codec" = hevc ]; then
        vwc_profile=$VSESS_HEVC_PROFILE
        vwc_mode=VBR
        vwc_level=$VSESS_HEVC_LEVEL
        vwc_extra=',
                    {"Id": "Tier", "Vtype": "String", "Value": "HIGH"}'
    else
        vwc_profile=$VSESS_AVC_PROFILE
        vwc_mode=CBR
        vwc_level=$VSESS_H264_LEVEL
        vwc_extra=""
    fi
    # The profile and level controls are set only when the encoder's menus
    # offer them (vsess_detect_config), otherwise the driver picks them.
    vwc_lvl=""
    if [ -n "$vwc_profile" ]; then
        vwc_lvl='
                    {"Id": "Profile", "Vtype": "String", "Value": "'"$(printf '%s' "$vwc_profile" | tr '[:lower:]' '[:upper:]')"'"},'
    fi
    if [ -n "$vwc_level" ]; then
        vwc_lvl="$vwc_lvl"'
                    {"Id": "Level", "Vtype": "String", "Value": "'"$vwc_level"'"},'
    fi
    vwc_bufs=16
    vwc_orate=$VSESS_ENC_FPS
    vwc_rate=$((vwc_w * vwc_h * 4))
    cat >"$vwc_cfg" <<EOT
{
    "ExecutionMode": "Sequential",
    "TestCases": [
        {
            "Name": "$vwc_name Encoder Testcase",
            "TestConfigs": {
                "Domain": "Encoder",
                "InputPath": "$vwc_in",
                "NumFrames": $vwc_frames,
                "CodecName": "$vwc_name",
                "PixelFormat": "NV12",
                "Width": $vwc_w,
                "Height": $vwc_h,
                "Outputpath": "$vwc_out",
                "InputBufferCount": $vwc_bufs,
                "OutputBufferCount": $vwc_bufs,
                "OperatingRate": $vwc_orate,
                "FrameRate": $vwc_orate,
                "StaticControls": [$vwc_lvl
                    {"Id": "FrameRC", "Vtype": "Int", "Value": 1},
                    {"Id": "BitRate", "Vtype": "Int", "Value": $vwc_rate},
                    {"Id": "BitRateMode", "Vtype": "String", "Value": "$vwc_mode"},
                    {"Id": "PrefixHeaderMode", "Vtype": "String", "Value": "JOINED"}$vwc_extra
                ],
                "DynamicControls": [],
                "MemoryType": "MMAP"
            }
        }
    ]
}
EOT
}

# vsess_session_desc <tag> <role> <codec> <w> <h> <frames> <input> <output>
# Print the key fields of one session and of its iris_v4l2_test config.
vsess_session_desc() {
    vsd_fields="tag=$1 role=$2 codec=$3 size=${4}x$5 frames=$6"
    if [ "$2" = enc ] && [ "$3" = hevc ]; then
        vsd_fields="$vsd_fields client=$VSESS_ENC_ENGINE profile=${VSESS_HEVC_PROFILE:-driver} rc=VBR level=${VSESS_HEVC_LEVEL:-driver} fps=$VSESS_ENC_FPS bitrate=$(($4 * $5 * 4))"
    elif [ "$2" = enc ]; then
        vsd_fields="$vsd_fields client=$VSESS_ENC_ENGINE profile=${VSESS_AVC_PROFILE:-driver} rc=CBR level=${VSESS_H264_LEVEL:-driver} fps=$VSESS_ENC_FPS bitrate=$(($4 * $5 * 4))"
    else
        vsd_fields="$vsd_fields client=iris_v4l2_test"
    fi
    printf '%s input=%s output=%s\n' "$vsd_fields" "$7" "$8"
}

# vsess_session <dir> <tag> <role> <codec> <w> <h> <frames> <input> <output>
# Run one iris_v4l2_test session to completion through video_run_once, which
# prints the launch and its end to stdout, then write "<rc> <t0> <t1>" to
# <dir>/<tag>.status, t0 and t1 being the uptime seconds around the app
# alone. With VSESS_SESSION_BT=0 the crash stack is not looked up here, so
# the status is written as soon as the app exits; vsess_session_report
# prints it later. Returns the rc.
vsess_session() {
    vw_dir=$1 vw_tag=$2
    vsess_write_cfg "$3" "$4" "$5" "$6" "$7" "$8" "$9" "$vw_dir/$vw_tag.json"
    : >"$vw_dir/$vw_tag.log"
    vw_t0=$(vsess_now)
    vw_rc=0
    vw_verify=$VIDEO_VERIFY
    VIDEO_VERIFY=off
    VIDEO_RUN_START_MS=""
    if [ "$3" = enc ] && [ "$VSESS_ENC_ENGINE" = v4l2-ctl ]; then
        # The config stays written: the output checks read the size and
        # input from it.
        vsess_enc_v4l2ctl "$vw_dir/$vw_tag.log" "$5" "$6" "$4" "$8" "$9" run || vw_rc=$?
    else
        video_run_once "$vw_dir/$vw_tag.json" "$vw_dir/$vw_tag.log" "$VSESS_TIMEOUT" \
            "${SUCCESS_RE:-SUCCESS}" "${LOGLEVEL:-15}" "${VSESS_SESSION_BT:-1}" || vw_rc=$?
    fi
    VIDEO_VERIFY=$vw_verify
    if [ -n "$VIDEO_RUN_START_MS" ]; then
        # get_monotonic_ms is uptime in ms, the clock of vsess_now.
        vw_window=$(awk -v a="$VIDEO_RUN_START_MS" -v d="$VIDEO_RUN_MS" 'BEGIN { printf "%.2f %.2f", a / 1000, (a + d) / 1000 }')
    else
        vw_window="$vw_t0 $(vsess_now)"
    fi
    printf '%s %s\n' "$vw_rc" "$vw_window" >"$vw_dir/$vw_tag.status"
    return "$vw_rc"
}

# vsess_v4l2ctl_controls
# List the controls v4l2-ctl finds on the encoder node once (VSESS_V4L2CTL_CTRLS,
# space separated), since v4l2-ctl exits on a --set-ctrl of a control the
# node does not register.
vsess_v4l2ctl_controls() {
    VSESS_V4L2CTL_CTRLS=$(v4l2-ctl -d "$VSESS_ENC_NODE" -l 2>/dev/null |
        awk '$2 ~ /^0x[0-9a-f]+$/ { print $1 }' | tr '\n' ' ')
    log_info "[config] v4l2-ctl controls of $VSESS_ENC_NODE: ${VSESS_V4L2CTL_CTRLS:-none listed}"
}

# vsess_v4l2ctl_ctrl_set <codec> <w> <h>
# Set VEV_SET to the v4l2-ctl control list of an encoder session, the
# control set of the iris_v4l2_test config (vsess_write_cfg) as menu indexes
# (v4l2-controls.h): profile, level, rate control mode, frame-level rate
# control, bitrate, header mode joined with the first frame and, for HEVC,
# the high tier. VEV_GET is the same names for the read back, VEV_MISSING the
# ones the node does not register (not set, printed by the caller).
vsess_v4l2ctl_ctrl_set() {
    if [ "$1" = hevc ]; then
        vcs_p=hevc_profile vcs_pv=""
        [ "$VSESS_HEVC_PROFILE" = main ] && vcs_pv=0
        vcs_l=hevc_level vcs_lv=""
        [ "$VSESS_HEVC_LEVEL" = 5.0 ] && vcs_lv=7
        vcs_mode=0
        vcs_more="hevc_tier=1"
    else
        vcs_p=h264_profile
        case "$VSESS_AVC_PROFILE" in
            high) vcs_pv=4 ;;
            main) vcs_pv=2 ;;
            baseline) vcs_pv=0 ;;
            *) vcs_pv="" ;;
        esac
        vcs_l=h264_level vcs_lv=""
        [ "$VSESS_H264_LEVEL" = 5.0 ] && vcs_lv=14
        vcs_mode=1
        vcs_more=""
    fi
    VEV_SET="" VEV_GET="" VEV_MISSING=""
    for vcs_kv in ${vcs_pv:+$vcs_p=$vcs_pv} ${vcs_lv:+$vcs_l=$vcs_lv} "video_bitrate_mode=$vcs_mode" \
        frame_level_rate_control_enable=1 "video_bitrate=$(($2 * $3 * 4))" sequence_header_mode=1 $vcs_more; do
        case " $VSESS_V4L2CTL_CTRLS " in
            *" ${vcs_kv%%=*} "*)
                VEV_SET="${VEV_SET:+$VEV_SET,}$vcs_kv"
                VEV_GET="${VEV_GET:+$VEV_GET,}${vcs_kv%%=*}"
                ;;
            *) VEV_MISSING="${VEV_MISSING:+$VEV_MISSING,}$vcs_kv" ;;
        esac
    done
}

# vsess_enc_v4l2ctl <log> <w> <h> <codec> <input> <output> run|print
# Encode the NV12 <input> to an Annex-B <codec> (h264, hevc) stream through
# v4l2-ctl on the encoder node found at bootstrap, at <w>x<h> with the
# control set of the iris_v4l2_test config (vsess_v4l2ctl_ctrl_set), read
# back on the same handle (--get-ctrl runs after --set-ctrl). The frame rate
# stays the driver's: v4l2-ctl sends VIDIOC_S_PARM with the single-plane
# buffer type (v4l-utils utils/v4l2-ctl/v4l2-ctl-misc.cpp misc_set), which a
# multiplanar driver such as iris refuses. "print" prints the rerunnable
# command line only. "run" prints it, runs it under VSESS_TIMEOUT with its
# output in <log> and the PID in <log>.pid, prints its end (rc, signal,
# duration, PID), the controls as set and as read back and, unless
# VSESS_SESSION_BT=0, the stack of a crash. Sets VIDEO_RUN_START_MS and
# VIDEO_RUN_MS like video_run_once. Returns the v4l2-ctl status, 1 when it
# wrote no stream.
vsess_enc_v4l2ctl() {
    vev_log=$1 vev_w=$2 vev_h=$3 vev_in=$5 vev_out=$6 vev_mode=$7
    vev_fcc=H264
    [ "$4" = hevc ] && vev_fcc=HEVC
    vsess_v4l2ctl_ctrl_set "$4" "$vev_w" "$vev_h"
    # The driver aligns the OUTPUT format (iris pads it to 128x32), so the
    # crop rectangle is set to the real frame size v4l2-ctl reads.
    set -- v4l2-ctl -d "$VSESS_ENC_NODE" \
        --set-fmt-video-out="width=$vev_w,height=$vev_h,pixelformat=NV12" \
        --set-fmt-video="width=$vev_w,height=$vev_h,pixelformat=$vev_fcc" \
        --set-selection-output="target=crop,top=0,left=0,width=$vev_w,height=$vev_h"
    if [ -n "$VEV_SET" ]; then
        set -- "$@" --set-ctrl="$VEV_SET" --get-ctrl="$VEV_GET"
    fi
    set -- "$@" --stream-mmap --stream-out-mmap --stream-from="$vev_in" --stream-to="$vev_out"
    if [ "$vev_mode" = print ]; then
        shell_quote_args "$@"
        return 0
    fi
    vev_tag=$(basename "${vev_log%.log}")
    log_info "[run] [$vev_tag] cmd: $(shell_quote_args "$@") timeout=${VSESS_TIMEOUT}s log=$vev_log"
    printf 'CMD=%s\n' "$(shell_quote_args "$@")" >>"$vev_log"
    rm -f "$vev_log.pid" "$vev_out"
    vev_rc=0
    vev_t0=$(get_monotonic_ms)
    # shellcheck disable=SC2034  # Read by run_with_managed_timeout.
    MANAGED_TIMEOUT_PID_FILE="$vev_log.pid"
    run_with_timeout "$VSESS_TIMEOUT" "$@" >>"$vev_log" 2>&1 || vev_rc=$?
    unset MANAGED_TIMEOUT_PID_FILE
    # shellcheck disable=SC2034  # Read by vsess_session.
    VIDEO_RUN_START_MS=$vev_t0 VIDEO_RUN_MS=$(( $(get_monotonic_ms) - vev_t0 ))
    vev_pid=""
    read -r vev_pid 2>/dev/null <"$vev_log.pid" || vev_pid=""
    vev_sig=$(exit_status_signal_name "$vev_rc") || vev_sig=""
    printf 'END-RUN rc=%s\n' "$vev_rc" >>"$vev_log"
    log_info "[run] [$vev_tag] end: rc=$vev_rc signal=${vev_sig:-none} duration=${VIDEO_RUN_MS}ms pid=${vev_pid:-unknown} stream=$(wc -c <"$vev_out" 2>/dev/null || echo 0) bytes log=$vev_log"
    # --get-ctrl prints "name: value" for each control read back.
    vev_rb=""
    for vev_name in $(printf '%s' "$VEV_GET" | tr ',' ' '); do
        vev_v=$(sed -n "s/^$vev_name: *\([-0-9]*\).*/\1/p" "$vev_log" | head -n 1)
        vev_rb="${vev_rb:+$vev_rb,}$vev_name=${vev_v:-unread}"
    done
    log_info "[controls] [$vev_tag] set: ${VEV_SET:-none} readback: ${vev_rb:-none} not registered, not set: ${VEV_MISSING:-none} frame rate: driver's ${VSESS_ENC_DRIVER_FPS:-unreported} fps (no multiplanar S_PARM in v4l2-ctl)"
    for vev_kv in $(printf '%s' "$VEV_SET" | tr ',' ' '); do
        case ",$vev_rb," in
            *",$vev_kv,"*) ;;
            *) log_warn "[controls] [$vev_tag] ${vev_kv%%=*} set to ${vev_kv#*=} reads back as $(printf '%s\n' ",$vev_rb," | sed -n "s/.*,${vev_kv%%=*}=\([^,]*\),.*/\1/p")" ;;
        esac
    done
    if [ "${VSESS_SESSION_BT:-1}" != 0 ]; then
        coredump_log_exit "$vev_rc" "$vev_pid" "$vev_tag" "$(dirname "$vev_log")" "$vev_log" || true
    fi
    if [ "$vev_rc" -eq 0 ] && [ ! -s "$vev_out" ]; then
        log_fail "[run] [$vev_tag] v4l2-ctl exited 0 but wrote no stream to $vev_out"
        vev_rc=1
    fi
    if [ "$vev_rc" -ne 0 ]; then
        log_file_tail_with_label "$vev_tag-v4l2-ctl" "$vev_log" 20
    fi
    return "$vev_rc"
}

# vsess_worker <dir> <tag> <role> <codec> <w> <h> <frames> <input> <output>
# vsess_session with its output in <dir>/<tag>.run.out and no in-line stack
# lookup, for a background subshell of a concurrent set; the launching shell
# prints the launch line (vsess_run_set) and the end with any backtrace
# (vsess_session_report).
vsess_worker() {
    VSESS_SESSION_BT=0
    vsess_session "$@" >"$1/$2.run.out" 2>&1
}

# vsess_session_report <dir> <tag>
# Print the end of a background session from the launching shell: its rc,
# signal, app duration and app PID, and for a crash its stack through
# coredump_log_exit.
vsess_session_report() {
    vsr_rc=missing vsr_t0=0 vsr_t1=0 vsr_pid=""
    [ -r "$1/$2.status" ] && read -r vsr_rc vsr_t0 vsr_t1 <"$1/$2.status"
    [ -r "$1/$2.log.pid" ] && read -r vsr_pid <"$1/$2.log.pid"
    vsr_sig=$(exit_status_signal_name "$vsr_rc") || vsr_sig=""
    log_info "[session] end tag=$2 rc=$vsr_rc signal=${vsr_sig:-none} duration=$(awk -v a="$vsr_t0" -v b="$vsr_t1" 'BEGIN { printf "%.2f", b - a }')s app_pid=${vsr_pid:-unknown} log=$1/$2.log"
    coredump_log_exit "$vsr_rc" "$vsr_pid" "$2" "$1" "$1/$2.log" || true
}

# vsess_solo <tag> <role> <codec> <w> <h> <frames> <input> <output>
# Run one session alone, in the foreground, with its launch, end, decisive
# error lines and any backtrace on stdout. Returns the session rc.
vsess_solo() {
    log_info "[session] solo $(vsess_session_desc "$@")"
    VSESS_SESSION_BT=1
    vsess_session "$VSESS_DIR" "$@"
    vsess_rc=$?
    if [ "$vsess_rc" -ne 0 ]; then
        # video_run_once printed the error lines of the app already.
        vsess_log_errors "SOLO-$1-app" "$VSESS_DIR/$1.log" 0
    fi
    return "$vsess_rc"
}

# vsess_log_errors <label> <app log> [error lines 1|0]
# Print the decisive error lines (video_log_app_errors, unless the third
# argument is 0), the head and the last lines of a session log and the codec
# kernel log, so a failed session can be read from the console alone.
vsess_log_errors() {
    [ -r "$2" ] || return 0
    if [ "${3:-1}" != 0 ]; then
        video_log_app_errors "$1" "$2"
    fi
    # The buffer negotiation (REQBUFS counts, QUERYBUF, S_FMT) that decides a
    # failed session is logged at the start of the tool log, so print its head
    # as well as its tail, and the codec kernel log of the same moment.
    vl_lines=$(wc -l <"$2" 2>/dev/null | tr -d ' ')
    head -n 30 "$2" >"$2.head" 2>/dev/null || true
    log_file_with_label_escaped "$1-head" "$2.head" 30
    if [ "${vl_lines:-0}" -gt 30 ]; then
        log_file_tail_with_label "$1" "$2" 12
    fi
    if dmesg >"$2.dmesg.all" 2>/dev/null; then
        grep -Ei 'iris|venus|vidc' "$2.dmesg.all" | grep -Evi 'ParseC2SysPacket' | tail -n 15 >"$2.dmesg" 2>/dev/null || true
        if [ -s "$2.dmesg" ]; then
            log_file_with_label_escaped "$1-codec-dmesg" "$2.dmesg" 15
        else
            log_info "$1: dmesg readable but holds no iris/venus/vidc lines (ring buffer may have rotated; lines are not time-filtered to this session)"
        fi
    else
        log_info "$1: dmesg unreadable (dmesg_restrict or no access), no kernel evidence for this session"
    fi
    return 0
}

# The iris_v4l2_test failure that is a client limitation, not a codec
# failure: on the upstream iris driver the lab-staged client cannot query
# its capture buffers right after a successful REQBUFS.
VSESS_CLIENT_LIMIT_RE='VIDIOC_QUERYBUF failed while allocating mmap buf'

# vsess_solo_enc <tag> <codec> <w> <h> <frames> <input> <output>
# Run one encoder alone. When iris_v4l2_test fails with its known client
# limitation (VSESS_CLIENT_LIMIT_RE) and --enc-client is auto, encode the
# same input with v4l2-ctl on the same node, with the same controls read
# back, and use v4l2-ctl for every encoder session of the run. Any other
# failure stays a failure of the encoder. Both outcomes are printed.
vsess_solo_enc() {
    vse_tag=$1 vse_codec=$2
    shift 2
    VIDEO_RUN_MS=0
    if [ "$VSESS_ENC_ENGINE" = v4l2-ctl ]; then
        vsess_solo "$vse_tag" enc "$vse_codec" "$@"
        return $?
    fi
    if vsess_solo "$vse_tag" enc "$vse_codec" "$@"; then
        return 0
    fi
    if ! grep -q "$VSESS_CLIENT_LIMIT_RE" "$VSESS_DIR/$vse_tag.log" 2>/dev/null; then
        log_fail "iris_v4l2_test failed to encode $vse_codec on $VSESS_ENC_NODE at: $(grep -v 'this device is not for video' "$VSESS_DIR/$vse_tag.log.errors" 2>/dev/null | head -n 1 | cut -c1-200). This is not the known client limitation ($VSESS_CLIENT_LIMIT_RE), so no other client is tried"
        return 1
    fi
    # iris_v4l2_test is a lab-staged client; the client limitation above is
    # not a codec failure when another V4L2 client encodes the same input
    # with the same controls on the same node. Both failing stays a FAIL of
    # the encoder.
    if [ "$VSESS_ENC_CLIENT" != auto ]; then
        log_fail "iris_v4l2_test hit its client limitation ($VSESS_CLIENT_LIMIT_RE) and --enc-client $VSESS_ENC_CLIENT forbids the v4l2-ctl fallback"
        return 1
    fi
    if ! command -v v4l2-ctl >/dev/null 2>&1; then
        log_fail "iris_v4l2_test hit its client limitation ($VSESS_CLIENT_LIMIT_RE) and v4l2-ctl is not installed, no second encoder client can tell a client limitation from an encoder failure"
        return 1
    fi
    log_warn "iris_v4l2_test hit its client limitation on $VSESS_ENC_NODE ($VSESS_CLIENT_LIMIT_RE), encoding the same input with v4l2-ctl on the same node"
    vsess_v4l2ctl_rate
    VSESS_ENC_ENGINE=v4l2-ctl
    [ -n "$VSESS_V4L2CTL_CTRLS" ] || vsess_v4l2ctl_controls
    if vsess_solo "$vse_tag-v4l2ctl" enc "$vse_codec" "$@"; then
        log_info "[config] encoder client=v4l2-ctl (fallback): iris_v4l2_test hit its client limitation and v4l2-ctl encoded the same input with the same controls on $VSESS_ENC_NODE, every encoder session of this run uses v4l2-ctl"
        return 0
    fi
    VSESS_ENC_ENGINE=iris_v4l2_test
    log_fail "Both iris_v4l2_test and v4l2-ctl failed to encode $vse_codec on $VSESS_ENC_NODE"
    return 1
}

# vsess_md5 <file>
vsess_md5() {
    md5sum "$1" | cut -d' ' -f1
}

# vsess_free_kb <dir>
vsess_free_kb() {
    df -k "$1" 2>/dev/null | awk 'NR > 1 { v = $4 } END { print v + 0 }'
}

# vsess_frame_kb <WxH>
# Print the size of one NV12 frame of <WxH> in KiB, rounded up.
vsess_frame_kb() {
    printf '%s\n' $(( (${1%x*} * ${1#*x} * 3 / 2 + 1023) / 1024 ))
}

# vsess_need_kb <sessions>
# Print the space in KiB a set of <sessions> needs, following --dec-size and
# --enc-size: the decoder input plus one solo and one output per decoder
# session, the encoder input with its stream and round-trip decode, and 64 MiB
# of logs and streams.
vsess_need_kb() {
    vnk_dec_kb=$(vsess_frame_kb "$VSESS_DEC_SIZE")
    vnk_enc_kb=$(vsess_frame_kb "$VSESS_ENC_SIZE")
    printf '%s\n' $(( VSESS_HD_FRAMES * vnk_dec_kb * (($1 + 1) / 2 + 2) + VSESS_FRAMES * vnk_enc_kb * 3 + 65536 ))
}

# vsess_prepare <sessions>
# Generate the inputs and the solo references of the decoder codecs of the
# run (VSESS_DEC_CODECS). Finishes FAIL when a solo session fails, since no
# concurrency result is meaningful then. Creates in720.yuv and
# ref1080.<codec> in VSESS_DIR and the md5 of each solo decode in
# VSESS_REF_H264 and, when HEVC decodes, VSESS_REF_HEVC. Finishes SKIP when
# the space of vsess_need_kb is not free.
vsess_prepare() {
    vp_need=$(vsess_need_kb "$1")
    vp_free=$(vsess_free_kb "$VSESS_DIR")
    if [ "$vp_free" -lt "$vp_need" ]; then
        test_result_finish SKIP "Only ${vp_free} KiB free under $VSESS_DIR, the generated inputs and solo references need about ${vp_need} KiB, free space or lower --frames and --hd-frames"
    fi
    vsess_client - yuv --out "$VSESS_DIR/in720.yuv" --size "$VSESS_ENC_SIZE" --frames "$VSESS_FRAMES" ||
        test_result_finish FAIL "Cannot generate the $VSESS_ENC_SIZE input"
    vsess_client - yuv --out "$VSESS_DIR/in1080.yuv" --size "$VSESS_DEC_SIZE" --frames "$VSESS_HD_FRAMES" ||
        test_result_finish FAIL "Cannot generate the $VSESS_DEC_SIZE input"
    vp_w=${VSESS_DEC_SIZE%x*}
    vp_h=${VSESS_DEC_SIZE#*x}
    VSESS_REF_HEVC=""
    # shellcheck disable=SC2086  # A word list of codec names.
    for vp_codec in ${VSESS_DEC_CODECS:-h264}; do
        vsess_solo_enc "gen-$vp_codec" "$vp_codec" "$vp_w" "$vp_h" "$VSESS_HD_FRAMES" \
            "$VSESS_DIR/in1080.yuv" "$VSESS_DIR/ref1080.$vp_codec" ||
            test_result_finish FAIL "Solo $vp_codec encode of the $VSESS_DEC_SIZE reference stream failed, see $VSESS_DIR/gen-$vp_codec.log"
        [ -s "$VSESS_DIR/ref1080.$vp_codec" ] ||
            test_result_finish FAIL "Solo $vp_codec encode wrote no stream to $VSESS_DIR/ref1080.$vp_codec"
        vsess_solo "ref-$vp_codec" dec "$vp_codec" "$vp_w" "$vp_h" "$VSESS_HD_FRAMES" \
            "$VSESS_DIR/ref1080.$vp_codec" "$VSESS_DIR/ref-$vp_codec.yuv" ||
            test_result_finish FAIL "Solo $vp_codec decode of the reference stream failed, see $VSESS_DIR/ref-$vp_codec.log"
        vp_md5=$(vsess_md5 "$VSESS_DIR/ref-$vp_codec.yuv")
        vsess_frames_ok "$VSESS_DIR/ref-$vp_codec.yuv" "$vp_w" "$vp_h" "$VSESS_HD_FRAMES" ||
            test_result_finish FAIL "Solo $vp_codec reference decode has the wrong frame count: $VSESS_FRAMES_MSG"
        log_info "Solo $vp_codec reference: stream=$(wc -c <"$VSESS_DIR/ref1080.$vp_codec") bytes frames=$VSESS_HD_FRAMES yuv_md5=$vp_md5"
        if [ "$vp_codec" = hevc ]; then
            VSESS_REF_HEVC=$vp_md5
        else
            VSESS_REF_H264=$vp_md5
        fi
        rm -f "$VSESS_DIR/ref-$vp_codec.yuv"
    done
    rm -f "$VSESS_DIR/in1080.yuv"
}

# vsess_frames_ok <yuv> <w> <h> <expected-frames>
# Return 0 when the NV12 file holds exactly the expected frames, else set
# VSESS_FRAMES_MSG to the measured values and return 1.
vsess_frames_ok() {
    vfo_size=$(wc -c <"$1" 2>/dev/null || echo 0)
    vfo_fsz=$(($2 * $3 * 3 / 2))
    VSESS_FRAMES_MSG="size=$vfo_size bytes frame=$vfo_fsz bytes frames=$((vfo_size / vfo_fsz)) remainder=$((vfo_size % vfo_fsz)) expected=$4"
    [ "$vfo_size" -gt 0 ] && [ "$((vfo_size % vfo_fsz))" -eq 0 ] && [ "$((vfo_size / vfo_fsz))" -eq "$4" ]
}

# vsess_client <output-file|-> <client arguments>
# Run the bundled client video_session_client.py with its output in
# <output-file> ("-" keeps it on stdout), bounded by VSESS_CLIENT_DEADLINE
# seconds (a hang guard far above any normal run). The exact command line is
# printed before it starts and its exit status, signal, duration and PID
# after it ends; a crash gets its stack through coredump_log_exit, unless
# VSESS_CLIENT_BT=0, which leaves that to the caller with VSESS_CLIENT_RC and
# VSESS_CLIENT_PID. Returns the client exit status, 124 when the bound
# stopped it.
vsess_client() {
    vc_out=$1
    shift
    vc_py=$(command -v python3 2>/dev/null) || vc_py=python3
    if [ "$vc_out" = - ]; then
        log_info "[client] cmd: $(shell_quote_args "$vc_py" "$VSESS_CLIENT" "$@")"
    else
        log_info "[client] cmd: $(shell_quote_args "$vc_py" "$VSESS_CLIENT" "$@") >$(shell_quote_args "$vc_out") 2>&1"
    fi
    vc_dir=${VSESS_OUT:-$PWD}
    vc_pidf="$vc_dir/client-$1.pid"
    rm -f "$vc_pidf"
    vc_t0=$(get_monotonic_ms)
    vc_rc=0
    # shellcheck disable=SC2034  # Read by run_with_managed_timeout.
    MANAGED_TIMEOUT_PID_FILE="$vc_pidf"
    if [ "$vc_out" = - ]; then
        run_with_timeout "$VSESS_CLIENT_DEADLINE" "$vc_py" "$VSESS_CLIENT" "$@" || vc_rc=$?
    else
        run_with_timeout "$VSESS_CLIENT_DEADLINE" "$vc_py" "$VSESS_CLIENT" "$@" >"$vc_out" 2>&1 || vc_rc=$?
    fi
    unset MANAGED_TIMEOUT_PID_FILE
    vc_pid=""
    read -r vc_pid 2>/dev/null <"$vc_pidf" || vc_pid=""
    vc_sig=$(exit_status_signal_name "$vc_rc") || vc_sig=""
    log_info "[client] end: $1 rc=$vc_rc signal=${vc_sig:-none} duration=$(( $(get_monotonic_ms) - vc_t0 ))ms pid=${vc_pid:-unknown}"
    VSESS_CLIENT_RC=$vc_rc VSESS_CLIENT_PID=$vc_pid
    if [ "${VSESS_CLIENT_BT:-1}" != 0 ]; then
        coredump_log_exit "$vc_rc" "$vc_pid" "client-$1" "$vc_dir" || true
    fi
    return "$vc_rc"
}

# vsess_node_client <output-file> <sessions|openprobe> <arguments>
# Run a session command of the bundled client on the nodes found at
# bootstrap, so it need not open every node again while sessions hold the
# driver at its limit (the open of a node is refused there, which hid every
# node), with the decoder codecs vsess_detect_config chose.
vsess_node_client() {
    vnc_out=$1 vnc_cmd=$2
    shift 2
    for vnc_spec in $VSESS_NODE_SPECS; do
        set -- "$@" --node "$vnc_spec"
    done
    vsess_client "$vnc_out" "$vnc_cmd" "$@" --dec-codecs "$(printf '%s' "${VSESS_DEC_CODECS:-hevc h264}" | tr ' ' ',')"
}

# vsess_sessions_client <output-file> <sessions arguments>
vsess_sessions_client() {
    vsc_out=$1
    shift
    vsess_node_client "$vsc_out" sessions "$@"
}

# vsess_safety_bound
# Set VSESS_SAFETY_BOUND, the generic bound of an automatic session search:
# 256 sessions, lowered to the open-file limit minus 64. It
# only keeps a driver without any limit from exhausting the descriptors, it
# is not a codec or SoC value.
vsess_safety_bound() {
    VSESS_SAFETY_BOUND=256
    # The soft limit of a child of this shell, which the client inherits.
    vsb_nofile=$(awk '/^Max open files/ { print $4 }' /proc/self/limits 2>/dev/null) || vsb_nofile=""
    VSESS_NOFILE=${vsb_nofile:-unknown}
    if vsess_is_uint "$vsb_nofile" 1 999999 && [ $((vsb_nofile - 64)) -lt "$VSESS_SAFETY_BOUND" ]; then
        VSESS_SAFETY_BOUND=$((vsb_nofile - 64))
    fi
    [ "$VSESS_SAFETY_BOUND" -ge 2 ] || VSESS_SAFETY_BOUND=2
}

# vsess_find_cap
# Set VSESS_CAP, the most sessions the mixed search may open, and
# VSESS_CAP_SOURCE. With --max-sessions N it is N (source cli). With auto it
# is the instance cap of the driver: the codec nodes are opened alone (no
# format, no buffers) until an open is refused, bounded by the generic
# VSESS_SAFETY_BOUND (source detected, or the safety bound when no open is
# refused). Finishes FAIL when the probe cannot run or no open is accepted.
vsess_find_cap() {
    if [ "$VSESS_MAX_SESSIONS" != auto ]; then
        VSESS_CAP=$VSESS_MAX_SESSIONS
        VSESS_CAP_SOURCE="cli --max-sessions $VSESS_MAX_SESSIONS"
        log_info "[config] session search cap=$VSESS_CAP source=cli (--max-sessions overrides the detection, no open-only probe)"
        return 0
    fi
    vsess_safety_bound
    log_info "[config] open-only probe bound=$VSESS_SAFETY_BOUND sessions: a generic safety bound (256, or the open-file limit $VSESS_NOFILE minus 64), not a codec or SoC value"
    vfc_rc=0
    vsess_node_client "$VSESS_OUT/openprobe.log" openprobe --max "$VSESS_SAFETY_BOUND" \
        --dec-size "$VSESS_DEC_SIZE" --enc-size "$VSESS_ENC_SIZE" || vfc_rc=$?
    log_file_with_label OPENPROBE "$VSESS_OUT/openprobe.log" 10
    vfc_line=$(grep '^OPENCAP ' "$VSESS_OUT/openprobe.log" | tail -n 1)
    vfc_n=$(printf '%s\n' "$vfc_line" | sed -n 's/.* accepted=\([0-9]*\).*/\1/p')
    case "$vfc_rc:$vfc_line" in
        "0:OPENCAP status=refused "*)
            VSESS_OPEN_CAP=$vfc_n
            VSESS_CAP=$vfc_n
            VSESS_CAP_SOURCE="detected, open-only probe: open $((vfc_n + 1)) refused $(printf '%s\n' "$vfc_line" | sed -n 's/.*\(stage=[^ ]* errno=[^ ]*\).*/\1/p')"
            ;;
        "0:OPENCAP status=no_limit "*)
            VSESS_OPEN_CAP=""
            VSESS_CAP=$VSESS_SAFETY_BOUND
            VSESS_CAP_SOURCE="safety bound, the driver refused no open up to $VSESS_SAFETY_BOUND, its limit is a resource limit"
            ;;
        *)
            test_result_finish FAIL "The open-only probe of the codec nodes did not run, client rc=$vfc_rc: ${vfc_line:-no OPENCAP line}, see $VSESS_OUT/openprobe.log"
            ;;
    esac
    if [ "${vfc_n:-0}" -lt 1 ]; then
        test_result_finish FAIL "The driver refused the first open of the codec nodes ($vfc_line), no session can start, see $VSESS_OUT/openprobe.log"
    fi
    log_info "[config] session search cap=$VSESS_CAP source=$VSESS_CAP_SOURCE"
}

# vsess_discover
# Open mixed sessions until the driver refuses, up to VSESS_CAP (found once
# by vsess_find_cap), then require one more refusal while the held sessions
# still stream. Sets VSESS_LIMIT and VSESS_REFUSAL (stage and errno).
# Returns 0 when a limit was found and the held sessions were unaffected, 1
# when the client reported a failed check, 2 when no session was refused up
# to the cap.
vsess_discover() {
    [ -n "$VSESS_CAP" ] || vsess_find_cap
    vd_rc=0
    vsess_sessions_client "$VSESS_OUT/discover.log" --max "$VSESS_CAP" --over 1 \
        --dec-size "$VSESS_DEC_SIZE" --enc-size "$VSESS_ENC_SIZE" || vd_rc=$?
    log_file_with_label DISCOVER "$VSESS_OUT/discover.log" 60
    VSESS_LIMIT=$(sed -n 's/^RESULT .* accepted=\([0-9]*\).*/\1/p' "$VSESS_OUT/discover.log" | tail -n 1)
    VSESS_LIMIT=${VSESS_LIMIT:-0}
    VSESS_REFUSAL=$(sed -n 's/^SESSION .* state=refused \(stage=.*\)/\1/p' "$VSESS_OUT/discover.log" | head -n 1)
    return "$vd_rc"
}

# vsess_limit_or_finish
# Discover the session limit with the mixed workload and finish SKIP or FAIL
# when none can be proven. Prints the detected limit, the refusal at it (the
# expected result, not a failure) and where the search cap came from. Sets
# VSESS_LIMIT and VSESS_REFUSAL.
vsess_limit_or_finish() {
    lof_rc=0
    vsess_discover || lof_rc=$?
    case "$lof_rc" in
        0)
            ;;
        2)
            case "$VSESS_CAP_SOURCE" in
                cli*) test_result_finish SKIP "The driver accepted $VSESS_LIMIT mixed sessions without a refusal up to the operator cap --max-sessions=$VSESS_MAX_SESSIONS, raise it or use auto, see $VSESS_OUT/discover.log" ;;
                *) test_result_finish SKIP "The driver accepted $VSESS_LIMIT mixed sessions without a refusal up to the search cap $VSESS_CAP ($VSESS_CAP_SOURCE), so no limit can be shown, see $VSESS_OUT/discover.log" ;;
            esac
            ;;
        *)
            test_result_record FAIL "Session limit search reported a failed check after $VSESS_LIMIT accepted sessions: $(grep '^RESULT' "$VSESS_OUT/discover.log" | tail -n 1)"
            ;;
    esac
    if [ "$VSESS_LIMIT" -lt 1 ]; then
        test_result_finish FAIL "The very first session was refused (${VSESS_REFUSAL:-no refusal line}), the codec cannot start any session, see $VSESS_OUT/discover.log"
    fi
    log_info "Session limit=$VSESS_LIMIT source=detected (mixed workload, search cap $VSESS_CAP from $VSESS_CAP_SOURCE), session $((VSESS_LIMIT + 1)) refused at ${VSESS_REFUSAL:-unknown}: the expected refusal at the limit"
}

# vsess_count_codec_fds
# Print the number of open file descriptors of the codec nodes across all processes.
vsess_count_codec_fds() {
    vccf_nodes=$(sed -n 's/^NODE \([^ ]*\) .*/\1/p' "$VSESS_OUT/nodes.log")
    vccf_n=0
    for vccf_fd in /proc/[0-9]*/fd/*; do
        [ -L "$vccf_fd" ] || continue
        vccf_t=$(readlink "$vccf_fd" 2>/dev/null) || continue
        for vccf_node in $vccf_nodes; do
            if [ "$vccf_t" = "$vccf_node" ]; then
                vccf_n=$((vccf_n + 1))
            fi
        done
    done
    printf '%s\n' "$vccf_n"
}

# vsess_kill_workers
# Stop every worker still running. Safe to call twice.
vsess_kill_workers() {
    for vkw_pid in $VSESS_PIDS; do
        kill "$vkw_pid" 2>/dev/null || true
    done
    VSESS_PIDS=""
}

# vsess_alive_count <dir> <n>
# Print how many of sessions s0..s<n-1> have not written a status yet.
vsess_alive_count() {
    vac_a=0
    vac_i=0
    while [ "$vac_i" -lt "$2" ]; do
        [ -f "$1/s$vac_i.status" ] || vac_a=$((vac_a + 1))
        vac_i=$((vac_i + 1))
    done
    printf '%s\n' "$vac_a"
}

# vsess_failed_session <dir> <n>
# Print "s<i> rc=<rc>" of the first of sessions s0..s<n-1> that ended with a
# non-zero status. A status file not written completely yet counts as running.
# Returns 1 when none did.
vsess_failed_session() {
    vfs_i=0
    while [ "$vfs_i" -lt "$2" ]; do
        vfs_rc=""
        if [ -r "$1/s$vfs_i.status" ] && read -r vfs_rc vfs_t0 vfs_t1 <"$1/s$vfs_i.status" && [ -n "$vfs_t1" ]; then
            if [ "$vfs_rc" != 0 ]; then
                printf 's%s rc=%s\n' "$vfs_i" "$vfs_rc"
                return 0
            fi
        fi
        vfs_i=$((vfs_i + 1))
    done
    return 1
}

# vsess_set_io <index> <dir>
# Set P_ROLE, P_CODEC, P_W, P_H and the input (vrs_in), frame count (vrs_fr)
# and output (vrs_out) of session <index> of a set in <dir>.
vsess_set_io() {
    vsess_plan "$1"
    if [ "$P_ROLE" = dec ]; then
        vrs_in="$VSESS_DIR/ref1080.$P_CODEC"
        vrs_fr=$VSESS_HD_FRAMES
        vrs_out="$2/s$1.yuv"
    else
        vrs_in="$VSESS_DIR/in720.yuv"
        vrs_fr=$VSESS_FRAMES
        vrs_out="$2/s$1.bit"
    fi
}

# vsess_run_set <n> <dir> <probe 0|1>
# Start <n> mixed sessions together, wait until every one is streaming
# (its output file has data), optionally start more sessions through the
# client while they all run, then wait for all. Sets VSESS_PROBE (accepted,
# refused, inconclusive, session_failed or error), VSESS_PROBE_INFO and, for
# a refusal, VSESS_PROBE_EXTRA (client sessions accepted next to the <n>
# before it) and VSESS_PROBE_INDEX (the 1-based index of the refused one).
# Returns 0 when the set ran to the end, 3 when a session finished cleanly
# before the probe finished, so a refusal cannot be told from a session that
# simply had capacity, and 4 when a session at or below the limit failed
# before or during the probe (a FAIL of the set, not a reason to retry).
vsess_run_set() {
    vrs_n=$1 vrs_dir=$2 vrs_probe=$3
    mkdir -p "$vrs_dir" || return 1
    rm -f "$vrs_dir"/s*.status "$vrs_dir"/s*.log.pid
    VSESS_PIDS=""
    VSESS_PROBE=none
    VSESS_PROBE_INFO=""
    VSESS_PROBE_EXTRA=0
    VSESS_PROBE_INDEX=0
    vrs_i=0
    while [ "$vrs_i" -lt "$vrs_n" ]; do
        vsess_set_io "$vrs_i" "$vrs_dir"
        rm -f "$vrs_out"
        vsess_worker "$vrs_dir" "s$vrs_i" "$P_ROLE" "$P_CODEC" "$P_W" "$P_H" "$vrs_fr" "$vrs_in" "$vrs_out" &
        VSESS_PIDS="$VSESS_PIDS $!"
        vrs_i=$((vrs_i + 1))
    done
    # The launch lines are printed once every session is started, so the
    # printing does not spread the starts; the app PID is known inside the
    # worker only and is printed with the session end.
    vrs_i=0
    for vrs_pid in $VSESS_PIDS; do
        vsess_set_io "$vrs_i" "$vrs_dir"
        if [ "$P_ROLE" = enc ] && [ "$VSESS_ENC_ENGINE" = v4l2-ctl ]; then
            vrs_cmd=$(vsess_enc_v4l2ctl "$vrs_dir/s$vrs_i.log" "$P_W" "$P_H" "$P_CODEC" "$vrs_in" "$vrs_out" print)
        else
            vrs_cmd=$(shell_quote_args "$VIDEO_APP" --config "$vrs_dir/s$vrs_i.json" --loglevel "${LOGLEVEL:-15}")
        fi
        log_info "[session] launch order=$vrs_i worker_pid=$vrs_pid $(vsess_session_desc "s$vrs_i" "$P_ROLE" "$P_CODEC" "$P_W" "$P_H" "$vrs_fr" "$vrs_in" "$vrs_out") cmd: $vrs_cmd timeout=${VSESS_TIMEOUT}s log=$vrs_dir/s$vrs_i.log"
        vrs_i=$((vrs_i + 1))
    done
    vrs_deadline=$(( $(vsess_now | cut -d. -f1) + VSESS_TIMEOUT ))
    while :; do
        vrs_up=0
        vrs_i=0
        while [ "$vrs_i" -lt "$vrs_n" ]; do
            vsess_plan "$vrs_i"
            if [ "$P_ROLE" = dec ]; then
                vrs_f="$vrs_dir/s$vrs_i.yuv"
            else
                vrs_f="$vrs_dir/s$vrs_i.bit"
            fi
            if [ -s "$vrs_f" ] || [ -f "$vrs_dir/s$vrs_i.status" ]; then
                vrs_up=$((vrs_up + 1))
            fi
            vrs_i=$((vrs_i + 1))
        done
        [ "$vrs_up" -ge "$vrs_n" ] && break
        [ "$(vsess_now | cut -d. -f1)" -ge "$vrs_deadline" ] && break
        video_usleep 0.2
    done
    log_info "Set of $vrs_n sessions: $vrs_up streaming or finished, $(vsess_alive_count "$vrs_dir" "$vrs_n") still running before the probe"
    vrs_ret=0
    if [ "$vrs_probe" -eq 1 ]; then
        if vrs_bad=$(vsess_failed_session "$vrs_dir" "$vrs_n"); then
            VSESS_PROBE=session_failed
            VSESS_PROBE_INFO="session $vrs_bad ended with a failure before the probe started"
            vrs_ret=4
        elif [ "$(vsess_alive_count "$vrs_dir" "$vrs_n")" -lt "$vrs_n" ]; then
            VSESS_PROBE=inconclusive
            VSESS_PROBE_INFO="a session ended before the probe started"
            vrs_ret=3
        else
            vrs_prc=0
            # A cap refuses at open, so one more session proves it. A limit
            # that the driver derives from resources (a refusal at S_FMT,
            # REQBUFS or STREAMON) depends on the buffers each client holds,
            # which differ between the idle discovery sessions and the real
            # streams: keep adding sessions up to the cap until one is refused.
            vrs_more=1
            case "$VSESS_REFUSAL" in
                stage=open*) ;;
                *) vrs_more=$((VSESS_CAP + 1 - vrs_n)) ;;
            esac
            [ "$vrs_more" -ge 1 ] || vrs_more=1
            log_info "Probe: adding up to $vrs_more session(s) after the $vrs_n running ones, discovery refusal was ${VSESS_REFUSAL:-unknown}"
            # The state of the set is read the moment the probe ends; a
            # crash stack of the probe client is looked up only after that.
            VSESS_CLIENT_BT=0
            vsess_sessions_client "$vrs_dir/probe.log" --count "$vrs_more" --start-index "$vrs_n" \
                --dec-size "$VSESS_DEC_SIZE" --enc-size "$VSESS_ENC_SIZE" || vrs_prc=$?
            VSESS_CLIENT_BT=1
            vrs_alive=$(vsess_alive_count "$vrs_dir" "$vrs_n")
            vrs_bad_rc=0
            vrs_bad=$(vsess_failed_session "$vrs_dir" "$vrs_n") || vrs_bad_rc=$?
            log_file_with_label PROBE "$vrs_dir/probe.log" 40
            coredump_log_exit "$VSESS_CLIENT_RC" "$VSESS_CLIENT_PID" client-sessions "$vrs_dir" || true
            if [ "$vrs_bad_rc" -eq 0 ]; then
                VSESS_PROBE=session_failed
                VSESS_PROBE_INFO="session $vrs_bad ended with a failure while the probe ran"
                vrs_ret=4
            elif [ "$vrs_alive" -lt "$vrs_n" ]; then
                VSESS_PROBE=inconclusive
                VSESS_PROBE_INFO="only $vrs_alive of $vrs_n sessions were still running after the probe"
                vrs_ret=3
            elif grep -q '^RESULT status=refused_below_count' "$vrs_dir/probe.log"; then
                VSESS_PROBE=refused
                VSESS_PROBE_INFO=$(sed -n 's/^RESULT .*\(stage=.*\)/\1/p' "$vrs_dir/probe.log" | head -n 1)
                vrs_extra=$(sed -n 's/^RESULT status=refused_below_count accepted=\([0-9]*\) .*/\1/p' "$vrs_dir/probe.log" | head -n 1)
                VSESS_PROBE_EXTRA=${vrs_extra:-0}
                VSESS_PROBE_INDEX=$((vrs_n + VSESS_PROBE_EXTRA + 1))
                if [ "$VSESS_PROBE_EXTRA" -gt 0 ]; then
                    VSESS_PROBE_INFO="$VSESS_PROBE_INFO after $VSESS_PROBE_EXTRA client sessions were accepted next to the $vrs_n real ones (discovery refused at ${VSESS_REFUSAL:-unknown})"
                fi
            elif [ "$vrs_prc" -eq 0 ] && grep -q '^RESULT status=ok' "$vrs_dir/probe.log"; then
                VSESS_PROBE=accepted
                VSESS_PROBE_INFO="$vrs_more session(s) were opened, formatted, given buffers and started with no refusal up to the cap of $VSESS_CAP ($VSESS_CAP_SOURCE)"
            else
                VSESS_PROBE=error
                VSESS_PROBE_INFO="client rc=$vrs_prc, see $vrs_dir/probe.log"
            fi
        fi
    fi
    for vrs_pid in $VSESS_PIDS; do
        wait "$vrs_pid" || true
    done
    VSESS_PIDS=""
    vrs_i=0
    while [ "$vrs_i" -lt "$vrs_n" ]; do
        vsess_session_report "$vrs_dir" "s$vrs_i"
        vrs_i=$((vrs_i + 1))
    done
    return "$vrs_ret"
}

# vsess_admission_refused <dir> <n>
# Return 0 when every failed session of a finished set of <n> in <dir> was
# refused at admission (buffer allocation or stream start) and wrote no
# output, while at least one other session ran: iris_v4l2_test logs
# "reqBufs failed ... count N" with N > 0 or "streamon failed" without its
# client limitation, v4l2-ctl logs REQBUFS, CREATE_BUFS or STREAMON with
# ENOMEM or EBUSY. Sets VSESS_ADMIT_INFO (the refused sessions with their
# line) and VSESS_ADMIT_COUNT.
vsess_admission_refused() {
    VSESS_ADMIT_INFO="" VSESS_ADMIT_COUNT=0
    var_ok=0
    var_i=0
    while [ "$var_i" -lt "$2" ]; do
        var_rc=missing
        [ -r "$1/s$var_i.status" ] && read -r var_rc var_t0 var_t1 <"$1/s$var_i.status"
        if [ "$var_rc" = 0 ]; then
            var_ok=$((var_ok + 1))
            var_i=$((var_i + 1))
            continue
        fi
        vsess_plan "$var_i"
        if [ "$P_ROLE" = dec ]; then var_out="$1/s$var_i.yuv"; else var_out="$1/s$var_i.bit"; fi
        [ -s "$var_out" ] && return 1
        grep -q "$VSESS_CLIENT_LIMIT_RE" "$1/s$var_i.log" 2>/dev/null && return 1
        var_line=$(grep -E 'reqBufs failed for type [0-9]+, count [1-9]|streamon failed|VIDIOC_(REQBUFS|CREATE_BUFS|STREAMON).*(Cannot allocate memory|Device or resource busy)' "$1/s$var_i.log" 2>/dev/null | head -n 1)
        [ -n "$var_line" ] || return 1
        VSESS_ADMIT_COUNT=$((VSESS_ADMIT_COUNT + 1))
        VSESS_ADMIT_INFO="${VSESS_ADMIT_INFO:+$VSESS_ADMIT_INFO; }s$var_i ($P_ROLE $P_CODEC) rc=$var_rc: $(printf '%s' "$var_line" | cut -c1-120)"
        var_i=$((var_i + 1))
    done
    [ "$VSESS_ADMIT_COUNT" -gt 0 ] && [ "$var_ok" -gt 0 ]
}

# vsess_settle_set <dir> <judge 0|1>
# Find the session limit of the real mixed streams and leave the judged set
# of it in VSESS_SET_DIR. A limit from a refusal at open is the instance cap
# of the driver, the same for every session, so one set at it with one more
# session proves it (with <judge> 0 nothing runs then). A limit from a
# refusal at S_FMT, REQBUFS or STREAMON comes from the idle discovery
# sessions, which hold other resources than the real streams: while the
# client sessions opened next to a running real set are refused only after
# some were accepted, the real set is raised by those and run again, at most
# VSESS_GROW_ROUNDS times (a generic bound) and within the search cap and the
# free space, so the judged set is the largest real one the driver runs next
# to a refusal. A raised set in which real sessions were refused at
# admission (vsess_admission_refused) while the others ran ends the search at
# the set before it; when that happens to the first set (the real streams
# hold more than the idle discovery sessions), the set is lowered to the
# sessions that were admitted and run again, within the same round bound,
# and is not raised afterwards; when admission refusals outlast the round
# bound, the last admitted count is kept and the status is 3 (inconclusive). Sets VSESS_IDLE_LIMIT (the discovery limit), VSESS_LIMIT
# (the real sessions of the judged set), VSESS_SET_DIR, VSESS_SET_ROUNDS and
# the VSESS_PROBE* state of the judged set, VSESS_PROBE=no_refusal when no
# client session was refused up to the search cap. Returns the vsess_run_set
# status of the judged set.
vsess_settle_set() {
    vst_base=$1 vst_judge=$2
    VSESS_IDLE_LIMIT=${VSESS_IDLE_LIMIT:-$VSESS_LIMIT}
    case "$VSESS_REFUSAL" in
        stage=open*)
            VSESS_SET_ROUNDS=1
            VSESS_SET_DIR="$vst_base/r1"
            if [ "$vst_judge" -eq 0 ]; then
                log_info "[limit] limit=$VSESS_LIMIT from a refusal at open (${VSESS_REFUSAL}): the instance cap, the same for the real streams"
                return 0
            fi
            vst_rc=0
            vsess_run_set "$VSESS_LIMIT" "$VSESS_SET_DIR" 1 || vst_rc=$?
            return "$vst_rc"
            ;;
    esac
    log_info "[limit] discovery limit=$VSESS_IDLE_LIMIT from a refusal at ${VSESS_REFUSAL:-unknown} with idle sessions (4 buffers per queue): raising a real set while client sessions opened next to it are accepted, at most $VSESS_GROW_ROUNDS rounds (a generic bound) and the search cap $VSESS_CAP"
    vst_n=$VSESS_LIMIT
    vst_round=1
    vst_prev_dir=""
    vst_down=""
    while :; do
        vst_dir="$vst_base/r$vst_round"
        rm -rf "$vst_dir"
        vst_rc=0
        vsess_run_set "$vst_n" "$vst_dir" 1 || vst_rc=$?
        if [ "$vst_rc" -eq 4 ] && [ -n "$vst_prev_dir" ] && vsess_admission_refused "$vst_dir" "$vst_n"; then
            log_info "[limit] round $vst_round: $VSESS_ADMIT_COUNT of $vst_n real sessions were refused at admission while the others ran ($VSESS_ADMIT_INFO): the real streams hold more than the client sessions, the limit stays the $vst_prev_n real sessions of round $((vst_round - 1))"
            VSESS_PROBE=$vst_prev_probe VSESS_PROBE_INFO="$vst_prev_info; a raised set of $vst_n real sessions had $VSESS_ADMIT_COUNT refused at admission ($VSESS_ADMIT_INFO)"
            VSESS_PROBE_EXTRA=$vst_prev_extra VSESS_PROBE_INDEX=$vst_prev_index
            VSESS_LIMIT=$vst_prev_n VSESS_SET_DIR=$vst_prev_dir VSESS_SET_ROUNDS=$vst_round
            rm -rf "$vst_dir"
            return 0
        fi
        if [ "$vst_rc" -eq 4 ] && [ -z "$vst_prev_dir" ] && vsess_admission_refused "$vst_dir" "$vst_n"; then
            vst_low=$((vst_n - VSESS_ADMIT_COUNT))
            if [ "$vst_round" -lt "$VSESS_GROW_ROUNDS" ] && [ "$vst_low" -ge 1 ]; then
                log_info "[limit] round $vst_round: $VSESS_ADMIT_COUNT of $vst_n real sessions were refused at admission while the others ran ($VSESS_ADMIT_INFO): the real streams hold more than the idle discovery sessions, lowering the real set to the $vst_low admitted (round $((vst_round + 1)) of at most $VSESS_GROW_ROUNDS)"
                vst_down="${vst_down:+$vst_down; }round $vst_round: $VSESS_ADMIT_COUNT of $vst_n real sessions refused at admission ($VSESS_ADMIT_INFO)"
                rm -rf "$vst_dir"
                vst_n=$vst_low
                vst_round=$((vst_round + 1))
                continue
            fi
            if [ "$vst_low" -ge 1 ]; then
                # The generic round bound is used up while real sessions are
                # still refused only at admission: not a session failure, the
                # last admitted count is kept and the set is not judged.
                VSESS_LIMIT=$vst_low VSESS_SET_DIR=$vst_dir VSESS_SET_ROUNDS=$vst_round
                VSESS_PROBE=inconclusive
                VSESS_PROBE_INFO="real sessions were still refused at admission after $vst_round rounds (the generic bound VSESS_GROW_ROUNDS=$VSESS_GROW_ROUNDS): ${vst_down:+$vst_down; }round $vst_round: $VSESS_ADMIT_COUNT of $vst_n refused ($VSESS_ADMIT_INFO); the last admitted count $vst_low is kept"
                log_info "[limit] $VSESS_PROBE_INFO"
                return 3
            fi
        fi
        VSESS_SET_DIR=$vst_dir VSESS_SET_ROUNDS=$vst_round
        if [ -n "$vst_down" ]; then
            VSESS_PROBE_INFO="$VSESS_PROBE_INFO; real set lowered from the discovery limit $VSESS_IDLE_LIMIT: $vst_down"
        fi
        if [ "$vst_rc" -eq 3 ] && [ -n "$vst_prev_dir" ]; then
            # Not proven: a retry starts from the last proven real set.
            VSESS_LIMIT=$vst_prev_n
            rm -rf "$vst_prev_dir"
            return 3
        fi
        VSESS_LIMIT=$vst_n
        if [ -n "$vst_prev_dir" ]; then
            rm -rf "$vst_prev_dir"
        fi
        [ "$vst_rc" -eq 0 ] || return "$vst_rc"
        if [ "$VSESS_PROBE" = accepted ]; then
            VSESS_PROBE=no_refusal
            VSESS_PROBE_INFO="no client session was refused next to $vst_n real ones up to the search cap $VSESS_CAP ($VSESS_CAP_SOURCE): $VSESS_PROBE_INFO"
            return 0
        fi
        if [ "$VSESS_PROBE" != refused ] || [ "$VSESS_PROBE_EXTRA" -eq 0 ]; then
            log_info "[limit] round $vst_round: limit=$vst_n real sessions, session $VSESS_PROBE_INDEX refused next to them"
            return 0
        fi
        if [ -n "$vst_down" ]; then
            log_info "[limit] round $vst_round: limit=$vst_n real sessions (lowered, not raised again), $VSESS_PROBE_EXTRA client sessions accepted next to them, session $VSESS_PROBE_INDEX refused"
            return 0
        fi
        vst_next=$((vst_n + VSESS_PROBE_EXTRA))
        vst_free=$(vsess_free_kb "$vst_base")
        vst_need=$(( $(vsess_need_kb "$vst_next") + $(vsess_need_kb "$vst_n") ))
        if [ "$vst_round" -ge "$VSESS_GROW_ROUNDS" ] || [ "$vst_next" -gt "$VSESS_CAP" ] || [ "$vst_free" -lt "$vst_need" ]; then
            log_info "[limit] round $vst_round: $VSESS_PROBE_EXTRA client sessions were accepted next to $vst_n real ones, no further round (rounds $vst_round of $VSESS_GROW_ROUNDS, cap $VSESS_CAP, free ${vst_free} KiB of ${vst_need} KiB needed): the judged set is $vst_n real plus $VSESS_PROBE_EXTRA client sessions, session $VSESS_PROBE_INDEX refused"
            return 0
        fi
        log_info "[limit] round $vst_round: $VSESS_PROBE_EXTRA client sessions were accepted next to $vst_n real ones before session $VSESS_PROBE_INDEX was refused, raising the real set to $vst_next"
        vst_prev_n=$vst_n vst_prev_dir=$vst_dir vst_prev_probe=$VSESS_PROBE vst_prev_info=$VSESS_PROBE_INFO
        vst_prev_extra=$VSESS_PROBE_EXTRA vst_prev_index=$VSESS_PROBE_INDEX
        vst_n=$vst_next
        vst_round=$((vst_round + 1))
    done
}

# vsess_settle_or_finish <dir>
# vsess_settle_set for a suite that loads the real set at its limit: finishes
# FAIL when a real session failed while the limit was found (the set at or
# below the limit must run), keeps the last proven limit when a round was
# inconclusive, and removes the media of the rounds. Prints the limit the
# real sets run at and the discovery limit the client rounds use.
vsess_settle_or_finish() {
    vso_rc=0
    vsess_settle_set "$1" 0 || vso_rc=$?
    case "$vso_rc" in
        0) ;;
        3) log_info "[limit] the last round was inconclusive ($VSESS_PROBE_INFO), the real sets run at the last proven limit $VSESS_LIMIT" ;;
        4) test_result_finish FAIL "A real session failed while the limit of the real streams was found: $VSESS_PROBE_INFO, see $VSESS_SET_DIR" ;;
        *) test_result_finish FAIL "The limit of the real streams could not be found: $VSESS_PROBE_INFO, see $VSESS_SET_DIR" ;;
    esac
    rm -f "$1"/*/*.yuv "$1"/*/*.bit
    log_info "[limit] real sets run at limit=$VSESS_LIMIT (round ${VSESS_SET_ROUNDS:-0}), client-only rounds at the discovery limit=$VSESS_IDLE_LIMIT"
}

# vsess_session_fail <message>
# Record a FAIL for one session and remember that the set failed.
vsess_session_fail() {
    test_result_record FAIL "$1"
    VSESS_SET_FAILED=1
}

# vsess_verify_set <n> <dir> <label>
# Check every session of a finished set: exit status, frame count and
# md5 of each decoder against its solo reference, and of each encoder the
# stream decoded back by the codec (frame count), plus the FFmpeg frame
# count and PSNR check when VIDEO_VERIFY is on and ffmpeg exists. Prints one
# line per session. Sets VSESS_SET_FAILED=1 when any session failed.
vsess_verify_set() {
    vvs_n=$1 vvs_dir=$2 vvs_label=$3
    VSESS_SET_FAILED=0
    VSESS_FAIL_DETAIL=0
    vvs_i=0
    while [ "$vvs_i" -lt "$vvs_n" ]; do
        vsess_plan "$vvs_i"
        vvs_tag="s$vvs_i"
        vvs_id="$vvs_label session $vvs_i ($P_ROLE $P_CODEC ${P_W}x${P_H})"
        vvs_rc="missing"
        vvs_t0=0
        vvs_t1=0
        if [ -r "$vvs_dir/$vvs_tag.status" ]; then
            read -r vvs_rc vvs_t0 vvs_t1 <"$vvs_dir/$vvs_tag.status"
        fi
        if [ "$vvs_rc" != 0 ]; then
            log_file_tail_with_label "$vvs_tag" "$vvs_dir/$vvs_tag.run.out" 8
            if [ "${VSESS_FAIL_DETAIL:-0}" -lt 3 ]; then
                VSESS_FAIL_DETAIL=$(( ${VSESS_FAIL_DETAIL:-0} + 1 ))
                vsess_log_errors "$vvs_tag-app" "$vvs_dir/$vvs_tag.log"
            else
                log_file_tail_with_label "$vvs_tag-app" "$vvs_dir/$vvs_tag.log" 12
            fi
            vvs_client=iris_v4l2_test
            [ "$P_ROLE" = enc ] && vvs_client=$VSESS_ENC_ENGINE
            vsess_session_fail "$vvs_id failed, $vvs_client rc=$vvs_rc, see $vvs_dir/$vvs_tag.log"
            vvs_i=$((vvs_i + 1))
            continue
        fi
        if [ "$P_ROLE" = dec ]; then
            vvs_out="$vvs_dir/$vvs_tag.yuv"
            if ! vsess_frames_ok "$vvs_out" "$P_W" "$P_H" "$VSESS_HD_FRAMES"; then
                vsess_session_fail "$vvs_id wrote the wrong frame count: $VSESS_FRAMES_MSG"
            else
                vvs_md5=$(vsess_md5 "$vvs_out")
                if [ "$P_CODEC" = hevc ]; then
                    vvs_ref=$VSESS_REF_HEVC
                else
                    vvs_ref=$VSESS_REF_H264
                fi
                if [ "$vvs_md5" != "$vvs_ref" ]; then
                    vsess_session_fail "$vvs_id output differs from the solo decode, md5=$vvs_md5 expected=$vvs_ref"
                else
                    log_info "$vvs_id: frames=$VSESS_HD_FRAMES md5=$vvs_md5 equals the solo decode, ${vvs_t0}s to ${vvs_t1}s"
                    test_result_record PASS "$vvs_id decoded $VSESS_HD_FRAMES frames bit-identical to the solo decode"
                fi
            fi
            rm -f "$vvs_out"
        else
            vvs_out="$vvs_dir/$vvs_tag.bit"
            vvs_rt="$vvs_dir/$vvs_tag.rt.yuv"
            if [ ! -s "$vvs_out" ]; then
                vsess_session_fail "$vvs_id wrote no stream to $vvs_out"
            elif ! vsess_solo "rt-$vvs_label-$vvs_i" dec "$P_CODEC" "$P_W" "$P_H" "$VSESS_FRAMES" "$vvs_out" "$vvs_rt"; then
                vsess_session_fail "$vvs_id stream does not decode, see $VSESS_DIR/rt-$vvs_label-$vvs_i.log"
            elif ! vsess_frames_ok "$vvs_rt" "$P_W" "$P_H" "$VSESS_FRAMES"; then
                vsess_session_fail "$vvs_id stream decodes to the wrong frame count: $VSESS_FRAMES_MSG"
            else
                vvs_cfg="$vvs_dir/$vvs_tag.json"
                if video_verify_active && ! video_verify_iris_output "$vvs_cfg" "$vvs_out" "$vvs_label-$vvs_tag"; then
                    vsess_session_fail "$vvs_id failed the FFmpeg frame count and PSNR check"
                else
                    log_info "$vvs_id: stream=$(wc -c <"$vvs_out") bytes decodes to $VSESS_FRAMES frames, ${vvs_t0}s to ${vvs_t1}s"
                    test_result_record PASS "$vvs_id encoded $VSESS_FRAMES frames that decode back to the full frame count"
                fi
            fi
            rm -f "$vvs_rt" "$vvs_out"
        fi
        vvs_i=$((vvs_i + 1))
    done
    [ "$VSESS_SET_FAILED" -eq 0 ]
}

# vsess_kpi <n> <dir> <label>
# Print the per-instance fps table of a finished set. Sets VSESS_AGG_MBPS
# (aggregate macroblocks per second over the set wall time), VSESS_MIN_FPS and
# VSESS_SET_WALL. Returns 1 when a status is missing or the wall time is zero.
vsess_kpi() {
    vk_n=$1 vk_dir=$2
    : >"$vk_dir/kpi.tsv"
    rm -f "$vk_dir/kpi.inst"
    vk_i=0
    while [ "$vk_i" -lt "$vk_n" ]; do
        vsess_plan "$vk_i"
        if [ "$P_ROLE" = dec ]; then
            vk_fr=$VSESS_HD_FRAMES
        else
            vk_fr=$VSESS_FRAMES
        fi
        [ -r "$vk_dir/s$vk_i.status" ] || return 1
        read -r vk_rc vk_t0 vk_t1 <"$vk_dir/s$vk_i.status"
        printf '%s %s %s %s %s %s %s %s\n' "$vk_i" "$P_ROLE" "$P_CODEC" "${P_W}x${P_H}" "$vk_fr" \
            "$vk_t0" "$vk_t1" "$(( ((P_W + 15) / 16) * ((P_H + 15) / 16) ))" >>"$vk_dir/kpi.tsv"
        vk_i=$((vk_i + 1))
    done
    awk -v inst="$vk_dir/kpi.inst" '
        { n++; t0 = (n == 1 || $6 < t0) ? $6 : t0; t1 = (n == 1 || $7 > t1) ? $7 : t1
          d = $7 - $6; fps = (d > 0) ? $5 / d : 0; mb += $5 * $8
          if (n == 1 || fps < minf) { minf = fps }
          printf "KPI-INSTANCE idx=%s role=%s codec=%s size=%s frames=%s seconds=%.2f fps=%.2f\n", $1, $2, $3, $4, $5, d, fps >> inst }
        END { w = t1 - t0; printf "%.2f %.2f %.2f\n", (w > 0) ? mb / w : 0, minf, w }
    ' "$vk_dir/kpi.tsv" >"$vk_dir/kpi.sum"
    log_file_with_label KPI "$vk_dir/kpi.inst" 40
    read -r VSESS_AGG_MBPS VSESS_MIN_FPS VSESS_SET_WALL <"$vk_dir/kpi.sum"
    awk -v w="$VSESS_SET_WALL" 'BEGIN { exit !(w > 0) }'
}
