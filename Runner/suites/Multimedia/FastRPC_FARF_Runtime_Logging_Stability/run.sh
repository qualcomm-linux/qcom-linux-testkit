#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Bounded repetition of the FARF mask file on/off cycle with resource health checks.
# Drives the FastRPC_FARF_Runtime_Logging runner repeatedly and judges every
# iteration from the .res it publishes.

INVOCATION_CWD="$PWD"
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

TESTNAME="FastRPC_FARF_Runtime_Logging_Stability"
ITERATIONS="${ITERATIONS:-10}"
DOMAIN_NAME="${DOMAIN_NAME:-}"
PD_MODE="${PD_MODE:-both}"
BIN_DIR="${BIN_DIR:-/usr/bin}"
DEADLINE="${DEADLINE:-900}"   # total budget (s) over all iterations
TIMEOUT="${TIMEOUT:-120}"
SETTLE="${SETTLE:-2}"
FARF_NAME="${FARF_NAME:-fastrpc_test.farf}"
FARF_CONTENT="${FARF_CONTENT:-0x1f}"
FARF_PATTERN="${FARF_PATTERN:-}"          # empty: functional runner default
MAX_FDS_GROWTH="${MAX_FDS_GROWTH:-8}"          # daemon fds, after warm-up
MAX_THREADS_GROWTH="${MAX_THREADS_GROWTH:-8}"  # daemon threads, after warm-up
ARG_ERROR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --iterations) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; ITERATIONS="$2"; shift 2 ;;
        --domain-name) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; DOMAIN_NAME="$2"; shift 2 ;;
        --pd-mode) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; PD_MODE="$2"; shift 2 ;;
        --bin-dir) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; BIN_DIR="$2"; shift 2 ;;
        --timeout) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; TIMEOUT="$2"; shift 2 ;;
        --settle) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; SETTLE="$2"; shift 2 ;;
        --farf-name) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; FARF_NAME="$2"; shift 2 ;;
        --farf-content) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; FARF_CONTENT="$2"; shift 2 ;;
        --farf-pattern) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; FARF_PATTERN="$2"; shift 2 ;;
        --max-fds-growth) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; MAX_FDS_GROWTH="$2"; shift 2 ;;
        --max-threads-growth) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; MAX_THREADS_GROWTH="$2"; shift 2 ;;
        --deadline) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; DEADLINE="$2"; shift 2 ;;
        --result-name) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; TESTNAME="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $0 [--iterations N] [--domain-name NAME] [--pd-mode MODE] [--bin-dir DIR] [--max-fds-growth N] [--max-threads-growth N] [--timeout S] [--settle S] [--farf-name N] [--farf-content C] [--farf-pattern ERE] [--deadline SEC] [--result-name NAME]" >&2
            exit 0 ;;
        *) ARG_ERROR="Unknown argument: $1"; break ;;
    esac
done
if ! test_result_valid_name "$TESTNAME"; then
    log_error "Invalid --result-name $TESTNAME"
    exit 1
fi
test_result_init "$TESTNAME" "$INVOCATION_CWD/$TESTNAME.res" || exit 1
if [ -n "$ARG_ERROR" ]; then
    test_result_finish FAIL "Invalid or incomplete argument: $ARG_ERROR"
fi
case "$ITERATIONS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--iterations requires a positive decimal, got '$ITERATIONS'" ;;
esac
for num in "$MAX_FDS_GROWTH" "$MAX_THREADS_GROWTH" "$TIMEOUT" "$SETTLE" "$DEADLINE"; do
    case "$num" in
        ''|*[!0-9]*) test_result_finish FAIL "numeric option requires a decimal, got '$num'" ;;
    esac
done
FUNC="$SCRIPT_DIR/../FastRPC_FARF_Runtime_Logging/run.sh"
if [ ! -f "$FUNC" ]; then
    test_result_finish FAIL "Functional runner missing: $FUNC"
fi
OUT_DIR=$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create diagnostics under CWD=$INVOCATION_CWD"
log_info "Tunables: ITERATIONS=$ITERATIONS DOMAIN_NAME=${DOMAIN_NAME:-all} PD_MODE=$PD_MODE BIN_DIR=$BIN_DIR MAX_FDS_GROWTH=$MAX_FDS_GROWTH MAX_THREADS_GROWTH=$MAX_THREADS_GROWTH TIMEOUT=$TIMEOUT DEADLINE=$DEADLINE SETTLE=$SETTLE FARF_NAME=$FARF_NAME FARF_CONTENT=$FARF_CONTENT"
trap 'test_result_finish FAIL "FastRPC_FARF_Runtime_Logging_Stability interrupted"' HUP INT TERM
# Seed a sane wall clock and let NTP settle once before the first iteration, so
# log timestamps are meaningful; durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020, log timestamps may read 1970"
wait_for_time_sync || log_info "Clock not synchronized (no time source or not yet synced), durations use the monotonic clock"

# one_iteration N: run the functional runner in its own directory
# Sets ITER_RESULT (PASS, FAIL, SKIP or NONE) and ITER_SECONDS.
RUN_T0=$(get_monotonic_seconds)
one_iteration() {
    oi_dir="$OUT_DIR/iter$1"
    mkdir -p "$oi_dir"
    oi_t0=$(get_monotonic_seconds)
    oi_left=$((DEADLINE - (oi_t0 - RUN_T0)))
    if [ "$oi_left" -le 0 ]; then
        ITER_RESULT=BUDGET
        ITER_SECONDS=0
        log_info "[FARF-ITER] iteration=$1 not started: ${DEADLINE}s total budget used up"
        return 0
    fi
    oi_extra=""
    [ -n "$DOMAIN_NAME" ] && oi_extra=" --domain-name $DOMAIN_NAME"
    [ -n "$FARF_PATTERN" ] && oi_extra="$oi_extra --farf-pattern \"$FARF_PATTERN\""
    log_info "[FARF-ITER] iteration=$1 running: (cd $oi_dir && TIME_SYNC_WAIT=0 sh $FUNC$oi_extra --pd-mode $PD_MODE --bin-dir $BIN_DIR --deadline $oi_left --timeout $TIMEOUT --settle $SETTLE --farf-name $FARF_NAME --farf-content $FARF_CONTENT) >$oi_dir/console.log"
    (
        cd "$oi_dir" || exit 1
        TIME_SYNC_WAIT=0 sh "$FUNC" ${DOMAIN_NAME:+--domain-name "$DOMAIN_NAME"} --pd-mode "$PD_MODE" --bin-dir "$BIN_DIR" \
            --deadline "$oi_left" --timeout "$TIMEOUT" --settle "$SETTLE" --farf-name "$FARF_NAME" --farf-content "$FARF_CONTENT" \
            ${FARF_PATTERN:+--farf-pattern "$FARF_PATTERN"}
    ) >"$oi_dir/console.log" 2>&1
    ITER_SECONDS=$(($(get_monotonic_seconds) - oi_t0))
    ITER_RESULT=NONE
    if [ -f "$oi_dir/FastRPC_FARF_Runtime_Logging.res" ]; then
        # verdict from the status field only, never from words in a reason
        ITER_RESULT=$(awk '$1 == "FastRPC_FARF_Runtime_Logging" && ($2 == "PASS" || $2 == "FAIL" || $2 == "SKIP") { print $2; exit }' "$oi_dir/FastRPC_FARF_Runtime_Logging.res")
        [ -n "$ITER_RESULT" ] || ITER_RESULT=NONE
    fi
    log_info "[FARF-ITER] iteration=$1 result=$ITER_RESULT seconds=$ITER_SECONDS"
}

# daemon_stats: "pids fds threads" summed over the FastRPC daemons
# (the processes that own the DSP sessions), "none 0 0" when none is running.
FARF_DAEMONS="adsprpcd cdsprpcd gdsprpcd sdsprpcd"
daemon_stats() {
    ds_pids=""
    ds_fds=0
    ds_thr=0
    for ds_name in $FARF_DAEMONS; do
        for ds_pid in $(pidof "$ds_name" 2>/dev/null); do
            ds_pids="$ds_pids$ds_name:$ds_pid,"
            ds_f=$(find "/proc/$ds_pid/fd" -type l 2>/dev/null | awk 'END { print NR }')
            ds_t=$(find "/proc/$ds_pid/task" -mindepth 1 -maxdepth 1 2>/dev/null | awk 'END { print NR }')
            ds_fds=$((ds_fds + ds_f))
            ds_thr=$((ds_thr + ds_t))
        done
    done
    echo "${ds_pids:-none} $ds_fds $ds_thr"
}

mem_kb() {
    awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null
}

KLOG_OK=1
dmesg >"$OUT_DIR/dmesg.start" 2>/dev/null || { KLOG_OK=0; : >"$OUT_DIR/dmesg.start"; }
BASE_STATS=""
ITER_MAX=0
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    # Start an iteration only when the rest of the budget holds the longest
    # one so far plus a quarter: an iteration cut short by the budget would
    # report the budget, not the target.
    if [ "$i" -gt 1 ]; then
        it_left=$((DEADLINE - ($(get_monotonic_seconds) - RUN_T0)))
        if [ "$it_left" -lt $((ITER_MAX + ITER_MAX / 4)) ]; then
            log_info "[FARF-ITER] stopping before iteration $i/$ITERATIONS: ${it_left}s of the ${DEADLINE}s budget left, the longest iteration took ${ITER_MAX}s"
            break
        fi
    fi
    one_iteration "$i"
    [ "$ITER_SECONDS" -gt "$ITER_MAX" ] && ITER_MAX="$ITER_SECONDS"
    case "$ITER_RESULT" in
        PASS) ;;
        SKIP)
            if [ "$i" -eq 1 ]; then
                tail -n 5 "$OUT_DIR/iter1/console.log" | while IFS= read -r l; do log_info "  | $l"; done
                it_reason=$(test_result_first_reason "$OUT_DIR/iter1/console.log" SKIP) || it_reason="no [SKIP] line in the iteration console"
                test_result_finish SKIP "FARF runtime logging not exercisable on this target: $it_reason (see $OUT_DIR/iter1/console.log)"
            fi
            it_reason=$(test_result_first_reason "$OUT_DIR/iter$i/console.log" SKIP) || it_reason="no [SKIP] line in the iteration console"
            test_result_finish FAIL "iteration $i/$ITERATIONS SKIPped after iteration 1 ran, the target state changed: $it_reason (see $OUT_DIR/iter$i/console.log)"
            ;;
        *)
            # every FAIL/SKIP verdict, the fastrpc_test output and the [FARF-ERR] error
            # excerpts of the client and journal the functional runner
            # printed for a failed run, then the end of the iteration console
            grep -E -e '\[(FAIL|SKIP)\]' -e '\[FASTRPC\]' -e '\[FARF-ERR\]' "$OUT_DIR/iter$i/console.log" | head -n 1200 | while IFS= read -r l; do log_info "  | $l"; done
            tail -n 20 "$OUT_DIR/iter$i/console.log" | while IFS= read -r l; do log_info "  | $l"; done
            case "$ITER_RESULT" in
                BUDGET) it_reason="not started, the ${DEADLINE}s budget was used up" ;;
                NONE) it_reason="the functional runner wrote no PASS, FAIL or SKIP to $OUT_DIR/iter$i/FastRPC_FARF_Runtime_Logging.res" ;;
                *) it_reason=$(test_result_first_reason "$OUT_DIR/iter$i/console.log" "$ITER_RESULT") || it_reason="no [$ITER_RESULT] line in the iteration console" ;;
            esac
            test_result_finish FAIL "first failing iteration $i/$ITERATIONS result=$ITER_RESULT: $it_reason (see $OUT_DIR/iter$i/console.log)"
            ;;
    esac
    cur_stats=$(daemon_stats)
    log_info "[FARF-HEALTH] iteration=$i daemons/fds/threads=$cur_stats MemAvailable_kB=$(mem_kb)"
    if [ -z "$BASE_STATS" ]; then
        # iteration 1 is the warm-up: daemons may start on demand
        BASE_STATS="$cur_stats"
        log_info "[FARF-HEALTH] baseline after warm-up: $BASE_STATS"
    fi
    i=$((i + 1))
done
DONE=$((i - 1))
if [ "$DONE" -lt 2 ]; then
    test_result_finish FAIL "only $DONE of $ITERATIONS iteration(s) fit in the ${DEADLINE}s budget (longest ${ITER_MAX}s), no repetition after the warm-up was measured: raise --deadline or narrow --domain-name"
fi
if [ "$DONE" -lt "$ITERATIONS" ]; then
    log_warn "[FARF-ITER] $DONE of $ITERATIONS iterations ran within the ${DEADLINE}s budget (longest ${ITER_MAX}s); raise --deadline for the full count"
fi
END_STATS=$(daemon_stats)
dmesg >"$OUT_DIR/dmesg.end" 2>/dev/null || { KLOG_OK=0; : >"$OUT_DIR/dmesg.end"; }
grep -Fxv -f "$OUT_DIR/dmesg.start" "$OUT_DIR/dmesg.end" >"$OUT_DIR/kernel-during-test.log" 2>/dev/null || : >"$OUT_DIR/kernel-during-test.log"
log_info "[FARF-HEALTH] baseline=$BASE_STATS end=$END_STATS (pids, fds, threads), MemAvailable_kB logged only: system-wide memory is not a leak gate"
b_pids=$(echo "$BASE_STATS" | awk '{print $1}')
b_fds=$(echo "$BASE_STATS" | awk '{print $2}')
b_thr=$(echo "$BASE_STATS" | awk '{print $3}')
e_pids=$(echo "$END_STATS" | awk '{print $1}')
e_fds=$(echo "$END_STATS" | awk '{print $2}')
e_thr=$(echo "$END_STATS" | awk '{print $3}')
if [ "$b_pids" = none ]; then
    log_warn "No FastRPC daemon process found at the baseline: daemon fd/thread/restart checks are not applicable on this target"
else
    if [ "$b_pids" != "$e_pids" ]; then
        test_result_finish FAIL "FastRPC daemon set changed during the run: $b_pids -> $e_pids (restart or crash)"
    fi
    if [ $((e_fds - b_fds)) -gt "$MAX_FDS_GROWTH" ]; then
        test_result_finish FAIL "FastRPC daemon open file descriptors grew from $b_fds to $e_fds over $DONE iterations, limit +$MAX_FDS_GROWTH"
    fi
    if [ $((e_thr - b_thr)) -gt "$MAX_THREADS_GROWTH" ]; then
        test_result_finish FAIL "FastRPC daemon threads grew from $b_thr to $e_thr over $DONE iterations, limit +$MAX_THREADS_GROWTH"
    fi
fi
KSCAN_ATTR='fastrpc|adsprpc|cdsprpc|remoteproc|rpmsg'
KSCAN_READ=$(awk 'END { print NR }' "$OUT_DIR/kernel-during-test.log" 2>/dev/null)
log_info "[FARF-KSCAN] parameters: source=dmesg lines present at the end and not at the start of the iterations ($OUT_DIR/dmesg.start, $OUT_DIR/dmesg.end), dmesg_readable=$KLOG_OK, lines_read=${KSCAN_READ:-0}, fault header rule=KERNEL_FAULT_HEADER_ERE, a fault block is counted when it names /$KSCAN_ATTR/, other fault blocks are logged as KERNEL-OTHER-FAULT and not counted"
if [ "$KLOG_OK" -ne 1 ]; then
    log_warn "[FARF-KSCAN] dmesg could not be read, kernel faults during the iterations were not checked"
    test_result_finish PASS "$DONE of $ITERATIONS FARF on/off iterations ran within the ${DEADLINE}s budget and passed, daemon fds $b_fds -> $e_fds, threads $b_thr -> $e_thr; kernel fault check unavailable (dmesg unreadable)"
fi
kernel_fault_report "$OUT_DIR/kernel-during-test.log" "$KSCAN_ATTR" "$OUT_DIR" "the FastRPC FARF cycle"
KSCAN_RC=$?
KSCAN_COUNTED=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-faults.log" 2>/dev/null) || KSCAN_COUNTED=0
KSCAN_OTHER=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-other-faults.log" 2>/dev/null) || KSCAN_OTHER=0
log_info "[FARF-KSCAN] summary: lines_read=${KSCAN_READ:-0} counted_fault_headers=$KSCAN_COUNTED not_counted_fault_headers=$KSCAN_OTHER"
case $KSCAN_RC in
    0)
        KSCAN_FIRST=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-faults.log" 2>/dev/null | cut -c1-200)
        test_result_finish FAIL "kernel fault attributed to FastRPC/remoteproc during the run, first counted line: ${KSCAN_FIRST:-see the KERNEL-FAULT lines} (see $OUT_DIR/kernel-faults.log)"
        ;;
    2)
        test_result_finish PASS "$DONE of $ITERATIONS FARF on/off iterations ran within the ${DEADLINE}s budget and passed, daemon fds $b_fds -> $e_fds, threads $b_thr -> $e_thr; kernel fault check unavailable ($OUT_DIR/kernel-during-test.log unreadable)"
        ;;
esac
test_result_finish PASS "$DONE of $ITERATIONS FARF on/off iterations ran within the ${DEADLINE}s budget and passed, daemon fds $b_fds -> $e_fds, threads $b_thr -> $e_thr, no kernel fault attributed to FastRPC/remoteproc in ${KSCAN_READ:-0} new dmesg lines"
