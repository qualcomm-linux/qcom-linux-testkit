#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Functional: diag_mdlog -s (file size in MB) and -n (file count) limits,
# rotation order and record-complete rotated files, and the documented
# handling of invalid -s and -n values and of unwritable output paths.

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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_diag.sh"

TESTNAME="Diag_Mdlog_File_Rotation_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

SIZE_MB=1
COUNT=3
FILL_TIMEOUT=240
TRAFFIC_ITERATIONS=40
STOP_TIMEOUT=10
KEEP_LOGS=0
# The -s value diag_mdlog rejects: above 2^44 - 1 MB (its own limit).
HUGE_SIZE=17592186044416

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --size-mb N             diag_mdlog -s value for the rotation run, 1-64, default: 1" \
        "  --count N               diag_mdlog -n value for the rotation run, 2-20, default: 3" \
        "  --fill-timeout S        Seconds to see count+2 log files, 10-1800, default: 240" \
        "  --traffic-iterations N  test_diag -i value per rotation traffic run (the -s 0, -5, abc and read-only cases use 2), 1-100, default: 40" \
        "  --stop-timeout S        Seconds diag_mdlog gets to exit on SIGINT, 1-120, default: 10" \
        "  --keep-logs 0|1         Keep the diag output, default: 0" \
        "  -h, --help"
}

PARSE_ERROR=""
while [ "$#" -gt 0 ] && [ -z "$PARSE_ERROR" ]; do
    case "$1" in
        --size-mb|--count|--fill-timeout|--traffic-iterations|--stop-timeout|--keep-logs)
            if [ "$#" -lt 2 ]; then
                PARSE_ERROR="$1 needs a value"
                break
            fi
            case "$1" in
                --size-mb) SIZE_MB=$2 ;;
                --count) COUNT=$2 ;;
                --fill-timeout) FILL_TIMEOUT=$2 ;;
                --traffic-iterations) TRAFFIC_ITERATIONS=$2 ;;
                --stop-timeout) STOP_TIMEOUT=$2 ;;
                --keep-logs) KEEP_LOGS=$2 ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            PARSE_ERROR="Unknown argument: $1"
            ;;
    esac
done

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if [ -n "$PARSE_ERROR" ]; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: $PARSE_ERROR, see --help"
fi
is_decimal_in_range "$SIZE_MB" 1 64 || test_result_finish FAIL "$TESTNAME FAIL: --size-mb must be an integer from 1 to 64, got '$SIZE_MB'"
is_decimal_in_range "$COUNT" 2 20 || test_result_finish FAIL "$TESTNAME FAIL: --count must be an integer from 2 to 20, got '$COUNT'"
is_decimal_in_range "$FILL_TIMEOUT" 10 1800 || test_result_finish FAIL "$TESTNAME FAIL: --fill-timeout must be an integer from 10 to 1800, got '$FILL_TIMEOUT'"
is_decimal_in_range "$TRAFFIC_ITERATIONS" 1 100 || test_result_finish FAIL "$TESTNAME FAIL: --traffic-iterations must be an integer from 1 to 100 (the traffic stop waits for one run), got '$TRAFFIC_ITERATIONS'"
is_decimal_in_range "$STOP_TIMEOUT" 1 120 || test_result_finish FAIL "$TESTNAME FAIL: --stop-timeout must be an integer from 1 to 120, got '$STOP_TIMEOUT'"
case "$KEEP_LOGS" in
    0|1) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --keep-logs must be 0 or 1, got '$KEEP_LOGS'" ;;
esac

RESULT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory below $SCRIPT_DIR/results"
chmod 0755 "$RESULT_DIR" 2>/dev/null || true
MASK_FILE="$RESULT_DIR/all_masks.cfg"
TRAFFIC_LOG="$RESULT_DIR/test_diag.log"
ROUTER_LOG="$RESULT_DIR/diag_router.log"
ROT_ROOT="$RESULT_DIR/rotation"
ROT_LOG="$RESULT_DIR/rotation_diag_mdlog.log"
SEEN="$RESULT_DIR/seen_files.txt"
CHECKED="$RESULT_DIR/checked_files.txt"
DEFAULT_LOG_ROOT=/sdcard/diag_logs
MDLOG_PID=""
ROUTER_PID=""
ROUTER_OWNED=0
TRAFFIC_STARTED=0
RO_DIR=""
DEFAULT_BEFORE="$RESULT_DIR/default_dirs_before.txt"

# cleanup
# Stops what this run started, gives a read-only test directory its write
# bit back, removes default-directory logs that only this run created and
# the diag output unless --keep-logs 1.
cleanup() {
    if [ -n "$MDLOG_PID" ]; then
        diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT" || true
        MDLOG_PID=""
    fi
    if [ "$TRAFFIC_STARTED" = 1 ]; then
        diag_traffic_loop_stop "$TRAFFIC_LOG" || true
        TRAFFIC_STARTED=0
    fi
    if [ "$ROUTER_OWNED" = 1 ]; then
        diag_stop_router_pid "$ROUTER_PID" "$STOP_TIMEOUT" || true
        ROUTER_OWNED=0
    fi
    [ -n "$RO_DIR" ] && chmod 0755 "$RO_DIR" 2>/dev/null
    if [ -f "$DEFAULT_BEFORE" ] && [ -d "$DEFAULT_LOG_ROOT" ]; then
        for c_entry in "$DEFAULT_LOG_ROOT"/[0-9]*_[0-9]*; do
            [ -d "$c_entry" ] || continue
            grep -qxF "$c_entry" "$DEFAULT_BEFORE" && continue
            log_info "[DMR-CLEANUP] removing $c_entry, created by this run's default-directory fallback"
            rm -rf "$c_entry"
        done
    fi
    if [ "$KEEP_LOGS" != 1 ]; then
        # Output directories only; the diag_mdlog console logs stay.
        rm -rf "$ROT_ROOT"
        for c_dir in "$RESULT_DIR"/case_*; do
            [ -d "$c_dir" ] && { chmod u+w "$c_dir" 2>/dev/null; rm -rf "$c_dir"; }
        done
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal"' HUP INT TERM

# expect_rejected <label> <message> <extra-arg>...
# Start diag_mdlog with an invalid value and require the documented
# rejection: <message> in its output, exit within 10 s and no log file.
expect_rejected() {
    er_label=$1
    er_msg=$2
    shift 2
    er_dir="$RESULT_DIR/case_$er_label"
    diag_start_mdlog_session normal "$er_dir" "$er_dir.log" "$@" ||
        { test_result_record FAIL "$er_label: cannot prepare $er_dir"; return; }
    MDLOG_PID=$DIAG_LAST_PID
    if diag_wait_for_pid_exit "$MDLOG_PID" 10; then
        MDLOG_PID=""
        er_files=$(diag_output_file_rows "$er_dir" | awk -F '\t' '$2 ~ /^diag_log/' | wc -l | tr -d ' ')
        log_file_tail_with_label "diag_mdlog $er_label" "$er_dir.log" 80
        if ! grep -qF "$er_msg" "$er_dir.log"; then
            test_result_record FAIL "$er_label: diag_mdlog $* exited without the documented message '$er_msg', see its output above"
        elif [ "$er_files" -ne 0 ]; then
            test_result_record FAIL "$er_label: diag_mdlog $* reported '$er_msg' but wrote $er_files log files"
        else
            test_result_record PASS "$er_label: diag_mdlog $* rejected the value with '$er_msg' and exited, no log file"
        fi
    else
        diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT" || true
        MDLOG_PID=""
        log_file_tail_with_label "diag_mdlog $er_label" "$er_dir.log" 80
        test_result_record FAIL "$er_label: diag_mdlog $* kept running for 10 s; its source rejects this value with '$er_msg' and exits"
    fi
}

# expect_default_size <label> <value>
# diag_mdlog replaces a -s value that atol reads as 0 or less with the
# 100 MB default instead of rejecting it, so it must keep logging and stop
# cleanly on SIGINT. Two test_diag -s 2 iterations request 512 stress-test
# log packets (0x115F); test_diag refuses a log request while the previous
# one still runs, so the sent count is taken from its output. libdiag writes
# in 140 KB blocks and flushes the rest on SIGINT, so the output is judged
# after the stop by the logged packets.
expect_default_size() {
    eds_dir="$RESULT_DIR/case_$1"
    diag_start_mdlog_session normal "$eds_dir" "$eds_dir.log" -f "$MASK_FILE" -s "$2" ||
        { test_result_record FAIL "$1: cannot prepare $eds_dir"; return; }
    MDLOG_PID=$DIAG_LAST_PID
    sleep 2
    diag_traffic_generate 2 "$TRAFFIC_LOG" 40 2 || true
    # The router first, so a diag_mdlog exit it caused is not blamed on -s.
    if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
        log_file_tail_with_label "diag_mdlog $1" "$eds_dir.log" 80
        ROUTER_PID=""
        ROUTER_OWNED=0
        test_result_finish FAIL "$TESTNAME FAIL: $1: $DIAG_ROUTER_GONE during the diag_mdlog -s $2 session, see its output above"
    fi
    if ! diag_pid_alive "$MDLOG_PID"; then
        MDLOG_PID=""
        log_file_tail_with_label "diag_mdlog $1" "$eds_dir.log" 80
        test_result_record FAIL "$1: diag_mdlog -s $2 exited; its source replaces a non-positive size with the 100 MB default and keeps logging"
        return
    fi
    diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT"
    eds_rc=$?
    MDLOG_PID=""
    eds_bytes=$(diag_output_bytes "$eds_dir")
    eds_pk=$(diag_count_log_packets "$eds_dir" 115f 524) || eds_pk=0
    if [ "$eds_rc" -ne 0 ]; then
        test_result_record FAIL "$1: diag_mdlog -s $2 did not stop on SIGINT (rc=$eds_rc)"
    elif [ "$DIAG_TRAFFIC_LOG_SENT" -le 0 ]; then
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "$1: test_diag sent no stress-test log packet ($DIAG_TRAFFIC_LOG_REFUSED of $DIAG_TRAFFIC_LOG_REQUESTS log requests refused with 'Unable to get test handle' over $DIAG_TRAFFIC_ATTEMPTS runs, rc=$DIAG_TRAFFIC_RC), so diag_mdlog -s $2 has no traffic to log"
    elif [ "$eds_pk" -le 0 ]; then
        log_file_tail_with_label "diag_mdlog $1" "$eds_dir.log" 80
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "$1: diag_mdlog -s $2 stayed up but logged none of the $DIAG_TRAFFIC_LOG_SENT test_diag stress-test log packets (0x115F) sent by its SIGINT flush, $eds_bytes bytes written (test_diag rc=$DIAG_TRAFFIC_RC)"
    else
        test_result_record PASS "$1: diag_mdlog -s $2 kept logging with the 100 MB default size ($eds_pk of $DIAG_TRAFFIC_LOG_SENT stress-test log packets sent, $eds_bytes bytes) and stopped on SIGINT"
    fi
}

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
LIMIT_BYTES=$((SIZE_MB * 1048576))
log_info "[DMR-POLICY] size=${SIZE_MB}MB ($LIMIT_BYTES bytes) count=$COUNT fill_timeout=${FILL_TIMEOUT}s traffic_iterations=$TRAFFIC_ITERATIONS evidence=$RESULT_DIR"

diag_mdlog_preflight test_diag
case $? in
    0) ;;
    2) test_result_finish SKIP "$TESTNAME SKIP: $DIAG_PREFLIGHT_REASON" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: $DIAG_PREFLIGHT_REASON" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort uniq cmp find wc tail od; then
    test_result_finish SKIP "$TESTNAME SKIP: the run needs image-provided awk, grep, sed, sort, uniq, cmp, find, wc, tail and od"
fi
ensure_reasonable_clock || log_warn "The system clock could not be seeded, durations use the monotonic clock"
wait_for_time_sync 30 || log_warn "The clock is not synchronized, durations use the monotonic clock"
log_info "[DMR-TOOL] diag_mdlog=$DIAG_MDLOG_PATH test_diag=$(command -v test_diag) kernel=$(uname -r)"

diag_router_acquire "$ROUTER_LOG"
case $? in
    0)
        ROUTER_PID=$DIAG_ROUTER_PID
        ROUTER_OWNED=$DIAG_ROUTER_OWNED
        log_info "[DMR-ROUTER] diag-router pid=$ROUTER_PID owned=$ROUTER_OWNED"
        ;;
    2) test_result_finish FAIL "$TESTNAME FAIL: diag-router is neither running nor installed; libdiag RDEPENDS on diag-router, so the image misses it" ;;
    *)
        log_file_with_label diag-router "$ROUTER_LOG" 40
        test_result_finish FAIL "$TESTNAME FAIL: the diag-router this run started exited within 5 s, see its output above"
        ;;
esac
diag_write_mask_file "$MASK_FILE" all ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot write the mask file $MASK_FILE"
# For the kernel log of a router crash; empty when the log is unreadable.
KMARK=$(kernel_log_mark 2>/dev/null) || KMARK=""
for d_entry in "$DEFAULT_LOG_ROOT"/[0-9]*_[0-9]*; do
    [ -d "$d_entry" ] && printf '%s\n' "$d_entry"
done >"$DEFAULT_BEFORE"

# 1. Rotation: -s and -n honored, oldest file deleted, closed files whole.
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_SIZE=$SIZE_MB
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_COUNT=$COUNT
diag_start_mdlog_session normal "$ROT_ROOT" "$ROT_LOG" -f "$MASK_FILE" ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot prepare $ROT_ROOT"
MDLOG_PID=$DIAG_LAST_PID
# Log packets only (test_diag -s 2, about 135 KB per iteration), so the
# files fill within the --fill-timeout.
diag_traffic_loop_start "$TRAFFIC_LOG" "$TRAFFIC_ITERATIONS" 2 ||
    test_result_finish FAIL "$TESTNAME FAIL: the test_diag traffic loop exited at once, see $TRAFFIC_LOG"
TRAFFIC_STARTED=1
: >"$SEEN"
: >"$CHECKED"
MAX_COUNT=0
ROT_FAIL=0
start_s=$(get_monotonic_seconds)
while :; do
    sleep 1
    # The router first, so a diag_mdlog exit or stall it caused is not
    # blamed on the rotation.
    if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
        test_result_record FAIL "rotation: $DIAG_ROUTER_GONE while diag_mdlog -s $SIZE_MB -n $COUNT logged, see its output above"
        ROUTER_PID=""
        ROUTER_OWNED=0
        ROT_FAIL=1
        break
    fi
    if ! diag_pid_alive "$MDLOG_PID"; then
        MDLOG_PID=""
        log_file_tail_with_label diag_mdlog "$ROT_LOG" 80
        test_result_record FAIL "rotation: diag_mdlog -s $SIZE_MB -n $COUNT exited while logging, see its output above"
        ROT_FAIL=1
        break
    fi
    diag_output_file_rows "$ROT_ROOT" | awk -F '\t' '$2 ~ /^diag_log.*\.qmdl2?$/' >"$RESULT_DIR/rows.tsv"
    awk -F '\t' '{ print $3 }' "$RESULT_DIR/rows.tsv" | while IFS= read -r p; do
        grep -qxF "$p" "$SEEN" || printf '%s\n' "$p" >>"$SEEN"
    done
    # Files per output directory, the newest of each is still being written.
    n_dir=$(awk -F '\t' '{ d = $3; sub(/\/[^\/]*$/, "", d); c[d]++ } END { m = 0; for (k in c) if (c[k] > m) m = c[k]; print m }' "$RESULT_DIR/rows.tsv")
    [ "$n_dir" -gt "$MAX_COUNT" ] && MAX_COUNT=$n_dir
    awk -F '\t' '{ d = $3; sub(/\/[^\/]*$/, "", d); if (d in last) print prev[d]; last[d] = 1; prev[d] = $0 }' \
        "$RESULT_DIR/rows.tsv" >"$RESULT_DIR/closed.tsv"
    while IFS='	' read -r c_bytes c_name c_path; do
        [ -n "$c_path" ] || continue
        # diag_mdlog may delete the oldest file between listing and reading.
        [ -f "$c_path" ] || continue
        grep -qxF "$c_path" "$CHECKED" && continue
        printf '%s\n' "$c_path" >>"$CHECKED"
        c_last=$(diag_file_last_byte "$c_path" || echo none)
        log_info "[DMR-FILE] closed $c_name bytes=$c_bytes limit=$LIMIT_BYTES last_byte=$c_last"
        if [ "$c_bytes" -gt "$LIMIT_BYTES" ]; then
            test_result_record FAIL "rotation: closed file $c_name holds $c_bytes bytes, above the -s $SIZE_MB limit of $LIMIT_BYTES"
            ROT_FAIL=1
        fi
        if [ "$c_last" != 7e ]; then
            tail -c 32 "$c_path" 2>/dev/null | od -An -tx1 | while IFS= read -r hx; do log_info "[DMR-TAIL] $c_name: $hx"; done
            test_result_record FAIL "rotation: closed file $c_name ends with byte $c_last, not the 0x7e packet flag, so its last record is truncated"
            ROT_FAIL=1
        fi
    done <"$RESULT_DIR/closed.tsv"
    if [ "$MAX_COUNT" -gt "$COUNT" ]; then
        log_file_with_label DMR-ROWS "$RESULT_DIR/rows.tsv" 40
        test_result_record FAIL "rotation: $MAX_COUNT log files in one directory, above the -n $COUNT limit"
        ROT_FAIL=1
    fi
    seen_n=$(wc -l <"$SEEN" | tr -d ' ')
    [ "$ROT_FAIL" -eq 0 ] || break
    [ "$seen_n" -ge $((COUNT + 2)) ] && break
    if [ $(($(get_monotonic_seconds) - start_s)) -ge "$FILL_TIMEOUT" ]; then
        log_file_with_label DMR-ROWS "$RESULT_DIR/rows.tsv" 40
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "rotation: only $seen_n log files in ${FILL_TIMEOUT}s ($(diag_output_bytes "$ROT_ROOT") bytes on disk), $((COUNT + 2)) are needed to see the oldest file deleted twice; the test_diag traffic did not reach diag_mdlog fast enough"
        ROT_FAIL=1
        break
    fi
done
FILL_S=$(($(get_monotonic_seconds) - start_s))
# Stop diag_mdlog before the traffic: the traffic stop waits for the current
# test_diag run, and diag_mdlog would keep rotating files meanwhile.
if [ -n "$MDLOG_PID" ]; then
    diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT"
    stop_rc=$?
    MDLOG_PID=""
    if [ "$stop_rc" -ne 0 ]; then
        test_result_record FAIL "rotation: diag_mdlog did not stop on SIGINT within ${STOP_TIMEOUT}s (rc=$stop_rc)"
        ROT_FAIL=1
    fi
fi
diag_traffic_loop_stop "$TRAFFIC_LOG" || log_warn "The test_diag traffic loop had to be killed"
TRAFFIC_STARTED=0
log_info "[DMR-TRAFFIC] runs=$DIAG_TRAFFIC_RUNS failed=$DIAG_TRAFFIC_FAILED fill_seconds=$FILL_S"
diag_output_file_rows "$ROT_ROOT" >"$RESULT_DIR/final_rows.tsv"
log_file_with_label DMR-FINAL "$RESULT_DIR/final_rows.tsv" 40
# Files created after the last poll, before the stop, in creation order.
awk -F '\t' '$2 ~ /^diag_log.*\.qmdl2?$/ { print $3 }' "$RESULT_DIR/final_rows.tsv" | while IFS= read -r p; do
    grep -qxF "$p" "$SEEN" || printf '%s\n' "$p" >>"$SEEN"
done
# Files closed after the last poll: all but the newest of each output
# directory, and only after a clean SIGINT stop, since a killed diag_mdlog
# leaves its open file cut.
if [ "$ROT_FAIL" -eq 0 ] && [ "${stop_rc:-1}" = 0 ]; then
    awk -F '\t' '$2 ~ /^diag_log.*\.qmdl2?$/ { d = $3; sub(/\/[^\/]*$/, "", d); if (d in last) print prev[d]; last[d] = 1; prev[d] = $0 }' \
        "$RESULT_DIR/final_rows.tsv" >"$RESULT_DIR/late.tsv"
    while IFS='	' read -r c_bytes c_name c_path; do
        [ -n "$c_path" ] || continue
        grep -qxF "$c_path" "$CHECKED" && continue
        printf '%s\n' "$c_path" >>"$CHECKED"
        c_last=$(diag_file_last_byte "$c_path" || echo none)
        log_info "[DMR-FILE] closed $c_name bytes=$c_bytes limit=$LIMIT_BYTES last_byte=$c_last (after the last poll)"
        if [ "$c_bytes" -gt "$LIMIT_BYTES" ] || [ "$c_last" != 7e ]; then
            test_result_record FAIL "rotation: closed file $c_name holds $c_bytes bytes (limit $LIMIT_BYTES) and ends with $c_last, a whole file within the -s limit ends with 7e"
            ROT_FAIL=1
        fi
    done <"$RESULT_DIR/late.tsv"
fi
log_file_with_label DMR-SEEN "$SEEN" 60
if [ "$ROT_FAIL" -eq 0 ]; then
    awk -F '\t' '$2 ~ /^diag_log.*\.qmdl2?$/ { print $3 }' "$RESULT_DIR/final_rows.tsv" >"$RESULT_DIR/final_names.txt"
    final_n=$(wc -l <"$RESULT_DIR/final_names.txt" | tr -d ' ')
    tail -n "$final_n" "$SEEN" | sort >"$RESULT_DIR/newest_seen.txt"
    sort "$RESULT_DIR/final_names.txt" >"$RESULT_DIR/final_sorted.txt"
    dup=$(awk -F '/' '{ print $NF }' "$SEEN" | sort | uniq -d | head -n 1)
    if [ -n "$dup" ]; then
        test_result_record FAIL "rotation: diag_mdlog reused the file name $dup for a second file"
    elif [ "$final_n" -gt "$COUNT" ] || [ "$final_n" -lt 2 ]; then
        test_result_record FAIL "rotation: $final_n log files remain after the stop, expected 2 to $COUNT"
    elif ! cmp -s "$RESULT_DIR/newest_seen.txt" "$RESULT_DIR/final_sorted.txt"; then
        test_result_record FAIL "rotation: the remaining files are not the newest $final_n created, so an older file was kept while a newer one was deleted"
    else
        newest=$(tail -n 1 "$SEEN")
        n_bytes=$(wc -c <"$newest" | tr -d ' ')
        n_last=$(diag_file_last_byte "$newest" || echo none)
        if [ "$n_bytes" -gt "$LIMIT_BYTES" ] || [ "$n_last" != 7e ]; then
            test_result_record FAIL "rotation: the last file ${newest##*/} closed by SIGINT holds $n_bytes bytes (limit $LIMIT_BYTES) and ends with $n_last, a whole file ends with 7e"
        else
            test_result_record PASS "rotation: $(wc -l <"$SEEN" | tr -d ' ') files created in ${FILL_S}s, at most $MAX_COUNT per directory (-n $COUNT), every closed file within $LIMIT_BYTES bytes and ending on the 0x7e flag, the oldest deleted first, unique names"
        fi
    fi
fi

if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
    ROUTER_PID=""
    ROUTER_OWNED=0
    test_result_finish FAIL "$TESTNAME FAIL: $DIAG_ROUTER_GONE after the rotation session, see its output above"
fi

# 2. Invalid -n and -s values: the documented rejections.
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_SIZE=20
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_COUNT=10
for n_val in 1 0 -3 abc; do
    expect_rejected "count_$n_val" "Invalid file number, must be greater than 1" -n "$n_val"
done
expect_rejected size_too_large "Entered max file size is too large" -s "$HUGE_SIZE"
for s_val in 0 -5 abc; do
    expect_default_size "size_$s_val" "$s_val"
done

if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
    ROUTER_PID=""
    ROUTER_OWNED=0
    test_result_finish FAIL "$TESTNAME FAIL: $DIAG_ROUTER_GONE after the -n and -s cases, see its output above"
fi

# 3. Unwritable output paths.
# 3a. -o below a regular file: mkdir fails with ENOTDIR, diag_mdlog reports
# it and falls back to its default directory below /sdcard/diag_logs or
# exits when that cannot be created either.
: >"$RESULT_DIR/not_a_directory"
bad_out="$RESULT_DIR/not_a_directory/out"
case_dir="$RESULT_DIR/case_enotdir"
diag_start_mdlog_session normal "$case_dir" "$case_dir.log" -f "$MASK_FILE" -o "$bad_out" ||
    test_result_record FAIL "enotdir: cannot prepare $case_dir"
MDLOG_PID=$DIAG_LAST_PID
sleep 3
alive=0
if diag_pid_alive "$MDLOG_PID"; then
    alive=1
    diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT" || true
else
    wait "$MDLOG_PID" 2>/dev/null || true
fi
MDLOG_PID=""
log_file_tail_with_label "diag_mdlog enotdir" "$case_dir.log" 80
if ! grep -qF "Error creating: $bad_out" "$case_dir.log"; then
    test_result_record FAIL "enotdir: diag_mdlog -o $bad_out did not report 'Error creating: $bad_out', see its output above"
elif grep -qF "Continuing with default directory path" "$case_dir.log" && [ "$alive" -eq 1 ]; then
    test_result_record PASS "enotdir: diag_mdlog reported 'Error creating: $bad_out' and continued in its default directory ($(sed -n 's/.*Continuing with default directory path //p' "$case_dir.log" | tail -n 1))"
elif grep -qF "Unable to create directory" "$case_dir.log" && [ "$alive" -eq 0 ]; then
    test_result_record PASS "enotdir: diag_mdlog reported 'Error creating: $bad_out', could not create its default directory either and exited"
else
    test_result_record FAIL "enotdir: diag_mdlog reported 'Error creating: $bad_out' but neither continued in the default directory nor exited with 'Unable to create directory' (alive=$alive)"
fi
# 3b. An existing directory diag_mdlog cannot write after it drops root:
# its source warns that the directory exists and proceeds, so every file
# open must fail without a log file and without a crash.
RO_DIR="$RESULT_DIR/case_readonly_out"
mkdir -p "$RO_DIR" && chmod 0555 "$RO_DIR"
case_dir="$RESULT_DIR/case_readonly"
diag_start_mdlog_session normal "$case_dir" "$case_dir.log" -f "$MASK_FILE" -o "$RO_DIR" ||
    test_result_record FAIL "readonly: cannot prepare $case_dir"
MDLOG_PID=$DIAG_LAST_PID
sleep 2
# Over 256 KB of log packets, so libdiag fills a 140 KB block and opens a file.
diag_traffic_generate 2 "$TRAFFIC_LOG" 40 2 || log_warn "test_diag rc=$DIAG_TRAFFIC_RC during the read-only case"
sleep 2
alive=0
stop_rc=-
if diag_pid_alive "$MDLOG_PID"; then
    alive=1
    diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT"
    stop_rc=$?
else
    wait "$MDLOG_PID" 2>/dev/null || true
fi
MDLOG_PID=""
log_file_tail_with_label "diag_mdlog readonly" "$case_dir.log" 80
ro_files=$(diag_output_file_rows "$RO_DIR" | awk -F '\t' '$2 ~ /^diag_log/' | wc -l | tr -d ' ')
if [ "$ro_files" -ne 0 ]; then
    test_result_record FAIL "readonly: diag_mdlog wrote $ro_files log files into the mode 0555 directory $RO_DIR after dropping root"
elif ! grep -qE 'File open error|failed to create xml file|Error creating' "$case_dir.log"; then
    test_result_record FAIL "readonly: diag_mdlog -o $RO_DIR (mode 0555) wrote no file and reported no open or create error, so the logs were lost silently"
elif [ "$alive" -eq 1 ] && [ "$stop_rc" != 0 ]; then
    test_result_record FAIL "readonly: diag_mdlog did not stop on SIGINT after the failed opens (rc=$stop_rc)"
else
    test_result_record PASS "readonly: diag_mdlog -o $RO_DIR (mode 0555) reported the failed file open, wrote no file and ended cleanly (alive_before_stop=$alive)"
fi
chmod 0755 "$RO_DIR" 2>/dev/null
RO_DIR=""
if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
    test_result_record FAIL "$DIAG_ROUTER_GONE during the unwritable-path cases, see its output above"
    ROUTER_PID=""
    ROUTER_OWNED=0
fi
test_result_finish
