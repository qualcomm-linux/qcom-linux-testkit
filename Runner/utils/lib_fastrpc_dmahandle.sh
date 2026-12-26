#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034 # Settings are read by the suites and lib_fastrpc.sh.

# FastRPC dma-buf handle (dmahandle) test-group driver shared by the
# FastRPC_DMAHandle_* suites. It runs the Unity test groups of the FastRPC
# base-test binary, built from qualcomm/fastrpc test/base_test, per domain and
# protection domain, and checks each group's own output, the kernel log
# window of the group and the state of the domain remoteproc.
#
# Binary interface used (qualcomm/fastrpc test/base_test):
#   fastrpc_test -l groups                   list groups, no DSP access
#   fastrpc_test -d DOMAIN -u PD -g GROUP -v run one group, Unity verbose
# Unity prints "N Tests M Failures K Ignored" after a run.
#
# Needs functestlib.sh and lib_fastrpc.sh to be sourced by the caller.

# --- option defaults (environment values are the YAML-less standalone defaults)
fdh_set_defaults() {
    FDH_BIN="${FASTRPC_TEST_BIN:-}"
    FDH_SKEL_DIR="${FASTRPC_TEST_SKEL_DIR:-}"
    FDH_URL="${FASTRPC_TEST_URL:-}"
    FDH_PD_FLAG="${FASTRPC_TEST_PD_FLAG:--u}"
    FDH_TIMEOUT=120
    FDH_DOMAIN=""
    FDH_PD_MODE="both"
    FDH_GROUPS=""
    FDH_ITERATIONS=10
    FDH_DURATION=0
    FDH_CLIENTS=auto
    FDH_SAMPLES=5
    FDH_WARMUP=1
    FDH_GOAL_MS=""
    FDH_MEM_LIMIT_KB=""
    FDH_SHOW_HELP=0
    FDH_ARG_ERROR=""
}

# fdh_is_uint VALUE: returns 0 for a non-empty decimal number.
fdh_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# fdh_usage SUITE: print the common option list.
fdh_usage() {
    cat <<EOF2
Usage: $1 [options]
  --bin PATH          FastRPC base-test binary (env FASTRPC_TEST_BIN, default: fastrpc_test in PATH)
  --skel-dir DIR      directory with the DSP test skels (env FASTRPC_TEST_SKEL_DIR)
  --url URL           tarball with binary and skels (env FASTRPC_TEST_URL)
  --domain NAME       one domain: adsp cdsp cdsp1 gdsp0 (default: every running domain)
  --pd-mode MODE      signed-only, unsigned-only or both (default both)
  --groups "G1 G2"    exact Unity group names, replaces the keyword selection
  --timeout SEC       bound of one group run (default 120)
  --iterations N      stability iterations (default 10)
  --duration SEC      stability time bound, 0 = iterations only (default 0)
  --clients N|auto    concurrent clients; auto (or 0) = online CPUs, at most the
                      generic bound of 4 and at least 2 (default auto)
  --samples N         KPI samples (default 5)
  --warmup N          KPI warm-up runs (default 1)
  --goal-ms MS        optional KPI goal for the median group time
  --mem-limit-kb KB   optional stability bound for MemAvailable loss
  -h, --help          this text
EOF2
}

# fdh_need_value OPTION COUNT: sets FDH_ARG_ERROR when a value is missing.
fdh_need_value() {
    if [ "$2" -lt 2 ]; then
        FDH_ARG_ERROR="option $1 needs a value"
        return 1
    fi
    return 0
}

# fdh_parse_args ARG...: fill the FDH_* settings. Returns 1 and sets
# FDH_ARG_ERROR for an unknown option or invalid value.
fdh_parse_args() {
    fdh_set_defaults
    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help) FDH_SHOW_HELP=1; shift; continue ;;
            --bin|--skel-dir|--url|--domain|--pd-mode|--groups|--timeout|--iterations|--duration|--clients|--samples|--warmup|--goal-ms|--mem-limit-kb)
                fdh_need_value "$1" "$#" || return 1
                ;;
            *)
                FDH_ARG_ERROR="unknown option: $1"
                return 1
                ;;
        esac
        fpa_val="$2"
        case "$1" in
            --bin) FDH_BIN="$fpa_val" ;;
            --skel-dir) FDH_SKEL_DIR="$fpa_val" ;;
            --url) FDH_URL="$fpa_val" ;;
            --domain) FDH_DOMAIN="$fpa_val" ;;
            --pd-mode) FDH_PD_MODE="$fpa_val" ;;
            --groups) FDH_GROUPS="$fpa_val" ;;
            --timeout) FDH_TIMEOUT="$fpa_val" ;;
            --iterations) FDH_ITERATIONS="$fpa_val" ;;
            --duration) FDH_DURATION="$fpa_val" ;;
            --clients) FDH_CLIENTS="$fpa_val" ;;
            --samples) FDH_SAMPLES="$fpa_val" ;;
            --warmup) FDH_WARMUP="$fpa_val" ;;
            --goal-ms) FDH_GOAL_MS="$fpa_val" ;;
            --mem-limit-kb) FDH_MEM_LIMIT_KB="$fpa_val" ;;
        esac
        shift 2
    done
    [ "$FDH_CLIENTS" = auto ] && FDH_CLIENTS=0
    for fpa_pair in "timeout:$FDH_TIMEOUT" "iterations:$FDH_ITERATIONS" "duration:$FDH_DURATION" \
        "clients:$FDH_CLIENTS" "samples:$FDH_SAMPLES" "warmup:$FDH_WARMUP"; do
        if ! fdh_is_uint "${fpa_pair#*:}"; then
            FDH_ARG_ERROR="--${fpa_pair%%:*} needs a decimal number, got '${fpa_pair#*:}'"
            return 1
        fi
    done
    if [ "$FDH_TIMEOUT" -lt 1 ] || [ "$FDH_ITERATIONS" -lt 1 ] || [ "$FDH_SAMPLES" -lt 1 ]; then
        FDH_ARG_ERROR="--timeout, --iterations and --samples must be at least 1"
        return 1
    fi
    for fpa_pair in "goal-ms:$FDH_GOAL_MS" "mem-limit-kb:$FDH_MEM_LIMIT_KB"; do
        if [ -n "${fpa_pair#*:}" ] && ! fdh_is_uint "${fpa_pair#*:}"; then
            FDH_ARG_ERROR="--${fpa_pair%%:*} needs a decimal number, got '${fpa_pair#*:}'"
            return 1
        fi
    done
    case "$FDH_PD_MODE" in
        signed-only|unsigned-only|both) ;;
        *)
            FDH_ARG_ERROR="--pd-mode must be signed-only, unsigned-only or both, got '$FDH_PD_MODE'"
            return 1
            ;;
    esac
    case "$FDH_PD_FLAG" in
        -u|-U) ;;
        *)
            FDH_ARG_ERROR="FASTRPC_TEST_PD_FLAG must be -u or -U, got '$FDH_PD_FLAG'"
            return 1
            ;;
    esac
    return 0
}

# fdh_norm TEXT: lower case without underscores, dashes and spaces.
fdh_norm() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '_ -'
}

# fdh_find_bin: resolve FDH_BIN. Returns 0, 1 (missing, reason in FDH_WHY)
# or 2 (payload download unavailable, reason in FDH_WHY).
fdh_find_bin() {
    FDH_WHY=""
    if [ -z "$FDH_BIN" ] && [ -n "$FDH_URL" ]; then
        fdh_url_rc=0
        extract_tar_from_url "$FDH_URL" || fdh_url_rc=$?
        if [ "$fdh_url_rc" -ne 0 ]; then
            FDH_WHY="FASTRPC_TEST_URL $FDH_URL could not be fetched or extracted (rc=$fdh_url_rc)"
            return 2
        fi
        FDH_BIN=$(find "${LOG_DIR:-.}" -type f -name fastrpc_test 2>/dev/null | head -n 1)
        if [ -n "$FDH_BIN" ] && [ -z "$FDH_SKEL_DIR" ]; then
            FDH_SKEL_DIR=$(dirname "$FDH_BIN")
        fi
    fi
    if [ -z "$FDH_BIN" ]; then
        FDH_BIN=$(command -v fastrpc_test 2>/dev/null || true)
        if [ -z "$FDH_BIN" ]; then
            FDH_WHY="FASTRPC_TEST_BIN is unset and fastrpc_test is not in PATH"
            return 1
        fi
    fi
    if [ ! -f "$FDH_BIN" ] || [ ! -x "$FDH_BIN" ]; then
        FDH_WHY="FASTRPC_TEST_BIN $FDH_BIN not found or not executable"
        return 1
    fi
    case "$FDH_BIN" in
        /*) ;;
        *) FDH_BIN="$(pwd)/$FDH_BIN" ;;
    esac
    FDH_BIN_DIR=$(dirname "$FDH_BIN")
    return 0
}

# fdh_list_groups: print the group names of the binary that mention dmahandle.
# Output: one name per line. Returns 0 when the listing worked, 1 otherwise.
fdh_list_groups() {
    flg_out="$FDH_RESULT_DIR/groups.raw"
    log_info "[RUN] (cd $FDH_BIN_DIR) $FDH_BIN -l groups"
    (cd "$FDH_BIN_DIR" && run_with_timeout 30 "$FDH_BIN" -l groups) >"$flg_out" 2>&1 || return 1
    sed -e 's/^[[:space:]]*[-*][[:space:]]*//' -e 's/^[[:space:]]*//' "$flg_out" |
        awk '{ print $1 }' | grep -E '^[A-Za-z0-9_]+$' | while IFS= read -r flg_name; do
            case "$(fdh_norm "$flg_name")" in
                *dmahandle*) printf '%s\n' "$flg_name" ;;
            esac
        done
    return 0
}

# fdh_groups_for_keyword KEYWORD: print listed groups whose normalized name has KEYWORD.
fdh_groups_for_keyword() {
    fgk_key=$(fdh_norm "$1")
    while IFS= read -r fgk_name; do
        [ -n "$fgk_name" ] || continue
        case "$(fdh_norm "$fgk_name")" in
            *"$fgk_key"*) printf '%s\n' "$fgk_name" ;;
        esac
    done <"$FDH_GROUP_LIST"
}

# fdh_parse_unity LOG: set FDH_TESTS, FDH_FAILS, FDH_IGNORED ("" when no summary).
fdh_parse_unity() {
    fpu_line=$(sed -n 's/^[[:space:]]*\([0-9][0-9]*\) Tests[[:space:]]*\([0-9][0-9]*\) Failures[[:space:]]*\([0-9][0-9]*\) Ignored.*/\1 \2 \3/p' "$1" | tail -n 1)
    if [ -z "$fpu_line" ]; then
        FDH_TESTS=""; FDH_FAILS=""; FDH_IGNORED=""
        return 1
    fi
    read -r FDH_TESTS FDH_FAILS FDH_IGNORED <<EOF2
$fpu_line
EOF2
    return 0
}

# fdh_verdict LOG RC DOMAIN: set FDH_STATUS (PASS/FAIL/SKIP) and FDH_REASON
# from the exit status and the Unity summary of one group run.
fdh_verdict() {
    fv_log=$1; fv_rc=$2; fv_dom=$3
    FDH_STATUS=FAIL
    FDH_REASON=""
    if [ "$fv_rc" -eq 124 ]; then
        FDH_REASON="timed out after ${FDH_TIMEOUT}s (hang)"
        return 0
    fi
    fv_why=$(fastrpc_invocation_domain_unsupported_reason "$fv_log" "$fv_dom" || true)
    if [ -n "$fv_why" ]; then
        FDH_STATUS=SKIP
        FDH_REASON="test binary cannot drive the domain: $fv_why"
        return 0
    fi
    if ! fdh_parse_unity "$fv_log"; then
        FDH_REASON="no Unity summary line (crash, signal or unsupported option), rc=$fv_rc"
        return 0
    fi
    if [ "$FDH_FAILS" -gt 0 ]; then
        FDH_REASON="$FDH_FAILS of $FDH_TESTS test(s) failed, rc=$fv_rc"
    elif [ "$fv_rc" -ne 0 ]; then
        FDH_REASON="summary reports no failure but the binary exited rc=$fv_rc"
    elif [ "$FDH_TESTS" -eq 0 ]; then
        FDH_STATUS=SKIP
        FDH_REASON="group selected no test (0 Tests)"
    elif [ "$FDH_IGNORED" -ge "$FDH_TESTS" ]; then
        FDH_STATUS=SKIP
        FDH_REASON="all $FDH_TESTS test(s) ignored by the binary"
    else
        FDH_STATUS=PASS
        FDH_REASON="$FDH_TESTS test(s), $FDH_FAILS failed, $FDH_IGNORED ignored"
    fi
    return 0
}

# fdh_exec DOMAIN PD GROUP LOG: run one group bounded by FDH_TIMEOUT.
# Sets FDH_RC and FDH_MS (wall time).
fdh_exec() {
    fe_start=$(get_monotonic_ms)
    (cd "$FDH_BIN_DIR" && run_with_timeout "$FDH_TIMEOUT" "$FDH_BIN" -d "$1" "$FDH_PD_FLAG" "$2" -g "$3" -v) >"$4" 2>&1
    FDH_RC=$?
    fe_end=$(get_monotonic_ms)
    FDH_MS=$((fe_end - fe_start))
}

# fdh_show_log LOG STATUS: put the per-test lines (and on failure the tail) on the console.
fdh_show_log() {
    printf '    --- %s per-test lines (max 30) ---\n' "$1"
    grep -E 'TEST\(|PASS|FAIL|IGNORE|Tests .* Failures' "$1" 2>/dev/null | head -n 30 | sed 's/^/    | /'
    if [ "$2" = FAIL ]; then
        printf '    --- %s last 25 lines ---\n' "$1"
        tail -n 25 "$1" 2>/dev/null | sed 's/^/    | /'
    fi
}

# fdh_remoteproc_state DOMAIN: print the remoteproc state of the domain.
fdh_remoteproc_state() {
    frs_rec=$(fastrpc_remoteproc_domain_state "$1" 2>/dev/null) || {
        printf 'unknown\n'
        return 1
    }
    printf '%s\n' "${frs_rec%%|*}"
}

# fdh_kernel_check DOMAIN MARK LABEL ERRORS_EXPECTED: kernel window check.
# Sets FDH_KSTATUS to PASS, FAIL or UNCHECKED and FDH_KREASON.
fdh_kernel_check() {
    fkc_mark=$2; fkc_label=$3; fkc_exp=${4:-0}
    FDH_KSTATUS=PASS
    FDH_KREASON="no fault, crash or recovery in the kernel log window"
    fkc_dir="$FDH_RESULT_DIR/klog-$(printf '%s' "$fkc_label" | tr -c 'A-Za-z0-9_.-\n' '_')"
    mkdir -p "$fkc_dir"
    fkc_log="$fkc_dir/window.log"
    if [ -z "$fkc_mark" ] || ! kernel_log_since "$fkc_mark" "$fkc_log"; then
        FDH_KSTATUS=UNCHECKED
        FDH_KREASON="kernel log unavailable, window not checked"
        log_warn "$FDH_KREASON ($fkc_label)"
        return 0
    fi
    kernel_fault_report "$fkc_log" "$FDH_FAULT_RE" "$fkc_dir" "FastRPC dmahandle $fkc_label"
    case $? in
        0)
            FDH_KSTATUS=FAIL
            fkc_first=$(grep -m1 . "$fkc_dir/kernel-faults.log" 2>/dev/null | cut -c1-200)
            FDH_KREASON="kernel fault block attributed to FastRPC/DSP/SMMU, first: ${fkc_first:-<empty>} (all lines above as KERNEL-FAULT)"
            return 0
            ;;
    esac
    # Attribute by name: only lines naming this domain, its remoteproc or
    # FastRPC count, a fault of another remoteproc or SMMU user does not.
    fkc_name=$(domain_to_name "$1" 2>/dev/null || true)
    fkc_rec=$(fastrpc_remoteproc_domain_state "$1" 2>/dev/null || true)
    fkc_rpn=$(printf '%s' "$fkc_rec" | awk -F'|' '{ n = split($2, p, "/"); print p[n] "|" $4 }')
    fkc_rpdev=${fkc_rpn%%|*}; fkc_rpname=${fkc_rpn#*|}
    fkc_own="fastrpc"
    for fkc_w in "$fkc_name" "$fkc_rpdev" "$fkc_rpname"; do
        case "$fkc_w" in
            ''|?|??|???|*[!A-Za-z0-9_.-]*) ;;
            *) fkc_own="$fkc_own|$fkc_w" ;;
        esac
    done
    fkc_ownlog="$fkc_dir/own-lines.log"
    grep -Ei "$fkc_own" "$fkc_log" >"$fkc_ownlog" 2>/dev/null || true
    if grep -Eiq 'crash|recover|fatal error' "$fkc_ownlog"; then
        FDH_KSTATUS=FAIL
        FDH_KREASON="DSP crash or recovery message naming $fkc_name in the kernel log window: $(grep -Eim1 'crash|recover|fatal error' "$fkc_ownlog" | cut -c1-160)"
        return 0
    fi
    # An SMMU fault carries no domain name: count it only within 3 lines of a
    # FastRPC or domain line, report the others as unattributed.
    if grep -Eiq 'arm-smmu.*(fault|unhandled)|iommu.*fault|context fault' "$fkc_log"; then
        fkc_near=$(grep -Ei -B3 -A3 "$fkc_own" "$fkc_log" | grep -Ei 'arm-smmu.*(fault|unhandled)|iommu.*fault|context fault' | head -n 1)
        if [ -n "$fkc_near" ]; then
            FDH_KSTATUS=FAIL
            FDH_KREASON="SMMU context fault next to FastRPC/$fkc_name lines in the kernel log window: $(printf '%s' "$fkc_near" | cut -c1-160)"
            return 0
        fi
        log_info "SMMU fault line(s) not attributed to FastRPC or $fkc_name, ignored ($fkc_label): $(grep -Eim1 'fault|unhandled' "$fkc_log" | cut -c1-160)"
    fi
    fkc_errs=$(grep -Ei 'fastrpc' "$fkc_log" | grep -Eci 'fail|error|invalid|err ')
    if [ "$fkc_errs" -gt 0 ]; then
        if [ "$fkc_exp" -eq 1 ]; then
            log_info "$fkc_errs FastRPC error line(s) in the window of $fkc_label, expected: this suite sends invalid fds, lengths and offsets"
        else
            FDH_KSTATUS=FAIL
            FDH_KREASON="$fkc_errs FastRPC error line(s) in the kernel log window: $(grep -Ei 'fastrpc' "$fkc_log" | grep -Eim1 'fail|error|invalid|err ' | cut -c1-160)"
            return 0
        fi
    fi
    return 0
}

# fdh_one DOMAIN PD GROUP TAG: run one group, check output, kernel window and
# remoteproc state, and record exactly one test result. Sets FDH_STATUS, FDH_MS.
fdh_one() {
    fo_dom=$1; fo_pd=$2; fo_grp=$3; fo_tag=$4
    fo_name="$(domain_to_name "$fo_dom")/pd$fo_pd/$fo_grp"
    fo_log="$FDH_RESULT_DIR/run-$(printf '%s' "$fo_name$fo_tag" | tr -c 'A-Za-z0-9_.-\n' '_').log"
    fo_mark=$(kernel_log_mark 2>/dev/null || true)
    log_info "[RUN] $fo_name timeout=${FDH_TIMEOUT}s cmd: $FDH_BIN -d $fo_dom $FDH_PD_FLAG $fo_pd -g $fo_grp -v"
    fdh_exec "$fo_dom" "$fo_pd" "$fo_grp" "$fo_log"
    fdh_verdict "$fo_log" "$FDH_RC" "$fo_dom"
    fo_status=$FDH_STATUS; fo_reason=$FDH_REASON
    fdh_show_log "$fo_name" "$fo_status"
    printf '    [SUMMARY] %s rc=%s tests=%s failures=%s ignored=%s time_ms=%s\n' "$fo_name" "$FDH_RC" "${FDH_TESTS:-n/a}" "${FDH_FAILS:-n/a}" "${FDH_IGNORED:-n/a}" "$FDH_MS"
    fo_ms=$FDH_MS
    if [ "$fo_status" != SKIP ]; then
        fdh_kernel_check "$fo_dom" "$fo_mark" "$fo_name$fo_tag" "$FDH_EXPECT_ERRORS"
        printf '    [KERNEL-LOG] %s: %s\n' "$FDH_KSTATUS" "$FDH_KREASON"
        if [ "$FDH_KSTATUS" = FAIL ]; then
            fo_status=FAIL
            fo_reason="$fo_reason; $FDH_KREASON"
        fi
        fo_rp=$(fdh_remoteproc_state "$fo_dom")
        printf '    [REMOTEPROC] %s state after run: %s\n' "$(domain_to_name "$fo_dom")" "$fo_rp"
        if [ "$fo_rp" != running ]; then
            fo_status=FAIL
            fo_reason="$fo_reason; remoteproc of $(domain_to_name "$fo_dom") is '$fo_rp' after the run, expected running"
        fi
    fi
    FDH_STATUS=$fo_status; FDH_MS=$fo_ms; FDH_REASON=$fo_reason
    test_result_record "$fo_status" "$fo_name: $fo_reason (time ${fo_ms} ms, log $fo_log)"
}

# fdh_prepare: common prerequisites. Finishes the test with SKIP or FAIL.
# Sets FDH_RESULT_DIR, FDH_PAIRS (list of "domain:pd") and FDH_SELECTED (groups).
fdh_prepare() {
    if [ "$(id -u 2>/dev/null)" != 0 ]; then
        test_result_finish SKIP "not root: FastRPC device nodes and the kernel log need root"
    fi
    if ! fdh_find_bin; then
        test_result_finish SKIP "$FDH_WHY"
    fi
    log_info "binary: $FDH_BIN (skel dir: ${FDH_SKEL_DIR:-<runtime layout default>})"
    # Seed a sane wall clock (RTC, then the kernel build time) and wait once
    # for time sync before anything is timed; durations stay monotonic
    # (get_monotonic_ms) because NTP can still step the clock after this.
    ensure_reasonable_clock || log_warn "System clock could not be seeded, log timestamps may read 1970"
    wait_for_time_sync || log_info "Time is not synchronized yet, durations use the monotonic clock"
    FDH_RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "cannot create evidence directory $PWD/results/$TESTNAME"
    FASTRPC_SKEL_BASE="${FASTRPC_SKEL_BASE:-}"
    fastrpc_setup_runtime_layout
    if [ -n "$FDH_SKEL_DIR" ]; then
        if [ ! -d "$FDH_SKEL_DIR" ]; then
            test_result_finish SKIP "test skel directory FASTRPC_TEST_SKEL_DIR $FDH_SKEL_DIR not found"
        fi
        DSP_LIBRARY_PATH="$(fastrpc_merge_dsp_paths "$FDH_SKEL_DIR" "${DSP_LIBRARY_PATH:-}")"
        export DSP_LIBRARY_PATH
        log_info "DSP_LIBRARY_PATH=$DSP_LIBRARY_PATH"
    fi
    fp_heap="${FASTRPC_DMA_HEAP:-/dev/dma_heap/system}"
    if [ ! -e "$fp_heap" ]; then
        test_result_finish SKIP "$fp_heap not present: the dmahandle tests allocate their dma-buf fds from the system heap"
    fi

    FDH_GROUP_LIST="$FDH_RESULT_DIR/groups.list"
    FDH_SELECTED=""
    if [ -n "$FDH_GROUPS" ]; then
        FDH_SELECTED="$FDH_GROUPS"
    else
        if ! fdh_list_groups >"$FDH_GROUP_LIST"; then
            sed 's/^/    | /' "$FDH_RESULT_DIR/groups.raw" 2>/dev/null | head -n 15
            test_result_finish SKIP "FASTRPC_TEST_BIN $FDH_BIN does not support '-l groups' (not the base_test binary), see $FDH_RESULT_DIR/groups.raw"
        fi
        if [ ! -s "$FDH_GROUP_LIST" ]; then
            test_result_finish SKIP "FASTRPC_TEST_BIN $FDH_BIN lists no dmahandle test group, the dmahandle payload is not installed"
        fi
        log_info "dmahandle groups listed by the binary: $(tr '\n' ' ' <"$FDH_GROUP_LIST")"
        for fp_key in $FDH_KEYWORDS; do
            fp_found=$(fdh_groups_for_keyword "$fp_key")
            if [ -z "$fp_found" ]; then
                test_result_record SKIP "no dmahandle group for '$fp_key' in the binary group list"
                continue
            fi
            for fp_g in $fp_found; do
                FDH_SELECTED=$(append_unique "$FDH_SELECTED" "$fp_g")
            done
        done
    fi
    if [ -z "$FDH_SELECTED" ]; then
        test_result_finish SKIP "none of the groups for keywords '$FDH_KEYWORDS' exists in $FDH_BIN"
    fi
    log_info "selected groups: $FDH_SELECTED"

    CLI_DOMAIN_NAME="$FDH_DOMAIN"; CLI_DOMAIN=""; DOMAIN_MODE="auto"
    UNSIGNED_PD_FLAG=0; PD_MODE="$FDH_PD_MODE"; FASTRPC_UNSIGNED_PD=0
    fp_domains=$(resolve_domains_to_test)
    if [ -z "$fp_domains" ]; then
        test_result_finish SKIP "no runnable FastRPC domain: needs a running domain remoteproc and /dev/fastrpc-<domain>[-secure]${FDH_DOMAIN:+ (requested domain $FDH_DOMAIN)}"
    fi
    FDH_PAIRS=""
    for fp_d in $fp_domains; do
        if ! fastrpc_domain_endpoint_available "$fp_d"; then
            test_result_record SKIP "domain $(domain_to_name "$fp_d"): no /dev/fastrpc endpoint"
            continue
        fi
        fp_st=$(fdh_remoteproc_state "$fp_d")
        if [ "$fp_st" != running ]; then
            test_result_record SKIP "domain $(domain_to_name "$fp_d"): remoteproc state '$fp_st', not runnable"
            continue
        fi
        fp_pds=$(effective_pds_for_domain "$fp_d")
        if [ -z "$fp_pds" ]; then
            test_result_record SKIP "domain $(domain_to_name "$fp_d"): no protection domain matches --pd-mode $FDH_PD_MODE"
            continue
        fi
        for fp_p in $fp_pds; do
            FDH_PAIRS="$FDH_PAIRS $fp_d:$fp_p"
        done
    done
    if [ -z "$FDH_PAIRS" ]; then
        test_result_finish_skip_unless_failed "no domain x PD combination is runnable, see the SKIP records above"
    fi
    log_info "domain:pd combinations: $FDH_PAIRS"
}

# --- level drivers -----------------------------------------------------------

fdh_run_functional() {
    for fr_pair in $FDH_PAIRS; do
        for fr_g in $FDH_SELECTED; do
            fdh_one "${fr_pair%%:*}" "${fr_pair##*:}" "$fr_g" ""
        done
    done
}

# fdh_clients: number of concurrent clients: --clients when above 1, else
# (auto) the online CPU count of the DUT, at most the generic bound of 4 and
# at least 2. Prints the count; the caller logs how it was chosen.
fdh_clients() {
    if [ "$FDH_CLIENTS" -gt 1 ]; then
        printf '%s\n' "$FDH_CLIENTS"
        return
    fi
    fc_n=$(online_cpu_count)
    [ "$fc_n" -gt 4 ] && fc_n=4
    [ "$fc_n" -lt 2 ] && fc_n=2
    printf '%s\n' "$fc_n"
}

# fdh_round LABEL DOMAIN PD GROUP...: start one client per GROUP together,
# wait for each PID, verdict per client, assert the runs overlapped.
fdh_round() {
    frd_label=$1; frd_dom=$2; frd_pd=$3
    shift 3
    frd_dir="$FDH_RESULT_DIR/round-$(printf '%s' "$frd_label" | tr -c 'A-Za-z0-9_.-\n' '_')"
    mkdir -p "$frd_dir"
    frd_mark=$(kernel_log_mark 2>/dev/null || true)
    frd_i=0; frd_pids=""
    for frd_g in "$@"; do
        frd_i=$((frd_i + 1))
        (
            frd_s=$(get_monotonic_ms)
            (cd "$FDH_BIN_DIR" && run_with_timeout "$FDH_TIMEOUT" "$FDH_BIN" -d "$frd_dom" "$FDH_PD_FLAG" "$frd_pd" -g "$frd_g" -v) >"$frd_dir/client$frd_i.log" 2>&1
            frd_r=$?
            frd_e=$(get_monotonic_ms)
            printf '%s %s %s\n' "$frd_r" "$frd_s" "$frd_e" >"$frd_dir/client$frd_i.rc"
        ) &
        frd_pids="$frd_pids $!"
    done
    log_info "[ROUND] $frd_label: $frd_i client(s) started, pids:$frd_pids"
    for frd_p in $frd_pids; do
        wait "$frd_p" || true
    done
    frd_bad=0; frd_maxs=0; frd_mine=999999999999; frd_i=0
    for frd_g in "$@"; do
        frd_i=$((frd_i + 1))
        if [ ! -s "$frd_dir/client$frd_i.rc" ]; then
            frd_bad=$((frd_bad + 1))
            printf '    [CLIENT %s] %s: no exit record (client killed)\n' "$frd_i" "$frd_g"
            continue
        fi
        read -r frd_r frd_s frd_e <"$frd_dir/client$frd_i.rc"
        fdh_verdict "$frd_dir/client$frd_i.log" "$frd_r" "$frd_dom"
        printf '    [CLIENT %s] group=%s rc=%s start_ms=%s end_ms=%s status=%s (%s)\n' "$frd_i" "$frd_g" "$frd_r" "$frd_s" "$frd_e" "$FDH_STATUS" "$FDH_REASON"
        [ "$FDH_STATUS" = FAIL ] && fdh_show_log "client$frd_i" FAIL
        [ "$FDH_STATUS" = PASS ] || frd_bad=$((frd_bad + 1))
        [ "$frd_s" -gt "$frd_maxs" ] && frd_maxs=$frd_s
        [ "$frd_e" -lt "$frd_mine" ] && frd_mine=$frd_e
    done
    fdh_kernel_check "$frd_dom" "$frd_mark" "round-$frd_label" 0
    printf '    [KERNEL-LOG] %s: %s\n' "$FDH_KSTATUS" "$FDH_KREASON"
    frd_rp=$(fdh_remoteproc_state "$frd_dom")
    printf '    [REMOTEPROC] state after round: %s; latest start %s ms, earliest end %s ms\n' "$frd_rp" "$frd_maxs" "$frd_mine"
    if [ "$frd_bad" -gt 0 ]; then
        test_result_record FAIL "$frd_label: $frd_bad of $frd_i client(s) did not pass (logs in $frd_dir)"
    elif [ "$FDH_KSTATUS" = FAIL ]; then
        test_result_record FAIL "$frd_label: clients passed but $FDH_KREASON"
    elif [ "$frd_rp" != running ]; then
        test_result_record FAIL "$frd_label: remoteproc '$frd_rp' after the round, expected running"
    elif [ "$frd_maxs" -ge "$frd_mine" ]; then
        test_result_record SKIP "$frd_label: clients passed but did not overlap in time (latest start $frd_maxs ms >= earliest end $frd_mine ms), concurrency not proven"
    else
        FDH_OVERLAP_PASS=$((${FDH_OVERLAP_PASS:-0} + 1))
        test_result_record PASS "$frd_label: $frd_i overlapping client(s) all passed, clean kernel log, remoteproc running"
    fi
}

fdh_run_concurrency() {
    if [ "$FDH_CLIENTS" -eq 1 ]; then
        log_warn "--clients 1 cannot overlap, using 2 clients"
    fi
    frc_n=$(fdh_clients)
    if [ "$FDH_CLIENTS" -gt 1 ]; then
        log_info "concurrent clients: $frc_n (--clients override)"
    else
        log_info "concurrent clients: $frc_n (auto: $(online_cpu_count) online CPU(s), generic bound 4, minimum 2)"
    fi
    for frc_pair in $FDH_PAIRS; do
        frc_d=${frc_pair%%:*}; frc_p=${frc_pair##*:}
        frc_first=""
        for frc_g in $FDH_SELECTED; do
            case "$(fdh_norm "$frc_g")" in
                *concurrency*)
                    # the binary's own concurrency group runs on its own
                    fdh_one "$frc_d" "$frc_p" "$frc_g" ""
                    ;;
                *)
                    [ -n "$frc_first" ] || frc_first=$frc_g
                    ;;
            esac
        done
        [ -n "$frc_first" ] || frc_first=${FDH_SELECTED%% *}
        # round A: N clients of the same group on one domain and PD
        frc_args=""; frc_i=0
        while [ "$frc_i" -lt "$frc_n" ]; do
            frc_args="$frc_args $frc_first"
            frc_i=$((frc_i + 1))
        done
        # shellcheck disable=SC2086
        fdh_round "$(domain_to_name "$frc_d")/pd$frc_p same-group x$frc_n" "$frc_d" "$frc_p" $frc_args
        # round B: one client per selected group, different tests together
        frc_ng=0
        for frc_g in $FDH_SELECTED; do frc_ng=$((frc_ng + 1)); done
        if [ "$frc_ng" -lt 2 ]; then
            test_result_record SKIP "$(domain_to_name "$frc_d")/pd$frc_p mixed-groups: only $frc_ng group selected, at least 2 different groups are needed for the mixed round"
        else
            # shellcheck disable=SC2086
            fdh_round "$(domain_to_name "$frc_d")/pd$frc_p mixed-groups" "$frc_d" "$frc_p" $FDH_SELECTED
        fi
    done
}

# fdh_dmabuf_count: number of exported dma-bufs, empty when not exposed.
fdh_dmabuf_count() {
    [ -d /sys/kernel/dmabuf/buffers ] || return 1
    find /sys/kernel/dmabuf/buffers -mindepth 1 -maxdepth 1 2>/dev/null | wc -l
}

# fdh_leftover_clients: count test-binary processes still alive.
fdh_leftover_clients() {
    flc_base=$(basename "$FDH_BIN" | cut -c1-15)
    flc_n=0
    for flc_c in /proc/[0-9]*/comm; do
        [ -r "$flc_c" ] || continue
        [ "$(cat "$flc_c" 2>/dev/null)" = "$flc_base" ] && flc_n=$((flc_n + 1))
    done
    printf '%s\n' "$flc_n"
}

fdh_memavail_kb() {
    awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null
}

fdh_run_stability() {
    frs_start=$(get_monotonic_ms)
    frs_mem0=$(fdh_memavail_kb)
    frs_dm0=$(fdh_dmabuf_count || true)
    if [ -n "$frs_dm0" ]; then
        sleep 1
        frs_dm1=$(fdh_dmabuf_count || true)
        if [ "$frs_dm0" != "$frs_dm1" ]; then
            log_warn "dma-buf count not steady at start ($frs_dm0 then $frs_dm1), per-iteration leak check disabled"
            frs_dm0=""
        fi
    fi
    log_info "stability: iterations=$FDH_ITERATIONS duration=${FDH_DURATION}s MemAvailable=${frs_mem0:-n/a} kB dma-bufs=${frs_dm0:-n/a}"
    frs_it=0; frs_failed=0
    printf 'iter\tstatus\tmem_avail_kb\tdmabufs\tleftover\telapsed_s\n' >"$FDH_RESULT_DIR/stability.tsv"
    while [ "$frs_it" -lt "$FDH_ITERATIONS" ]; do
        frs_it=$((frs_it + 1))
        frs_f0=$TEST_RESULT_FAIL_COUNT
        for frs_pair in $FDH_PAIRS; do
            for frs_g in $FDH_SELECTED; do
                fdh_one "${frs_pair%%:*}" "${frs_pair##*:}" "$frs_g" "-it$frs_it"
            done
        done
        frs_mem=$(fdh_memavail_kb); frs_dm=$(fdh_dmabuf_count || true); frs_left=$(fdh_leftover_clients)
        frs_el=$((($(get_monotonic_ms) - frs_start) / 1000))
        frs_st=ok
        [ "$TEST_RESULT_FAIL_COUNT" -gt "$frs_f0" ] && frs_st=fail
        if [ "$frs_left" -gt 0 ]; then
            frs_st=fail
            test_result_record FAIL "iteration $frs_it: $frs_left test-binary process(es) still alive after the iteration"
        fi
        if [ -n "$frs_dm0" ] && [ -n "$frs_dm" ] && [ "$frs_dm" != "$frs_dm0" ]; then
            frs_st=fail
            test_result_record FAIL "iteration $frs_it: exported dma-buf count $frs_dm differs from the baseline $frs_dm0 after every client exited (leak)"
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$frs_it" "$frs_st" "${frs_mem:-}" "${frs_dm:-}" "$frs_left" "$frs_el" >>"$FDH_RESULT_DIR/stability.tsv"
        printf '    [ITER %s/%s] %s MemAvailable=%s kB dma-bufs=%s leftover=%s elapsed=%ss\n' "$frs_it" "$FDH_ITERATIONS" "$frs_st" "${frs_mem:-n/a}" "${frs_dm:-n/a}" "$frs_left" "$frs_el"
        if [ "$frs_st" = fail ]; then
            frs_failed=$frs_it
            log_error "first failing iteration: $frs_it, stopping"
            break
        fi
        if [ "$FDH_DURATION" -gt 0 ] && [ "$frs_el" -ge "$FDH_DURATION" ]; then
            log_info "duration bound ${FDH_DURATION}s reached after $frs_it iteration(s)"
            break
        fi
    done
    frs_memN=$(fdh_memavail_kb)
    if [ -n "$frs_mem0" ] && [ -n "$frs_memN" ]; then
        frs_loss=$((frs_mem0 - frs_memN))
        printf '    [MEM] MemAvailable start=%s kB end=%s kB loss=%s kB (%s iteration(s))\n' "$frs_mem0" "$frs_memN" "$frs_loss" "$frs_it"
        if [ -n "$FDH_MEM_LIMIT_KB" ]; then
            if [ "$frs_loss" -gt "$FDH_MEM_LIMIT_KB" ]; then
                test_result_record FAIL "MemAvailable fell by $frs_loss kB over $frs_it iteration(s), above --mem-limit-kb $FDH_MEM_LIMIT_KB"
            else
                test_result_record PASS "MemAvailable change $frs_loss kB within --mem-limit-kb $FDH_MEM_LIMIT_KB"
            fi
        fi
    fi
    if [ "$frs_failed" -eq 0 ]; then
        log_info "stability: $frs_it iteration(s) completed, table $FDH_RESULT_DIR/stability.tsv"
    fi
}

# fdh_median FILE: median of the numbers one per line in FILE.
fdh_median() {
    sort -n "$1" | awk '{ v[NR] = $1 } END { if (NR == 0) exit 1; if (NR % 2) print v[(NR + 1) / 2]; else printf "%d\n", (v[NR / 2] + v[NR / 2 + 1]) / 2 }'
}

fdh_run_kpi() {
    fk_tsv="$FDH_RESULT_DIR/kpi.tsv"
    printf 'domain\tpd\tgroup\tsamples\tmedian_ms\tmin_ms\tmax_ms\n' >"$fk_tsv"
    log_info "KPI workload: wall time of one dmahandle group run (process start, DSP session, dma-buf allocation, test, exit); warmup=$FDH_WARMUP samples=$FDH_SAMPLES; build: FastRPC image under test"
    for fk_pair in $FDH_PAIRS; do
        fk_d=${fk_pair%%:*}; fk_p=${fk_pair##*:}
        for fk_g in $FDH_SELECTED; do
            fk_name="$(domain_to_name "$fk_d")/pd$fk_p/$fk_g"
            fk_vals="$FDH_RESULT_DIR/kpi-$(printf '%s' "$fk_name" | tr -c 'A-Za-z0-9_.-\n' '_').ms"
            : >"$fk_vals"
            fk_i=0; fk_bad=""
            fk_total=$((FDH_WARMUP + FDH_SAMPLES))
            fk_mark=$(kernel_log_mark 2>/dev/null || true)
            while [ "$fk_i" -lt "$fk_total" ]; do
                fk_i=$((fk_i + 1))
                fk_log="$FDH_RESULT_DIR/kpi-run-$fk_i.log"
                fdh_exec "$fk_d" "$fk_p" "$fk_g" "$fk_log"
                fdh_verdict "$fk_log" "$FDH_RC" "$fk_d"
                if [ "$FDH_STATUS" != PASS ]; then
                    fk_bad="run $fk_i is $FDH_STATUS: $FDH_REASON"
                    fdh_show_log "$fk_name" "$FDH_STATUS"
                    break
                fi
                if [ "$fk_i" -le "$FDH_WARMUP" ]; then
                    printf '    [WARMUP %s] %s %s ms\n' "$fk_i" "$fk_name" "$FDH_MS"
                else
                    printf '    [SAMPLE %s] %s %s ms\n' "$((fk_i - FDH_WARMUP))" "$fk_name" "$FDH_MS"
                    printf '%s\n' "$FDH_MS" >>"$fk_vals"
                fi
            done
            if [ -n "$fk_bad" ]; then
                if [ "$FDH_STATUS" = SKIP ]; then
                    test_result_record SKIP "$fk_name: measurement not possible, $fk_bad"
                else
                    test_result_record FAIL "$fk_name: invalid measurement, $fk_bad"
                fi
                continue
            fi
            fdh_kernel_check "$fk_d" "$fk_mark" "kpi-$fk_name" 0
            if [ "$FDH_KSTATUS" = FAIL ]; then
                test_result_record FAIL "$fk_name: $FDH_KREASON"
                continue
            fi
            fk_med=$(fdh_median "$fk_vals"); fk_min=$(sort -n "$fk_vals" | head -n 1); fk_max=$(sort -n "$fk_vals" | tail -n 1)
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(domain_to_name "$fk_d")" "$fk_p" "$fk_g" "$FDH_SAMPLES" "$fk_med" "$fk_min" "$fk_max" >>"$fk_tsv"
            if [ -n "$FDH_GOAL_MS" ] && [ "$fk_med" -gt "$FDH_GOAL_MS" ]; then
                test_result_record FAIL "$fk_name: median $fk_med ms (min $fk_min, max $fk_max, n=$FDH_SAMPLES) above goal $FDH_GOAL_MS ms"
            else
                test_result_record PASS "$fk_name: median $fk_med ms, min $fk_min ms, max $fk_max ms, n=$FDH_SAMPLES${FDH_GOAL_MS:+, goal $FDH_GOAL_MS ms met}"
            fi
        done
    done
    printf '    --- KPI results table (%s) ---\n' "$fk_tsv"
    sed 's/^/    | /' "$fk_tsv"
}

# fdh_run_suite: prepare, then drive the level in FDH_MODE.
# Needs TESTNAME, FDH_KEYWORDS, FDH_MODE and optionally FDH_EXPECT_ERRORS.
fdh_run_suite() {
    FDH_FAULT_RE='fastrpc|adsp|cdsp|gdsp|dma_buf|dma-buf|dmabuf'
    FDH_EXPECT_ERRORS="${FDH_EXPECT_ERRORS:-0}"
    fdh_prepare
    case "$FDH_MODE" in
        functional) fdh_run_functional ;;
        concurrency) fdh_run_concurrency ;;
        stability) fdh_run_stability ;;
        kpi) fdh_run_kpi ;;
        *) test_result_finish FAIL "internal error: unknown FDH_MODE '$FDH_MODE'" ;;
    esac
    if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
        test_result_finish FAIL
    fi
    if [ "$FDH_MODE" = concurrency ] && [ "${FDH_OVERLAP_PASS:-0}" -eq 0 ]; then
        test_result_finish SKIP "no round with overlapping clients passed, concurrency not proven, see the records above"
    fi
    if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ]; then
        test_result_finish SKIP "no group could be verified, see the SKIP records above"
    fi
    test_result_finish PASS
}
