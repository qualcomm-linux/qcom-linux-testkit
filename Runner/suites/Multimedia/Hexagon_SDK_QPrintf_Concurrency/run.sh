#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# shellcheck disable=SC2034 # globals shared with the sourced helper libraries
# Hexagon SDK qprintf example on FastRPC domains, signed and unsigned PD.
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
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_hexagon_qprintf.sh"

TESTNAME="Hexagon_SDK_QPrintf_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

SDK_DIR=""
APP_DIR=""
EXAMPLE="qprintf"
EXAMPLE_ARGS="-d @DOMAIN@ -U @PD@"
SKEL_NAME=""
SUCCESS_PATTERN="[Ss]uccess|SUCCESS|PASSED"
QPRINTF_PATTERN="."
MIN_QPRINTF_LINES="1"
FARF_MASK="0x1f"
CLI_DOMAIN_NAME=""
# shellcheck disable=SC2034 # consumed by resolve_domains_to_test
CLI_DOMAIN=""
PD_MODE="both"
TIMEOUT="60"
# shellcheck disable=SC2034 # consumed by lib_fastrpc.sh
DOMAIN_MODE="all-supported"
# shellcheck disable=SC2034 # consumed by requested_pds
UNSIGNED_PD_FLAG=0
CLIENTS="auto"
BAD_OPTION=""

usage() {
    cat <<USAGE
Usage: $0 [options]
$(hq_usage_payload)
  --example NAME       example binary (default $EXAMPLE)
  --example-args STR   arguments; @DOMAIN@ and @PD@ (0 signed, 1 unsigned) are substituted
  --skel NAME          DSP skel file name (default lib<example>_skel.so)
  --domain-name NAME   one FastRPC domain (adsp, cdsp, ...); default discover all
  --pd-mode MODE       both|signed-only|unsigned-only (default both)
  --farf-mask MASK     runtime FARF mask written to <example>.farf (default $FARF_MASK)
  --success-pattern RE regex of the example's success line
  --qprintf-pattern RE regex the DSP-relayed (adsprpc:) lines must match (default: any)
  --min-lines N        required DSP-relayed line count per run (default $MIN_QPRINTF_LINES)
  --timeout SEC        per-run timeout (default $TIMEOUT)
  --clients N|auto     overlapping clients per domain/PD target, at least 2; auto (default)
                       uses the domain's FastRPC sessions (compute-cb nodes) minus the
                       daemon's, or 2 when the devicetree does not give the count
  -h, --help
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) ;;
        -*) [ "$#" -ge 2 ] || test_result_finish FAIL "option $1 needs a value" ;;
    esac
    case "$1" in
        --sdk-dir) SDK_DIR="$2"; shift 2 ;;
        --app-dir) APP_DIR="$2"; shift 2 ;;
        --example) EXAMPLE="$2"; shift 2 ;;
        --example-args) EXAMPLE_ARGS="$2"; shift 2 ;;
        --skel) SKEL_NAME="$2"; shift 2 ;;
        --domain-name) CLI_DOMAIN_NAME="$2"; shift 2 ;;
        --pd-mode) PD_MODE="$2"; shift 2 ;;
        --farf-mask) FARF_MASK="$2"; shift 2 ;;
        --success-pattern) SUCCESS_PATTERN="$2"; shift 2 ;;
        --qprintf-pattern) QPRINTF_PATTERN="$2"; shift 2 ;;
        --min-lines) MIN_QPRINTF_LINES="$2"; shift 2 ;;
        --timeout) TIMEOUT="$2"; shift 2 ;;
        --clients) CLIENTS="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) BAD_OPTION="$1"; break ;;
    esac
done
if [ -n "$BAD_OPTION" ]; then
    usage
    test_result_finish FAIL "unknown or incomplete option: $BAD_OPTION"
fi
case "$PD_MODE" in
    both|signed-only|unsigned-only) ;;
    *) test_result_finish FAIL "invalid --pd-mode '$PD_MODE', expected both, signed-only or unsigned-only" ;;
esac
case "$CLIENTS" in
    auto) ;;
    ""|*[!0-9]*|0|1) test_result_finish FAIL "--clients must be auto or an integer >= 2, got '$CLIENTS'" ;;
esac
case "$TIMEOUT:$MIN_QPRINTF_LINES" in
    *[!0-9:]*|:*|*:) test_result_finish FAIL "--timeout and --min-lines must be positive integers, got '$TIMEOUT' '$MIN_QPRINTF_LINES'" ;;
esac
[ "$TIMEOUT" -gt 0 ] || test_result_finish FAIL "--timeout must be positive"

RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
FARF_FILE=""
# shellcheck disable=SC2317 # called from the EXIT and signal traps
cleanup() {
    hq_cleanup
}
trap cleanup EXIT
trap 'cleanup; test_result_finish FAIL "interrupted"' HUP INT TERM

log_info "selection: sdk_dir=${SDK_DIR:-none} app_dir=${APP_DIR:-none} example=$EXAMPLE args='$EXAMPLE_ARGS' domain_name='${CLI_DOMAIN_NAME:-auto}' pd_mode=$PD_MODE farf_mask=$FARF_MASK timeout=$TIMEOUT"

if ! isroot; then
    test_result_finish SKIP "$TESTNAME needs root to use FastRPC endpoints"
fi

hq_prepare
hq_rc=$?
if [ "$hq_rc" -eq 1 ]; then
    test_result_finish SKIP "$HQ_PREP_REASON"
elif [ "$hq_rc" -ne 0 ]; then
    test_result_finish FAIL "$HQ_PREP_REASON"
fi

targets="$(hq_targets)"
if [ -z "$targets" ]; then
    hq_no_targets_verdict
fi
if [ -s "$RESULT_DIR/noskel.txt" ]; then
    log_warn "domains without a payload skeleton for their DSP (not run):"
    cat "$RESULT_DIR/noskel.txt"
fi
log_info "targets (domain pd skel_dir):"
printf '%s\n' "$targets"
# Each target gets CLIENTS overlapping clients of the example; each client takes
# one FastRPC session of the domain (its compute-cb nodes), and the domain's
# daemon holds one, so the count is capped below that.
while read -r dom pd _skel; do
    [ -n "$dom" ] || continue
    dname="$(domain_to_name "$dom")"
    case "$pd" in
        0) pdn=signed ;;
        *) pdn=unsigned ;;
    esac
    if sessions=$(fastrpc_domain_session_count "$dom"); then
        capacity=$((sessions - 1))
        [ "$capacity" -ge 2 ] || capacity=2
        if [ "$CLIENTS" = auto ]; then
            nclients=$capacity
            log_info "$dname offers $sessions FastRPC session(s) (compute-cb nodes), one held by the daemon: $nclients client(s) (detected, --clients auto)"
        elif [ "$sessions" -gt 2 ] && [ "$CLIENTS" -gt "$capacity" ]; then
            nclients=$capacity
            log_warn "$dname offers $sessions FastRPC session(s) (compute-cb nodes), --clients $CLIENTS capped to $nclients"
        else
            nclients=$CLIENTS
            log_info "$dname offers $sessions FastRPC session(s) (compute-cb nodes), $nclients client(s) (--clients override)"
        fi
    elif [ "$CLIENTS" = auto ]; then
        nclients=2
        log_info "$dname: no devicetree fastrpc node labelled $dname, session count unknown, $nclients client(s) (generic minimum for an overlap, --clients auto)"
    else
        nclients=$CLIENTS
        log_info "$dname: no devicetree fastrpc node labelled $dname, session count unknown, $nclients client(s) (--clients override)"
    fi
    pids=""
    c=1
    while [ "$c" -le "$nclients" ]; do
        tag="$dname-$pdn-c$c"
        (
            hq_run_one "$tag" "$dom" "$pd"
            case $? in
                0) echo "PASS $tag $HQ_REASON" >"$RESULT_DIR/$tag.verdict" ;;
                2) echo "SKIP $tag $HQ_REASON" >"$RESULT_DIR/$tag.verdict" ;;
                *) echo "FAIL $tag $HQ_REASON" >"$RESULT_DIR/$tag.verdict" ;;
            esac
        ) &
        pids="$pids $!"
        c=$((c + 1))
    done
    for p in $pids; do
        wait "$p"
    done
    c=1
    while [ "$c" -le "$nclients" ]; do
        tag="$dname-$pdn-c$c"
        if [ -f "$RESULT_DIR/$tag.verdict" ]; then
            read -r verdict rest <"$RESULT_DIR/$tag.verdict"
            test_result_record "$verdict" "concurrent client ($nclients overlapping) $rest"
        else
            test_result_record FAIL "concurrent client ($nclients overlapping) $tag produced no verdict"
        fi
        c=$((c + 1))
    done
done <"$RESULT_DIR/targets.txt"
test_result_finish
