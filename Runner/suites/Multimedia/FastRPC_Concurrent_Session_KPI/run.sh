#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC concurrent session KPI: wall time of a set of N overlapping fastrpc_test
# sessions and the slowest session, median, min and max over SAMPLES rounds per
# concurrency level after warm-up. Goals are optional.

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

SUITE_NAME="FastRPC_Concurrent_Session_KPI"
TESTNAME="$SUITE_NAME" # testcase reported, set with --result-name

test_path=$(find_test_case_by_name "$SUITE_NAME")
cd "$test_path" || exit 1

# --- Tunables (override via env or CLI) ----------------------------------------
LEVELS="${LEVELS:-1 2 4}" # concurrent session counts to measure, capped by the compute-cb nodes
SAMPLES="${SAMPLES:-7}" # measured rounds per level
WARMUP="${WARMUP:-1}" # unmeasured rounds per level
MAX_WALL_MS="${MAX_WALL_MS:-0}" # goal for the median wall time of each level (ms), 0 for none
DOMAIN_NAME="${DOMAIN_NAME:-}" # domain to test, adsp or cdsp, empty selects the first runnable one
DEADLINE="${DEADLINE:-600}" # time budget of the whole run (s), no new round starts after it, 0 for none
TIMEOUT="${TIMEOUT:-60}" # bound of each fastrpc_test session (s)
BIN_DIR="${BIN_DIR:-/usr/bin}" # directory containing fastrpc_test

usage() {
    cat >&2 <<EOF
Usage: $0 [options]
  --levels VAL   concurrent session counts to measure, capped by the compute-cb nodes (default: $LEVELS)
  --samples N   measured rounds per level (default: $SAMPLES)
  --warmup N   unmeasured rounds per level (default: $WARMUP)
  --max-wall-ms N   goal for the median wall time of each level (ms), 0 for none (default: $MAX_WALL_MS)
  --domain-name VAL   domain to test, adsp or cdsp, empty selects the first runnable one (default: $DOMAIN_NAME)
  --deadline N  time budget of the whole run in seconds, no new round starts after it, 0 for none (default: $DEADLINE)
  --timeout N   bound of each fastrpc_test session (s) (default: $TIMEOUT)
  --bin-dir VAL   directory containing fastrpc_test (default: $BIN_DIR)
  --result-name NAME  Testcase to report and result file name (default: $SUITE_NAME)
Options other than --result-name can also be set through the variable named
after them in capitals, e.g. SAMPLES=10. Command-line options win.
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
        --levels)
            require_value "$1" $# || break
            LEVELS="$2"
            shift 2
            ;;
        --samples)
            require_value "$1" $# || break
            SAMPLES="$2"
            shift 2
            ;;
        --warmup)
            require_value "$1" $# || break
            WARMUP="$2"
            shift 2
            ;;
        --max-wall-ms)
            require_value "$1" $# || break
            MAX_WALL_MS="$2"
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

fcs_check_count --samples "$SAMPLES" 3 1000
fcs_check_count --warmup "$WARMUP" 0 100
fcs_check_count --max-wall-ms "$MAX_WALL_MS" 0 3600000
fcs_check_count --timeout "$TIMEOUT" 1 3600
fcs_check_count --deadline "$DEADLINE" 0 86400
max_level=0
for lvl in $LEVELS; do
    fcs_check_count "--levels entry" "$lvl" 1 64
    if [ "$lvl" -gt "$max_level" ]; then
        max_level=$lvl
    fi
done
if [ "$max_level" -eq 0 ]; then
    test_result_finish FAIL "--levels is empty"
fi

log_info "Tunables: LEVELS=$LEVELS SAMPLES=$SAMPLES WARMUP=$WARMUP MAX_WALL_MS=$MAX_WALL_MS DOMAIN_NAME=$DOMAIN_NAME DEADLINE=$DEADLINE TIMEOUT=$TIMEOUT BIN_DIR=$BIN_DIR"

fcs_prereq "$BIN_DIR" "$INVOCATION_CWD/results/$TESTNAME" "$TIMEOUT"
fcs_deadline_set "$DEADLINE"

fcs_select_domain "$DOMAIN_NAME"
cap=$(fcs_effective_sessions "$FCS_DOMAIN" "$max_level")
table="$FCS_OUT/kpi.tsv"
printf 'level\tmetric\tmedian\tmin\tmax\tunit\tsamples\n' >"$table"
log_info "KPI workload: fastrpc_test -t linux -U 0 on $(domain_to_name "$FCS_DOMAIN"), build: $(uname -r), warm-up $WARMUP, samples $SAMPLES"
measured=0
base_median=""
for lvl in $LEVELS; do
    if [ "$lvl" -gt "$cap" ]; then
        log_info "level $lvl skipped: only $cap enabled compute-cb node(s)"
        continue
    fi
    specs=$(fcs_specs "$FCS_DOMAIN" "$lvl" 0)
    wall="$FCS_OUT/wall-$lvl.txt"
    slow="$FCS_OUT/slow-$lvl.txt"
    : >"$wall"
    : >"$slow"
    k=1
    while [ "$k" -le $((WARMUP + SAMPLES)) ]; do
        if fcs_deadline_hit; then
            log_info "time budget of ${DEADLINE}s used up at level $lvl round $k"
            break
        fi
        if ! fcs_round "kpi-l$lvl-r$k" "$specs" "$lvl" 1; then
            test_result_finish FAIL "level $lvl round $k is not a valid measurement: $FCS_ROUND_REASON, see $FCS_OUT/kpi-l$lvl-r$k"
        fi
        if [ "$k" -gt "$WARMUP" ]; then
            printf '%s\n' $((FCS_ROUND_WALL_CS * 10)) >>"$wall"
            printf '%s\n' $((FCS_ROUND_MAX_CS * 10)) >>"$slow"
            log_info "[KPI-SAMPLE] level=$lvl sample=$((k - WARMUP)) wall_ms=$((FCS_ROUND_WALL_CS * 10)) slowest_session_ms=$((FCS_ROUND_MAX_CS * 10))"
        fi
        k=$((k + 1))
    done
    got=$(awk 'END { print NR }' "$wall")
    if [ "$got" -lt 3 ]; then
        test_result_finish FAIL "level $lvl: only $got verified sample(s) (3 needed) before the ${DEADLINE}s time budget ended, raise DEADLINE or lower LEVELS/SAMPLES"
    fi
    for metric in wall slow; do
        stats=$(fcs_median_min_max "$FCS_OUT/$metric-$lvl.txt") ||
            test_result_finish FAIL "level $lvl: no $metric samples were recorded"
        # shellcheck disable=SC2086 # Three numeric words.
        set -- $stats
        name=wall_ms
        [ "$metric" = wall ] || name=slowest_session_ms
        printf '%s\t%s\t%s\t%s\t%s\tms\t%s\n' "$lvl" "$name" "$1" "$2" "$3" "$got" >>"$table"
        if [ "$metric" = wall ]; then
            wall_median=$1
        fi
    done
    measured=$((measured + 1))
    if [ -z "$base_median" ]; then
        base_median=$wall_median
    fi
    log_info "[KPI] level=$lvl median_wall_ms=$wall_median sessions_per_s=$(awk -v n="$lvl" -v m="$wall_median" 'BEGIN { printf "%.2f", (m > 0) ? n * 1000 / m : 0 }') scaling_vs_first=$(awk -v m="$wall_median" -v b="$base_median" 'BEGIN { printf "%.2f", (b > 0) ? m / b : 0 }')"
    if [ "$MAX_WALL_MS" -gt 0 ] && awk -v m="$wall_median" -v g="$MAX_WALL_MS" 'BEGIN { exit !(m > g) }'; then
        test_result_record FAIL "level $lvl: median wall time $wall_median ms exceeds the goal $MAX_WALL_MS ms"
    fi
done
log_info "KPI results table $table:"
cat "$table"
if [ "$measured" -eq 0 ]; then
    test_result_finish SKIP "no level fits the $cap enabled compute-cb node(s): levels '$LEVELS'"
fi
test_result_record PASS "measured $measured level(s) with up to $SAMPLES verified samples each (at least 3), table $table"
test_result_finish
