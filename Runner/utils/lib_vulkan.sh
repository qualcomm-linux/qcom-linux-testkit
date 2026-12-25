#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Vulkan helpers: physical device selection from vulkaninfo and a bounded,
# timed launcher for the vulkan-tools cube clients. POSIX sh.

# vk_uptime_cs
# Print /proc/uptime in centiseconds, or nothing when it is unreadable.
vk_uptime_cs() {
    awk '{ printf "%d\n", $1 * 100 }' /proc/uptime 2>/dev/null
}

# vk_summary_devices SUMMARY_FILE
# Print one line per physical device of a "vulkaninfo --summary" capture:
# "<index>|<deviceType>|<deviceName>|<apiVersion>|<driverVersion>".
vk_summary_devices() {
    awk '
        function flush() {
            if (have) {
                printf "%s|%s|%s|%s|%s\n", idx, type, name, api, drv
            }
            have = 0; type = ""; name = ""; api = ""; drv = ""
        }
        /^GPU[0-9]+:/ {
            flush()
            idx = $1
            sub(/^GPU/, "", idx)
            sub(/:.*/, "", idx)
            have = 1
            next
        }
        have && /^[[:space:]]*deviceType[[:space:]]*=/ {
            type = $0; sub(/^[^=]*=[[:space:]]*/, "", type); next
        }
        have && /^[[:space:]]*deviceName[[:space:]]*=/ {
            name = $0; sub(/^[^=]*=[[:space:]]*/, "", name); next
        }
        have && /^[[:space:]]*apiVersion[[:space:]]*=/ {
            api = $0; sub(/^[^=]*=[[:space:]]*/, "", api); next
        }
        have && /^[[:space:]]*driverVersion[[:space:]]*=/ {
            drv = $0; sub(/^[^=]*=[[:space:]]*/, "", drv); next
        }
        END { flush() }
    ' "$1"
}

# vk_pick_hardware_device DEVICE_LIST
# Echo the first "<index>|..." line that is an INTEGRATED_GPU whose name is
# Adreno or Turnip and not a software rasterizer. Returns 1 when none exists.
vk_pick_hardware_device() {
    vk_pick_line=""
    while IFS='|' read -r vk_i vk_t vk_n vk_a vk_d; do
        [ -n "$vk_i" ] || continue
        case "$vk_t" in
            *INTEGRATED_GPU*) ;;
            *) continue ;;
        esac
        case "$vk_n" in
            *llvmpipe*|*lavapipe*|*softpipe*|*swrast*) continue ;;
            *Adreno*|*Turnip*) ;;
            *) continue ;;
        esac
        vk_pick_line="$vk_i|$vk_t|$vk_n|$vk_a|$vk_d"
        break
    done <<EOF2
$1
EOF2
    [ -n "$vk_pick_line" ] || return 1
    printf '%s\n' "$vk_pick_line"
}

# vk_run_client LOG DEADLINE_SECS ENVFILE -- BIN ARGS...
# Run a cube client in the background with its output in LOG, optionally with
# environment assignments read from ENVFILE (KEY=VALUE lines, may be empty or
# "-"). Sets VK_RC, VK_ELAPSED_CS, VK_HIT_DEADLINE, VK_KGSL_SEEN, VK_FD_SAMPLES.
# VK_CLIENT_PID holds the PID of the running client (empty otherwise) so a
# signal handler can kill it.
# VK_KGSL_SEEN=1 once /proc/PID/fd held /dev/kgsl-3d0 while the client ran.
vk_run_client() {
    # shellcheck disable=SC2034 # result globals are read by the caller
    VK_RC=1
    vkr_log="$1"
    vkr_deadline="$2"
    vkr_envfile="$3"
    shift 4
    VK_RC=1
    VK_ELAPSED_CS=0
    VK_HIT_DEADLINE=0
    VK_KGSL_SEEN=0
    VK_FD_SAMPLES=0
    VK_CLIENT_PID=
    vkr_env=""
    if [ "$vkr_envfile" != "-" ] && [ -s "$vkr_envfile" ]; then
        vkr_env=$(cat "$vkr_envfile")
    fi
    : >"$vkr_log" || return 1
    vkr_start=$(vk_uptime_cs)
    # shellcheck disable=SC2086 # intentional word splitting of KEY=VALUE pairs
    env $vkr_env "$@" >"$vkr_log" 2>&1 &
    vkr_pid=$!
    VK_CLIENT_PID=$vkr_pid
    vkr_limit=$((vkr_deadline * 100))
    while kill -0 "$vkr_pid" 2>/dev/null; do
        vkr_now=$(vk_uptime_cs)
        if [ $((vkr_now - vkr_start)) -ge "$vkr_limit" ]; then
            # shellcheck disable=SC2034 # read by the caller
            VK_HIT_DEADLINE=1
            kill -TERM "$vkr_pid" 2>/dev/null
            sleep 2
            kill -KILL "$vkr_pid" 2>/dev/null
            break
        fi
        if [ "$VK_KGSL_SEEN" -eq 0 ] && [ -d "/proc/$vkr_pid/fd" ]; then
            VK_FD_SAMPLES=$((VK_FD_SAMPLES + 1))
            for vkr_fd in /proc/"$vkr_pid"/fd/*; do
                if [ "$(readlink "$vkr_fd" 2>/dev/null)" = "/dev/kgsl-3d0" ]; then
                    VK_KGSL_SEEN=1
                    break
                fi
            done
        fi
        sleep 1
    done
    wait "$vkr_pid"
    # shellcheck disable=SC2034 # read by the caller
    VK_RC=$?
    # shellcheck disable=SC2034 # read by the caller's signal handler
    VK_CLIENT_PID=
    vkr_end=$(vk_uptime_cs)
    # shellcheck disable=SC2034 # read by the caller
    VK_ELAPSED_CS=$((vkr_end - vkr_start))
    return 0
}

# vk_fps_x100 FRAMES ELAPSED_CS
# Print frames per second multiplied by 100 (integer), or 0 for no elapsed time.
vk_fps_x100() {
    awk -v f="$1" -v e="$2" 'BEGIN { if (e > 0) printf "%d\n", f * 10000 / e; else print 0 }'
}

# vk_env_run ENVFILE -- CMD ARGS...
# Run CMD with the KEY=VALUE lines of ENVFILE (when it has content) exported.
vk_env_run() {
    vke_env=""
    if [ -s "$1" ]; then
        vke_env=$(cat "$1")
    fi
    shift 2
    # shellcheck disable=SC2086 # intentional word splitting of KEY=VALUE pairs
    env $vke_env "$@"
}

# vk_preflight OUTDIR
# Capture vulkaninfo --summary and select a hardware device. Returns 0 and sets
# HW_IDX HW_NAME HW_API HW_DRV; 2 when vulkaninfo is absent; 1 when there is no
# Adreno/Turnip INTEGRATED_GPU device.
vk_preflight() {
    command -v vulkaninfo >/dev/null 2>&1 || return 2
    vkp_sum="$1/vulkaninfo_summary.txt"
    vulkaninfo --summary >"$vkp_sum" 2>&1
    vkp_dev=$(vk_summary_devices "$vkp_sum")
    log_info "Vulkan devices (index|type|name|api|driver): $(printf '%s' "$vkp_dev" | tr '\n' ';')"
    vkp_hw=$(vk_pick_hardware_device "$vkp_dev") || return 1
    # shellcheck disable=SC2034 # HW_* are read by the caller
    HW_IDX=${vkp_hw%%|*}
    # shellcheck disable=SC2034
    HW_NAME=$(printf '%s' "$vkp_hw" | cut -d'|' -f3)
    # shellcheck disable=SC2034
    HW_API=$(printf '%s' "$vkp_hw" | cut -d'|' -f4)
    # shellcheck disable=SC2034
    HW_DRV=$(printf '%s' "$vkp_hw" | cut -d'|' -f5)
    return 0
}

# vk_kgsl_holders
# Print the number of processes that hold /dev/kgsl-3d0 open.
vk_kgsl_holders() {
    vkh_n=0
    for vkh_fd in /proc/[0-9]*/fd/*; do
        if [ "$(readlink "$vkh_fd" 2>/dev/null)" = "/dev/kgsl-3d0" ]; then
            vkh_n=$((vkh_n + 1))
        fi
    done
    printf '%s\n' "$vkh_n"
}

# vk_median_x100 VALUES...
# Print the median of integer values (already x100).
vk_median_x100() {
    printf '%s\n' "$@" | sort -n | awk '{ a[NR] = $1 } END { if (NR == 0) print 0; else if (NR % 2) print a[(NR + 1) / 2]; else print int((a[NR / 2] + a[NR / 2 + 1]) / 2) }'
}

# vk_proc_count
# Print the number of numeric /proc entries (processes).
vk_proc_count() {
    vkc_n=0
    for vkc_d in /proc/[0-9]*; do
        [ -d "$vkc_d" ] && vkc_n=$((vkc_n + 1))
    done
    printf '%s\n' "$vkc_n"
}
