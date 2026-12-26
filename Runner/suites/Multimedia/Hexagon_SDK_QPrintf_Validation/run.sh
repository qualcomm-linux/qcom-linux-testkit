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

TESTNAME="Hexagon_SDK_QPrintf_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXAMPLES_DIR="${SDK_EXAMPLES_DIR:-/opt/hexagon-sdk-examples}"
EXAMPLES_URL="${SDK_EXAMPLES_URL:-}"
EXAMPLE="${SDK_EXAMPLE:-qprintf}"
EXAMPLE_ARGS="${SDK_EXAMPLE_ARGS:--d @DOMAIN@ -U @PD@}"
SKEL_NAME="${SDK_SKEL:-}"
SUCCESS_PATTERN="${SUCCESS_PATTERN:-[Ss]uccess|SUCCESS|PASSED}"
QPRINTF_PATTERN="${QPRINTF_PATTERN:-qprintf|QPRINTF|HVX|[Vv][0-9]+[[:space:]]*[=:]}"
MIN_QPRINTF_LINES="${MIN_QPRINTF_LINES:-1}"
FARF_MASK="${FARF_MASK:-0x1f}"
CLI_DOMAIN_NAME="${DOMAIN_NAME:-}"
# shellcheck disable=SC2034 # consumed by resolve_domains_to_test
CLI_DOMAIN="${DOMAIN:-}"
PD_MODE="${PD_MODE:-both}"
TIMEOUT="${TIMEOUT:-60}"
# shellcheck disable=SC2034 # consumed by lib_fastrpc.sh
DOMAIN_MODE="all-supported"
# shellcheck disable=SC2034 # consumed by requested_pds
UNSIGNED_PD_FLAG=0
BAD_OPTION=""

usage() {
    cat <<USAGE
Usage: $0 [options]
  --examples-dir DIR   Hexagon SDK example payload (default $EXAMPLES_DIR)
  --examples-url URL   tarball to fetch when the directory is absent
  --example NAME       example binary (default $EXAMPLE)
  --example-args STR   arguments; @DOMAIN@ and @PD@ (0 signed, 1 unsigned) are substituted
  --skel NAME          DSP skel file name (default lib<example>_skel.so)
  --domain-name NAME   one FastRPC domain (adsp, cdsp, ...); default discover all
  --pd-mode MODE       both|signed-only|unsigned-only (default both)
  --farf-mask MASK     runtime FARF mask written to <example>.farf (default $FARF_MASK)
  --success-pattern RE regex of the example's success line
  --qprintf-pattern RE regex of the DSP-side qprintf lines
  --min-lines N        required qprintf line count (default $MIN_QPRINTF_LINES)
  --timeout SEC        per-run timeout (default $TIMEOUT)
  -h, --help
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --examples-dir) EXAMPLES_DIR="$2"; shift 2 ;;
        --examples-url) EXAMPLES_URL="$2"; shift 2 ;;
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
        -h|--help) usage; test_result_finish SKIP "help requested" ;;
        *) BAD_OPTION="$1"; break ;;
    esac
done
if [ -n "$BAD_OPTION" ]; then
    usage
    test_result_finish FAIL "unknown or incomplete option: $BAD_OPTION"
fi
case "$PD_MODE" in both|signed-only|unsigned-only) ;; *)
    test_result_finish FAIL "invalid --pd-mode '$PD_MODE', expected both, signed-only or unsigned-only" ;;
esac
case "$TIMEOUT:$MIN_QPRINTF_LINES" in
    *[!0-9:]*|:*|*:) test_result_finish FAIL "--timeout and --min-lines must be positive integers, got '$TIMEOUT' '$MIN_QPRINTF_LINES'" ;;
esac
[ "$TIMEOUT" -gt 0 ] || test_result_finish FAIL "--timeout must be positive"

RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
FARF_FILE=""
cleanup() {
    hq_cleanup
}
trap cleanup EXIT
trap 'cleanup; test_result_finish FAIL "interrupted"' HUP INT TERM

log_info "selection: examples_dir=$EXAMPLES_DIR example=$EXAMPLE args='$EXAMPLE_ARGS' domain_name='${CLI_DOMAIN_NAME:-auto}' pd_mode=$PD_MODE farf_mask=$FARF_MASK timeout=$TIMEOUT"

if ! isroot; then
    test_result_finish SKIP "$TESTNAME needs root to use FastRPC endpoints"
fi

hq_prepare
hq_rc=$?
if [ "$hq_rc" -eq 1 ]; then
    test_result_finish SKIP "$HQ_SKIP_REASON"
elif [ "$hq_rc" -ne 0 ]; then
    test_result_finish FAIL "cannot write FARF mask file under $EXAMPLES_DIR"
fi

targets="$(hq_targets)"
if [ -z "$targets" ]; then
    test_result_finish SKIP "no runnable FastRPC domain/PD (healthcheck, else remoteproc running plus /dev/fastrpc-* endpoint)"
fi
log_info "targets (domain pd):"
printf '%s\n' "$targets"

ran=0
for dom in $(printf '%s\n' "$targets" | awk '{print $1}' | sort -u); do
    dname="$(domain_to_name "$dom")"
    for pd in $(printf '%s\n' "$targets" | awk -v d="$dom" '$1==d {print $2}'); do
        case "$pd" in 0) pdn=signed ;; *) pdn=unsigned ;; esac
        tag="$dname-$pdn"
        ran=$((ran + 1))
        if hq_run_one "$tag" "$dom" "$pd"; then
            test_result_record PASS "$tag: $HQ_REASON"
        else
            test_result_record FAIL "$tag: $HQ_REASON"
        fi
    done
done
test_result_finish
