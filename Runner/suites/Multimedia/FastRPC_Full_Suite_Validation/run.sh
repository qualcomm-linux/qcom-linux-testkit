#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC_Full_Suite_Validation: complete fastrpc_test list per DSP domain and PD, one result line per test (functional sanity).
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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_fastrpc_fullsuite.sh"

TESTNAME="FastRPC_Full_Suite_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

if ! ffs_parse_args "$@"; then
    ffs_usage
    test_result_finish FAIL "$TESTNAME invalid command line: $FFS_ARG_ERR"
fi
if [ "$FFS_ARG_HELP" -eq 1 ]; then
    echo "Usage: $0 [options]"
    ffs_usage
    test_result_finish SKIP "help requested, no test was run"
fi
cd "$SCRIPT_DIR" || test_result_finish FAIL "cannot enter $SCRIPT_DIR"

ffs_prepare "$TESTNAME"
log_info "[FFS] suite=$TESTNAME level=functional groups:$FFS_COMBOS"
ran=0
notrun=""
for combo in $FFS_COMBOS; do
    if ffs_deadline_reached; then
        notrun="$notrun $(ffs_combo_tag "$combo")"
        continue
    fi
    ffs_run_group "$combo"
    ran=$((ran + 1))
    ffs_record "$FFS_VERDICT" "$FFS_REASON"
done
printf '%s' "$FFS_NOT_RUNNABLE" | while IFS= read -r line; do
    [ -n "$line" ] && log_info "[FFS] not runnable (reported, not counted): $line"
done
if [ -n "$notrun" ]; then
    test_result_record FAIL "run deadline ${FFS_DEADLINE}s reached after $ran group(s), not run:$notrun, raise DEADLINE or select fewer domains"
fi
log_info "[FFS] groups run=$ran pass=$TEST_RESULT_PASS_COUNT fail=$TEST_RESULT_FAIL_COUNT skip=$TEST_RESULT_SKIP_COUNT"
test_result_finish
