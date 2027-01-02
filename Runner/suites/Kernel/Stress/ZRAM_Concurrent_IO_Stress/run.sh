#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stress zram with concurrent writers and readers: several test-owned zram
# devices, each with a different compression algorithm, are written and
# verified in parallel by multiple workers, optionally across suspend/resume.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_zram.sh"

TESTNAME="ZRAM_Concurrent_IO_Stress"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DEVICES=4
WORKERS=2
ITERATIONS=10
DURATION=180
DURATION_SET=0
SIZE_MB=16
SUSPEND_CYCLES=0
SUSPEND_SECONDS=5
TIMEOUT=1800
REQUIRED=0

usage() {
    cat <<EOF
Usage: $0 [options]

  --devices N          Test-owned zram devices, 1 to 16 (default $DEVICES)
  --workers N          Concurrent workers per device, 1 to 16 (default $WORKERS)
  --iterations N       Minimum write and verify passes per worker, 1 to 10000 (default $ITERATIONS)
  --duration N         Keep every worker writing and verifying for at least N
                       seconds, 0 to stop after --iterations (default $DURATION)
  --size-mb N          Size of each device in MiB, 4 to 1024 (default $SIZE_MB)
  --suspend-cycles N   Suspend to RAM N times while the workers run (default $SUSPEND_CYCLES)
  --suspend-seconds N  RTC wake delay of each suspend, 2 to 300 (default $SUSPEND_SECONDS)
  --timeout N          Overall worker deadline in seconds (default $TIMEOUT)
  --required 0|1       1 reports FAIL instead of SKIP when zram is unavailable (default $REQUIRED)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --devices|--workers|--iterations|--duration|--size-mb|--suspend-cycles|--suspend-seconds|--timeout|--required)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$2" in
                ''|*[!0-9]*) test_result_finish FAIL "$1 must be a non-negative integer, got '$2'" ;;
            esac
            case "$1" in
                --devices) DEVICES=$2 ;;
                --workers) WORKERS=$2 ;;
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2; DURATION_SET=1 ;;
                --size-mb) SIZE_MB=$2 ;;
                --suspend-cycles) SUSPEND_CYCLES=$2 ;;
                --suspend-seconds) SUSPEND_SECONDS=$2 ;;
                --timeout) TIMEOUT=$2 ;;
                --required) REQUIRED=$2 ;;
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

# check_range <name> <value> <min> <max>
check_range() {
    if [ "$2" -lt "$3" ] || [ "$2" -gt "$4" ]; then
        test_result_finish FAIL "$1 must be from $3 to $4, got $2"
    fi
}
check_range --devices "$DEVICES" 1 16
check_range --workers "$WORKERS" 1 16
check_range --iterations "$ITERATIONS" 1 10000
check_range --duration "$DURATION" 0 86400
check_range --size-mb "$SIZE_MB" 4 1024
check_range --suspend-cycles "$SUSPEND_CYCLES" 0 100
check_range --suspend-seconds "$SUSPEND_SECONDS" 2 300
check_range --timeout "$TIMEOUT" 10 86400
check_range --required "$REQUIRED" 0 1
if [ "$DURATION" -ge "$TIMEOUT" ]; then
    if [ "$DURATION_SET" -eq 1 ]; then
        test_result_finish FAIL "--duration $DURATION must be shorter than --timeout $TIMEOUT"
    fi
    # Keep a short --timeout of an older invocation working: leave 60 s for
    # the passes still running when the default duration ends.
    clamped=$((TIMEOUT - 60))
    [ "$clamped" -ge 0 ] || clamped=0
    log_info "--duration was not given and its default $DURATION s is not below --timeout $TIMEOUT s, using --duration $clamped"
    DURATION=$clamped
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr dd head wc cat sync sleep kill; then
    test_result_finish SKIP "Image-provided utilities for zram stress are unavailable (awk sed tr dd head wc cat sync sleep kill)"
fi
DIGEST=$(zram_digest_tool) ||
    test_result_finish SKIP "No digest tool is available (sha256sum, md5sum or cksum) to verify zram data"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

PAGE_SIZE=$(kernel_page_size) ||
    test_result_finish FAIL "Cannot determine the kernel page size from getconf or /proc/self/smaps"
DEV_PAGES=$((SIZE_MB * 1048576 / PAGE_SIZE))
REGION_PAGES=$((DEV_PAGES / WORKERS))
[ "$REGION_PAGES" -ge 4 ] ||
    test_result_finish FAIL "--size-mb $SIZE_MB is too small for $WORKERS workers of at least 4 pages each"
avail_kb=$(meminfo_kb MemAvailable) ||
    test_result_finish FAIL "Cannot read MemAvailable from /proc/meminfo"
need_kb=$((DEVICES * SIZE_MB * 2 * 1024))
if [ "$avail_kb" -lt "$need_kb" ]; then
    test_result_finish SKIP "MemAvailable is ${avail_kb} kB, $need_kb kB is needed for $DEVICES devices of $SIZE_MB MiB, lower --devices or --size-mb"
fi
# Every worker keeps datasets A and B, together twice the device size.
free_kb=$(dir_free_kb "$OUT_DIR") ||
    test_result_finish FAIL "Cannot read the free space of $OUT_DIR with df"
need_disk_kb=$((DEVICES * SIZE_MB * 2 * 1024))
log_info "MemAvailable ${avail_kb} kB (need $need_kb kB), free space under $OUT_DIR ${free_kb} kB (need $need_disk_kb kB)"
if [ "$free_kb" -lt "$need_disk_kb" ]; then
    test_result_finish SKIP "Free space under $OUT_DIR is ${free_kb} kB, $need_disk_kb kB is needed for the A/B datasets of $DEVICES devices of $SIZE_MB MiB, free space under CWD or lower --devices or --size-mb"
fi

if [ "$SUSPEND_CYCLES" -gt 0 ]; then
    if ! command -v rtcwake >/dev/null 2>&1; then
        test_result_finish FAIL "--suspend-cycles $SUSPEND_CYCLES needs rtcwake, which the image does not provide"
    fi
    case " $(cat /sys/power/state 2>/dev/null) " in
        *" mem "*) ;;
        *) test_result_finish FAIL "--suspend-cycles $SUSPEND_CYCLES needs suspend to RAM, /sys/power/state offers '$(cat /sys/power/state 2>/dev/null)'" ;;
    esac
    [ -r /sys/power/suspend_stats/success ] ||
        test_result_finish FAIL "--suspend-cycles needs /sys/power/suspend_stats to confirm each resume"
fi

WORKER_PIDS=""
SUSPEND_PID=""

# stop_workers
# Stop background workers and the suspend loop owned by this test.
stop_workers() {
    for sw_pid in $WORKER_PIDS $SUSPEND_PID; do
        kill "$sw_pid" 2>/dev/null || true
    done
    for sw_pid in $WORKER_PIDS $SUSPEND_PID; do
        wait "$sw_pid" 2>/dev/null || true
    done
    WORKER_PIDS=""
    SUSPEND_PID=""
}

# cleanup
# Stop owned workers and release every test-owned zram device.
cleanup() {
    rm -f "${SUSPEND_FLAG:-/nonexistent}"
    stop_workers
    rm -f "${OUT_DIR:-/nonexistent}"/zram*-w*.bin
    if ! zram_release_owned; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "zram stress interrupted"' HUP INT TERM

zram_prepare_control
case $? in
    0) ;;
    2)
        if [ "$REQUIRED" -eq 1 ]; then
            test_result_finish FAIL "$ZRAM_REASON"
        fi
        test_result_finish SKIP "$ZRAM_REASON"
        ;;
    *)
        test_result_finish FAIL "$ZRAM_REASON"
        ;;
esac

LOG_MARK=$(kernel_log_mark || printf '0\n')
ZIDS=""
ALGS=""
d=0
while [ "$d" -lt "$DEVICES" ]; do
    zram_hot_add || test_result_finish FAIL "hot_add failed after creating $d of $DEVICES zram devices"
    ZIDS="$ZIDS $ZRAM_NEW_ID"
    d=$((d + 1))
done
first_id=${ZIDS# }
first_id=${first_id%% *}
OFFERED=$(zram_algorithms "$first_id" | tr '\n' ' ')
[ -n "$OFFERED" ] || test_result_finish FAIL "zram$first_id comp_algorithm lists no compression algorithm"
# shellcheck disable=SC2086 # Split the algorithm list into positional parameters.
set -- $OFFERED
alg_count=$#
d=0
for zid in $ZIDS; do
    # Rotate through the offered algorithms so they run concurrently.
    idx=$((d % alg_count + 1))
    alg=$(printf '%s\n' "$OFFERED" | awk -v i="$idx" '{ print $i }')
    zram_init "$zid" "$alg" $((DEV_PAGES * PAGE_SIZE)) || test_result_finish FAIL "$ZRAM_REASON"
    ALGS="$ALGS zram$zid=$alg"
    d=$((d + 1))
done
log_info "Devices:$ALGS, $WORKERS workers each, $REGION_PAGES pages of $PAGE_SIZE bytes per worker, at least $ITERATIONS passes and $DURATION seconds"

# Direct I/O keeps every verification read on the zram driver. Without it the
# page cache is flushed before each read.
IOFLAG_W=""
IOFLAG_R=""
if dd if=/dev/zero of="/dev/zram$first_id" bs="$PAGE_SIZE" count=1 oflag=direct 2>/dev/null &&
   dd if="/dev/zram$first_id" of=/dev/null bs="$PAGE_SIZE" count=1 iflag=direct 2>/dev/null; then
    IOFLAG_W="oflag=direct"
    IOFLAG_R="iflag=direct"
    log_info "Workers use direct I/O"
else
    log_info "dd lacks direct I/O, workers flush the device cache before each verification read"
fi

# zram_worker <device> <first-page> <pages> <dataset-a> <digest-a> <dataset-b> <digest-b> <status-file>
# Write a region and read it back on every pass, alternating datasets A and
# B, so each pass overwrites the slots with different data and a dropped or
# stale rewrite reads back the previous pass. Runs at least ITERATIONS
# passes, until END_TIME, and while the suspend loop still runs
# (SUSPEND_FLAG exists), so I/O spans every suspend cycle. Writes PASS with
# the pass count, or a FAIL reason, to the status file.
zram_worker() {
    zw_i=1
    while [ "$zw_i" -le "$ITERATIONS" ] || [ -e "$SUSPEND_FLAG" ] || [ "$(date +%s)" -lt "$END_TIME" ]; do
        if [ $((zw_i % 2)) -eq 1 ]; then
            zw_ds=$4
            zw_ref=$5
            zw_prev=$7
            zw_set=A
        else
            zw_ds=$6
            zw_ref=$7
            zw_prev=$5
            zw_set=B
        fi
        # shellcheck disable=SC2086 # Optional dd flag is intentionally split.
        if ! dd if="$zw_ds" of="$1" bs="$PAGE_SIZE" seek="$2" count="$3" conv=fsync $IOFLAG_W 2>"$8.dd"; then
            printf 'FAIL %s pages %s+%s pass %s: write of dataset %s failed: %s\n' "$1" "$2" "$3" "$zw_i" "$zw_set" "$(tail -n 1 "$8.dd")" >"$8"
            return 1
        fi
        [ -n "$IOFLAG_R" ] || zram_drop_device_cache "$1" || true
        # shellcheck disable=SC2086 # Optional dd flag is intentionally split.
        zw_got=$(dd if="$1" bs="$PAGE_SIZE" skip="$2" count="$3" $IOFLAG_R 2>"$8.dd" | "$DIGEST" | awk '{ print $1 }')
        if [ "$zw_got" != "$zw_ref" ]; then
            zw_note=""
            [ "$zw_i" -gt 1 ] && [ "$zw_got" = "$zw_prev" ] &&
                zw_note=", which is the dataset of the previous pass, the rewrite was lost"
            printf 'FAIL %s pages %s+%s pass %s: read-back of dataset %s is %s, expected %s%s\n' "$1" "$2" "$3" "$zw_i" "$zw_set" "$zw_got" "$zw_ref" "$zw_note" >"$8"
            return 1
        fi
        zw_i=$((zw_i + 1))
    done
    printf 'PASS %s pages %s+%s %s passes\n' "$1" "$2" "$3" $((zw_i - 1)) >"$8"
}

# Each worker writes its own tagged datasets, so data landing in another
# worker's region or device is detected, and alternates two of them, so every
# pass is a fresh write.
STATUS_FILES=""
SUSPEND_FLAG="$OUT_DIR/suspend-active"
rm -f "$SUSPEND_FLAG"
[ "$SUSPEND_CYCLES" -gt 0 ] && : >"$SUSPEND_FLAG"
for zid in $ZIDS; do
    w=0
    while [ "$w" -lt "$WORKERS" ]; do
        for set in a b; do
            zram_write_dataset "$OUT_DIR/zram$zid-w$w-$set.bin" "$PAGE_SIZE" $((REGION_PAGES / 2)) $((REGION_PAGES / 4)) \
                $((REGION_PAGES - REGION_PAGES / 2 - REGION_PAGES / 4)) "zram$zid-w$w-$set" ||
                test_result_finish FAIL "Cannot write the dataset $OUT_DIR/zram$zid-w$w-$set.bin"
        done
        w=$((w + 1))
    done
done
STRESS_START=$(date +%s)
END_TIME=$((STRESS_START + DURATION))
for zid in $ZIDS; do
    w=0
    while [ "$w" -lt "$WORKERS" ]; do
        ref_a=$("$DIGEST" <"$OUT_DIR/zram$zid-w$w-a.bin" | awk '{ print $1 }')
        ref_b=$("$DIGEST" <"$OUT_DIR/zram$zid-w$w-b.bin" | awk '{ print $1 }')
        [ "$ref_a" != "$ref_b" ] ||
            test_result_finish FAIL "Datasets A and B of zram$zid worker $w are identical ($ref_a), a lost rewrite could not be detected"
        st="$OUT_DIR/zram$zid-w$w.status"
        zram_worker "/dev/zram$zid" $((w * REGION_PAGES)) "$REGION_PAGES" \
            "$OUT_DIR/zram$zid-w$w-a.bin" "$ref_a" "$OUT_DIR/zram$zid-w$w-b.bin" "$ref_b" "$st" &
        WORKER_PIDS="$WORKER_PIDS $!"
        STATUS_FILES="$STATUS_FILES $st"
        w=$((w + 1))
    done
done

SUSPEND_LOG="$OUT_DIR/suspend.log"
if [ "$SUSPEND_CYCLES" -gt 0 ]; then
    ok_before=$(cat /sys/power/suspend_stats/success)
    fail_before=$(cat /sys/power/suspend_stats/fail 2>/dev/null || printf '0\n')
    # Each resume records how many workers were still running, so the result
    # shows whether suspend actually interrupted zram I/O.
    (
        c=1
        while [ "$c" -le "$SUSPEND_CYCLES" ]; do
            sleep 2
            printf 'cycle %s\n' "$c"
            rtcwake -m mem -s "$SUSPEND_SECONDS" 2>&1 || printf 'rtcwake failed in cycle %s\n' "$c"
            sp_pending=0
            for sp_st in $STATUS_FILES; do
                [ -s "$sp_st" ] || sp_pending=$((sp_pending + 1))
            done
            printf 'resumed cycle %s with %s workers running\n' "$c" "$sp_pending"
            c=$((c + 1))
        done
        rm -f "$SUSPEND_FLAG"
    ) >"$SUSPEND_LOG" 2>&1 &
    SUSPEND_PID=$!
fi

TIMED_OUT=0
deadline=$(($(date +%s) + TIMEOUT))
while :; do
    pending=0
    for st in $STATUS_FILES; do
        [ -s "$st" ] || pending=$((pending + 1))
    done
    [ "$pending" -eq 0 ] && break
    if [ "$(date +%s)" -ge "$deadline" ]; then
        rm -f "$SUSPEND_FLAG"
        stop_workers
        TIMED_OUT=1
        test_result_record FAIL "$pending zram workers did not finish within $TIMEOUT seconds"
        break
    fi
    sleep 2
done
for pid in $WORKER_PIDS; do
    wait "$pid" 2>/dev/null || true
done
WORKER_PIDS=""
if [ -n "$SUSPEND_PID" ]; then
    # Bound the suspend loop: every cycle may take its sleep, the rtcwake
    # interval and up to 60 seconds of suspend and resume.
    sp_deadline=$(($(date +%s) + SUSPEND_CYCLES * (SUSPEND_SECONDS + 62)))
    while kill -0 "$SUSPEND_PID" 2>/dev/null && [ "$(date +%s)" -lt "$sp_deadline" ]; do
        sleep 2
    done
    if kill -0 "$SUSPEND_PID" 2>/dev/null; then
        test_result_record FAIL "The suspend loop did not finish $SUSPEND_CYCLES cycles in time, see $SUSPEND_LOG"
        kill "$SUSPEND_PID" 2>/dev/null || true
    fi
    rm -f "$SUSPEND_FLAG"
    wait "$SUSPEND_PID" 2>/dev/null || true
    SUSPEND_PID=""
    overlapped=$(awk '/^resumed cycle/ && $5 > 0 { n++ } END { print n + 0 }' "$SUSPEND_LOG" 2>/dev/null)
    ok_after=$(cat /sys/power/suspend_stats/success)
    fail_after=$(cat /sys/power/suspend_stats/fail 2>/dev/null || printf '0\n')
    resumed=$((ok_after - ok_before))
    if [ "$resumed" -lt "$SUSPEND_CYCLES" ] || [ "$fail_after" -ne "$fail_before" ]; then
        test_result_record FAIL "Only $resumed of $SUSPEND_CYCLES suspend cycles succeeded during zram I/O (suspend failures $fail_before -> $fail_after), see $SUSPEND_LOG"
    elif [ "$overlapped" -lt "$SUSPEND_CYCLES" ]; then
        test_result_record FAIL "Only $overlapped of $SUSPEND_CYCLES resumes happened while zram workers were still running, see $SUSPEND_LOG"
    else
        test_result_record PASS "$resumed suspend/resume cycles completed while zram I/O was running"
    fi
fi

STRESS_SECONDS=$(($(date +%s) - STRESS_START))
worker_fail=0
total_passes=0
for st in $STATUS_FILES; do
    [ -s "$st" ] || continue
    line=$(head -n 1 "$st")
    case "$line" in
        PASS*)
            log_info "$line"
            total_passes=$((total_passes + $(awk 'NR == 1 { print $(NF - 1) }' "$st")))
            ;;
        *)
            test_result_record FAIL "$line"
            worker_fail=$((worker_fail + 1))
            ;;
    esac
done

# Every pass writes and reads its whole region through zram, so the block
# layer counters must cover the passes the workers of each device reported.
for zid in $ZIDS; do
    zram_log_stats "$zid" "after stress"
    f_rd=$(zram_io_stat_field "$zid" failed_reads || printf 'unreadable\n')
    f_wr=$(zram_io_stat_field "$zid" failed_writes || printf 'unreadable\n')
    if [ "$f_rd" != "0" ] || [ "$f_wr" != "0" ]; then
        test_result_record FAIL "zram$zid io_stat reports failed_reads=$f_rd failed_writes=$f_wr"
    fi
    dev_passes=0
    for st in "$OUT_DIR/zram$zid"-w*.status; do
        [ -s "$st" ] || continue
        case "$(head -n 1 "$st")" in
            PASS*) dev_passes=$((dev_passes + $(awk 'NR == 1 { print $(NF - 1) }' "$st"))) ;;
        esac
    done
    expected_sectors=$((dev_passes * REGION_PAGES * PAGE_SIZE / 512))
    rd=$(zram_block_sectors "$zid" read || printf '0\n')
    wr=$(zram_block_sectors "$zid" write || printf '0\n')
    log_info "zram$zid: $dev_passes passes, block stat read=$rd write=$wr sectors, at least $expected_sectors expected for each"
    if [ "$worker_fail" -eq 0 ] && [ "$TIMED_OUT" -eq 0 ]; then
        if [ "$rd" -lt "$expected_sectors" ]; then
            test_result_record FAIL "zram$zid served $rd read sectors, expected at least $expected_sectors for $dev_passes passes, verification reads did not reach zram"
        fi
        if [ "$wr" -lt "$expected_sectors" ]; then
            test_result_record FAIL "zram$zid received $wr write sectors, expected at least $expected_sectors for $dev_passes passes, the rewrites did not reach zram"
        fi
    fi
done
if [ "$worker_fail" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "$((DEVICES * WORKERS)) concurrent workers verified $total_passes alternating A/B write/read passes in $STRESS_SECONDS s on$ALGS"
fi

if ! zram_release_owned; then
    test_result_record FAIL "Test-owned zram devices could not be reset and removed"
fi
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if zram_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-other-faults.log"; then
        log_file_with_label_escaped KERNEL-FAULT "$OUT_DIR/kernel-faults.log" 20
        test_result_record FAIL "Kernel logged zram, block or fault messages during the stress, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
    if [ -s "$OUT_DIR/kernel-other-faults.log" ]; then
        log_warn "The kernel logged $(wc -l <"$OUT_DIR/kernel-other-faults.log") WARNING lines outside the zram, swap and bio submission paths, not counted against zram: $(head -n 1 "$OUT_DIR/kernel-other-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, zram messages during the stress were not checked"
fi

test_result_finish
