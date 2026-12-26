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

TESTNAME="Hexagon_SDK_Example_Validation"
hsdk_prescan_example "$@"
RES_FILE="$SCRIPT_DIR/${TESTNAME}_${HSDK_EXAMPLE}.res"
test_result_init "${TESTNAME}_${HSDK_EXAMPLE}" "$RES_FILE" || exit 1
LOG_ROOT="$SCRIPT_DIR/results/${TESTNAME}_${HSDK_EXAMPLE}"
mkdir -p "$LOG_ROOT" || test_result_finish FAIL "$TESTNAME FAIL - cannot create evidence directory $LOG_ROOT"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Functional check: each selected Hexagon SDK example runs on every discovered DSP domain and PD, exits 0, prints its success line, with a clean kernel log and the DSP remoteproc still running.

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
  -h, --help              Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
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


trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

hsdk_prepare "$LOG_ROOT"

for pair in $HSDK_MATRIX; do
    d=${pair%%:*}
    pd=${pair##*:}
    dname=$(domain_to_name "$d")
    first_ver=""
    i=1
    while [ "$i" -le "$HSDK_REPEAT" ]; do
        tag="${dname}_pd${pd}_i${i}"
        fail_reason=""
        hsdk_klog_begin
        hsdk_exec "$tag" "$d" "$pd" "$LOG_ROOT"
        jreason=$(hsdk_judge "$tag" "$LOG_ROOT") || fail_reason="$jreason"
        state=$(hsdk_rproc_state "$d")
        if [ "$state" != "running" ] && [ "$state" != "unknown" ]; then
            fail_reason="$fail_reason; remoteproc of $dname is '$state' after the run"
        fi
        if kreason=$(hsdk_klog_check "$tag" "$LOG_ROOT"); then
            :
        else
            fail_reason="$fail_reason; $kreason"
        fi
        log_info "[HSDK-RUN] $tag rc=$(cat "$LOG_ROOT/$tag.rc") remoteproc=$state metric='$(hsdk_metric "$tag" "$LOG_ROOT")'"
        log_file_with_label EXAMPLE-OUT "$LOG_ROOT/$tag.log" 40
        if [ -z "$fail_reason" ] && [ "$HSDK_EXAMPLE" = "version" ]; then
            ver=$(hsdk_version_line "$tag" "$LOG_ROOT")
            if [ -z "$ver" ]; then
                fail_reason="empty DSP version string"
            elif [ -z "$first_ver" ]; then
                first_ver="$ver"
            elif [ "$ver" != "$first_ver" ]; then
                fail_reason="version string changed between repeats: '$first_ver' then '$ver'"
            fi
        fi
        if [ -n "$fail_reason" ]; then
            test_result_record FAIL "$HSDK_EXAMPLE $dname pd=$pd run $i/$HSDK_REPEAT: ${fail_reason#; }, log $LOG_ROOT/$tag.log"
        else
            test_result_record PASS "$HSDK_EXAMPLE $dname pd=$pd run $i/$HSDK_REPEAT succeeded with a clean kernel log"
        fi
        i=$((i + 1))
    done
done

test_result_finish
