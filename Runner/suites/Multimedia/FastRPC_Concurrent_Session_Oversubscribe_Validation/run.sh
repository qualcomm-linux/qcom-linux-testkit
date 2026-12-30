#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC session oversubscription: more fastrpc_test sessions than the domain
# has enabled compute context banks start at once. The extra sessions may be
# refused, but none may hang, the DSP must not crash and the remoteproc must
# keep running.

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

SUITE_NAME="FastRPC_Concurrent_Session_Oversubscribe_Validation"
TESTNAME="$SUITE_NAME" # testcase reported, set with --result-name

test_path=$(find_test_case_by_name "$SUITE_NAME")
cd "$test_path" || exit 1

# --- Tunables (override via env or CLI) ----------------------------------------
EXTRA="${EXTRA:-2}" # sessions started beyond the enabled compute-cb count
ITERATIONS="${ITERATIONS:-3}" # oversubscribed rounds
DOMAIN_NAME="${DOMAIN_NAME:-}" # domain to test, adsp or cdsp, empty selects the first runnable one
DEADLINE="${DEADLINE:-600}" # time budget of the whole run (s), no new round starts after it, 0 for none
TIMEOUT="${TIMEOUT:-60}" # bound of each fastrpc_test session (s)
BIN_DIR="${BIN_DIR:-/usr/bin}" # directory containing fastrpc_test

usage() {
    cat >&2 <<EOT
Usage: $0 [options]
  --extra N        sessions beyond the enabled compute-cb count (default: $EXTRA)
  --iterations N   oversubscribed rounds (default: $ITERATIONS)
  --domain-name VAL domain to test, adsp or cdsp, empty selects the first runnable one (default: $DOMAIN_NAME)
  --deadline N     time budget of the whole run in seconds, no new round starts after it, 0 for none (default: $DEADLINE)
  --timeout N      bound of each fastrpc_test session (s) (default: $TIMEOUT)
  --bin-dir VAL    directory containing fastrpc_test (default: $BIN_DIR)
  --result-name NAME  Testcase to report and result file name (default: $SUITE_NAME)
Options other than --result-name can also be set through the variable named
after them in capitals, e.g. ITERATIONS=10. Command-line options win.
EOT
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
        --extra) require_value "$1" $# || break; EXTRA="$2"; shift 2 ;;
        --iterations) require_value "$1" $# || break; ITERATIONS="$2"; shift 2 ;;
        --domain-name) require_value "$1" $# || break; DOMAIN_NAME="$2"; shift 2 ;;
        --deadline) require_value "$1" $# || break; DEADLINE="$2"; shift 2 ;;
        --timeout) require_value "$1" $# || break; TIMEOUT="$2"; shift 2 ;;
        --bin-dir) require_value "$1" $# || break; BIN_DIR="$2"; shift 2 ;;
        --result-name) require_value "$1" $# || break; TESTNAME="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) ARG_ERROR="Unknown argument: $1"; break ;;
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
fcs_check_count --extra "$EXTRA" 1 32
fcs_check_count --timeout "$TIMEOUT" 1 3600
fcs_check_count --deadline "$DEADLINE" 0 86400

log_info "Tunables: EXTRA=$EXTRA ITERATIONS=$ITERATIONS DOMAIN_NAME=$DOMAIN_NAME DEADLINE=$DEADLINE TIMEOUT=$TIMEOUT BIN_DIR=$BIN_DIR"

fcs_prereq "$BIN_DIR" "$INVOCATION_CWD/results/$TESTNAME" "$TIMEOUT"
fcs_deadline_set "$DEADLINE"
fcs_select_domain "$DOMAIN_NAME"
DNAME=$(domain_to_name "$FCS_DOMAIN")

cb=$(fcs_compute_cb_count "$FCS_DOMAIN") || cb=unknown
case "$cb" in
    ''|*[!0-9]*|0)
        test_result_finish SKIP "the enabled compute-cb count of $DNAME is not readable from the runtime DT ($cb), the context-bank limit is unknown"
        ;;
esac
n=$((cb + EXTRA))
log_info "[FCS-OVERSUBSCRIBE] domain=$DNAME enabled_compute_cb=$cb sessions_per_round=$n pd=0 (signed); the extra sessions may be refused, none may hang or crash the DSP"

i=1
pass_counts=""
while [ "$i" -le "$ITERATIONS" ]; do
    if fcs_deadline_hit; then
        log_info "time budget of ${DEADLINE}s used up before round $i/$ITERATIONS"
        break
    fi
    # printed before the sessions start, so a reset during the round still names it
    log_info "[FCS-OVERSUBSCRIBE] round $i/$ITERATIONS: starting $n sessions on $DNAME at once"
    # Free capacity is unknown (daemons hold contexts): one session must pass,
    # refusals are allowed, a hang, a DSP crash or a stopped remoteproc is a FAIL
    if ! fcs_round "oversubscribe-r$i" "$(fcs_specs "$FCS_DOMAIN" "$n" 0)" 1 0; then
        test_result_finish FAIL "round $i/$ITERATIONS with $n sessions on $DNAME ($cb enabled compute-cb): $FCS_ROUND_REASON, see $FCS_OUT/oversubscribe-r$i"
    fi
    log_info "[FCS-OVERSUBSCRIBE] round $i/$ITERATIONS: passed=$FCS_ROUND_PASS refused=$FCS_ROUND_FAIL of $n (observed capacity $FCS_ROUND_PASS)"
    pass_counts="$pass_counts $FCS_ROUND_PASS"
    i=$((i + 1))
done

if [ "$i" -eq 1 ]; then
    test_result_finish FAIL "no oversubscribed round ran: the ${DEADLINE}s time budget was used up by the prerequisites, raise --deadline"
fi
if [ "$i" -le "$ITERATIONS" ]; then
    test_result_finish FAIL "only $((i - 1))/$ITERATIONS oversubscribed round(s) ran before the ${DEADLINE}s budget ended (all good), raise --deadline or lower --iterations"
fi
test_result_finish PASS "$ITERATIONS round(s) of $n sessions on $DNAME ($cb enabled compute-cb): sessions passed per round:${pass_counts}, the rest were refused without a hang, DSP crash or remoteproc stop"
