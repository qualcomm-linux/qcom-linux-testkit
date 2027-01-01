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
. "$TOOLS/lib_diag.sh"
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
CLIENTS="auto"
ROUNDS="3"
BG_LOAD="0"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Concurrency check: CLIENTS overlapping instances of the example per domain and PD, repeated for ROUNDS, optionally under background CPU load (BG_LOAD). Every client must succeed with a clean kernel log.

Options:
  --example <name>        benchmark|calculator_plus|corner_detect|image_dspq|qhl|qhl_hvx|ubwcdma|run_main_on_hexagon|version (default: calculator_plus)
$(hsdk_usage_payload)
  --args <template>       Example arguments, @DOMAIN@ and @PD@ are substituted (default: -d @DOMAIN@ -U @PD@)
  --success-regex <ere>   Success line, case-insensitive (default depends on the example)
  --domain-name <name>    Run one DSP domain only (adsp|cdsp|cdsp1|gdsp0|...), default: every discovered domain
  --pd-mode <both|signed-only|unsigned-only>  (default: both)
  --timeout <s>           Timeout of each example run (default: 120)
  --healthcheck-timeout <s>  Timeout of fastrpc-healthcheck (default: 15)
  --clients <n|auto>      Overlapping example instances; auto: the domain's FastRPC
                          sessions (compute-cb nodes) less the daemon's, 2 when the
                          devicetree describes none (default: auto)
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

[ "$CLIENTS" = auto ] || hsdk_is_posint "$CLIENTS" || test_result_finish FAIL "$TESTNAME FAIL - --clients must be auto or a positive integer, got '$CLIENTS'"
hsdk_is_posint "$ROUNDS" || test_result_finish FAIL "$TESTNAME FAIL - --rounds must be a positive integer, got '$ROUNDS'"
hsdk_is_uint "$BG_LOAD" || test_result_finish FAIL "$TESTNAME FAIL - --bg-load must be a number, got '$BG_LOAD'"
ncpu=$(nproc 2>/dev/null || echo 1)
if [ "$CLIENTS" != auto ] && [ "$CLIENTS" -gt $((ncpu * 4)) ]; then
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
    # Each client process takes one of the domain's FastRPC sessions (its
    # compute-cb nodes) and the domain's daemon holds one, so more clients than
    # that would test session exhaustion, not overlap. auto uses exactly that.
    dclients=$CLIENTS
    if sessions=$(fastrpc_domain_session_count "$d"); then
        if [ "$CLIENTS" = auto ]; then
            dclients=$((sessions - 1))
            log_info "[HSDK-CONC] $dname offers $sessions FastRPC session(s) (compute-cb nodes), the daemon holds one: clients=auto -> $dclients"
            if [ "$dclients" -lt 2 ]; then
                test_result_record SKIP "$HSDK_EXAMPLE $dname pd=$pd: the devicetree gives the domain $sessions FastRPC session(s) and its daemon holds one, so two clients cannot overlap"
                continue
            fi
        elif [ "$sessions" -gt 1 ] && [ "$CLIENTS" -gt $((sessions - 1)) ]; then
            dclients=$((sessions - 1))
            log_warn "[HSDK-CONC] $dname offers $sessions FastRPC session(s) (compute-cb nodes), clients capped from $CLIENTS to $dclients"
        else
            log_info "[HSDK-CONC] $dname offers $sessions FastRPC session(s) (compute-cb nodes), $CLIENTS client(s)"
        fi
    else
        if [ "$CLIENTS" = auto ]; then
            dclients=2
        fi
        log_info "[HSDK-CONC] $dname: no devicetree fastrpc node labelled $dname, session count unknown, $dclients client(s)"
    fi
    if [ "$dclients" -gt $((ncpu * 4)) ]; then
        log_warn "[HSDK-CONC] $dname: clients $dclients above 4 x nproc ($ncpu), capped"
        dclients=$((ncpu * 4))
    fi
    r=1
    while [ "$r" -le "$ROUNDS" ]; do
        pids=""
        c=1
        kmark=$(kernel_log_mark 2>/dev/null) || kmark=""
        while [ "$c" -le "$dclients" ]; do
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
        while [ "$c" -le "$dclients" ]; do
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
        if kreason=$(fastrpc_kernel_window_check "$kmark" "$d" "$LOG_ROOT/r${r}_${dname}_pd${pd}.kfaults" "$HSDK_EXAMPLE r${r}_${dname}_pd${pd}"); then
            :
        else
            fail_reason="$fail_reason; $kreason"
        fi
        if [ -n "$fail_reason" ]; then
            test_result_record FAIL "$HSDK_EXAMPLE $dname pd=$pd round $r/$ROUNDS with $dclients overlapping clients: ${fail_reason#"; "}"
        else
            test_result_record PASS "$HSDK_EXAMPLE $dname pd=$pd round $r/$ROUNDS: $dclients overlapping clients all succeeded, kernel log clean, remoteproc running"
        fi
        r=$((r + 1))
    done
done
stop_bg_load

test_result_finish
