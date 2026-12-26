#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# glmark2-es2-wayland helpers for the Weston_Glmark2_* suites. Source after
# functestlib.sh and lib_display.sh, whose Weston, graphics-mode, renderer
# classification and GPU fault helpers they call. The DISPLAY_GLMARK2_* result
# variables and MANAGED_TIMEOUT_USE_SESSION are consumed by the callers.

# shellcheck disable=SC2034

###############################################################################
# glmark2 Wayland helpers (Weston_Glmark2_* suites)
###############################################################################

# display_glmark2_banner_field <log> <field>
# Print the value of one glmark2 banner line, for example GL_RENDERER or
# "Surface Size". Prints nothing when the field is absent.
# Returns: 1 when the log is unreadable, else 0.
display_glmark2_banner_field() {
    dgbf_log="$1"
    dgbf_field="$2"
    [ -r "$dgbf_log" ] || return 1
    sed -n "s/^[[:space:]]*${dgbf_field}:[[:space:]]*//p" "$dgbf_log" |
        head -n 1 | tr -d '\r'
    return 0
}

# display_glmark2_score <log>
# Print the glmark2 Score token, or nothing when the run printed none.
display_glmark2_score() {
    [ -r "$1" ] || return 1
    awk '
        /glmark2 Score:/ {
            sub(/^.*glmark2 Score:[[:space:]]*/, "")
            print $1
            exit
        }
    ' "$1"
}

# display_glmark2_scene_table <log>
# Print one "scene<TAB>fps<TAB>frametime_ms" row per scene result line such as
# "[build] use-vbo=false: FPS: 4417 FrameTime: 0.226 ms".
display_glmark2_scene_table() {
    [ -r "$1" ] || return 1
    awk '
        /FPS:[[:space:]]*[0-9]/ && /FrameTime:[[:space:]]*[0-9]/ {
            line = $0
            sub(/^[[:space:]]*/, "", line)
            scene = line
            sub(/:[[:space:]]*FPS:.*$/, "", scene)
            fps = line
            sub(/^.*FPS:[[:space:]]*/, "", fps)
            sub(/[[:space:]].*$/, "", fps)
            ft = line
            sub(/^.*FrameTime:[[:space:]]*/, "", ft)
            sub(/[[:space:]].*$/, "", ft)
            printf "%s\t%s\t%s\n", scene, fps, ft
        }
    ' "$1"
}

# display_glmark2_default_scenes
# Print the bounded default scene list, one token per scene.
display_glmark2_default_scenes() {
    printf '%s\n' "build texture shading bump effect2d pulsar desktop buffer ideas jellyfish terrain shadow refract conditionals function loop"
}

# display_glmark2_bench_args <duration-seconds> <scene-list>
# Print the --benchmark arguments for a comma or space separated scene list,
# led by the ":duration=N.0" default. Scene specs contain no spaces.
display_glmark2_bench_args() {
    dgba_args="--benchmark :duration=${1}.0"
    for dgba_scene in $(printf '%s\n' "$2" | tr ',' ' '); do
        [ -n "$dgba_scene" ] || continue
        dgba_args="$dgba_args --benchmark $dgba_scene"
    done
    printf '%s\n' "$dgba_args"
}

# display_glmark2_scene_count <scene-list>
# Print how many scenes a comma or space separated list requests.
display_glmark2_scene_count() {
    printf '%s\n' "$1" | tr ',' ' ' | awk '{ print NF }'
}

# display_glmark2_variant_args <variant> <size>
# Print the window options of a functional variant: default, fullscreen, size,
# offscreen or offscreen-size. Returns 1 for an unknown variant.
display_glmark2_variant_args() {
    case "$1" in
        default) printf '\n' ;;
        fullscreen) printf '%s\n' "--fullscreen" ;;
        size) printf '%s\n' "--size $2" ;;
        offscreen) printf '%s\n' "--off-screen" ;;
        offscreen-size) printf '%s\n' "--off-screen --size $2" ;;
        *) return 1 ;;
    esac
}

# display_glmark2_variant_onscreen <variant>
# Return 0 for a variant that presents through the compositor.
display_glmark2_variant_onscreen() {
    case "$1" in
        offscreen|offscreen-size) return 1 ;;
    esac
    return 0
}

# display_glmark2_renderer_is_qcom_gpu <vendor> <renderer>
# Return 0 when the banner names the Qualcomm GPU driver (Freedreno FDxxx,
# Turnip or Adreno), 1 otherwise.
display_glmark2_renderer_is_qcom_gpu() {
    printf '%s %s\n' "$1" "$2" |
        grep -Eqi '(^|[^[:alnum:]])FD[0-9]+|adreno|turnip|freedreno|qualcomm'
}

# display_glmark2_stats <key-value-file>
# Read "key<TAB>value" rows and print "key<TAB>n<TAB>median<TAB>min<TAB>max"
# per key, in key order. Prints nothing for an empty file.
display_glmark2_stats() {
    [ -r "$1" ] || return 1
    LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k2,2n "$1" | awk -F '\t' '
        function flush() {
            if (n > 0) {
                med = (n % 2) ? v[(n - 1) / 2] : (v[n / 2 - 1] + v[n / 2]) / 2
                printf "%s\t%d\t%s\t%s\t%s\n", key, n, med, v[0], v[n - 1]
            }
        }
        {
            if ($1 != key) {
                flush()
                key = $1
                n = 0
            }
            v[n++] = $2
        }
        END { flush() }
    '
}

# display_glmark2_cv <values...>
# Print the coefficient of variation in percent (sample standard deviation over
# the mean) of two or more numbers. Returns 1 with fewer than two values or a
# non-positive mean.
display_glmark2_cv() {
    [ "$#" -ge 2 ] || return 1
    printf '%s\n' "$@" | awk '
        { s += $1; q += $1 * $1; n++ }
        END {
            m = s / n
            if (m <= 0) exit 1
            var = (q - n * m * m) / (n - 1)
            if (var < 0) var = 0
            printf "%.2f\n", sqrt(var) / m * 100
        }
    '
}

# display_glmark2_hold_scan <device> <out-file>
# Append "pid comm" for every glmark2 process holding an open descriptor on
# <device>. Reads /proc only.
display_glmark2_hold_scan() {
    dghs_dev="$1"
    dghs_out="$2"
    for dghs_dir in /proc/[0-9]*; do
        [ -r "$dghs_dir/comm" ] || continue
        read -r dghs_comm <"$dghs_dir/comm" 2>/dev/null || continue
        case "$dghs_comm" in
            glmark2*) ;;
            *) continue ;;
        esac
        for dghs_fd in "$dghs_dir"/fd/*; do
            [ -e "$dghs_fd" ] || continue
            if [ "$(readlink "$dghs_fd" 2>/dev/null)" = "$dghs_dev" ]; then
                printf '%s %s\n' "${dghs_dir#/proc/}" "$dghs_comm" >>"$dghs_out"
                break
            fi
        done
    done
    return 0
}

# display_glmark2_hold_watch_start <device> <out-file>
# Poll once per second in the background until display_glmark2_hold_watch_stop.
# Exports DISPLAY_GLMARK2_WATCH_PID.
display_glmark2_hold_watch_start() {
    DISPLAY_GLMARK2_WATCH_OUT="$2"
    DISPLAY_GLMARK2_WATCH_STOP="$2.stop"
    : >"$DISPLAY_GLMARK2_WATCH_OUT"
    rm -f "$DISPLAY_GLMARK2_WATCH_STOP"
    (
        while [ ! -e "$DISPLAY_GLMARK2_WATCH_STOP" ]; do
            display_glmark2_hold_scan "$1" "$DISPLAY_GLMARK2_WATCH_OUT"
            sleep 1
        done
    ) &
    DISPLAY_GLMARK2_WATCH_PID=$!
}

# display_glmark2_hold_watch_stop
# Stop the poller and reap it. Safe when none runs.
display_glmark2_hold_watch_stop() {
    [ -n "${DISPLAY_GLMARK2_WATCH_PID:-}" ] || return 0
    : >"$DISPLAY_GLMARK2_WATCH_STOP"
    wait "$DISPLAY_GLMARK2_WATCH_PID" 2>/dev/null || true
    rm -f "$DISPLAY_GLMARK2_WATCH_STOP"
    DISPLAY_GLMARK2_WATCH_PID=""
    return 0
}

# display_glmark2_setup <testname> <graphics-mode> <onscreen 0|1> <wait-secs> <allow-relaunch 0|1>
# Resolve the graphics stack and adopt or start a Weston runtime for
# glmark2-es2-wayland, following the weston-simple-egl flow.
# Returns: 0 ready, 1 failed, 2 not applicable (SKIP). The reason is in
# DISPLAY_GLMARK2_REASON. Exports DISPLAY_GLMARK2_OS_ID, DISPLAY_GLMARK2_MODE,
# DISPLAY_GLMARK2_HOLD_DEVICE (the GPU node glmark2 must hold on overlay, else
# empty) and the Wayland variables set by the runtime helpers.
display_glmark2_setup() {
    dgs_test="$1"
    dgs_mode="$2"
    dgs_onscreen="$3"
    dgs_wait="$4"
    dgs_relaunch="$5"
    dgs_gpu_dev="${GPU_OVERLAY_DEVICE:-/dev/kgsl-3d0}"
    dgs_gbm="${GPU_OVERLAY_GBM_PACKAGE:-}"
    DISPLAY_GLMARK2_REASON=""
    DISPLAY_GLMARK2_HOLD_DEVICE=""
    DISPLAY_GLMARK2_OS_ID="unknown"

    if command -v pkg_detect_os_id >/dev/null 2>&1; then
        DISPLAY_GLMARK2_OS_ID="$(pkg_detect_os_id 2>/dev/null || true)"
    elif [ -r /etc/os-release ]; then
        DISPLAY_GLMARK2_OS_ID="$(sed -n 's/^ID=//p' /etc/os-release | head -n 1 | tr -d '"' | tr '[:upper:]' '[:lower:]')"
    fi
    [ -n "$DISPLAY_GLMARK2_OS_ID" ] || DISPLAY_GLMARK2_OS_ID="unknown"

    if ! DISPLAY_GLMARK2_MODE="$(display_resolve_graphics_mode "$DISPLAY_GLMARK2_OS_ID" "$dgs_mode")"; then
        DISPLAY_GLMARK2_REASON="unable to resolve graphics mode '$dgs_mode' for os=$DISPLAY_GLMARK2_OS_ID"
        return 1
    fi

    dgs_desktop=0
    case "$DISPLAY_GLMARK2_OS_ID" in
        ubuntu|debian|centos|rhel|fedora) dgs_desktop=1 ;;
    esac
    if [ "$DISPLAY_GLMARK2_OS_ID" = ubuntu ]; then
        if [ "$(display_detect_ubuntu_variant 2>/dev/null || true)" = server ]; then
            DISPLAY_GLMARK2_REASON="Ubuntu Server is headless, no Wayland compositor applies"
            return 2
        fi
        if [ "$DISPLAY_GLMARK2_MODE" = base ]; then
            DISPLAY_GLMARK2_REASON="Ubuntu Desktop supports the Qualcomm overlay stack, use the default mode or --overlay"
            return 2
        fi
        [ -n "$dgs_gbm" ] || dgs_gbm="libgbm-msm"
    fi
    [ -n "$dgs_gbm" ] || dgs_gbm="libgbm-msm1"

    if ! command -v glmark2-es2-wayland >/dev/null 2>&1 &&
       command -v pkg_ensure_command >/dev/null 2>&1; then
        pkg_ensure_command glmark2-es2-wayland >/dev/null 2>&1 || true
        hash -r 2>/dev/null || true
    fi
    if ! command -v glmark2-es2-wayland >/dev/null 2>&1; then
        DISPLAY_GLMARK2_REASON="glmark2-es2-wayland is not installed and package recovery did not provide it"
        return 2
    fi
    if ! display_ensure_weston_test_dependencies glmark2-es2-wayland; then
        DISPLAY_GLMARK2_REASON="Weston client dependencies are unavailable"
        return 2
    fi

    if [ "$dgs_desktop" -eq 1 ]; then
        display_prepare_desktop_graphics_stack "$dgs_test" "$DISPLAY_GLMARK2_MODE" \
            "${GPU_MODULE:-msm_kgsl}" "$dgs_gpu_dev" "$dgs_gbm"
        case "$?" in
            0) ;;
            2)
                DISPLAY_GLMARK2_REASON="desktop graphics stack reports the requested mode is not applicable"
                return 2
                ;;
            *)
                DISPLAY_GLMARK2_REASON="desktop graphics stack preparation failed for mode=$DISPLAY_GLMARK2_MODE"
                return 1
                ;;
        esac
    fi

    display_detect_build_flavour
    case "${DISPLAY_BUILD_FLAVOUR:-base}" in
        overlay) ;;
        *)
            DISPLAY_BUILD_FLAVOUR="base"
            DISPLAY_EGL_VENDOR_JSON=""
            ;;
    esac
    log_info "Detected graphics flavour, ${DISPLAY_BUILD_FLAVOUR}, requested mode, $DISPLAY_GLMARK2_MODE"

    if [ "$dgs_desktop" -eq 1 ] && [ "$DISPLAY_GLMARK2_MODE" = auto ]; then
        if [ "$DISPLAY_BUILD_FLAVOUR" = overlay ]; then
            if ! display_select_egl_vendor adreno; then
                DISPLAY_GLMARK2_REASON="failed to select the detected Adreno EGL vendor"
                return 1
            fi
        elif ! display_select_egl_vendor mesa; then
            DISPLAY_GLMARK2_REASON="detected base stack has no usable Mesa EGL vendor"
            return 2
        fi
    fi

    case "$DISPLAY_GLMARK2_MODE:$DISPLAY_BUILD_FLAVOUR" in
        base:overlay)
            DISPLAY_GLMARK2_REASON="base mode requested but the Qualcomm overlay is active, a reboot may be required"
            return 2
            ;;
        overlay:base)
            DISPLAY_GLMARK2_REASON="overlay mode requested but the Adreno overlay is not active, a reboot may be required"
            return 2
            ;;
    esac

    if [ "$dgs_desktop" -eq 0 ] &&
       [ "$DISPLAY_BUILD_FLAVOUR" = overlay ] &&
       [ -n "${DISPLAY_EGL_VENDOR_JSON:-}" ]; then
        __EGL_VENDOR_LIBRARY_FILENAMES="$DISPLAY_EGL_VENDOR_JSON"
        export __EGL_VENDOR_LIBRARY_FILENAMES
        log_info "EGL vendor override, $__EGL_VENDOR_LIBRARY_FILENAMES"
    fi

    if [ "$DISPLAY_BUILD_FLAVOUR" = overlay ]; then
        if [ ! -c "$dgs_gpu_dev" ]; then
            DISPLAY_GLMARK2_REASON="overlay graphics stack is active but $dgs_gpu_dev is not a character device"
            return 1
        fi
        DISPLAY_GLMARK2_HOLD_DEVICE="$dgs_gpu_dev"
    fi

    if [ "$dgs_onscreen" = 1 ] &&
       ! display_log_snapshot_and_require_connector "$dgs_test" 200; then
        DISPLAY_GLMARK2_REASON="no connected DRM connector for an onscreen variant"
        return 2
    fi

    if [ "$dgs_desktop" -eq 1 ]; then
        if [ "$DISPLAY_GLMARK2_OS_ID" = ubuntu ] && display_adopt_gnome_wayland_session; then
            log_info "Using the active GNOME Wayland session"
        else
            weston_prepare_runtime "$dgs_test" "$dgs_wait" client "$dgs_relaunch"
            dgs_rc=$?
            case "$dgs_rc" in
                0) ;;
                1|2)
                    DISPLAY_GLMARK2_REASON="no Wayland socket could be adopted or started (weston_prepare_runtime rc=$dgs_rc)"
                    return 2
                    ;;
                *)
                    DISPLAY_GLMARK2_REASON="Weston runtime is present but not usable (weston_prepare_runtime rc=$dgs_rc)"
                    return 1
                    ;;
            esac
        fi
    else
        if ! display_prepare_image_weston_runtime "$dgs_test" "$dgs_wait" "$DISPLAY_BUILD_FLAVOUR"; then
            DISPLAY_GLMARK2_REASON="no image-provided Weston runtime could be adopted"
            return 2
        fi
        if ! wayland_connection_ok; then
            DISPLAY_GLMARK2_REASON="Wayland socket ${DISPLAY_WAYLAND_SOCKET:-<unknown>} was adopted but a client cannot connect"
            return 1
        fi
    fi

    log_info "Wayland socket, ${DISPLAY_WAYLAND_SOCKET:-${WAYLAND_DISPLAY:-<unknown>}}, user=${DISPLAY_WAYLAND_SESSION_USER:-current-user}"
    return 0
}

# display_glmark2_exec <log> <timeout-secs> <command> [args...]
# Run a Wayland client in the adopted session under the managed deadline,
# output to <log>. Sets DISPLAY_GLMARK2_RC and DISPLAY_GLMARK2_EXPIRED.
# Cleanup is managed_timeout_cancel_bounded in the caller's trap.
# Returns: 0 when the client was launched, 3 when a cross-user session lacks
# setsid or runuser.
display_glmark2_exec() {
    dge_log="$1"
    dge_timeout="$2"
    shift 2
    MANAGED_TIMEOUT_USE_SESSION=0
    if [ -n "${DISPLAY_WAYLAND_SESSION_USER:-}" ] &&
       [ -n "${DISPLAY_WAYLAND_SESSION_RUNTIME_DIR:-}" ] &&
       [ -n "${DISPLAY_WAYLAND_SOCKET:-}" ] &&
       [ "$(id -un)" != "$DISPLAY_WAYLAND_SESSION_USER" ]; then
        for dge_tool in setsid runuser; do
            if ! command -v "$dge_tool" >/dev/null 2>&1; then
                DISPLAY_GLMARK2_REASON="$dge_tool is required for an owned cross-user client"
                return 3
            fi
        done
        MANAGED_TIMEOUT_USE_SESSION=1
    fi
    # shellcheck disable=SC2016 # Positional parameters expand in the launcher shell.
    run_with_managed_timeout "$dge_timeout" "$PWD" glmark2 sh -c '
        . "$1/functestlib.sh"
        . "$1/lib_display.sh"
        DISPLAY_WAYLAND_SESSION_USER="$2"
        DISPLAY_WAYLAND_SESSION_HOME="$3"
        DISPLAY_WAYLAND_SESSION_RUNTIME_DIR="$4"
        DISPLAY_WAYLAND_SOCKET="$5"
        shift 5
        display_run_in_wayland_session --exec "$@"
    ' sh "$TOOLS" \
        "${DISPLAY_WAYLAND_SESSION_USER:-}" \
        "${DISPLAY_WAYLAND_SESSION_HOME:-/}" \
        "${DISPLAY_WAYLAND_SESSION_RUNTIME_DIR:-}" \
        "${DISPLAY_WAYLAND_SOCKET:-}" "$@" >"$dge_log" 2>&1
    DISPLAY_GLMARK2_RC=$?
    DISPLAY_GLMARK2_EXPIRED="${MANAGED_TIMEOUT_EXPIRED:-0}"
    return 0
}

# display_glmark2_check_log <log> <expected-scenes> <label> [expected-surface]
# Judge one finished glmark2 log: hardware renderer, one numeric positive FPS
# per requested scene and a numeric positive score. Prints the banner and the
# per-scene table on every verdict. Sets DISPLAY_GLMARK2_VENDOR, _RENDERER,
# _VERSION, _SCORE, _SCENES (count) and DISPLAY_GLMARK2_REASON on failure.
# Writes <log>.scenes.tsv. Returns 0 when valid, 1 otherwise.
display_glmark2_check_log() {
    dgc_log="$1"
    dgc_expected="$2"
    dgc_label="$3"
    dgc_surface="${4:-}"
    DISPLAY_GLMARK2_REASON=""
    DISPLAY_GLMARK2_VENDOR="$(display_glmark2_banner_field "$dgc_log" GL_VENDOR)"
    DISPLAY_GLMARK2_RENDERER="$(display_glmark2_banner_field "$dgc_log" GL_RENDERER)"
    DISPLAY_GLMARK2_VERSION="$(display_glmark2_banner_field "$dgc_log" GL_VERSION)"
    dgc_surf_seen="$(display_glmark2_banner_field "$dgc_log" "Surface Size")"
    DISPLAY_GLMARK2_SCORE="$(display_glmark2_score "$dgc_log")"
    display_glmark2_scene_table "$dgc_log" >"$dgc_log.scenes.tsv"
    DISPLAY_GLMARK2_SCENES="$(grep -c . "$dgc_log.scenes.tsv" || true)"

    log_info "[$dgc_label] GL_VENDOR=${DISPLAY_GLMARK2_VENDOR:-<none>} GL_RENDERER=${DISPLAY_GLMARK2_RENDERER:-<none>} GL_VERSION=${DISPLAY_GLMARK2_VERSION:-<none>}"
    log_info "[$dgc_label] surface='${dgc_surf_seen:-<none>}' scenes=$DISPLAY_GLMARK2_SCENES/$dgc_expected score=${DISPLAY_GLMARK2_SCORE:-<none>}"
    log_info "[$dgc_label] scene table (scene fps frametime_ms):"
    sed -n '1,64p' "$dgc_log.scenes.tsv" | while IFS="$(printf '\t')" read -r dgc_s dgc_f dgc_t; do
        log_info "[$dgc_label]   $dgc_s fps=$dgc_f frametime=${dgc_t}ms"
    done

    if [ -z "$DISPLAY_GLMARK2_RENDERER" ]; then
        DISPLAY_GLMARK2_REASON="[$dgc_label] GL_RENDERER missing from the glmark2 banner"
        return 1
    fi
    case "$(egli_classify_pipeline "" "$DISPLAY_GLMARK2_VENDOR" "$DISPLAY_GLMARK2_RENDERER")" in
        CPU*)
            DISPLAY_GLMARK2_REASON="[$dgc_label] software renderer: vendor='$DISPLAY_GLMARK2_VENDOR' renderer='$DISPLAY_GLMARK2_RENDERER'"
            return 1
            ;;
    esac
    if ! display_glmark2_renderer_is_qcom_gpu "$DISPLAY_GLMARK2_VENDOR" "$DISPLAY_GLMARK2_RENDERER"; then
        DISPLAY_GLMARK2_REASON="[$dgc_label] renderer is not the Qualcomm GPU driver (FD/Turnip/Adreno): vendor='$DISPLAY_GLMARK2_VENDOR' renderer='$DISPLAY_GLMARK2_RENDERER'"
        return 1
    fi
    if [ "$DISPLAY_GLMARK2_SCENES" -ne "$dgc_expected" ]; then
        DISPLAY_GLMARK2_REASON="[$dgc_label] $DISPLAY_GLMARK2_SCENES of $dgc_expected requested scenes reported FPS and frame time"
        return 1
    fi
    dgc_zero="$(awk -F '\t' '$2 + 0 <= 0 || $3 + 0 <= 0 { print $1 }' "$dgc_log.scenes.tsv" | head -n 3 | tr '\n' ';')"
    if [ -n "$dgc_zero" ]; then
        DISPLAY_GLMARK2_REASON="[$dgc_label] scene(s) with zero FPS or frame time: $dgc_zero"
        return 1
    fi
    case "$DISPLAY_GLMARK2_SCORE" in
        ''|*[!0-9.]*|.*|*.|*.*.*)
            DISPLAY_GLMARK2_REASON="[$dgc_label] glmark2 Score is not numeric: '${DISPLAY_GLMARK2_SCORE:-<none>}'"
            return 1
            ;;
    esac
    if ! awk -v s="$DISPLAY_GLMARK2_SCORE" 'BEGIN { exit !(s > 0) }'; then
        DISPLAY_GLMARK2_REASON="[$dgc_label] glmark2 Score is not above zero: $DISPLAY_GLMARK2_SCORE"
        return 1
    fi
    if [ -n "$dgc_surface" ] && [ -n "$dgc_surf_seen" ]; then
        case "$dgc_surf_seen" in
            "$dgc_surface"*) ;;
            *)
                DISPLAY_GLMARK2_REASON="[$dgc_label] requested surface $dgc_surface but glmark2 reports '$dgc_surf_seen'"
                return 1
                ;;
        esac
    fi
    return 0
}

# display_glmark2_run_once <label> <out-dir> <timeout-secs> <expected-scenes> <expected-surface> <args...>
# Run glmark2-es2-wayland once with <args>, then judge exit status, kernel GPU
# faults in the run window, the log (display_glmark2_check_log) and, on the
# overlay stack, that the process held DISPLAY_GLMARK2_HOLD_DEVICE while it ran.
# Evidence: <out-dir>/<label>.log, .scenes.tsv, .dmesg, .hold.
# Returns: 0 valid, 1 FAIL (reason in DISPLAY_GLMARK2_REASON), 3 SKIP.
display_glmark2_run_once() {
    dgr_label="$1"
    dgr_dir="$2"
    dgr_timeout="$3"
    dgr_expected="$4"
    dgr_surface="$5"
    shift 5
    dgr_log="$dgr_dir/$dgr_label.log"
    mkdir -p "$dgr_dir" || return 1
    DISPLAY_GLMARK2_REASON=""

    dgr_mark="$(kernel_log_mark 2>/dev/null || true)"
    if [ -n "${DISPLAY_GLMARK2_HOLD_DEVICE:-}" ]; then
        display_glmark2_hold_watch_start "$DISPLAY_GLMARK2_HOLD_DEVICE" "$dgr_dir/$dgr_label.hold"
    fi
    log_info "[$dgr_label] command: glmark2-es2-wayland $* (timeout ${dgr_timeout}s)"
    display_glmark2_exec "$dgr_log" "$dgr_timeout" glmark2-es2-wayland "$@"
    dgr_launch=$?
    display_glmark2_hold_watch_stop
    if [ "$dgr_launch" -ne 0 ]; then
        return 3
    fi

    dgr_faults=""
    if [ -n "$dgr_mark" ] && kernel_log_since "$dgr_mark" "$dgr_dir/$dgr_label.dmesg"; then
        dgr_faults="$(gpu_kernel_log_faults "$dgr_dir/$dgr_label.dmesg" | head -n 40)"
    else
        log_warn "[$dgr_label] kernel log window unavailable, GPU fault scan not performed"
    fi

    if [ "$DISPLAY_GLMARK2_RC" -ne 0 ]; then
        log_info "[$dgr_label] last glmark2 output:"
        tail -n 40 "$dgr_log" | while IFS= read -r dgr_line; do
            log_info "[$dgr_label]   $dgr_line"
        done
        DISPLAY_GLMARK2_REASON="[$dgr_label] glmark2 exited rc=$DISPLAY_GLMARK2_RC deadline_expired=$DISPLAY_GLMARK2_EXPIRED"
        [ -z "$dgr_faults" ] || log_info "[$dgr_label] GPU kernel faults: $dgr_faults"
        return 1
    fi

    if [ -n "$dgr_faults" ]; then
        log_info "[$dgr_label] GPU kernel faults in the run window:"
        printf '%s\n' "$dgr_faults"
        DISPLAY_GLMARK2_REASON="[$dgr_label] msm/KGSL GPU fault logged during the run, first: $(printf '%s\n' "$dgr_faults" | head -n 1)"
        return 1
    fi

    if ! display_glmark2_check_log "$dgr_log" "$dgr_expected" "$dgr_label" "$dgr_surface"; then
        log_info "[$dgr_label] last glmark2 output:"
        tail -n 30 "$dgr_log" | while IFS= read -r dgr_line; do
            log_info "[$dgr_label]   $dgr_line"
        done
        return 1
    fi

    if [ -n "${DISPLAY_GLMARK2_HOLD_DEVICE:-}" ]; then
        dgr_hits="$(grep -c . "$dgr_dir/$dgr_label.hold" 2>/dev/null || true)"
        log_info "[$dgr_label] $DISPLAY_GLMARK2_HOLD_DEVICE held by glmark2 in ${dgr_hits:-0} poll(s): $(head -n 1 "$dgr_dir/$dgr_label.hold" 2>/dev/null)"
        if [ "${dgr_hits:-0}" -eq 0 ]; then
            DISPLAY_GLMARK2_REASON="[$dgr_label] overlay stack: glmark2 never held $DISPLAY_GLMARK2_HOLD_DEVICE while running"
            return 1
        fi
    fi
    return 0
}

# display_glmark2_overlap_pct GL_START GL_END EGL_START EGL_END
# Prints the share of the glmark2 interval that the second client also covered
# (intersection of the two intervals, not their union), as an integer percent.
display_glmark2_overlap_pct() {
    dop_gs="$1"; dop_ge="$2"; dop_es="$3"; dop_ee="$4"
    dop_len=$((dop_ge - dop_gs))
    if [ "$dop_len" -le 0 ]; then
        echo 0
        return 0
    fi
    dop_s=$dop_gs
    if [ "$dop_es" -gt "$dop_s" ]; then dop_s=$dop_es; fi
    dop_e=$dop_ge
    if [ "$dop_ee" -lt "$dop_e" ]; then dop_e=$dop_ee; fi
    dop_ov=$((dop_e - dop_s))
    if [ "$dop_ov" -lt 0 ]; then dop_ov=0; fi
    echo $((dop_ov * 100 / dop_len))
}
