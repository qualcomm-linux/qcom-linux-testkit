#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Measured wall time of the FARF on/off cycle with median/min/max in results/<name>.csv.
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

TESTNAME="FastRPC_FARF_Runtime_Logging_KPI"
ITERATIONS="${ITERATIONS:-6}"
DOMAIN_NAME="${DOMAIN_NAME:-}"
PD_MODE="${PD_MODE:-both}"
BIN_DIR="${BIN_DIR:-/usr/bin}"
DEADLINE="${DEADLINE:-900}"   # total budget (s) over all iterations
TIMEOUT="${TIMEOUT:-120}"
SETTLE="${SETTLE:-2}"
FARF_NAME="${FARF_NAME:-fastrpc_test.farf}"
FARF_CONTENT="${FARF_CONTENT:-0x1f}"
FARF_PATTERN="${FARF_PATTERN:-}"          # empty: functional runner default
MAX_TXN_MS="${MAX_TXN_MS:-}"   # optional goal: median fastrpc_test transaction ms with the .farf file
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
        --max-txn-ms) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; MAX_TXN_MS="$2"; shift 2 ;;
        --deadline) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; DEADLINE="$2"; shift 2 ;;
        --result-name) [ $# -ge 2 ] || { ARG_ERROR="Missing value for $1"; break; }; TESTNAME="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $0 [--iterations N] [--domain-name NAME] [--pd-mode MODE] [--bin-dir DIR] [--max-txn-ms MS] [--timeout S] [--settle S] [--farf-name N] [--farf-content C] [--farf-pattern ERE] [--deadline SEC] [--result-name NAME]" >&2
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
case "$MAX_TXN_MS" in
    ''|*[!0-9]*) [ -z "$MAX_TXN_MS" ] || test_result_finish FAIL "--max-txn-ms requires decimal milliseconds, got '$MAX_TXN_MS'" ;;
esac
for num in "$TIMEOUT" "$SETTLE" "$DEADLINE"; do
    case "$num" in
        ''|*[!0-9]*) test_result_finish FAIL "--timeout and --settle require decimal seconds, got '$num'" ;;
    esac
done
FUNC="$SCRIPT_DIR/../FastRPC_FARF_Runtime_Logging/run.sh"
if [ ! -f "$FUNC" ]; then
    test_result_finish FAIL "Functional runner missing: $FUNC"
fi
OUT_DIR=$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create diagnostics under CWD=$INVOCATION_CWD"
log_info "Tunables: ITERATIONS=$ITERATIONS DOMAIN_NAME=${DOMAIN_NAME:-all} PD_MODE=$PD_MODE BIN_DIR=$BIN_DIR MAX_TXN_MS=${MAX_TXN_MS:-none} TIMEOUT=$TIMEOUT DEADLINE=$DEADLINE SETTLE=$SETTLE FARF_NAME=$FARF_NAME FARF_CONTENT=$FARF_CONTENT"
trap 'test_result_finish FAIL "FastRPC_FARF_Runtime_Logging_KPI interrupted"' HUP INT TERM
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

# txn_ms_sum KIND DIR: sum of the fastrpc_test transaction times (ms) of KIND
# (baseline, farf, removed) over every domain/PD of one iteration; a missing or
# non-numeric time makes the measurement invalid (prints "invalid").
txn_ms_sum() {
    tm_sum=0
    tm_n=0
    for tm_f in $(find "$2" -name "$1.ms" 2>/dev/null | sort); do
        tm_v=$(cat "$tm_f" 2>/dev/null)
        case "$tm_v" in
            ''|*[!0-9]*) echo invalid; return 0 ;;
        esac
        tm_sum=$((tm_sum + tm_v))
        tm_n=$((tm_n + 1))
    done
    if [ "$tm_n" -eq 0 ]; then
        echo invalid
        return 0
    fi
    echo "$tm_sum"
}

# stat_of LIST: prints "min median max" of the numbers in LIST (one per line)
stat_of() {
    printf '%s\n' "$1" | awk 'NF' | sort -n | awk '{ a[NR] = $1 } END { print a[1], a[int((NR + 1) / 2)], a[NR] }'
}

SAMPLES_BASE=""
SAMPLES_FARF=""
SAMPLES_OVH=""
log_info "[FARF-KPI] table: iteration baseline_ms farf_ms overhead_ms (fastrpc_test transactions only, summed over domains/PDs)"
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    one_iteration "$i"
    if [ "$ITER_RESULT" = SKIP ] && [ "$i" -eq 1 ]; then
        it_reason=$(test_result_first_reason "$OUT_DIR/iter1/console.log" SKIP) || it_reason="no [SKIP] line in the iteration console"
        test_result_finish SKIP "FARF runtime logging not exercisable on this target: $it_reason (see $OUT_DIR/iter1/console.log)"
    fi
    if [ "$ITER_RESULT" != PASS ]; then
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
        test_result_finish FAIL "invalid measurement: iteration $i/$ITERATIONS result=$ITER_RESULT: $it_reason (see $OUT_DIR/iter$i/console.log)"
    fi
    tb=$(txn_ms_sum baseline "$OUT_DIR/iter$i")
    tf=$(txn_ms_sum farf "$OUT_DIR/iter$i")
    if [ "$tb" = invalid ] || [ "$tf" = invalid ]; then
        test_result_finish FAIL "invalid measurement: iteration $i has no transaction time files under $OUT_DIR/iter$i"
    fi
    to=$((tf - tb))
    log_info "[FARF-KPI] iteration=$i baseline_ms=$tb farf_ms=$tf overhead_ms=$to$([ "$i" -eq 1 ] && [ "$ITERATIONS" -gt 1 ] && echo ' (warm-up, not sampled)')"
    # iteration 1 is the warm-up and is not sampled
    if [ "$i" -gt 1 ] || [ "$ITERATIONS" -eq 1 ]; then
        SAMPLES_BASE="$SAMPLES_BASE
$tb"
        SAMPLES_FARF="$SAMPLES_FARF
$tf"
        SAMPLES_OVH="$SAMPLES_OVH
$to"
    fi
    i=$((i + 1))
done
N=$(printf '%s\n' "$SAMPLES_FARF" | awk 'NF' | awk 'END { print NR }')
ST=$(stat_of "$SAMPLES_BASE")
B_MIN=$(echo "$ST" | awk '{print $1}')
B_MED=$(echo "$ST" | awk '{print $2}')
B_MAX=$(echo "$ST" | awk '{print $3}')
ST=$(stat_of "$SAMPLES_FARF")
F_MIN=$(echo "$ST" | awk '{print $1}')
F_MED=$(echo "$ST" | awk '{print $2}')
F_MAX=$(echo "$ST" | awk '{print $3}')
ST=$(stat_of "$SAMPLES_OVH")
O_MIN=$(echo "$ST" | awk '{print $1}')
O_MED=$(echo "$ST" | awk '{print $2}')
O_MAX=$(echo "$ST" | awk '{print $3}')
mkdir -p "$INVOCATION_CWD/results"
{
    echo "metric,unit,samples,min,median,max,warmup_iterations"
    echo "fastrpc_test_transaction_without_farf,ms,$N,$B_MIN,$B_MED,$B_MAX,1"
    echo "fastrpc_test_transaction_with_farf,ms,$N,$F_MIN,$F_MED,$F_MAX,1"
    echo "farf_logging_overhead,ms,$N,$O_MIN,$O_MED,$O_MAX,1"
} >"$INVOCATION_CWD/results/$TESTNAME.csv"
log_info "[FARF-KPI] workload=fastrpc_test transaction with and without $FARF_NAME, overlay build, samples=$N unit=ms"
log_file_with_label KPI "$INVOCATION_CWD/results/$TESTNAME.csv"
if [ -n "$MAX_TXN_MS" ] && [ "$F_MED" -gt "$MAX_TXN_MS" ]; then
    test_result_finish FAIL "median transaction time with FARF ${F_MED}ms exceeds the goal ${MAX_TXN_MS}ms (min=$F_MIN max=$F_MAX samples=$N)"
fi
test_result_finish PASS "FARF transaction time median=${F_MED}ms (without file ${B_MED}ms, overhead ${O_MED}ms) over $N samples"
