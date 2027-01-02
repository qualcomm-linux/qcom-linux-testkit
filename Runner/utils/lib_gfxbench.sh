#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Helpers for the sideloaded GFXBench Wayland suites (overlay image only).
# shellcheck disable=SC2034 # Result variables are consumed by the suites.
# Requires functestlib.sh, lib_display.sh and lib_glmark2.sh to be sourced.

# gfxbench_test_id <name>
# Map a friendly test name to the GFXBench test identifier.
gfxbench_test_id() {
    case "$1" in
        manhattan31|manhattan_es31|gl_manhattan31) echo "gl_manhattan31" ;;
        carchase|car_chase|gl_4) echo "gl_4" ;;
        *) return 1 ;;
    esac
}

# gfxbench_locate <binary-override> <data-dir-override> [payload-dir]
# Find the sideloaded licensed binary and data directory. With no binary
# override, probe [payload-dir] first (the extracted top directory of a
# staged gfxbench payload, holding testfw_app and data/), then the fixed
# sideload directories. A payload binary without the execute bit gets u+x.
# Exports GFXBENCH_BIN, GFXBENCH_DATA and GFXBENCH_BIN_SOURCE. Returns 0
# found, 2 not sideloaded (SKIP, reason in GFXBENCH_REASON).
gfxbench_locate() {
    glb_bin="$1"
    glb_data="$2"
    glb_payload="${3:-}"
    GFXBENCH_BIN=""
    GFXBENCH_DATA=""
    GFXBENCH_REASON=""
    GFXBENCH_BIN_SOURCE="override"
    glb_probed=""
    if [ -z "$glb_bin" ]; then
        for glb_dir in ${glb_payload:+"$glb_payload"} /opt/gfxbench /usr/local/gfxbench /data/gfxbench /var/gfxbench /home/root/gfxbench; do
            glb_probed="${glb_probed:+$glb_probed }$glb_dir"
            for glb_name in testfw_app gfxbench_gl gfxbench; do
                if [ "$glb_dir" = "$glb_payload" ] && [ -f "$glb_dir/$glb_name" ] && [ ! -x "$glb_dir/$glb_name" ]; then
                    if chmod u+x "$glb_dir/$glb_name" 2>/dev/null; then
                        log_info "gfxbench_locate: set u+x on staged $glb_dir/$glb_name"
                    else
                        log_warn "gfxbench_locate: staged $glb_dir/$glb_name is not executable and chmod u+x failed"
                    fi
                fi
                if [ -x "$glb_dir/$glb_name" ]; then
                    glb_bin="$glb_dir/$glb_name"
                    if [ "$glb_dir" = "$glb_payload" ]; then
                        GFXBENCH_BIN_SOURCE="staged payload (--app-dir)"
                    else
                        GFXBENCH_BIN_SOURCE="sideload search"
                    fi
                    break 2
                fi
            done
        done
        log_info "gfxbench_locate: probed testfw_app|gfxbench_gl|gfxbench under: $glb_probed"
    fi
    if [ -z "$glb_bin" ] || [ ! -x "$glb_bin" ]; then
        if [ -n "$glb_payload" ] && [ -z "$1" ]; then
            GFXBENCH_REASON="licensed GFXBench binary not found in the staged payload $glb_payload nor under ${glb_probed#"$glb_payload "} (the payload must hold testfw_app and data/)"
        else
            GFXBENCH_REASON="licensed GFXBench binary is not sideloaded (${glb_bin:+$glb_bin is not executable; }set --bin, --app-dir, or place testfw_app under /opt/gfxbench)"
        fi
        return 2
    fi
    if [ -z "$glb_data" ]; then
        for glb_dir in "$(dirname "$glb_bin")/data" "$(dirname "$glb_bin")" /opt/gfxbench/data /data/gfxbench/data; do
            if [ -d "$glb_dir" ] && [ -n "$(ls -A "$glb_dir" 2>/dev/null)" ]; then
                glb_data="$glb_dir"
                break
            fi
        done
    fi
    if [ -z "$glb_data" ] || [ ! -d "$glb_data" ]; then
        GFXBENCH_REASON="GFXBench data directory is not sideloaded next to $glb_bin (set --data-dir)"
        return 2
    fi
    GFXBENCH_BIN="$glb_bin"
    GFXBENCH_DATA="$glb_data"
    return 0
}

# gfxbench_setup <testname> <wait-secs>
# Overlay image Weston runtime. Returns 0 ready, 1 failed, 2 SKIP; reason in
# GFXBENCH_REASON. Exports GFXBENCH_GPU_DEV (node the run must hold).
gfxbench_setup() {
    gbs_test="$1"
    gbs_wait="$2"
    gbs_dev="${GPU_OVERLAY_DEVICE:-/dev/kgsl-3d0}"
    GFXBENCH_REASON=""
    GFXBENCH_GPU_DEV=""
    display_detect_build_flavour
    if [ "${DISPLAY_BUILD_FLAVOUR:-base}" != overlay ]; then
        GFXBENCH_REASON="Config 2/overlay image only: flavour=${DISPLAY_BUILD_FLAVOUR:-base}, Adreno userspace (qcom-adreno, kgsl-dlkm) is not shipped"
        return 2
    fi
    if [ -n "${DISPLAY_EGL_VENDOR_JSON:-}" ]; then
        __EGL_VENDOR_LIBRARY_FILENAMES="$DISPLAY_EGL_VENDOR_JSON"
        export __EGL_VENDOR_LIBRARY_FILENAMES
    fi
    if [ ! -c "$gbs_dev" ]; then
        GFXBENCH_REASON="overlay stack active but $gbs_dev is not a character device"
        return 1
    fi
    GFXBENCH_GPU_DEV="$gbs_dev"
    if ! display_prepare_image_weston_runtime "$gbs_test" "$gbs_wait" overlay; then
        GFXBENCH_REASON="no image-provided Weston runtime could be adopted"
        return 2
    fi
    if ! wayland_connection_ok; then
        GFXBENCH_REASON="Wayland socket ${DISPLAY_WAYLAND_SOCKET:-<unknown>} adopted but a client cannot connect"
        return 1
    fi
    return 0
}

# gfxbench_hold_scan <device> <binary-basename> <out-file>
gfxbench_hold_scan() {
    ghs_dev="$1"
    ghs_base="$2"
    ghs_out="$3"
    for ghs_dir in /proc/[0-9]*; do
        [ -r "$ghs_dir/comm" ] || continue
        read -r ghs_comm <"$ghs_dir/comm" 2>/dev/null || continue
        case "$ghs_base" in
            "$ghs_comm"*) ;;
            *) case "$ghs_comm" in "$ghs_base"*) ;; *) continue ;; esac ;;
        esac
        for ghs_fd in "$ghs_dir"/fd/*; do
            [ -e "$ghs_fd" ] || continue
            if [ "$(readlink "$ghs_fd" 2>/dev/null)" = "$ghs_dev" ]; then
                printf '%s %s\n' "${ghs_dir#/proc/}" "$ghs_comm" >>"$ghs_out"
                break
            fi
        done
    done
    return 0
}

# gfxbench_parse <log>
# Print "fps<TAB>frames<TAB>renderer" from the benchmark output. Accepts the
# JSON result ("fps", "frame_count"/"num_frames"/"frames") and text forms
# ("FPS: N", "N fps", "frames: N"). The LAST fps/frames match wins (the final
# summary follows progress and per-scene lines); the renderer is the first one
# printed. Missing fields are printed as empty.
gfxbench_parse() {
    [ -r "$1" ] || return 1
    awk '
        function num(s,   m) { if (match(s, /[0-9]+(\.[0-9]+)?/)) return substr(s, RSTART, RLENGTH); return "" }
        {
            line = $0
            l = tolower(line)
            if (match(l, /"fps"[ \t]*:[ \t]*"?[0-9.]+/)) fps = num(substr(l, RSTART + 5))
            else if (match(l, /fps[ \t]*[:=][ \t]*[0-9.]+/)) fps = num(substr(l, RSTART + 3))
            else if (match(l, /[0-9.]+[ \t]*fps/)) fps = num(substr(l, RSTART))
            if (match(l, /"(frame_count|num_frames|frames)"[ \t]*:[ \t]*"?[0-9]+/)) { t = substr(l, RSTART); sub(/^[^:]*:/, "", t); frames = num(t) }
            else if (match(l, /(frame_count|num_frames|frames)[ \t]*[:=][ \t]*[0-9]+/)) { t = substr(l, RSTART); sub(/^[^:=]*[:=]/, "", t); frames = num(t) }
            if (rend == "" && match(l, /gl_renderer[^a-z0-9]*/)) { t = substr(line, RSTART + RLENGTH); rend = t }
            else if (rend == "" && match(l, /"renderer"[ \t]*:[ \t]*"[^"]*"/)) { t = substr(line, RSTART, RLENGTH); sub(/^[^:]*:[ \t]*"/, "", t); sub(/"$/, "", t); rend = t }
        }
        END { printf "%s\t%s\t%s\n", fps, frames, rend }
    ' "$1"
}

# gfxbench_stop_watch
# Stop the GPU-hold watcher of a run in progress (idempotent). Suites call it
# from cleanup() so a signal during a run never leaves the loop behind.
gfxbench_stop_watch() {
    if [ -n "${GFXBENCH_WATCH_PID:-}" ]; then
        kill "$GFXBENCH_WATCH_PID" 2>/dev/null || true
        wait "$GFXBENCH_WATCH_PID" 2>/dev/null || true
        GFXBENCH_WATCH_PID=""
    fi
    return 0
}

# gfxbench_run_once <label> <outdir> <timeout> <test-id> <width> <height> [extra args...]
# Run the sideloaded benchmark once under the Wayland session. Sets
# GFXBENCH_FPS, GFXBENCH_FRAMES, GFXBENCH_RENDERER, GFXBENCH_REASON.
# Returns 0 valid, 1 invalid or failed, 3 cannot launch (SKIP).
gfxbench_run_once() {
    gro_label="$1"
    gro_dir="$2"
    gro_timeout="$3"
    gro_id="$4"
    gro_w="$5"
    gro_h="$6"
    shift 6
    gro_log="$gro_dir/$gro_label.log"
    GFXBENCH_FPS=""
    GFXBENCH_FRAMES=""
    GFXBENCH_RENDERER=""
    GFXBENCH_REASON=""
    GFXBENCH_SCAN_STATE=""
    mkdir -p "$gro_dir" || return 1
    gro_mark="$(kernel_log_mark 2>/dev/null || true)"
    gro_hold="$gro_dir/$gro_label.hold"
    : >"$gro_hold"
    gro_stop="$gro_dir/$gro_label.stop"
    rm -f "$gro_stop"
    gro_base="$(basename "$GFXBENCH_BIN")"
    gro_parent=$$
    (
        while [ ! -e "$gro_stop" ] && kill -0 "$gro_parent" 2>/dev/null; do
            gfxbench_hold_scan "$GFXBENCH_GPU_DEV" "$gro_base" "$gro_hold"
            sleep 1
        done
    ) &
    gro_watch=$!
    GFXBENCH_WATCH_PID=$gro_watch
    log_info "[$gro_label] command: $GFXBENCH_BIN -b $GFXBENCH_DATA -t $gro_id -w $gro_w -h $gro_h --gfx egl $* (timeout ${gro_timeout}s, WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-<unset>}, cwd=$GFXBENCH_DATA)"
    display_glmark2_exec "$gro_log" "$gro_timeout" "$GFXBENCH_BIN" -b "$GFXBENCH_DATA" -t "$gro_id" -w "$gro_w" -h "$gro_h" --gfx egl "$@"
    gro_launch=$?
    : >"$gro_stop"
    gfxbench_stop_watch
    rm -f "$gro_stop"
    if [ "$gro_launch" -ne 0 ]; then
        GFXBENCH_REASON="${DISPLAY_GLMARK2_REASON:-launcher unavailable}"
        return 3
    fi

    gro_faults=""
    if [ -n "$gro_mark" ] && kernel_log_since "$gro_mark" "$gro_dir/$gro_label.dmesg"; then
        gpu_kernel_log_faults "$gro_dir/$gro_label.dmesg" >"$gro_dir/$gro_label.faults" 2>/dev/null || true
        gro_faults="$(head -n 40 "$gro_dir/$gro_label.faults")"
        GFXBENCH_SCAN_STATE="performed"
        gfxbench_fault_scan_report "$gro_label" "$gro_dir/$gro_label.dmesg" "$gro_dir/$gro_label.faults"
    else
        GFXBENCH_SCAN_STATE="NOT performed (kernel log window unavailable, DMESG_ACCESS_STATUS=${DMESG_ACCESS_STATUS:-unknown}, mark='${gro_mark:-none}')"
        log_warn "[$gro_label] GPU fault scan $GFXBENCH_SCAN_STATE; the verdict rests on FPS, frames and renderer only"
    fi
    log_info "[$gro_label] exit rc=$DISPLAY_GLMARK2_RC deadline_expired=$DISPLAY_GLMARK2_EXPIRED; last output:"
    tail -n 25 "$gro_log" | while IFS= read -r gro_line; do
        log_info "[$gro_label]   $gro_line"
    done
    if [ -n "$gro_faults" ]; then
        printf '%s\n' "$gro_faults"
        GFXBENCH_REASON="[$gro_label] GPU fault logged during the run, first: $(printf '%s\n' "$gro_faults" | head -n 1)"
        return 1
    fi
    if [ "$DISPLAY_GLMARK2_RC" -ne 0 ]; then
        GFXBENCH_REASON="[$gro_label] $(basename "$GFXBENCH_BIN") exited rc=$DISPLAY_GLMARK2_RC deadline_expired=$DISPLAY_GLMARK2_EXPIRED (crash, freeze or timeout)"
        return 1
    fi
    gro_parsed="$(gfxbench_parse "$gro_log")"
    GFXBENCH_FPS="$(printf '%s' "$gro_parsed" | cut -f1)"
    GFXBENCH_FRAMES="$(printf '%s' "$gro_parsed" | cut -f2)"
    GFXBENCH_RENDERER="$(printf '%s' "$gro_parsed" | cut -f3)"
    gro_hits="$(grep -c . "$gro_hold" 2>/dev/null || true)"
    log_info "[$gro_label] parsed fps=${GFXBENCH_FPS:-<none>} frames=${GFXBENCH_FRAMES:-<none>} renderer='${GFXBENCH_RENDERER:-<not printed>}' gpu_node_holds=${gro_hits:-0} ($GFXBENCH_GPU_DEV)"
    case "$GFXBENCH_FPS" in
        ''|*[!0-9.]*) GFXBENCH_REASON="[$gro_label] no numeric FPS in the benchmark output"; return 1 ;;
    esac
    if ! awk -v f="$GFXBENCH_FPS" 'BEGIN { exit !(f + 0 > 0) }'; then
        GFXBENCH_REASON="[$gro_label] FPS $GFXBENCH_FPS is not positive"
        return 1
    fi
    case "$GFXBENCH_FRAMES" in
        ''|*[!0-9]*|0) GFXBENCH_REASON="[$gro_label] frame count missing or zero (got '${GFXBENCH_FRAMES:-<none>}')"; return 1 ;;
    esac
    if [ -n "$GFXBENCH_RENDERER" ]; then
        if ! display_glmark2_renderer_is_qcom_gpu "" "$GFXBENCH_RENDERER"; then
            GFXBENCH_REASON="[$gro_label] software renderer '$GFXBENCH_RENDERER', expected Adreno/Freedreno"
            return 1
        fi
    elif [ "${gro_hits:-0}" -eq 0 ]; then
        GFXBENCH_REASON="[$gro_label] no renderer reported and $GFXBENCH_GPU_DEV was never held, hardware rendering not proven"
        return 1
    fi
    return 0
}

# GPU fault rules of gpu_kernel_log_faults (lib_display.sh), used only to
# name the rule each counted line matched. The verdict comes from that helper.
GFXBENCH_GPU_FAULT_RULES='\*\*\* gpu fault|gpu fault ring [0-9]|hangcheck (detected gpu lockup|recover)|[^ ]+ [0-9a-f]+\.(gpu|gmu): .*(\*ERROR\*|timed out|timeout|fail)|(GPU|LPAC) PAGE FAULT|GPU hang detected|gpu timeout ctx [0-9]|Fault id:[0-9]+|Fault in global memory|fault and GX is|kgsl kgsl-3d0: .*([Tt]imed out|timeout|[Ff]ail)|msm_gpu|adreno|a[2-8]xx_|msm_gem|msm_ringbuffer|freedreno|kgsl'

# gfxbench_fault_scan_report <label> <window-file> <faults-file>
# Print the GPU fault scan parameters, each counted line with the rule it
# matched, and the collected/benign/counted summary. The scan has no benign
# filter: every line gpu_kernel_log_faults returns is counted.
gfxbench_fault_scan_report() {
    gfsr_window=$(grep -c . "$2" 2>/dev/null || true)
    gfsr_counted=$(grep -c . "$3" 2>/dev/null || true)
    log_info "[$1] GPU fault scan: source=kernel log since the launch mark ($2), window=${gfsr_window:-0} line(s), rules=gpu_kernel_log_faults: msm fault/hangcheck, GPU/GMU errors, KGSL page fault/hang/timeout, oops/WARN blocks attributed to msm_gpu|adreno|a[2-8]xx_|msm_gem|msm_ringbuffer|freedreno|kgsl; benign filter=none"
    kernel_log_scan_annotate "$1 GPU-FAULT" 'rule?' "$3" 40 "$GFXBENCH_GPU_FAULT_RULES"
    gfsr_first=""
    if [ "${gfsr_counted:-0}" -gt 0 ]; then
        gfsr_first=" first='$(head -n 1 "$3")'"
    fi
    log_info "[$1] GPU fault scan summary: collected=${gfsr_counted:-0} benign=0 counted=${gfsr_counted:-0}$gfsr_first"
}

# gfxbench_detect_size
# Print "WxH" of the first connected DRM connector's preferred mode, and set
# GFXBENCH_SIZE_SOURCE. Falls back to 1920x1080 when none is readable.
gfxbench_detect_size() {
    for gds_c in /sys/class/drm/card*-*; do
        [ -r "$gds_c/status" ] || continue
        read -r gds_st <"$gds_c/status" 2>/dev/null || continue
        [ "$gds_st" = connected ] || continue
        gds_mode="$(head -n 1 "$gds_c/modes" 2>/dev/null)"
        case "$gds_mode" in
            [0-9]*x[0-9]*)
                GFXBENCH_SIZE_SOURCE="$gds_c/modes"
                printf '%s\n' "${gds_mode%%[!0-9x]*}"
                return 0
                ;;
        esac
    done
    GFXBENCH_SIZE_SOURCE="fallback (no connected connector mode readable)"
    printf '1920x1080\n'
    return 0
}
