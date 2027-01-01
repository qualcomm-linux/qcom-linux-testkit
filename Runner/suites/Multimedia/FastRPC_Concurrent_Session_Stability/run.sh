#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC concurrent session stability: ITERATIONS rounds (or DURATION seconds) of
# overlapping sessions on one DSP domain, alternating signed and unsigned PD, with
# a pass check on every round and resource health across the run.

INVOCATION_CWD="$PWD"

# ---------- Repo env + helpers ----------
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
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc_session.sh"

SUITE_NAME="FastRPC_Concurrent_Session_Stability"
TESTNAME="$SUITE_NAME" # testcase reported, set with --result-name

test_path=$(find_test_case_by_name "$SUITE_NAME")
cd "$test_path" || exit 1

# --- Tunables (override via env or CLI) ----------------------------------------
ITERATIONS="${ITERATIONS:-30}" # rounds, 0 only together with --duration
DURATION="${DURATION:-0}" # stop after this many seconds, 0 for no time limit
SESSIONS="${SESSIONS:-auto}" # concurrent sessions per round, auto = the enabled compute-cb nodes of the domain less one for its daemon; a number is capped by them
WARMUP="${WARMUP:-3}" # rounds before the resource trend starts
LEAK_LIMIT_KB="${LEAK_LIMIT_KB:-32768}" # steady kernel memory growth over the run that fails (kB)
DOMAIN_NAME="${DOMAIN_NAME:-}" # domain to test, adsp or cdsp, empty selects the first runnable one
DEADLINE="${DEADLINE:-600}" # time budget of the whole run (s), no new round starts after it, 0 for none
TIMEOUT="${TIMEOUT:-60}" # bound of each fastrpc_test session (s)
BIN_DIR="${BIN_DIR:-/usr/bin}" # directory containing fastrpc_test

usage() {
    cat >&2 <<EOF
Usage: $0 [options]
  --iterations N   rounds, 0 only together with --duration (default: $ITERATIONS)
  --duration N   stop after this many seconds, 0 for no time limit (default: $DURATION)
  --sessions N|auto concurrent sessions per round (default: $SESSIONS, the enabled compute-cb nodes less one left for the daemon; a number is capped by them)
  --warmup N   rounds before the resource trend starts (default: $WARMUP)
  --leak-limit-kb N   steady kernel memory growth over the run that fails (kB) (default: $LEAK_LIMIT_KB)
  --domain-name VAL   domain to test, adsp or cdsp, empty selects the first runnable one (default: $DOMAIN_NAME)
  --deadline N  time budget of the whole run in seconds, no new round starts after it, 0 for none (default: $DEADLINE)
  --timeout N   bound of each fastrpc_test session (s) (default: $TIMEOUT)
  --bin-dir VAL   directory containing fastrpc_test (default: $BIN_DIR)
  --result-name NAME  Testcase to report and result file name (default: $SUITE_NAME)
Options other than --result-name can also be set through the variable named
after them in capitals, e.g. ITERATIONS=20. Command-line options win.
EOF
}

ARG_ERROR=""

require_value() {
    if [ "$2" -lt 2 ]; then
        ARG_ERROR="Missing value for $1"
        return 1
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --iterations)
            require_value "$1" $# || break
            ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            require_value "$1" $# || break
            DURATION="$2"
            shift 2
            ;;
        --sessions)
            require_value "$1" $# || break
            SESSIONS="$2"
            shift 2
            ;;
        --warmup)
            require_value "$1" $# || break
            WARMUP="$2"
            shift 2
            ;;
        --leak-limit-kb)
            require_value "$1" $# || break
            LEAK_LIMIT_KB="$2"
            shift 2
            ;;
        --domain-name)
            require_value "$1" $# || break
            DOMAIN_NAME="$2"
            shift 2
            ;;
        --deadline)
            require_value "$1" $# || break
            DEADLINE="$2"
            shift 2
            ;;
        --timeout)
            require_value "$1" $# || break
            TIMEOUT="$2"
            shift 2
            ;;
        --bin-dir)
            require_value "$1" $# || break
            BIN_DIR="$2"
            shift 2
            ;;
        --result-name)
            require_value "$1" $# || break
            TESTNAME="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            ARG_ERROR="Unknown argument: $1"
            break
            ;;
    esac
done

if ! test_result_valid_name "$TESTNAME"; then
    log_error "Invalid --result-name $TESTNAME, use letters, digits and '_', '.', ':' or '-'"
    exit 1
fi
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

log_info "------------------- Starting $TESTNAME Testcase ----------------------------"

if [ -n "$ARG_ERROR" ]; then
    log_fail "$ARG_ERROR"
    usage
    test_result_finish FAIL "Invalid or incomplete argument: $ARG_ERROR"
fi

# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=fcs_cleanup_children
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

fcs_check_count --iterations "$ITERATIONS" 0 100000
fcs_check_count --duration "$DURATION" 0 86400
[ "$SESSIONS" = auto ] || fcs_check_count --sessions "$SESSIONS" 2 64
fcs_check_count --warmup "$WARMUP" 0 1000
fcs_check_count --leak-limit-kb "$LEAK_LIMIT_KB" 0 100000000
fcs_check_count --timeout "$TIMEOUT" 1 3600
fcs_check_count --deadline "$DEADLINE" 0 86400
if [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations 0 needs a --duration, the run would not end"
fi

log_info "Tunables: ITERATIONS=$ITERATIONS DURATION=$DURATION SESSIONS=$SESSIONS WARMUP=$WARMUP LEAK_LIMIT_KB=$LEAK_LIMIT_KB DOMAIN_NAME=$DOMAIN_NAME DEADLINE=$DEADLINE TIMEOUT=$TIMEOUT BIN_DIR=$BIN_DIR"

fcs_prereq "$BIN_DIR" "$INVOCATION_CWD/results/$TESTNAME" "$TIMEOUT"
fcs_deadline_set "$DEADLINE"

fcs_select_domain "$DOMAIN_NAME"
n=$(fcs_effective_sessions "$FCS_DOMAIN" "$SESSIONS" 1)
if [ "$n" -lt 2 ]; then
    test_result_finish SKIP "$(domain_to_name "$FCS_DOMAIN") leaves $n compute-cb node for the test sessions (compute-cb line above: the banks the DT enables, less the daemon's with auto), two overlapping sessions need two"
fi
pds=$(domain_supported_pds "$FCS_DOMAIN")
if [ -z "$pds" ]; then
    test_result_finish SKIP "$(domain_to_name "$FCS_DOMAIN") reports no supported protection domain"
fi
npd=$(printf '%s\n' "$pds" | awk '{ print NF }')
series="$FCS_OUT/resources.series"
: >"$series"
start=$(get_monotonic_seconds)
i=1
while :; do
    if [ "$ITERATIONS" -gt 0 ] && [ "$i" -gt "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - start)) -ge "$DURATION" ]; then
        break
    fi
    if fcs_deadline_hit; then
        log_info "time budget of ${DEADLINE}s used up after $((i - 1)) iteration(s)"
        break
    fi
    pd=$(printf '%s\n' "$pds" | awk -v k=$(((i - 1) % npd + 1)) '{ print $k }')
    if ! fcs_round "iter$i" "$(fcs_specs "$FCS_DOMAIN" "$n" "$pd")" "$n" 1; then
        test_result_finish FAIL "iteration $i failed (pd=$pd, $n sessions): $FCS_ROUND_REASON, see $FCS_OUT/iter$i"
    fi
    procs=$(fcs_count_processes)
    if [ "$procs" -ne 0 ]; then
        test_result_finish FAIL "iteration $i: $procs fastrpc_test process(es) still alive after the round"
    fi
    snap=$(system_resource_snapshot)
    log_info "[FCS-RES] iter=$i $snap"
    if [ "$i" -gt "$WARMUP" ]; then
        printf '%s %s\n' "$i" "$snap" >>"$series"
    fi
    i=$((i + 1))
done
done_iters=$((i - 1))
log_info "Completed $done_iters iteration(s) in $(($(get_monotonic_seconds) - start)) s"
elapsed=$(($(get_monotonic_seconds) - start))
short=0
if [ "$ITERATIONS" -gt 0 ] && [ "$done_iters" -lt "$ITERATIONS" ] && { [ "$DURATION" -eq 0 ] || [ "$elapsed" -lt "$DURATION" ]; }; then
    short=1
elif [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -gt 0 ] && [ "$elapsed" -lt "$DURATION" ]; then
    short=1
fi
if [ "$short" -eq 1 ]; then
    test_result_record SKIP "truncated run: $done_iters iteration(s) in ${elapsed}s completed before the ${DEADLINE}s time budget ended (requested ITERATIONS=$ITERATIONS DURATION=$DURATION), all completed rounds passed, raise DEADLINE or lower ITERATIONS/DURATION"
else
    test_result_record PASS "$done_iters iteration(s) of $n overlapping sessions passed with no leaked descriptor, hung process, kernel fault or DSP restart"
fi

samples=$(awk 'END { print NR }' "$series")
if [ "$samples" -lt 3 ]; then
    test_result_record SKIP "resource trend needs 3 samples after the $WARMUP warm-up round(s), got $samples"
else
    for counter in kernel_kb sunreclaim_kb; do
        trend=$(system_resource_trend_growth "$counter" "$series" "$LEAK_LIMIT_KB" iteration)
        trc=$?
        log_info "[FCS-TREND] $counter: $trend (limit ${LEAK_LIMIT_KB} kB)"
        case "$trc" in
            0) test_result_record PASS "$counter shows no steady growth over $samples samples" ;;
            1) test_result_record FAIL "$counter grows steadily across the run: $trend, limit ${LEAK_LIMIT_KB} kB, series $series" ;;
            *) test_result_record SKIP "$counter trend not evaluable (status $trc) from $samples samples" ;;
        esac
    done
fi
test_result_finish
