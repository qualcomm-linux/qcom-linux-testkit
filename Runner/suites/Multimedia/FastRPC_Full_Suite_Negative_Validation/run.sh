#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC_Full_Suite_Negative_Validation: bad fastrpc_test options are rejected cleanly without running a test or disturbing a DSP.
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

TESTNAME="FastRPC_Full_Suite_Negative_Validation"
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

ffs_install_traps
ffs_seed_clock
FFS_OUT="$(test_create_run_directory "$PWD/results/$TESTNAME")" || test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
if ! ffs_find_binary; then
    test_result_finish "$FFS_MISSING_CLASS" "$FFS_MISSING_REASON"
fi
ffs_require_root
log_info "[FFS] target: $(uname -a 2>/dev/null)"
log_info "[FFS] client: $FFS_BIN"
# Remoteproc states before, compared after all cases.
before="$FFS_OUT/rproc.before"
after="$FFS_OUT/rproc.after"
snap_rproc() {
    for r in /sys/class/remoteproc/remoteproc*; do
        [ -d "$r" ] || continue
        printf '%s %s %s\n' "$(basename "$r")" "$(cat "$r/name" 2>/dev/null)" "$(cat "$r/state" 2>/dev/null)"
    done
}
snap_rproc >"$before"
ffs_window_open
n=0
# case_run NAME EXPECTED-TEXT ARG...: the client must exit non-zero, print the
# text, and print no per-test result line.
case_run() {
    cname="$1"
    ctext="$2"
    shift 2
    n=$((n + 1))
    clog="$FFS_OUT/case_$n.log"
    log_info "[FFS] step=negative case=$cname cmd=./$FFS_BIN_NAME $*"
    (
        cd "$FFS_RUN_DIR" || exit 127
        TMPDIR="$clog.tmp"
        mkdir -p "$TMPDIR" 2>/dev/null || true
        export TMPDIR
        diag_run_with_timeout 30 "./$FFS_BIN_NAME" "$@"
    ) >"$clog" 2>&1
    crc=$?
    while IFS= read -r l; do printf '[FFS-OUT] %s\n' "$l"; done <"$clog"
    log_info "[FFS] case=$cname rc=$crc"
    if [ "$crc" -eq 124 ]; then
        test_result_record FAIL "$cname: client hung (timeout 30s) on a rejected option"
    elif [ "$crc" -eq 0 ]; then
        test_result_record FAIL "$cname: client exited 0 for a rejected option"
    elif [ -n "$ctext" ] && ! grep -F -q "$ctext" "$clog"; then
        test_result_record FAIL "$cname: expected message '$ctext' not printed (rc=$crc)"
    elif ! grep -q 'Usage' "$clog" && [ "$cname" != no_usage_ok ]; then
        test_result_record FAIL "$cname: usage text not printed (rc=$crc)"
    elif grep -q '^\[\(PASS\|FAIL\|SKIP\)\]' "$clog"; then
        test_result_record FAIL "$cname: a test ran although the options were rejected"
    else
        test_result_record PASS "$cname: rejected with rc=$crc, message and usage printed, no test ran"
    fi
}
case_run bad_target "Invalid target platform" -t bogus_target
case_run bad_arch "Invalid architecture version" -a v99
case_run unknown_option "" -Z
case_run missing_domain_value "" -d
snap_rproc >"$after"
if cmp -s "$before" "$after"; then
    test_result_record PASS "remoteproc states unchanged by the rejected invocations"
else
    log_info "[FFS] remoteproc before:"; cat "$before"
    log_info "[FFS] remoteproc after:"; cat "$after"
    test_result_record FAIL "remoteproc states changed during rejected invocations: $(diff "$before" "$after" | grep '^[<>]' | tr '\n' ';')"
fi
FFS_VERDICT=PASS
FFS_REASON=""
ffs_window_check negative "$FFS_OUT/negative"
ffs_apply_kernel negative "$?"
case "$FFS_VERDICT" in
    FAIL) test_result_record FAIL "$FFS_REASON" ;;
    SKIP) test_result_finish_skip_unless_failed "$FFS_REASON" ;;
    *) test_result_record PASS "no FastRPC, remoteproc or SMMU fault in the kernel log during the cases" ;;
esac
test_result_finish
