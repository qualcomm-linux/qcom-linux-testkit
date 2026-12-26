#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC session functional validation: each runnable domain and supported PD with
# one session (output and summary counts checked), repeated open/close, and the
# refusal paths (no endpoint, unsupported PD) that must neither hang nor fault.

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

SUITE_NAME="FastRPC_Concurrent_Session_Functional_Validation"
TESTNAME="$SUITE_NAME" # testcase reported, set with --result-name

test_path=$(find_test_case_by_name "$SUITE_NAME")
cd "$test_path" || exit 1

# --- Tunables (override via env or CLI) ----------------------------------------
LIFECYCLE="${LIFECYCLE:-5}" # sequential open/close rounds on one domain
DOMAIN_NAME="${DOMAIN_NAME:-}" # domain to test, adsp or cdsp, empty selects the first runnable one
DEADLINE="${DEADLINE:-600}" # time budget of the whole run (s), no new round starts after it, 0 for none
TIMEOUT="${TIMEOUT:-60}" # bound of each fastrpc_test session (s)
BIN_DIR="${BIN_DIR:-/usr/bin}" # directory containing fastrpc_test

usage() {
    cat >&2 <<EOF
Usage: $0 [options]
  --lifecycle N   sequential open/close rounds on one domain (default: $LIFECYCLE)
  --domain-name VAL   domain to test, adsp or cdsp, empty selects the first runnable one (default: $DOMAIN_NAME)
  --deadline N  time budget of the whole run in seconds, no new round starts after it, 0 for none (default: $DEADLINE)
  --timeout N   bound of each fastrpc_test session (s) (default: $TIMEOUT)
  --bin-dir VAL   directory containing fastrpc_test (default: $BIN_DIR)
  --result-name NAME  Testcase to report and result file name (default: $SUITE_NAME)
Options other than --result-name can also be set through the variable named
after them in capitals, e.g. LIFECYCLE=10. Command-line options win.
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
        --lifecycle)
            require_value "$1" $# || break
            LIFECYCLE="$2"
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

fcs_check_count --lifecycle "$LIFECYCLE" 1 200
fcs_check_count --timeout "$TIMEOUT" 1 3600
fcs_check_count --deadline "$DEADLINE" 0 86400

log_info "Tunables: LIFECYCLE=$LIFECYCLE DOMAIN_NAME=$DOMAIN_NAME DEADLINE=$DEADLINE TIMEOUT=$TIMEOUT BIN_DIR=$BIN_DIR"

fcs_prereq "$BIN_DIR" "$INVOCATION_CWD/results/$TESTNAME" "$TIMEOUT"
fcs_deadline_set "$DEADLINE"

if [ -n "$DOMAIN_NAME" ]; then
    fcs_select_domain "$DOMAIN_NAME"
    domains=$FCS_DOMAIN
else
    domains=$(fcs_runnable_domains)
    if [ -z "$domains" ]; then
        test_result_finish SKIP "no runnable FastRPC domain: no endpoint with a running remoteproc"
    fi
fi
FCS_DOMAIN=${domains%% *}
log_info "Domains under test: $domains"

# Case group 1: one session per domain and PD, output and counts checked
for d in $domains; do
    for pd in $(domain_supported_pds "$d"); do
        tag="sanity-$(domain_to_endpoint_label "$d")-pd$pd"
        if ! fcs_round "$tag" "$d:$pd" 1 1; then
            test_result_record FAIL "$tag: $FCS_ROUND_REASON, see $FCS_OUT/$tag"
            continue
        fi
        counts=$(extract_test_summary_counts "$FCS_OUT/$tag/s1.log")
        log_info "[FCS-COUNTS] $tag total:passed:failed:skipped=$counts"
        failed=$(printf '%s\n' "$counts" | awk -F: '{ print $3 }')
        total=$(printf '%s\n' "$counts" | awk -F: '{ print $1 }')
        if [ "$failed" -ne 0 ]; then
            test_result_record FAIL "$tag: the success marker is present but the summary reports $failed failed case(s) of $total"
        else
            test_result_record PASS "$tag: one session passed in $((FCS_ROUND_WALL_CS * 10)) ms, summary counts $counts"
        fi
    done
done

# Case group 2: repeated session lifecycle, no descriptor or process left over
i=1
life_bad=0
while [ "$i" -le "$LIFECYCLE" ]; do
    if fcs_deadline_hit; then
        log_info "lifecycle: time budget of ${DEADLINE}s used up before round $i/$LIFECYCLE"
        break
    fi
    if ! fcs_round "lifecycle-r$i" "$FCS_DOMAIN:0" 1 1; then
        test_result_record FAIL "lifecycle round $i/$LIFECYCLE on $(domain_to_name "$FCS_DOMAIN"): $FCS_ROUND_REASON, see $FCS_OUT/lifecycle-r$i"
        life_bad=1
        break
    fi
    i=$((i + 1))
done
if [ "$life_bad" -eq 0 ] && [ "$i" -eq 1 ]; then
    test_result_record SKIP "lifecycle: no round ran, the ${DEADLINE}s time budget was already used up by the sanity group"
elif [ "$life_bad" -eq 0 ] && [ "$i" -le "$LIFECYCLE" ]; then
    test_result_record SKIP "lifecycle: truncated, only $((i - 1))/$LIFECYCLE round(s) ran before the ${DEADLINE}s time budget ended (all passed), raise DEADLINE or lower LIFECYCLE"
elif [ "$life_bad" -eq 0 ]; then
    test_result_record PASS "lifecycle: $((i - 1))/$LIFECYCLE sequential open/close rounds passed with no leaked descriptor"
fi

# Case group 3: refusal paths. The tool may fail, it must not hang, leave a
# holder, fault the kernel or stop the domain under test.
# shellcheck disable=SC2034 # Read by fcs_round.
FCS_STATE_DOMAINS="$FCS_DOMAIN"
absent=""
for d in 0 1 2 3 4 5 6; do
    if ! fastrpc_domain_endpoint_available "$d"; then
        absent=$d
        break
    fi
done
if [ -z "$absent" ]; then
    test_result_record SKIP "negative endpoint: every FastRPC domain of the table has an endpoint, none is absent"
elif fcs_round "negative-no-endpoint" "$absent:0" 0 0; then
    test_result_record PASS "negative endpoint: domain $absent has no /dev/fastrpc-* node, the session ended (rc $(cat "$FCS_OUT/negative-no-endpoint/s1.rc")) without hang, holder or fault"
else
    test_result_record FAIL "negative endpoint: $FCS_ROUND_REASON, see $FCS_OUT/negative-no-endpoint"
fi

nounsigned=""
for d in $domains; do
    case " $(domain_supported_pds "$d") " in
        *" 1 "*) ;;
        *)
            nounsigned=$d
            break
            ;;
    esac
done
if [ -z "$nounsigned" ]; then
    test_result_record SKIP "negative unsigned PD: every runnable domain supports an unsigned PD"
elif fcs_round "negative-unsigned-pd" "$nounsigned:1" 0 0; then
    test_result_record PASS "negative unsigned PD: $(domain_to_name "$nounsigned") does not support it, the session ended (rc $(cat "$FCS_OUT/negative-unsigned-pd/s1.rc")) without hang, holder or fault"
else
    test_result_record FAIL "negative unsigned PD: $FCS_ROUND_REASON, see $FCS_OUT/negative-unsigned-pd"
fi
test_result_finish
