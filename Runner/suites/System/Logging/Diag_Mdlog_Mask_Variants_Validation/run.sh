#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Functional: every diag_mdlog mask mode its source supports: the default
# mask file, -f, -l, and empty, unframed and missing mask files, each
# starting or falling back as libdiag documents, reflected in the output.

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

TESTNAME="Diag_Mdlog_Mask_Variants_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

SETTLE_SECONDS=2
TRAFFIC_ITERATIONS=10
STOP_TIMEOUT=10
KEEP_LOGS=0
DEFAULT_MASK=/sdcard/diag_logs/Diag.cfg

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --settle-seconds S      Seconds after start before the traffic and after it before the size check, 1-60, default: 2" \
        "  --traffic-iterations N  test_diag -i value per variant, 2-1000, default: 10" \
        "  --stop-timeout S        Seconds diag_mdlog gets to exit on SIGINT, 1-120, default: 10" \
        "  --keep-logs 0|1         Keep the diag output, default: 0" \
        "  -h, --help"
}

PARSE_ERROR=""
while [ "$#" -gt 0 ] && [ -z "$PARSE_ERROR" ]; do
    case "$1" in
        --settle-seconds|--traffic-iterations|--stop-timeout|--keep-logs)
            if [ "$#" -lt 2 ]; then
                PARSE_ERROR="$1 needs a value"
                break
            fi
            case "$1" in
                --settle-seconds) SETTLE_SECONDS=$2 ;;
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
is_decimal_in_range "$SETTLE_SECONDS" 1 60 || test_result_finish FAIL "$TESTNAME FAIL: --settle-seconds must be an integer from 1 to 60, got '$SETTLE_SECONDS'"
is_decimal_in_range "$TRAFFIC_ITERATIONS" 2 1000 || test_result_finish FAIL "$TESTNAME FAIL: --traffic-iterations must be an integer from 2 to 1000 (the valid variants need one of them logged), got '$TRAFFIC_ITERATIONS'"
is_decimal_in_range "$STOP_TIMEOUT" 1 120 || test_result_finish FAIL "$TESTNAME FAIL: --stop-timeout must be an integer from 1 to 120, got '$STOP_TIMEOUT'"
case "$KEEP_LOGS" in
    0|1) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --keep-logs must be 0 or 1, got '$KEEP_LOGS'" ;;
esac

RESULT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory below $SCRIPT_DIR/results"
chmod 0755 "$RESULT_DIR" 2>/dev/null || true
TRAFFIC_LOG="$RESULT_DIR/test_diag.log"
ROUTER_LOG="$RESULT_DIR/diag_router.log"
TABLE="$RESULT_DIR/variants.tsv"
MDLOG_PID=""
ROUTER_PID=""
ROUTER_OWNED=0

cleanup() {
    if [ -n "$MDLOG_PID" ]; then
        diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT" || true
        MDLOG_PID=""
    fi
    if [ "$ROUTER_OWNED" = 1 ]; then
        diag_stop_router_pid "$ROUTER_PID" "$STOP_TIMEOUT" || true
        ROUTER_OWNED=0
    fi
    if [ "$KEEP_LOGS" != 1 ]; then
        # Output directories only; the diag_mdlog console logs stay.
        for c_dir in "$RESULT_DIR"/variant_*; do
            [ -d "$c_dir" ] && rm -rf "$c_dir"
        done
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal"' HUP INT TERM

# run_variant <name> <extra-arg>...
# One session: start diag_mdlog with the variant's mask options, send the
# same test_diag traffic, stop it on SIGINT. Sets V_ALIVE (1 when it was
# still running at the stop), V_STOP_RC, V_RUN (bytes on disk before the
# stop), V_BYTES (bytes after the stop), V_PACKETS (test_diag stress-test
# log packets in the output), V_SENT (the stress-test log packets test_diag
# sent: the log requests it did not refuse, x 256) and V_LOG. libdiag writes in 140 KB
# blocks and its SIGINT handler writes the rest, so V_BYTES is the
# session's whole output.
run_variant() {
    rv_name=$1
    shift
    rv_dir="$RESULT_DIR/variant_$rv_name"
    V_LOG="$rv_dir.log"
    V_ALIVE=0
    V_STOP_RC=-
    V_BYTES=0
    V_RUN=0
    V_PACKETS=0
    V_SENT=0
    diag_start_mdlog_session normal "$rv_dir" "$V_LOG" "$@" || return 1
    MDLOG_PID=$DIAG_LAST_PID
    sleep "$SETTLE_SECONDS"
    diag_traffic_generate "$TRAFFIC_ITERATIONS" "$TRAFFIC_LOG" $((TRAFFIC_ITERATIONS * 5 + 30)) ||
        log_warn "$rv_name: test_diag rc=$DIAG_TRAFFIC_RC"
    V_SENT=$DIAG_TRAFFIC_LOG_SENT
    sleep "$SETTLE_SECONDS"
    V_RUN=$(diag_output_bytes "$rv_dir")
    if diag_pid_alive "$MDLOG_PID"; then
        V_ALIVE=1
        diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT"
        V_STOP_RC=$?
    else
        wait "$MDLOG_PID" 2>/dev/null || true
    fi
    MDLOG_PID=""
    V_BYTES=$(diag_output_bytes "$rv_dir")
    V_PACKETS=$(diag_count_log_packets "$rv_dir" 115f 524) || V_PACKETS=0
    # The router first: a variant result after its death says nothing
    # about the mask options, and every later variant needs it.
    if ! diag_router_check_alive "$ROUTER_PID" "$ROUTER_OWNED" "$ROUTER_LOG" "$RESULT_DIR/router" "$KMARK"; then
        log_file_tail_with_label "diag_mdlog $rv_name" "$V_LOG" 80
        ROUTER_PID=""
        ROUTER_OWNED=0
        test_result_finish FAIL "$TESTNAME FAIL: $rv_name: $DIAG_ROUTER_GONE during this variant session, see its output above"
    fi
    log_info "[DMV-VARIANT] $rv_name: diag_mdlog $* alive_until_stop=$V_ALIVE stop_rc=$V_STOP_RC bytes_before_stop=$V_RUN bytes_after_stop=$V_BYTES log_packets_0x115f=$V_PACKETS sent_0x115f=$V_SENT"
    log_file_tail_with_label "diag_mdlog $rv_name" "$V_LOG" 80
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$rv_name" "$V_ALIVE" "$V_STOP_RC" "$V_RUN" "$V_BYTES" "$V_PACKETS" >>"$TABLE"
    return 0
}

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[DMV-POLICY] settle=${SETTLE_SECONDS}s traffic_iterations=$TRAFFIC_ITERATIONS default_mask=$DEFAULT_MASK evidence=$RESULT_DIR"
diag_mdlog_preflight test_diag
case $? in
    0) ;;
    2) test_result_finish SKIP "$TESTNAME SKIP: $DIAG_PREFLIGHT_REASON" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: $DIAG_PREFLIGHT_REASON" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed find wc sort od; then
    test_result_finish SKIP "$TESTNAME SKIP: the run needs image-provided awk, grep, sed, find, wc, sort and od"
fi
ensure_reasonable_clock || log_warn "The system clock could not be seeded"
wait_for_time_sync 30 || log_warn "The clock is not synchronized"
log_info "[DMV-TOOL] diag_mdlog=$DIAG_MDLOG_PATH test_diag=$(command -v test_diag) kernel=$(uname -r)"
diag_router_acquire "$ROUTER_LOG"
case $? in
    0)
        ROUTER_PID=$DIAG_ROUTER_PID
        ROUTER_OWNED=$DIAG_ROUTER_OWNED
        log_info "[DMV-ROUTER] diag-router pid=$ROUTER_PID owned=$ROUTER_OWNED"
        ;;
    2) test_result_finish FAIL "$TESTNAME FAIL: diag-router is neither running nor installed; libdiag RDEPENDS on diag-router, so the image misses it" ;;
    *)
        log_file_with_label diag-router "$ROUTER_LOG" 40
        test_result_finish FAIL "$TESTNAME FAIL: the diag-router this run started exited within 5 s, see its output above"
        ;;
esac

VALID="$RESULT_DIR/all_masks.cfg"
EMPTY="$RESULT_DIR/empty.cfg"
UNFRAMED="$RESULT_DIR/unframed.cfg"
MISSING="$RESULT_DIR/missing.cfg"
LIST="$RESULT_DIR/mask_list.txt"
NOLOG="$RESULT_DIR/nolog_mask.cfg"
if ! diag_write_mask_file "$VALID" all || ! diag_write_mask_file "$NOLOG" nolog ||
   ! diag_write_mask_file "$EMPTY" empty ||
   ! diag_write_mask_file "$UNFRAMED" unframed; then
    test_result_finish FAIL "$TESTNAME FAIL: cannot write the mask files below $RESULT_DIR"
fi
rm -f "$MISSING"
# For the kernel log of a router crash; empty when the log is unreadable.
KMARK=$(kernel_log_mark 2>/dev/null) || KMARK=""
# The -l list format: "<proc_type> <full path of the mask file>", 0 is MSM.
printf '0 %s\n' "$VALID" >"$LIST" && chmod 0644 "$LIST"
printf 'variant\talive\tstop_rc\tbytes_before_stop\tbytes_after_stop\tlog_packets\n' >"$TABLE"
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_SIZE=20
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_COUNT=10

# Invalid mask files first, so the masks they keep are the ones set before
# any valid mask file of this run. libdiag reports the read error, tries
# the default mask list and then logs with the masks set before start-up.
for v in empty unframed missing; do
    case "$v" in
        empty) f=$EMPTY ;;
        unframed) f=$UNFRAMED ;;
        *) f=$MISSING ;;
    esac
    if ! run_variant "$v" -f "$f"; then
        test_result_record FAIL "$v: cannot prepare the variant directory"
        continue
    fi
    if [ "$V_ALIVE" -ne 1 ]; then
        test_result_record FAIL "$v: diag_mdlog -f $f exited; its source logs on with the masks set before start-up after a mask read error"
    elif ! grep -qF "Error reading mask file" "$V_LOG"; then
        test_result_record FAIL "$v: diag_mdlog -f $f did not report 'Error reading mask file', see its output above"
    elif [ "$V_STOP_RC" != 0 ]; then
        test_result_record FAIL "$v: diag_mdlog did not stop on SIGINT (rc=$V_STOP_RC)"
    else
        reason=$(grep -E "can't open mask file|could not find valid commands|doesn't adhere to framing" "$V_LOG" | head -n 1)
        fallback=$(grep -E 'Running with masks that were set prior|Successfully read [1-9]' "$V_LOG" | head -n 1)
        test_result_record PASS "$v: diag_mdlog reported the bad mask file (${reason:-Error reading mask file}), kept running with the masks set before start-up (${fallback:-fallback line not printed}) until a SIGINT stop, $V_BYTES bytes written"
    fi
done

# Default mask: without -f or -l diag_mdlog reads $DEFAULT_MASK.
if [ -e "$DEFAULT_MASK" ]; then
    default_state="present ($(wc -c <"$DEFAULT_MASK" | tr -d ' ') bytes)"
else
    default_state="absent"
fi
if run_variant default; then
    if [ "$V_ALIVE" -ne 1 ] || [ "$V_STOP_RC" != 0 ]; then
        test_result_record FAIL "default: diag_mdlog without -f or -l did not keep logging until a SIGINT stop (alive=$V_ALIVE rc=$V_STOP_RC)"
    elif ! grep -qF "Default mask file being read" "$V_LOG"; then
        test_result_record FAIL "default: diag_mdlog without -f or -l did not report reading its default mask file $DEFAULT_MASK"
    else
        test_result_record PASS "default: diag_mdlog read its default mask file $DEFAULT_MASK ($default_state), wrote $V_BYTES bytes ($V_PACKETS stress-test log packets) and stopped on SIGINT"
    fi
else
    test_result_record FAIL "default: cannot prepare the variant directory"
fi

# clear_log_mask <label>
# Negative control before a valid mask variant: diag-router keeps masks
# across sessions, so a session with the nolog mask file clears the 0x115F
# log mask and must log none of the stress-test log packets. The next
# variant then logs them only if its own mask took effect.
clear_log_mask() {
    if ! run_variant "$1" -f "$NOLOG"; then
        test_result_record FAIL "$1: cannot prepare the variant directory"
    elif [ "$V_ALIVE" -ne 1 ] || [ "$V_STOP_RC" != 0 ]; then
        test_result_record FAIL "$1: diag_mdlog -f $NOLOG did not keep logging until a SIGINT stop (alive=$V_ALIVE rc=$V_STOP_RC)"
    elif grep -qF "Error reading mask file" "$V_LOG"; then
        test_result_record FAIL "$1: diag_mdlog could not read the nolog mask file $NOLOG, see its output above"
    elif [ "$V_SENT" -le 0 ]; then
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "$1: test_diag sent no stress-test log packet ($DIAG_TRAFFIC_LOG_REFUSED of $DIAG_TRAFFIC_LOG_REQUESTS log requests refused with 'Unable to get test handle' over $DIAG_TRAFFIC_ATTEMPTS runs), so the nolog control has nothing to keep out"
    elif [ "$V_PACKETS" -ne 0 ]; then
        test_result_record FAIL "$1: diag_mdlog -f with a log mask that enables no item still logged $V_PACKETS stress-test log packets (0x115F), so the log mask request did not take effect and the valid variants cannot prove theirs"
    else
        test_result_record PASS "$1: diag_mdlog -f with a log mask that enables no item logged none of the $V_SENT stress-test log packets test_diag sent, $V_BYTES bytes"
    fi
}

# Valid mask through -f and through a -l list: the traffic must be logged.
# Every log request test_diag accepts sends 256 stress-test log packets
# (0x115F), which only the log mask request of the all-masks file enables,
# so a variant that applied it logs at least one request of them. A run in
# which test_diag refused every log request is no evidence either way.
NEED_PACKETS=256
clear_log_mask nolog_before_file
if run_variant file -f "$VALID"; then
    if [ "$V_ALIVE" -ne 1 ] || [ "$V_STOP_RC" != 0 ]; then
        test_result_record FAIL "file: diag_mdlog -f $VALID did not keep logging until a SIGINT stop (alive=$V_ALIVE rc=$V_STOP_RC)"
    elif grep -qF "Error reading mask file" "$V_LOG"; then
        test_result_record FAIL "file: diag_mdlog could not read the all-masks file $VALID, see its output above"
    elif [ "$V_SENT" -le 0 ]; then
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "file: test_diag sent no stress-test log packet ($DIAG_TRAFFIC_LOG_REFUSED of $DIAG_TRAFFIC_LOG_REQUESTS log requests refused with 'Unable to get test handle' over $DIAG_TRAFFIC_ATTEMPTS runs), so the mask file cannot be judged"
    elif [ "$V_PACKETS" -lt "$NEED_PACKETS" ]; then
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "file: diag_mdlog -f with the all-masks file logged $V_PACKETS stress-test log packets (0x115F) of $V_SENT sent, below one request ($NEED_PACKETS), so the mask file did not take effect ($V_BYTES bytes written)"
    else
        test_result_record PASS "file: diag_mdlog -f with the all-masks file logged $V_PACKETS of $V_SENT sent stress-test log packets, $V_BYTES bytes"
    fi
else
    test_result_record FAIL "file: cannot prepare the variant directory"
fi
FILE_PACKETS=$V_PACKETS
clear_log_mask nolog_before_list
if run_variant list -l "$LIST"; then
    if [ "$V_ALIVE" -ne 1 ] || [ "$V_STOP_RC" != 0 ]; then
        test_result_record FAIL "list: diag_mdlog -l $LIST did not keep logging until a SIGINT stop (alive=$V_ALIVE rc=$V_STOP_RC)"
    elif ! grep -qE 'Successfully read [1-9][0-9]* files' "$V_LOG"; then
        test_result_record FAIL "list: diag_mdlog -l $LIST did not report reading the listed mask file, see its output above"
    elif [ "$V_SENT" -le 0 ]; then
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "list: test_diag sent no stress-test log packet ($DIAG_TRAFFIC_LOG_REFUSED of $DIAG_TRAFFIC_LOG_REQUESTS log requests refused with 'Unable to get test handle' over $DIAG_TRAFFIC_ATTEMPTS runs), so the mask file cannot be judged"
    elif [ "$V_PACKETS" -lt "$NEED_PACKETS" ]; then
        log_file_tail_with_label test_diag "$TRAFFIC_LOG" 20
        test_result_record FAIL "list: diag_mdlog -l with the all-masks file listed logged $V_PACKETS stress-test log packets (0x115F) of $V_SENT sent, below one request ($NEED_PACKETS), so the listed mask file did not take effect ($V_BYTES bytes written)"
    else
        test_result_record PASS "list: diag_mdlog -l read the listed mask file and logged $V_PACKETS of $V_SENT sent stress-test log packets, $V_BYTES bytes (-f logged $FILE_PACKETS)"
    fi
else
    test_result_record FAIL "list: cannot prepare the variant directory"
fi
log_file_with_label DMV-TABLE "$TABLE" 20
test_result_finish
