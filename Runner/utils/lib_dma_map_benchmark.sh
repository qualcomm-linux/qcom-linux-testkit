#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for the kernel DMA map benchmark (CONFIG_DMA_MAP_BENCHMARK): pick an
# IOMMU-attached platform device, bind it to the dma_map_benchmark driver
# through driver_override, run the debugfs ioctl through
# dma_map_benchmark.py and restore the device. Roots can be redirected for
# host tests with DMB_IOMMU_ROOT, DMB_PLATFORM_ROOT and DMB_DEBUGFS.

DMB_IOMMU_ROOT=${DMB_IOMMU_ROOT:-/sys/kernel/iommu_groups}
DMB_PLATFORM_ROOT=${DMB_PLATFORM_ROOT:-/sys/bus/platform}
DMB_DEBUGFS=${DMB_DEBUGFS:-/sys/kernel/debug}
DMB_DRIVER=dma_map_benchmark
DMB_DEV=""
DMB_DEV_DIR=""
DMB_BOUND=0
DMB_PREV_DRIVER=""
DMB_PREV_OVERRIDE=""

# dmb_dev_dir <platform-device-name>
# Print the sysfs directory of a platform device.
dmb_dev_dir() {
    printf '%s/devices/%s\n' "$DMB_PLATFORM_ROOT" "$1"
}

# dmb_candidates
# Print one "<device> <group> <group-type>" line per platform device that is
# a member of an IOMMU group whose type is DMA or DMA-FQ (translated, so
# dma_map goes through the IOMMU) and that has no bound driver.
dmb_candidates() {
    for dmb_link in "$DMB_IOMMU_ROOT"/*/devices/*; do
        [ -e "$dmb_link" ] || continue
        dmb_name=${dmb_link##*/}
        dmb_grp=${dmb_link%/devices/*}
        dmb_real=$(readlink -f "$dmb_link" 2>/dev/null || true)
        [ -n "$dmb_real" ] || continue
        dmb_bus=$(readlink "$dmb_real/subsystem" 2>/dev/null || true)
        [ "${dmb_bus##*/}" = "platform" ] || continue
        [ -e "$dmb_real/driver" ] && continue
        dmb_type=$(cat "$dmb_grp/type" 2>/dev/null || true)
        case "$dmb_type" in
            DMA|DMA-FQ) ;;
            *) continue ;;
        esac
        printf '%s %s %s\n' "$dmb_name" "${dmb_grp##*/}" "$dmb_type"
    done
}

# dmb_driver_present
# Return 0 when the dma_map_benchmark platform driver is registered.
dmb_driver_present() {
    [ -d "$DMB_PLATFORM_ROOT/drivers/$DMB_DRIVER" ]
}

# dmb_driver_owner
# Print the device already bound to the benchmark driver, if any (the driver
# accepts only one device).
dmb_driver_owner() {
    for dmb_o in "$DMB_PLATFORM_ROOT/drivers/$DMB_DRIVER"/*; do
        [ -e "$dmb_o" ] || continue
        [ -L "$dmb_o" ] || continue
        case "${dmb_o##*/}" in
            module|bind|unbind|uevent) continue ;;
        esac
        printf '%s\n' "${dmb_o##*/}"
        return 0
    done
    return 1
}

# dmb_bind <device>
# Save the device state, set driver_override and bind it. A driver the device
# was bound to (explicit DEVICE only) is unbound first and restored by
# dmb_unbind. Returns 0 when bound, 1 on a failed write.
dmb_bind() {
    DMB_DEV=$1
    DMB_DEV_DIR=$(dmb_dev_dir "$1")
    DMB_PREV_OVERRIDE=$(cat "$DMB_DEV_DIR/driver_override" 2>/dev/null || true)
    case "$DMB_PREV_OVERRIDE" in
        "(null)") DMB_PREV_OVERRIDE="" ;;
    esac
    DMB_PREV_DRIVER=""
    if [ -L "$DMB_DEV_DIR/driver" ]; then
        DMB_PREV_DRIVER=$(readlink "$DMB_DEV_DIR/driver" 2>/dev/null || true)
        DMB_PREV_DRIVER=${DMB_PREV_DRIVER##*/}
        if [ -n "$DMB_PREV_DRIVER" ]; then
            log_info "Unbinding $DMB_DEV from $DMB_PREV_DRIVER (explicit DEVICE), restored on exit"
            if ! printf '%s' "$DMB_DEV" >"$DMB_PLATFORM_ROOT/drivers/$DMB_PREV_DRIVER/unbind" 2>/dev/null; then
                log_error "Cannot unbind $DMB_DEV from $DMB_PREV_DRIVER"
                DMB_PREV_DRIVER=""
                return 1
            fi
        fi
    fi
    if ! printf '%s' "$DMB_DRIVER" >"$DMB_DEV_DIR/driver_override" 2>/dev/null; then
        log_error "Cannot write driver_override of $DMB_DEV"
        return 1
    fi
    if ! printf '%s' "$DMB_DEV" >"$DMB_PLATFORM_ROOT/drivers/$DMB_DRIVER/bind" 2>/dev/null; then
        log_error "Cannot bind $DMB_DEV to $DMB_DRIVER"
        return 1
    fi
    DMB_BOUND=1
    return 0
}

# dmb_unbind
# Undo dmb_bind: unbind from the benchmark driver, restore driver_override
# and the previous driver. Already clean state is not an error. Returns 1
# when a restore write failed.
dmb_unbind() {
    [ -n "$DMB_DEV" ] || return 0
    dmb_rc=0
    if [ -L "$DMB_DEV_DIR/driver" ] || [ "$DMB_BOUND" -eq 1 ]; then
        if [ -d "$DMB_PLATFORM_ROOT/drivers/$DMB_DRIVER" ]; then
            printf '%s' "$DMB_DEV" >"$DMB_PLATFORM_ROOT/drivers/$DMB_DRIVER/unbind" 2>/dev/null || true
        fi
    fi
    DMB_BOUND=0
    if [ -e "$DMB_DEV_DIR/driver_override" ]; then
        if ! printf '%s\n' "$DMB_PREV_OVERRIDE" >"$DMB_DEV_DIR/driver_override" 2>/dev/null; then
            dmb_rc=1
        fi
    fi
    if [ -n "$DMB_PREV_DRIVER" ]; then
        if ! printf '%s' "$DMB_DEV" >"$DMB_PLATFORM_ROOT/drivers/$DMB_PREV_DRIVER/bind" 2>/dev/null; then
            dmb_rc=1
        fi
        DMB_PREV_DRIVER=""
    fi
    return "$dmb_rc"
}

# dmb_wait_node [timeout-s]
# Wait for <debugfs>/dma_map_benchmark. Returns 1 on timeout.
dmb_wait_node() {
    dmb_w=0
    dmb_wmax=${1:-5}
    while [ ! -e "$DMB_DEBUGFS/dma_map_benchmark" ]; do
        [ "$dmb_w" -ge "$dmb_wmax" ] && return 1
        sleep 1
        dmb_w=$((dmb_w + 1))
    done
    return 0
}

# dmb_field <key> <result-line>
# Print the value of key=value in a client line.
dmb_field() {
    for dmb_kv in $2; do
        case "$dmb_kv" in
            "$1="*) printf '%s\n' "${dmb_kv#*=}"; return 0 ;;
        esac
    done
    return 1
}

# dmb_stats <values...>
# Print "median min max" of the numeric arguments (lower median for an even
# count). Prints nothing and returns 1 without values.
dmb_stats() {
    [ "$#" -gt 0 ] || return 1
    printf '%s\n' "$@" | sort -n | awk '
        { v[NR] = $1 }
        END { printf "%s %s %s\n", v[int((NR + 1) / 2)], v[1], v[NR] }'
}

# dmb_api_read <file>
# Print the integer in /sys/kernel/debug/dma-api/<file>, or nothing when the
# CONFIG_DMA_API_DEBUG interface is absent.
dmb_api_read() {
    [ -r "$DMB_DEBUGFS/dma-api/$1" ] || return 1
    read -r dmb_ar <"$DMB_DEBUGFS/dma-api/$1" || return 1
    case "$dmb_ar" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s\n' "$dmb_ar"
}

# dmb_prepare <explicit-device-or-empty> <evidence-dir>
# Check IOMMU groups, the built-in benchmark driver (CONFIG_DMA_MAP_BENCHMARK
# is a bool option), debugfs and a
# free driver slot, pick the device (explicit or the first candidate), bind it
# and wait for the debugfs node. Finishes the test with SKIP for a missing
# provider and FAIL for a broken one. Sets DMB_TARGET and DMB_MARK (kernel log
# mark taken before the bind). Needs the functestlib result helpers.
dmb_prepare() {
    dp_device=$1
    dp_out=$2
    n_groups=0
    for g in "$DMB_IOMMU_ROOT"/*; do
        [ -d "$g" ] && n_groups=$((n_groups + 1))
    done
    if [ "$n_groups" -eq 0 ]; then
        test_result_finish SKIP "No IOMMU group in $DMB_IOMMU_ROOT, the target has no IOMMU-translated device"
    fi
    if ! dmb_driver_present; then
        cfg=$(kernel_config_value CONFIG_DMA_MAP_BENCHMARK 2>/dev/null || true)
        log_info "Kernel config: ${cfg:-CONFIG_DMA_MAP_BENCHMARK not found}"
        case "$cfg" in
            CONFIG_DMA_MAP_BENCHMARK=y)
                test_result_finish FAIL "CONFIG_DMA_MAP_BENCHMARK=y but the built-in driver $DMB_DRIVER is not registered under $DMB_PLATFORM_ROOT/drivers"
                ;;
            *)
                test_result_finish SKIP "Kernel option CONFIG_DMA_MAP_BENCHMARK is not enabled (${cfg:-not in the kernel config}), the benchmark driver is not built; rebuild the kernel with CONFIG_DMA_MAP_BENCHMARK=y (bool, depends on DEBUG_FS)"
                ;;
        esac
    fi
    if [ ! -d "$DMB_DEBUGFS" ] || [ -z "$(ls "$DMB_DEBUGFS" 2>/dev/null)" ]; then
        mount -t debugfs none "$DMB_DEBUGFS" >/dev/null 2>&1 || true
    fi
    if [ -z "$(ls "$DMB_DEBUGFS" 2>/dev/null)" ]; then
        test_result_finish SKIP "debugfs is not mounted at $DMB_DEBUGFS and cannot be mounted, the benchmark ioctl node lives there"
    fi
    owner=$(dmb_driver_owner || true)
    if [ -n "$owner" ]; then
        test_result_finish SKIP "The benchmark driver already serves device $owner (it accepts one device), owned by another client"
    fi

    dmb_candidates >"$dp_out/candidates.txt"
    log_info "Unbound IOMMU-attached platform devices (device group type):"
    log_file_with_label CANDIDATES "$dp_out/candidates.txt" 40
    if [ -n "$dp_device" ]; then
        if [ ! -d "$(dmb_dev_dir "$dp_device")" ]; then
            test_result_finish FAIL "DEVICE $dp_device is not a platform device under $DMB_PLATFORM_ROOT/devices"
        fi
        DMB_TARGET="$dp_device"
        log_info "Selected device $DMB_TARGET (explicit DEVICE)"
    else
        DMB_TARGET=$(awk 'NR == 1 { print $1 }' "$dp_out/candidates.txt")
        if [ -z "$DMB_TARGET" ]; then
            test_result_finish SKIP "No unbound platform device in a DMA-type IOMMU group and no --device given, the benchmark needs a device whose driver is not bound"
        fi
        log_info "Selected device $DMB_TARGET (first unbound candidate)"
    fi

    DMB_MARK=$(kernel_log_mark 2>/dev/null || true)

    if ! dmb_bind "$DMB_TARGET"; then
        test_result_finish FAIL "Binding $DMB_TARGET to $DMB_DRIVER failed, see the log above"
    fi
    if ! dmb_wait_node 5; then
        kernel_log_since "${DMB_MARK:-0}" "$dp_out/kernel-bind.log" 2>/dev/null || true
        log_file_with_label KERNEL-BIND "$dp_out/kernel-bind.log" 40
        test_result_finish FAIL "$DMB_TARGET bound to $DMB_DRIVER but $DMB_DEBUGFS/dma_map_benchmark did not appear within 5 s, probe failed"
    fi
}

# dmb_client <client arguments...>
# Run the bundled client against the benchmark node (DMB_PYTHON may hold an
# interpreter plus arguments for host tests). Prints its result line.
dmb_client() {
    dmb_py=${DMB_PYTHON:-python3}
    dmb_cl=${DMB_CLIENT:-$TOOLS/dma_map_benchmark.py}
    # shellcheck disable=SC2086
    $dmb_py "$dmb_cl" --node-path "$DMB_DEBUGFS/dma_map_benchmark" "$@" 2>&1
}
