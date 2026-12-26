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

TESTNAME="Hexagon_SDK_Example_Concurrency"
hsdk_prescan_example "$@"
RES_FILE="$SCRIPT_DIR/${TESTNAME}_${HSDK_EXAMPLE}.res"
test_result_init "${TESTNAME}_${HSDK_EXAMPLE}" "$RES_FILE" || exit 1
LOG_ROOT="$SCRIPT_DIR/results/${TESTNAME}_${HSDK_EXAMPLE}"
mkdir -p "$LOG_ROOT" || test_result_finish FAIL "$TESTNAME FAIL - cannot create evidence directory $LOG_ROOT"
CLIENTS="${CLIENTS:-4}"
ROUNDS="${ROUNDS:-3}"
BG_LOAD="${BG_LOAD:-0}"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Concurrency check: CLIENTS overlapping instances of the example per domain and PD, repeated for ROUNDS, optionally under background CPU load (BG_LOAD). Every client must succeed with a clean kernel log.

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
  --clients <n>           Overlapping example instances (default: 4)
  --rounds <n>            Rounds per domain and PD (default: 3)
  --bg-load <n>           Background CPU busy loops, capped at nproc (default: 0)
  -h, --help              Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --clients)
            [ $# -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            CLIENTS="$2"
            shift 2
            ;;
        --rounds)
            [ $# -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            ROUNDS="$2"
            shift 2
            ;;
        --bg-load)
            [ $# -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            BG_LOAD="$2"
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

hsdk_is_posint "$CLIENTS" || test_result_finish FAIL "$TESTNAME FAIL - --clients must be a positive integer, got '$CLIENTS'"
hsdk_is_posint "$ROUNDS" || test_result_finish FAIL "$TESTNAME FAIL - --rounds must be a positive integer, got '$ROUNDS'"
hsdk_is_uint "$BG_LOAD" || test_result_finish FAIL "$TESTNAME FAIL - --bg-load must be a number, got '$BG_LOAD'"
ncpu=$(nproc 2>/dev/null || echo 1)
if [ "$CLIENTS" -gt $((ncpu * 4)) ]; then
    log_warn "clients $CLIENTS above 4 x nproc ($ncpu), capped"
    CLIENTS=$((ncpu * 4))
fi
if [ "$BG_LOAD" -gt "$ncpu" ]; then
    BG_LOAD=$ncpu
fi

BG_PIDS=""
start_bg_load() {
    sbl_n=$1
    while [ "$sbl_n" -gt 0 ]; do
        ( while :; do :; done ) &
        BG_PIDS="$BG_PIDS $!"
        sbl_n=$((sbl_n - 1))
    done
}
stop_bg_load() {
    for sbl_p in $BG_PIDS; do
        kill "$sbl_p" 2>/dev/null || true
        wait "$sbl_p" 2>/dev/null || true
    done
    BG_PIDS=""
}
trap stop_bg_load 0
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

hsdk_prepare "$LOG_ROOT"

if [ "$BG_LOAD" -gt 0 ]; then
    start_bg_load "$BG_LOAD"
    log_info "[HSDK-CONC] background CPU load: $BG_LOAD busy loop(s)"
fi
for pair in $HSDK_MATRIX; do
    d=${pair%%:*}
    pd=${pair##*:}
    dname=$(domain_to_name "$d")
    r=1
    while [ "$r" -le "$ROUNDS" ]; do
        pids=""
        c=1
        hsdk_klog_begin
        while [ "$c" -le "$CLIENTS" ]; do
            tag="${dname}_pd${pd}_r${r}_c${c}"
            hsdk_exec "$tag" "$d" "$pd" "$LOG_ROOT" &
            pids="$pids $!"
            c=$((c + 1))
        done
        for p in $pids; do
            wait "$p" 2>/dev/null || true
        done
        fail_reason=""
        c=1
        while [ "$c" -le "$CLIENTS" ]; do
            tag="${dname}_pd${pd}_r${r}_c${c}"
            if jreason=$(hsdk_judge "$tag" "$LOG_ROOT"); then
                log_info "[HSDK-CLIENT] $tag rc=$(cat "$LOG_ROOT/$tag.rc") ok"
            else
                log_info "[HSDK-CLIENT] $tag FAILED: $jreason"
                log_file_with_label EXAMPLE-OUT "$LOG_ROOT/$tag.log" 30
                fail_reason="$fail_reason; client $c: $jreason"
            fi
            c=$((c + 1))
        done
        state=$(hsdk_rproc_state "$d")
        if [ "$state" != "running" ] && [ "$state" != "unknown" ]; then
            fail_reason="$fail_reason; remoteproc of $dname is '$state' after the round"
        fi
        if kreason=$(hsdk_klog_check "r${r}_${dname}_pd${pd}" "$LOG_ROOT"); then
            :
        else
            fail_reason="$fail_reason; $kreason"
        fi
        if [ -n "$fail_reason" ]; then
            test_result_record FAIL "$HSDK_EXAMPLE $dname pd=$pd round $r/$ROUNDS with $CLIENTS overlapping clients: ${fail_reason#; }"
        else
            test_result_record PASS "$HSDK_EXAMPLE $dname pd=$pd round $r/$ROUNDS: $CLIENTS overlapping clients all succeeded, kernel log clean, remoteproc running"
        fi
        r=$((r + 1))
    done
done
stop_bg_load

test_result_finish
