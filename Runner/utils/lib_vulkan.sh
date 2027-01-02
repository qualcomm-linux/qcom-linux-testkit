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
    vk_pick_line=$(printf '%s\n' "$1" | awk -F'|' '
        $1 == "" || $2 !~ /INTEGRATED_GPU/ { next }
        $3 ~ /llvmpipe|lavapipe|softpipe|swrast/ { next }
        $3 ~ /Adreno|Turnip/ { print; exit }')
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

# vk_gpu_nodes
# Print the GPU device nodes present (/dev/dri/renderD*, /dev/kgsl-3d0),
# space separated; empty when there is none.
vk_gpu_nodes() {
    vkg_out=""
    for vkg_n in /dev/dri/renderD* /dev/kgsl-3d0; do
        [ -e "$vkg_n" ] && vkg_out="$vkg_out $vkg_n"
    done
    printf '%s\n' "${vkg_out# }"
}

# vk_icd_manifests
# Print the installed Vulkan ICD manifests, space separated; empty when none.
vk_icd_manifests() {
    vki_out=""
    for vki_f in /usr/share/vulkan/icd.d/*.json /etc/vulkan/icd.d/*.json; do
        [ -f "$vki_f" ] && vki_out="$vki_out $vki_f"
    done
    printf '%s\n' "${vki_out# }"
}

# vk_enum_failed SUMMARY_FILE RC DEVICE_LIST
# Return 0 when vulkaninfo --summary failed (RC != 0 or an ERROR line) before it
# listed any physical device while a GPU node and a Vulkan ICD manifest exist,
# so the Vulkan stack is broken rather than absent. Prints the GPU nodes, the
# ICD manifests and the first ERROR line.
vk_enum_failed() {
    [ -z "$3" ] || return 1
    vke_err=$(grep -m 1 'ERROR' "$1" 2>/dev/null)
    [ "$2" -ne 0 ] || [ -n "$vke_err" ] || return 1
    vke_nodes=$(vk_gpu_nodes)
    [ -n "$vke_nodes" ] || return 1
    vke_icds=$(vk_icd_manifests)
    [ -n "$vke_icds" ] || return 1
    printf 'GPU nodes: %s; ICDs: %s; vulkaninfo rc=%s; %s\n' "$vke_nodes" "$vke_icds" "$2" "${vke_err:-no ERROR line}"
    return 0
}

# vk_hw_missing DEVICE_LIST
# Return 0 when DEVICE_LIST has no Adreno/Turnip device although a GPU node and
# a hardware Vulkan ICD manifest (Mesa freedreno/Turnip on the base image,
# qcom-adreno adrenovk.json on the overlay image) are installed: the image ships
# the GPU Vulkan driver and it does not enumerate. Prints the evidence.
vk_hw_missing() {
    vk_pick_hardware_device "$1" >/dev/null && return 1
    vkm_nodes=$(vk_gpu_nodes)
    [ -n "$vkm_nodes" ] || return 1
    vkm_hw=""
    for vkm_f in $(vk_icd_manifests); do
        case "${vkm_f##*/}" in
            *freedreno*|*adreno*) vkm_hw="$vkm_hw $vkm_f" ;;
        esac
    done
    [ -n "$vkm_hw" ] || return 1
    printf 'GPU nodes: %s; hardware ICDs:%s; listed devices: %s\n' "$vkm_nodes" "$vkm_hw" "$(printf '%s' "$1" | tr '\n' ';')"
    return 0
}

# vk_preflight OUTDIR
# Capture vulkaninfo --summary and select a hardware device. Returns 0 and sets
# HW_IDX HW_NAME HW_API HW_DRV; 2 when vulkaninfo is absent; 1 when there is no
# Adreno/Turnip INTEGRATED_GPU device and no hardware ICD is installed; 3 when
# vulkaninfo failed before listing a device although a GPU node and an ICD
# manifest exist, or a hardware ICD is installed and lists no device
# (VK_ENUM_FAIL holds the evidence).
vk_preflight() {
    command -v vulkaninfo >/dev/null 2>&1 || return 2
    vkp_sum="$1/vulkaninfo_summary.txt"
    vulkaninfo --summary >"$vkp_sum" 2>&1
    vkp_rc=$?
    vkp_dev=$(vk_summary_devices "$vkp_sum")
    log_info "vulkaninfo --summary rc=$vkp_rc; Vulkan devices (index|type|name|api|driver): $(printf '%s' "$vkp_dev" | tr '\n' ';')"
    # shellcheck disable=SC2034 # VK_ENUM_FAIL is read by the caller
    if VK_ENUM_FAIL=$(vk_enum_failed "$vkp_sum" "$vkp_rc" "$vkp_dev"); then
        return 3
    fi
    # shellcheck disable=SC2034 # VK_ENUM_FAIL is read by the caller
    if VK_ENUM_FAIL=$(vk_hw_missing "$vkp_dev"); then
        return 3
    fi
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

# vk_present_mode_enum NAME
# Print the VkPresentModeKHR value for a cube client --present_mode argument:
# immediate 0, mailbox 1, fifo 2, fifo_relaxed 3. Returns 1 for other names.
vk_present_mode_enum() {
    case "$1" in
        immediate) printf '0\n' ;;
        mailbox) printf '1\n' ;;
        fifo) printf '2\n' ;;
        fifo_relaxed) printf '3\n' ;;
        *) return 1 ;;
    esac
}

# vk_surface_present_modes VULKANINFO_FILE [GPU_INDEX]
# Print the present modes a full vulkaninfo capture lists for the surfaces of
# GPU_INDEX ("GPU id : N" blocks under Presentable Surfaces; every GPU when no
# index is given), one lower-case name per line in the order fifo, immediate,
# mailbox, fifo_relaxed, limited to the modes vk_present_mode_enum knows. Other
# listed modes (shared, latest-ready) are printed to stderr as not runnable by
# the cube clients.
vk_surface_present_modes() {
    vksp_all=$(awk -v want="${2:-}" '
        /^GPU id[[:space:]]*:/ {
            id = $0
            sub(/^GPU id[[:space:]]*:[[:space:]]*/, "", id)
            sub(/[^0-9].*$/, "", id)
            ingpu = (want == "" || id == want)
            next
        }
        ingpu && match($0, /PRESENT_MODE_[A-Z_]*_(KHR|EXT)/) {
            print substr($0, RSTART, RLENGTH)
        }
    ' "$1" 2>/dev/null | sort -u)
    for vksp_m in FIFO IMMEDIATE MAILBOX FIFO_RELAXED; do
        if printf '%s\n' "$vksp_all" | grep -qx "PRESENT_MODE_${vksp_m}_KHR"; then
            printf '%s\n' "$vksp_m" | tr '[:upper:]' '[:lower:]'
        fi
    done
    for vksp_o in $vksp_all; do
        case "$vksp_o" in
            PRESENT_MODE_FIFO_KHR|PRESENT_MODE_IMMEDIATE_KHR|PRESENT_MODE_MAILBOX_KHR|PRESENT_MODE_FIFO_RELAXED_KHR) ;;
            *) printf 'listed but not selectable by the cube clients: %s\n' "$vksp_o" >&2 ;;
        esac
    done
}

# vk_resolve_clients LIST VKCUBE_BINARY STAGED_DIR
# Resolve each cube client of LIST (vkcube, vkcubepp) through
# test_resolve_payload, never downloading: vkcube from VKCUBE_BINARY (a vkcube
# the user pushed to the target, any name), else STAGED_DIR/vkcube
# (APP_FALLBACK_DIR, the hosted standalone vkcube the CI controller staged),
# else PATH; other clients from STAGED_DIR, else PATH. Logs each choice. Sets
# VK_CLIENTS ("name=path" words) and VK_CLIENT_NAMES. Returns 0 when at least
# one client is usable, 1 when none is provided, 2 for an unusable explicit or
# staged binary, a VKCUBE_BINARY while LIST lacks vkcube, or a client path
# with whitespace; VK_CLIENT_REASON holds the reason for 1 and 2.
# shellcheck disable=SC2034 # VK_CLIENT_* are read by the caller.
vk_resolve_clients() {
    VK_CLIENTS=""
    VK_CLIENT_NAMES=""
    VK_CLIENT_REASON=""
    if [ -n "$2" ]; then
        case " $1 " in
            *" vkcube "*) ;;
            *)
                VK_CLIENT_REASON="--binary '$2' is a vkcube, but --binaries '$1' does not select vkcube"
                return 2
                ;;
        esac
    fi
    for vrc_n in $1; do
        vrc_x=""
        [ "$vrc_n" = vkcube ] && vrc_x="$2"
        test_resolve_payload "$vrc_n" "$vrc_x" "$3" "$vrc_n"
        vrc_rc=$?
        if [ "$vrc_rc" -eq 2 ]; then
            VK_CLIENT_REASON="--binary: $TEST_PAYLOAD_REASON"
            return 2
        fi
        if [ "$vrc_rc" -ne 0 ]; then
            log_warn "Client $vrc_n is not provided ($TEST_PAYLOAD_REASON), skipping it"
            continue
        fi
        vrc_p="$TEST_PAYLOAD_PATH"
        if [ "$TEST_PAYLOAD_SOURCE" != image ] &&
           ! vrc_p=$(test_resolve_executable "$vrc_n" "$TEST_PAYLOAD_PATH"); then
            VK_CLIENT_REASON="$TEST_PAYLOAD_SOURCE $vrc_n $TEST_PAYLOAD_PATH is not a usable executable (see the error above)"
            return 2
        fi
        case "$vrc_p" in
            *[[:space:]]*)
                VK_CLIENT_REASON="client path '$vrc_p' contains whitespace, place $vrc_n in a path without spaces"
                return 2
                ;;
        esac
        log_info "Client $vrc_n: $vrc_p (source=$TEST_PAYLOAD_SOURCE)"
        VK_CLIENTS="${VK_CLIENTS:+$VK_CLIENTS }$vrc_n=$vrc_p"
        VK_CLIENT_NAMES="${VK_CLIENT_NAMES:+$VK_CLIENT_NAMES }$vrc_n"
    done
    [ -n "$VK_CLIENTS" ] && return 0
    VK_CLIENT_REASON="none of '$1' is provided: push vkcube to the target and pass --binary PATH (YAML BINARY); LAVA PR validation stages the hosted standalone Graphics/vkcube as APP_FALLBACK_DIR (--app-dir); images ship vkcube/vkcubepp only where the distro packages them in vulkan-tools (Debian/Ubuntu), Yocto vulkan-tools is built with -DBUILD_CUBE=OFF"
    return 1
}

# vk_client_path NAME
# Print the path vk_resolve_clients selected for client NAME. Returns 1 when
# NAME was not resolved.
vk_client_path() {
    for vcp_e in $VK_CLIENTS; do
        if [ "${vcp_e%%=*}" = "$1" ]; then
            printf '%s\n' "${vcp_e#*=}"
            return 0
        fi
    done
    return 1
}
