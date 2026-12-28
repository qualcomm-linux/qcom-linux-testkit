#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# vkmark helper library. Requires functestlib.sh and lib_display.sh to be
# sourced first (Weston, DRM and display-manager helpers are reused from it).

# shellcheck disable=SC2034 # Results are exported to the sourcing suites.

###############################################################################
# vkmark (Vulkan benchmark) helpers
###############################################################################
# Shared by the Vulkan_Vkmark_* suites. Output format of vkmark (src/main.cpp,
# src/main_loop.cpp): a "Device Name:" and "Device UUID:" header, one
# "[scene] options ... FPS: N FrameTime: X ms" record per scene and a final
# "vkmark Score: N" line.

VKMARK_DEFAULT_SCENES="vertex texture shading cube clear effect2d desktop"
VKMARK_SW_DEVICE_REGEX='llvmpipe|lavapipe|swiftshader|softpipe|software|cpu'

# vkmark_parse_log <log> <table>
# Write one "scene fps frametime_ms" line per scene record of <log> to <table>.
# Exports VKMARK_SCORE (empty when absent), VKMARK_SCENES (records seen),
# VKMARK_SCENES_OK (records with a positive numeric FPS), VKMARK_RUN_UUID and
# VKMARK_RUN_NAME. Returns 0 when the log was readable, 1 otherwise.
vkmark_parse_log() {
    vpl_log="$1"
    vpl_table="$2"
    VKMARK_SCORE=""
    VKMARK_SCENES=0
    VKMARK_SCENES_OK=0
    VKMARK_RUN_UUID=""
    VKMARK_RUN_NAME=""
    : >"$vpl_table" 2>/dev/null || return 1
    [ -r "$vpl_log" ] || return 1

    vpl_out="$(
        awk -v table="$vpl_table" '
            function emit(s, f, t) {
                print s, f, t >> table
                scenes++
                if (f ~ /^[0-9]+$/ && f + 0 > 0) ok++
            }
            {
                line = $0
                if (match(line, /vkmark Score: *[0-9]+/)) {
                    v = substr(line, RSTART, RLENGTH)
                    sub(/.*: */, "", v)
                    score = v
                    next
                }
                if (line ~ /Device UUID:/) {
                    v = line
                    sub(/.*Device UUID: */, "", v)
                    sub(/[ \t\r]+$/, "", v)
                    uuid = v
                    next
                }
                if (line ~ /Device Name:/) {
                    v = line
                    sub(/.*Device Name: */, "", v)
                    sub(/[ \t\r]+$/, "", v)
                    name = v
                    next
                }
                if (match(line, /^\[[A-Za-z0-9_-]+\]/)) {
                    cur = substr(line, RSTART + 1, RLENGTH - 2)
                    pending = 1
                }
                if (match(line, /FPS: *[0-9]+/)) {
                    f = substr(line, RSTART, RLENGTH)
                    sub(/FPS: */, "", f)
                    ft = "-"
                    if (match(line, /FrameTime: *[0-9.]+/)) {
                        ft = substr(line, RSTART, RLENGTH)
                        sub(/FrameTime: */, "", ft)
                    }
                    if (cur == "") cur = "unknown"
                    emit(cur, f, ft)
                    pending = 0
                    cur = ""
                } else if (pending && line ~ /Failed with exception/) {
                    emit(cur, "0", "-")
                    pending = 0
                    cur = ""
                }
            }
            END {
                printf "%s|%d|%d|%s|%s\n", score, scenes + 0, ok + 0, uuid, name
            }
        ' "$vpl_log"
    )"
    VKMARK_SCORE="$(printf '%s\n' "$vpl_out" | cut -d'|' -f1)"
    VKMARK_SCENES="$(printf '%s\n' "$vpl_out" | cut -d'|' -f2)"
    VKMARK_SCENES_OK="$(printf '%s\n' "$vpl_out" | cut -d'|' -f3)"
    VKMARK_RUN_UUID="$(printf '%s\n' "$vpl_out" | cut -d'|' -f4)"
    VKMARK_RUN_NAME="$(printf '%s\n' "$vpl_out" | cut -d'|' -f5-)"
    [ -n "$VKMARK_SCENES" ] || VKMARK_SCENES=0
    [ -n "$VKMARK_SCENES_OK" ] || VKMARK_SCENES_OK=0
    return 0
}

# vkmark_scene_count <scene-list>
# Print the number of whitespace-separated scenes in the list.
vkmark_scene_count() {
    vsc_n=0
    for vsc_s in $1; do
        vsc_n=$((vsc_n + 1))
    done
    printf '%s\n' "$vsc_n"
}

# vkmark_verify_log <log> <table> <scene-list> [expected-uuid]
# Judge one finished run: numeric score, every requested scene with a positive
# FPS, and the expected device when given. Prints the decisive values on
# stdout. On failure VKMARK_REASON holds a one-line reason. Returns 0/1.
vkmark_verify_log() {
    vvl_log="$1"
    vvl_table="$2"
    vvl_scenes="$3"
    vvl_uuid="${4:-}"
    VKMARK_REASON=""

    if ! vkmark_parse_log "$vvl_log" "$vvl_table"; then
        VKMARK_REASON="vkmark log $vvl_log is unreadable"
        return 1
    fi
    vvl_want="$(vkmark_scene_count "$vvl_scenes")"
    log_info "vkmark parse: score='${VKMARK_SCORE:-none}' scenes=$VKMARK_SCENES ok=$VKMARK_SCENES_OK expected=$vvl_want device='${VKMARK_RUN_NAME:-?}' uuid='${VKMARK_RUN_UUID:-?}'"
    if [ -s "$vvl_table" ]; then
        log_info "per-scene table (scene fps frametime_ms):"
        sed -n '1,40p' "$vvl_table" | while IFS= read -r vvl_row; do
            log_info "  $vvl_row"
        done
    fi
    if [ -z "$VKMARK_SCORE" ]; then
        VKMARK_REASON="no numeric 'vkmark Score' in $vvl_log"
        return 1
    fi
    if [ "$VKMARK_SCENES" -ne "$vvl_want" ] || [ "$VKMARK_SCENES_OK" -ne "$vvl_want" ]; then
        VKMARK_REASON="scenes with FPS=$VKMARK_SCENES_OK of $VKMARK_SCENES reported, expected $vvl_want ($vvl_scenes)"
        return 1
    fi
    if [ "$VKMARK_SCORE" -le 0 ] 2>/dev/null; then
        VKMARK_REASON="vkmark Score is $VKMARK_SCORE"
        return 1
    fi
    if [ -n "$vvl_uuid" ]; then
        vvl_a="$(printf '%s' "$vvl_uuid" | tr '[:upper:]' '[:lower:]')"
        vvl_b="$(printf '%s' "$VKMARK_RUN_UUID" | tr '[:upper:]' '[:lower:]')"
        if [ "$vvl_a" != "$vvl_b" ]; then
            VKMARK_REASON="run used device uuid '${VKMARK_RUN_UUID:-none}', selected '$vvl_uuid'"
            return 1
        fi
    fi
    return 0
}

# vkmark_series_stats <file-with-one-number-per-line>
# Exports VKMARK_N, VKMARK_MIN, VKMARK_MAX, VKMARK_MEDIAN, VKMARK_MEAN and
# VKMARK_CV (population coefficient of variation in percent). Returns 1 when
# the file holds no number.
vkmark_series_stats() {
    vss_out="$(
        grep -E '^[0-9]+([.][0-9]+)?$' "$1" 2>/dev/null | sort -n | awk '
            { v[NR] = $1; s += $1 }
            END {
                if (NR == 0) exit 1
                mean = s / NR
                for (i = 1; i <= NR; i++) d += (v[i] - mean) ^ 2
                sd = sqrt(d / NR)
                if (NR % 2) med = v[(NR + 1) / 2]
                else med = (v[NR / 2] + v[NR / 2 + 1]) / 2
                cv = (mean > 0) ? 100 * sd / mean : 0
                printf "%d %s %s %.2f %.2f %.2f\n", NR, v[1], v[NR], med, mean, cv
            }
        '
    )" || return 1
    [ -n "$vss_out" ] || return 1
    VKMARK_N="$(printf '%s\n' "$vss_out" | cut -d' ' -f1)"
    VKMARK_MIN="$(printf '%s\n' "$vss_out" | cut -d' ' -f2)"
    VKMARK_MAX="$(printf '%s\n' "$vss_out" | cut -d' ' -f3)"
    VKMARK_MEDIAN="$(printf '%s\n' "$vss_out" | cut -d' ' -f4)"
    VKMARK_MEAN="$(printf '%s\n' "$vss_out" | cut -d' ' -f5)"
    VKMARK_CV="$(printf '%s\n' "$vss_out" | cut -d' ' -f6)"
    return 0
}

# vkmark_float_gt <a> <b>
# Return 0 when a > b (decimal numbers).
vkmark_float_gt() {
    awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'
}

# vkmark_preflight
# Locate vkmark and pick the first hardware Vulkan device from
# "vkmark --list-devices" (cross-checked with "vulkaninfo --summary" when it is
# installed). Exports VKMARK_BIN, VKMARK_DEVICE_NAME, VKMARK_DEVICE_UUID and
# VKMARK_REASON. Returns 0 ready, 10 vkmark absent, 11 no Vulkan device listed,
# 12 only software devices, 13 vkmark could not list devices.
vkmark_preflight() {
    VKMARK_BIN="$(command -v vkmark 2>/dev/null || true)"
    VKMARK_DEVICE_NAME=""
    VKMARK_DEVICE_UUID=""
    VKMARK_REASON=""
    if [ -z "$VKMARK_BIN" ]; then
        VKMARK_REASON="vkmark is not installed in PATH"
        return 10
    fi
    vp_list="${VKMARK_WORK_DIR:-/tmp}/vkmark-list-devices.log"
    mkdir -p "$(dirname "$vp_list")" 2>/dev/null || true
    "$VKMARK_BIN" --list-devices >"$vp_list" 2>&1
    vp_rc=$?
    log_info "vkmark --list-devices rc=$vp_rc"
    sed -n '1,60p' "$vp_list" | while IFS= read -r vp_line; do
        log_info "[list-devices] $vp_line"
    done
    if ! grep -q 'Device Name:' "$vp_list"; then
        if [ "$vp_rc" -ne 0 ]; then
            VKMARK_REASON="vkmark --list-devices failed rc=$vp_rc: $(head -n 1 "$vp_list")"
            return 13
        fi
        VKMARK_REASON="vkmark --list-devices reported no Vulkan physical device"
        return 11
    fi
    vp_sw=""
    if command -v vulkaninfo >/dev/null 2>&1; then
        vp_sw="$(vulkaninfo --summary 2>/dev/null |
            awk '/deviceType/ && /_CPU/ { cpu = 1 } /deviceName/ && cpu { sub(/.*= */, ""); print; cpu = 0 } /deviceName/ { cpu = 0 }')"
    fi
    vp_pick="$(
        awk -v rx="$VKMARK_SW_DEVICE_REGEX" -v sw="$vp_sw" '
            function flush() {
                if (name != "" && uuid != "" && !done) {
                    low = tolower(name)
                    if (low !~ rx && index(sw, name) == 0) {
                        print uuid "|" name
                        done = 1
                    }
                }
                name = ""; uuid = ""
            }
            /=== Physical Device/ { flush() }
            /Device Name:/ { v = $0; sub(/.*Device Name: */, "", v); sub(/[ \t\r]+$/, "", v); name = v }
            /Device UUID:/ { v = $0; sub(/.*Device UUID: */, "", v); sub(/[ \t\r]+$/, "", v); uuid = v }
            END { flush() }
        ' "$vp_list"
    )"
    if [ -z "$vp_pick" ]; then
        VKMARK_REASON="only software Vulkan devices listed ($(grep 'Device Name:' "$vp_list" | sed 's/.*Device Name: *//' | tr '\n' ',' ))"
        return 12
    fi
    VKMARK_DEVICE_UUID="${vp_pick%%|*}"
    VKMARK_DEVICE_NAME="${vp_pick#*|}"
    log_info "Selected hardware Vulkan device '$VKMARK_DEVICE_NAME' uuid=$VKMARK_DEVICE_UUID"
    return 0
}

# vkmark_session_begin <wayland|kms> <testname> [wait-secs]
# Prepare the window system for on-screen runs. wayland adopts the Weston
# runtime and exports VKMARK_WAYLAND_DISPLAY and VKMARK_XDG_RUNTIME_DIR. kms
# stops Weston and the display manager (restored by vkmark_session_end).
# Returns 0 ready, 20 no connected display (SKIP), 21 runtime failure (FAIL),
# with the reason in VKMARK_REASON.
vkmark_session_begin() {
    vsb_mode="$1"
    vsb_test="$2"
    vsb_wait="${3:-10}"
    VKMARK_WAYLAND_DISPLAY=""
    VKMARK_XDG_RUNTIME_DIR=""
    VKMARK_REASON=""
    VKMARK_WESTON_STOPPED=0

    if ! display_log_snapshot_and_require_connector "$vsb_test" 200; then
        VKMARK_REASON="no connected DRM connector for the $vsb_mode winsys"
        return 20
    fi

    case "$vsb_mode" in
        wayland)
            vsb_os="unknown"
            if command -v pkg_detect_os_id >/dev/null 2>&1; then
                vsb_os="$(pkg_detect_os_id 2>/dev/null || true)"
            fi
            display_detect_build_flavour
            case "$vsb_os" in
                debian|ubuntu|centos|rhel|fedora)
                    if ! weston_prepare_runtime "$vsb_test" "$vsb_wait" client 0; then
                        VKMARK_REASON="no usable managed Weston runtime for the wayland winsys"
                        return 21
                    fi
                    ;;
                *)
                    if ! display_prepare_image_weston_runtime "$vsb_test" "$vsb_wait" "$DISPLAY_BUILD_FLAVOUR"; then
                        VKMARK_REASON="Weston runtime preparation failed on the image (flavour=${DISPLAY_BUILD_FLAVOUR:-unknown})"
                        return 21
                    fi
                    ;;
            esac
            if [ -z "${DISPLAY_WAYLAND_SOCKET:-}" ] || [ ! -S "$DISPLAY_WAYLAND_SOCKET" ]; then
                VKMARK_REASON="Weston runtime reported no usable Wayland socket (${DISPLAY_WAYLAND_SOCKET:-empty})"
                return 21
            fi
            VKMARK_WAYLAND_DISPLAY="$(basename "$DISPLAY_WAYLAND_SOCKET")"
            VKMARK_XDG_RUNTIME_DIR="$(dirname "$DISPLAY_WAYLAND_SOCKET")"
            log_info "wayland session: WAYLAND_DISPLAY=$VKMARK_WAYLAND_DISPLAY XDG_RUNTIME_DIR=$VKMARK_XDG_RUNTIME_DIR"
            ;;
        kms)
            if weston_is_running; then
                if weston_stop >/dev/null 2>&1 || ! weston_is_running; then
                    VKMARK_WESTON_STOPPED=1
                fi
            fi
            if weston_is_running; then
                VKMARK_REASON="Weston still holds the DRM master after weston_stop"
                return 21
            fi
            VKMARK_DM_STATE="${VKMARK_WORK_DIR:-/tmp}/display-manager.state"
            if ! display_stop_service_for_drm "${DISPLAY_MANAGER_SERVICE:-display-manager.service}" "" "$VKMARK_DM_STATE"; then
                VKMARK_REASON="could not stop the display manager to release the DRM master"
                return 21
            fi
            ;;
        *)
            VKMARK_REASON="unsupported winsys '$vsb_mode'"
            return 21
            ;;
    esac
    return 0
}

# vkmark_session_end
# Restore what vkmark_session_begin stopped. Returns 1 when restoration failed.
vkmark_session_end() {
    vse_rc=0
    if [ -n "${VKMARK_DM_STATE:-}" ] && [ -s "$VKMARK_DM_STATE" ]; then
        if ! display_restore_service_from_state "$VKMARK_DM_STATE"; then
            log_error "display manager restoration failed, state=$VKMARK_DM_STATE"
            vse_rc=1
        fi
    fi
    if [ "${VKMARK_WESTON_STOPPED:-0}" -eq 1 ]; then
        if weston_restore_runtime 15 "${VKMARK_WORK_DIR:-/tmp}/weston-restore.log" >/dev/null 2>&1; then
            VKMARK_WESTON_STOPPED=0
        else
            log_error "Weston restoration failed, see ${VKMARK_WORK_DIR:-/tmp}/weston-restore.log"
            vse_rc=1
        fi
    fi
    return "$vse_rc"
}

# vkmark_run_once <wayland|kms> <log> [extra vkmark arguments...]
# Run vkmark for the scene list in VKMARK_SCENES_REQ (default scenes), with
# VKMARK_SCENE_DURATION seconds per scene, size VKMARK_SIZE or --fullscreen when
# VKMARK_FULLSCREEN=1, and device VKMARK_DEVICE_UUID. The run is bounded by
# VKMARK_TIMEOUT seconds. Returns the vkmark exit status (124 on timeout).
vkmark_run_once() {
    vro_mode="$1"
    vro_log="$2"
    shift 2
    vro_scenes="${VKMARK_SCENES_REQ:-$VKMARK_DEFAULT_SCENES}"
    vro_dur="${VKMARK_SCENE_DURATION:-5}"
    vro_total=$(( $(vkmark_scene_count "$vro_scenes") * (vro_dur + 5) + 60 ))
    vro_timeout="${VKMARK_TIMEOUT:-$vro_total}"

    set -- "$@" --winsys "$vro_mode"
    if [ "${VKMARK_FULLSCREEN:-0}" = 1 ]; then
        set -- "$@" --fullscreen
    else
        set -- "$@" --size "${VKMARK_SIZE:-1920x1080}"
    fi
    if [ -n "${VKMARK_DEVICE_UUID:-}" ]; then
        set -- "$@" --use-device "$VKMARK_DEVICE_UUID"
    fi
    for vro_scene in $vro_scenes; do
        set -- "$@" -b "${vro_scene}:duration=${vro_dur}"
    done

    log_info "run: vkmark $* (timeout ${vro_timeout}s)"
    (
        if [ "$vro_mode" = wayland ]; then
            WAYLAND_DISPLAY="$VKMARK_WAYLAND_DISPLAY"
            XDG_RUNTIME_DIR="$VKMARK_XDG_RUNTIME_DIR"
            export WAYLAND_DISPLAY XDG_RUNTIME_DIR
        else
            unset WAYLAND_DISPLAY
        fi
        run_with_timeout "$vro_timeout" "$VKMARK_BIN" "$@" >"$vro_log" 2>&1
    )
    vro_rc=$?
    log_info "vkmark rc=$vro_rc, log $vro_log ($(wc -l <"$vro_log" 2>/dev/null | tr -d ' ') lines)"
    return "$vro_rc"
}

# vkmark_fault_scan <mark> <window-log> <out-dir>
# Scan the kernel log window since <mark> for GPU, display and Vulkan driver
# faults only. Prints attributed blocks. Returns 0 clean, 1 faults, 2 no log.
vkmark_fault_scan() {
    vfs_rc=0
    kernel_log_window_faults "$1" "$2" 'msm_gpu|adreno|a[2-8]xx_|msm_gem|msm_ringbuffer|freedreno|kgsl|msm_dpu|dpu_kms|msm_drm' || vfs_rc=$?
    case "$vfs_rc" in
        0)
            log_info "attributed GPU/display kernel faults in window:"
            sed -n '1,60p' "$2.faults" | while IFS= read -r vfs_line; do
                log_info "[fault] $vfs_line"
            done
            return 1
            ;;
        1) return 0 ;;
        *) return 2 ;;
    esac
}

# vkmark_winsys_missing <log>
# Return 0 and print the first matching line when the log shows that the
# requested vkmark window-system plugin is not installed or cannot be loaded,
# so the winsys provider is absent rather than misbehaving.
vkmark_winsys_missing() {
    vwm_line="$(grep -iE 'cannot open shared object|window system.*(not found|not available|failed to load)|failed to load.*window|unknown window system|no such window system' "$1" 2>/dev/null | head -n 1)"
    [ -n "$vwm_line" ] || return 1
    printf '%s\n' "$vwm_line"
    return 0
}

# vkmark_now_cs
# Print the uptime in centiseconds (sub-second, monotonic) for overlap maths.
vkmark_now_cs() {
    awk '{ printf "%d\n", $1 * 100 }' /proc/uptime 2>/dev/null
}

# vkmark_overlap_check <clients> <dir> <min-percent>
# Read <dir>/client<N>.start and .end (centiseconds). The common window is
# min(end) - max(start). Pass (0) only when it is positive and at least
# <min-percent> of the shortest client run, so clients that merely touched
# do not count as overlapping. Sets VKMARK_OVL_WINDOW, VKMARK_OVL_SHORTEST
# (centiseconds). Returns 1 on failure or unreadable timestamps.
vkmark_overlap_check() {
    voc_n="$1"
    voc_dir="$2"
    voc_pct="$3"
    voc_res="$(
        i=1
        while [ "$i" -le "$voc_n" ]; do
            s="$(cat "$voc_dir/client$i.start" 2>/dev/null)"
            e="$(cat "$voc_dir/client$i.end" 2>/dev/null)"
            printf '%s %s\n' "${s:-x}" "${e:-x}"
            i=$((i + 1))
        done | awk -v pct="$voc_pct" '
            $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ { bad = 1 }
            { if (NR == 1 || $1 > ms) ms = $1
              if (NR == 1 || $2 < me) me = $2
              d = $2 - $1
              if (NR == 1 || d < sd) sd = d }
            END {
                if (bad || NR == 0) { print "bad 0 0"; exit }
                w = me - ms
                ok = (w > 0 && sd > 0 && w * 100 >= sd * pct) ? "ok" : "no"
                print ok, w, sd
            }'
    )"
    # shellcheck disable=SC2086
    set -- $voc_res
    VKMARK_OVL_WINDOW="${2:-0}"
    VKMARK_OVL_SHORTEST="${3:-0}"
    [ "${1:-bad}" = ok ]
}

# vkmark_compositor_pid
# Print the pid of a running weston, empty when none.
vkmark_compositor_pid() {
    ps -eo pid,comm 2>/dev/null | awk '$2 == "weston" { print $1; exit }'
}

# vkmark_health_sample
# Sample resource state into VKMARK_H_*: compositor pid, its open fds,
# threads and RSS (kB), MemAvailable, Slab, and the system process count.
vkmark_health_sample() {
    VKMARK_H_PID="$(vkmark_compositor_pid)"
    VKMARK_H_OPENFDS=0
    VKMARK_H_THR=0
    VKMARK_H_RSS=0
    if [ -n "$VKMARK_H_PID" ] && [ -d "/proc/$VKMARK_H_PID" ]; then
        VKMARK_H_OPENFDS="$(find "/proc/$VKMARK_H_PID/fd" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
        VKMARK_H_THR="$(awk '$1 == "Threads:" { print $2 }' "/proc/$VKMARK_H_PID/status" 2>/dev/null)"
        VKMARK_H_RSS="$(awk '$1 == "VmRSS:" { print $2 }' "/proc/$VKMARK_H_PID/status" 2>/dev/null)"
    fi
    VKMARK_H_MEM="$(awk '$1 == "MemAvailable:" { print $2 }' /proc/meminfo 2>/dev/null)"
    VKMARK_H_SLAB="$(awk '$1 == "Slab:" { print $2 }' /proc/meminfo 2>/dev/null)"
    VKMARK_H_NPROC="$(ps -e 2>/dev/null | wc -l | tr -d ' ')"
    : "${VKMARK_H_OPENFDS:=0}" "${VKMARK_H_THR:=0}" "${VKMARK_H_RSS:=0}" "${VKMARK_H_MEM:=0}" "${VKMARK_H_SLAB:=0}"
}

# vkmark_growth_exceeds <before> <after> <max>
# Return 0 when after - before is greater than max (growth over the bound).
vkmark_growth_exceeds() {
    [ $(($2 - $1)) -gt "$3" ]
}
