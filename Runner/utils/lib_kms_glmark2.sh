#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Shared helpers for the KMS_Glmark2_* suites: glmark2-es2-drm run on the KMS
# display with the display runtime stopped, onscreen and --off-screen.
# Callers source functestlib.sh, lib_display.sh and lib_module_reload.sh first.
# shellcheck disable=SC2034  # Globals are consumed by the sourcing runners.

KMSG_DEFAULT_SCENES="build:use-vbo=true,texture:texture-filter=linear,shading:shading=phong,bump:bump-render=height"
KMSG_BIN_NAME="${KMSG_BIN_NAME:-glmark2-es2-drm}"
KMSG_SYSFS_DRM="${KMSG_SYSFS_DRM:-/sys/class/drm}"
KMSG_KGSL_DEVICE="${KMSG_KGSL_DEVICE:-/dev/kgsl-3d0}"

KMSG_DURATION=5
KMSG_SCENES=""
KMSG_TIMEOUT="auto"
KMSG_VARIANTS="onscreen offscreen"
KMSG_OPT_SHIFT=0
KMSG_OPT_ERR=""

KMSG_OUTDIR=""
KMSG_BIN=""
KMSG_DRM_DEV=""
KMSG_CONNECTOR=""
KMSG_GPU_MODE="unknown"
KMSG_WESTON_STOPPED=0
KMSG_RESTORE_LOG=""
KMSG_RUN_PID=""
KMSG_BENCH_LIST=""
KMSG_SCENE_COUNT=0

# Result of the last kmsg_exec.
KMSG_FAIL=""
KMSG_SCORE=""
KMSG_RENDERER=""
KMSG_SCENES_FILE=""
# Set by kmsg_exec: "evaluated", "unreadable" (CRTC mode could not be read) or
# "none" (no mode check requested), and the peak open fds and threads sampled
# from the glmark2 process (empty when it was never seen).
KMSG_MODE_CHECK="none"
KMSG_PEAK_FDS=""
KMSG_PEAK_THREADS=""
# Set by kmsg_display_release: empty on success, else the failure reason.
KMSG_REL_MSG=""

# kmsg_is_uint VALUE
# Return 0 for a non-empty decimal integer.
kmsg_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# kmsg_is_number VALUE
# Return 0 for a non-negative decimal number such as 12 or 12.5.
kmsg_is_number() {
    case "$1" in
        ''|.*|*.|*[!0-9.]*|*.*.*) return 1 ;;
    esac
    return 0
}

# kmsg_parse_opt ARG...
# Parse one common option. Sets KMSG_OPT_SHIFT to the arguments consumed.
# Returns 0 handled, 1 not a common option, 2 value missing (KMSG_OPT_ERR set).
kmsg_parse_opt() {
    KMSG_OPT_SHIFT=0
    kpo_name="$1"
    case "$kpo_name" in
        --duration|--scenes|--timeout|--binary|--variants)
            if [ "$#" -lt 2 ]; then
                KMSG_OPT_ERR="$kpo_name requires a value"
                return 2
            fi
            kpo_val="$2"
            KMSG_OPT_SHIFT=2
            ;;
        --duration=*|--scenes=*|--timeout=*|--binary=*|--variants=*)
            kpo_val=${kpo_name#*=}
            kpo_name=${kpo_name%%=*}
            KMSG_OPT_SHIFT=1
            ;;
        *)
            return 1
            ;;
    esac
    case "$kpo_name" in
        --duration) KMSG_DURATION="$kpo_val" ;;
        --scenes) KMSG_SCENES="$kpo_val" ;;
        --timeout) KMSG_TIMEOUT="$kpo_val" ;;
        --binary) KMSG_BIN_NAME="$kpo_val" ;;
        --variants)
            KMSG_VARIANTS=$(printf '%s' "$kpo_val" | tr ',' ' ')
            ;;
    esac
    return 0
}

# kmsg_validate_config
# Validate common settings and build KMSG_BENCH_LIST (one "--benchmark" value
# per scene, each with :duration=N.0 appended). Must run in the current shell
# (never in $(...)); sets KMSG_CFG_ERR to the reason on failure.
kmsg_validate_config() {
    KMSG_CFG_ERR=""
    if ! kmsg_is_uint "$KMSG_DURATION" || [ "$KMSG_DURATION" -eq 0 ]; then
        KMSG_CFG_ERR="--duration must be a positive integer, got '$KMSG_DURATION'"
        return 1
    fi
    [ -n "$KMSG_SCENES" ] || KMSG_SCENES="$KMSG_DEFAULT_SCENES"
    KMSG_BENCH_LIST=""
    KMSG_SCENE_COUNT=0
    # Walk the comma list with parameter expansion: no IFS change, no globbing.
    kvc_rest=$KMSG_SCENES
    while [ -n "$kvc_rest" ]; do
        kvc_scene=${kvc_rest%%,*}
        case "$kvc_rest" in
            *,*) kvc_rest=${kvc_rest#*,} ;;
            *) kvc_rest="" ;;
        esac
        [ -n "$kvc_scene" ] || continue
        case "$kvc_scene" in
            *[!A-Za-z0-9_:=.-]*)
                KMSG_CFG_ERR="scene '$kvc_scene' has characters outside [A-Za-z0-9_:=.-]"
                return 1
                ;;
        esac
        KMSG_BENCH_LIST="$KMSG_BENCH_LIST ${kvc_scene}:duration=${KMSG_DURATION}.0"
        KMSG_SCENE_COUNT=$((KMSG_SCENE_COUNT + 1))
    done
    if [ "$KMSG_SCENE_COUNT" -eq 0 ]; then
        KMSG_CFG_ERR="--scenes selected no scene"
        return 1
    fi
    if [ "$KMSG_TIMEOUT" = "auto" ]; then
        KMSG_TIMEOUT=$((KMSG_DURATION * KMSG_SCENE_COUNT + 60))
    elif ! kmsg_is_uint "$KMSG_TIMEOUT" || [ "$KMSG_TIMEOUT" -eq 0 ]; then
        KMSG_CFG_ERR="--timeout must be auto or a positive integer, got '$KMSG_TIMEOUT'"
        return 1
    fi
    if [ -z "$KMSG_VARIANTS" ]; then
        KMSG_CFG_ERR="--variants selected nothing"
        return 1
    fi
    for kvc_v in $KMSG_VARIANTS; do
        case "$kvc_v" in
            onscreen|offscreen) ;;
            *)
                KMSG_CFG_ERR="unknown variant '$kvc_v', use onscreen and/or offscreen"
                return 1
                ;;
        esac
    done
    return 0
}

# kmsg_renderer_class RENDERER
# Print hardware, software or unknown for a GL_RENDERER string.
kmsg_renderer_class() {
    krc_l=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$krc_l" in
        '') echo unknown ;;
        *llvmpipe*|*softpipe*|*swrast*|*software*|*"llvm "*|*lavapipe*) echo software ;;
        *adreno*|*freedreno*|*turnip*|fd[0-9]*|*"mesa fd"*) echo hardware ;;
        *) echo unknown ;;
    esac
}

# kmsg_parse_log LOG
# Fill KMSG_RENDERER, KMSG_SCORE and write LOG.scenes as "name|fps" lines.
kmsg_parse_log() {
    kpl_log="$1"
    KMSG_RENDERER=$(sed -n 's/^[[:space:]]*GL_RENDERER:[[:space:]]*//p' "$kpl_log" | head -n 1)
    KMSG_SCORE=$(awk '/glmark2 Score:/ { sub(/^.*glmark2 Score:[[:space:]]*/, ""); print $1; exit }' "$kpl_log")
    KMSG_SCENES_FILE="$kpl_log.scenes"
    awk '
        /^\[[^]]+\].*FPS:[[:space:]]*[0-9]+/ {
            n = $0
            sub(/:[[:space:]]*FPS:.*$/, "", n)
            f = $0
            sub(/^.*FPS:[[:space:]]*/, "", f)
            sub(/[^0-9].*$/, "", f)
            print n "|" f
        }
    ' "$kpl_log" >"$KMSG_SCENES_FILE"
}

# kmsg_stats VALUES...
# Print "n=N min=A median=B max=C mean=D cv=E%" for numeric VALUES.
kmsg_stats() {
    if [ "$#" -eq 0 ]; then
        echo "n=0"
        return 1
    fi
    printf '%s\n' "$@" | sort -n | awk '
        { v[NR] = $1 + 0; s += $1 }
        END {
            n = NR
            mean = s / n
            for (i = 1; i <= n; i++) { d = v[i] - mean; q += d * d }
            sd = sqrt(q / n)
            if (n % 2) med = v[(n + 1) / 2]; else med = (v[n / 2] + v[n / 2 + 1]) / 2
            cv = (mean > 0) ? sd * 100 / mean : 0
            printf "n=%d min=%.2f median=%.2f max=%.2f mean=%.2f cv=%.2f%%\n", n, v[1], med, v[n], mean, cv
        }'
}

# kmsg_stat_field STATS FIELD
# Extract a field value (min, median, max, mean, cv, n) from kmsg_stats output.
kmsg_stat_field() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | tr -d '%'
}

# kmsg_float_gt A B
# Return 0 when A > B.
kmsg_float_gt() {
    awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'
}

# kmsg_expected_mode CONNECTOR
# Print "WxH" of the mode glmark2 drives: glmark2 native-state-drm.cpp
# (init_gbm) picks the connector mode with the largest hdisplay*vdisplay, not
# the preferred one, first listed on ties.
kmsg_expected_mode() {
    [ -r "$KMSG_SYSFS_DRM/$1/modes" ] || return 1
    awk '
        {
            split($1, p, "x")
            w = p[1] + 0
            h = p[2] + 0
            if (w * h > best) { best = w * h; res = w "x" h }
        }
        END { if (best > 0) print res; else exit 1 }
    ' "$KMSG_SYSFS_DRM/$1/modes"
}

# kmsg_preferred_mode CONNECTOR
# Print "WxH" of the first (preferred) mode the connector lists.
kmsg_preferred_mode() {
    [ -r "$KMSG_SYSFS_DRM/$1/modes" ] || return 1
    head -n 1 "$KMSG_SYSFS_DRM/$1/modes" | sed 's/^\([0-9][0-9]*x[0-9][0-9]*\).*/\1/' | grep -E '^[0-9]+x[0-9]+$'
}

# kmsg_card_driver CARDNAME
# Print the kernel driver name bound to a DRM card.
kmsg_card_driver() {
    kcd_link=$(readlink "$KMSG_SYSFS_DRM/$1/device/driver" 2>/dev/null) || return 1
    basename "$kcd_link"
}

# kmsg_driver_is_msm DRIVER
# Return 0 for the driver names the msm DRM card's parent device binds to: the
# DPU platform driver "msm_dpu" on SoCs with a DPU (LAVA runs on lemans, monaco,
# hamoa, glymur, kaanapali, qcs6490, qrb2210 print msm_dpu), "msm_mdss" for the
# MDSS parent, and the legacy "msm" name.
kmsg_driver_is_msm() {
    case "$1" in
        msm|msm_dpu|msm_mdss) return 0 ;;
        *) return 1 ;;
    esac
}

# kmsg_find_msm_card
# Print /dev/dri/cardN of the first card bound to the msm driver.
kmsg_find_msm_card() {
    for kfm_c in "$KMSG_SYSFS_DRM"/card[0-9]*; do
        [ -e "$kfm_c" ] || continue
        kfm_n=$(basename "$kfm_c")
        case "$kfm_n" in *-*) continue ;; esac
        if kmsg_driver_is_msm "$(kmsg_card_driver "$kfm_n" 2>/dev/null)"; then
            printf '/dev/dri/%s\n' "$kfm_n"
            return 0
        fi
    done
    return 1
}

# kmsg_held_kgsl
# Return 0 when a glmark2 process has the KGSL device open.
kmsg_held_kgsl() {
    for khk_p in /proc/[0-9]*; do
        [ "$(cat "$khk_p/comm" 2>/dev/null)" = "$KMSG_BIN_NAME" ] || continue
        for khk_fd in "$khk_p"/fd/*; do
            [ "$(readlink "$khk_fd" 2>/dev/null)" = "$KMSG_KGSL_DEVICE" ] && return 0
        done
    done
    return 1
}

# kmsg_prepare TESTNAME OUTDIR NEED_CONNECTOR
# Resolve the binary, the msm KMS card and the connector. SKIPs (and exits)
# when a provider is absent. NEED_CONNECTOR=1 SKIPs without a connected display.
kmsg_prepare() {
    kp_outdir="$2"
    KMSG_OUTDIR="$kp_outdir"
    mkdir -p "$KMSG_OUTDIR" || test_result_finish FAIL "cannot create evidence directory $KMSG_OUTDIR"
    KMSG_RESTORE_LOG="$KMSG_OUTDIR/weston_restore.log"

    if ! command -v "$KMSG_BIN_NAME" >/dev/null 2>&1; then
        if command -v pkg_ensure_command >/dev/null 2>&1; then
            pkg_ensure_command "$KMSG_BIN_NAME" >/dev/null 2>&1 || true
            hash -r 2>/dev/null || true
        fi
    fi
    KMSG_BIN=$(command -v "$KMSG_BIN_NAME" 2>/dev/null || true)
    if [ -z "$KMSG_BIN" ]; then
        test_result_finish SKIP "$KMSG_BIN_NAME is not installed and package recovery did not provide it"
    fi

    KMSG_GPU_MODE=unknown
    if command -v mrv_qcom_gpu_boot_mode >/dev/null 2>&1; then
        KMSG_GPU_MODE=$(mrv_qcom_gpu_boot_mode 2>/dev/null || true)
        [ -n "$KMSG_GPU_MODE" ] || KMSG_GPU_MODE=unknown
    fi

    KMSG_CONNECTOR=""
    if command -v display_select_primary_connector >/dev/null 2>&1; then
        KMSG_CONNECTOR=$(display_select_primary_connector 2>/dev/null || true)
    fi
    KMSG_DRM_DEV=""
    if [ -n "$KMSG_CONNECTOR" ] && command -v display_select_primary_drm_device >/dev/null 2>&1; then
        KMSG_DRM_DEV=$(display_select_primary_drm_device 2>/dev/null || true)
    fi
    if [ -z "$KMSG_DRM_DEV" ]; then
        KMSG_DRM_DEV=$(kmsg_find_msm_card || true)
    fi
    if [ -z "$KMSG_DRM_DEV" ]; then
        test_result_finish SKIP "no DRM card bound to the msm KMS driver under $KMSG_SYSFS_DRM"
    fi
    kp_drv=$(kmsg_card_driver "${KMSG_DRM_DEV##*/}" 2>/dev/null || true)
    if ! kmsg_driver_is_msm "$kp_drv"; then
        test_result_finish SKIP "selected DRM card ${KMSG_DRM_DEV} is bound to '${kp_drv:-unknown}', not msm/msm_dpu/msm_mdss"
    fi
    if [ "$3" = "1" ] && [ -z "$KMSG_CONNECTOR" ]; then
        kp_rest=""
        for kp_v in $KMSG_VARIANTS; do
            [ "$kp_v" = "onscreen" ] || kp_rest="$kp_rest $kp_v"
        done
        if [ -z "$kp_rest" ]; then
            test_result_finish SKIP "no connected DRM connector for the onscreen variant and no other variant selected"
        fi
        KMSG_VARIANTS=${kp_rest# }
        test_result_record SKIP "onscreen variant: no connected DRM connector, running only: $KMSG_VARIANTS"
    fi
    log_info "glmark2 binary=$KMSG_BIN card=$KMSG_DRM_DEV connector=${KMSG_CONNECTOR:-none} gpu_mode=$KMSG_GPU_MODE"
    log_info "scenes=$KMSG_BENCH_LIST timeout=${KMSG_TIMEOUT}s variants=$KMSG_VARIANTS"
}

# kmsg_display_acquire
# Stop Weston the way KMSCube does so glmark2 can take DRM master.
kmsg_display_acquire() {
    if weston_is_running; then
        log_info "Weston is running, stopping it so $KMSG_BIN_NAME can acquire DRM master"
        if weston_stop >/dev/null 2>&1; then
            KMSG_WESTON_STOPPED=1
        elif ! weston_is_running; then
            KMSG_WESTON_STOPPED=1
        else
            KMSG_WESTON_STOPPED=1
            log_warn "weston_stop returned non-zero and Weston is still running"
        fi
    else
        log_info "Weston is not running, nothing to stop or restore"
    fi
}

# kmsg_display_release
# Restore Weston when this run stopped it and verify the compositor answers.
# Run it in the current shell: KMSG_WESTON_STOPPED is cleared and KMSG_REL_MSG
# holds the failure reason (empty on success). Returns 1 on failure.
kmsg_display_release() {
    KMSG_REL_MSG=""
    [ "$KMSG_WESTON_STOPPED" -eq 1 ] || return 0
    if ! weston_restore_runtime 15 "$KMSG_RESTORE_LOG" >>"$KMSG_OUTDIR/display_runtime.log" 2>&1; then
        KMSG_REL_MSG="weston_restore_runtime failed, see $KMSG_OUTDIR/display_runtime.log: $(tail -n 20 "$KMSG_OUTDIR/display_runtime.log" 2>/dev/null | tr '\n' ' ')"
        return 1
    fi
    KMSG_WESTON_STOPPED=0
    if ! wayland_connection_ok >>"$KMSG_OUTDIR/display_runtime.log" 2>&1; then
        KMSG_REL_MSG="Wayland compositor restarted but wayland_connection_ok failed: $(tail -n 20 "$KMSG_OUTDIR/display_runtime.log" 2>/dev/null | tr '\n' ' ')"
        return 1
    fi
    log_info "Weston restored and reachable over Wayland"
    return 0
}

# kmsg_note_mode VARIANT
# Remember (once) a variant whose CRTC mode check was not evaluated by the
# last kmsg_exec.
KMSG_MODE_UNREAD=""
kmsg_note_mode() {
    [ "$KMSG_MODE_CHECK" = "unreadable" ] || return 0
    case " $KMSG_MODE_UNREAD " in
        *" $1 "*) ;;
        *) KMSG_MODE_UNREAD="$KMSG_MODE_UNREAD $1" ;;
    esac
    return 0
}

# kmsg_record_mode_skips
# Record one SKIP per variant whose CRTC mode check could not be evaluated.
kmsg_record_mode_skips() {
    for krm_v in $KMSG_MODE_UNREAD; do
        test_result_record SKIP "$krm_v: CRTC mode check not evaluated, drm_debugfs_output_mode returned nothing for ${KMSG_DRM_DEV} ${KMSG_CONNECTOR} (debugfs not mounted or no CRTC bound)"
    done
    KMSG_MODE_UNREAD=""
}

# kmsg_cleanup
# TEST_RESULT_CLEANUP hook: stop a leftover run and restore the display.
kmsg_cleanup() {
    if [ -n "$KMSG_RUN_PID" ]; then
        kill "$KMSG_RUN_PID" 2>/dev/null || true
        if command -v pkill >/dev/null 2>&1; then
            pkill -KILL -x "$KMSG_BIN_NAME" 2>/dev/null || true
        fi
        wait "$KMSG_RUN_PID" 2>/dev/null || true
        KMSG_RUN_PID=""
    fi
    if ! kmsg_display_release; then
        log_error "$KMSG_REL_MSG"
        return 1
    fi
    return 0
}

# kmsg_on_signal
# HUP/INT/TERM handler: publish FAIL "interrupted" after restoring the display.
kmsg_on_signal() {
    trap '' HUP INT TERM
    test_result_finish FAIL "interrupted by signal, display restoration attempted"
}

# kmsg_exec VARIANT TAG
# Run one glmark2 pass (VARIANT onscreen|offscreen) and validate it. Output is
# kept in $KMSG_OUTDIR/TAG.log. KMSG_FAIL stays empty on success, else it holds
# the deciding reason. Prints the per-scene table and summary to the console.
kmsg_exec() {
    ke_variant="$1"
    ke_tag="$2"
    ke_log="$KMSG_OUTDIR/$ke_tag.log"
    KMSG_FAIL=""
    KMSG_SCORE=""
    KMSG_RENDERER=""
    KMSG_MODE_CHECK="none"
    KMSG_PEAK_FDS=""
    KMSG_PEAK_THREADS=""

    ke_mark=$(kernel_log_mark 2>/dev/null || true)
    ke_exp_mode=""
    ke_pref_mode=""
    if [ "$ke_variant" = "onscreen" ] && [ -n "$KMSG_CONNECTOR" ]; then
        ke_exp_mode=$(kmsg_expected_mode "$KMSG_CONNECTOR" 2>/dev/null || true)
        ke_pref_mode=$(kmsg_preferred_mode "$KMSG_CONNECTOR" 2>/dev/null || true)
        log_info "[$ke_tag] connector=$KMSG_CONNECTOR preferred_mode=${ke_pref_mode:-unknown} glmark2_mode=${ke_exp_mode:-unknown}"
    fi

    set -- "$KMSG_BIN"
    if [ "$ke_variant" = "offscreen" ]; then
        set -- "$@" --off-screen
    fi
    if [ -n "$KMSG_DRM_DEV" ] && grep -aq 'drm-device' "$KMSG_BIN" 2>/dev/null; then
        set -- "$@" --winsys-options "drm-device=$KMSG_DRM_DEV"
    fi
    for ke_b in $KMSG_BENCH_LIST; do
        set -- "$@" --benchmark "$ke_b"
    done
    log_info "[$ke_tag] command: $*"

    run_with_timeout "${KMSG_TIMEOUT}s" "$@" >"$ke_log" 2>&1 &
    KMSG_RUN_PID=$!

    ke_held=0
    ke_modes=""
    ke_samples=0
    ke_i=0
    while [ "$ke_i" -lt "$KMSG_TIMEOUT" ]; do
        sleep 1
        kill -0 "$KMSG_RUN_PID" 2>/dev/null || break
        ke_i=$((ke_i + 1))
        ke_pid=$(pgrep -x "$KMSG_BIN_NAME" 2>/dev/null | head -n 1 || true)
        if [ -n "$ke_pid" ] && [ -d "/proc/$ke_pid/fd" ]; then
            ke_nfd=$(find "/proc/$ke_pid/fd" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
            ke_nth=$(find "/proc/$ke_pid/task" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
            if [ "${KMSG_PEAK_FDS:--1}" -lt "$ke_nfd" ]; then KMSG_PEAK_FDS=$ke_nfd; fi
            if [ "${KMSG_PEAK_THREADS:--1}" -lt "$ke_nth" ]; then KMSG_PEAK_THREADS=$ke_nth; fi
        fi
        if [ "$KMSG_GPU_MODE" = "kgsl" ] && kmsg_held_kgsl; then
            ke_held=1
        fi
        if [ -n "$ke_exp_mode" ] && command -v drm_debugfs_output_mode >/dev/null 2>&1; then
            ke_m=$(drm_debugfs_output_mode "$KMSG_DRM_DEV" "$KMSG_CONNECTOR" 2>/dev/null || true)
            if [ -n "$ke_m" ]; then
                ke_samples=$((ke_samples + 1))
                ke_modes="$ke_modes ${ke_m%@*}"
                if [ $((ke_i % 5)) -eq 1 ]; then
                    log_info "[$ke_tag] sample $ke_i: crtc mode=$ke_m"
                fi
            fi
        fi
    done
    wait "$KMSG_RUN_PID"
    ke_rc=$?
    KMSG_RUN_PID=""

    ke_win="$KMSG_OUTDIR/$ke_tag.dmesg"
    ke_faults="$KMSG_OUTDIR/$ke_tag.faults"
    : >"$ke_faults"
    if [ -n "$ke_mark" ] && kernel_log_since "$ke_mark" "$ke_win" 2>/dev/null; then
        gpu_kernel_log_faults "$ke_win" >"$ke_faults" 2>/dev/null || true
        kernel_log_filter_faults "$ke_win" 'msm_drm|dpu_|msm_dp|msm_dsi|drm_atomic' >>"$ke_faults" 2>/dev/null || true
    else
        log_warn "[$ke_tag] kernel log window unavailable, GPU/KMS fault scan skipped"
    fi

    kmsg_parse_log "$ke_log"
    log_info "[$ke_tag] rc=$ke_rc renderer='${KMSG_RENDERER:-<none>}' score='${KMSG_SCORE:-<none>}'"
    log_info "[$ke_tag] scene table (name | fps):"
    sed 's/^/    /' "$KMSG_SCENES_FILE"

    ke_scene_n=$(grep -c . "$KMSG_SCENES_FILE" 2>/dev/null || true)
    ke_bad=$(awk -F'|' '$2 + 0 <= 0 { c++ } END { print c + 0 }' "$KMSG_SCENES_FILE")
    ke_class=$(kmsg_renderer_class "$KMSG_RENDERER")

    if [ "$ke_rc" -ne 0 ]; then
        KMSG_FAIL="glmark2 exited rc=$ke_rc ($ke_variant)"
    elif [ "$ke_class" = "software" ]; then
        KMSG_FAIL="software renderer '$KMSG_RENDERER' ($ke_variant)"
    elif [ "$ke_class" != "hardware" ]; then
        KMSG_FAIL="GL_RENDERER '${KMSG_RENDERER:-<missing>}' is not a recognised hardware renderer ($ke_variant)"
    elif [ "$KMSG_GPU_MODE" = "kgsl" ] && ! printf '%s' "$KMSG_RENDERER" | grep -qi adreno; then
        KMSG_FAIL="overlay build requires an Adreno renderer, got '$KMSG_RENDERER'"
    elif [ "$KMSG_GPU_MODE" = "kgsl" ] && [ ! -e "$KMSG_KGSL_DEVICE" ]; then
        KMSG_FAIL="overlay build but $KMSG_KGSL_DEVICE is missing"
    elif [ "$KMSG_GPU_MODE" = "kgsl" ] && [ "$ke_held" -ne 1 ]; then
        KMSG_FAIL="$KMSG_KGSL_DEVICE was never held open by $KMSG_BIN_NAME during the run"
    elif ! kmsg_is_number "$KMSG_SCORE"; then
        KMSG_FAIL="no numeric glmark2 Score in $ke_log (got '${KMSG_SCORE:-<none>}')"
    elif [ "$ke_scene_n" -ne "$KMSG_SCENE_COUNT" ]; then
        KMSG_FAIL="expected $KMSG_SCENE_COUNT scene FPS lines, found $ke_scene_n"
    elif [ "$ke_bad" -ne 0 ]; then
        KMSG_FAIL="$ke_bad scene(s) reported FPS 0"
    elif [ -s "$ke_faults" ]; then
        KMSG_FAIL="GPU/KMS kernel fault during the run, see $ke_faults"
        sed 's/^/    fault: /' "$ke_faults" | head -n 40
    elif [ -n "$ke_exp_mode" ]; then
        if [ "$ke_samples" -eq 0 ]; then
            KMSG_MODE_CHECK="unreadable"
            log_warn "[$ke_tag] CRTC mode check not evaluated: drm_debugfs_output_mode returned nothing for ${KMSG_DRM_DEV} ${KMSG_CONNECTOR} (debugfs not mounted or no CRTC bound)"
        else
            KMSG_MODE_CHECK="evaluated"
            log_info "[$ke_tag] CRTC mode samples=$ke_samples modes:$ke_modes expected=$ke_exp_mode"
            for ke_m in $ke_modes; do
                if [ "$ke_m" != "$ke_exp_mode" ]; then
                    KMSG_FAIL="CRTC mode $ke_m during the run differs from the connector mode $ke_exp_mode (preferred ${ke_pref_mode:-unknown})"
                    break
                fi
            done
        fi
    fi
    log_info "[$ke_tag] glmark2 peak open fds=${KMSG_PEAK_FDS:-n/a} threads=${KMSG_PEAK_THREADS:-n/a} crtc_mode_check=$KMSG_MODE_CHECK"
    if [ -n "$KMSG_FAIL" ]; then
        log_info "[$ke_tag] last 30 log lines:"
        tail -n 30 "$ke_log" | sed 's/^/    /'
    fi
    return 0
}

# kmsg_scene_table FILE [OUTFILE]
# FILE holds "name|fps" lines gathered over samples. Print, per scene, the
# sample count and min/median/max FPS; append "name<TAB>stats" lines to OUTFILE.
kmsg_scene_table() {
    kst_names=$(cut -d'|' -f1 "$1" | sort -u)
    while IFS= read -r kst_n; do
        [ -n "$kst_n" ] || continue
        # shellcheck disable=SC2046
        kst_s=$(kmsg_stats $(awk -F'|' -v n="$kst_n" '$1 == n { print $2 }' "$1"))
        printf '    %-44s %s\n' "$kst_n" "$kst_s"
        if [ -n "${2:-}" ]; then
            printf '%s\t%s\n' "$kst_n" "$kst_s" >>"$2"
        fi
    done <<EOF
$kst_names
EOF
}
