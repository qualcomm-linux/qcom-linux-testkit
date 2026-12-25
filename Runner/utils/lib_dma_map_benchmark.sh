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
DMB_OUT=${DMB_OUT:-${TMPDIR:-/tmp}}

# dmb_cleanup
# Restore the bound device once (unbind, driver_override and previous
# driver). A failed restore records FAIL and, after the result was already
# written, rewrites RES_FILE to FAIL. Safe to call from EXIT traps.
DMB_CLEANED=0
dmb_cleanup() {
    [ "$DMB_CLEANED" -eq 1 ] && return 0
    DMB_CLEANED=1
    [ -n "$DMB_DEV" ] || return 0
    if dmb_unbind; then
        log_info "Cleanup: $DMB_DEV unbound from $DMB_DRIVER, driver_override and previous driver restored"
    else
        log_fail "Cleanup: could not restore every state of $DMB_DEV (driver_override or previous driver)"
        test_result_record FAIL "Cleanup could not restore the state of $DMB_DEV" || true
        if [ "${TEST_RESULT_FINALIZED:-0}" -eq 1 ]; then
            printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        fi
    fi
}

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
# and wait for the debugfs node. Finishes the test with SKIP when the kernel
# config shows CONFIG_DMA_MAP_BENCHMARK is not enabled (the kernel does not
# build the driver), when the target has no IOMMU group, when a debugfs=
# policy restricts debugfs or when no device is free for the benchmark, and
# with FAIL when the option is set but the driver is missing or broken, when
# debugfs cannot be mounted without such a policy, or when no kernel config
# is readable to explain a missing driver. Sets DMB_TARGET, DMB_MARK (kernel log mark taken before
# the bind) and DMB_OUT (<evidence-dir>, where dmb_call keeps its last
# result). Needs the functestlib result helpers.
dmb_prepare() {
    dp_device=$1
    dp_out=$2
    DMB_OUT=$dp_out
    n_groups=0
    for g in "$DMB_IOMMU_ROOT"/*; do
        [ -d "$g" ] && n_groups=$((n_groups + 1))
    done
    if [ "$n_groups" -eq 0 ]; then
        test_result_finish SKIP "No IOMMU group in $DMB_IOMMU_ROOT, the target has no IOMMU-translated device"
    fi
    if ! dmb_driver_present; then
        cfg_info=$(kernel_config_source 2>/dev/null || true)
        cfg_src=${cfg_info%%|*}
        cfg=$(kernel_config_value CONFIG_DMA_MAP_BENCHMARK 2>/dev/null || true)
        log_info "Driver $DMB_DRIVER is not registered under $DMB_PLATFORM_ROOT/drivers; kernel config source: ${cfg_src:-none readable}, value: ${cfg:-CONFIG_DMA_MAP_BENCHMARK not in the config}"
        if [ "$cfg" = "CONFIG_DMA_MAP_BENCHMARK=y" ]; then
            test_result_finish FAIL "CONFIG_DMA_MAP_BENCHMARK=y in $cfg_src but the built-in driver $DMB_DRIVER is not registered under $DMB_PLATFORM_ROOT/drivers"
        fi
        if [ -z "$cfg_src" ]; then
            test_result_finish FAIL "Driver $DMB_DRIVER is not registered and no kernel config (/proc/config.gz or /boot/config-$(uname -r 2>/dev/null)) is readable to show whether CONFIG_DMA_MAP_BENCHMARK is built"
        fi
        # The kernel this image ships does not build the driver (the option
        # is set in no meta-qcom or qcom-next config fragment): the feature
        # is absent by the kernel configuration, nothing to exercise.
        test_result_finish SKIP "Kernel option CONFIG_DMA_MAP_BENCHMARK is not enabled (${cfg:-absent from the config} in $cfg_src): this kernel does not build the DMA map benchmark driver (bool, depends on DEBUG_FS), so there is no IOMMU DMA map/unmap benchmark to exercise"
    fi
    if [ ! -d "$DMB_DEBUGFS" ] || [ -z "$(ls "$DMB_DEBUGFS" 2>/dev/null)" ]; then
        mount -t debugfs none "$DMB_DEBUGFS" >/dev/null 2>&1 || true
    fi
    if [ -z "$(ls "$DMB_DEBUGFS" 2>/dev/null)" ]; then
        # The driver is registered and depends on DEBUG_FS, so debugfs is
        # built: it is unusable by policy only when debugfs= on the command
        # line, or without it the build-time choice (DEBUG_FS_ALLOW_NONE or
        # DEBUG_FS_DISALLOW_MOUNT), restricts it. The command line wins.
        dp_policy=$(tr ' ' '\n' </proc/cmdline 2>/dev/null | grep -E '^debugfs=' | tail -n 1 || true)
        dp_none=$(kernel_config_value CONFIG_DEBUG_FS_ALLOW_NONE 2>/dev/null || true)
        dp_nomount=$(kernel_config_value CONFIG_DEBUG_FS_DISALLOW_MOUNT 2>/dev/null || true)
        log_info "debugfs at $DMB_DEBUGFS is empty after a mount attempt; kernel command line: ${dp_policy:-no debugfs= option}; ${dp_none:-CONFIG_DEBUG_FS_ALLOW_NONE not set}; ${dp_nomount:-CONFIG_DEBUG_FS_DISALLOW_MOUNT not set}"
        dp_restrict=""
        case "$dp_policy" in
            debugfs=off|debugfs=no-mount) dp_restrict=$dp_policy ;;
            debugfs=on) ;;
            *)
                # No debugfs= option, or a value the kernel ignores
                # (debugfs_kernel() matches only on, off and no-mount): the
                # build-time default applies.
                [ "$dp_none" = "CONFIG_DEBUG_FS_ALLOW_NONE=y" ] && dp_restrict=$dp_none
                [ "$dp_nomount" = "CONFIG_DEBUG_FS_DISALLOW_MOUNT=y" ] && dp_restrict=$dp_nomount
                ;;
        esac
        if [ -n "$dp_restrict" ]; then
            test_result_finish SKIP "debugfs access is restricted by policy ($dp_restrict), the benchmark ioctl node at $DMB_DEBUGFS cannot be reached"
        fi
        test_result_finish FAIL "The benchmark driver is registered but debugfs is not mounted at $DMB_DEBUGFS and cannot be mounted, with no policy restricting it (${dp_policy:-no debugfs= option})"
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
    dmb_limit=$(dmb_client_limit "$@")
    if command -v timeout >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        timeout "$dmb_limit" $dmb_py "$dmb_cl" --node-path "$DMB_DEBUGFS/dma_map_benchmark" "$@" 2>&1
    else
        # shellcheck disable=SC2086
        $dmb_py "$dmb_cl" --node-path "$DMB_DEBUGFS/dma_map_benchmark" "$@" 2>&1
    fi
}

# dmb_client_limit <client arguments...>
# Print the time limit of one client call: its --seconds value (1 when
# absent or not a number) plus 120 s for thread start, unmap and teardown.
dmb_client_limit() {
    dcl_secs=1
    while [ "$#" -gt 0 ]; do
        if [ "$1" = "--seconds" ] && [ "$#" -gt 1 ]; then
            is_unsigned_number "$2" && dcl_secs=$2
        fi
        shift
    done
    printf '%s\n' $((dcl_secs + 120))
}

# dmb_kernel_has_map_mode
# Return 0 when the running kernel version is one whose struct map_benchmark
# has map_mode, which first ships in v7.1 (upstream 9cc60ec453fe and
# a8d14dd6e621): an older kernel ignores the byte, so --mode sg runs
# dma_map_single there. Sets DMB_KVER to the running major.minor. This is the
# expectation; dmb_probe_map_mode asks the running driver.
dmb_kernel_has_map_mode() {
    DMB_KVER=$(uname -r 2>/dev/null | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')
    version_at_least "${DMB_KVER:-0}" 7.1
}

# dmb_probe_map_mode
# Ask the bound driver whether it checks map_mode: one call with map_mode 2
# (out of range). EINVAL means map_mode is present (return 0), rc 0 means the
# byte is ignored (return 1); any other outcome records FAIL and returns 2.
# The kernel version is logged as context. Needs the node from dmb_prepare.
# The rejection logs "map_benchmark: invalid map mode" (pr_err, no fault block).
dmb_probe_map_mode() {
    dmb_kernel_has_map_mode || true
    dmb_call "map_mode probe (map_mode=2, kernel ${DMB_KVER:-unknown})" --granule 1 --threads 1 --seconds 1 --raw-mode 2
    if [ "$DMB_RC" = "-1" ] && [ "$DMB_ERR" = "EINVAL" ]; then
        log_info "map_mode probe: the driver rejects map_mode 2 with EINVAL, so it has map_mode (kernel ${DMB_KVER:-unknown})"
        return 0
    fi
    if [ "$DMB_RC" = 0 ]; then
        log_info "map_mode probe: the driver accepted map_mode 2, so it ignores the byte and has no map_mode (kernel ${DMB_KVER:-unknown})"
        return 1
    fi
    test_result_record FAIL "map_mode probe: expected EINVAL (map_mode present) or rc 0 (byte ignored), got rc=${DMB_RC:-?} errno=${DMB_ERR:-?}: $DMB_LINE"
    return 2
}

# dmb_log_command <client arguments...>
# Print the client command line dmb_client runs, with its time limit, before
# it runs.
dmb_log_command() {
    log_info "  command (limit $(dmb_client_limit "$@")s): ${DMB_PYTHON:-python3} ${DMB_CLIENT:-$TOOLS/dma_map_benchmark.py} --node-path $DMB_DEBUGFS/dma_map_benchmark $*"
}

# dmb_run_client <output-file> <client arguments...>
# Print the command, run the client once into <output-file> and return its
# exit status. A client that exits nonzero without a result line gets one
# naming its exit status; a kill at the time limit (124 from GNU timeout, 143
# or 137 under BusyBox timeout) is named as such, so the caller's FAIL says
# the call hung.
dmb_run_client() {
    drc_out=$1
    shift
    dmb_log_command "$@"
    dmb_client "$@" >"$drc_out"
    drc_rc=$?
    # A client that exits without its result line gets one naming the exit
    # status: GNU timeout exits 124, BusyBox timeout execs the client, which
    # then dies by SIGTERM (143) or SIGKILL (137).
    if [ "$drc_rc" -ne 0 ] && ! grep -q 'rc=' "$drc_out" 2>/dev/null; then
        drc_text=$(tr '\n' ' ' <"$drc_out" 2>/dev/null)
        case "$drc_rc" in
            124|137|143)
                printf 'rc=timeout errname=ETIMEDOUT client exit %s, killed at its %ss limit (ioctl did not return): %s\n' \
                    "$drc_rc" "$(dmb_client_limit "$@")" "$drc_text" >"$drc_out"
                ;;
            *)
                printf 'rc=exit%s errname=? client exited %s without a result line: %s\n' \
                    "$drc_rc" "$drc_rc" "$drc_text" >"$drc_out"
                ;;
        esac
    fi
    return "$drc_rc"
}

# dmb_call <label> <client arguments...>
# Run the client once and parse its result line into DMB_LINE, DMB_RC,
# DMB_ERR, DMB_MAP and DMB_UNMAP (map and unmap averages in 100 ns units).
# The line is logged with <label>.
dmb_call() {
    dc_label=$1
    shift
    dmb_run_client "$DMB_OUT/last-call.txt" "$@" || true
    DMB_LINE=$(cat "$DMB_OUT/last-call.txt" 2>/dev/null)
    log_info "  $dc_label: $DMB_LINE"
    DMB_RC=$(dmb_field rc "$DMB_LINE" || true)
    DMB_ERR=$(dmb_field errname "$DMB_LINE" || true)
    DMB_MAP=$(dmb_field map_100ns "$DMB_LINE" || true)
    DMB_UNMAP=$(dmb_field unmap_100ns "$DMB_LINE" || true)
}

# dmb_expect_ok <label> <seconds> <client arguments...>
# Record PASS when the call returns rc 0 with a parsable, bounded and nonzero
# latency, FAIL otherwise. Returns 1 on FAIL.
dmb_expect_ok() {
    deo_label=$1
    deo_secs=$2
    shift 2
    dmb_call "$deo_label" "$@" --seconds "$deo_secs"
    dmb_check_ok "$deo_label"
}

# dmb_check_ok <label>
# Judge the last dmb_call: PASS when it returned rc 0 with a parsable,
# bounded and nonzero latency, FAIL otherwise. Returns 1 on FAIL.
dmb_check_ok() {
    dco_label=$1
    if [ "$DMB_RC" != 0 ]; then
        test_result_record FAIL "$dco_label: ioctl failed rc=${DMB_RC:-?} errno=${DMB_ERR:-?}: $DMB_LINE"
        return 1
    fi
    if ! is_unsigned_number "$DMB_MAP" || ! is_unsigned_number "$DMB_UNMAP" ||
       [ "$DMB_MAP" -gt 1000000000000 ] || [ "$DMB_UNMAP" -gt 1000000000000 ]; then
        test_result_record FAIL "$dco_label: unparsable or overflowed latency: $DMB_LINE"
        return 1
    fi
    if [ "$DMB_MAP" -eq 0 ] && [ "$DMB_UNMAP" -eq 0 ]; then
        test_result_record FAIL "$dco_label: map and unmap average are both 0 (100 ns units), no data: $DMB_LINE"
        return 1
    fi
    test_result_record PASS "$dco_label: map=$((DMB_MAP * 100))ns unmap=$((DMB_UNMAP * 100))ns"
    return 0
}

# dmb_expect_einval <label> <client arguments...>
# Record PASS when the driver rejects the call with EINVAL
# (map_benchmark_ioctl() validates the arguments before any thread runs),
# FAIL for any other outcome.
dmb_expect_einval() {
    dee_label=$1
    shift
    dmb_call "$dee_label" "$@"
    if [ "$DMB_RC" = "-1" ] && [ "$DMB_ERR" = "EINVAL" ]; then
        test_result_record PASS "$dee_label: rejected with EINVAL"
    else
        test_result_record FAIL "$dee_label: expected rc=-1 errno=EINVAL, got rc=${DMB_RC:-?} errno=${DMB_ERR:-?}: $DMB_LINE"
    fi
}

# dmb_api_baseline
# Read the DMA-API debug counters (CONFIG_DMA_API_DEBUG) into DMB_API_ERR0 and
# DMB_API_FREE0, both empty when DMA-API debug is not present, and log them.
dmb_api_baseline() {
    DMB_API_ERR0=$(dmb_api_read error_count || true)
    DMB_API_FREE0=$(dmb_api_read num_free_entries || true)
    if [ -n "$DMB_API_ERR0" ]; then
        log_info "DMA-API debug present: error_count=$DMB_API_ERR0 num_free_entries=${DMB_API_FREE0:-n/a}"
    else
        log_info "DMA-API debug (CONFIG_DMA_API_DEBUG) not present, error_count and leak checks not applicable"
    fi
}

# dmb_api_violation <free-entries-slack>
# Against dmb_api_baseline, print why the DMA-API debug counters show an
# error or a leak and return 1, or print nothing and return 0. Does not
# record a result, for loops that stop at the first violation.
dmb_api_violation() {
    [ -n "${DMB_API_ERR0:-}" ] || return 0
    dav_err=$(dmb_api_read error_count || true)
    if [ -n "$dav_err" ] && [ "$dav_err" -gt "$DMB_API_ERR0" ]; then
        printf 'DMA-API error_count grew %s -> %s\n' "$DMB_API_ERR0" "$dav_err"
        return 1
    fi
    dav_free=$(dmb_api_read num_free_entries || true)
    if [ -n "$dav_free" ] && [ -n "${DMB_API_FREE0:-}" ] && [ "$dav_free" -lt $((DMB_API_FREE0 - $1)) ]; then
        printf 'DMA-API num_free_entries fell %s -> %s (more than %s), mappings leaked\n' "$DMB_API_FREE0" "$dav_free" "$1"
        return 1
    fi
    return 0
}

# dmb_api_check <label> <free-entries-slack>
# Against dmb_api_baseline: FAIL when error_count grew (the baseline moves up
# so one error is reported once) or num_free_entries fell by more than
# <free-entries-slack>, a system-wide counter other drivers move too.
dmb_api_check() {
    [ -n "${DMB_API_ERR0:-}" ] || return 0
    dac_err=$(dmb_api_read error_count || true)
    dac_free=$(dmb_api_read num_free_entries || true)
    if [ -z "$dac_err" ]; then
        log_warn "$1: DMA-API error_count unreadable, error growth unverified"
    elif [ "$dac_err" -gt "$DMB_API_ERR0" ]; then
        test_result_record FAIL "$1: DMA-API debug error_count grew $DMB_API_ERR0 -> $dac_err"
        DMB_API_ERR0=$dac_err
    else
        test_result_record PASS "$1: DMA-API error_count unchanged at $dac_err"
    fi
    if [ -n "${DMB_API_FREE0:-}" ] && [ -n "$dac_free" ]; then
        if [ "$dac_free" -lt $((DMB_API_FREE0 - $2)) ]; then
            test_result_record FAIL "$1: DMA-API num_free_entries fell $DMB_API_FREE0 -> $dac_free (more than $2), mappings leaked"
        else
            test_result_record PASS "$1: DMA-API num_free_entries $DMB_API_FREE0 -> $dac_free, no mapping leak"
        fi
    fi
}

# Kernel log fault rules of dmb_kernel_window_check: kernel_log_filter_faults
# blocks tagged with one of the DMB_FAULT_MODULES names, and the SMMU and
# DMA-API signatures of DMB_SMMU_REGEX not already in such a block. No benign
# rule: every collected line counts, once.
DMB_FAULT_MODULES='dma_map_benchmark|map_benchmark|arm-smmu|iommu|DMA-API'
DMB_SMMU_REGEX='Unhandled (context|stream) fault|arm-smmu.*(fault|error)|DMA-API: |dma_map_(single|sg) failed'
# Counted lines printed to the console; a flood beyond it stays in files.
DMB_SCAN_PRINT_MAX=${DMB_SCAN_PRINT_MAX:-400}

# dmb_kernel_window_check <mark> <evidence-dir> [smmu-regex] [module-regex]
# Scan the kernel log since kernel_log_mark printed <mark> with the two rules
# above (the optional arguments replace them). Prints the scan parameters,
# every counted line with its rule and the read/collected/benign/counted
# summary, then records FAIL naming the first counted line, or PASS when none
# counted. Warns when the log window is unavailable.
dmb_kernel_window_check() {
    dkw_mark=$1
    dkw_out=$2
    dkw_smmu=${3:-$DMB_SMMU_REGEX}
    dkw_mod=${4:-$DMB_FAULT_MODULES}
    log_info "Kernel log scan: source dmesg since mark '${dkw_mark:-none}'; rule module-fault: kernel_log_filter_faults blocks of '$dkw_mod'; rule smmu-dma: grep -E '$dkw_smmu'; benign rules: none (every collected line counts)"
    if [ -z "$dkw_mark" ] || ! kernel_log_since "$dkw_mark" "$dkw_out/kernel-during-test.log" 2>/dev/null; then
        log_warn "Kernel log window unavailable (mark '${dkw_mark:-none}', status ${KERNEL_LOG_SINCE_STATUS:-unknown}, dmesg not readable), faults unverified"
        return 0
    fi
    dkw_read=$(wc -l <"$dkw_out/kernel-during-test.log" 2>/dev/null | tr -d '[:space:]')
    kernel_log_filter_faults "$dkw_out/kernel-during-test.log" "$dkw_mod" >"$dkw_out/kernel-faults.log" || true
    # smmu-dma counts only the lines module-fault did not already collect.
    # An awk set difference keyed on FILENAME: BusyBox grep -vxF -f drops
    # every line when the pattern file is empty, and NR == FNR stays true
    # past an empty first file.
    grep -E "$dkw_smmu" "$dkw_out/kernel-during-test.log" >"$dkw_out/kernel-smmu-all.log" 2>/dev/null || true
    awk -v seenfile="$dkw_out/kernel-faults.log" 'FILENAME == seenfile { seen[$0] = 1; next } !($0 in seen)' \
        "$dkw_out/kernel-faults.log" "$dkw_out/kernel-smmu-all.log" >"$dkw_out/kernel-smmu.log" 2>/dev/null || true
    dkw_counted=0
    dkw_first=""
    for dkw_pair in "module-fault:$dkw_out/kernel-faults.log" "smmu-dma:$dkw_out/kernel-smmu.log"; do
        dkw_rule=${dkw_pair%%:*}
        dkw_file=${dkw_pair#*:}
        [ -r "$dkw_file" ] || continue
        while IFS= read -r dkw_line || [ -n "$dkw_line" ]; do
            [ -n "$dkw_line" ] || continue
            dkw_counted=$((dkw_counted + 1))
            [ -n "$dkw_first" ] || dkw_first="$dkw_line (rule $dkw_rule)"
            if [ "$dkw_counted" -le "$DMB_SCAN_PRINT_MAX" ]; then
                log_info "[KERNEL-COUNTED rule=$dkw_rule] $dkw_line"
            fi
        done <"$dkw_file"
    done
    if [ "$dkw_counted" -gt "$DMB_SCAN_PRINT_MAX" ]; then
        log_info "[KERNEL-COUNTED] $((dkw_counted - DMB_SCAN_PRINT_MAX)) more counted lines not printed (cap $DMB_SCAN_PRINT_MAX); they are in $dkw_out/kernel-faults.log and kernel-smmu.log"
    fi
    log_info "Kernel log scan summary: window=${KERNEL_LOG_SINCE_STATUS:-unknown} read=${dkw_read:-0} collected=$dkw_counted benign=0 counted=$dkw_counted"
    if [ "$dkw_counted" -gt 0 ]; then
        test_result_record FAIL "Kernel log shows $dkw_counted IOMMU, DMA-API or benchmark fault line(s) during the run, first: $dkw_first"
    else
        test_result_record PASS "No IOMMU context fault, DMA-API warning or benchmark fault in the kernel log window (${dkw_read:-0} lines read, 0 counted)"
    fi
}
