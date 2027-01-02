#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate concurrent reads of the Qualcomm socinfo interface: many readers,
# started together while every online CPU is busy, read every soc device
# attribute and every debugfs qcom_socinfo entry, and each reader must see
# the same values as the reference snapshot, with no new kernel errors.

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

TESTNAME="SoCinfo_Concurrent_Read_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

READERS=0
LOOPS=25
CPU_LOAD=1
SOCINFO_LOG_REGEX='socinfo|qcom-socinfo|qcom_smem|smem'
SOCINFO_FAULT_REGEX='socinfo|qcom_smem|smem|soc_device_'

usage() {
    cat <<EOF
Usage: $0 [--readers N] [--loops N] [--cpu-load 0|1] [--help]

  --readers   Concurrent reader processes, 0 for two per online CPU
              (at least 4), up to 64 (default $READERS).
  --loops     Full attribute snapshots per reader, 1 to 1000 (default $LOOPS).
  --cpu-load  1 keeps one busy loop on every online CPU while the readers
              run (default $CPU_LOAD).
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --readers|--loops|--cpu-load)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --readers) READERS=$2 ;;
                    --loops) LOOPS=$2 ;;
                    --cpu-load) CPU_LOAD=$2 ;;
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

if ! is_unsigned_number "$READERS" || [ "$READERS" -gt 64 ]; then
    test_result_finish FAIL "--readers must be an integer from 0 to 64, got '$READERS'"
fi
if ! is_unsigned_number "$LOOPS" || [ "$LOOPS" -lt 1 ] || [ "$LOOPS" -gt 1000 ]; then
    test_result_finish FAIL "--loops must be an integer from 1 to 1000, got '$LOOPS'"
fi
case "$CPU_LOAD" in
    0|1) ;;
    *) test_result_finish FAIL "--cpu-load must be 0 or 1, got '$CPU_LOAD'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat cut head readlink sort wc mkfifo; then
    test_result_finish SKIP "Image-provided utilities for concurrent socinfo reads are unavailable (awk grep sed tr cat cut head readlink sort wc mkfifo)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

READER_PIDS=""

# cleanup
# Stop readers and CPU load, close the start barrier, and unload the socinfo
# module only when this test loaded it.
cleanup() {
    for pid in $READER_PIDS; do
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    READER_PIDS=""
    cpu_load_stop
    worker_barrier_close
    if [ "${SOCINFO_MODULE_LOADED:-0}" -eq 1 ]; then
        SOCINFO_MODULE_LOADED=0
        modprobe -r socinfo >/dev/null 2>&1 || log_warn "The socinfo module loaded by this test could not be unloaded"
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Concurrent socinfo read validation interrupted"' HUP INT TERM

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
log_info "socinfo soc device: $SOC_DIR, debugfs: ${SOCDBG:-none}"

LIST="$OUT_DIR/attributes.list"
socinfo_attribute_files "$SOC_DIR" "$SOCDBG" >"$LIST"
N_ATTR=$(grep -c . "$LIST" || true)
[ "$N_ATTR" -gt 0 ] || test_result_finish FAIL "No readable attribute under $SOC_DIR"
n_soc=$(grep -c "^$SOC_DIR/" "$LIST" || true)
log_info "Attributes: $N_ATTR ($n_soc soc device, $((N_ATTR - n_soc)) debugfs)"

# Two sequential reference snapshots must agree before any concurrency.
REF="$OUT_DIR/reference.snapshot"
socinfo_attribute_snapshot "$LIST" "$SOC_DIR" >"$REF"
{
    printf '#sample sequential\n'
    socinfo_attribute_snapshot "$LIST" "$SOC_DIR"
} >"$OUT_DIR/sequential.snapshot"
unreadable=$(grep -F '<read-error>' "$REF" | cut -f1 | tr '\n' ' ')
if [ -n "$unreadable" ]; then
    test_result_finish FAIL "socinfo attributes cannot be read sequentially before the concurrent phase: $unreadable"
fi
seq_bad=$(socinfo_snapshot_mismatches "$REF" "$OUT_DIR/sequential.snapshot" "$SOCDBG" | grep -c '^\(fixed\|missing\)' || true)
if [ "$seq_bad" -ne 0 ]; then
    test_result_finish FAIL "Two sequential socinfo snapshots differ in $seq_bad attributes before the concurrent phase, see $OUT_DIR/sequential.snapshot"
fi
# Only the seq_file debugfs entries read SMEM on every read, the other values
# are copies qcom_socinfo_probe() took.
LIVE=$(socinfo_live_smem_entries "$LIST" "$SOCDBG")
log_info "Entries read from SMEM on every read: ${LIVE:-none}. The other values are probe-time copies, SoCinfo_Driver_Rebind_Validation covers the probe path"
log_info "Reference identity: soc_id=$(cat "$SOC_DIR/soc_id" 2>/dev/null) revision=$(cat "$SOC_DIR/revision" 2>/dev/null) machine=$(cat "$SOC_DIR/machine" 2>/dev/null)"

CPUS=$(get_online_cpus | tr '\n' ' ')
NCPU=$(printf '%s\n' "$CPUS" | wc -w | tr -d ' ')
[ "$NCPU" -gt 0 ] || test_result_finish FAIL "Cannot read the online CPU list from /sys/devices/system/cpu/online"
if [ "$READERS" -eq 0 ]; then
    READERS=$((NCPU * 2))
    [ "$READERS" -lt 4 ] && READERS=4
    [ "$READERS" -gt 64 ] && READERS=64
fi
log_info "Online CPUs: $CPUS readers: $READERS snapshots per reader: $LOOPS CPU load: $CPU_LOAD"

scan_dmesg_errors "$OUT_DIR/kernel-before" "$SOCINFO_LOG_REGEX" "" "$SOCINFO_FAULT_REGEX" >/dev/null 2>&1 || true

if [ "$CPU_LOAD" -eq 1 ]; then
    # shellcheck disable=SC2086 # One busy loop per listed CPU.
    cpu_load_start $CPUS || test_result_finish FAIL "Could not start the background CPU load"
fi
worker_barrier_create "$OUT_DIR/start.fifo" ||
    test_result_finish FAIL "Cannot create the reader start barrier $OUT_DIR/start.fifo"
r=0
while [ "$r" -lt "$READERS" ]; do
    (
        worker_barrier_wait
        t0=$(awk '{ print $1 }' /proc/uptime)
        n=1
        while [ "$n" -le "$LOOPS" ]; do
            printf '#sample %s-%s\n' "$r" "$n"
            socinfo_attribute_snapshot "$LIST" "$SOC_DIR"
            n=$((n + 1))
        done >"$OUT_DIR/reader-$r.snapshot"
        t1=$(awk '{ print $1 }' /proc/uptime)
        printf '%s %s\n' "$t0" "$t1" >"$OUT_DIR/reader-$r.time"
    ) 2>"$OUT_DIR/reader-$r.err" &
    READER_PIDS="$READER_PIDS $!"
    r=$((r + 1))
done
worker_barrier_release "$READERS"
failed_pids=0
for pid in $READER_PIDS; do
    wait "$pid" || failed_pids=$((failed_pids + 1))
done
READER_PIDS=""
cpu_load_stop
worker_barrier_close
if [ "$failed_pids" -ne 0 ]; then
    test_result_record FAIL "$failed_pids of $READERS readers exited with an error, see $OUT_DIR/reader-*.err"
fi

# Per-reader correctness: every snapshot complete and equal to the reference.
bad_readers=""
bad_count=0
image_changes=0
r=0
while [ "$r" -lt "$READERS" ]; do
    if [ ! -s "$OUT_DIR/reader-$r.snapshot" ] || [ ! -s "$OUT_DIR/reader-$r.time" ]; then
        bad_count=$((bad_count + 1))
        [ "$bad_count" -le 3 ] && bad_readers="$bad_readers $r(no output)"
        r=$((r + 1))
        continue
    fi
    socinfo_snapshot_mismatches "$REF" "$OUT_DIR/reader-$r.snapshot" "$SOCDBG" >"$OUT_DIR/reader-$r.mismatch"
    got=$(awk -F '\t' '$1 == "samples" { print $2 }' "$OUT_DIR/reader-$r.mismatch")
    nbad=$(grep -c '^\(fixed\|missing\)' "$OUT_DIR/reader-$r.mismatch" || true)
    nimg=$(grep -c '^image' "$OUT_DIR/reader-$r.mismatch" || true)
    image_changes=$((image_changes + nimg))
    if [ "${got:-0}" -ne "$LOOPS" ]; then
        bad_count=$((bad_count + 1))
        [ "$bad_count" -le 3 ] && bad_readers="$bad_readers $r(${got:-0}/$LOOPS snapshots)"
    elif [ "$nbad" -ne 0 ]; then
        bad_count=$((bad_count + 1))
        first=$(grep '^\(fixed\|missing\)' "$OUT_DIR/reader-$r.mismatch" | head -n 1 | tr '\t' ' ')
        [ "$bad_count" -le 3 ] && bad_readers="$bad_readers reader $r ($nbad differences, first: $first)"
    fi
    r=$((r + 1))
done
if [ "$bad_count" -eq 0 ]; then
    test_result_record PASS "$READERS concurrent readers each read all $N_ATTR socinfo attributes $LOOPS times and saw the reference values (read-path consistency, live SMEM entries: ${LIVE:-none}, the others are probe-time copies)"
else
    test_result_record FAIL "$bad_count of $READERS concurrent readers saw incomplete or changed socinfo values, first:$bad_readers (evidence $OUT_DIR/reader-*.mismatch)"
fi
if [ "$image_changes" -gt 0 ]; then
    log_warn "$image_changes image version entries changed during the run. The remote images write SMEM_IMAGE_VERSION_TABLE themselves, so this is reported but not judged"
fi

# The readers must really have overlapped.
window=$(worker_time_window "$OUT_DIR"/reader-*.time) || window=""
if [ -n "$window" ] && [ "${window%% *}" -eq "$READERS" ]; then
    # shellcheck disable=SC2086 # Fixed-format numeric fields.
    set -- $window
    last_start=$2 first_end=$3 common=$4 min_run=$5 max_run=$6 spread=$7
    log_info "Reader timing (uptime s): last start $last_start, first end $first_end, common window ${common}s, runtime ${min_run}s to ${max_run}s, start spread ${spread}s"
    if awk -v c="$common" 'BEGIN { exit !(c > 0) }'; then
        test_result_record PASS "All $READERS readers ran at the same time for ${common}s: the last started at ${last_start}s, before the first finished at ${first_end}s (uptime)"
    else
        test_result_record FAIL "Readers did not overlap: the last started at ${last_start}s, after the first finished at ${first_end}s, raise --loops"
    fi
else
    test_result_record FAIL "Not every reader recorded its start and end time in $OUT_DIR/reader-*.time"
fi

# The driver stays bound and the values unchanged after the concurrent phase.
{
    printf '#sample after\n'
    socinfo_attribute_snapshot "$LIST" "$SOC_DIR"
} >"$OUT_DIR/after.snapshot"
after_bad=$(socinfo_snapshot_mismatches "$REF" "$OUT_DIR/after.snapshot" "$SOCDBG" | grep -c '^\(fixed\|missing\)' || true)
drv=$(platform_device_driver_name "$SOCINFO_PLATFORM_DEVICE" 2>/dev/null || printf 'none\n')
if [ "$drv" = qcom-socinfo ] && [ "$after_bad" -eq 0 ]; then
    test_result_record PASS "qcom-socinfo is still bound and its values are unchanged after the concurrent phase"
else
    test_result_record FAIL "After the concurrent phase qcom-socinfo is bound to '$drv' and $after_bad attributes differ from the reference"
fi

kernel_log_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$SOCINFO_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "$SOCINFO_FAULT_REGEX"
case $? in
    0)
        log_file_with_label "kernel" "$OUT_DIR/kernel-new-errors.log" 20
        test_result_record FAIL "New kernel errors were logged during the concurrent socinfo reads, see $OUT_DIR/kernel-new-errors.log"
        ;;
    1)
        test_result_record PASS "No new socinfo or smem errors and no kernel faults in socinfo or smem code were logged"
        ;;
    *)
        test_result_record SKIP "The kernel log is unavailable, new kernel errors cannot be checked"
        ;;
esac

test_result_finish
