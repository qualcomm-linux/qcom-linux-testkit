#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared helpers of the Hexagon SDK example suites (validation, concurrency,
# stability, KPI). Needs functestlib.sh and lib_fastrpc.sh sourced first.
#
# The SDK examples are prebuilt HLOS binaries with their DSP skeleton
# libraries. They are not part of the image: SDK_EXAMPLES_DIR (or an archive
# from SDK_EXAMPLES_URL) provides them, and every suite SKIPs naming the
# missing item until they are staged.

# SMMU is not in the module filter: a context fault of another master (GPU, display)
# must not fail a run; faults of the DSP SMMU context name fastrpc and are
# matched by the DSP-event grep of hsdk_klog_check.
HSDK_KERNEL_MODULES='fastrpc|adsprpc|cdsprpc|remoteproc|rproc|qcom_q6v5|glink|rpmsg'
HSDK_EXAMPLE_LIST="benchmark calculator_plus corner_detect image_dspq qhl qhl_hvx ubwcdma run_main_on_hexagon version"

# CLI_DOMAIN, DOMAIN_MODE and UNSIGNED_PD_FLAG are read by lib_fastrpc.sh.
# Defaults, identical to the YAML params.
HSDK_EXAMPLE="${EXAMPLE:-calculator_plus}"
HSDK_SDK_DIR="${SDK_EXAMPLES_DIR:-/opt/hexagon-sdk-examples}"
HSDK_SDK_URL="${SDK_EXAMPLES_URL:-}"
HSDK_ARGS="${EXAMPLE_ARGS:-}"
HSDK_SUCCESS_REGEX="${SUCCESS_REGEX:-}"
HSDK_TIMEOUT="${TIMEOUT:-120}"
HSDK_HC_TIMEOUT="${HEALTHCHECK_TIMEOUT:-15}"
HSDK_REPEAT="${REPEAT:-1}"
CLI_DOMAIN=""
CLI_DOMAIN_NAME="${DOMAIN_NAME:-}"
DOMAIN_MODE="all-supported"
PD_MODE="${PD_MODE:-both}"
UNSIGNED_PD_FLAG=0
export CLI_DOMAIN DOMAIN_MODE UNSIGNED_PD_FLAG

# hsdk_prescan_example ARGS...
# Pick the --example value early, so the result file can carry the example name
# even when a later option is invalid. Output: none. Sets HSDK_EXAMPLE.
hsdk_prescan_example() {
    hpe_next=0
    for hpe_arg in "$@"; do
        if [ "$hpe_next" -eq 1 ]; then
            HSDK_EXAMPLE="$hpe_arg"
            hpe_next=0
            continue
        fi
        [ "$hpe_arg" = "--example" ] && hpe_next=1
    done
    case "$HSDK_EXAMPLE" in
        ''|*[!A-Za-z0-9_]*) HSDK_EXAMPLE="invalid" ;;
    esac
}

# hsdk_parse_common ARGC OPTION VALUE
# Consume one shared option. Returns 0 when consumed (the caller shifts 2),
# 1 for an unknown option, 2 when the value is missing.
hsdk_parse_common() {
    hpc_argc="$1"
    hpc_opt="$2"
    hpc_val="${3:-}"
    case "$hpc_opt" in
        --example|--sdk-dir|--sdk-url|--args|--success-regex|--domain-name|--pd-mode|--repeat|--timeout|--healthcheck-timeout)
            [ "$hpc_argc" -ge 2 ] || return 2
            ;;
        *)
            return 1
            ;;
    esac
    case "$hpc_opt" in
        --example) HSDK_EXAMPLE="$hpc_val" ;;
        --sdk-dir) HSDK_SDK_DIR="$hpc_val" ;;
        --sdk-url) HSDK_SDK_URL="$hpc_val" ;;
        --args) HSDK_ARGS="$hpc_val" ;;
        --success-regex) HSDK_SUCCESS_REGEX="$hpc_val" ;;
        --domain-name) CLI_DOMAIN_NAME="$hpc_val" ;;
        --pd-mode) PD_MODE="$hpc_val" ;;
        --repeat) HSDK_REPEAT="$hpc_val" ;;
        --timeout) HSDK_TIMEOUT="$hpc_val" ;;
        --healthcheck-timeout) HSDK_HC_TIMEOUT="$hpc_val" ;;
    esac
    return 0
}

# hsdk_is_uint VALUE: true for a non-empty decimal number.
hsdk_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# hsdk_is_posint VALUE: true for a decimal number above zero.
hsdk_is_posint() {
    hsdk_is_uint "$1" || return 1
    [ "$1" -gt 0 ] 2>/dev/null
}

# hsdk_validate_common
# Check the shared numeric and enum options. Output: reason on stdout when
# invalid. Returns 0 when valid.
hsdk_validate_common() {
    hsdk_is_posint "$HSDK_REPEAT" || { echo "--repeat must be a positive integer, got '$HSDK_REPEAT'"; return 1; }
    hsdk_is_posint "$HSDK_TIMEOUT" || { echo "--timeout must be a positive integer, got '$HSDK_TIMEOUT'"; return 1; }
    hsdk_is_posint "$HSDK_HC_TIMEOUT" || { echo "--healthcheck-timeout must be a positive integer, got '$HSDK_HC_TIMEOUT'"; return 1; }
    case "$PD_MODE" in
        both|signed-only|unsigned-only) ;;
        *) echo "--pd-mode must be both, signed-only or unsigned-only, got '$PD_MODE'"; return 1 ;;
    esac
    hsdk_example_row "$HSDK_EXAMPLE" >/dev/null || {
        echo "unknown example '$HSDK_EXAMPLE', expected one of: $HSDK_EXAMPLE_LIST"
        return 1
    }
    return 0
}

# hsdk_example_row NAME
# Print "name#success-regex#metric-hint" for a known example. Returns 1 when unknown.
# The success regex is matched case-insensitively on the example output. The
# default is the word success(ful), so 'unsuccessful' does not match, and without
# a user regex the output must carry no 'unsuccess' word or non-zero fail/error counter either.
hsdk_example_row() {
    case "$1" in
        benchmark)           echo 'benchmark#(^|[^a-z])success(ful|fully)?([^a-z]|$)#cycles' ;;
        calculator_plus)     echo 'calculator_plus#(^|[^a-z])success(ful|fully)?([^a-z]|$)#' ;;
        corner_detect)       echo 'corner_detect#(^|[^a-z])success(ful|fully)?([^a-z]|$)#' ;;
        image_dspq)          echo 'image_dspq#(^|[^a-z])success(ful|fully)?([^a-z]|$)#' ;;
        qhl)                 echo 'qhl#(^|[^a-z])success(ful|fully)?([^a-z]|$)#' ;;
        qhl_hvx)             echo 'qhl_hvx#(^|[^a-z])success(ful|fully)?([^a-z]|$)#cycles' ;;
        ubwcdma)             echo 'ubwcdma#(^|[^a-z])success(ful|fully)?([^a-z]|$)#' ;;
        run_main_on_hexagon) echo 'run_main_on_hexagon#(^|[^a-z])success(ful|fully)?([^a-z]|$)#' ;;
        version)             echo 'version#version[^0-9a-z]*[0-9a-z]#' ;;
        *) return 1 ;;
    esac
}

# hsdk_success_regex: effective success regex (option wins over the table).
hsdk_success_regex() {
    if [ -n "$HSDK_SUCCESS_REGEX" ]; then
        printf '%s\n' "$HSDK_SUCCESS_REGEX"
        return 0
    fi
    hsdk_example_row "$HSDK_EXAMPLE" | awk -F'#' '{ print $2 }'
}

# hsdk_args_for DOMAIN PD
# Expand the argument template. Default: "-d @DOMAIN@ -U @PD@". Output: argument string.
hsdk_args_for() {
    haf_tpl="${HSDK_ARGS:-"-d @DOMAIN@ -U @PD@"}"
    printf '%s\n' "$haf_tpl" | sed -e "s/@DOMAIN@/$1/g" -e "s/@PD@/$2/g"
}

# hsdk_locate_payload
# Find the example binary and DSP skeleton directories below HSDK_SDK_DIR,
# fetching HSDK_SDK_URL with extract_tar_from_url first when the directory is
# absent. Sets HSDK_BIN, HSDK_BIN_DIR, HSDK_SKEL_DIRS (space separated) and
# HSDK_PAYLOAD_ERROR. Returns 0 when both exist, 1 otherwise.
hsdk_locate_payload() {
    HSDK_BIN=""
    HSDK_BIN_DIR=""
    HSDK_SKEL_DIRS=""
    HSDK_PAYLOAD_ERROR=""
    if [ ! -d "$HSDK_SDK_DIR" ] && [ -n "$HSDK_SDK_URL" ]; then
        log_info "Fetching Hexagon SDK examples from $HSDK_SDK_URL into $HSDK_SDK_DIR"
        mkdir -p "$HSDK_SDK_DIR" 2>/dev/null || true
        LOG_DIR="$HSDK_SDK_DIR" extract_tar_from_url "$HSDK_SDK_URL" || log_warn "SDK example archive fetch failed (rc=$?)"
    fi
    if [ ! -d "$HSDK_SDK_DIR" ]; then
        HSDK_PAYLOAD_ERROR="$HSDK_SDK_DIR not found; Hexagon SDK example payload not in image"
        return 1
    fi
    hl_bin=$(find "$HSDK_SDK_DIR" -maxdepth 4 -type f -name "$HSDK_EXAMPLE" -perm -u+x 2>/dev/null | head -n 1)
    if [ -z "$hl_bin" ]; then
        HSDK_PAYLOAD_ERROR="$HSDK_SDK_DIR/$HSDK_EXAMPLE not found (no executable named $HSDK_EXAMPLE); Hexagon SDK example payload not in image"
        return 1
    fi
    HSDK_BIN="$hl_bin"
    HSDK_BIN_DIR=$(dirname "$hl_bin")
    HSDK_SKEL_DIRS=$(find "$HSDK_SDK_DIR" -maxdepth 5 -type f -name "lib*${HSDK_EXAMPLE}*skel*.so*" 2>/dev/null |
        sed 's,/[^/]*$,,' | sort -u | tr '\n' ' ')
    if [ -z "$HSDK_SKEL_DIRS" ]; then
        HSDK_SKEL_DIRS=$(find "$HSDK_SDK_DIR" -maxdepth 5 -type f -name 'lib*skel*.so*' 2>/dev/null |
            sed 's,/[^/]*$,,' | sort -u | tr '\n' ' ')
    fi
    if [ -z "$HSDK_SKEL_DIRS" ]; then
        HSDK_PAYLOAD_ERROR="no lib*${HSDK_EXAMPLE}*skel*.so below $HSDK_SDK_DIR; DSP skeleton for $HSDK_EXAMPLE missing, Hexagon SDK example payload not in image"
        return 1
    fi
    return 0
}

# hsdk_export_skel_path
# Add the skeleton directories to the DSP library paths, as fastrpc_test does.
hsdk_export_skel_path() {
    hes_path=""
    for hes_dir in $HSDK_SKEL_DIRS; do
        hes_path=$(fastrpc_append_dsp_dir "$hes_path" "$hes_dir")
    done
    DSP_LIBRARY_PATH=$(fastrpc_merge_dsp_paths "$hes_path" "${DSP_LIBRARY_PATH:-}")
    ADSP_LIBRARY_PATH=$(fastrpc_merge_dsp_paths "$hes_path" "${ADSP_LIBRARY_PATH:-}")
    CDSP_LIBRARY_PATH=$(fastrpc_merge_dsp_paths "$hes_path" "${CDSP_LIBRARY_PATH:-}")
    SDSP_LIBRARY_PATH=$(fastrpc_merge_dsp_paths "$hes_path" "${SDSP_LIBRARY_PATH:-}")
    export DSP_LIBRARY_PATH ADSP_LIBRARY_PATH CDSP_LIBRARY_PATH SDSP_LIBRARY_PATH
    if [ -n "$HSDK_BIN_DIR" ]; then
        LD_LIBRARY_PATH="$HSDK_BIN_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        export LD_LIBRARY_PATH
    fi
    log_info "DSP_LIBRARY_PATH=$DSP_LIBRARY_PATH"
}

# hsdk_prepare LOG_ROOT
# Common prerequisites. Ends the test with SKIP or FAIL through
# test_result_finish; on return HSDK_RUNNABLE holds "domain" ids and
# HSDK_MATRIX holds "domain:pd" pairs. Needs TESTNAME.
hsdk_prepare() {
    hp_root="$1"
    if [ "$(id -u 2>/dev/null)" != "0" ]; then
        test_result_finish SKIP "$TESTNAME SKIP - root is required to run FastRPC clients"
    fi
    hp_bad=$(hsdk_validate_common) || test_result_finish FAIL "$TESTNAME FAIL - invalid option: $hp_bad"
    if ! check_dependencies find awk sed grep sort head; then
        test_result_finish SKIP "$TESTNAME SKIP - image lacks find, awk, sed, grep, sort or head"
    fi
    log_info "[HSDK-SELECT] example=$HSDK_EXAMPLE sdk_dir=$HSDK_SDK_DIR sdk_url=${HSDK_SDK_URL:-none} args_template='${HSDK_ARGS:-"-d @DOMAIN@ -U @PD@"}' success_regex='$(hsdk_success_regex)' repeat=$HSDK_REPEAT timeout=$HSDK_TIMEOUT domain_name=${CLI_DOMAIN_NAME:-auto} pd_mode=$PD_MODE"
    if ! hsdk_locate_payload; then
        test_result_finish SKIP "$TESTNAME SKIP - $HSDK_PAYLOAD_ERROR"
    fi
    log_info "[HSDK-PAYLOAD] binary=$HSDK_BIN skel_dirs=$HSDK_SKEL_DIRS"

    FASTRPC_HEALTHCHECK_TSV="$hp_root/fastrpc_healthcheck.tsv"
    export FASTRPC_HEALTHCHECK_TSV
    fastrpc_capture_healthcheck "$hp_root/fastrpc_healthcheck.log" "$HSDK_HC_TIMEOUT"
    hp_hc=$?
    case "$hp_hc" in
        0)
            if fastrpc_parse_healthcheck "$hp_root/fastrpc_healthcheck.log" "$FASTRPC_HEALTHCHECK_TSV"; then
                log_info "[HSDK-POLICY] capability_source=fastrpc-healthcheck"
                fastrpc_log_healthcheck_records
            else
                rm -f "$FASTRPC_HEALTHCHECK_TSV"
                test_result_finish FAIL "$TESTNAME FAIL - fastrpc-healthcheck produced malformed output: $FASTRPC_HEALTHCHECK_PARSE_ERROR"
            fi
            ;;
        2)
            rm -f "$FASTRPC_HEALTHCHECK_TSV"
            log_info "[HSDK-POLICY] fastrpc-healthcheck not installed, using remoteproc and /dev/fastrpc-* discovery"
            ;;
        *)
            rm -f "$FASTRPC_HEALTHCHECK_TSV"
            test_result_finish FAIL "$TESTNAME FAIL - fastrpc-healthcheck failed (rc=$hp_hc), see $hp_root/fastrpc_healthcheck.log"
            ;;
    esac

    fastrpc_discover_runtime_layout
    fastrpc_export_runtime_env
    hsdk_export_skel_path

    hp_explicit=0
    [ -n "$CLI_DOMAIN_NAME" ] && hp_explicit=1
    hp_domains=$(resolve_domains_to_test)
    if [ -z "$hp_domains" ]; then
        if [ "$hp_explicit" -eq 1 ]; then
            test_result_finish FAIL "$TESTNAME FAIL - requested domain '$CLI_DOMAIN_NAME' is unknown or not discovered"
        fi
        test_result_finish SKIP "$TESTNAME SKIP - no runnable FastRPC domain discovered (no running DSP remoteproc with a /dev/fastrpc-* endpoint)"
    fi
    HSDK_RUNNABLE=""
    HSDK_MATRIX=""
    for hp_d in $hp_domains; do
        hp_name=$(domain_to_name "$hp_d")
        if ! fastrpc_domain_ready "$hp_d"; then
            [ "$hp_explicit" -eq 1 ] && test_result_finish FAIL "$TESTNAME FAIL - requested domain $hp_name is not ready"
            log_info "[HSDK-DISCOVERY] domain=$hp_name eligible=no reason=not-ready"
            continue
        fi
        if ! fastrpc_domain_endpoint_available "$hp_d"; then
            [ "$hp_explicit" -eq 1 ] && test_result_finish FAIL "$TESTNAME FAIL - requested domain $hp_name has no /dev/fastrpc-* endpoint"
            log_info "[HSDK-DISCOVERY] domain=$hp_name eligible=no reason=endpoint-absent"
            continue
        fi
        hp_lib=$(fastrpc_domain_system_library_path "$hp_d" || true)
        if [ -z "$hp_lib" ]; then
            log_info "[HSDK-DISCOVERY] domain=$hp_name eligible=no reason=runtime-library-missing expected=$(fastrpc_domain_field "$hp_d" 7)"
            continue
        fi
        hp_pds=$(effective_pds_for_domain "$hp_d")
        if [ -z "$hp_pds" ]; then
            log_info "[HSDK-DISCOVERY] domain=$hp_name eligible=no reason=requested-pd-unsupported pd_mode=$PD_MODE"
            continue
        fi
        log_info "[HSDK-DISCOVERY] domain=$hp_name id=$hp_d eligible=yes pds=$hp_pds"
        HSDK_RUNNABLE=$(fastrpc_append_word_unique "$HSDK_RUNNABLE" "$hp_d")
        for hp_pd in $hp_pds; do
            HSDK_MATRIX="$HSDK_MATRIX $hp_d:$hp_pd"
        done
    done
    if [ -z "$HSDK_MATRIX" ]; then
        test_result_finish SKIP "$TESTNAME SKIP - no discovered domain has readiness, endpoint, runtime library and requested-PD support"
    fi
    log_info "[HSDK-MATRIX] domain:pd =$HSDK_MATRIX"
}

# hsdk_rproc_state DOMAIN: print the remoteproc state, "unknown" when none.
hsdk_rproc_state() {
    hrs_rec=$(fastrpc_remoteproc_domain_state "$1" 2>/dev/null | head -n 1)
    if [ -z "$hrs_rec" ]; then
        echo unknown
        return 0
    fi
    printf '%s\n' "${hrs_rec%%|*}"
}

# hsdk_exec TAG DOMAIN PD OUTDIR
# Run the example once under the bounded timeout, in its own directory.
# Writes OUTDIR/TAG.log (output) and OUTDIR/TAG.rc. Returns the example status.
hsdk_exec() {
    he_tag="$1"
    he_args=$(hsdk_args_for "$2" "$3")
    he_log="$4/$he_tag.log"
    {
        echo "# cmd: $HSDK_BIN $he_args"
        echo "# DSP_LIBRARY_PATH=${DSP_LIBRARY_PATH:-}"
    } >"$he_log"
    # shellcheck disable=SC2086 # the argument template is word-split on purpose
    ( cd "$HSDK_BIN_DIR" && run_with_managed_timeout "$HSDK_TIMEOUT" "$4" hsdk "$HSDK_BIN" $he_args ) >>"$he_log" 2>&1
    he_rc=$?
    echo "$he_rc" >"$4/$he_tag.rc"
    return "$he_rc"
}

# hsdk_judge TAG OUTDIR
# Decide one run from its rc and log. Output: empty on success, else the reason.
# Returns 0 on success.
hsdk_judge() {
    hj_rc=$(cat "$2/$1.rc" 2>/dev/null)
    [ -n "$hj_rc" ] || { echo "no exit status recorded"; return 1; }
    if [ "$hj_rc" = "124" ]; then
        echo "timed out after ${HSDK_TIMEOUT}s"
        return 1
    fi
    if [ "$hj_rc" != "0" ]; then
        echo "exit status $hj_rc, last output: $(tail -n 2 "$2/$1.log" 2>/dev/null | tr '\n' ' ' | cut -c1-200)"
        return 1
    fi
    hj_re=$(hsdk_success_regex)
    if ! grep -Eiq -- "$hj_re" "$2/$1.log"; then
        echo "exit 0 but no line matching /$hj_re/ in the output"
        return 1
    fi
    hj_neg='unsuccess|(fail|failed|failures?|errors?)[^a-z0-9]*(:|=)?[^a-z0-9]*[1-9]'
    if [ -z "$HSDK_SUCCESS_REGEX" ] && [ "$HSDK_EXAMPLE" != "version" ] &&
        grep -v '^# ' "$2/$1.log" | grep -Eiq -- "$hj_neg"; then
        echo "exit 0 and a success line, but the output also reports a failure: $(grep -v '^# ' "$2/$1.log" | grep -Eim 1 -- "$hj_neg" | cut -c1-200)"
        return 1
    fi
    return 0
}

# hsdk_version_line TAG OUTDIR: first output line matching the success regex.
hsdk_version_line() {
    grep -Ei -m 1 -- "$(hsdk_success_regex)" "$2/$1.log" 2>/dev/null | cut -c1-200
}

# hsdk_metric TAG OUTDIR
# Print "<value> <unit>" of the first cycles/time figure of the output, or nothing.
hsdk_metric() {
    awk '
        NR == 1 && /^# cmd/ { next }
        /^# / { next }
        {
            line = tolower($0)
            if (match(line, /[0-9]+(\.[0-9]+)?[ ]*(cycles|usecs|usec|us|ms|ns|sec)([^a-z]|$)/)) {
                s = substr(line, RSTART, RLENGTH)
                n = s; sub(/[ ]*[a-z].*$/, "", n)
                u = s; sub(/^[0-9.]+[ ]*/, "", u); sub(/[^a-z].*$/, "", u)
                print n, u; exit
            }
            if (match(line, /(cycles|time|duration)[^0-9\n]*[0-9]+(\.[0-9]+)?/)) {
                s = substr(line, RSTART, RLENGTH)
                u = s; sub(/[^a-z].*$/, "", u)
                n = s; sub(/^[^0-9]*/, "", n)
                print n, u; exit
            }
        }
    ' "$2/$1.log"
}

# hsdk_klog_begin: open a kernel log window. Sets HSDK_KMARK ("" when unavailable).
hsdk_klog_begin() {
    HSDK_KMARK=$(kernel_log_mark 2>/dev/null) || HSDK_KMARK=""
}

# hsdk_klog_check TAG OUTDIR
# Judge the kernel log written since hsdk_klog_begin: fault blocks attributed to
# FastRPC, remoteproc and SMMU, and DSP crash or recovery lines. Only crash and
# recovery lines and faults naming a fastrpc device count: a benign fastrpc error
# line (a probe meant to fail) and another master's SMMU fault do not. Output: the
# reason on stdout when a problem was found. Returns 0 when clean or unchecked
# (a warning is logged), 1 on a problem.
hsdk_klog_check() {
    hkc_win="$2/$1.kmsg"
    if [ -z "${HSDK_KMARK:-}" ] || ! kernel_log_since "$HSDK_KMARK" "$hkc_win"; then
        log_warn "[HSDK-KLOG] kernel log window for $1 unavailable (dmesg unreadable), kernel check skipped"
        return 0
    fi
    hkc_dir="$2/$1.kfaults"
    mkdir -p "$hkc_dir"
    hkc_bad=0
    hkc_why=""
    kernel_fault_report "$hkc_win" "$HSDK_KERNEL_MODULES" "$hkc_dir" "Hexagon SDK example $1" >&2
    hkc_rc=$?
    if [ "$hkc_rc" -eq 0 ]; then
        hkc_bad=1
        hkc_why="kernel fault block attributed to FastRPC/remoteproc/SMMU ($hkc_dir/kernel-faults.log)"
    fi
    if grep -Ei 'remoteproc.*(crash|fatal error|recovery)|(adsp|cdsp|gdsp|sdsp|slpi).*(crashed|fatal error)|(fastrpc|adsprpc|cdsprpc).*(context|translation) fault|(smmu|iommu).*(fastrpc|adsprpc|cdsprpc).*fault' "$hkc_win" >"$hkc_dir/dsp-events.log" 2>/dev/null; then
        hkc_bad=1
        hkc_why="$hkc_why; DSP crash/FastRPC/SMMU-fault line: $(head -n 1 "$hkc_dir/dsp-events.log" | cut -c1-200)"
        log_file_with_label_escaped DSP-EVENT "$hkc_dir/dsp-events.log" 20 >&2
    fi
    [ "$hkc_bad" -eq 1 ] && printf '%s\n' "$hkc_why"
    return "$hkc_bad"
}

# hsdk_median FILE: median of one number per line (sorted numerically).
hsdk_median() {
    sort -n "$1" | awk '{ v[NR] = $1 } END { if (NR == 0) exit 1; if (NR % 2) print v[(NR + 1) / 2]; else print (v[NR / 2] + v[NR / 2 + 1]) / 2 }'
}

# hsdk_daemon_pids: PIDs of the FastRPC DSP daemons (adsprpcd, cdsprpcd, ...), one per line.
hsdk_daemon_pids() {
    for hdp_f in /proc/[0-9]*/comm; do
        [ -r "$hdp_f" ] || continue
        hdp_c=$(cat "$hdp_f" 2>/dev/null)
        case "$hdp_c" in
            adsprpcd*|cdsprpcd*|gdsprpcd*|sdsprpcd*|audiopd*)
                hdp_p=${hdp_f#/proc/}
                echo "${hdp_p%%/*}"
                ;;
        esac
    done
}

# hsdk_daemon_usage: print "<npids> <fds> <threads>" summed over the FastRPC
# daemons (all zero when none runs).
hsdk_daemon_usage() {
    hdu_n=0
    hdu_fd=0
    hdu_th=0
    for hdu_p in $(hsdk_daemon_pids); do
        [ -d "/proc/$hdu_p/fd" ] || continue
        hdu_a=$(find "/proc/$hdu_p/fd/" -maxdepth 1 -type l 2>/dev/null | wc -l | tr -d ' ')
        hdu_t=$(awk '/^Threads:/ { print $2 }' "/proc/$hdu_p/status" 2>/dev/null)
        hdu_n=$((hdu_n + 1))
        hdu_fd=$((hdu_fd + hdu_a))
        hdu_th=$((hdu_th + ${hdu_t:-0}))
    done
    echo "$hdu_n $hdu_fd $hdu_th"
}
