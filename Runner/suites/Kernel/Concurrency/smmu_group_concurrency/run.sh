#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Concurrent readers of the IOMMU group sysfs ABI, started together while
# CPU load and DMA reads through an IOMMU-attached block device run.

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


TESTNAME="smmu_group_concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

WORKERS=0
ROUNDS=20
CPU_LOAD=1
IO_LOAD=1
TIMEOUT=900
IOMMU_LOG_REGEX='.*(arm-smmu|smmu|iommu).*'
# Before the reference is taken, wait up to SETTLE_TIMEOUT seconds for the
# IOMMU group state to stay unchanged over SETTLE_WINDOW seconds with no
# remote processor crashed or deleted, so the reference is not taken while
# groups are still being created or removed. Devices created later are
# adopted.
SETTLE_TIMEOUT=60
SETTLE_WINDOW=3

usage() {
    cat <<EOF2
Usage: $0 [--workers N] [--rounds N] [--cpu-load 0|1] [--io-load 0|1] [--timeout S] [--help]

  --workers   Concurrent reader processes, 0 for two per online CPU
              (at least 4), up to 64 (default $WORKERS).
  --rounds    Full IOMMU group state snapshots per reader, 1 to 1000
              (default $ROUNDS). With --io-load 1 the DMA reader must read
              at least 8 MiB while the readers run, 4 MiB when they take
              less than 1 s, so very few rounds can fail on a slow device.
  --cpu-load  1 keeps one busy loop on every online CPU while the readers
              run (default $CPU_LOAD).
  --io-load   1 reads a block device whose controller is in an IOMMU group
              while the readers run, so the IOMMU maps and unmaps DMA
              buffers during the reads. Read-only (default $IO_LOAD).
  --timeout   Seconds the readers may take before they are stopped and the
              test fails, 10 to 86400 (default $TIMEOUT).

The reference is taken once the group state is unchanged over
${SETTLE_WINDOW}s with no remoteproc crashed or deleted, waiting at
most ${SETTLE_TIMEOUT}s. Members that bind later are logged and adopted into
the reference. A reference member that changes or disappears is a FAIL.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers|--rounds|--cpu-load|--io-load|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --workers) WORKERS=$2 ;;
                --rounds) ROUNDS=$2 ;;
                --cpu-load) CPU_LOAD=$2 ;;
                --io-load) IO_LOAD=$2 ;;
                --timeout) TIMEOUT=$2 ;;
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

if ! is_unsigned_number "$WORKERS" || [ "$WORKERS" -gt 64 ]; then
    test_result_finish FAIL "--workers must be an integer from 0 to 64, got '$WORKERS'"
fi
if ! is_unsigned_number "$ROUNDS" || [ "$ROUNDS" -lt 1 ] || [ "$ROUNDS" -gt 1000 ]; then
    test_result_finish FAIL "--rounds must be an integer from 1 to 1000, got '$ROUNDS'"
fi
case "$CPU_LOAD" in
    0|1) ;;
    *) test_result_finish FAIL "--cpu-load must be 0 or 1, got '$CPU_LOAD'" ;;
esac
case "$IO_LOAD" in
    0|1) ;;
    *) test_result_finish FAIL "--io-load must be 0 or 1, got '$IO_LOAD'" ;;
esac
if ! is_unsigned_number "$TIMEOUT" || [ "$TIMEOUT" -lt 10 ] || [ "$TIMEOUT" -gt 86400 ]; then
    test_result_finish FAIL "--timeout must be an integer from 10 to 86400 seconds, got '$TIMEOUT'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep find readlink sort cut tr wc cmp mkfifo; then
    test_result_finish SKIP "Image-provided utilities for concurrent IOMMU group reads are unavailable (awk grep find readlink sort cut tr wc cmp mkfifo)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence directory under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

READER_PIDS=""

# cleanup
# Stop the readers, the CPU and block read load, and close the start barrier.
cleanup() {
    for pid in $READER_PIDS; do
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    READER_PIDS=""
    cpu_load_stop
    block_read_load_stop
    worker_barrier_close
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Concurrent IOMMU group read validation interrupted"' HUP INT TERM

iommu_dt_provider_nodes >"$OUT_DIR/dt_providers.txt"
case $? in
    0|1) ;;
    *) test_result_finish FAIL "The runtime device tree cannot be searched for #iommu-cells providers" ;;
esac
n_prov=$(grep -c . "$OUT_DIR/dt_providers.txt" || true)

# The reference is taken once two snapshots SETTLE_WINDOW apart agree.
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
        iommu_group_state_compare "$REF.prev" "$REF" >"$OUT_DIR/sequential.cmp"
        if [ "$?" -eq 2 ]; then
            text_file_diff "$REF.prev" "$REF" >"$OUT_DIR/sequential.diff" 2>&1
            iommu_group_change_describe "$REF.devices" <"$OUT_DIR/sequential.cmp" >"$OUT_DIR/sequential.txt"
            log_file_with_label SEQ-DIFF "$OUT_DIR/sequential.txt" 40
            test_result_finish FAIL "Two sequential IOMMU group snapshots ${SETTLE_WINDOW}s apart still removed or changed members after the ${SETTLE_TIMEOUT}s settle wait, first: $(head -n 1 "$OUT_DIR/sequential.txt") (remoteproc: $(remoteproc_state_summary)), see $OUT_DIR/sequential.diff"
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
REF_STATE=$(cat "$REF")
log_info "Reference: $nref group members, $n_prov enabled DT IOMMU providers"

CPUS=$(get_online_cpus | tr '\n' ' ')
NCPU=$(printf '%s\n' "$CPUS" | wc -w | tr -d ' ')
[ "$NCPU" -gt 0 ] || test_result_finish FAIL "Cannot read the online CPU list from /sys/devices/system/cpu/online"
if [ "$WORKERS" -eq 0 ]; then
    WORKERS=$((NCPU * 2))
    [ "$WORKERS" -lt 4 ] && WORKERS=4
    [ "$WORKERS" -gt 64 ] && WORKERS=64
fi

# Block devices whose DMA controller is in an IOMMU group, for the DMA load.
IO_DESC="none"
IO_DEV=""
IO_SYS=""
: >"$OUT_DIR/dma_candidates.txt"
if [ "$IO_LOAD" -eq 1 ]; then
    if ! command -v dd >/dev/null 2>&1; then
        log_warn "dd is not in the image, the readers run without DMA load"
    elif iommu_block_device_candidates >"$OUT_DIR/dma_candidates.txt"; then
        log_file_with_label DMA-CANDIDATES "$OUT_DIR/dma_candidates.txt" 20
    else
        log_warn "No block device of at least 64 MiB has its controller in an IOMMU group, the readers run without DMA load"
    fi
fi

scan_dmesg_errors "$OUT_DIR/kernel-before" "$IOMMU_LOG_REGEX" "" >/dev/null 2>&1 || true

if [ "$CPU_LOAD" -eq 1 ]; then
    # shellcheck disable=SC2086 # One busy loop per listed CPU.
    cpu_load_start $CPUS || test_result_finish FAIL "Could not start the background CPU load"
fi
# The first candidate whose probe read succeeds carries the DMA load.
probe_failed=""
uid=$(id -u 2>/dev/null || echo 0)
while IFS='|' read -r c_dev c_sys c_dma c_group c_drv; do
    [ -n "$c_dev" ] || continue
    # Without root an unreadable disk is a permission limit, not a DMA failure.
    if [ "$uid" != 0 ] && [ ! -r "$c_dev" ]; then
        log_warn "$c_dev is not readable by uid $uid, skipped as DMA load device (run as root)"
        continue
    fi
    if block_read_load_start "$c_dev" "$c_sys" "$OUT_DIR/dma-load.err"; then
        IO_DEV=$c_dev
        IO_SYS=$c_sys
        IO_DESC="$c_dev via $c_dma ($c_drv, IOMMU group $c_group)"
        log_info "DMA load started on $IO_DESC, mode $BLOCK_READ_LOAD_MODE"
        break
    fi
    log_warn "Probe read of $c_dev ($c_drv, IOMMU group $c_group) failed ($(tail -n 1 "$OUT_DIR/dma-load.err" 2>/dev/null || true)), trying the next candidate"
    probe_failed="$probe_failed $c_dev"
done <"$OUT_DIR/dma_candidates.txt"
if [ -z "$IO_DEV" ] && [ -n "$probe_failed" ]; then
    test_result_finish FAIL "Probe reads failed on every DMA load candidate:$probe_failed, see $OUT_DIR/dma_candidates.txt"
fi
log_info "Online CPUs: $CPUS readers: $WORKERS rounds: $ROUNDS CPU load: $CPU_LOAD DMA load: $IO_DESC timeout: ${TIMEOUT}s"
worker_barrier_create "$OUT_DIR/start.fifo" ||
    test_result_finish FAIL "Cannot create the reader start barrier $OUT_DIR/start.fifo"
w=1
while [ "$w" -le "$WORKERS" ]; do
    (
        # Each reader adopts members added after the reference, devices
        # that bound during the run, into its own reference copy.
        rref="$OUT_DIR/reader-$w.ref.tsv"
        cp "$REF" "$rref" || exit 1
        worker_barrier_wait
        t0=$(awk '{ print $1 }' /proc/uptime)
        r=1
        badr=0
        while [ "$r" -le "$ROUNDS" ]; do
            cur=$(iommu_group_state_snapshot)
            if [ "$cur" != "$REF_STATE" ]; then
                printf '%s\n' "$cur" >"$OUT_DIR/reader-$w.cur.tsv"
                iommu_group_state_compare "$rref" "$OUT_DIR/reader-$w.cur.tsv" >"$OUT_DIR/reader-$w.cmp"
                if [ "$?" -le 1 ]; then
                    cat "$OUT_DIR/reader-$w.cmp" >>"$OUT_DIR/reader-$w.appeared"
                    mv -f "$OUT_DIR/reader-$w.cur.tsv" "$rref"
                    REF_STATE=$cur
                else
                    badr=$((badr + 1))
                    if [ "$badr" -eq 1 ]; then
                        cp "$rref" "$OUT_DIR/reader-$w.divergent-ref.tsv"
                        mv -f "$OUT_DIR/reader-$w.cur.tsv" "$OUT_DIR/reader-$w.divergent.tsv"
                        mv -f "$OUT_DIR/reader-$w.cmp" "$OUT_DIR/reader-$w.divergent.cmp"
                    fi
                fi
            fi
            r=$((r + 1))
        done
        t1=$(awk '{ print $1 }' /proc/uptime)
        printf '%s %s\n' "$t0" "$t1" >"$OUT_DIR/reader-$w.time"
        printf '%s %s\n' "$((r - 1))" "$badr" >"$OUT_DIR/reader-$w.result"
    ) 2>"$OUT_DIR/reader-$w.err" &
    READER_PIDS="$READER_PIDS $!"
    w=$((w + 1))
done
# The DMA load window starts after the probe read, as the readers start.
io_before=""
[ -n "$IO_DEV" ] && io_before=$(block_device_read_sectors "$IO_SYS")
io_t0=$(get_monotonic_ms)
worker_barrier_release "$WORKERS"
# shellcheck disable=SC2086 # One word per PID.
wait_pids_bounded "$TIMEOUT" "$OUT_DIR/reader-status.txt" $READER_PIDS
waited=$?
READER_PIDS=""
# Judge the DMA load while it still runs, before it is stopped. The floor
# is 8 MiB, halved for a reader window shorter than 1 s so that a few
# rounds on a fast target do not fail on a slow device.
io_ms=$(($(get_monotonic_ms) - io_t0))
io_floor=8
[ "$io_ms" -lt 1000 ] && io_floor=4
io_rc=0
if [ -n "$IO_DEV" ]; then
    block_read_load_verify "$IO_SYS" "${io_before:-x}" "$io_floor"
    io_rc=$?
fi
cpu_load_stop
block_read_load_stop
worker_barrier_close
if [ "$waited" -ne 0 ]; then
    test_result_record FAIL "Readers were still running after ${TIMEOUT}s and were stopped, see $OUT_DIR/reader-status.txt"
fi
failed_pids=$(awk '$2 != 0' "$OUT_DIR/reader-status.txt" | grep -c . || true)
if [ "$failed_pids" -ne 0 ]; then
    test_result_record FAIL "$failed_pids of $WORKERS readers exited with an error, see $OUT_DIR/reader-*.err"
fi

# Members added after the reference, seen by any reader or by the snapshot
# after the concurrent phase, are devices that bound during the run: they
# are logged once and do not count as divergence.
iommu_group_state_snapshot >"$OUT_DIR/after.tsv"
iommu_group_state_compare "$REF" "$OUT_DIR/after.tsv" >"$OUT_DIR/after.cmp"
after_rc=$?
iommu_group_member_devices >"$OUT_DIR/after-devices.tsv"
cat "$OUT_DIR/ref-devices.tsv" "$OUT_DIR/after-devices.tsv" | sort -u >"$OUT_DIR/devices.tsv"
cat "$OUT_DIR"/reader-*.appeared "$OUT_DIR/after.cmp" 2>/dev/null | awk -F '\t' '$1 == "added" && !seen[$2 FS $3]++' >"$OUT_DIR/appeared.cmp"
appeared="no group or member appeared during the run"
if [ -s "$OUT_DIR/appeared.cmp" ]; then
    iommu_group_change_describe "$OUT_DIR/devices.tsv" <"$OUT_DIR/appeared.cmp" >"$OUT_DIR/appeared.txt"
    while IFS= read -r line; do
        log_info "$line, bound after the reference and adopted into it"
    done <"$OUT_DIR/appeared.txt"
    n_new_members=$(grep -c . "$OUT_DIR/appeared.cmp" || true)
    n_new_groups=$(awk -F '\t' '$4 == "new-group" { print $2 }' "$OUT_DIR/appeared.cmp" | sort -u | grep -c . || true)
    appeared="$n_new_groups new groups appeared during the run, $n_new_members members bound after the reference were adopted"
fi

# Per-reader correctness: every round complete and equal to the reference.
bad_count=0
bad_readers=""
first_div_desc=""
w=1
while [ "$w" -le "$WORKERS" ]; do
    res=""
    [ -r "$OUT_DIR/reader-$w.result" ] && res=$(cat "$OUT_DIR/reader-$w.result")
    done_r=${res% *}
    bad_r=${res#* }
    if [ -z "$res" ] || [ "$done_r" != "$ROUNDS" ]; then
        bad_count=$((bad_count + 1))
        bad_readers="$bad_readers $w(${done_r:-0}/$ROUNDS rounds)"
    elif [ "$bad_r" != 0 ]; then
        bad_count=$((bad_count + 1))
        bad_readers="$bad_readers $w($bad_r divergent rounds)"
        if [ "$bad_count" -eq 1 ]; then
            text_file_diff "$OUT_DIR/reader-$w.divergent-ref.tsv" "$OUT_DIR/reader-$w.divergent.tsv" >"$OUT_DIR/reader-$w.diff" 2>&1
            iommu_group_change_describe "$OUT_DIR/devices.tsv" <"$OUT_DIR/reader-$w.divergent.cmp" >"$OUT_DIR/reader-$w.divergent.txt"
            log_file_with_label "DIVERGENT-$w" "$OUT_DIR/reader-$w.divergent.txt" 40
            first_div_desc=$(grep -v -e ' appeared in new IOMMU group ' -e ' joined IOMMU group ' "$OUT_DIR/reader-$w.divergent.txt" | head -n 1)
        fi
    fi
    w=$((w + 1))
done
if [ "$bad_count" -eq 0 ]; then
    test_result_record PASS "$WORKERS concurrent readers x $ROUNDS rounds saw the reference state of $nref group members (CPU load $CPU_LOAD, DMA load $IO_DESC), $appeared"
else
    test_result_record FAIL "$bad_count of $WORKERS readers saw incomplete or divergent IOMMU group state:$bad_readers${first_div_desc:+, first: $first_div_desc} (remoteproc: $(remoteproc_state_summary), evidence $OUT_DIR/reader-*)"
fi

# The readers must really have overlapped.
window=$(worker_time_window "$OUT_DIR"/reader-*.time) || window=""
if [ -n "$window" ] && [ "${window%% *}" -eq "$WORKERS" ]; then
    # shellcheck disable=SC2086 # Fixed-format numeric fields.
    set -- $window
    last_start=$2 first_end=$3 common=$4 min_run=$5 max_run=$6 spread=$7
    log_info "Reader timing (uptime s): last start $last_start, first end $first_end, common window ${common}s, runtime ${min_run}s to ${max_run}s, start spread ${spread}s"
    if awk -v c="$common" 'BEGIN { exit !(c > 0) }'; then
        test_result_record PASS "All $WORKERS readers ran at the same time for ${common}s: the last started at ${last_start}s, before the first finished at ${first_end}s (uptime)"
    else
        test_result_record FAIL "Readers did not overlap: the last started at ${last_start}s, after the first finished at ${first_end}s, raise --rounds"
    fi
else
    test_result_record FAIL "Not every reader recorded its start and end time in $OUT_DIR/reader-*.time"
fi

# The DMA load must have kept reading from the device while the readers ran.
if [ -n "$IO_DEV" ]; then
    # The reader falls back to buffered reads when dd rejects a direct read.
    io_mode=$BLOCK_READ_LOAD_MODE
    if grep -q 'continuing buffered$' "$OUT_DIR/dma-load.err" 2>/dev/null; then
        io_mode="direct, then buffered after dd rejected a direct read"
    fi
    io_err=$(grep -v 'continuing buffered$' "$OUT_DIR/dma-load.err" 2>/dev/null | tail -n 2 | tr '\n' ' ')
    case "$io_rc" in
        0) test_result_record PASS "DMA load read $BLOCK_READ_LOAD_READ_MIB MiB from $IO_DESC in ${io_ms} ms while the readers ran ($((BLOCK_READ_LOAD_READ_MIB * 1000 / (io_ms + 1))) MiB/s, mode $io_mode)" ;;
        1) test_result_record FAIL "The DMA load reader on $IO_DEV had exited before the readers finished (it read ${BLOCK_READ_LOAD_READ_MIB:-?} MiB, mode $io_mode): a buffered dd read failed${io_err:+: $io_err}" ;;
        2) test_result_record FAIL "The DMA load read only ${BLOCK_READ_LOAD_READ_MIB} MiB from $IO_DEV in ${io_ms} ms while the readers ran, below the ${io_floor} MiB floor" ;;
        *) test_result_record FAIL "The read counter of $IO_SYS/stat is unreadable, the DMA load cannot be confirmed" ;;
    esac
fi

# The reference members are unchanged after the concurrent phase.
case "$after_rc" in
    0) test_result_record PASS "IOMMU group state is unchanged after the concurrent phase" ;;
    1) test_result_record PASS "The $nref reference group members are unchanged after the concurrent phase, $(grep -c . "$OUT_DIR/after.cmp" || true) members bound during it" ;;
    2)
        text_file_diff "$REF" "$OUT_DIR/after.tsv" >"$OUT_DIR/after.diff" 2>&1
        iommu_group_change_describe "$OUT_DIR/devices.tsv" <"$OUT_DIR/after.cmp" >"$OUT_DIR/after.txt"
        log_file_with_label AFTER-DIFF "$OUT_DIR/after.txt" 40
        test_result_record FAIL "IOMMU group state changed after the concurrent phase, first: $(grep -v -e ' appeared in new IOMMU group ' -e ' joined IOMMU group ' "$OUT_DIR/after.txt" | head -n 1) (remoteproc: $(remoteproc_state_summary)), see $OUT_DIR/after.diff"
        ;;
    *) test_result_record FAIL "Cannot compare the IOMMU group state after the concurrent phase with $REF" ;;
esac

# Kernel log: only errors and SMMU faults logged during this run are judged.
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
        test_result_record FAIL "New SMMU/IOMMU kernel errors or faults were logged during the concurrent reads, first: $(head -n 1 "$OUT_DIR/kernel-new-errors.log")"
        ;;
    1)
        test_result_record PASS "No new SMMU/IOMMU kernel errors or faults were logged during the concurrent reads"
        ;;
    *)
        test_result_record SKIP "The kernel log is unavailable, new SMMU/IOMMU errors cannot be checked"
        ;;
esac
test_result_finish
