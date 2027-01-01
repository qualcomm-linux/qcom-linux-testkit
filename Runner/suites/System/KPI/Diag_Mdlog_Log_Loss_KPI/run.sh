#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: diag_mdlog packet loss. Each of N sessions logs a known burst of
# test_diag stress-test log packets and is stopped on SIGINT, then the
# logged packets are counted; loss, the 0x115F write rate and the SIGINT-to-exit
# time are reported as min/median/max on the monotonic clock, as CSV.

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

TESTNAME="Diag_Mdlog_Log_Loss_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

# test_diag -s 2: every iteration sends 256 LOG_DIAG_STRESS_TEST_C
# (0x115F) log packets with a 524-byte record (diag_stress_test_log_t).
LOG_CODE=115f
LOG_LENGTH=524
PACKETS_PER_ITERATION=256

SAMPLES=5
TRAFFIC_ITERATIONS=4
SETTLE_SECONDS=2
DRAIN_QUIET_SECONDS=5
DRAIN_TIMEOUT=""
STOP_TIMEOUT=10
MAX_LOSS_PCT=""
MIN_BYTES_PER_S=""
MAX_STOP_MS=""

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --samples N             diag_mdlog sessions measured, 3-50, default: 5" \
        "  --traffic-iterations N  test_diag -s 2 -i value per session (256 log packets each), 2-100, default: 4" \
        "  --settle-seconds S      Seconds between the diag_mdlog start and the traffic, 1-60, default: 2" \
        "  --drain-quiet-seconds S Seconds without output growth that end the drain after the traffic, 5-30, default: 5" \
        "  --drain-timeout S       Longest drain after the traffic before the stop, 10-600, default: 2 s per iteration plus 30" \
        "  --stop-timeout S        Seconds diag_mdlog gets to exit on SIGINT, 1-120, default: 10" \
        "  --max-loss-pct P        Optional goal: median packet loss at most P percent (0-100, decimals allowed)" \
        "  --min-bytes-per-s B     Optional goal: median 0x115F record bytes/s in the blocks written by the last growth at least B" \
        "  --max-stop-ms MS        Optional goal: median SIGINT-to-exit time (the final flush) at most MS" \
        "  -h, --help"
}

PARSE_ERROR=""
while [ "$#" -gt 0 ] && [ -z "$PARSE_ERROR" ]; do
    case "$1" in
        --samples|--traffic-iterations|--settle-seconds|--drain-quiet-seconds|--drain-timeout|--stop-timeout|--max-loss-pct|--min-bytes-per-s|--max-stop-ms)
            if [ "$#" -lt 2 ]; then
                PARSE_ERROR="$1 needs a value"
                break
            fi
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --traffic-iterations) TRAFFIC_ITERATIONS=$2 ;;
                --settle-seconds) SETTLE_SECONDS=$2 ;;
                --drain-quiet-seconds) DRAIN_QUIET_SECONDS=$2 ;;
                --drain-timeout) DRAIN_TIMEOUT=$2 ;;
                --stop-timeout) STOP_TIMEOUT=$2 ;;
                --max-loss-pct) MAX_LOSS_PCT=$2 ;;
                --min-bytes-per-s) MIN_BYTES_PER_S=$2 ;;
                --max-stop-ms) MAX_STOP_MS=$2 ;;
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
is_decimal_in_range "$SAMPLES" 3 50 || test_result_finish FAIL "$TESTNAME FAIL: --samples must be an integer from 3 to 50, got '$SAMPLES'"
is_decimal_in_range "$TRAFFIC_ITERATIONS" 2 100 || test_result_finish FAIL "$TESTNAME FAIL: --traffic-iterations must be an integer from 2 to 100 (one 140 KB block must be written before the stop to measure bytes/s), got '$TRAFFIC_ITERATIONS'"
is_decimal_in_range "$SETTLE_SECONDS" 1 60 || test_result_finish FAIL "$TESTNAME FAIL: --settle-seconds must be an integer from 1 to 60, got '$SETTLE_SECONDS'"
# Well above the about 2 s diag_mdlog takes to write one 140 KB block.
is_decimal_in_range "$DRAIN_QUIET_SECONDS" 5 30 || test_result_finish FAIL "$TESTNAME FAIL: --drain-quiet-seconds must be an integer from 5 to 30 (one 140 KB block takes about 2 s to write), got '$DRAIN_QUIET_SECONDS'"
# diag_mdlog writes about half of what test_diag -s 2 sends per second, so
# a burst of N iterations drains for about N seconds after it ends.
[ -n "$DRAIN_TIMEOUT" ] || DRAIN_TIMEOUT=$((TRAFFIC_ITERATIONS * 2 + 30))
is_decimal_in_range "$DRAIN_TIMEOUT" 10 600 || test_result_finish FAIL "$TESTNAME FAIL: --drain-timeout must be an integer from 10 to 600, got '$DRAIN_TIMEOUT'"
is_decimal_in_range "$STOP_TIMEOUT" 1 120 || test_result_finish FAIL "$TESTNAME FAIL: --stop-timeout must be an integer from 1 to 120, got '$STOP_TIMEOUT'"
if [ -n "$MAX_LOSS_PCT" ]; then
    loss_goal_ok=1
    case "$MAX_LOSS_PCT" in
        *[!0-9.]*|.*|*.|*.*.*) loss_goal_ok=0 ;;
    esac
    if [ "$loss_goal_ok" -eq 0 ] || decimal_greater_than "$MAX_LOSS_PCT" 100; then
        test_result_finish FAIL "$TESTNAME FAIL: --max-loss-pct takes a number from 0 to 100, got '$MAX_LOSS_PCT'"
    fi
fi
for goal in "$MIN_BYTES_PER_S" "$MAX_STOP_MS"; do
    [ -z "$goal" ] || is_decimal_in_range "$goal" 1 999999999 ||
        test_result_finish FAIL "$TESTNAME FAIL: --min-bytes-per-s and --max-stop-ms take a positive integer, got '$goal'"
done

RESULT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory below $SCRIPT_DIR/results"
chmod 0755 "$RESULT_DIR" 2>/dev/null || true
MASK_FILE="$RESULT_DIR/all_masks.cfg"
TRAFFIC_LOG="$RESULT_DIR/test_diag.log"
ROUTER_LOG="$RESULT_DIR/diag_router.log"
CSV="$RESULT_DIR/$TESTNAME.csv"
MDLOG_PID=""
ROUTER_PID=""
ROUTER_OWNED=0

cleanup() {
    # A test_diag burst the trap interrupted.
    [ -n "${DIAG_TRAFFIC_PID:-}" ] && kill -TERM "$DIAG_TRAFFIC_PID" 2>/dev/null
    if [ -n "$MDLOG_PID" ]; then
        diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT" || true
        MDLOG_PID=""
    fi
    if [ "$ROUTER_OWNED" = 1 ]; then
        diag_stop_router_pid "$ROUTER_PID" "$STOP_TIMEOUT" || true
        ROUTER_OWNED=0
    fi
    # Measured samples remove their output; the one that failed or was
    # interrupted keeps it as evidence.
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal"' HUP INT TERM

# Requested per session; the sent count of a sample is what test_diag did
# not refuse (diag_traffic_generate), and the loss is judged against it.
REQUESTED=$((TRAFFIC_ITERATIONS * PACKETS_PER_ITERATION))
log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[DLK-POLICY] samples=$SAMPLES traffic=test_diag -s 2 -i $TRAFFIC_ITERATIONS ($REQUESTED log packets 0x$LOG_CODE requested per session) settle=${SETTLE_SECONDS}s drain_quiet=${DRAIN_QUIET_SECONDS}s drain_timeout=${DRAIN_TIMEOUT}s goals: max_loss_pct=${MAX_LOSS_PCT:-none} min_bytes_per_s=${MIN_BYTES_PER_S:-none} max_stop_ms=${MAX_STOP_MS:-none} evidence=$RESULT_DIR"
diag_mdlog_preflight test_diag
case $? in
    0) ;;
    2) test_result_finish SKIP "$TESTNAME SKIP: $DIAG_PREFLIGHT_REASON" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: $DIAG_PREFLIGHT_REASON" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep find wc sort od head; then
    test_result_finish SKIP "$TESTNAME SKIP: the run needs image-provided awk, grep, find, wc, sort, od and head"
fi
ensure_reasonable_clock || log_warn "The system clock could not be seeded, durations use the monotonic clock"
wait_for_time_sync 30 || log_warn "The clock is not synchronized, durations use the monotonic clock"
log_info "[DLK-TOOL] diag_mdlog=$DIAG_MDLOG_PATH test_diag=$(command -v test_diag) kernel=$(uname -r)"
diag_router_acquire "$ROUTER_LOG"
case $? in
    0)
        ROUTER_PID=$DIAG_ROUTER_PID
        ROUTER_OWNED=$DIAG_ROUTER_OWNED
        log_info "[DLK-ROUTER] diag-router pid=$ROUTER_PID owned=$ROUTER_OWNED"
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

# Large files and count, so no rotation deletes packets of a session.
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_SIZE=200
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_COUNT=20
printf 'sample,requested,sent,logged,loss_pct,bytes,traffic_ms,drain_ms,bytes_per_s,stop_ms,status\n' >"$CSV"
s=1
while [ "$s" -le "$SAMPLES" ]; do
    # The clients deregister at the SIGINT stop; a router death after the
    # previous sample's last check ends the run here, not in diag_mdlog.
    if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
        test_result_record FAIL "before sample $s: $DIAG_ROUTER_GONE since its last check, see its output above"
        ROUTER_PID=""
        ROUTER_OWNED=0
        break
    fi
    out="$RESULT_DIR/sample_$s"
    s_log="$RESULT_DIR/sample_${s}_diag_mdlog.log"
    diag_start_mdlog_session normal "$out" "$s_log" -f "$MASK_FILE" ||
        test_result_finish FAIL "$TESTNAME FAIL: cannot prepare $out"
    MDLOG_PID=$DIAG_LAST_PID
    sleep "$SETTLE_SECONDS"
    monotonic_ms_now
    t0=$MONOTONIC_MS
    diag_traffic_generate "$TRAFFIC_ITERATIONS" "$TRAFFIC_LOG" $((TRAFFIC_ITERATIONS * 5 + 30)) 2
    t_rc=$DIAG_TRAFFIC_RC
    SENT=$DIAG_TRAFFIC_LOG_SENT
    monotonic_ms_now
    traffic_ms=$((MONOTONIC_MS - t0))
    if ! diag_pid_alive "$MDLOG_PID"; then
        MDLOG_PID=""
        log_file_tail_with_label diag_mdlog "$s_log" 80
        printf '%s,%s,%s,-,-,-,%s,-,-,-,FAIL\n' "$s" "$REQUESTED" "$SENT" "$traffic_ms" >>"$CSV"
        if diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
            test_result_record FAIL "sample $s: diag_mdlog exited before or during the test_diag traffic, see its output above"
        else
            test_result_record FAIL "sample $s: $DIAG_ROUTER_GONE and diag_mdlog exited before or during the test_diag traffic, see the output of both above"
            ROUTER_PID=""
            ROUTER_OWNED=0
        fi
        break
    fi
    # Wait until the output stops growing before the stop, so the KPI
    # counts dropped packets, not packets still on their way.
    diag_wait_output_quiet "$out" "$DRAIN_QUIET_SECONDS" "$DRAIN_TIMEOUT" "$MDLOG_PID"
    q_rc=$?
    drain_ms=$DIAG_QUIET_LAST_MS
    # Stress-test packets in the blocks written by the last growth, before
    # the SIGINT flush; none was sent before the traffic start.
    block_pk=$(diag_count_log_packets "$out" "$LOG_CODE" "$LOG_LENGTH") || block_pk=0
    if [ "$q_rc" -eq 2 ]; then
        MDLOG_PID=""
        log_file_tail_with_label diag_mdlog "$s_log" 80
        printf '%s,%s,%s,-,-,-,%s,%s,-,-,FAIL\n' "$s" "$REQUESTED" "$SENT" "$traffic_ms" "$drain_ms" >>"$CSV"
        if diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
            test_result_record FAIL "sample $s: diag_mdlog exited while it wrote the queued traffic, ${drain_ms} ms after the traffic ended, see its output above"
        else
            test_result_record FAIL "sample $s: $DIAG_ROUTER_GONE and diag_mdlog exited while it wrote the queued traffic, see the output of both above"
            ROUTER_PID=""
            ROUTER_OWNED=0
        fi
        break
    fi
    DIAG_STOP_MS=-
    diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT"
    stop_rc=$?
    stop_ms=$DIAG_STOP_MS
    MDLOG_PID=""
    bytes=$(diag_output_bytes "$out")
    logged=$(diag_count_log_packets "$out" "$LOG_CODE" "$LOG_LENGTH") || logged=0
    # Write rate: the 0x115F record bytes on disk at the last growth over
    # the time from the traffic start to that growth. The partial block
    # flushed at the SIGINT is left out, as it has no write time of its
    # own. Without growth after the traffic the time is the whole traffic
    # time, so the rate is then a lower bound.
    bps=$((block_pk * LOG_LENGTH * 1000 / (traffic_ms + drain_ms > 0 ? traffic_ms + drain_ms : 1)))
    loss_pct=$(awk -v s="$SENT" -v l="$logged" 'BEGIN { if (s > 0) printf "%.3f\n", (s - l) * 100 / s; else print "-" }')
    status=PASS
    if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
        test_result_record FAIL "sample $s: $DIAG_ROUTER_GONE between the traffic start and the end of the SIGINT stop, see its output above"
        ROUTER_PID=""
        ROUTER_OWNED=0
        status=FAIL
    elif [ "$t_rc" != 0 ]; then
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "sample $s: test_diag -s 2 -i $TRAFFIC_ITERATIONS did not finish cleanly (rc=$t_rc, 124 is its $((TRAFFIC_ITERATIONS * 5 + 30))s bound), so the sent count is not known"
        status=FAIL
    elif [ "$SENT" -le 0 ]; then
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "sample $s: test_diag sent no stress-test log packet ($DIAG_TRAFFIC_LOG_REFUSED of $DIAG_TRAFFIC_LOG_REQUESTS log requests refused with 'Unable to get test handle' over $DIAG_TRAFFIC_ATTEMPTS runs), so the sample has no loss to measure"
        status=FAIL
    elif [ "$q_rc" -ne 0 ]; then
        test_result_record FAIL "sample $s: the diag_mdlog output still grew ${DRAIN_TIMEOUT}s after the traffic ended ($DIAG_OUTPUT_BYTES bytes), so the queue did not drain"
        status=FAIL
    elif [ "$stop_rc" -ne 0 ]; then
        test_result_record FAIL "sample $s: diag_mdlog did not stop on SIGINT (rc=$stop_rc), so its last block was not flushed"
        status=FAIL
    elif [ "$stop_ms" = - ]; then
        log_file_tail_with_label diag_mdlog "$s_log" 80
        test_result_record FAIL "sample $s: diag_mdlog exited on its own after the traffic, before the SIGINT stop, see its output above"
        status=FAIL
    elif [ "$logged" -eq 0 ]; then
        log_file_tail_with_label diag_mdlog "$s_log" 80
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        first=$(find "$out" -type f ! -name '*.xml' 2>/dev/null | sort | head -n 1)
        [ -n "$first" ] && log_info "[DLK-HEAD] $first: $(od -An -v -tx1 -N 64 "$first" 2>/dev/null | tr -s ' \n' ' ')"
        test_result_record FAIL "sample $s: none of the $SENT stress-test log packets (0x$LOG_CODE) reached the diag_mdlog output ($bytes bytes written), so the all-masks file did not enable them or the session logged nothing"
        status=FAIL
    elif [ "$logged" -gt "$SENT" ]; then
        test_result_record FAIL "sample $s: $logged stress-test log packets counted, more than the $SENT test_diag sent, so packets were duplicated or another test_diag client ran during the sample"
        status=FAIL
    fi
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$s" "$REQUESTED" "$SENT" "$logged" "$loss_pct" "$bytes" "$traffic_ms" "$drain_ms" "$bps" "$stop_ms" "$status" >>"$CSV"
    log_info "[DLK-SAMPLE] sample $s: $logged of $SENT log packets sent were logged (loss ${loss_pct}%; $REQUESTED requested, $DIAG_TRAFFIC_LOG_REFUSED of $DIAG_TRAFFIC_LOG_REQUESTS log requests refused by test_diag), $bytes bytes, ${traffic_ms} ms of traffic, last growth ${drain_ms} ms after it ($block_pk packets in blocks by then, $bps bytes/s of 0x$LOG_CODE records), SIGINT to exit ${stop_ms} ms"
    # A failed sample keeps its output for the evidence.
    [ "$status" = PASS ] || break
    rm -rf "$out"
    s=$((s + 1))
done
if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
    test_result_record FAIL "after the samples: $DIAG_ROUTER_GONE, see its output above"
    ROUTER_PID=""
    ROUTER_OWNED=0
fi
log_info "[DLK-CSV] $CSV"
log_file_with_label DLK-CSV "$CSV" 100

# kpi_summary <column> <label>
# Print "<count> <min> <median> <max>" of a CSV column over the PASS rows.
kpi_summary() {
    awk -F ',' -v c="$1" 'NR > 1 && $11 == "PASS" { print $c }' "$CSV" >"$RESULT_DIR/kpi_$2.txt"
    numeric_min_median_max "$RESULT_DIR/kpi_$2.txt"
}

# kpi_goal <label> <median> <max|min> <goal> <option>
# Record whether a median met an optional --max-*/--min-* goal.
kpi_goal() {
    [ -n "$4" ] || return 0
    if awk -v v="$2" -v g="$4" -v d="$3" 'BEGIN { exit !((d == "max" && v + 0 > g + 0) || (d == "min" && v + 0 < g + 0)) }'; then
        test_result_record FAIL "goal missed: median $1 $2, $5 $4"
    else
        test_result_record PASS "goal met: median $1 $2, $5 $4"
    fi
}

passed=$(awk -F ',' 'NR > 1 && $11 == "PASS"' "$CSV" | wc -l | tr -d ' ')
if [ "$passed" -eq "$SAMPLES" ]; then
    ls=$(kpi_summary 5 loss_pct)
    dr=$(kpi_summary 8 drain_ms)
    th=$(kpi_summary 9 bytes_per_s)
    sp=$(kpi_summary 10 stop_ms)
    log_info "[DLK-KPI] loss_pct count/min/median/max=$ls"
    log_info "[DLK-KPI] drain_ms count/min/median/max=$dr"
    log_info "[DLK-KPI] bytes_per_s count/min/median/max=$th"
    log_info "[DLK-KPI] stop_ms count/min/median/max=$sp"
    printf 'metric,count,min,median,max\nloss_pct,%s\ndrain_ms,%s\nbytes_per_s,%s\nstop_ms,%s\n' \
        "$(printf '%s' "$ls" | tr ' ' ',')" "$(printf '%s' "$dr" | tr ' ' ',')" \
        "$(printf '%s' "$th" | tr ' ' ',')" "$(printf '%s' "$sp" | tr ' ' ',')" \
        >"$RESULT_DIR/${TESTNAME}_summary.csv"
    log_file_with_label DLK-SUMMARY "$RESULT_DIR/${TESTNAME}_summary.csv" 10
    ls_med=$(printf '%s' "$ls" | awk '{ print $3 }')
    th_med=$(printf '%s' "$th" | awk '{ print $3 }')
    sp_med=$(printf '%s' "$sp" | awk '{ print $3 }')
    dr_med=$(printf '%s' "$dr" | awk '{ print $3 }')
    test_result_record PASS "$SAMPLES sessions measured: packet loss % median $ls_med, drain after the traffic ms median $dr_med, bytes/s median $th_med, SIGINT-to-exit ms median $sp_med"
    kpi_goal "packet loss (%)" "$ls_med" max "$MAX_LOSS_PCT" --max-loss-pct
    kpi_goal "throughput (bytes/s)" "$th_med" min "$MIN_BYTES_PER_S" --min-bytes-per-s
    kpi_goal "SIGINT-to-exit (ms)" "$sp_med" max "$MAX_STOP_MS" --max-stop-ms
fi
test_result_finish
