#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared helpers of the Hexagon SDK example suites (validation, concurrency,
# stability, KPI). Needs functestlib.sh, lib_diag.sh (fastrpc_capture_healthcheck)
# and lib_fastrpc.sh sourced first.
#
# The SDK examples are prebuilt HLOS binaries with their stub and DSP skeleton
# libraries, laid out as <top>/<example>/<example>, <top>/<example>/lib<example>.so
# and <top>/<example>/lib<example>_skel.so (or one
# <top>/<example>/hexagon_v<NN>/lib<example>_skel.so per Hexagon architecture).
# No image ships them: the user pushes the tree to the target (--sdk-dir), or
# the CI controller stages the hosted hexagon-sdk-examples.tar.gz and passes
# its top directory (APP_FALLBACK_DIR, --app-dir). Nothing is downloaded here.

HSDK_EXAMPLE_LIST="benchmark calculator_plus corner_detect image_dspq qhl qhl_hvx ubwcdma run_main_on_hexagon version"

# CLI_DOMAIN, DOMAIN_MODE and UNSIGNED_PD_FLAG are read by lib_fastrpc.sh.
# Defaults, identical to the YAML params; the CLI overrides them.
HSDK_EXAMPLE="calculator_plus"
HSDK_SDK_DIR=""
HSDK_APP_DIR=""
HSDK_ARGS=""
HSDK_SUCCESS_REGEX=""
HSDK_TIMEOUT=120
HSDK_HC_TIMEOUT=15
HSDK_REPEAT=1
HSDK_PAYLOAD_FILE="hexagon-sdk-examples.tar.gz"
CLI_DOMAIN=""
CLI_DOMAIN_NAME=""
DOMAIN_MODE="all-supported"
PD_MODE="both"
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
        --example|--sdk-dir|--app-dir|--args|--success-regex|--domain-name|--pd-mode|--repeat|--timeout|--healthcheck-timeout)
            [ "$hpc_argc" -ge 2 ] || return 2
            ;;
        *)
            return 1
            ;;
    esac
    case "$hpc_opt" in
        --example) HSDK_EXAMPLE="$hpc_val" ;;
        --sdk-dir) HSDK_SDK_DIR="$hpc_val" ;;
        --app-dir) HSDK_APP_DIR="$hpc_val" ;;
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

# hsdk_is_posint VALUE: true for a decimal number above zero without a leading
# zero (run_with_bounded_timeout refuses one).
hsdk_is_posint() {
    hsdk_is_uint "$1" || return 1
    case "$1" in
        0*) return 1 ;;
    esac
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

# hsdk_usage_payload: the payload options shared by every runner usage text.
hsdk_usage_payload() {
    cat <<EOF
  --sdk-dir <dir>         Hexagon SDK example tree pushed to the target: <dir>/<example>/<example>
                          with lib<example>.so and lib<example>_skel.so (or hexagon_v<NN>/lib<example>_skel.so)
  --app-dir <dir>         Top directory of the CI-staged $HSDK_PAYLOAD_FILE (APP_FALLBACK_DIR),
                          used without --sdk-dir
EOF
}

# hsdk_locate_app LOG_ROOT
# Resolve the example binary from --sdk-dir, else --app-dir, through
# fastrpc_payload_prepare. Ends the test with SKIP when no payload is provided
# and FAIL when the given one is unusable. Sets HSDK_BIN and HSDK_BIN_DIR.
hsdk_locate_app() {
    fastrpc_payload_prepare "$HSDK_EXAMPLE/$HSDK_EXAMPLE" "" "" "$1" "$HSDK_SDK_DIR" "$HSDK_APP_DIR"
    case $? in
        0) ;;
        1) test_result_finish SKIP "$TESTNAME SKIP - Hexagon SDK example $HSDK_EXAMPLE not provided ($FASTRPC_PAYLOAD_REASON): push the example tree and pass --sdk-dir (YAML SDK_DIR), or stage $HSDK_PAYLOAD_FILE through APP_FALLBACK_DIR; no image ships the SDK examples" ;;
        2) test_result_finish FAIL "$TESTNAME FAIL - --sdk-dir: $FASTRPC_PAYLOAD_REASON (expected <dir>/$HSDK_EXAMPLE/$HSDK_EXAMPLE)" ;;
        *) test_result_finish FAIL "$TESTNAME FAIL - Hexagon SDK example payload unusable: $FASTRPC_PAYLOAD_REASON" ;;
    esac
    HSDK_BIN="$FASTRPC_APP_BIN"
    HSDK_BIN_DIR="$FASTRPC_APP_DIR"
    log_info "[HSDK-PAYLOAD] binary=$HSDK_BIN source=$FASTRPC_APP_SOURCE"
}

# hsdk_skel_dir DOMAIN: the skeleton directory selected for DOMAIN by hsdk_prepare.
hsdk_skel_dir() {
    for hsd_pair in $HSDK_SKEL_MAP; do
        if [ "${hsd_pair%%=*}" = "$1" ]; then
            printf '%s\n' "${hsd_pair#*=}"
            return 0
        fi
    done
    return 1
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
    log_info "[HSDK-SELECT] example=$HSDK_EXAMPLE sdk_dir=${HSDK_SDK_DIR:-none} app_dir=${HSDK_APP_DIR:-none} args_template='${HSDK_ARGS:-"-d @DOMAIN@ -U @PD@"}' success_regex='$(hsdk_success_regex)' repeat=$HSDK_REPEAT timeout=$HSDK_TIMEOUT domain_name=${CLI_DOMAIN_NAME:-auto} pd_mode=$PD_MODE"
    hsdk_locate_app "$hp_root"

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
    HSDK_SKEL_MAP=""
    hp_noskel=""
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
        if ! fastrpc_select_skel_dir "$HSDK_BIN_DIR" "lib${HSDK_EXAMPLE}_skel.so" "$hp_d" "$hp_root"; then
            [ "$hp_explicit" -eq 1 ] && test_result_finish FAIL "$TESTNAME FAIL - no usable DSP skeleton for requested domain $hp_name: $FASTRPC_SKEL_REASON"
            log_info "[HSDK-DISCOVERY] domain=$hp_name eligible=no reason=skeleton-unavailable detail='$FASTRPC_SKEL_REASON'"
            hp_noskel="$hp_noskel; $hp_name: $FASTRPC_SKEL_REASON"
            continue
        fi
        log_info "[HSDK-DISCOVERY] domain=$hp_name id=$hp_d eligible=yes pds=$hp_pds skel_dir=$FASTRPC_SKEL_DIR skel_arch=$FASTRPC_SKEL_ARCH dsp_arch=${FASTRPC_DSP_ARCH:-unknown} arch_source=${FASTRPC_DSP_ARCH_SOURCE:-none}"
        HSDK_SKEL_MAP="$HSDK_SKEL_MAP $hp_d=$FASTRPC_SKEL_DIR"
        HSDK_RUNNABLE=$(fastrpc_append_word_unique "$HSDK_RUNNABLE" "$hp_d")
        for hp_pd in $hp_pds; do
            HSDK_MATRIX="$HSDK_MATRIX $hp_d:$hp_pd"
        done
    done
    if [ -z "$HSDK_MATRIX" ] && [ -n "$hp_noskel" ]; then
        test_result_finish FAIL "$TESTNAME FAIL - the provided payload has no DSP skeleton usable on any runnable domain${hp_noskel}"
    fi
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
    printf '%s\n' "$hrs_rec" | cut -d '|' -f 1
}

# hsdk_exec TAG DOMAIN PD OUTDIR
# Run the example once under the bounded timeout, in its own directory.
# Writes OUTDIR/TAG.log (output) and OUTDIR/TAG.rc. Returns the example status.
hsdk_exec() {
    he_tag="$1"
    he_args=$(hsdk_args_for "$2" "$3")
    he_log="$4/$he_tag.log"
    he_skel=$(hsdk_skel_dir "$2") || he_skel=""
    # shellcheck disable=SC2086 # the argument template is word-split on purpose
    (
        fastrpc_payload_env "$HSDK_BIN_DIR" "$he_skel"
        echo "# cmd: $HSDK_BIN $he_args"
        echo "# DSP_LIBRARY_PATH=${DSP_LIBRARY_PATH:-}"
        echo "# LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-}"
        cd "$HSDK_BIN_DIR" || exit 127
        # 10 ms polls keep the timeout wrapper out of the measured wall time;
        # a stopped run.sh also stops the client.
        # shellcheck disable=SC2034 # read by run_with_bounded_timeout
        BOUNDED_TIMEOUT_POLL_INTERVAL=0.01
        trap 'bounded_timeout_cancel >/dev/null 2>&1; exit 143' HUP INT TERM
        run_with_bounded_timeout "$HSDK_TIMEOUT" "$HSDK_BIN" $he_args
    ) >"$he_log" 2>&1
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
    # The "# " header lines carry the command and paths, never example output.
    if ! grep -v '^# ' "$2/$1.log" | grep -Eiq -- "$hj_re"; then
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
    grep -v '^# ' "$2/$1.log" 2>/dev/null | grep -Ei -m 1 -- "$(hsdk_success_regex)" | cut -c1-200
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

# hsdk_median FILE: median of one number per line (sorted numerically).
hsdk_median() {
    sort -n "$1" | awk '{ v[NR] = $1 } END { if (NR == 0) exit 1; if (NR % 2) print v[(NR + 1) / 2]; else print (v[NR / 2] + v[NR / 2 + 1]) / 2 }'
}
