#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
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

# Only source once (idempotent)
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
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
. "$TOOLS/lib_fastrpc_call_mode.sh"

TESTNAME="FastRPC_Call_Mode_Consistency_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

if ! fcm_parse_args "$@"; then
    log_error "$TESTNAME: $FCM_PARSE_ERROR"
    test_result_finish FAIL "$TESTNAME invalid option: $FCM_PARSE_ERROR"
fi

cd "$SCRIPT_DIR" || test_result_finish FAIL "cannot cd to $SCRIPT_DIR"
log_info "-------------------Starting $TESTNAME Testcase----------------------------"
log_info "Kernel: $(uname -a 2>/dev/null || echo N/A)"
fcm_run_consistency
