#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared helpers of the SysMonApp_Stress_* suites. They drive the sysMonApp
# HLOS binary (Hexagon DSP stress tests) against the CDSP and judge each step
# from the tool's own status lines, the kernel log window of the step and the
# CDSP remoteproc state. Needs functestlib.sh and lib_fastrpc.sh sourced first.
#
# sysMonApp is a standalone ARM64 tool that no image ships. It comes from the
# path the user pushed to the target (--bin, the binary or its directory),
# else from the directory the CI controller staged the hosted sysMonApp in
# (APP_FALLBACK_DIR, --app-dir), else from PATH. Nothing is downloaded here.
SYSMON_PAYLOAD_FILE="sysMonApp"

# sysmon_defaults
# Set every tunable to its default. The suite runner may change a default after
# this call, and the command-line options override them.
sysmon_defaults() {
    SYSMON_BIN=""
    SYSMON_APP_DIR=""
    SYSMON_DIR=""
    SM_TESTS="all"
    SM_TIMEOUT="300"
    SM_CMD_FMT='{bin} stress {test}'
    SM_VTCM_FMT='{bin} vtcm {t0} {t1} unsigned'
    SM_PASS_RE="(^|[^A-Za-z])(PASS|PASSED|SUCCESS)([^A-Za-z]|$)"
    SM_FAIL_RE="(^|[^A-Za-z])(FAIL|FAILED|ERROR|MISMATCH|ASSERT|ABORT)([^A-Za-z]|$)"
    SM_NOHMX_RE="(HMX|hmx).*(not (supported|available|present)|unsupported)"
    SM_KPI_RE="[0-9]+([.][0-9]+)? *(GB/s|MB/s|GiB/s|MiB/s|MPPS|Mpps)"
    SM_DOMAIN="cdsp"
    SM_BIN_DIR="/usr/bin"
    SM_DURATION="300"
    SM_ITERATIONS="0"
    SM_ITER_CHECK="1"
    SM_DRIFT_PCT="25"
    SM_MEM_DROP_PCT="20"
    SM_FD_GROWTH="4"
    SM_WARMUP="1"
    SM_SAMPLES="5"
    SM_GOAL_MIN=""
    SM_WORKERS="auto"
    SM_LOAD_CPUS="auto"
    SM_VTCM_PAIRS="0:0 0:1 1:1"
    SM_HMX_TESTS="28 29"
    SM_HVX_TESTS="8 9 14 16"
    SM_BAD_TESTS="0 30 99999"
    SM_OUT=""
}

# sysmon_is_uint VALUE: succeed for a non-empty decimal string of at most 9 digits.
sysmon_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 9 ]
}

# sysmon_safe_word VALUE: succeed for a value made of [A-Za-z0-9_.:/,-] only.
sysmon_safe_word() {
    case "$1" in
        ''|*[!A-Za-z0-9_.:/,-]*) return 1 ;;
    esac
    return 0
}

# sysmon_parse_args ARGS...
# Parse the options shared by all suites. Unknown options and invalid values
# finish the suite with FAIL, so the .res file is always published.
sysmon_parse_args() {
    while [ "$#" -gt 0 ]; do
        spa_opt="$1"
        case "$spa_opt" in
            -h|--help)
                sysmon_usage
                exit 0
                ;;
            --bin|--app-dir|--tests|--timeout|--cmd-fmt|--vtcm-fmt|--pass-re|--fail-re|--nohmx-re|--kpi-re|--domain|--bin-dir|--duration|--iterations|--iter-check|--drift-pct|--mem-drop-pct|--fd-growth|--warmup|--samples|--goal-min|--workers|--load-cpus|--vtcm-pairs|--hmx-tests|--hvx-tests|--bad-tests|--out)
                if [ "$#" -lt 2 ]; then
                    test_result_finish FAIL "option $spa_opt needs a value"
                fi
                spa_val="$2"
                shift 2
                ;;
            *)
                test_result_finish FAIL "unknown option: $spa_opt (see --help)"
                ;;
        esac
        case "$spa_opt" in
            --bin) SYSMON_BIN="$spa_val" ;;
            --app-dir) SYSMON_APP_DIR="$spa_val" ;;
            --tests) SM_TESTS="$spa_val" ;;
            --timeout) SM_TIMEOUT="$spa_val" ;;
            --cmd-fmt) SM_CMD_FMT="$spa_val" ;;
            --vtcm-fmt) SM_VTCM_FMT="$spa_val" ;;
            --pass-re) SM_PASS_RE="$spa_val" ;;
            --fail-re) SM_FAIL_RE="$spa_val" ;;
            --nohmx-re) SM_NOHMX_RE="$spa_val" ;;
            --kpi-re) SM_KPI_RE="$spa_val" ;;
            --domain) SM_DOMAIN="$spa_val" ;;
            --bin-dir) SM_BIN_DIR="$spa_val" ;;
            --duration) SM_DURATION="$spa_val" ;;
            --iterations) SM_ITERATIONS="$spa_val" ;;
            --iter-check) SM_ITER_CHECK="$spa_val" ;;
            --drift-pct) SM_DRIFT_PCT="$spa_val" ;;
            --mem-drop-pct) SM_MEM_DROP_PCT="$spa_val" ;;
            --fd-growth) SM_FD_GROWTH="$spa_val" ;;
            --warmup) SM_WARMUP="$spa_val" ;;
            --samples) SM_SAMPLES="$spa_val" ;;
            --goal-min) SM_GOAL_MIN="$spa_val" ;;
            --workers) SM_WORKERS="$spa_val" ;;
            --load-cpus) SM_LOAD_CPUS="$spa_val" ;;
            --vtcm-pairs) SM_VTCM_PAIRS="$spa_val" ;;
            --hmx-tests) SM_HMX_TESTS="$spa_val" ;;
            --hvx-tests) SM_HVX_TESTS="$spa_val" ;;
            --bad-tests) SM_BAD_TESTS="$spa_val" ;;
            --out) SM_OUT="$spa_val" ;;
        esac
    done
    for spa_pair in "timeout:$SM_TIMEOUT" "duration:$SM_DURATION" "iterations:$SM_ITERATIONS" "iter-check:$SM_ITER_CHECK" "drift-pct:$SM_DRIFT_PCT" "mem-drop-pct:$SM_MEM_DROP_PCT" "fd-growth:$SM_FD_GROWTH" "warmup:$SM_WARMUP" "samples:$SM_SAMPLES"; do
        if ! sysmon_is_uint "${spa_pair#*:}"; then
            test_result_finish FAIL "${spa_pair%%:*} must be a non-negative integer, got '${spa_pair#*:}'"
        fi
    done
    for spa_pair in "workers:$SM_WORKERS" "load-cpus:$SM_LOAD_CPUS"; do
        if [ "${spa_pair#*:}" != auto ] && ! sysmon_is_uint "${spa_pair#*:}"; then
            test_result_finish FAIL "${spa_pair%%:*} must be auto or a non-negative integer, got '${spa_pair#*:}'"
        fi
    done
    if [ "$SM_TIMEOUT" -lt 1 ] || [ "$SM_SAMPLES" -lt 1 ] || { [ "$SM_WORKERS" != auto ] && [ "$SM_WORKERS" -lt 1 ]; }; then
        test_result_finish FAIL "timeout, samples and workers must be at least 1"
    fi
    for spa_t in $SM_TESTS $SM_HMX_TESTS $SM_HVX_TESTS $SM_BAD_TESTS; do
        if ! sysmon_safe_word "$spa_t"; then
            test_result_finish FAIL "invalid test token '$spa_t'"
        fi
    done
    for spa_t in $SM_VTCM_PAIRS; do
        case "$spa_t" in
            [0-9]*:[0-9]*) ;;
            *) test_result_finish FAIL "VTCM pair '$spa_t' is not T0:T1 with numeric cases" ;;
        esac
    done
    if [ -n "$SM_GOAL_MIN" ]; then
        case "$SM_GOAL_MIN" in
            *[!0-9.]*|.|*.*.*) test_result_finish FAIL "goal-min must be a number, got '$SM_GOAL_MIN'" ;;
        esac
    fi
    SM_DOMID=$(name_to_domain "$SM_DOMAIN")
    if [ -z "$SM_DOMID" ]; then
        test_result_finish FAIL "unknown FastRPC domain '$SM_DOMAIN'"
    fi
}

# sysmon_usage: print the option list shared by the suites.
sysmon_usage() {
    cat <<USAGE
Usage: ./run.sh [options]
  --bin PATH              sysMonApp pushed to the target: the binary or the directory holding it
  --app-dir DIR           directory the CI controller staged the hosted sysMonApp in
                          (APP_FALLBACK_DIR); without both, sysMonApp from PATH
  --tests "N N .."|all    sysMonApp stress test numbers (default all)
  --timeout SEC           bound of each sysMonApp invocation (default 300)
  --cmd-fmt FMT           command template with {bin} {test}
  --vtcm-fmt FMT          command template with {bin} {t0} {t1}
  --pass-re/--fail-re/--nohmx-re/--kpi-re ERE   output parsing
  --domain NAME           DSP domain (default cdsp)   --bin-dir DIR   fastrpc_test location
  --duration SEC --iterations N --iter-check MIN --drift-pct PCT --mem-drop-pct PCT --fd-growth N  stability
  --warmup N --samples N --goal-min VALUE                           KPI
  --workers N|auto --load-cpus N|auto   concurrency (auto: detected on the DUT)
  --out DIR               evidence directory
USAGE
}

# sysmon_prepare
# Common prerequisites. Finishes with SKIP naming the missing item: not root,
# no payload, no runnable CDSP remoteproc. Starts the evidence directory.
sysmon_prepare() {
    if [ -z "$SM_OUT" ]; then
        SM_OUT="${SYSMON_SUITE_DIR:-.}/results/${TESTNAME}"
    fi
    mkdir -p "$SM_OUT" || test_result_finish FAIL "cannot create evidence directory $SM_OUT"
    log_info "suite=$TESTNAME tests='$SM_TESTS' timeout=${SM_TIMEOUT}s domain=$SM_DOMAIN out=$SM_OUT"
    log_info "cmd-fmt='$SM_CMD_FMT' vtcm-fmt='$SM_VTCM_FMT'"
    log_info "pass-re='$SM_PASS_RE' fail-re='$SM_FAIL_RE'"
    if [ "$(id -u 2>/dev/null)" != "0" ]; then
        test_result_finish SKIP "not root: sysMonApp needs FastRPC device access"
    fi
    sysmon_locate_payload
    sysmon_cdsp_state
    case "$?" in
        0) ;;
        1) test_result_finish SKIP "no runnable $SM_DOMAIN: no remoteproc for the domain was found" ;;
        *) test_result_finish SKIP "no runnable $SM_DOMAIN: remoteproc $SM_RP_PATH is $SM_RP_STATE, not running" ;;
    esac
    log_info "payload: bin=$SYSMON_BIN dir=$SYSMON_DIR; $SM_DOMAIN remoteproc $SM_RP_PATH state=$SM_RP_STATE"
    sysmon_thermal_snapshot "$SM_OUT/thermal-before.txt"
}

# sysmon_locate_payload
# Resolve SYSMON_BIN and SYSMON_DIR through fastrpc_payload_prepare (--bin,
# then --app-dir, then PATH) and, for a pushed or staged binary, put its
# directory on the library and DSP skeleton search paths. Ends the test with
# SKIP when sysMonApp is provided nowhere and FAIL when the given one is
# unusable.
sysmon_locate_payload() {
    fastrpc_payload_prepare sysMonApp "" "$SM_DOMID" "$SM_OUT" "$SYSMON_BIN" "$SYSMON_APP_DIR" sysMonApp
    case $? in
        0) ;;
        1) test_result_finish SKIP "sysMonApp not provided ($FASTRPC_PAYLOAD_REASON): push it and pass --bin (YAML SYSMON_BIN), or stage the hosted $SYSMON_PAYLOAD_FILE through APP_FALLBACK_DIR; no image ships sysMonApp" ;;
        2) test_result_finish FAIL "--bin: $FASTRPC_PAYLOAD_REASON" ;;
        *) test_result_finish FAIL "sysMonApp unusable: $FASTRPC_PAYLOAD_REASON" ;;
    esac
    SYSMON_BIN="$FASTRPC_APP_BIN"
    SYSMON_DIR="$FASTRPC_APP_DIR"
    if ! sysmon_safe_word "$SYSMON_BIN"; then
        test_result_finish FAIL "sysMonApp path '$SYSMON_BIN' holds characters outside [A-Za-z0-9_.:/,-], move it to a plain path"
    fi
    if [ "$FASTRPC_APP_SOURCE" != image ]; then
        fastrpc_payload_env "$SYSMON_DIR" "$SYSMON_DIR"
    fi
    log_info "sysMonApp source=$FASTRPC_APP_SOURCE bin=$SYSMON_BIN DSP_LIBRARY_PATH=${DSP_LIBRARY_PATH:-}"
}

# sysmon_cdsp_state
# Set SM_RP_PATH and SM_RP_STATE for the domain. Returns 0 running, 1 absent,
# 2 present but not running.
sysmon_cdsp_state() {
    SM_RP_PATH=""
    SM_RP_STATE=""
    scs_rec=$(fastrpc_remoteproc_domain_state "$SM_DOMID" 2>/dev/null) || return 1
    [ -n "$scs_rec" ] || return 1
    SM_RP_STATE=$(printf '%s' "$scs_rec" | cut -d'|' -f1)
    SM_RP_PATH=$(printf '%s' "$scs_rec" | cut -d'|' -f2)
    [ "$SM_RP_STATE" = running ] || return 2
    return 0
}

# sysmon_thermal_snapshot FILE: write "type temp" of each thermal zone.
sysmon_thermal_snapshot() {
    : >"$1" || return 1
    for sts_z in /sys/class/thermal/thermal_zone*; do
        [ -r "$sts_z/temp" ] || continue
        sts_t=$(cat "$sts_z/type" 2>/dev/null) || sts_t=unknown
        sts_v=$(cat "$sts_z/temp" 2>/dev/null) || sts_v=NA
        printf '%s %s\n' "$sts_t" "$sts_v" >>"$1"
    done
    return 0
}

# sysmon_thermal_report: log the before and after zone temperatures (milli-C).
sysmon_thermal_report() {
    sysmon_thermal_snapshot "$SM_OUT/thermal-after.txt"
    log_info "thermal zones before (type milli-C):"
    log_file_with_label THERMAL-BEFORE "$SM_OUT/thermal-before.txt" 40
    log_info "thermal zones after:"
    log_file_with_label THERMAL-AFTER "$SM_OUT/thermal-after.txt" 40
}

# sysmon_window_begin: open a kernel log window.
sysmon_window_begin() {
    SM_MARK=$(kernel_log_mark 2>/dev/null) || SM_MARK=""
}

# sysmon_window_check LABEL
# Judge the kernel log window since sysmon_window_begin and the domain state
# with fastrpc_kernel_window_check: a FastRPC/remoteproc fault block, a crash
# or recovery of the selected domain, an unreadable window, or a remoteproc
# that is no longer running. Returns 0 clean, 1 otherwise, with the deciding
# evidence in SM_WIN_REASON.
sysmon_window_check() {
    swc_label="$1"
    swc_rc=0
    SM_WIN_REASON=""
    SM_WIN_REASON=$(fastrpc_kernel_window_check "$SM_MARK" "$SM_DOMID" "$SM_OUT/$swc_label.win" "$swc_label") || swc_rc=1
    if [ "$swc_rc" -ne 0 ]; then
        log_fail "$swc_label: $SM_WIN_REASON"
    fi
    sysmon_cdsp_state
    swc_s=$?
    if [ "$swc_s" -ne 0 ]; then
        swc_why="$SM_DOMAIN remoteproc '${SM_RP_PATH:-none}' state='${SM_RP_STATE:-absent}', expected running"
        log_fail "$swc_label: $swc_why"
        if [ -n "$SM_WIN_REASON" ]; then
            SM_WIN_REASON="$SM_WIN_REASON; $swc_why"
        else
            SM_WIN_REASON=$swc_why
        fi
        swc_rc=1
    fi
    return "$swc_rc"
}

# sysmon_expand FMT KEY VALUE [KEY VALUE ...]
# Print FMT with {bin} and each {KEY} replaced. Values are validated words.
sysmon_expand() {
    sex_s="$1"
    shift
    sex_s=$(printf '%s' "$sex_s" | sed "s|{bin}|$SYSMON_BIN|g")
    while [ "$#" -ge 2 ]; do
        sysmon_safe_word "$2" || return 1
        sex_s=$(printf '%s' "$sex_s" | sed "s|{$1}|$2|g")
        shift 2
    done
    printf '%s\n' "$sex_s"
}

# sysmon_kpi_of FILE: print "value unit" of the last bandwidth/rate line, or nothing.
sysmon_kpi_of() {
    grep -Eo "$SM_KPI_RE" "$1" 2>/dev/null | tail -n 1 | awk '{
        s = $0; v = s; sub(/[^0-9.].*$/, "", v); u = s; sub(/^[0-9.]+ */, "", u); print v, u }'
}

# sysmon_fail_line FILE: print the first line holding a fail status token.
# The match is case-sensitive (status words are upper case) and a line that
# reports a zero count ("ERROR: 0", "MISMATCH = 0") is not a failure.
sysmon_fail_line() {
    grep -E "$SM_FAIL_RE" "$1" 2>/dev/null | grep -Ev '[:=][[:space:]]*0[[:space:]]*$' | head -n 1 | cut -c1-160
}

# sysmon_verdict RC LOGFILE
# Set SM_VERDICT to PASS, FAIL, HANG or NOHMX from the exit status and output.
# NOHMX needs exit status 0: a crash after "HMX not supported" stays a FAIL.
sysmon_verdict() {
    if [ "$1" -eq 124 ]; then
        SM_VERDICT=HANG
        SM_REASON="no result within ${SM_TIMEOUT}s"
    elif [ "$1" -eq 127 ] || [ "$1" -eq 126 ]; then
        SM_VERDICT=FAIL
        SM_REASON="sysMonApp could not be executed (exit $1)"
    elif [ "$1" -eq 0 ] && grep -Eq "$SM_NOHMX_RE" "$2" 2>/dev/null; then
        SM_VERDICT=NOHMX
        SM_REASON="DSP reports no HMX"
    elif [ -n "$(sysmon_fail_line "$2")" ]; then
        SM_VERDICT=FAIL
        SM_REASON="fail status in output: $(sysmon_fail_line "$2")"
    elif [ "$1" -ne 0 ]; then
        SM_VERDICT=FAIL
        SM_REASON="exit status $1"
    elif ! grep -Eiq "$SM_PASS_RE" "$2" 2>/dev/null; then
        SM_VERDICT=FAIL
        SM_REASON="exit 0 but no pass status line in the output"
    else
        SM_VERDICT=PASS
        SM_REASON="pass status reported"
    fi
}

# sysmon_exec LABEL CMDSTRING
# Run one sysMonApp command bounded by SM_TIMEOUT, log it to $SM_OUT/LABEL.log
# and set SM_VERDICT, SM_REASON, SM_RC, SM_KPI and SM_UNIT. Prints a step line
# and, for anything but PASS, the tail of the output.
sysmon_exec() {
    sxe_label="$1"
    sxe_cmd="$2"
    sxe_log="$SM_OUT/$sxe_label.log"
    log_info "STEP $sxe_label: $sxe_cmd (timeout ${SM_TIMEOUT}s)"
    set -f
    # shellcheck disable=SC2086 # the template is split into words on purpose
    set -- $sxe_cmd
    set +f
    run_with_timeout "$SM_TIMEOUT" "$@" >"$sxe_log" 2>&1
    SM_RC=$?
    sysmon_verdict "$SM_RC" "$sxe_log"
    sxe_k=$(sysmon_kpi_of "$sxe_log")
    SM_KPI=${sxe_k% *}
    SM_UNIT=${sxe_k#* }
    [ -n "$sxe_k" ] || { SM_KPI=""; SM_UNIT=""; }
    log_info "STEP $sxe_label: rc=$SM_RC verdict=$SM_VERDICT kpi=${SM_KPI:-none} ${SM_UNIT:-} ($SM_REASON), $(wc -l <"$sxe_log" | tr -d ' ') output lines"
    if [ "$SM_VERDICT" = PASS ]; then
        log_file_tail_with_label "OUT[$sxe_label]" "$sxe_log" 5
    else
        log_file_tail_with_label "OUT[$sxe_label]" "$sxe_log" 40
    fi
}

# sysmon_run_test LABEL TEST: run one stress test number (or "all") in its own window.
# Sets SM_WIN_RC (0 clean) besides the sysmon_exec variables.
sysmon_run_test() {
    srt_cmd=$(sysmon_expand "$SM_CMD_FMT" test "$2") || {
        SM_VERDICT=FAIL
        SM_REASON="test token '$2' is not a safe word"
        SM_WIN_RC=0
        SM_WIN_REASON=""
        return 0
    }
    sysmon_window_begin
    sysmon_exec "$1" "$srt_cmd"
    sysmon_window_check "$1"
    SM_WIN_RC=$?
}

# sysmon_run_vtcm LABEL T0 T1: run a two-thread VTCM pair in the unsigned PD.
sysmon_run_vtcm() {
    srv_cmd=$(sysmon_expand "$SM_VTCM_FMT" t0 "$2" t1 "$3") || {
        SM_VERDICT=FAIL
        SM_REASON="VTCM case '$2:$3' is not a safe word"
        SM_WIN_RC=0
        SM_WIN_REASON=""
        return 0
    }
    sysmon_window_begin
    sysmon_exec "$1" "$srv_cmd"
    sysmon_window_check "$1"
    SM_WIN_RC=$?
}

# sysmon_record LABEL
# Record the step as PASS, SKIP (no HMX) or FAIL from SM_VERDICT and SM_WIN_RC.
sysmon_record() {
    if [ "$SM_WIN_RC" -ne 0 ]; then
        test_result_record FAIL "$1: $SM_WIN_REASON (verdict $SM_VERDICT: $SM_REASON)"
        return 1
    fi
    case "$SM_VERDICT" in
        PASS) test_result_record PASS "$1: $SM_REASON, kpi=${SM_KPI:-none} ${SM_UNIT:-}" ;;
        NOHMX) test_result_record SKIP "$1: $SM_REASON" ;;
        *)
            test_result_record FAIL "$1: $SM_VERDICT: $SM_REASON (see $SM_OUT/$1.log)"
            return 1
            ;;
    esac
    return 0
}

# sysmon_run_list PREFIX "TESTS": run each test, record each. Returns 1 on any FAIL.
sysmon_run_list() {
    srl_rc=0
    for srl_t in $2; do
        sysmon_run_test "$1_$srl_t" "$srl_t"
        sysmon_record "$1_$srl_t" || srl_rc=1
    done
    return "$srl_rc"
}

# sysmon_fastrpc_signed_check LABEL
# Run the image's fastrpc_test once in the signed PD of the domain through
# fastrpc_run_transaction, from SM_BIN_DIR with the image FastRPC runtime
# layout, output in $SM_OUT/LABEL.log. Sets SM_FR_REASON.
# Returns: 0 PASS, 1 FAIL, 2 when fastrpc_test is not shipped at SM_BIN_DIR.
# Needs lib_diag.sh sourced (fastrpc_run_transaction).
# shellcheck disable=SC2034 # SM_FR_REASON is read by the suite runners
sysmon_fastrpc_signed_check() {
    sfc_log="$SM_OUT/$1.log"
    if [ ! -x "$SM_BIN_DIR/fastrpc_test" ]; then
        SM_FR_REASON="no executable $SM_BIN_DIR/fastrpc_test (the image does not ship fastrpc_test there; pass --bin-dir)"
        return 2
    fi
    (
        fastrpc_setup_runtime_layout >"$SM_OUT/$1.layout.log" 2>&1
        fastrpc_run_transaction "$SM_BIN_DIR" "$SM_TIMEOUT" "$sfc_log" -d "$SM_DOMID" -t linux -U 0
    )
    sfc_rc=$?
    if [ "$sfc_rc" -eq 0 ]; then
        SM_FR_REASON="fastrpc_test -d $SM_DOMID -U 0 reported success"
        return 0
    fi
    SM_FR_REASON="fastrpc_test -d $SM_DOMID -U 0 did not report success, see $sfc_log"
    log_file_tail_with_label FASTRPC-SIGNED "$sfc_log" 30
    return 1
}

# sysmon_median FILE: print the median, min and max of the numbers in FILE.
sysmon_stats() {
    sort -n "$1" | awk '{ v[NR] = $1 } END {
        if (NR == 0) exit 1
        m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
        printf "%.3f %.3f %.3f %d\n", m, v[1], v[NR], NR }'
}

# sysmon_num_lt A B: succeed when A < B (decimal numbers).
sysmon_num_lt() {
    awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'
}

# sysmon_cpu_load_start N / sysmon_cpu_load_stop: pinned-free busy loops.
# sysmon_resolve_concurrency
# Resolve SM_WORKERS and SM_LOAD_CPUS when they are auto. The workers fill the
# FastRPC sessions of SM_DOMID (its devicetree compute-cb nodes) left after the
# domain daemon and the signed-PD fastrpc_test client beside them, at least 2;
# without a devicetree count they are 2, the generic minimum for an overlap.
# The CPU load runs one busy loop per online CPU. Each value and where it came
# from is logged; an explicit value is kept as the operator's override.
sysmon_resolve_concurrency() {
    if [ "$SM_WORKERS" = auto ]; then
        if src_sessions=$(fastrpc_domain_session_count "$SM_DOMID"); then
            SM_WORKERS=$((src_sessions - 2))
            [ "$SM_WORKERS" -ge 2 ] || SM_WORKERS=2
            log_info "workers=$SM_WORKERS (auto: $SM_DOMAIN offers $src_sessions FastRPC session(s), one each kept for its daemon and the signed-PD client)"
        else
            SM_WORKERS=2
            log_info "workers=2 (auto: no devicetree fastrpc node labelled $SM_DOMAIN gives a session count, generic minimum for an overlap)"
        fi
    else
        log_info "workers=$SM_WORKERS (--workers override)"
    fi
    if [ "$SM_LOAD_CPUS" = auto ]; then
        SM_LOAD_CPUS=$(online_cpu_count)
        log_info "load-cpus=$SM_LOAD_CPUS (auto: one busy loop per online CPU)"
    else
        log_info "load-cpus=$SM_LOAD_CPUS (--load-cpus override)"
    fi
}

sysmon_cpu_load_start() {
    SM_LOAD_PIDS=""
    scl_i=0
    while [ "$scl_i" -lt "$1" ]; do
        (while :; do :; done) &
        SM_LOAD_PIDS="$SM_LOAD_PIDS $!"
        scl_i=$((scl_i + 1))
    done
}

sysmon_cpu_load_stop() {
    for scl_p in $SM_LOAD_PIDS; do
        kill "$scl_p" 2>/dev/null || true
        wait "$scl_p" 2>/dev/null || true
    done
    SM_LOAD_PIDS=""
    return 0
}

# sysmon_leftover_count: processes of the selected sysMonApp binary still alive (none once every
# step has returned; any left over is a stuck or leaked client).
sysmon_leftover_count() {
    slc_comm=$(basename "$SYSMON_BIN" | cut -c1-15)
    slc_n=0
    for slc_f in /proc/[0-9]*/comm; do
        [ "$(cat "$slc_f" 2>/dev/null)" = "$slc_comm" ] && slc_n=$((slc_n + 1))
    done
    echo "$slc_n"
}

# sysmon_mem_available: MemAvailable in kB.
sysmon_mem_available() {
    awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null
}

# sysmon_run_parallel PREFIX "TESTS"
# Start one sysMonApp worker per test token at the same time, wait for each
# PID and record one result per worker. The caller owns the kernel log window.
# Returns 1 when any worker failed or hung.
sysmon_run_parallel() {
    srp_pre="$1"
    srp_i=0
    srp_pids=""
    srp_rc=0
    for srp_t in $2; do
        srp_i=$((srp_i + 1))
        srp_cmd=$(sysmon_expand "$SM_CMD_FMT" test "$srp_t") || return 1
        srp_log="$SM_OUT/${srp_pre}_w$srp_i.log"
        rm -f "$SM_OUT/${srp_pre}_w$srp_i.rc"
        log_info "WORKER ${srp_pre}_w$srp_i: $srp_cmd"
        (
            set -f
            # shellcheck disable=SC2086 # the template is split into words on purpose
            set -- $srp_cmd
            run_with_timeout "$SM_TIMEOUT" "$@" >"$srp_log" 2>&1
            printf '%s\n' "$?" >"$SM_OUT/${srp_pre}_w$srp_i.rc"
        ) &
        srp_pids="$srp_pids $!"
    done
    for srp_p in $srp_pids; do
        wait "$srp_p" 2>/dev/null || true
    done
    srp_i=0
    for srp_t in $2; do
        srp_i=$((srp_i + 1))
        srp_log="$SM_OUT/${srp_pre}_w$srp_i.log"
        srp_r=$(cat "$SM_OUT/${srp_pre}_w$srp_i.rc" 2>/dev/null) || srp_r=125
        sysmon_verdict "$srp_r" "$srp_log"
        srp_k=$(sysmon_kpi_of "$srp_log")
        log_info "WORKER ${srp_pre}_w$srp_i test=$srp_t rc=$srp_r verdict=$SM_VERDICT kpi=${srp_k:-none} ($SM_REASON)"
        if [ "$SM_VERDICT" = PASS ]; then
            test_result_record PASS "${srp_pre}_w$srp_i test $srp_t: $SM_REASON"
        elif [ "$SM_VERDICT" = NOHMX ]; then
            test_result_record SKIP "${srp_pre}_w$srp_i test $srp_t: $SM_REASON"
        else
            log_file_tail_with_label "OUT[${srp_pre}_w$srp_i]" "$srp_log" 40
            test_result_record FAIL "${srp_pre}_w$srp_i test $srp_t: $SM_VERDICT: $SM_REASON"
            srp_rc=1
        fi
    done
    return "$srp_rc"
}

# sysmon_cleanup: stop background load; safe to call repeatedly.
sysmon_cleanup() {
    sysmon_cpu_load_stop
    return 0
}
