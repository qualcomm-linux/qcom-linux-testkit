#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Bounded repetition of the IOMMU group sysfs state snapshot and of batched
# reads of every group attribute, with kernel resource and log checks.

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
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"


TESTNAME="smmu_group_stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=200
# Bounds the loop on slow targets, where 200 iterations have taken from
# 3 to more than 20 minutes on the same board.
DURATION=600
READS=50
IOMMU_LOG_REGEX='.*(arm-smmu|smmu|iommu).*'
# Growth allowed across the run. A sysfs attribute read allocates
# unreclaimable slab, so one leaked 64-byte object per read exceeds the
# SUnreclaim limit with the default reads and iterations on every target
# that has at least ten IOMMU groups. kernel_kb is a coarse limit for
# larger leaks outside slab. File handles, tasks and total slab are
# system-wide counters that other activity moves freely, so they are
# logged and not judged.
MAX_SUNRECLAIM_GROWTH_KB=4096
MAX_KERNEL_MEM_GROWTH_KB=65536
# Before the reference is taken, wait up to SETTLE_TIMEOUT seconds for the
# IOMMU group state to stay unchanged over SETTLE_WINDOW seconds with no
# remote processor crashed or deleted, so the reference is not taken while
# groups are still being created or removed. Devices created later are
# adopted.
SETTLE_TIMEOUT=60
SETTLE_WINDOW=3
TAB=$(printf '\t')

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--duration S] [--reads N] [--help]

  --iterations  Iterations, 1 to 100000 (default $ITERATIONS). Each one
                compares a full IOMMU group state snapshot with the
                reference and reads every group's type and
                reserved_regions --reads times.
  --duration    Stop after S seconds even if iterations remain, 0 for no
                limit, up to 86400 (default $DURATION).
  --reads       Reads of each group attribute per iteration, in one batch,
                0 to 10000 (default $READS).

The reference is taken once the group state is unchanged over
${SETTLE_WINDOW}s with no remoteproc crashed or deleted, waiting at
most ${SETTLE_TIMEOUT}s. Members that bind later are logged and adopted into
the reference. A reference member that changes or disappears is a FAIL.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--reads)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --reads) READS=$2 ;;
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 100000 ]; then
    test_result_finish FAIL "--iterations must be an integer from 1 to 100000, got '$ITERATIONS'"
fi
if ! is_unsigned_number "$DURATION" || [ "$DURATION" -gt 86400 ]; then
    test_result_finish FAIL "--duration must be an integer from 0 to 86400 seconds, got '$DURATION'"
fi
if ! is_unsigned_number "$READS" || [ "$READS" -gt 10000 ]; then
    test_result_finish FAIL "--reads must be an integer from 0 to 10000, got '$READS'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep find readlink sort cut tr wc cmp; then
    test_result_finish SKIP "Image-provided utilities for IOMMU group stability validation are unavailable (awk grep find readlink sort cut tr wc cmp)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence directory under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
trap 'test_result_finish FAIL "IOMMU group stability validation interrupted"' HUP INT TERM

iommu_dt_provider_nodes >"$OUT_DIR/dt_providers.txt"
case $? in
    0|1) ;;
    *) test_result_finish FAIL "The runtime device tree cannot be searched for #iommu-cells providers" ;;
esac
n_prov=$(grep -c . "$OUT_DIR/dt_providers.txt" || true)

REF="$OUT_DIR/ref.tsv"
log_info "Waiting up to ${SETTLE_TIMEOUT}s for the IOMMU group state to be unchanged over ${SETTLE_WINDOW}s with no remoteproc crashed or deleted (remoteproc: $(remoteproc_state_summary))"
iommu_group_state_settle "$REF" "$SETTLE_TIMEOUT" "$SETTLE_WINDOW"
settle_rc=$?
log_file_with_label SETTLE "$REF.log" 60
case "$settle_rc" in
    0)
        log_info "IOMMU group state settled after ${IOMMU_SETTLE_WAITED_S}s, $IOMMU_SETTLE_CHANGES polls saw it change (remoteproc: $(remoteproc_state_summary))"
        ;;
    1)
        iommu_group_state_compare "$REF.prev" "$REF" >"$OUT_DIR/settle.cmp"
        if [ "$?" -eq 2 ]; then
            iommu_group_change_describe "$REF.devices" <"$OUT_DIR/settle.cmp" >"$OUT_DIR/settle.txt"
            log_file_with_label SETTLE-CHANGE "$OUT_DIR/settle.txt" 40
            test_result_finish FAIL "IOMMU group members were still removed or changed after the ${SETTLE_TIMEOUT}s settle wait, first: $(head -n 1 "$OUT_DIR/settle.txt") (remoteproc: $(remoteproc_state_summary))"
        fi
        log_warn "IOMMU group state did not settle within ${SETTLE_TIMEOUT}s ($IOMMU_SETTLE_CHANGES polls changed, remoteproc transitional: ${IOMMU_SETTLE_RPROC:-none}), the latest snapshot is the reference and members added later are adopted"
        ;;
    *)
        test_result_finish FAIL "Cannot write the IOMMU group reference snapshot $REF"
        ;;
esac
# Member devices for naming changes: those seen while settling and now.
{ cat "$REF.devices"; iommu_group_member_devices; } | sort -u >"$OUT_DIR/ref-devices.tsv"
nref=$(grep -c . "$REF" || true)
if [ "$nref" -eq 0 ]; then
    if [ "$n_prov" -gt 0 ]; then
        test_result_finish FAIL "The DT enables $n_prov IOMMU providers but /sys/kernel/iommu_groups has no group member, check the SMMU driver probe"
    fi
    test_result_finish SKIP "No enabled DT IOMMU provider and no IOMMU group member, the target has no IOMMU"
fi
log_file_with_label IOMMU-STATE "$REF" 120
# The judged reference: members bound during the run are adopted into it.
LIVE_REF="$OUT_DIR/ref-live.tsv"
cp "$REF" "$LIVE_REF" || test_result_finish FAIL "Cannot copy the reference snapshot to $LIVE_REF"
REF_STATE=$(cat "$REF")

# Expected first line of every reference group attribute for the batched
# read checks.
ATTRS="$OUT_DIR/attributes.txt"
: >"$ATTRS"
cut -f1 "$REF" | sort -un >"$OUT_DIR/ref-groups.txt"
while IFS= read -r gid; do
    g=/sys/kernel/iommu_groups/$gid
    for a in type reserved_regions; do
        v=""
        IFS= read -r v 2>/dev/null <"$g/$a" || true
        printf '%s\t%s\n' "$g/$a" "$v" >>"$ATTRS"
    done
done <"$OUT_DIR/ref-groups.txt"
n_attrs=$(grep -c . "$ATTRS" || true)
iommu_class_units >"$OUT_DIR/units-before.txt" || true
log_file_with_label IOMMU-UNITS "$OUT_DIR/units-before.txt" 40

scan_dmesg_errors "$OUT_DIR/kernel-before" "$IOMMU_LOG_REGEX" "" >/dev/null 2>&1 || true
RES_BEFORE=$(system_resource_snapshot)
printf 'start %s\n' "$RES_BEFORE" >"$OUT_DIR/resources.log"
log_info "iterations=$ITERATIONS duration=${DURATION}s reads=$READS per attribute, $n_attrs attributes of $((n_attrs / 2)) groups, $nref members"
log_info "Resources before: $RES_BEFORE"

# Clock overhead of one timed batch (two clock reads and the reader start),
# the lowest of five, is subtracted from every batch so the KPI measures the reads alone.
clock_ns=""
if [ "$READS" -gt 0 ]; then
    k=0
    while [ "$k" -lt 5 ]; do
        file_read_batch_ns "$ATTRS" 0 ||
            test_result_finish FAIL "The clock cannot be read through date or /proc/uptime"
        if [ -z "$clock_ns" ] || [ "$FILE_READ_BATCH_NS" -lt "$clock_ns" ]; then
            clock_ns=$FILE_READ_BATCH_NS
        fi
        k=$((k + 1))
    done
    log_info "Clock overhead per timed batch: ${clock_ns} ns ($(clock_ns_resolution) resolution)"
fi

start_s=$(get_monotonic_seconds)
i=1
done_iter=0
fail_iter=0
first_fail=""
first_fail_desc=""
read_bad=0
first_read_bad=""
type_ns=0
type_reads=0
resv_ns=0
resv_reads=0
while [ "$i" -le "$ITERATIONS" ]; do
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - start_s)) -ge "$DURATION" ]; then
        log_info "Duration limit of ${DURATION}s reached after $done_iter iterations"
        break
    fi
    cur=$(iommu_group_state_snapshot)
    if [ "$cur" != "$REF_STATE" ]; then
        printf '%s\n' "$cur" >"$OUT_DIR/current.tsv"
        iommu_group_state_compare "$LIVE_REF" "$OUT_DIR/current.tsv" >"$OUT_DIR/current.cmp"
        crc=$?
        [ "$crc" -le 2 ] || test_result_finish FAIL "Cannot compare the IOMMU group state with $LIVE_REF"
        if [ "$crc" -le 1 ]; then
            # Only new members: devices that bound after the reference, such
            # as the FastRPC context banks of a DSP that finished booting.
            # They are logged once and adopted, so later changes are judged.
            iommu_group_member_devices >"$OUT_DIR/current-devices.tsv"
            while IFS="$TAB" read -r _ gid member where; do
                awk -F '\t' -v g="$gid" -v m="$member" '$1 == g && $2 == m' "$OUT_DIR/current-devices.tsv" >>"$OUT_DIR/ref-devices.tsv"
                printf 'iteration %s\t%s\t%s\t%s\n' "$i" "$gid" "$member" "$where" >>"$OUT_DIR/appeared.tsv"
            done <"$OUT_DIR/current.cmp"
            iommu_group_change_describe "$OUT_DIR/ref-devices.tsv" <"$OUT_DIR/current.cmp" >"$OUT_DIR/current.txt"
            while IFS= read -r line; do
                log_info "Iteration $i: $line, bound after the reference and adopted into it"
            done <"$OUT_DIR/current.txt"
            cp "$OUT_DIR/current.tsv" "$LIVE_REF" || test_result_finish FAIL "Cannot update the reference snapshot $LIVE_REF"
            REF_STATE=$cur
        else
            fail_iter=$((fail_iter + 1))
            if [ -z "$first_fail" ]; then
                first_fail=$i
                cp "$OUT_DIR/current.tsv" "$OUT_DIR/failed-$i.tsv"
                cp "$OUT_DIR/current.cmp" "$OUT_DIR/failed-$i.cmp"
                text_file_diff "$LIVE_REF" "$OUT_DIR/failed-$i.tsv" >"$OUT_DIR/failed-$i.diff" 2>&1
                { cat "$OUT_DIR/ref-devices.tsv"; iommu_group_member_devices; } | sort -u >"$OUT_DIR/failed-$i.devices"
                iommu_group_change_describe "$OUT_DIR/failed-$i.devices" <"$OUT_DIR/current.cmp" >"$OUT_DIR/failed-$i.txt"
                first_fail_desc=$(grep -v -e ' appeared in new IOMMU group ' -e ' joined IOMMU group ' "$OUT_DIR/failed-$i.txt" | head -n 1)
            fi
        fi
    fi
    if [ "$READS" -gt 0 ]; then
        while IFS="$(printf '\t')" read -r path want; do
            # Every read of the batch is compared, not only the last one.
            file_read_batch_ns "$path" "$READS" "$want" ||
                test_result_finish FAIL "The clock cannot be read through date or /proc/uptime"
            net_ns=$((FILE_READ_BATCH_NS - clock_ns))
            [ "$net_ns" -ge 0 ] || net_ns=0
            case "$path" in
                */type) type_ns=$((type_ns + net_ns)); type_reads=$((type_reads + READS)) ;;
                *) resv_ns=$((resv_ns + net_ns)); resv_reads=$((resv_reads + READS)) ;;
            esac
            bad=${FILE_READ_MISMATCHES:-$READS}
            if [ "$bad" -ne 0 ]; then
                read_bad=$((read_bad + bad))
                [ -n "$first_read_bad" ] || first_read_bad="iteration $i $path: $bad of $READS reads differed from '$want', the last read '$FILE_READ_LAST_VALUE'"
            fi
        done <"$ATTRS"
    fi
    done_iter=$i
    if [ $((i % 50)) -eq 0 ]; then
        printf '%s %s\n' "$i" "$(system_resource_snapshot)" >>"$OUT_DIR/resources.log"
        log_info "iteration $i: divergent=$fail_iter read mismatches=$read_bad"
    fi
    i=$((i + 1))
done
elapsed=$(($(get_monotonic_seconds) - start_s))

appeared="no group or member appeared during the run"
if [ -s "$OUT_DIR/appeared.tsv" ]; then
    n_new_members=$(grep -c . "$OUT_DIR/appeared.tsv" || true)
    n_new_groups=$(awk -F '\t' '$4 == "new-group" { print $2 }' "$OUT_DIR/appeared.tsv" | sort -u | grep -c . || true)
    appeared="$n_new_groups new groups appeared during the run, $n_new_members members bound after the reference were adopted, see $OUT_DIR/appeared.tsv"
fi
if [ "$fail_iter" -eq 0 ]; then
    test_result_record PASS "$done_iter iterations in ${elapsed}s produced the reference state of $nref group members, $appeared"
else
    log_file_with_label DIVERGENT "$OUT_DIR/failed-$first_fail.txt" 40
    test_result_record FAIL "IOMMU group state diverged in $fail_iter of $done_iter iterations, first at iteration $first_fail: $first_fail_desc (remoteproc: $(remoteproc_state_summary)), see $OUT_DIR/failed-$first_fail.diff"
fi

if [ "$READS" -gt 0 ]; then
    if [ "$read_bad" -eq 0 ]; then
        test_result_record PASS "All $((type_reads + resv_reads)) reads of $n_attrs group attributes returned the reference values"
    else
        test_result_record FAIL "$read_bad of $((type_reads + resv_reads)) attribute reads returned changed values, first: $first_read_bad"
    fi
    # Read rate KPI, informational: it moves with the CPU frequency and load.
    # The clock overhead of every batch is already subtracted.
    [ "$type_ns" -gt 0 ] && log_info "KPI: type reads=$type_reads rate=$((type_reads * 1000000 / (type_ns / 1000 + 1)))/s (clock overhead ${clock_ns} ns per batch subtracted)"
    [ "$resv_ns" -gt 0 ] && log_info "KPI: reserved_regions reads=$resv_reads rate=$((resv_reads * 1000000 / (resv_ns / 1000 + 1)))/s (clock overhead ${clock_ns} ns per batch subtracted)"
fi

RES_AFTER=$(system_resource_snapshot)
printf 'end %s\n' "$RES_AFTER" >>"$OUT_DIR/resources.log"
log_info "Resources after: $RES_AFTER"
log_info "Resources (information, not judged): $(system_resource_summary "$RES_BEFORE" "$RES_AFTER")"
if growth=$(system_resource_growth "$RES_BEFORE" "$RES_AFTER" "" "" "" "$MAX_KERNEL_MEM_GROWTH_KB" "$MAX_SUNRECLAIM_GROWTH_KB"); then
    test_result_record PASS "No kernel memory growth over $done_iter iterations: SUnreclaim $(system_resource_field "$RES_BEFORE" sunreclaim_kb) -> $(system_resource_field "$RES_AFTER" sunreclaim_kb) kB (limit +$MAX_SUNRECLAIM_GROWTH_KB), kernel $(system_resource_field "$RES_BEFORE" kernel_kb) -> $(system_resource_field "$RES_AFTER" kernel_kb) kB (limit +$MAX_KERNEL_MEM_GROWTH_KB)"
else
    log_file_with_label resources "$OUT_DIR/resources.log" 20
    test_result_record FAIL "Kernel memory grew over $done_iter iterations: $(printf '%s' "$growth" | tr '\n' ',') see $OUT_DIR/resources.log"
fi

iommu_class_units >"$OUT_DIR/units-after.txt" || true
if cmp -s "$OUT_DIR/units-before.txt" "$OUT_DIR/units-after.txt"; then
    test_result_record PASS "The $(grep -c . "$OUT_DIR/units-after.txt" || true) IOMMU units and their drivers are unchanged after the run"
else
    text_file_diff "$OUT_DIR/units-before.txt" "$OUT_DIR/units-after.txt" >"$OUT_DIR/units.diff" 2>&1
    log_file_with_label UNITS-DIFF "$OUT_DIR/units.diff" 20
    test_result_record FAIL "IOMMU units or their drivers changed during the run, see $OUT_DIR/units.diff"
fi

kernel_log_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$IOMMU_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log"
klog=$?
if [ "$klog" -ne 2 ]; then
    if smmu_kernel_fault_lines "$OUT_DIR/kernel-after/dmesg_snapshot.log" "$OUT_DIR/kernel-before/dmesg_snapshot.log" "$OUT_DIR/kernel-new-errors.log" >"$OUT_DIR/smmu-faults.log"; then
        cat "$OUT_DIR/smmu-faults.log" >>"$OUT_DIR/kernel-new-errors.log"
        klog=0
    fi
fi
case "$klog" in
    0)
        log_file_with_label SMMU-ERR "$OUT_DIR/kernel-new-errors.log" 60
        test_result_record FAIL "New SMMU/IOMMU kernel errors or faults were logged during the stability run, first: $(head -n 1 "$OUT_DIR/kernel-new-errors.log")"
        ;;
    1)
        test_result_record PASS "No new SMMU/IOMMU kernel errors or faults were logged during the stability run"
        ;;
    *)
        test_result_record SKIP "The kernel log is unavailable, new SMMU/IOMMU errors cannot be checked"
        ;;
esac
test_result_finish
