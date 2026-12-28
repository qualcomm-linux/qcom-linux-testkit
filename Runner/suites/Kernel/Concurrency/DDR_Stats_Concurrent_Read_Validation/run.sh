#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate concurrent reads of the Qualcomm DDR statistics: several readers
# sample qcom_stats ddr_stats and the SoC sleep stats together while a memory
# bandwidth load runs, every reader must see well-formed, never decreasing
# counters, and a final read must not be behind any reader.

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
. "$TOOLS/lib_ddr_stats.sh"

TESTNAME="DDR_Stats_Concurrent_Read_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

READERS=auto
DURATION=20
READ_INTERVAL=0.2
LOAD_WORKERS=auto
REQUIRED=0

# usage
# Print the supported options.
usage() {
    cat <<EOF2
Usage: $0 [options]

  --readers N|auto        Concurrent ddr_stats readers, 2 to 16, auto uses the
                          online CPU count within that range (default $READERS).
  --duration S            Seconds the readers and the load run together,
                          5 to 600 (default $DURATION).
  --read-interval S       Pause between the reads of one reader in seconds,
                          fractions allowed, 0 to 5 (default $READ_INTERVAL).
  --load-workers N|auto   Memory bandwidth workers run alongside the readers,
                          0 for none, auto uses the online CPU count
                          (default $LOAD_WORKERS).
  --required 0|1          1 reports FAIL instead of SKIP when the target has no
                          DDR statistics interface (default $REQUIRED).
EOF2
}

# parse_args <arguments...>
# Parse the command line into the option variables, FAIL on invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --readers|--duration|--read-interval|--load-workers|--required)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --readers) READERS=$2 ;;
                    --duration) DURATION=$2 ;;
                    --read-interval) READ_INTERVAL=$2 ;;
                    --load-workers) LOAD_WORKERS=$2 ;;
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
}

parse_args "$@"
CPUS=$(online_cpu_count)
case "$READERS" in
    auto)
        READERS=$CPUS
        [ "$READERS" -ge 2 ] || READERS=2
        [ "$READERS" -le 16 ] || READERS=16
        ;;
    ''|*[!0-9]*) test_result_finish FAIL "--readers must be auto or 2 to 16, got '$READERS'" ;;
    *) { [ "$READERS" -ge 2 ] && [ "$READERS" -le 16 ]; } || test_result_finish FAIL "--readers must be auto or 2 to 16, got $READERS" ;;
esac
case "$LOAD_WORKERS" in
    auto) LOAD_WORKERS=$CPUS ;;
    ''|*[!0-9]*) test_result_finish FAIL "--load-workers must be auto or 0 to 64, got '$LOAD_WORKERS'" ;;
    *) [ "$LOAD_WORKERS" -le 64 ] || test_result_finish FAIL "--load-workers must be auto or 0 to 64, got $LOAD_WORKERS" ;;
esac
case "$DURATION" in
    ''|*[!0-9]*) test_result_finish FAIL "--duration must be 5 to 600 seconds, got '$DURATION'" ;;
    *) { [ "$DURATION" -ge 5 ] && [ "$DURATION" -le 600 ]; } || test_result_finish FAIL "--duration must be 5 to 600 seconds, got $DURATION" ;;
esac
case "$READ_INTERVAL" in
    ''|.|*[!0-9.]*|*.*.*) test_result_finish FAIL "--read-interval must be a number of seconds from 0 to 5, got '$READ_INTERVAL'" ;;
esac
awk -v v="$READ_INTERVAL" 'BEGIN { exit !(v + 0 <= 5) }' ||
    test_result_finish FAIL "--read-interval must be from 0 to 5 seconds, got $READ_INTERVAL"
case "$REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat cut grep sleep dd head sort mv cp; then
    test_result_finish SKIP "Image-provided utilities for the DDR stats concurrency test are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

READER_PIDS=""

# cleanup
# Stop readers and load workers, then undo the debugfs mount or qcom_stats
# module load done by this test.
cleanup() {
    for pid in $READER_PIDS; do
        kill "$pid" 2>/dev/null || true
    done
    for pid in $READER_PIDS; do
        wait "$pid" 2>/dev/null || true
    done
    READER_PIDS=""
    ddr_stats_load_stop
    if ! ddr_stats_release; then
        log_fail "Could not undo the debugfs mount or qcom_stats module load done by this test"
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "DDR stats concurrency test interrupted"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')
ddr_stats_locate "$OUT_DIR"
case $? in
    0) ;;
    2)
        [ "$REQUIRED" -eq 1 ] && test_result_finish FAIL "$DDR_STATS_REASON"
        test_result_finish SKIP "$DDR_STATS_REASON"
        ;;
    *)
        test_result_finish FAIL "$DDR_STATS_REASON"
        ;;
esac
log_info "DDR stats interface: $DDR_STATS_FILE, freqsync=$DDR_STATS_FREQSYNC"
DRIVER_BEFORE=$(platform_device_driver_name "$DDR_STATS_DEVICE" || printf 'unbound\n')

ddr_stats_sample "$DDR_STATS_FILE" "$DDR_STATS_DIR" "$OUT_DIR/initial.txt" "$OUT_DIR/malformed-initial.txt" ||
    test_result_finish FAIL "$DDR_STATS_REASON"
log_info "Initial sample: $(awk '{ n[$1]++ } END { printf "lpm=%d freq=%d sleep=%d", n["lpm"], n["freq"], n["sleep"] }' "$OUT_DIR/initial.txt")"
log_file_with_label initial "$OUT_DIR/initial.txt" 60
START=$(get_monotonic_seconds)

# Readers wait for one go file so that they and the load start together.
GO_FILE="$OUT_DIR/go"
rm -f "$GO_FILE"
END_AT=$((START + 2 + DURATION))
r=1
while [ "$r" -le "$READERS" ]; do
    (
        while [ ! -e "$GO_FILE" ]; do
            sleep 0.05 2>/dev/null || sleep 1
        done
        ddr_stats_read_loop "$DDR_STATS_FILE" "$DDR_STATS_DIR" "$END_AT" "$READ_INTERVAL" "$OUT_DIR/reader-$r"
    ) >"$OUT_DIR/reader-$r.log" 2>&1 &
    READER_PIDS="$READER_PIDS $!"
    r=$((r + 1))
done
sleep 1
if [ "$LOAD_WORKERS" -gt 0 ]; then
    ddr_stats_icc_ddr_votes "$OUT_DIR/icc-ddr-idle.txt" || true
    ddr_stats_load_start "$((DURATION + 1))" "$LOAD_WORKERS" "$OUT_DIR"
fi
: >"$GO_FILE"
log_info "Started $READERS ddr_stats readers (one read every ${READ_INTERVAL}s each) with $LOAD_WORKERS memory bandwidth workers for ${DURATION}s"
if [ "$LOAD_WORKERS" -gt 0 ]; then
    sleep 2
    ddr_stats_icc_ddr_votes "$OUT_DIR/icc-ddr-load.txt" || true
fi

# shellcheck disable=SC2086 # PID list.
wait_pids_bounded "$((DURATION + 60))" "$OUT_DIR/reader-status.txt" $READER_PIDS
READER_PIDS=""
load_rc=0
if [ "$LOAD_WORKERS" -gt 0 ]; then
    ddr_stats_load_wait || load_rc=1
fi
ELAPSED=$(($(get_monotonic_seconds) - START))

ddr_stats_sample "$DDR_STATS_FILE" "$DDR_STATS_DIR" "$OUT_DIR/final.txt" "$OUT_DIR/malformed-final.txt" ||
    test_result_record FAIL "Reading the DDR stats after the readers finished failed: $DDR_STATS_REASON"

bad=0
total_reads=0
r=1
while [ "$r" -le "$READERS" ]; do
    pfx="$OUT_DIR/reader-$r"
    summary=$(cat "$pfx.summary" 2>/dev/null || printf 'missing\n')
    reads=$(printf '%s\n' "$summary" | sed -n 's/^reads=\([0-9]*\) .*/\1/p')
    status=$(awk -v n="$r" 'NR == n { print $2 }' "$OUT_DIR/reader-status.txt")
    case "$summary" in
        *status=ok*)
            if [ "${reads:-0}" -lt 2 ]; then
                test_result_record FAIL "Reader $r completed only ${reads:-0} reads in ${DURATION}s, it could not overlap the other readers"
                bad=1
            elif [ -s "$OUT_DIR/final.txt" ] && ! ddr_stats_compare "$pfx.last" "$OUT_DIR/final.txt" "$pfx.final-delta"; then
                test_result_record FAIL "The read after all readers finished is behind reader $r's last read: $DDR_STATS_REASON"
                bad=1
            fi
            ;;
        *)
            log_file_with_label "reader-$r-problem" "$pfx.problem" 20
            test_result_record FAIL "Reader $r (exit ${status:-unknown}) $summary: $(cat "$pfx.problem" 2>/dev/null)"
            bad=1
            ;;
    esac
    total_reads=$((total_reads + ${reads:-0}))
    log_info "Reader $r: $summary exit=${status:-unknown}"
    r=$((r + 1))
done
if [ "$bad" -eq 0 ]; then
    test_result_record PASS "$READERS concurrent readers made $total_reads reads of ddr_stats and the SoC sleep stats in ${ELAPSED}s under memory load: every read was well-formed, no counter went backwards for any reader, and the final read was not behind any reader"
fi
if [ "$load_rc" -ne 0 ]; then
    test_result_record FAIL "A memory bandwidth worker failed, see $OUT_DIR/load-worker-*.log"
fi

if [ -s "$OUT_DIR/final.txt" ] && ddr_stats_compare "$OUT_DIR/initial.txt" "$OUT_DIR/final.txt" "$OUT_DIR/run-delta.txt"; then
    table=$(ddr_stats_residency_table "$OUT_DIR/run-delta.txt")
    log_file_with_label run-delta "$OUT_DIR/run-delta.txt" 60
    if [ "$DDR_STATS_FREQSYNC" -eq 1 ]; then
        if [ "$DDR_STATS_FREQ_TICKS" -le 0 ]; then
            test_result_record FAIL "DDR frequency residency did not advance over ${ELAPSED}s of concurrent freqsync reads"
        elif timer_hz=$(arch_timer_rate_hz) && [ "$DDR_STATS_FREQ_TICKS" -gt $(((ELAPSED + 1) * timer_hz)) ]; then
            test_result_record FAIL "DDR frequency residency advanced by $DDR_STATS_FREQ_TICKS ticks, more than the ${ELAPSED}s elapsed at $timer_hz Hz"
        else
            log_info "Residency over the run (freqsync on every read): $table"
        fi
    else
        log_info "Residency published over the run (no freqsync, $DDR_STATS_FREQ_TICKS ticks): ${table:-none}"
    fi
fi

DRIVER_AFTER=$(platform_device_driver_name "$DDR_STATS_DEVICE" || printf 'unbound\n')
if [ "$DRIVER_AFTER" != "$DRIVER_BEFORE" ]; then
    test_result_record FAIL "$(basename "$DDR_STATS_DEVICE") driver binding changed from $DRIVER_BEFORE to $DRIVER_AFTER during the test"
fi
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    ddr_stats_kernel_errors "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"
    case $? in
        0)
            log_file_with_label kernel-fault "$OUT_DIR/kernel-faults.log" 60
            test_result_record FAIL "Kernel logged qcom_stats or AOSS QMP errors during the concurrent reads, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
            ;;
        1)
            test_result_record PASS "Kernel log is free of qcom_stats and AOSS QMP errors during the concurrent reads"
            ;;
        *)
            log_warn "Kernel log excerpt $OUT_DIR/kernel-during-test.log is unreadable, qcom_stats messages during the concurrent reads were not checked"
            ;;
    esac
else
    log_warn "Kernel log is unavailable, qcom_stats messages during the test were not checked"
fi

test_result_finish
