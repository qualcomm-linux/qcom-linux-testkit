#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Loops the test set for DURATION, checking every iteration, CDSP state, the signed-PD FastRPC client and KPI drift.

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

TESTNAME="SysMonApp_Stress_Stability"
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

# Loop the test set for DURATION seconds (or ITERATIONS rounds when set).
# Every iteration must pass; every ITER_CHECK minutes the signed-PD FastRPC
# client must still pass; KPI may not drop more than DRIFT_PCT percent below
# the first iteration of this run (self-baseline, same board and build).
# After every iteration no sysMonApp process may be left, and the FastRPC
# daemons, which hold the DSP sessions between clients, may not gain more
# than FD_GROWTH descriptors over their usage after the first iteration.
start=$(get_monotonic_seconds)
last_check=$start
it=0
stop=0
dmn0=""
mem0=$(sysmon_mem_available)
fr_absent=0
if [ ! -x "$SM_BIN_DIR/fastrpc_test" ]; then
    fr_absent=1
    test_result_record SKIP "signed-PD FastRPC client check not run: no executable $SM_BIN_DIR/fastrpc_test (the image does not ship fastrpc_test there; pass --bin-dir)"
fi
loop_mark=$(kernel_log_mark 2>/dev/null) || loop_mark=""
while [ "$stop" -eq 0 ]; do
    it=$((it + 1))
    bad=0
    for t in $SM_TESTS; do
        sysmon_run_test "it${it}_$t" "$t"
        if [ "$SM_WIN_RC" -ne 0 ] || [ "$SM_VERDICT" != PASS ]; then
            if [ "$SM_VERDICT" = NOHMX ] && [ "$SM_WIN_RC" -eq 0 ]; then
                continue
            fi
            test_result_record FAIL "iteration $it test $t: verdict $SM_VERDICT ($SM_REASON), kernel window: ${SM_WIN_REASON:-clean}; first failing iteration"
            bad=1
            break
        fi
        if [ -n "$SM_KPI" ]; then
            if [ "$it" -eq 1 ]; then
                printf '%s\n' "$SM_KPI" >"$SM_OUT/base_$t.kpi"
            elif [ -f "$SM_OUT/base_$t.kpi" ]; then
                base=$(cat "$SM_OUT/base_$t.kpi")
                floor=$(awk -v b="$base" -v p="$SM_DRIFT_PCT" 'BEGIN { printf "%.6f", b * (100 - p) / 100 }')
                log_info "DRIFT it=$it test=$t kpi=$SM_KPI $SM_UNIT first=$base floor=$floor (drift ${SM_DRIFT_PCT}%)"
                if sysmon_num_lt "$SM_KPI" "$floor"; then
                    test_result_record FAIL "iteration $it test $t: kpi $SM_KPI $SM_UNIT is below $floor (first iteration $base minus ${SM_DRIFT_PCT}%)"
                    bad=1
                    break
                fi
            fi
        fi
    done
    [ "$bad" -eq 0 ] || break
    now=$(get_monotonic_seconds)
    if [ "$fr_absent" -eq 0 ] && [ $((now - last_check)) -ge $((SM_ITER_CHECK * 60)) ]; then
        last_check=$now
        if sysmon_fastrpc_signed_check "it${it}_fastrpc_signed"; then
            log_info "iteration $it: signed PD: $SM_FR_REASON"
        else
            test_result_record FAIL "iteration $it: signed PD: $SM_FR_REASON, during the sysMonApp loop"
            break
        fi
    fi
    left=$(sysmon_leftover_count)
    dmn=$(fastrpc_daemon_usage)
    [ -n "$dmn0" ] || dmn0=$dmn
    mem_now=$(sysmon_mem_available)
    log_info "HEALTH it=$it sysmonapp_left=$left fastrpc_daemons(count fds threads)='$dmn' (after it1 '$dmn0', max fd growth $SM_FD_GROWTH) memavail_kB=$mem_now (start $mem0, max drop ${SM_MEM_DROP_PCT}%)"
    if [ "$left" -gt 0 ]; then
        test_result_record FAIL "iteration $it: $left sysMonApp process(es) still alive after every step returned, stuck or leaked client"
        break
    fi
    dmn_n0=$(printf '%s\n' "$dmn0" | cut -d ' ' -f 1)
    dmn_fd0=$(printf '%s\n' "$dmn0" | cut -d ' ' -f 2)
    dmn_n=$(printf '%s\n' "$dmn" | cut -d ' ' -f 1)
    dmn_fd=$(printf '%s\n' "$dmn" | cut -d ' ' -f 2)
    if [ "$dmn_n" -eq "$dmn_n0" ] && [ "$dmn_fd" -gt $((dmn_fd0 + SM_FD_GROWTH)) ]; then
        test_result_record FAIL "iteration $it: FastRPC daemon descriptors grew $dmn_fd0 -> $dmn_fd (limit +$SM_FD_GROWTH over the first iteration), session or buffer leak"
        break
    fi
    if [ "$dmn_n" -ne "$dmn_n0" ]; then
        test_result_record FAIL "iteration $it: FastRPC daemon count changed $dmn_n0 -> $dmn_n during the stress loop (a daemon restarted or died)"
        break
    fi
    mem_keep=$((100 - SM_MEM_DROP_PCT))
    if [ -n "$mem0" ] && [ -n "$mem_now" ] && [ "$mem_now" -lt $((mem0 * mem_keep / 100)) ]; then
        test_result_record FAIL "iteration $it: MemAvailable fell $mem0 -> $mem_now kB (more than ${SM_MEM_DROP_PCT}%), memory growth across iterations"
        break
    fi
    test_result_record PASS "iteration $it: all tests passed ($SM_TESTS), elapsed $((now - start))s, daemon fds=$dmn_fd memavail_kB=$mem_now"
    if [ "$SM_ITERATIONS" -gt 0 ]; then
        [ "$it" -lt "$SM_ITERATIONS" ] || stop=1
    elif [ $((now - start)) -ge "$SM_DURATION" ]; then
        stop=1
    fi
done
log_info "stability: $it iteration(s), FastRPC daemons '$dmn0' -> '$(fastrpc_daemon_usage)', MemAvailable kB $mem0 -> $(sysmon_mem_available)"

# Kernel log and CDSP state over the whole run, not only per step.
if [ -n "$loop_mark" ]; then
    # shellcheck disable=SC2034 # read by sysmon_window_check
    SM_MARK="$loop_mark"
    if ! sysmon_window_check "stability_total"; then
        test_result_record FAIL "$SM_WIN_REASON, somewhere in the $it-iteration run"
    fi
fi

sysmon_thermal_report
test_result_finish
