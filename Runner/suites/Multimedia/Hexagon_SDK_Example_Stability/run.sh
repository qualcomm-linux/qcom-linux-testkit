#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_hexagon_sdk.sh"

TESTNAME="Hexagon_SDK_Example_Stability"
hsdk_prescan_example "$@"
RES_FILE="$SCRIPT_DIR/${TESTNAME}_${HSDK_EXAMPLE}.res"
test_result_init "${TESTNAME}_${HSDK_EXAMPLE}" "$RES_FILE" || exit 1
LOG_ROOT="$SCRIPT_DIR/results/${TESTNAME}_${HSDK_EXAMPLE}"
mkdir -p "$LOG_ROOT" || test_result_finish FAIL "$TESTNAME FAIL - cannot create evidence directory $LOG_ROOT"
ITERATIONS="${ITERATIONS:-20}"
DURATION="${DURATION:-0}"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Stability check: runs the example repeatedly (ITERATIONS or DURATION), asserting success, no leftover process, no FastRPC daemon fd or thread growth, remoteproc running and no kernel fault on every iteration.

Options:
  --example <name>        benchmark|calculator_plus|corner_detect|image_dspq|qhl|qhl_hvx|ubwcdma|run_main_on_hexagon|version (default: calculator_plus)
  --sdk-dir <dir>         Directory with the Hexagon SDK example binaries and skeletons (default: /opt/hexagon-sdk-examples)
  --sdk-url <url>         Archive fetched with extract_tar_from_url when --sdk-dir is absent
  --args <template>       Example arguments, @DOMAIN@ and @PD@ are substituted (default: -d @DOMAIN@ -U @PD@)
  --success-regex <ere>   Success line, case-insensitive (default depends on the example)
  --domain-name <name>    Run one DSP domain only (adsp|cdsp|cdsp1|gdsp0|...), default: every discovered domain
  --pd-mode <both|signed-only|unsigned-only>  (default: both)
  --repeat <n>            Runs per domain and PD (default: 1)
  --timeout <s>           Timeout of each example run (default: 120)
  --healthcheck-timeout <s>  Timeout of fastrpc-healthcheck (default: 15)
  --iterations <n>        Iterations over the domain/PD matrix (default: 20)
  --duration <s>          Run for this many seconds instead of a fixed count (default: 0, off)
  -h, --help              Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --iterations)
            [ $# -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            [ $# -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            DURATION="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            hsdk_parse_common "$#" "$1" "${2:-}"
            hp_rc=$?
            if [ "$hp_rc" -eq 0 ]; then
                shift 2
            elif [ "$hp_rc" -eq 2 ]; then
                test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            else
                usage
                test_result_finish FAIL "$TESTNAME FAIL - unknown option: $1"
            fi
            ;;
    esac
done

hsdk_is_posint "$ITERATIONS" || test_result_finish FAIL "$TESTNAME FAIL - --iterations must be a positive integer, got '$ITERATIONS'"
hsdk_is_uint "$DURATION" || test_result_finish FAIL "$TESTNAME FAIL - --duration must be a number, got '$DURATION'"


trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

hsdk_prepare "$LOG_ROOT"

count_example_procs() {
    cep_n=0
    cep_comm=$(printf '%s' "$HSDK_EXAMPLE" | cut -c1-15)
    for cep_f in /proc/[0-9]*/comm; do
        [ -r "$cep_f" ] || continue
        if [ "$(cat "$cep_f" 2>/dev/null)" = "$cep_comm" ]; then
            cep_n=$((cep_n + 1))
        fi
    done
    echo "$cep_n"
}
count_fds() {
    find /proc/$$/fd/ -maxdepth 1 -type l 2>/dev/null | wc -l | tr -d ' '
}
uptime_s() {
    awk '{ printf "%d", $1 }' /proc/uptime
}

mem0=$(meminfo_kb MemAvailable 2>/dev/null || echo 0)
fd0=$(count_fds)
# The DSP daemon baseline is taken after the first iteration has run every
# matrix pair (warm-up): daemons start and open descriptors lazily.
dbase_n=""
dbase_fd=""
dbase_th=""
start=$(uptime_s)
iter=1
first_bad=""
log_info "[HSDK-STAB] iterations=$ITERATIONS duration=${DURATION}s MemAvailable=${mem0}kB fds=$fd0 (memory is reported, not gated, it is system-wide)"
while :; do
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(uptime_s) - start)) -lt "$DURATION" ] || break
    else
        [ "$iter" -le "$ITERATIONS" ] || break
    fi
    for pair in $HSDK_MATRIX; do
        d=${pair%%:*}
        pd=${pair##*:}
        dname=$(domain_to_name "$d")
        tag="${dname}_pd${pd}_i${iter}"
        fail_reason=""
        hsdk_klog_begin
        hsdk_exec "$tag" "$d" "$pd" "$LOG_ROOT"
        jreason=$(hsdk_judge "$tag" "$LOG_ROOT") || fail_reason="$jreason"
        state=$(hsdk_rproc_state "$d")
        if [ "$state" != "running" ] && [ "$state" != "unknown" ]; then
            fail_reason="$fail_reason; remoteproc of $dname is '$state'"
        fi
        if kreason=$(hsdk_klog_check "$tag" "$LOG_ROOT"); then
            :
        else
            fail_reason="$fail_reason; $kreason"
        fi
        left=$(count_example_procs)
        [ "$left" -eq 0 ] || fail_reason="$fail_reason; $left $HSDK_EXAMPLE process(es) left running"
        fdn=$(count_fds)
        dusage=$(hsdk_daemon_usage)
        dn=${dusage%% *}
        drest=${dusage#* }
        dfd=${drest%% *}
        dth=${drest#* }
        if [ "$dn" -eq 0 ]; then
            dnote="no FastRPC daemon process found, daemon check not applicable"
        elif [ -z "$dbase_n" ]; then
            dnote="daemon warm-up, baseline set after every matrix pair ran once"
        else
            dnote="daemon baseline fds=$dbase_fd threads=$dbase_th"
            if [ "$dn" -ne "$dbase_n" ]; then
                fail_reason="$fail_reason; FastRPC daemon count changed from $dbase_n to $dn (restarted or died)"
            fi
            [ "$dfd" -le $((dbase_fd + 2)) ] || fail_reason="$fail_reason; FastRPC daemon fd count grew from $dbase_fd to $dfd"
            [ "$dth" -le $((dbase_th + 2)) ] || fail_reason="$fail_reason; FastRPC daemon thread count grew from $dbase_th to $dth"
        fi
        log_info "[HSDK-ITER] $tag rc=$(cat "$LOG_ROOT/$tag.rc") remoteproc=$state runner_fds=$fdn daemons=$dn daemon_fds=$dfd daemon_threads=$dth ($dnote) left=$left MemAvailable=$(meminfo_kb MemAvailable 2>/dev/null || echo 0)kB"
        if [ -n "$fail_reason" ]; then
            log_file_with_label EXAMPLE-OUT "$LOG_ROOT/$tag.log" 40
            test_result_record FAIL "$HSDK_EXAMPLE $dname pd=$pd iteration $iter: ${fail_reason#; }, log $LOG_ROOT/$tag.log"
            [ -n "$first_bad" ] || first_bad="$iter"
        fi
    done
    [ -z "$first_bad" ] || break
    if [ -z "$dbase_n" ] && [ "${dn:-0}" -gt 0 ]; then
        dbase_n=$dn
        dbase_fd=$dfd
        dbase_th=$dth
        log_info "[HSDK-STAB] daemon baseline after iteration $iter: daemons=$dbase_n fds=$dbase_fd threads=$dbase_th"
    fi
    iter=$((iter + 1))
done
done_iter=$((iter - 1))
[ -z "$first_bad" ] || done_iter=$iter
mem1=$(meminfo_kb MemAvailable 2>/dev/null || echo 0)
log_info "[HSDK-STAB-SUMMARY] iterations_run=$done_iter first_failing=${first_bad:-none} MemAvailable ${mem0}kB -> ${mem1}kB fds $fd0 -> $(count_fds)"
if [ "$done_iter" -lt 1 ]; then
    test_result_record FAIL "no iteration ran (duration ${DURATION}s, iterations $ITERATIONS)"
elif [ -z "$first_bad" ]; then
    test_result_record PASS "$HSDK_EXAMPLE ran $done_iter iteration(s) over$HSDK_MATRIX with no failure, leftover process, FastRPC daemon fd/thread growth (daemons=${dn:-0}, baseline fds=${dbase_fd:-n/a} threads=${dbase_th:-n/a}) or kernel fault"
fi

test_result_finish
