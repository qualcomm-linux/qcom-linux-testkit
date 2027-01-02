#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC_Full_Suite_Inventory_Validation: every test library of the test directory is run and reported exactly once (integrity cross-check).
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

TESTNAME="FastRPC_Full_Suite_Inventory_Validation"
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
ffs_test_lib_dirs >"$FFS_OUT/test_lib_dirs.txt"
log_info "[FFS] test library directories: $(tr '\n' ' ' <"$FFS_OUT/test_lib_dirs.txt")"
while IFS= read -r d; do
    log_info "[FFS-INV] $d: $(find "$d" -maxdepth 1 -type f -name '*.so*' 2>/dev/null | sed 's|.*/||' | sort | tr '\n' ' ')"
done <"$FFS_OUT/test_lib_dirs.txt"
for combo in $FFS_COMBOS; do
    if ffs_deadline_reached; then
        test_result_record FAIL "run deadline ${FFS_DEADLINE}s reached before $(ffs_combo_tag "$combo")"
        continue
    fi
    ffs_run_group "$combo" inventory
    if [ "$FFS_VERDICT" = FAIL ]; then
        ffs_record FAIL "$FFS_REASON"
        continue
    fi
    if [ "$FFS_VERDICT" = SKIP ]; then
        ffs_record SKIP "$FFS_REASON"
        continue
    fi
    if grep -E -q 'Error loading ' "$FFS_LOG"; then
        grep -E 'Error loading ' "$FFS_LOG" | head -n 10 | while IFS= read -r line; do
            printf '[FFS-LOAD] %s\n' "$line"
        done
        ffs_record FAIL "$FFS_TAG: a test library failed to load and was silently not run (dlopen error above)"
        continue
    fi
    ffs_inventory_check "$FFS_TAG" "$FFS_LOG" "$FFS_TESTS" "$FFS_OUT/test_lib_dirs.txt"
    case "$?" in
        0) ffs_record PASS "$FFS_TAG: every test library was run and reported once ($FFS_N_PASS passed, $FFS_N_SKIP not applicable)" ;;
        1) ffs_record FAIL "$FFS_INV_REASON" ;;
        *) ffs_record SKIP "$FFS_TAG: $FFS_INV_REASON" ;;
    esac
done
test_result_finish
