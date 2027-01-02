#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# FastRPC call-mode helpers: run the groups of the FastRPC test payload
# (basic, inrout, sync, async, async_dma) per DSP domain and protection domain,
# parse the per-test verdicts, gate each step on the kernel-log window and the
# domain remoteproc state. Needs functestlib.sh, lib_diag.sh and lib_fastrpc.sh.
#
# Default payload: the image fastrpc_test (overlay image, /usr/bin), run as
#   fastrpc_test -d <domain> -U <0|1>
# which dlopen()s every test library of its test directory (calculator,
# hap_example, multithreading) and prints "[PASS|FAIL|SKIP] libname.so" per
# test (quic/fastrpc test/fastrpc_test.c). Group "all" selects this mode.
# A staged payload with group selection (FASTRPC_TEST_BIN) is run as
#   BIN -d <domain> -U <0|1> <group-opt> <group> [extra args]
# and prints one "[PASS] name", "[FAIL] name" or "[SKIP] name" line per test,
# (the contract is assumed, no public payload source defines the group option;
# --group-opt and --extra-args adapt it) optionally followed by the "Total tests run/Passed/Failed/Skipped" summary of
# fastrpc_test. It exits 0 when every applicable test passed.

# "all" runs the payload once with no group selector, which is how the stock
# fastrpc_test of the image works (it runs every test library it ships).
FCM_GROUPS_ALL="all basic inrout sync async async_dma"
FCM_FAULT_MODULES='fastrpc|adsp|cdsp|gdsp|remoteproc|rproc|smmu|qcom_q6v5|q6v5'
FCM_CRASH_ERE='(remoteproc|rproc)[^[:space:]]*:.*(crash|fatal error|recovery|recovering)|arm-smmu.*(context fault|Unhandled)'
FCM_FASTRPC_ERR_ERE='fastrpc[^[:space:]]*:.*(error|fail)'

FCM_BIN="${FASTRPC_TEST_BIN:-}"
FCM_SKEL_DIR="${FASTRPC_TEST_SKEL_DIR:-}"
FCM_URL="${FASTRPC_TEST_URL:-}"
FCM_LIB_DIR="${FASTRPC_TEST_LIB_DIR:-}"
FCM_GROUPS="${FASTRPC_TEST_GROUPS:-all}"
FCM_GROUP_OPT="${FASTRPC_TEST_GROUP_OPT:--g}"
FCM_EXTRA_ARGS="${FASTRPC_TEST_EXTRA_ARGS:-}"
FCM_ARCH="${FASTRPC_TEST_ARCH:-}"
FCM_TIMEOUT=120
FCM_REPEAT=3
FCM_ITERATIONS=5
FCM_DURATION=0
FCM_WORKERS=auto
FCM_SAMPLES=5
FCM_WARMUP=1
FCM_MAX_MEDIAN_MS=0
FCM_KLOG_FASTRPC_ERRORS=warn
FCM_PIDS=""
FCM_RESULT_DIR=""
FCM_TARGETS=""
FCM_CONC_PLAN=""
FCM_PARSE_ERROR=""

# Globals consumed by lib_fastrpc.sh helpers.
CLI_DOMAIN=""
CLI_DOMAIN_NAME=""
DOMAIN_MODE="all-supported"
PD_MODE="both"
UNSIGNED_PD_FLAG=0
VERBOSE=0
export CLI_DOMAIN CLI_DOMAIN_NAME DOMAIN_MODE PD_MODE UNSIGNED_PD_FLAG VERBOSE FCM_PARSE_ERROR

# fcm_usage NAME
# Print the options shared by the call-mode suites. Returns 0.
fcm_usage() {
    cat <<USAGE
Usage: $0 [OPTIONS]
Suite: $1
  --bin <path>            FastRPC test payload binary (FASTRPC_TEST_BIN)
  --skel-dir <dir>        DSP test skeleton directory (FASTRPC_TEST_SKEL_DIR)
  --url <url|path>        payload tar to extract (FASTRPC_TEST_URL)
  --lib-dir <dir>         extra LD_LIBRARY_PATH for the payload (FASTRPC_TEST_LIB_DIR)
  --groups "<list>"       groups: all (default, payload run once without selector) basic inrout sync async async_dma
  --group-opt <flag>      option that selects a group (default -g)
  --extra-args "<args>"   extra payload arguments
  --arch <v68|v75>        DSP arch passed as -a (FASTRPC_TEST_ARCH, default: payload default v68)
  --domain-name <name>    one DSP domain: adsp cdsp cdsp1 gdsp0 ...
  --pd-mode <both|signed-only|unsigned-only>
  --timeout <sec>         bound of each group run (default 120)
  --repeat <N>            runs per group, consistency suite (default 3)
  --iterations <N>        stability iterations (default 5)
  --duration <sec>        stability: run until this many seconds passed (default 0 = off)
  --workers <N|auto>      concurrency: overlapping clients per target, max 8 (default auto:
                          half the DSP session capacity from the device tree, split over the
                          PDs; 2 per target when the device tree does not describe it)
  --samples <N> --warmup <N> --max-median-ms <ms>   KPI (goal 0 = report only)
  --klog-fastrpc-errors <fail|warn>   FastRPC kernel error lines (default warn)
  --help
Exit status is 0, the verdict is in the .res file.
USAGE
}

# fcm_is_uint VALUE [MIN]
# Returns 0 when VALUE is an unsigned decimal of at least MIN (default 0).
fcm_is_uint() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge "${2:-0}" ]
}

# fcm_parse_args ARG...
# Parse the common options. Returns 0, 1 on an invalid option or value (reason
# in FCM_PARSE_ERROR) and exits 0 after --help.
fcm_parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help) fcm_usage "${TESTNAME:-suite}"; exit 0 ;;
            --bin|--skel-dir|--url|--lib-dir|--groups|--group-opt|--extra-args|--arch|--domain-name|--pd-mode|--timeout|--repeat|--iterations|--duration|--workers|--samples|--warmup|--max-median-ms|--klog-fastrpc-errors)
                if [ "$#" -lt 2 ]; then
                    FCM_PARSE_ERROR="missing value for $1"
                    return 1
                fi
                ;;
            *)
                FCM_PARSE_ERROR="unknown option: $1"
                return 1
                ;;
        esac
        case "$1" in
            --bin) FCM_BIN="$2" ;;
            --skel-dir) FCM_SKEL_DIR="$2" ;;
            --url) FCM_URL="$2" ;;
            --lib-dir) FCM_LIB_DIR="$2" ;;
            --groups) FCM_GROUPS="$2" ;;
            --group-opt) FCM_GROUP_OPT="$2" ;;
            --extra-args) FCM_EXTRA_ARGS="$2" ;;
            --arch) FCM_ARCH="$2" ;;
            --domain-name) CLI_DOMAIN_NAME="$2" ;;
            --pd-mode) PD_MODE="$2" ;;
            --timeout) FCM_TIMEOUT="$2" ;;
            --repeat) FCM_REPEAT="$2" ;;
            --iterations) FCM_ITERATIONS="$2" ;;
            --duration) FCM_DURATION="$2" ;;
            --workers) FCM_WORKERS="$2" ;;
            --samples) FCM_SAMPLES="$2" ;;
            --warmup) FCM_WARMUP="$2" ;;
            --max-median-ms) FCM_MAX_MEDIAN_MS="$2" ;;
            --klog-fastrpc-errors) FCM_KLOG_FASTRPC_ERRORS="$2" ;;
        esac
        shift 2
    done
    fcm_is_uint "$FCM_TIMEOUT" 1 || { FCM_PARSE_ERROR="invalid --timeout: $FCM_TIMEOUT"; return 1; }
    fcm_is_uint "$FCM_REPEAT" 1 || { FCM_PARSE_ERROR="invalid --repeat: $FCM_REPEAT"; return 1; }
    fcm_is_uint "$FCM_ITERATIONS" 1 || { FCM_PARSE_ERROR="invalid --iterations: $FCM_ITERATIONS"; return 1; }
    fcm_is_uint "$FCM_DURATION" || { FCM_PARSE_ERROR="invalid --duration: $FCM_DURATION"; return 1; }
    if [ "$FCM_WORKERS" != auto ]; then
        fcm_is_uint "$FCM_WORKERS" 1 || { FCM_PARSE_ERROR="invalid --workers: $FCM_WORKERS"; return 1; }
        [ "$FCM_WORKERS" -le 8 ] || { FCM_PARSE_ERROR="--workers above 8: $FCM_WORKERS"; return 1; }
    fi
    fcm_is_uint "$FCM_SAMPLES" 1 || { FCM_PARSE_ERROR="invalid --samples: $FCM_SAMPLES"; return 1; }
    fcm_is_uint "$FCM_WARMUP" || { FCM_PARSE_ERROR="invalid --warmup: $FCM_WARMUP"; return 1; }
    fcm_is_uint "$FCM_MAX_MEDIAN_MS" || { FCM_PARSE_ERROR="invalid --max-median-ms: $FCM_MAX_MEDIAN_MS"; return 1; }
    case "$FCM_ARCH" in ""|v68|v75) ;; *) FCM_PARSE_ERROR="invalid --arch: $FCM_ARCH"; return 1 ;; esac
    case "$PD_MODE" in both|signed-only|unsigned-only) ;; *) FCM_PARSE_ERROR="invalid --pd-mode: $PD_MODE"; return 1 ;; esac
    case "$FCM_KLOG_FASTRPC_ERRORS" in fail|warn) ;; *) FCM_PARSE_ERROR="invalid --klog-fastrpc-errors: $FCM_KLOG_FASTRPC_ERRORS"; return 1 ;; esac
    [ -n "$FCM_GROUPS" ] || { FCM_PARSE_ERROR="empty --groups"; return 1; }
    for fcp_g in $FCM_GROUPS; do
        case " $FCM_GROUPS_ALL " in
            *" $fcp_g "*) ;;
            *) FCM_PARSE_ERROR="unknown group: $fcp_g"; return 1 ;;
        esac
    done
    return 0
}

# fcm_now_ms
# Print the monotonic uptime in milliseconds.
fcm_now_ms() {
    awk '{ printf "%d\n", $1 * 1000 }' /proc/uptime 2>/dev/null
}

# fcm_cleanup_children
# Kill every background client recorded in FCM_PIDS and its children. Returns 0.
fcm_cleanup_children() {
    for fcc_p in $FCM_PIDS; do
        # The worker is a subshell, the payload runs below it under timeout(1).
        if command -v pkill >/dev/null 2>&1; then
            pkill -TERM -P "$fcc_p" 2>/dev/null || true
        fi
        kill -TERM "$fcc_p" 2>/dev/null || true
    done
    # Only the clients started by this run are stopped, never a same-named
    # process of another job or user.
    if [ -n "$FCM_PIDS" ]; then
        sleep 1
    fi
    for fcc_p in $FCM_PIDS; do
        if command -v pkill >/dev/null 2>&1; then
            pkill -KILL -P "$fcc_p" 2>/dev/null || true
        fi
        kill -KILL "$fcc_p" 2>/dev/null || true
    done
    FCM_PIDS=""
}

# fcm_on_signal
# HUP/INT/TERM handler: stop clients and publish FAIL.
fcm_on_signal() {
    fcm_cleanup_children
    test_result_finish FAIL "interrupted"
}

# fcm_prepare
# Check the prerequisites and create the evidence directory. Finishes with SKIP
# naming the missing item. Sets FCM_RESULT_DIR, FCM_BIN, FCM_SKEL_DIR.
fcm_prepare() {
    if [ "$(id -u 2>/dev/null)" != 0 ]; then
        test_result_finish SKIP "not root, FastRPC device nodes need root"
    fi
    FCM_RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
        test_result_finish FAIL "cannot create evidence directory $PWD/results/$TESTNAME"
    log_info "[CONFIG] suite=$TESTNAME bin=${FCM_BIN:-unset} skel=${FCM_SKEL_DIR:-unset} url=${FCM_URL:-unset} groups='$FCM_GROUPS' group-opt=$FCM_GROUP_OPT arch=${FCM_ARCH:-payload-default(v68)} timeout=${FCM_TIMEOUT}s pd-mode=$PD_MODE domain=${CLI_DOMAIN_NAME:-all-supported}"
    if [ -n "$FCM_URL" ]; then
        LOG_DIR="$FCM_RESULT_DIR/payload"
        export LOG_DIR
        if ! extract_tar_from_url "$FCM_URL"; then
            test_result_finish SKIP "FASTRPC_TEST_URL $FCM_URL could not be fetched or extracted"
        fi
        case "$FCM_BIN" in
            ''|/*) ;;
            *) [ ! -e "$LOG_DIR/$FCM_BIN" ] || FCM_BIN="$LOG_DIR/$FCM_BIN" ;;
        esac
        case "$FCM_SKEL_DIR" in
            ''|/*) ;;
            *) [ ! -e "$LOG_DIR/$FCM_SKEL_DIR" ] || FCM_SKEL_DIR="$LOG_DIR/$FCM_SKEL_DIR" ;;
        esac
    fi
    if [ -z "$FCM_BIN" ]; then
        FCM_BIN=$(command -v fastrpc_test 2>/dev/null || true)
        [ -n "$FCM_BIN" ] || { [ ! -x /usr/bin/fastrpc_test ] || FCM_BIN=/usr/bin/fastrpc_test; }
        if [ -n "$FCM_BIN" ]; then
            log_info "[PAYLOAD] FASTRPC_TEST_BIN unset, using the image fastrpc_test: $FCM_BIN"
        fi
    fi
    [ -n "$FCM_BIN" ] || test_result_finish SKIP "fastrpc_test not found in PATH or /usr/bin and FASTRPC_TEST_BIN unset (shipped by the Config 2/overlay image, absent on the base image)"
    [ -x "$FCM_BIN" ] || test_result_finish SKIP "FASTRPC_TEST_BIN $FCM_BIN not found or not executable"
    if [ -n "$FCM_SKEL_DIR" ]; then
        [ -d "$FCM_SKEL_DIR" ] || test_result_finish SKIP "test skel directory $FCM_SKEL_DIR missing"
        fcp_nskel=$(find "$FCM_SKEL_DIR" -name '*skel*.so' 2>/dev/null | wc -l)
        if [ "${fcp_nskel:-0}" -eq 0 ]; then
            test_result_finish SKIP "test skel (*skel*.so) missing under $FCM_SKEL_DIR"
        fi
    else
        log_info "[PAYLOAD] no skel dir given, the payload uses its built-in skeleton directory and DSP_LIBRARY_PATH=${DSP_LIBRARY_PATH:-unset}"
    fi
    if ! kernel_log_mark >/dev/null 2>&1; then
        test_result_finish SKIP "kernel log unavailable, cannot gate the call steps on a clean kernel log"
    fi
    trap fcm_on_signal HUP INT TERM
}

# fcm_select_targets
# Resolve the runnable domain x PD pairs into FCM_TARGETS, "domain:pd" words.
# Finishes with SKIP when none is runnable.
fcm_select_targets() {
    FCM_TARGETS=""
    fcs_doms=$(resolve_domains_to_test)
    log_info "[TARGETS] domains='${fcs_doms:-none}' pd-mode=$PD_MODE"
    for fcs_d in $fcs_doms; do
        fcs_rec=$(fastrpc_remoteproc_domain_state "$fcs_d" || true)
        fcs_state=${fcs_rec%%|*}
        if [ "$fcs_state" != running ]; then
            test_result_record SKIP "domain $(domain_to_name "$fcs_d") not runnable, remoteproc state=${fcs_state:-absent}"
            continue
        fi
        fcs_pds=$(effective_pds_for_domain "$fcs_d")
        if [ -z "$fcs_pds" ]; then
            test_result_record SKIP "domain $(domain_to_name "$fcs_d") has no PD matching --pd-mode $PD_MODE"
            continue
        fi
        for fcs_pd in $fcs_pds; do
            FCM_TARGETS="$FCM_TARGETS $fcs_d:$fcs_pd"
            log_info "[TARGET] domain=$(domain_to_name "$fcs_d") id=$fcs_d pd=$fcs_pd remoteproc=${fcs_rec#*|}"
        done
    done
    if [ -z "$FCM_TARGETS" ]; then
        test_result_finish_skip_unless_failed "no runnable FastRPC domain x PD (first reason: ${TEST_RESULT_FIRST_SKIP:-none discovered})"
    fi
}

# fcm_target_label TARGET
# Print "NAME/pdN" for a "domain:pd" word.
fcm_target_label() {
    printf '%s/pd%s' "$(domain_to_name "${1%%:*}")" "${1##*:}"
}

# fcm_child_env DSP_PATH
# Export the payload environment (DSP_LIBRARY_PATH, LD_LIBRARY_PATH). Call it in
# the subshell that starts the payload.
fcm_child_env() {
    if [ -n "$1" ]; then
        DSP_LIBRARY_PATH="$1"
        export DSP_LIBRARY_PATH
    fi
    if [ -n "$FCM_LIB_DIR" ]; then
        LD_LIBRARY_PATH="$FCM_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        export LD_LIBRARY_PATH
    fi
}

# fcm_group_args GROUP
# Print the payload arguments selecting GROUP: nothing for "all", otherwise
# the group option and the group. Returns 0.
fcm_group_args() {
    if [ "$1" = all ]; then
        return 0
    fi
    printf '%s %s' "$FCM_GROUP_OPT" "$1"
}

# fcm_arch_args
# Print "-a ARCH" when an arch was selected, nothing otherwise.
fcm_arch_args() {
    if [ -n "$FCM_ARCH" ]; then
        printf '%s %s' -a "$FCM_ARCH"
    fi
}

# fcm_exec DOMAIN PD GROUP LOG [DSP_PATH]
# Run one group of the payload bounded by FCM_TIMEOUT, output in LOG, status in
# LOG.rc (124 on timeout). DSP_PATH overrides DSP_LIBRARY_PATH.
fcm_exec() {
    fce_dsp=${5:-$FCM_SKEL_DIR}
    fce_grp=$(fcm_group_args "$3")
    (
        fcm_child_env "$fce_dsp"
        # timeout(1) leaves no sleeper behind per step, which matters in the
        # stability loop. diag_run_with_timeout is the fallback.
        if command -v timeout >/dev/null 2>&1; then
            fce_wrap="timeout $FCM_TIMEOUT"
        else
            fce_wrap="diag_run_with_timeout $FCM_TIMEOUT"
        fi
        # shellcheck disable=SC2086,SC2046 # fce_wrap, fce_grp, FCM_EXTRA_ARGS and the arch option are word lists by design.
        $fce_wrap "$FCM_BIN" -d "$1" -U "$2" $(fcm_arch_args) $fce_grp $FCM_EXTRA_ARGS
        echo "$?" >"$4.rc"
    ) >"$4" 2>&1
}

# fcm_journal_cursor
# Print the cursor of the newest journal entry, nothing when journalctl is
# missing or the journal is empty. Taken before a payload run so that
# fcm_payload_evidence prints only the entries of that run.
fcm_journal_cursor() {
    command -v journalctl >/dev/null 2>&1 || return 0
    journalctl -q --no-pager -n 1 --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n 1
}

# fcm_payload_evidence LOG [JOURNAL_CURSOR]
# Print the evidence of a failed payload run on the console: the last lines of
# LOG, the error lines the test libraries print above that tail (failing
# selector, "ERROR 0x...: Unable to create FastRPC session") and, when a
# cursor is given, the libadsprpc journal entries logged since it.
fcm_payload_evidence() {
    tail -n 15 "$1" 2>/dev/null | sed 's/^/[PAYLOAD-TAIL] /'
    grep -E 'ERROR 0x|Error occurred with selector|function FAILED|\[FAIL\]' "$1" 2>/dev/null |
        head -n 20 | sed 's/^/[PAYLOAD-ERR] /'
    if [ -n "${2:-}" ] && command -v journalctl >/dev/null 2>&1; then
        fpe_wrap=""
        if command -v timeout >/dev/null 2>&1; then
            fpe_wrap="timeout 20"
        fi
        # shellcheck disable=SC2086 # fpe_wrap is an optional command prefix.
        $fpe_wrap journalctl -q --no-pager -o short-monotonic --after-cursor="$2" 2>/dev/null |
            grep -E 'fastrpc|adsprpc|apps_mem|apps_std|listener|dlerror|remote_init' |
            tail -n 40 | sed 's/^/[PAYLOAD-JOURNAL] /'
    fi
    return 0
}

# fcm_count_state LOG STATE
# Count "[STATE] name" lines of a payload log.
fcm_count_state() {
    fcn_c=$(grep -c "^[[:space:]]*\[$2\]" "$1" 2>/dev/null) || fcn_c=0
    printf '%s' "$fcn_c"
}

# fcm_test_set LOG
# Print the sorted "STATE name" verdict of every test of a payload log.
fcm_test_set() {
    sed -n 's/^[[:space:]]*\[\(PASS\|FAIL\|SKIP\)\][[:space:]]*\([^[:space:](]*\).*/\1 \2/p' "$1" | sort
}

# fcm_verdict LOG
# Classify a finished run from LOG and LOG.rc. Sets FCM_V (pass, fail, skip),
# FCM_REASON and FCM_NP/FCM_NF/FCM_NS. Prints the per-test table. Returns 0.
fcm_verdict() {
    fcv_rc=$(cat "$1.rc" 2>/dev/null) || fcv_rc=missing
    FCM_NP=$(fcm_count_state "$1" PASS)
    FCM_NF=$(fcm_count_state "$1" FAIL)
    FCM_NS=$(fcm_count_state "$1" SKIP)
    fcv_sum=$(extract_test_summary_counts "$1")
    fcv_stot=${fcv_sum%%:*}
    fcv_srest=${fcv_sum#*:}
    fcv_sfail=${fcv_srest#*:}
    fcv_sfail=${fcv_sfail%%:*}
    log_info "[PAYLOAD] rc=$fcv_rc tests pass=$FCM_NP fail=$FCM_NF skip=$FCM_NS summary(total:pass:fail:skip)=$fcv_sum"
    fcm_test_set "$1" | head -n 40 | sed 's/^/[TEST] /'
    FCM_V=pass
    FCM_REASON="rc=0 pass=$FCM_NP skip=$FCM_NS"
    if [ "$fcv_rc" = 124 ]; then
        FCM_V=fail
        FCM_REASON="hang: no exit within ${FCM_TIMEOUT}s"
    elif [ "$FCM_NF" -gt 0 ]; then
        FCM_V=fail
        FCM_REASON="$FCM_NF test(s) failed: $(grep -h '^[[:space:]]*\[FAIL\]' "$1" | head -n 3 | tr '\n' ';' | cut -c1-200)"
    elif [ "$fcv_sfail" -gt 0 ]; then
        FCM_V=fail
        FCM_REASON="payload summary reports $fcv_sfail failed test(s)"
    elif [ "$FCM_NP" -eq 0 ] && [ "$FCM_NS" -gt 0 ]; then
        FCM_V=skip
        FCM_REASON="every test skipped as not applicable to this hardware ($FCM_NS), rc=$fcv_rc"
    elif [ "$fcv_rc" != 0 ]; then
        FCM_V=fail
        FCM_REASON="payload exit status $fcv_rc without a failing test line, tail: $(tail -n 2 "$1" | tr '\n' ';' | cut -c1-200)"
    elif [ "$FCM_NP" -eq 0 ]; then
        FCM_V=fail
        FCM_REASON="no [PASS] test line parsed from the payload output"
    elif [ "$fcv_stot" -gt 0 ] && [ "$fcv_stot" -ne $((FCM_NP + FCM_NF + FCM_NS)) ]; then
        FCM_V=fail
        FCM_REASON="summary total $fcv_stot differs from parsed tests $((FCM_NP + FCM_NF + FCM_NS))"
    fi
    return 0
}

# Broad FastRPC driver error lines (dev_err on refused requests such as an
# unsigned PD or a skeleton the DSP does not offer) are reported as warnings by
# default; fault blocks, DSP crashes, SMMU faults and the remoteproc state stay
# hard gates. --klog-fastrpc-errors fail makes the lines fatal once sampled.
# fcm_post_check DOMAIN LABEL MARK OUTDIR [no-fastrpc-errors]
# Gate a finished step on the kernel-log window since MARK and on the domain
# remoteproc state. Sets FCM_POST_REASON. Returns 0 when clean, 1 on a fault,
# crash or non-running remoteproc, 2 when the kernel log cannot be read.
fcm_post_check() {
    mkdir -p "$4" 2>/dev/null || true
    FCM_POST_REASON=""
    if ! kernel_log_since "$3" "$4/klog.txt" 2>/dev/null; then
        FCM_POST_REASON="kernel log unreadable, cannot claim a clean window"
        return 2
    fi
    fcg_bad=0
    kernel_fault_report "$4/klog.txt" "$FCM_FAULT_MODULES" "$4" "FastRPC step $2"
    fcg_krc=$?
    if [ "$fcg_krc" -eq 0 ]; then
        fcg_bad=1
        FCM_POST_REASON="kernel fault block attributed to FastRPC/DSP/SMMU: $(grep -m1 -E "$KERNEL_FAULT_HEADER_ERE" "$4/kernel-faults.log" | cut -c1-160)"
    fi
    if grep -E "$FCM_CRASH_ERE" "$4/klog.txt" >"$4/crash.txt" 2>/dev/null && [ -s "$4/crash.txt" ]; then
        fcg_bad=1
        FCM_POST_REASON="$FCM_POST_REASON DSP crash/recovery or SMMU fault: $(head -n 1 "$4/crash.txt" | cut -c1-160)"
        log_file_with_label_escaped KERNEL-CRASH "$4/crash.txt" 20
    fi
    if [ "${5:-}" != no-fastrpc-errors ] && grep -E "$FCM_FASTRPC_ERR_ERE" "$4/klog.txt" >"$4/fastrpc-errors.txt" 2>/dev/null && [ -s "$4/fastrpc-errors.txt" ]; then
        log_file_with_label_escaped FASTRPC-KLOG "$4/fastrpc-errors.txt" 10
        if [ "$FCM_KLOG_FASTRPC_ERRORS" = fail ]; then
            fcg_bad=1
            FCM_POST_REASON="$FCM_POST_REASON FastRPC kernel error: $(head -n 1 "$4/fastrpc-errors.txt" | cut -c1-160)"
        else
            log_warn "FastRPC kernel error lines in the step window of $2 (--klog-fastrpc-errors warn)"
        fi
    fi
    fcg_rec=$(fastrpc_remoteproc_domain_state "$1" || true)
    fcg_state=${fcg_rec%%|*}
    log_info "[POST] step=$2 klog_lines=$(wc -l <"$4/klog.txt" 2>/dev/null) window=${KERNEL_LOG_SINCE_STATUS:-unknown} remoteproc=${fcg_state:-absent}"
    if [ "$fcg_state" != running ]; then
        fcg_bad=1
        FCM_POST_REASON="$FCM_POST_REASON remoteproc of $(domain_to_name "$1") is ${fcg_state:-absent}, expected running"
    fi
    [ "$fcg_bad" -eq 0 ]
}

# fcm_step TARGET GROUP TAG
# Run one group on one target, verdict plus kernel and remoteproc gate, record
# the result. Sets FCM_STEP_LOG and FCM_STEP_MS. Returns 0 pass, 1 fail, 2 skip.
fcm_step() {
    fcs_dom=${1%%:*}
    fcs_pdv=${1##*:}
    fcs_lab="$(fcm_target_label "$1")/$2${3:+/$3}"
    fcs_dir="$FCM_RESULT_DIR/$(printf '%s' "$fcs_lab" | tr '/' '_')"
    mkdir -p "$fcs_dir" || return 1
    FCM_STEP_LOG="$fcs_dir/payload.log"
    log_info "[STEP] $fcs_lab domain=$fcs_dom pd=$fcs_pdv group=$2"
    fcs_mark=$(kernel_log_mark) || fcs_mark=0
    fcs_cur=$(fcm_journal_cursor)
    fcs_t0=$(fcm_now_ms)
    fcm_exec "$fcs_dom" "$fcs_pdv" "$2" "$FCM_STEP_LOG"
    FCM_STEP_MS=$(($(fcm_now_ms) - fcs_t0))
    fcm_verdict "$FCM_STEP_LOG"
    fcm_post_check "$fcs_dom" "$fcs_lab" "$fcs_mark" "$fcs_dir"
    fcs_prc=$?
    if [ "$FCM_V" = fail ]; then
        test_result_record FAIL "$fcs_lab: $FCM_REASON (${FCM_STEP_MS}ms, log $FCM_STEP_LOG)"
        fcm_payload_evidence "$FCM_STEP_LOG" "$fcs_cur"
        return 1
    fi
    if [ "$fcs_prc" -ne 0 ]; then
        test_result_record FAIL "$fcs_lab: ${FCM_POST_REASON:-kernel gate failed}"
        return 1
    fi
    if [ "$FCM_V" = skip ]; then
        test_result_record SKIP "$fcs_lab: $FCM_REASON"
        return 2
    fi
    test_result_record PASS "$fcs_lab: $FCM_REASON ${FCM_STEP_MS}ms, kernel log clean, remoteproc running"
    return 0
}

# fcm_finish_counts
# Publish the verdict: SKIP when nothing passed and nothing failed.
fcm_finish_counts() {
    log_info "[SUMMARY] pass=$TEST_RESULT_PASS_COUNT fail=$TEST_RESULT_FAIL_COUNT skip=$TEST_RESULT_SKIP_COUNT"
    if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] && [ "$TEST_RESULT_PASS_COUNT" -eq 0 ]; then
        test_result_finish SKIP "no group ran to a verdict (first reason: ${TEST_RESULT_FIRST_SKIP:-none})"
    fi
    test_result_finish
}

# fcm_run_validation
# Main positive path: every group on every target.
fcm_run_validation() {
    fcm_prepare
    fcm_select_targets
    for fcr_t in $FCM_TARGETS; do
        for fcr_g in $FCM_GROUPS; do
            fcm_step "$fcr_t" "$fcr_g" "" || true
        done
    done
    fcm_finish_counts
}

# fcm_first_group
# Print the first selected group.
fcm_first_group() {
    for fcf_g in $FCM_GROUPS; do
        printf '%s' "$fcf_g"
        return 0
    done
}

# fcm_negative_case TARGET NAME DOMAIN PD DSP_PATH EXPECT
# Run the first group with a bad input. EXPECT=fail requires that the payload
# does not report a PASS and does not hang. EXPECT=pass requires a pass (an
# input the payload is documented to tolerate); a failure prints its evidence.
# In every case the kernel window must be clean and the remoteproc running.
# Records the result.
fcm_negative_case() {
    fcz_nt=$1
    fcz_dir="$FCM_RESULT_DIR/neg_$2"
    mkdir -p "$fcz_dir" || return 1
    log_info "[NEG] case=$2 domain=$3 pd=$4 dsp-path=$5"
    fcz_mark=$(kernel_log_mark) || fcz_mark=0
    fcz_cur=$(fcm_journal_cursor)
    fcm_exec "$3" "$4" "$(fcm_first_group)" "$fcz_dir/payload.log" "$5"
    fcm_verdict "$fcz_dir/payload.log"
    fcm_post_check "${fcz_nt%%:*}" "neg_$2" "$fcz_mark" "$fcz_dir" no-fastrpc-errors
    fcz_prc=$?
    if [ "$FCM_REASON" != "${FCM_REASON#hang}" ]; then
        test_result_record FAIL "negative $2: payload hung ($FCM_REASON)"
    elif [ "$fcz_prc" -ne 0 ]; then
        test_result_record FAIL "negative $2: $FCM_POST_REASON"
    elif [ "$6" = fail ] && [ "$FCM_V" = pass ]; then
        test_result_record FAIL "negative $2: bad input reported as passing (pass=$FCM_NP), expected a failure or skip"
    elif [ "$6" = pass ] && [ "$FCM_V" = fail ]; then
        test_result_record FAIL "negative $2: $FCM_REASON, expected a pass (the image fastrpc_test resolves its own skeletons)"
        fcm_payload_evidence "$fcz_dir/payload.log" "$fcz_cur"
    elif [ "$6" = pass ] && [ "$FCM_V" = skip ]; then
        test_result_record SKIP "negative $2: $FCM_REASON"
    else
        test_result_record PASS "negative $2: verdict=$FCM_V ($FCM_REASON), no hang, kernel clean, remoteproc running"
    fi
}

# fcm_holds_fastrpc PID
# Returns 0 when PID has a /dev/fastrpc* descriptor open.
fcm_holds_fastrpc() {
    for fch_f in "/proc/$1/fd"/*; do
        case "$(readlink "$fch_f" 2>/dev/null)" in /dev/fastrpc*) return 0 ;; esac
    done
    return 1
}

# fcm_fastrpc_holders
# Print the number of /dev/fastrpc* descriptors held by processes of the
# payload binary (descriptors of other components are not counted).
fcm_fastrpc_holders() {
    fcn_h=0
    for fcn_pid in $(fcm_bin_pids); do
        for fcn_l in /proc/"$fcn_pid"/fd/*; do
            case "$(readlink "$fcn_l" 2>/dev/null)" in /dev/fastrpc*) fcn_h=$((fcn_h + 1)) ;; esac
        done
    done
    printf '%s\n' "$fcn_h"
}

# fcm_slab_kb
# Print Slab in kB.
fcm_slab_kb() {
    awk '/^Slab:/ { print $2 }' /proc/meminfo 2>/dev/null
}

# fcm_kill_midcall TARGET
# SIGKILL the payload while its call is in flight (channel release on client
# death), then check the kernel window and the remoteproc state.
fcm_kill_midcall() {
    fck_dir="$FCM_RESULT_DIR/kill_$(fcm_target_label "$1" | tr '/' '_')"
    mkdir -p "$fck_dir" || return 1
    fck_mark=$(kernel_log_mark) || fck_mark=0
    (
        fcm_child_env "$FCM_SKEL_DIR"
        # shellcheck disable=SC2086,SC2046
        exec "$FCM_BIN" -d "${1%%:*}" -U "${1##*:}" $(fcm_arch_args) $(fcm_group_args "$(fcm_first_group)") $FCM_EXTRA_ARGS
    ) >"$fck_dir/payload.log" 2>&1 &
    fck_pid=$!
    FCM_PIDS="$FCM_PIDS $fck_pid"
    fck_alive=no
    fck_try=0
    while [ "$fck_try" -lt 30 ]; do
        if ! kill -0 "$fck_pid" 2>/dev/null; then
            break
        fi
        if fcm_holds_fastrpc "$fck_pid"; then
            fck_alive=yes
            break
        fi
        sleep 0.1 2>/dev/null || sleep 1
        fck_try=$((fck_try + 1))
    done
    kill -KILL "$fck_pid" 2>/dev/null || true
    wait "$fck_pid" 2>/dev/null || true
    FCM_PIDS=""
    log_info "[NEG] client-kill target=$(fcm_target_label "$1") in_flight_when_killed=$fck_alive"
    if [ "$fck_alive" != yes ]; then
        fcm_post_check "${1%%:*}" "client_kill" "$fck_mark" "$fck_dir" no-fastrpc-errors || true
        test_result_record SKIP "negative client_kill $(fcm_target_label "$1"): payload never held a /dev/fastrpc-* node while alive (exited or no open observed), channel release on client death not exercised"
    elif fcm_post_check "${1%%:*}" "client_kill" "$fck_mark" "$fck_dir" no-fastrpc-errors; then
        test_result_record PASS "negative client_kill $(fcm_target_label "$1"): kernel clean and remoteproc running after SIGKILL (payload held a FastRPC node when killed)"
    else
        test_result_record FAIL "negative client_kill $(fcm_target_label "$1"): $FCM_POST_REASON"
    fi
}

# fcm_run_negative
# Invalid domain, missing skeleton path and client killed mid-call, each
# followed by a healthy run of the first group.
fcm_run_negative() {
    fcm_prepare
    fcm_select_targets
    fcn_empty="$FCM_RESULT_DIR/empty-dsp"
    mkdir -p "$fcn_empty" || test_result_finish FAIL "cannot create $fcn_empty"
    for fcr_t in $FCM_TARGETS; do
        fcr_lab=$(fcm_target_label "$fcr_t" | tr '/' '_')
        fcm_negative_case "$fcr_t" "${fcr_lab}_invalid_domain" 99 "${fcr_t##*:}" "$FCM_SKEL_DIR" fail
        fcm_step "$fcr_t" "$(fcm_first_group)" after_invalid_domain || true
        # The image fastrpc_test appends its own test directory to
        # DSP_LIBRARY_PATH, so with no staged skeleton directory an empty path
        # must still pass; a staged payload must fail or skip without it.
        fcn_expect=pass
        [ -z "$FCM_SKEL_DIR" ] || fcn_expect=fail
        fcm_negative_case "$fcr_t" "${fcr_lab}_empty_skel_path" "${fcr_t%%:*}" "${fcr_t##*:}" "$fcn_empty" "$fcn_expect"
        fcm_step "$fcr_t" "$(fcm_first_group)" after_empty_skel || true
        fcm_kill_midcall "$fcr_t"
        fcm_step "$fcr_t" "$(fcm_first_group)" after_client_kill || true
    done
    fcm_finish_counts
}

# fcm_run_consistency
# Run each group FCM_REPEAT times per target. The per-test verdict set must be
# identical on every run and the payload summary must match the parsed lines.
fcm_run_consistency() {
    fcm_prepare
    fcm_select_targets
    for fcr_t in $FCM_TARGETS; do
        for fcr_g in $FCM_GROUPS; do
            fcr_i=1
            fcr_ref=""
            fcr_cons=ok
            while [ "$fcr_i" -le "$FCM_REPEAT" ]; do
                fcm_step "$fcr_t" "$fcr_g" "r$fcr_i"
                fcr_src=$?
                if [ "$fcr_src" -eq 1 ]; then
                    fcr_cons=failed
                    break
                fi
                if [ "$fcr_src" -eq 2 ]; then
                    fcr_cons=skip
                    break
                fi
                fcm_test_set "$FCM_STEP_LOG" >"$FCM_STEP_LOG.set"
                if [ -z "$fcr_ref" ]; then
                    fcr_ref="$FCM_STEP_LOG.set"
                elif ! cmp -s "$fcr_ref" "$FCM_STEP_LOG.set"; then
                    fcr_cons=differs
                    diff "$fcr_ref" "$FCM_STEP_LOG.set" | head -n 20 | sed 's/^/[DIFF] /'
                    break
                fi
                fcr_i=$((fcr_i + 1))
            done
            case "$fcr_cons" in
                ok) test_result_record PASS "$(fcm_target_label "$fcr_t")/$fcr_g: identical per-test verdict set on $FCM_REPEAT runs ($(wc -l <"$fcr_ref") tests)" ;;
                failed) log_info "[CONS] $(fcm_target_label "$fcr_t")/$fcr_g: run $fcr_i failed, no reference verdict set" ;;
                differs) test_result_record FAIL "$(fcm_target_label "$fcr_t")/$fcr_g: per-test verdicts changed on run $fcr_i versus run 1" ;;
            esac
        done
    done
    fcm_finish_counts
}

# fcm_bin_pids
# Print the pids of running payload processes (empty when none or no pidof).
fcm_bin_pids() {
    command -v pidof >/dev/null 2>&1 || return 0
    pidof "$(basename "$FCM_BIN")" 2>/dev/null || true
}

# fcm_run_concurrency
# The fcm_conc_plan clients per target, all targets at the same time, same group.
# fcm_dsp_session_capacity DOMAIN
# Print the FastRPC session capacity of DOMAIN described by the device tree:
# the enabled compute-cb nodes below the fastrpc node whose "label" is the
# domain. The kernel driver makes one session per compute-cb device
# (fastrpc_cb_probe), gives every open of the domain device one of them and
# refuses the next open with "No session available" (-EBUSY). DT root:
# FCM_DT_ROOT, else the runtime device tree. Returns 1, printing nothing, when
# no enabled compute-cb of the domain is described.
fcm_dsp_session_capacity() {
    fdc_label=$(domain_to_endpoint_label "$1")
    fdc_root=${FCM_DT_ROOT:-}
    if [ -z "$fdc_root" ]; then
        for fdc_r in /proc/device-tree /sys/firmware/devicetree/base; do
            if [ -d "$fdc_r" ]; then
                fdc_root=$fdc_r
                break
            fi
        done
    fi
    if [ -z "$fdc_label" ] || [ ! -d "$fdc_root" ]; then
        return 1
    fi
    # The trailing slash makes find descend into a /proc/device-tree symlink.
    fdc_cap=$(find "${fdc_root%/}/" -type d -name 'compute-cb*' 2>/dev/null |
        while IFS= read -r fdc_cb; do
            fdc_parent=${fdc_cb%/*}
            [ -r "$fdc_parent/label" ] || continue
            [ "$(tr -d '\000' <"$fdc_parent/label" 2>/dev/null)" = "$fdc_label" ] || continue
            fdc_ok=1
            for fdc_n in "$fdc_cb" "$fdc_parent"; do
                if [ -r "$fdc_n/status" ]; then
                    case "$(tr -d '\000' <"$fdc_n/status" 2>/dev/null)" in
                        okay|ok) ;;
                        *) fdc_ok=0 ;;
                    esac
                fi
            done
            [ "$fdc_ok" -eq 1 ] || continue
            printf '1\n'
        done | awk '{ s += $1 } END { print s + 0 }')
    if [ "${fdc_cap:-0}" -lt 1 ]; then
        return 1
    fi
    printf '%s\n' "$fdc_cap"
}

# fcm_conc_plan
# Set FCM_CONC_PLAN to "domain:pd:clients" words. FCM_WORKERS=auto (default)
# fills each DSP to its client budget derived below, at most 8 per target (a
# generic bound); when the device tree does not describe the capacity it runs
# 2 per target (a generic bound, logged). A number given with --workers is
# that many clients per target, lowered per DSP so that the clients started at
# once on one DSP fit its session capacity (fcm_dsp_session_capacity). A starting libadsprpc client
# can hold two sessions of its DSP, its own and the temporary one of the
# capability query (quic/fastrpc src/fastrpc_cap.c), so a DSP runs at most half
# its capacity in clients, at least one. Beyond that the kernel refuses the
# open and the client fails with 0x72 (AEE_ECONNREFUSED): over-subscription is
# not what this suite verifies. A target left with no client is logged; its
# calls stay covered one at a time by the functional suites.
fcm_conc_plan() {
    FCM_CONC_PLAN=""
    fcq_doms=""
    for fcq_t in $FCM_TARGETS; do
        fcq_doms=$(append_unique "$fcq_doms" "${fcq_t%%:*}")
    done
    for fcq_d in $fcq_doms; do
        fcq_npd=0
        for fcq_t in $FCM_TARGETS; do
            [ "${fcq_t%%:*}" != "$fcq_d" ] || fcq_npd=$((fcq_npd + 1))
        done
        if [ "$FCM_WORKERS" = auto ]; then
            fcq_want=$((8 * fcq_npd))
            fcq_src="auto (DT capacity, generic bound 8 per target)"
        else
            fcq_want=$((FCM_WORKERS * fcq_npd))
            fcq_src="--workers $FCM_WORKERS per target"
        fi
        fcq_run=$fcq_want
        if fcq_cap=$(fcm_dsp_session_capacity "$fcq_d"); then
            fcq_max=$((fcq_cap / 2))
            [ "$fcq_max" -ge 1 ] || fcq_max=1
            [ "$fcq_run" -le "$fcq_max" ] || fcq_run=$fcq_max
            log_info "[CAP] domain=$(domain_to_name "$fcq_d") sessions=$fcq_cap (enabled compute-cb) clients from $fcq_src: requested=$fcq_want max=$fcq_max running=$fcq_run"
        elif [ "$FCM_WORKERS" = auto ]; then
            fcq_run=$((2 * fcq_npd))
            log_info "[CAP] domain=$(domain_to_name "$fcq_d") session capacity not described in the device tree, running 2 clients per target (generic bound; set --workers to override): running=$fcq_run"
        else
            log_info "[CAP] domain=$(domain_to_name "$fcq_d") session capacity not described in the device tree, running the requested $fcq_want clients ($fcq_src)"
        fi
        fcq_k=0
        for fcq_t in $FCM_TARGETS; do
            [ "${fcq_t%%:*}" = "$fcq_d" ] || continue
            fcq_w=$((fcq_run / fcq_npd))
            [ "$fcq_k" -ge $((fcq_run % fcq_npd)) ] || fcq_w=$((fcq_w + 1))
            if [ "$fcq_w" -eq 0 ]; then
                log_info "[CAP] $(fcm_target_label "$fcq_t"): no overlapping client, the DSP session budget went to its other PD"
            fi
            FCM_CONC_PLAN="$FCM_CONC_PLAN $fcq_t:$fcq_w"
            fcq_k=$((fcq_k + 1))
        done
    done
}

fcm_run_concurrency() {
    fcm_prepare
    fcm_select_targets
    fcm_conc_plan
    for fcr_g in $FCM_GROUPS; do
        fcr_cdir="$FCM_RESULT_DIR/conc_$fcr_g"
        mkdir -p "$fcr_cdir" || test_result_finish FAIL "cannot create $fcr_cdir"
        fcr_cmark=$(kernel_log_mark) || fcr_cmark=0
        fcr_cur=$(fcm_journal_cursor)
        fcr_jobs=""
        fcr_n=0
        for fcr_p in $FCM_CONC_PLAN; do
            fcr_t=${fcr_p%:*}
            fcr_w=1
            while [ "$fcr_w" -le "${fcr_p##*:}" ]; do
                fcr_n=$((fcr_n + 1))
                fcr_wdir="$fcr_cdir/w$fcr_n"
                mkdir -p "$fcr_wdir/tmp" || test_result_finish FAIL "cannot create $fcr_wdir"
                (
                    TMPDIR="$fcr_wdir/tmp"
                    export TMPDIR
                    fcm_exec "${fcr_t%%:*}" "${fcr_t##*:}" "$fcr_g" "$fcr_wdir/payload.log"
                ) &
                FCM_PIDS="$FCM_PIDS $!"
                fcr_jobs="$fcr_jobs $!:$fcr_n:$fcr_t"
                fcr_w=$((fcr_w + 1))
            done
        done
        log_info "[CONC] group=$fcr_g started $fcr_n overlapping clients: $fcr_jobs"
        for fcr_j in $fcr_jobs; do
            wait "${fcr_j%%:*}" 2>/dev/null || true
        done
        FCM_PIDS=""
        for fcr_j in $fcr_jobs; do
            fcr_rest=${fcr_j#*:}
            fcr_wn=${fcr_rest%%:*}
            fcr_wt=${fcr_rest#*:}
            log_info "[CONC] worker=$fcr_wn target=$(fcm_target_label "$fcr_wt")"
            fcm_verdict "$fcr_cdir/w$fcr_wn/payload.log"
            case "$FCM_V" in
                fail)
                    test_result_record FAIL "conc $fcr_g worker $fcr_wn $(fcm_target_label "$fcr_wt"): $FCM_REASON"
                    fcm_payload_evidence "$fcr_cdir/w$fcr_wn/payload.log" "$fcr_cur"
                    ;;
                skip) test_result_record SKIP "conc $fcr_g worker $fcr_wn $(fcm_target_label "$fcr_wt"): $FCM_REASON" ;;
                pass) test_result_record PASS "conc $fcr_g worker $fcr_wn $(fcm_target_label "$fcr_wt"): $FCM_REASON" ;;
            esac
        done
        for fcr_t in $FCM_TARGETS; do
            if ! fcm_post_check "${fcr_t%%:*}" "conc_$fcr_g" "$fcr_cmark" "$fcr_cdir/post_${fcr_t%%:*}_${fcr_t##*:}"; then
                test_result_record FAIL "conc $fcr_g after overlap, $(fcm_target_label "$fcr_t"): $FCM_POST_REASON"
            fi
        done
        fcr_left=$(fcm_bin_pids)
        if [ -n "$fcr_left" ]; then
            test_result_record FAIL "conc $fcr_g: payload processes still alive after wait: $fcr_left"
        fi
    done
    fcm_finish_counts
}

# fcm_fd_count
# Print the number of open descriptors of this shell.
fcm_fd_count() {
    fcd_n=0
    for fcd_f in "/proc/$$/fd"/*; do
        [ -e "$fcd_f" ] && fcd_n=$((fcd_n + 1))
    done
    printf '%s\n' "$fcd_n"
}

# fcm_mem_available_kb
# Print MemAvailable in kB.
fcm_mem_available_kb() {
    awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null
}

# fcm_run_stability
# Repeat every group on every target for FCM_ITERATIONS (or FCM_DURATION s).
# Each step must pass. Reports descriptors, payload processes and MemAvailable
# per iteration, gates descriptors of this shell and leftover payload
# processes. MemAvailable is reported only, it is a system-wide endpoint.
fcm_run_stability() {
    fcm_prepare
    fcm_select_targets
    fcr_fd0=$(fcm_fd_count)
    fcr_h0=$(fcm_fastrpc_holders)
    fcr_slab0=$(fcm_slab_kb)
    fcr_start=$(fcm_now_ms)
    fcr_it=1
    fcr_first_bad=""
    log_info "[STAB] iter | fds | fastrpc_fds | Slab_kB | MemAvailable_kB | payload_pids | verdict"
    while :; do
        fcr_before=$TEST_RESULT_FAIL_COUNT
        for fcr_t in $FCM_TARGETS; do
            for fcr_g in $FCM_GROUPS; do
                fcm_step "$fcr_t" "$fcr_g" "i$fcr_it" || true
            done
        done
        fcr_left=$(fcm_bin_pids)
        fcr_fd=$(fcm_fd_count)
        if [ "$TEST_RESULT_FAIL_COUNT" -gt "$fcr_before" ]; then
            fcr_vv=FAIL
            [ -n "$fcr_first_bad" ] || fcr_first_bad=$fcr_it
        else
            fcr_vv=ok
        fi
        fcr_h=$(fcm_fastrpc_holders)
        log_info "[STAB] $fcr_it | $fcr_fd | $fcr_h | $(fcm_slab_kb) | $(fcm_mem_available_kb) | ${fcr_left:-none} | $fcr_vv"
        if [ -n "$fcr_left" ]; then
            test_result_record FAIL "iteration $fcr_it: payload processes left running: $fcr_left"
            break
        fi
        [ "$fcr_vv" = FAIL ] && break
        if [ "$FCM_DURATION" -gt 0 ]; then
            [ $(($(fcm_now_ms) - fcr_start)) -lt $((FCM_DURATION * 1000)) ] || break
        elif [ "$fcr_it" -ge "$FCM_ITERATIONS" ]; then
            break
        fi
        fcr_it=$((fcr_it + 1))
    done
    fcr_fd=$(fcm_fd_count)
    if [ "$fcr_fd" -gt $((fcr_fd0 + 4)) ]; then
        test_result_record FAIL "descriptor growth of the runner: $fcr_fd0 -> $fcr_fd over $fcr_it iteration(s)"
    fi
    log_info "[STAB] Slab_kB start=${fcr_slab0:-na} end=$(fcm_slab_kb) (reported, system-wide), fastrpc_fds start=$fcr_h0 end=$(fcm_fastrpc_holders)"
    log_info "[STAB] iterations=$fcr_it first_failing=${fcr_first_bad:-none}"
    fcm_finish_counts
}

# fcm_median FILE
# Print the median of the numbers in FILE (one per line), 1 when it is empty.
fcm_median() {
    sort -n "$1" | awk '{ v[NR] = $1 } END { if (NR == 0) exit 1; if (NR % 2) print v[(NR + 1) / 2]; else print int((v[NR / 2] + v[NR / 2 + 1]) / 2) }'
}

# fcm_run_kpi
# Wall time of each group per target: warm-up runs, then samples; median, min
# and max in ms to $FCM_RESULT_DIR/kpi.csv and the log.
fcm_run_kpi() {
    fcm_prepare
    fcm_select_targets
    fcr_csv="$FCM_RESULT_DIR/kpi.csv"
    echo "target_group,samples,median_ms,min_ms,max_ms" >"$fcr_csv"
    log_info "[KPI] workload=FastRPC payload group call, one run per sample, warmup=$FCM_WARMUP samples=$FCM_SAMPLES goal_median_ms=$FCM_MAX_MEDIAN_MS"
    for fcr_t in $FCM_TARGETS; do
        for fcr_g in $FCM_GROUPS; do
            fcr_lab="$(fcm_target_label "$fcr_t")/$fcr_g"
            fcr_vals="$FCM_RESULT_DIR/$(printf '%s' "$fcr_lab" | tr '/' '_').ms"
            : >"$fcr_vals"
            fcr_ok=1
            fcr_i=1
            while [ "$fcr_i" -le $((FCM_WARMUP + FCM_SAMPLES)) ]; do
                fcm_step "$fcr_t" "$fcr_g" "s$fcr_i" || fcr_ok=0
                [ "$fcr_ok" -eq 1 ] || break
                if [ "$fcr_i" -gt "$FCM_WARMUP" ]; then
                    echo "$FCM_STEP_MS" >>"$fcr_vals"
                fi
                fcr_i=$((fcr_i + 1))
            done
            [ "$fcr_ok" -eq 1 ] || continue
            fcr_med=$(fcm_median "$fcr_vals") || fcr_med=""
            if [ -z "$fcr_med" ]; then
                test_result_record FAIL "$fcr_lab: no valid sample, measurement invalid"
                continue
            fi
            fcr_min=$(sort -n "$fcr_vals" | head -n 1)
            fcr_max=$(sort -n "$fcr_vals" | tail -n 1)
            echo "$fcr_lab,$FCM_SAMPLES,$fcr_med,$fcr_min,$fcr_max" >>"$fcr_csv"
            log_info "[KPI] $fcr_lab samples=$(tr '\n' ' ' <"$fcr_vals")ms median=${fcr_med}ms min=${fcr_min}ms max=${fcr_max}ms"
            if [ "$FCM_MAX_MEDIAN_MS" -gt 0 ] && [ "$fcr_med" -gt "$FCM_MAX_MEDIAN_MS" ]; then
                test_result_record FAIL "$fcr_lab: median ${fcr_med}ms above goal ${FCM_MAX_MEDIAN_MS}ms"
            else
                test_result_record PASS "$fcr_lab: median ${fcr_med}ms min ${fcr_min}ms max ${fcr_max}ms over $FCM_SAMPLES verified samples"
            fi
        done
    done
    sed 's/^/[KPI-TABLE] /' "$fcr_csv"
    fcm_finish_counts
}
