#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC concurrent sessions: several fastrpc_test processes, each its own remote
# session, run at the same time on one DSP domain (signed and unsigned PD), on
# every runnable domain at once, and beyond the compute context-bank count.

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

SUITE_NAME="FastRPC_Concurrent_Session_Concurrency"
TESTNAME="$SUITE_NAME" # testcase reported, set with --result-name

test_path=$(find_test_case_by_name "$SUITE_NAME")
cd "$test_path" || exit 1

# --- Tunables (override via env or CLI) ----------------------------------------
MODE="${MODE:-all}" # same-domain, cross-domain, oversubscribe or all
SESSIONS="${SESSIONS:-4}" # concurrent sessions per round, capped by the enabled compute-cb nodes
ITERATIONS="${ITERATIONS:-3}" # rounds per step
DOMAIN_NAME="${DOMAIN_NAME:-}" # domain to test, adsp or cdsp, empty selects the first runnable one
DEADLINE="${DEADLINE:-600}" # time budget of the whole run (s), no new round starts after it, 0 for none
TIMEOUT="${TIMEOUT:-60}" # bound of each fastrpc_test session (s)
BIN_DIR="${BIN_DIR:-/usr/bin}" # directory containing fastrpc_test

usage() {
    cat >&2 <<EOF
Usage: $0 [options]
  --mode VAL       same-domain, cross-domain, oversubscribe or all (default: $MODE)
  --sessions N     concurrent sessions per round, capped by the enabled compute-cb nodes (default: $SESSIONS)
  --iterations N   rounds per step (default: $ITERATIONS)
  --domain-name VAL domain to test, adsp or cdsp, empty selects the first runnable one (default: $DOMAIN_NAME)
  --deadline N  time budget of the whole run in seconds, no new round starts after it, 0 for none (default: $DEADLINE)
  --timeout N      bound of each fastrpc_test session (s) (default: $TIMEOUT)
  --bin-dir VAL    directory containing fastrpc_test (default: $BIN_DIR)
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
        --mode)
            require_value "$1" $# || break
            MODE="$2"
            shift 2
            ;;
        --sessions)
            require_value "$1" $# || break
            SESSIONS="$2"
            shift 2
            ;;
        --iterations)
            require_value "$1" $# || break
            ITERATIONS="$2"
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

fcs_check_count --iterations "$ITERATIONS" 1 1000
fcs_check_count --sessions "$SESSIONS" 2 64
fcs_check_count --timeout "$TIMEOUT" 1 3600
fcs_check_count --deadline "$DEADLINE" 0 86400
case "$MODE" in
    same-domain|cross-domain|oversubscribe|all)
        ;;
    *)
        test_result_finish FAIL "Unsupported --mode $MODE, use same-domain, cross-domain, oversubscribe or all"
        ;;
esac

log_info "Tunables: MODE=$MODE SESSIONS=$SESSIONS ITERATIONS=$ITERATIONS DOMAIN_NAME=$DOMAIN_NAME DEADLINE=$DEADLINE TIMEOUT=$TIMEOUT BIN_DIR=$BIN_DIR"

fcs_prereq "$BIN_DIR" "$INVOCATION_CWD/results/$TESTNAME" "$TIMEOUT"
fcs_deadline_set "$DEADLINE"

# run_step NAME "SPECS" MUST_PASS STRICT
# ITERATIONS rounds of the same session set, stopping at the first bad round.
run_step() {
    rs_i=1
    while [ "$rs_i" -le "$ITERATIONS" ]; do
        if fcs_deadline_hit; then
            log_info "$1: time budget of ${DEADLINE}s used up before round $rs_i/$ITERATIONS"
            break
        fi
        if ! fcs_round "$1-r$rs_i" "$2" "$3" "$4"; then
            test_result_record FAIL "$1: round $rs_i/$ITERATIONS failed: $FCS_ROUND_REASON, see $FCS_OUT/$1-r$rs_i"
            return 1
        fi
        rs_i=$((rs_i + 1))
    done
    if [ "$rs_i" -eq 1 ]; then
        test_result_record SKIP "$1: no round ran, the ${DEADLINE}s time budget was already used up by earlier steps"
        return 0
    fi
    if [ "$rs_i" -le "$ITERATIONS" ]; then
        test_result_record SKIP "$1: truncated, only $((rs_i - 1))/$ITERATIONS round(s) ran before the ${DEADLINE}s time budget ended (all passed), raise DEADLINE or lower ITERATIONS"
        return 0
    fi
    test_result_record PASS "$1: $((rs_i - 1))/$ITERATIONS round(s), every one of $(printf '%s\n' "$2" | awk '{ print NF }') session(s) passed (last wall $((FCS_ROUND_WALL_CS * 10)) ms)"
}

ran=0
case "$MODE" in
    same-domain|oversubscribe|all)
        fcs_select_domain "$DOMAIN_NAME"
        ;;
esac

case "$MODE" in
    same-domain|all)
        n=$(fcs_effective_sessions "$FCS_DOMAIN" "$SESSIONS")
        if [ "$n" -lt 2 ]; then
            test_result_record SKIP "same-domain: $(domain_to_name "$FCS_DOMAIN") exposes only $n enabled compute-cb node, two overlapping sessions need two"
        else
            for pd in $(domain_supported_pds "$FCS_DOMAIN"); do
                ran=1
                run_step "same-domain-pd$pd" "$(fcs_specs "$FCS_DOMAIN" "$n" "$pd")" "$n" 1 || break
            done
        fi
        ;;
esac

case "$MODE" in
    cross-domain|all)
        domains=$(fcs_runnable_domains)
        count=$(printf '%s\n' "$domains" | awk '{ print NF }')
        if [ "$count" -lt 2 ]; then
            test_result_record SKIP "cross-domain: needs two runnable domains, found '$domains'"
        else
            specs=""
            for d in $domains; do
                specs="$specs $d:0"
            done
            ran=1
            run_step "cross-domain" "${specs# }" "$count" 1
        fi
        ;;
esac

case "$MODE" in
    oversubscribe|all)
        cb=$(fcs_compute_cb_count "$FCS_DOMAIN") || cb=unknown
        case "$cb" in
            ''|*[!0-9]*|0)
                test_result_record SKIP "oversubscribe: the compute-cb count of $(domain_to_name "$FCS_DOMAIN") is not readable from the runtime DT ($cb)"
                ;;
            *)
                ran=1
                # Sessions beyond the limit may be refused, none may hang or take the others down
                run_step "oversubscribe" "$(fcs_specs "$FCS_DOMAIN" $((cb + 2)) 0)" "$cb" 0
                ;;
        esac
        ;;
esac

if [ "$ran" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "no concurrent session step could run: ${TEST_RESULT_FIRST_SKIP:-see the SKIP records}"
fi
test_result_finish
