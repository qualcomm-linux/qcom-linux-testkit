#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# FastRPC test group functional validation, see README.md. Engine: Runner/utils/lib_fastrpc_perf.sh

# shellcheck disable=SC2034 # FPP_* settings are consumed by lib_fastrpc_perf.sh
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
. "$TOOLS/lib_fastrpc_perf.sh"

TESTNAME="FastRPC_Perf_Latency_Functional_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted before the FastRPC runs completed"' HUP INT TERM

FPP_MODE="functional"
FASTRPC_TEST_BIN="${FASTRPC_TEST_BIN:-$FPP_DEFAULT_BIN}"
FASTRPC_TEST_SKEL_DIR="${FASTRPC_TEST_SKEL_DIR:-}"
FASTRPC_TEST_URL="${FASTRPC_TEST_URL:-}"
FPP_ARGS="${FASTRPC_TEST_ARGS:-$FPP_DEFAULT_ARGS}"
FPP_DOMAINS="${FASTRPC_DOMAINS:-auto}"
FPP_PDS="${FASTRPC_PDS:-both}"
FPP_GROUPS="${FASTRPC_GROUPS:-$FPP_DEFAULT_GROUPS}"
FPP_TIMEOUT="${TIMEOUT:-60}"
FPP_GOAL_FILE="${GOAL_FILE:-}"
FPP_SAMPLES="${SAMPLES:-1}"
FPP_WARMUP="${WARMUP:-0}"
FPP_ITERATIONS="${ITERATIONS:-1}"
FPP_DURATION="${DURATION:-0}"
FPP_BUDGET="${BUDGET:-300}"

usage() {
    cat <<EOF
Usage: $0 [--bin PATH] [--skel-dir DIR] [--url URL] [--args TEMPLATE]
          [--domains auto|LIST] [--pds both|signed|unsigned] [--groups LIST]
          [--timeout S] [--goal-file FILE] [--samples N] [--warmup N]
          [--iterations N] [--duration S] [--budget S]
Options map to the environment variables of the YAML, see README.md.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; test_result_finish SKIP "help requested" ;;
        --bin|--skel-dir|--url|--args|--domains|--pds|--groups|--timeout|--goal-file|--samples|--warmup|--iterations|--duration|--budget)
            if [ $# -lt 2 ]; then
                usage
                test_result_finish FAIL "Option $1 needs a value"
            fi
            fpp_cli "$1" "$2"
            shift 2
            ;;
        *)
            usage
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

if ! check_dependencies awk sed grep sort find tr; then
    test_result_finish SKIP "Image lacks required utilities (awk sed grep sort find tr)"
fi
FPP_RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory under $PWD/results"

fpp_execute
test_result_finish
