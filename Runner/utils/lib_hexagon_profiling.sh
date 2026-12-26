#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# shellcheck disable=SC2034 # results are returned through globals

# Parsers for the Hexagon SDK profiling example report.
#
# Per-call row format (whitespace separated, times in microseconds):
#   [call|iter|#] <index> <hlos_roundtrip> <dsp_time> <overhead>
# Memory-check report: lines mentioning "leak", for example "no leaks
# detected" or "leaked bytes: 0" (clean) and "leaked bytes: 64" (leak).

# hexprof_rows FILE
# Print "index hlos dsp overhead" for every per-call row. Output: stdout.
# Returns: 0 when at least one row exists, 1 otherwise.
hexprof_rows() {
    awk '
        {
            sub(/^[ \t]*(call|iter|iteration|#)[ \t:#]*/, "")
        }
        $1 ~ /^[0-9]+[:,]?$/ && $2 ~ /^[0-9]+(\.[0-9]+)?$/ &&
        $3 ~ /^[0-9]+(\.[0-9]+)?$/ && $4 ~ /^[0-9]+(\.[0-9]+)?$/ {
            idx = $1; sub(/[:,]$/, "", idx)
            print idx, $2, $3, $4; n++
        }
        END { exit(n > 0 ? 0 : 1) }
    ' "$1"
}

# hexprof_rows_valid ROWS_FILE
# The HLOS round trip must be positive; DSP time and overhead must be non-negative
# (a coarse timer can report 0 for a fast call). Prints offending rows.
# Returns: 0 when all valid, 1 otherwise.
hexprof_rows_valid() {
    awk '
        $2 + 0 <= 0 || $3 + 0 < 0 || $4 + 0 < 0 { print "invalid: " $0; bad++ }
        END { exit(bad > 0 ? 1 : 0) }
    ' "$1"
}

# hexprof_stat ROWS_FILE COLUMN
# Print "min median max count" for column 2 (hlos), 3 (dsp) or 4 (overhead).
hexprof_stat() {
    awk -v c="$2" '{ print $c }' "$1" | sort -n | awk '
        { v[NR] = $1 }
        END {
            if (NR == 0) exit 1
            m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
            printf "%s %s %s %d\n", v[1], m, v[NR], NR
        }'
}

# hexprof_leak_check FILE
# Returns: 0 clean report, 1 leak reported, 2 no memory-check report.
hexprof_leak_check() {
    awk '
        {
            l = tolower($0)
            if (l !~ /leak/) next
            if (l ~ /no[ _-]*(memory[ _-]*)?leak/ || l ~ /leak[a-z_ ]*(bytes|blocks|count)?[ \t]*[:=][ \t]*0+([^0-9.]|$)/ ||
                l ~ /(^|[^0-9.])0+[ \t]+(bytes[ \t]+)?leak/ || l ~ /leak[a-z ]*:[ \t]*(none|pass|ok)/) { clean++; next }
            # a leak only on a non-zero count/size or an explicit detected/found message
            if (l ~ /leak[a-z_ ]*[:=][ \t]*[0-9]*[1-9]/ || l ~ /[1-9][0-9]*[ \t]+(bytes?[ \t]+|blocks?[ \t]+)?leak/ ||
                l ~ /leaks?[ \t]+(detected|found)/ || l ~ /leaked/) leak++
            # banners such as "leak check enabled" count as neither
        }
        END { if (leak > 0) exit 1; if (clean > 0) exit 0; exit 2 }
    ' "$1"
}

# hexprof_ratio_ok A B MODE TOL_PCT
# MODE le: A <= B * (1 + TOL/100); MODE ge: A >= B * (1 - TOL/100).
hexprof_ratio_ok() {
    awk -v a="$1" -v b="$2" -v m="$3" -v t="$4" 'BEGIN {
        if (m == "le") exit(a <= b * (1 + t / 100) ? 0 : 1)
        exit(a >= b * (1 - t / 100) ? 0 : 1)
    }'
}

# hexprof_prepare
# Locate payload (SKIP when absent), prepare FastRPC runtime, set DOMAINS.
# Needs: SDK_EXAMPLES_DIR SDK_EXAMPLES_URL EXAMPLE_NAME SKEL_NAME RESULT_DIR TESTNAME.
# Sets EXAMPLE_BIN SKEL_PATH DOMAINS. Publishes SKIP through test_result_finish.
hexprof_prepare() {
    # ---- payload (not in the image yet) ----
    if [ ! -x "$SDK_EXAMPLES_DIR/$EXAMPLE_NAME" ] && [ -n "$SDK_EXAMPLES_URL" ]; then
        log_info "[HEXPROF] fetching payload from $SDK_EXAMPLES_URL"
        LOG_DIR="$SDK_EXAMPLES_DIR"
        export LOG_DIR
        extract_tar_from_url "$SDK_EXAMPLES_URL" >"$RESULT_DIR/fetch.log" 2>&1 || log_warn "[HEXPROF] payload fetch failed, see $RESULT_DIR/fetch.log"
    fi
    EXAMPLE_BIN=""
    if [ -f "$SDK_EXAMPLES_DIR/$EXAMPLE_NAME" ] && [ -x "$SDK_EXAMPLES_DIR/$EXAMPLE_NAME" ]; then
        EXAMPLE_BIN="$SDK_EXAMPLES_DIR/$EXAMPLE_NAME"
    else
        EXAMPLE_BIN=$(find "$SDK_EXAMPLES_DIR" -type f -name "$EXAMPLE_NAME" -perm -u+x 2>/dev/null | head -n 1)
    fi
    if [ -z "$EXAMPLE_BIN" ]; then
        test_result_finish SKIP "$TESTNAME: $SDK_EXAMPLES_DIR/$EXAMPLE_NAME not found; Hexagon SDK example payload not in image"
    fi
    SKEL_PATH=$(find "$SDK_EXAMPLES_DIR" -type f -name "$SKEL_NAME" 2>/dev/null | head -n 1)
    if [ -z "$SKEL_PATH" ]; then
        test_result_finish SKIP "$TESTNAME: $SKEL_NAME missing under $SDK_EXAMPLES_DIR; Hexagon SDK example payload not in image"
    fi
    SKEL_DIR=$(dirname "$SKEL_PATH")
    log_info "[HEXPROF] binary=$EXAMPLE_BIN skel=$SKEL_PATH"

    # ---- FastRPC runtime and domains ----
    fastrpc_setup_runtime_layout
    FASTRPC_HEALTHCHECK_TSV="$RESULT_DIR/fastrpc_healthcheck.tsv"
    export FASTRPC_HEALTHCHECK_TSV
    fastrpc_capture_healthcheck "$RESULT_DIR/fastrpc_healthcheck.log" 15
    hc=$?
    if [ "$hc" -eq 0 ] && fastrpc_parse_healthcheck "$RESULT_DIR/fastrpc_healthcheck.log" "$FASTRPC_HEALTHCHECK_TSV"; then
        log_info "[HEXPROF] capability_source=fastrpc-healthcheck"
    else
        rm -f "$FASTRPC_HEALTHCHECK_TSV"
        log_info "[HEXPROF] capability_source=runtime-fallback healthcheck_status=$hc"
    fi
    DSP_LIBRARY_PATH="$(fastrpc_merge_dsp_paths "$SKEL_DIR" "${DSP_LIBRARY_PATH:-}")"
    export DSP_LIBRARY_PATH
    LD_LIBRARY_PATH="$SKEL_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export LD_LIBRARY_PATH
    log_info "[HEXPROF] DSP_LIBRARY_PATH=$DSP_LIBRARY_PATH"

    DOMAINS="$(resolve_domains_to_test)"
    if [ -z "$DOMAINS" ]; then
        test_result_finish SKIP "$TESTNAME: no runnable FastRPC domain (remoteproc running and /dev/fastrpc-* endpoint required)"
    fi
}

# hexprof_run_one VARIANT DOMAIN PD
# Sets ROWS_FILE MED_HLOS RUN_REASON, appends to KPI_FILE. Returns 0 or 1.
hexprof_variant_flag() {
    case "$1" in
        uncached) printf '%s' "$FLAG_UNCACHED" ;;
        powerboost) printf '%s' "$FLAG_POWERBOOST" ;;
        ion_disable) printf '%s' "$FLAG_ION_DISABLE" ;;
        check_mem) printf '%s' "$FLAG_CHECK_MEM" ;;
        *) printf '' ;;
    esac
}

# hexprof_run_one VARIANT DOMAIN PD -> sets ROWS_FILE, MED_HLOS; returns 0 ok, 1 FAIL (reason in RUN_REASON)
hexprof_run_one() {
    r_var="$1"; r_dom="$2"; r_pd="$3"
    r_tag="${r_var}_$(domain_to_name "$r_dom")_pd${r_pd}"
    r_log="$RESULT_DIR/run_${r_tag}.log"
    ROWS_FILE="$RESULT_DIR/rows_${r_tag}.txt"
    r_flag="$(hexprof_variant_flag "$r_var")"
    log_info "[HEXPROF-RUN] tag=$r_tag cmd=$EXAMPLE_BIN -d $r_dom -U $r_pd ${r_flag}"
    # shellcheck disable=SC2086
    diag_run_with_timeout "$TIMEOUT" "$EXAMPLE_BIN" -d "$r_dom" -U "$r_pd" $r_flag >"$r_log" 2>&1
    r_rc=$?
    log_info "[HEXPROF-RUN] tag=$r_tag rc=$r_rc log=$r_log"
    sed -n '1,40p' "$r_log" | while IFS= read -r l; do printf '[HEXPROF-OUT] %s\n' "$l"; done
    RUN_SKIP=0
    if [ "$r_rc" -ne 0 ] && grep -qiE 'unrecogni[sz]ed option|unknown option|invalid option|illegal option|usage:' "$r_log"; then
        RUN_SKIP=1
        RUN_REASON="example does not accept the configured flag '${r_flag:-none}' (override FLAG_*), see $r_log"
        return 1
    fi
    if [ "$r_rc" -ne 0 ]; then
        RUN_REASON="example exited rc=$r_rc (124=timeout) for $r_tag, see $r_log"
        return 1
    fi
    if ! hexprof_rows "$r_log" >"$ROWS_FILE"; then
        RUN_SKIP=1
        RUN_REASON="report format of the example not recognised: no per-call timing rows in $r_log (expected '<idx> <hlos_us> <dsp_us> <overhead_us>')"
        return 1
    fi
    if ! hexprof_rows_valid "$ROWS_FILE" >"$RESULT_DIR/invalid_${r_tag}.txt"; then
        RUN_REASON="invalid timing in $r_tag: $(head -n 3 "$RESULT_DIR/invalid_${r_tag}.txt" | tr '\n' ';')"
        return 1
    fi
    for r_col in 2 3 4; do
        case "$r_col" in 2) r_m=hlos_roundtrip ;; 3) r_m=dsp_time ;; *) r_m=overhead ;; esac
        r_s="$(hexprof_stat "$ROWS_FILE" "$r_col")"
        IFS=' ' read -r s_min s_med s_max s_n <<STAT
$r_s
STAT
        printf '%s\t%s\tpd%s\t%s\t%s\t%s\t%s\t%s\n' "$r_var" "$(domain_to_name "$r_dom")" "$r_pd" "$r_m" "$s_min" "$s_med" "$s_max" "$s_n" >>"$KPI_FILE"
        log_info "[KPI] variant=$r_var domain=$(domain_to_name "$r_dom") pd=$r_pd metric=$r_m min=$s_min median=$s_med max=$s_max unit=us calls=$s_n"
        if [ "$r_col" -eq 2 ]; then
            MED_HLOS="$s_med"
        fi
    done
    return 0
}

# hexprof_record_failure MESSAGE
# SKIP when the last run failed only because the example's CLI or report format
# is not the one the helper assumes (RUN_SKIP=1), FAIL otherwise.
hexprof_record_failure() {
    if [ "${RUN_SKIP:-0}" -eq 1 ]; then
        test_result_record SKIP "$1"
    else
        test_result_record FAIL "$1"
    fi
}
