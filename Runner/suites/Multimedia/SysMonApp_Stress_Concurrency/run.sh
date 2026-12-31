#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Overlapping sysMonApp clients, a signed-PD FastRPC client beside them and CPU load on top.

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
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_sysmon.sh"

TESTNAME="SysMonApp_Stress_Concurrency"
# shellcheck disable=SC2034 # read by lib_sysmon.sh
SYSMON_SUITE_DIR="$SCRIPT_DIR"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=sysmon_cleanup
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

sysmon_defaults
SM_TESTS="8 9 14 16"
sysmon_parse_args "$@"
sysmon_prepare
sysmon_resolve_concurrency

# Real use: several sysMonApp clients on one DSP, a signed-PD FastRPC client
# beside them, and CPU load on top. Every client must pass, DSP stays up.
ntok=0
for tok in $SM_TESTS; do
    ntok=$((ntok + 1))
done
if [ "$ntok" -eq 0 ]; then
    test_result_finish FAIL "no test numbers given for the workers"
fi
pick=""
i=0
while [ "$i" -lt "$SM_WORKERS" ]; do
    j=0
    for tok in $SM_TESTS; do
        if [ "$j" -eq $((i % ntok)) ]; then
            pick="$pick $tok"
        fi
        j=$((j + 1))
    done
    i=$((i + 1))
done
log_info "workers=$SM_WORKERS tests:$pick"

sysmon_window_begin
sysmon_run_parallel par "$pick" || true
sysmon_window_check par || test_result_record FAIL "par: $SM_WIN_REASON, during overlapping sysMonApp clients"

rm -f "$SM_OUT/fr.rc" "$SM_OUT/fr.why"
sysmon_window_begin
(
    sysmon_fastrpc_signed_check fastrpc_signed_mixed
    fr_s=$?
    printf '%s\n' "$SM_FR_REASON" >"$SM_OUT/fr.why"
    printf '%s\n' "$fr_s" >"$SM_OUT/fr.rc"
) &
fr_pid=$!
sysmon_run_parallel mixed "$pick" || true
wait "$fr_pid" 2>/dev/null || true
fr_rc=$(cat "$SM_OUT/fr.rc" 2>/dev/null) || fr_rc=""
fr_why=$(cat "$SM_OUT/fr.why" 2>/dev/null) || fr_why=""
case "$fr_rc" in
    0) test_result_record PASS "mixed: signed-PD $fr_why beside sysMonApp" ;;
    2) test_result_record SKIP "mixed: signed-PD FastRPC client not run: $fr_why" ;;
    1) test_result_record FAIL "mixed: signed-PD $fr_why, beside sysMonApp" ;;
    *) test_result_record FAIL "mixed: the signed-PD fastrpc_test client left no status in $SM_OUT/fr.rc" ;;
esac
sysmon_window_check mixed || test_result_record FAIL "mixed: $SM_WIN_REASON, with a FastRPC client beside sysMonApp"

sysmon_cpu_load_start "$SM_LOAD_CPUS"
log_info "CPU load: $SM_LOAD_CPUS busy loops pids:$SM_LOAD_PIDS"
sysmon_window_begin
sysmon_run_parallel load "$pick" || true
sysmon_window_check load || test_result_record FAIL "load: $SM_WIN_REASON, under CPU load"
sysmon_cpu_load_stop

sysmon_thermal_report
test_result_finish
