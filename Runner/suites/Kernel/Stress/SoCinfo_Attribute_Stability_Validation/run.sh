#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate socinfo stability over many iterations: every iteration reads every
# soc device attribute and debugfs qcom_socinfo entry and must see the
# reference values, optionally after unbinding and rebinding the driver,
# while file handles, tasks, unreclaimable slab and kernel-held memory do
# not grow and no new kernel errors are logged.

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

TESTNAME="SoCinfo_Attribute_Stability_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=500
MIN_ITERATIONS=100
DURATION=240
REBIND=0
SOCINFO_LOG_REGEX='socinfo|qcom-socinfo|qcom_smem|smem'
SOCINFO_FAULT_REGEX='socinfo|qcom_smem|smem|soc_device_'
# Leak gates. File handles and tasks are exact counts, their growth over
# the whole run is limited to MAX_FILE_HANDLE_GROWTH and MAX_TASK_GROWTH.
# Total slab includes the reclaimable dentry and inode caches, which other
# kernel users move over a run, so it is logged only. Unreclaimable slab
# (SUnreclaim) is sampled every RESOURCE_EVERY iterations and judged over
# the second half of the run, after the one-time allocations of the first
# iterations:
# - the median of its increments between consecutive samples and their
#   mean without the largest one (system_resource_step_rate), per
#   attribute read, must both stay within MAX_UNRECLAIM_BYTES_PER_READ.
#   That is about 16 kB per iteration of 123 to 154 reads, for example 120
#   bytes leaked on every read of every entry. A page leaked on every read
#   of a single entry stays below it. One step of another kernel user
#   changes one increment and neither statistic, a leak that shows in only
#   some intervals raises the trimmed mean. Three runs on x7181 and
#   kaanapali, sampled every 50 iterations, had a median of 4 to 7 bytes
#   per read over the second half. Slow boards grew by 23 to 38 bytes per
#   read over whole runs, start-up included, and are not measured yet at
#   this sampling. The rate is only judged over MIN_RATE_ITERATIONS
#   iterations and MIN_RATE_INTERVALS intervals;
# - SUnreclaim and kernel-held memory must not grow by more than
#   MAX_UNRECLAIM_GROWTH_KB and MAX_KERNEL_MEM_GROWTH_KB from the middle to
#   the end of the run, a gross bound. Kernel-held memory also moves with
#   deferred vmalloc frees, its limit catches pages kept per iteration.
MAX_FILE_HANDLE_GROWTH=128
MAX_TASK_GROWTH=32
RESOURCE_EVERY=10
MAX_UNRECLAIM_BYTES_PER_READ=128
MIN_RATE_ITERATIONS=70
MIN_RATE_INTERVALS=5
MAX_UNRECLAIM_GROWTH_KB=4096
MAX_KERNEL_MEM_GROWTH_KB=16384

usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--min-iterations N] [--duration S] [--rebind 0|1] [--help]

  --iterations      Full attribute read iterations, 1 to 100000 (default $ITERATIONS).
  --min-iterations  Iterations that must complete when --duration stops the
                    run early, 1 to 100000, at most --iterations
                    (default $MIN_ITERATIONS).
  --duration        Stop after S seconds even if iterations remain, 0 for no
                    limit (default $DURATION).
  --rebind          1 unbinds and rebinds the qcom-socinfo driver before every
                    iteration and requires the same values after each probe.
                    Root only, and it removes the soc device briefly
                    (default $REBIND). SoCinfo_Driver_Rebind_Validation runs
                    this path as its own test.
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--min-iterations|--duration|--rebind)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --iterations) ITERATIONS=$2 ;;
                    --min-iterations) MIN_ITERATIONS=$2 ;;
                    --duration) DURATION=$2 ;;
                    --rebind) REBIND=$2 ;;
                esac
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

if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 100000 ]; then
    test_result_finish FAIL "--iterations must be an integer from 1 to 100000, got '$ITERATIONS'"
fi
if ! is_unsigned_number "$MIN_ITERATIONS" || [ "$MIN_ITERATIONS" -lt 1 ] || [ "$MIN_ITERATIONS" -gt 100000 ]; then
    test_result_finish FAIL "--min-iterations must be an integer from 1 to 100000, got '$MIN_ITERATIONS'"
fi
# A run asked for fewer iterations than the floor must complete all of them.
[ "$MIN_ITERATIONS" -gt "$ITERATIONS" ] && MIN_ITERATIONS=$ITERATIONS
if ! is_unsigned_number "$DURATION"; then
    test_result_finish FAIL "--duration must be a whole number of seconds, got '$DURATION'"
fi
case "$REBIND" in
    0|1) ;;
    *) test_result_finish FAIL "--rebind must be 0 or 1, got '$REBIND'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat cut head readlink sort wc; then
    test_result_finish SKIP "Image-provided utilities for socinfo stability validation are unavailable (awk grep sed tr cat cut head readlink sort wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

SOCINFO_DRIVER_DIR="/sys/bus/platform/drivers/qcom-socinfo"
# shellcheck disable=SC2034 # Set by socinfo_driver_rebind, read by socinfo_driver_restore.
SOCINFO_REBIND_PENDING=0

# cleanup
# Rebind socinfo if this test left it unbound, and unload the module only
# when this test loaded it.
cleanup() {
    socinfo_driver_restore "$SOCINFO_DRIVER_DIR"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "socinfo stability validation interrupted"' HUP INT TERM

socinfo_require_driver
case $? in
    0) ;;
    2) test_result_finish SKIP "$SOCINFO_REASON" ;;
    *) test_result_finish FAIL "$SOCINFO_REASON" ;;
esac
SOC_DIR=$(socinfo_find_soc_device /sys/bus/soc/devices) ||
    test_result_finish FAIL "socinfo is bound but no soc device reports family Snapdragon under /sys/bus/soc/devices"
SOCDBG=""
dbg_root=$(socinfra_debugfs_root 2>/dev/null || true)
if [ -n "$dbg_root" ] && [ -d "$dbg_root/qcom_socinfo" ]; then
    SOCDBG="$dbg_root/qcom_socinfo"
else
    log_warn "debugfs qcom_socinfo is unavailable (mount debugfs at /sys/kernel/debug), only the soc device attributes are read"
fi
log_info "socinfo soc device: $SOC_DIR, debugfs: ${SOCDBG:-none}, CONFIG_QCOM_SOCINFO=$(kernel_config_state CONFIG_QCOM_SOCINFO 2>/dev/null || printf unknown)"
if [ "$REBIND" -eq 1 ] && { [ ! -w "$SOCINFO_DRIVER_DIR/unbind" ] || [ ! -w "$SOCINFO_DRIVER_DIR/bind" ]; }; then
    test_result_finish FAIL "--rebind 1 requested but $SOCINFO_DRIVER_DIR/unbind or bind is not writable, run as root"
fi

LIST="$OUT_DIR/attributes.list"
socinfo_attribute_files "$SOC_DIR" "$SOCDBG" >"$LIST"
N_ATTR=$(grep -c . "$LIST" || true)
[ "$N_ATTR" -gt 0 ] || test_result_finish FAIL "No readable attribute under $SOC_DIR"
REF="$OUT_DIR/reference.snapshot"
socinfo_attribute_snapshot "$LIST" "$SOC_DIR" >"$REF"
unreadable=$(grep -F '<read-error>' "$REF" | cut -f1 | tr '\n' ' ')
if [ -n "$unreadable" ]; then
    test_result_finish FAIL "socinfo attributes cannot be read: $unreadable"
fi
log_info "Reference: $N_ATTR attributes, soc_id=$(cat "$SOC_DIR/soc_id" 2>/dev/null) revision=$(cat "$SOC_DIR/revision" 2>/dev/null)"
log_info "Iterations: $ITERATIONS (at least $MIN_ITERATIONS within the duration limit), duration limit: ${DURATION}s, rebind: $REBIND"
# Only the seq_file debugfs entries read SMEM on every read. The soc device
# attributes and the u32/x32 debugfs entries are copies qcom_socinfo_probe()
# took, which only --rebind 1 makes the driver read from SMEM again.
LIVE=$(socinfo_live_smem_entries "$LIST" "$SOCDBG")
log_info "Entries read from SMEM on every read: ${LIVE:-none}. The other values are probe-time copies$([ "$REBIND" -eq 1 ] && printf ', read from SMEM again by every rebind')"

scan_dmesg_errors "$OUT_DIR/kernel-before" "$SOCINFO_LOG_REGEX" "" "$SOCINFO_FAULT_REGEX" >/dev/null 2>&1 || true
RES_BEFORE=$(system_resource_snapshot)
printf '0 %s\n' "$RES_BEFORE" >"$OUT_DIR/resources.log"
log_info "Resources before: $RES_BEFORE"

start_s=$(get_monotonic_seconds)
duration_stop=0
i=1
done_iter=0
fail_iter=0
first_fail=""
rebind_fail=""
image_changes=0
while [ "$i" -le "$ITERATIONS" ]; do
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - start_s)) -ge "$DURATION" ]; then
        log_warn "Duration limit of ${DURATION}s reached after $done_iter of $ITERATIONS iterations"
        duration_stop=1
        break
    fi
    if [ "$REBIND" -eq 1 ]; then
        if ! socinfo_driver_rebind "$SOCINFO_DRIVER_DIR" "$SOCDBG"; then
            rebind_fail="iteration $i: $SOCINFO_REASON"
            break
        fi
        SOC_DIR=$SOCINFO_SOC_DIR
        socinfo_attribute_files "$SOC_DIR" "$SOCDBG" >"$LIST"
    fi
    {
        printf '#sample %s\n' "$i"
        socinfo_attribute_snapshot "$LIST" "$SOC_DIR"
    } >"$OUT_DIR/current.snapshot"
    socinfo_snapshot_mismatches "$REF" "$OUT_DIR/current.snapshot" "$SOCDBG" >"$OUT_DIR/current.mismatch"
    nimg=$(grep -c '^image' "$OUT_DIR/current.mismatch" || true)
    image_changes=$((image_changes + nimg))
    if grep -q '^\(fixed\|missing\)' "$OUT_DIR/current.mismatch"; then
        fail_iter=$((fail_iter + 1))
        cp "$OUT_DIR/current.snapshot" "$OUT_DIR/failed-$i.snapshot"
        cp "$OUT_DIR/current.mismatch" "$OUT_DIR/failed-$i.mismatch"
        if [ -z "$first_fail" ]; then
            first_fail="iteration $i: $(grep '^\(fixed\|missing\)' "$OUT_DIR/current.mismatch" | head -n 1 | cut -f3,4 | tr '\t' '=')"
        fi
    fi
    done_iter=$i
    if [ $((i % RESOURCE_EVERY)) -eq 0 ]; then
        printf '%s %s\n' "$i" "$(system_resource_snapshot)" >>"$OUT_DIR/resources.log"
    fi
    i=$((i + 1))
done
elapsed=$(($(get_monotonic_seconds) - start_s))

if [ -n "$rebind_fail" ]; then
    test_result_record FAIL "socinfo driver rebind failed, $rebind_fail"
elif [ "$REBIND" -eq 1 ]; then
    test_result_record PASS "qcom-socinfo was unbound and rebound $done_iter times, the soc device and debugfs were removed and registered again each time"
fi
what="read-path consistency, live SMEM entries: ${LIVE:-none}"
[ "$REBIND" -eq 1 ] && what="every value re-read from SMEM by a rebind"
shortfall=""
[ "$duration_stop" -eq 1 ] && shortfall=", stopped by the ${DURATION}s duration limit before the $ITERATIONS requested"
if [ "$done_iter" -eq 0 ]; then
    test_result_record FAIL "No iteration completed"
elif [ "$fail_iter" -ne 0 ]; then
    test_result_record FAIL "$fail_iter of $done_iter iterations read changed or missing socinfo values, first failing $first_fail (evidence $OUT_DIR/failed-*.mismatch)"
elif [ -z "$rebind_fail" ] && [ "$done_iter" -lt "$MIN_ITERATIONS" ]; then
    test_result_record FAIL "Only $done_iter of $ITERATIONS iterations completed in ${elapsed}s$shortfall, at least $MIN_ITERATIONS are required: raise --duration or lower --iterations"
else
    test_result_record PASS "$done_iter of $ITERATIONS iterations in ${elapsed}s read all $N_ATTR socinfo attributes with the reference values$shortfall ($what)"
fi
if [ "$image_changes" -gt 0 ]; then
    log_warn "$image_changes image version entry reads differed from the reference. The remote images write SMEM_IMAGE_VERSION_TABLE themselves, so this is reported but not judged"
fi

RES_AFTER=$(system_resource_snapshot)
# The last iterations count in the second half even when they end between
# two samples.
if [ $((done_iter % RESOURCE_EVERY)) -ne 0 ]; then
    printf '%s %s\n' "$done_iter" "$RES_AFTER" >>"$OUT_DIR/resources.log"
fi
printf 'end %s\n' "$RES_AFTER" >>"$OUT_DIR/resources.log"
log_info "Resources after: $RES_AFTER"
log_info "Resources over the whole run: $(system_resource_summary "$RES_BEFORE" "$RES_AFTER"), sunreclaim_kb $(system_resource_field "$RES_BEFORE" sunreclaim_kb) -> $(system_resource_field "$RES_AFTER" sunreclaim_kb). Total slab is logged only"
if growth=$(system_resource_growth "$RES_BEFORE" "$RES_AFTER" "$MAX_FILE_HANDLE_GROWTH" "$MAX_TASK_GROWTH" - -); then
    test_result_record PASS "File handles $(system_resource_field "$RES_BEFORE" file_handles) -> $(system_resource_field "$RES_AFTER" file_handles) and tasks $(system_resource_field "$RES_BEFORE" tasks) -> $(system_resource_field "$RES_AFTER" tasks) over $done_iter iterations, within +$MAX_FILE_HANDLE_GROWTH and +$MAX_TASK_GROWTH"
else
    test_result_record FAIL "File handles or tasks grew over $done_iter iterations: $(printf '%s\n' "$growth" | tr '\n' ';' | sed 's/;$//'), see $OUT_DIR/resources.log"
fi
# The second half, from the last sample at or before the middle of the
# completed iterations.
HALF="$OUT_DIR/resources-second-half.txt"
if start=$(system_resource_series_from "$OUT_DIR/resources.log" $((done_iter / 2)) "$HALF"); then
    half=${start%% *}
    RES_MID=${start#* }
else
    half=0
    RES_MID=$RES_BEFORE
fi
window="iterations $((half + 1))-$done_iter"
log_info "Unreclaimable slab from iteration $half, iteration:kB: $(system_resource_series_field "$HALF" sunreclaim_kb)"
if growth=$(system_resource_growth "$RES_MID" "$RES_AFTER" - - - "$MAX_KERNEL_MEM_GROWTH_KB" "$MAX_UNRECLAIM_GROWTH_KB"); then
    test_result_record PASS "Unreclaimable slab $(system_resource_field "$RES_MID" sunreclaim_kb) -> $(system_resource_field "$RES_AFTER" sunreclaim_kb) kB and kernel-held memory $(system_resource_field "$RES_MID" kernel_kb) -> $(system_resource_field "$RES_AFTER" kernel_kb) kB over $window, within +$MAX_UNRECLAIM_GROWTH_KB and +$MAX_KERNEL_MEM_GROWTH_KB kB"
else
    log_file_with_label "resources" "$OUT_DIR/resources.log" 60
    test_result_record FAIL "Resources grew over $window: $(printf '%s\n' "$growth" | tr '\n' ';' | sed 's/;$//'), see $OUT_DIR/resources.log"
fi
if rate=$(system_resource_step_rate sunreclaim_kb "$HALF"); then
    # Median and trimmed mean per iteration, converted to bytes per read.
    bpr=$(printf '%s\n' "$rate" | awk -v n="$N_ATTR" '{ printf "%.1f", $1 / n }')
    tpr=$(printf '%s\n' "$rate" | awk -v n="$N_ATTR" '{ printf "%.1f", $2 / n }')
    intervals=$(printf '%s\n' "$rate" | awk '{ print $3 }')
    span=${rate##* }
    rate_text="median $bpr and trimmed mean $tpr bytes per attribute read ($N_ATTR reads per iteration) over $intervals intervals spanning $span iterations"
    if [ "$span" -lt "$MIN_RATE_ITERATIONS" ] || [ "$intervals" -lt "$MIN_RATE_INTERVALS" ]; then
        test_result_record SKIP "Unreclaimable slab growth rate in $window is not judged, $rate_text: it needs $MIN_RATE_ITERATIONS iterations and $MIN_RATE_INTERVALS intervals, raise --duration or --iterations"
    elif awk -v s="$bpr" -v t="$tpr" -v l="$MAX_UNRECLAIM_BYTES_PER_READ" 'BEGIN { exit !(s > l || t > l) }'; then
        log_file_with_label "resources" "$HALF" 60
        test_result_record FAIL "Unreclaimable slab grew at a $rate_text in $window, one of them above $MAX_UNRECLAIM_BYTES_PER_READ: socinfo reads may leak, see $HALF"
    else
        test_result_record PASS "Unreclaimable slab growth in $window: $rate_text, both within $MAX_UNRECLAIM_BYTES_PER_READ"
    fi
else
    test_result_record SKIP "Unreclaimable slab growth rate in $window is not judged: fewer than 3 readable samples, raise --duration or --iterations"
fi

drv=$(platform_device_driver_name "$SOCINFO_PLATFORM_DEVICE" 2>/dev/null || printf 'none\n')
if [ "$drv" = qcom-socinfo ]; then
    test_result_record PASS "qcom-socinfo is still bound after the run"
else
    test_result_record FAIL "qcom-socinfo is bound to '$drv' after the run"
fi

kernel_log_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$SOCINFO_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "$SOCINFO_FAULT_REGEX"
case $? in
    0)
        log_file_with_label "kernel" "$OUT_DIR/kernel-new-errors.log" 20
        test_result_record FAIL "New kernel errors were logged during the socinfo stability run, see $OUT_DIR/kernel-new-errors.log"
        ;;
    1)
        test_result_record PASS "No new socinfo or smem errors and no kernel faults in socinfo or smem code were logged"
        ;;
    *)
        test_result_record SKIP "The kernel log is unavailable, new kernel errors cannot be checked"
        ;;
esac

test_result_finish
