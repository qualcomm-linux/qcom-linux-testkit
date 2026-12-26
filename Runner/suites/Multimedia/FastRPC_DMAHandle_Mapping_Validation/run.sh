#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# FastRPC_DMAHandle_Mapping_Validation
# Config 2/overlay build required: the FastRPC base-test payload with the
# dmahandle groups is not part of the base image.
# shellcheck disable=SC2034 # FDH_* settings are read by fdh_run_suite.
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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_fastrpc_dmahandle.sh"

TESTNAME="FastRPC_DMAHandle_Mapping_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

FDH_KEYWORDS="nomap specific_address_map prot_flags"
FDH_MODE="functional"
FDH_EXPECT_ERRORS=0

if ! fdh_parse_args "$@"; then
    fdh_usage "$0" >&2
    test_result_finish FAIL "$FDH_ARG_ERROR"
fi
if [ "$FDH_SHOW_HELP" -eq 1 ]; then
    fdh_usage "$0"
    test_result_finish SKIP "usage requested, nothing was run"
fi

fdh_run_suite
