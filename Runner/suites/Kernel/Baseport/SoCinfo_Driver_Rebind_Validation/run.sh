#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Qualcomm socinfo driver across repeated unbind and bind
# cycles: each qcom_socinfo_remove() must remove the soc device and the
# debugfs qcom_socinfo directory, each qcom_socinfo_probe() must read SMEM
# again and register them with the reference values and the same entries,
# the soc device index must be released and reused, kmemleak (when present)
# must report nothing from socinfo, and no new kernel errors are logged.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="SoCinfo_Driver_Rebind_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CYCLES=100
SOCINFO_LOG_REGEX='socinfo|qcom-socinfo|qcom_smem|smem'
SOCINFO_FAULT_REGEX='socinfo|qcom_smem|smem|soc_device_|soc_release'
# Growth allowed across the run for unrelated system activity. File
# handles and tasks are exact counts. Total slab includes the reclaimable
# dentry and inode caches, which other kernel users move over a run, so it
# is logged only, and unreclaimable slab (SUnreclaim) is judged instead.
# SUnreclaim is sampled after every probe and judged on its trend
# (system_resource_trend_growth): it fails only when both the median and the
# trimmed mean of the per-cycle increments, scaled over the cycles, exceed
# MAX_UNRECLAIM_TREND_KB. The first cycles after boot fill slab caches once
# and other services still start: on glymur-crd SUnreclaim rose 4328 kB over
# the first 25 cycles and 844 kB over the next 75, which is a step, not a
# leak. MAX_UNRECLAIM_GROWTH_KB limits the growth from start to end.
# These limits only catch gross growth: a soc device (a few kB) leaked per
# cycle stays below them, and a leaked debugfs tree is reclaimable slab.
# Such leaks are caught by the per-cycle removal and entry checks, the soc
# device index reuse and kmemleak when it is available.
MAX_FILE_HANDLE_GROWTH=128
MAX_TASK_GROWTH=32
MAX_UNRECLAIM_GROWTH_KB=16384
MAX_UNRECLAIM_TREND_KB=4096
MAX_KERNEL_MEM_GROWTH_KB=65536

usage() {
    cat <<EOF
Usage: $0 [--cycles N] [--help]

  --cycles  Unbind and bind cycles of the qcom-socinfo driver, 1 to 1000
            (default $CYCLES). Root only. Each cycle removes the soc device
            and debugfs qcom_socinfo briefly.
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --cycles)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                CYCLES=$2
                shift 2
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                test_result_finish FAIL "Unsupported option: $1, see --help"
                ;;
        esac
    done
}

parse_args "$@"

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! is_unsigned_number "$CYCLES" || [ "$CYCLES" -lt 1 ] || [ "$CYCLES" -gt 1000 ]; then
    test_result_finish FAIL "--cycles must be an integer from 1 to 1000, got '$CYCLES'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat cut head readlink sort wc; then
    test_result_finish SKIP "Image-provided utilities for socinfo rebind validation are unavailable (awk grep sed tr cat cut head readlink sort wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

SOCINFO_DRIVER_DIR="/sys/bus/platform/drivers/qcom-socinfo"
# shellcheck disable=SC2034 # Set by socinfo_driver_rebind, read by socinfo_driver_restore.
SOCINFO_REBIND_PENDING=0

# cleanup
# Bind socinfo again if a cycle left it unbound, and unload the module only
# when this test loaded it.
cleanup() {
    socinfo_driver_restore "$SOCINFO_DRIVER_DIR"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "socinfo rebind validation interrupted"' HUP INT TERM

socinfo_require_driver
case $? in
    0) ;;
    2) test_result_finish SKIP "$SOCINFO_REASON" ;;
    *) test_result_finish FAIL "$SOCINFO_REASON" ;;
esac
SOC_DIR=$(socinfo_find_soc_device /sys/bus/soc/devices) ||
    test_result_finish FAIL "socinfo is bound but no soc device reports family Snapdragon under /sys/bus/soc/devices"
if [ ! -e "$SOCINFO_DRIVER_DIR/unbind" ] || [ ! -e "$SOCINFO_DRIVER_DIR/bind" ]; then
    test_result_finish SKIP "$SOCINFO_DRIVER_DIR has no bind and unbind attributes, the driver cannot be rebound from userspace"
fi
if [ ! -w "$SOCINFO_DRIVER_DIR/unbind" ] || [ ! -w "$SOCINFO_DRIVER_DIR/bind" ]; then
    test_result_finish SKIP "$SOCINFO_DRIVER_DIR/unbind and bind are not writable by uid $(id -u 2>/dev/null || printf unknown), run as root"
fi
SOCDBG=""
dbg_root=$(socinfra_debugfs_root 2>/dev/null || true)
if [ -n "$dbg_root" ] && [ -d "$dbg_root/qcom_socinfo" ]; then
    SOCDBG="$dbg_root/qcom_socinfo"
else
    log_warn "debugfs qcom_socinfo is unavailable (mount debugfs at /sys/kernel/debug), only the soc device attributes are compared and the debugfs removal is not checked"
fi
log_info "socinfo soc device: $SOC_DIR, debugfs: ${SOCDBG:-none}, CONFIG_QCOM_SOCINFO=$(kernel_config_state CONFIG_QCOM_SOCINFO 2>/dev/null || printf unknown), cycles: $CYCLES"

LIST="$OUT_DIR/attributes.list"
socinfo_attribute_files "$SOC_DIR" "$SOCDBG" >"$LIST"
N_ATTR=$(grep -c . "$LIST" || true)
[ "$N_ATTR" -gt 0 ] || test_result_finish FAIL "No readable attribute under $SOC_DIR"
REF="$OUT_DIR/reference.snapshot"
socinfo_attribute_snapshot "$LIST" "$SOC_DIR" >"$REF"
unreadable=$(grep -F '<read-error>' "$REF" | cut -f1 | tr '\n' ' ')
if [ -n "$unreadable" ]; then
    test_result_finish FAIL "socinfo attributes cannot be read before the first rebind: $unreadable"
fi
log_info "Reference: $N_ATTR attributes, soc_id=$(cat "$SOC_DIR/soc_id" 2>/dev/null) revision=$(cat "$SOC_DIR/revision" 2>/dev/null) machine=$(cat "$SOC_DIR/machine" 2>/dev/null)"

scan_dmesg_errors "$OUT_DIR/kernel-before" "$SOCINFO_LOG_REGEX" "" "$SOCINFO_FAULT_REGEX" >/dev/null 2>&1 || true
RES_BEFORE=$(system_resource_snapshot)
printf '0 %s\n' "$RES_BEFORE" >"$OUT_DIR/resources.log"
log_info "Resources before: $RES_BEFORE"
KMEMLEAK=0
if kmemleak_clear "$dbg_root"; then
    KMEMLEAK=1
    log_info "kmemleak is active, its current reports were cleared before the first cycle"
else
    log_info "kmemleak is unavailable (needs CONFIG_DEBUG_KMEMLEAK and debugfs), leaks are checked through removal, entries and the soc device index only"
fi

start_s=$(get_monotonic_seconds)
c=1
done_cycles=0
fail_cycles=0
first_fail=""
rebind_fail=""
image_changes=0
soc_names=" ${SOC_DIR##*/}"
while [ "$c" -le "$CYCLES" ]; do
    if ! socinfo_driver_rebind "$SOCINFO_DRIVER_DIR" "$SOCDBG"; then
        rebind_fail="cycle $c: $SOCINFO_REASON"
        break
    fi
    printf '%s %s\n' "$c" "$(system_resource_snapshot)" >>"$OUT_DIR/resources.log"
    SOC_DIR=$SOCINFO_SOC_DIR
    case "$soc_names " in
        *" ${SOC_DIR##*/} "*) ;;
        *) soc_names="$soc_names ${SOC_DIR##*/}" ;;
    esac
    socinfo_attribute_files "$SOC_DIR" "$SOCDBG" >"$LIST"
    n_now=$(grep -c . "$LIST" || true)
    if [ "$n_now" -ne "$N_ATTR" ]; then
        fail_cycles=$((fail_cycles + 1))
        cp "$LIST" "$OUT_DIR/failed-$c.list"
        [ -n "$first_fail" ] || first_fail="cycle $c: the probe registered $n_now readable entries, the reference has $N_ATTR (see $OUT_DIR/failed-$c.list)"
        done_cycles=$c
        c=$((c + 1))
        continue
    fi
    {
        printf '#sample %s\n' "$c"
        socinfo_attribute_snapshot "$LIST" "$SOC_DIR"
    } >"$OUT_DIR/current.snapshot"
    socinfo_snapshot_mismatches "$REF" "$OUT_DIR/current.snapshot" "$SOCDBG" >"$OUT_DIR/current.mismatch"
    nimg=$(grep -c '^image' "$OUT_DIR/current.mismatch" || true)
    image_changes=$((image_changes + nimg))
    if grep -q '^\(fixed\|missing\)' "$OUT_DIR/current.mismatch"; then
        fail_cycles=$((fail_cycles + 1))
        cp "$OUT_DIR/current.snapshot" "$OUT_DIR/failed-$c.snapshot"
        cp "$OUT_DIR/current.mismatch" "$OUT_DIR/failed-$c.mismatch"
        if [ -z "$first_fail" ]; then
            first_fail="cycle $c: $(grep '^\(fixed\|missing\)' "$OUT_DIR/current.mismatch" | head -n 1 | cut -f3,4 | tr '\t' '=')"
        fi
    fi
    done_cycles=$c
    c=$((c + 1))
done
elapsed=$(($(get_monotonic_seconds) - start_s))
log_info "Soc device names registered across the cycles:$soc_names"
n_names=$(printf '%s\n' "$soc_names" | wc -w | tr -d ' ')

removed="the soc device was"
[ -n "$SOCDBG" ] && removed="the soc device and debugfs qcom_socinfo were"
if [ -n "$rebind_fail" ]; then
    test_result_record FAIL "qcom-socinfo rebind failed after $done_cycles good cycles, $rebind_fail"
else
    test_result_record PASS "qcom-socinfo was unbound and bound $done_cycles times in ${elapsed}s, $removed removed and registered again each time"
fi
# soc_release() frees the soc device index when the last reference goes, and
# soc_device_register() takes the lowest free one, so every probe reuses it.
# A growing index means a reference to the unregistered device leaks.
if [ "$done_cycles" -gt 1 ] && [ "$n_names" -gt 2 ]; then
    test_result_record FAIL "The soc device came back under $n_names names over $done_cycles cycles:$soc_names. soc_release() did not free the index, a reference to the unregistered soc device leaks"
elif [ "$done_cycles" -gt 1 ]; then
    test_result_record PASS "The soc device index was released and reused over $done_cycles cycles:$soc_names"
fi
if [ "$done_cycles" -eq 0 ]; then
    test_result_record FAIL "No rebind cycle completed, so no value registered by a new probe was compared"
elif [ "$fail_cycles" -eq 0 ]; then
    test_result_record PASS "After each of $done_cycles probes the same $N_ATTR socinfo attributes were registered, read from SMEM again and equal to the reference values"
else
    test_result_record FAIL "$fail_cycles of $done_cycles probes registered changed or missing socinfo values, first failing $first_fail (evidence $OUT_DIR/failed-*.mismatch)"
fi
if [ "$image_changes" -gt 0 ]; then
    log_warn "$image_changes image version entry reads differed from the reference. The remote images write SMEM_IMAGE_VERSION_TABLE themselves, so this is reported but not judged"
fi

RES_AFTER=$(system_resource_snapshot)
printf 'end %s\n' "$RES_AFTER" >>"$OUT_DIR/resources.log"
log_info "Resources after: $RES_AFTER"
if growth=$(system_resource_growth "$RES_BEFORE" "$RES_AFTER" "$MAX_FILE_HANDLE_GROWTH" "$MAX_TASK_GROWTH" - "$MAX_KERNEL_MEM_GROWTH_KB" "$MAX_UNRECLAIM_GROWTH_KB"); then
    test_result_record PASS "No resource growth over $done_cycles rebind cycles: $(system_resource_summary "$RES_BEFORE" "$RES_AFTER"), sunreclaim_kb $(system_resource_field "$RES_BEFORE" sunreclaim_kb) -> $(system_resource_field "$RES_AFTER" sunreclaim_kb), total slab logged only"
else
    log_file_with_label "resources" "$OUT_DIR/resources.log" 20
    test_result_record FAIL "Resources grew over $done_cycles rebind cycles: $(printf '%s\n' "$growth" | tr '\n' ';' | sed 's/;$//'), see $OUT_DIR/resources.log"
fi
trend=$(system_resource_trend_growth sunreclaim_kb "$OUT_DIR/resources.log" "$MAX_UNRECLAIM_TREND_KB" cycle)
case $? in
    0) test_result_record PASS "Unreclaimable slab has no steady growth over $done_cycles rebind cycles: sunreclaim_kb $trend, not both above +$MAX_UNRECLAIM_TREND_KB kB" ;;
    1) test_result_record FAIL "Unreclaimable slab grew steadily over $done_cycles rebind cycles: sunreclaim_kb $trend, both above +$MAX_UNRECLAIM_TREND_KB kB, cycle:kB $(system_resource_series_field "$OUT_DIR/resources.log" sunreclaim_kb): a bind or unbind may leak, see $OUT_DIR/resources.log" ;;
    *) log_warn "Unreclaimable slab growth over $done_cycles rebind cycles is not judged on its trend: fewer than 2 increments with a readable sunreclaim_kb in $OUT_DIR/resources.log, raise --cycles" ;;
esac

if [ "$KMEMLEAK" -eq 1 ]; then
    kmemleak_report "$OUT_DIR/kmemleak-socinfo.log" 'qcom_socinfo|socinfo_|soc_device_' "$dbg_root"
    case $? in
        0)
            log_file_with_label "kmemleak" "$OUT_DIR/kmemleak-socinfo.log" 30
            test_result_record FAIL "kmemleak reports unreferenced objects allocated by socinfo or the soc device code, see $OUT_DIR/kmemleak-socinfo.log"
            ;;
        1)
            test_result_record PASS "kmemleak reports no unreferenced object from socinfo or the soc device code after $done_cycles cycles (objects younger than 5 s are not yet reported)"
            ;;
        *)
            log_warn "The kmemleak scan could not run, leaks were checked through removal, entries and the soc device index only"
            ;;
    esac
fi

drv=$(platform_device_driver_name "$SOCINFO_PLATFORM_DEVICE" 2>/dev/null || printf 'none\n')
if [ "$drv" = qcom-socinfo ]; then
    test_result_record PASS "qcom-socinfo is bound after the run"
else
    test_result_record FAIL "qcom-socinfo is bound to '$drv' after the run"
fi

kernel_log_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$SOCINFO_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "$SOCINFO_FAULT_REGEX"
case $? in
    0)
        log_file_with_label "kernel" "$OUT_DIR/kernel-new-errors.log" 20
        test_result_record FAIL "New kernel errors were logged during the socinfo rebind cycles, see $OUT_DIR/kernel-new-errors.log"
        ;;
    1)
        test_result_record PASS "No new socinfo or smem errors and no kernel faults in socinfo, smem or the soc device code were logged"
        ;;
    *)
        test_result_record SKIP "The kernel log is unavailable, new kernel errors cannot be checked"
        ;;
esac

test_result_finish
