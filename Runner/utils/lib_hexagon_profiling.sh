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

# No image ships the Hexagon SDK examples. The profiling example comes from
# the tree the user pushed to the target (SDK_DIR, --sdk-dir) or from the top
# directory of the CI-staged hexagon-sdk-examples.tar.gz (APP_DIR, --app-dir):
# <top>/profiling/profiling, libprofiling.so and libprofiling_skel.so (or
# hexagon_v<NN>/libprofiling_skel.so per Hexagon architecture). Nothing is
# downloaded here.
HEXPROF_PAYLOAD_FILE="hexagon-sdk-examples.tar.gz"

# hexprof_prepare
# Locate the payload (SKIP when absent, FAIL when the given one is unusable),
# prepare the FastRPC runtime, set DOMAINS and the per-domain skeleton map.
# Needs: SDK_DIR APP_DIR EXAMPLE_NAME SKEL_NAME RESULT_DIR TESTNAME, and
# lib_diag.sh sourced (fastrpc_capture_healthcheck).
# Sets EXAMPLE_BIN EXAMPLE_DIR DOMAINS HEXPROF_SKEL_MAP. Publishes SKIP or FAIL
# through test_result_finish.
hexprof_prepare() {
    fastrpc_payload_prepare "$EXAMPLE_NAME/$EXAMPLE_NAME" "" "" "$RESULT_DIR" "$SDK_DIR" "$APP_DIR"
    case $? in
        0) ;;
        1) test_result_finish SKIP "$TESTNAME: Hexagon SDK example $EXAMPLE_NAME not provided ($FASTRPC_PAYLOAD_REASON): push the example tree and pass --sdk-dir (YAML SDK_DIR), or stage $HEXPROF_PAYLOAD_FILE through APP_FALLBACK_DIR; no image ships the SDK examples" ;;
        2) test_result_finish FAIL "$TESTNAME: --sdk-dir: $FASTRPC_PAYLOAD_REASON (expected DIR/$EXAMPLE_NAME/$EXAMPLE_NAME)" ;;
        *) test_result_finish FAIL "$TESTNAME: Hexagon SDK example payload unusable: $FASTRPC_PAYLOAD_REASON" ;;
    esac
    EXAMPLE_BIN="$FASTRPC_APP_BIN"
    EXAMPLE_DIR="$FASTRPC_APP_DIR"
    log_info "[HEXPROF] binary=$EXAMPLE_BIN source=$FASTRPC_APP_SOURCE skel=$SKEL_NAME"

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

    hp_all="$(resolve_domains_to_test)"
    if [ -z "$hp_all" ]; then
        test_result_finish SKIP "$TESTNAME: no runnable FastRPC domain (remoteproc running and /dev/fastrpc-* endpoint required)"
    fi
    DOMAINS=""
    HEXPROF_SKEL_MAP=""
    hp_noskel=""
    for hp_d in $hp_all; do
        if ! fastrpc_select_skel_dir "$EXAMPLE_DIR" "$SKEL_NAME" "$hp_d" "$RESULT_DIR"; then
            [ -n "$CLI_DOMAIN_NAME" ] && test_result_finish FAIL "$TESTNAME: no usable DSP skeleton for requested domain $(domain_to_name "$hp_d"): $FASTRPC_SKEL_REASON"
            log_warn "[HEXPROF] domain=$(domain_to_name "$hp_d") not run: $FASTRPC_SKEL_REASON"
            hp_noskel="$hp_noskel; $(domain_to_name "$hp_d"): $FASTRPC_SKEL_REASON"
            continue
        fi
        log_info "[HEXPROF] domain=$(domain_to_name "$hp_d") skel_dir=$FASTRPC_SKEL_DIR skel_arch=$FASTRPC_SKEL_ARCH dsp_arch=${FASTRPC_DSP_ARCH:-unknown} arch_source=${FASTRPC_DSP_ARCH_SOURCE:-none}"
        DOMAINS="$DOMAINS $hp_d"
        HEXPROF_SKEL_MAP="$HEXPROF_SKEL_MAP $hp_d=$FASTRPC_SKEL_DIR"
    done
    if [ -z "$DOMAINS" ]; then
        test_result_finish FAIL "$TESTNAME: the provided payload has no DSP skeleton usable on any runnable domain$hp_noskel"
    fi
}

# hexprof_skel_dir DOMAIN: the skeleton directory hexprof_prepare selected.
hexprof_skel_dir() {
    for hsd_pair in $HEXPROF_SKEL_MAP; do
        if [ "${hsd_pair%%=*}" = "$1" ]; then
            printf '%s\n' "${hsd_pair#*=}"
            return 0
        fi
    done
    return 1
}

# hexprof_variant_flag VARIANT: print the example flag of a variant, empty for default.
hexprof_variant_flag() {
    case "$1" in
        uncached) printf '%s' --uncached ;;
        powerboost) printf '%s' --powerboost ;;
        ion_disable) printf '%s' --disable_ion ;;
        check_mem) printf '%s' --check_mem ;;
        *) printf '' ;;
    esac
}

# hexprof_run_one VARIANT DOMAIN PD
# Sets ROWS_FILE, MED_HLOS and RUN_REASON, appends to KPI_FILE.
# Returns: 0 ok, 1 FAIL (reason in RUN_REASON).
hexprof_run_one() {
    r_var="$1"; r_dom="$2"; r_pd="$3"
    r_tag="${r_var}_$(domain_to_name "$r_dom")_pd${r_pd}"
    r_log="$RESULT_DIR/run_${r_tag}.log"
    ROWS_FILE="$RESULT_DIR/rows_${r_tag}.txt"
    r_flag="$(hexprof_variant_flag "$r_var")"
    r_skel="$(hexprof_skel_dir "$r_dom")"
    log_info "[HEXPROF-RUN] tag=$r_tag cmd=$EXAMPLE_BIN -d $r_dom -U $r_pd ${r_flag} skel_dir=${r_skel:-none}"
    (
        fastrpc_payload_env "$EXAMPLE_DIR" "$r_skel"
        cd "$EXAMPLE_DIR" || exit 127
        # 10 ms polls end the wait as soon as the example exits;
        # a stopped run.sh also stops the client.
        # shellcheck disable=SC2034 # read by run_with_bounded_timeout
        BOUNDED_TIMEOUT_POLL_INTERVAL=0.01
        trap 'bounded_timeout_cancel >/dev/null 2>&1; exit 143' HUP INT TERM
        # shellcheck disable=SC2086
        run_with_bounded_timeout "$TIMEOUT" "$EXAMPLE_BIN" -d "$r_dom" -U "$r_pd" $r_flag
    ) >"$r_log" 2>&1
    r_rc=$?
    log_info "[HEXPROF-RUN] tag=$r_tag rc=$r_rc log=$r_log"
    sed -n '1,40p' "$r_log" | sed 's/^/[HEXPROF-OUT] /'
    if [ "$r_rc" -ne 0 ] && grep -qiE 'unrecogni[sz]ed option|unknown option|invalid option|illegal option|usage:' "$r_log"; then
        RUN_REASON="the provided example rejected '${r_flag:-no flag}': the payload's $EXAMPLE_NAME example must accept -d, -U and the variant flags (--uncached, --powerboost, --disable_ion, --check_mem), see $r_log"
        return 1
    fi
    if [ "$r_rc" -ne 0 ]; then
        RUN_REASON="example exited rc=$r_rc (124=timeout) for $r_tag, see $r_log"
        return 1
    fi
    if ! hexprof_rows "$r_log" >"$ROWS_FILE"; then
        RUN_REASON="the provided example printed no per-call timing rows in $r_log: the payload's $EXAMPLE_NAME example must print '<idx> <hlos_us> <dsp_us> <overhead_us>' rows"
        return 1
    fi
    if ! hexprof_rows_valid "$ROWS_FILE" >"$RESULT_DIR/invalid_${r_tag}.txt"; then
        RUN_REASON="invalid timing in $r_tag: $(head -n 3 "$RESULT_DIR/invalid_${r_tag}.txt" | tr '\n' ';')"
        return 1
    fi
    for r_col in 2 3 4; do
        case "$r_col" in
            2) r_m=hlos_roundtrip ;;
            3) r_m=dsp_time ;;
            *) r_m=overhead ;;
        esac
        r_s="$(hexprof_stat "$ROWS_FILE" "$r_col")"
        s_min=$(printf '%s\n' "$r_s" | cut -d ' ' -f 1)
        s_med=$(printf '%s\n' "$r_s" | cut -d ' ' -f 2)
        s_max=$(printf '%s\n' "$r_s" | cut -d ' ' -f 3)
        s_n=$(printf '%s\n' "$r_s" | cut -d ' ' -f 4)
        printf '%s\t%s\tpd%s\t%s\t%s\t%s\t%s\t%s\n' "$r_var" "$(domain_to_name "$r_dom")" "$r_pd" "$r_m" "$s_min" "$s_med" "$s_max" "$s_n" >>"$KPI_FILE"
        log_info "[KPI] variant=$r_var domain=$(domain_to_name "$r_dom") pd=$r_pd metric=$r_m min=$s_min median=$s_med max=$s_max unit=us calls=$s_n"
        if [ "$r_col" -eq 2 ]; then
            MED_HLOS="$s_med"
        fi
    done
    return 0
}

# hexprof_fastrpc_fd_owners NAME
# Print "pid:fds" for every process whose comm is NAME (cut to the kernel's
# 15 characters) and that holds open FastRPC device fds. A fastrpc daemon or
# another client cannot move the count, because only NAME is matched.
hexprof_fastrpc_fd_owners() {
    hffo_comm=$(printf '%s' "$(basename "$1")" | cut -c1-15)
    for hffo_d in /proc/[0-9]*; do
        [ "$(cat "$hffo_d/comm" 2>/dev/null)" = "$hffo_comm" ] || continue
        hffo_n=0
        for hffo_fd in "$hffo_d"/fd/*; do
            case "$(readlink "$hffo_fd" 2>/dev/null)" in
                */fastrpc*|*/adsprpc*) hffo_n=$((hffo_n + 1)) ;;
            esac
        done
        if [ "$hffo_n" -gt 0 ]; then
            echo "${hffo_d#/proc/}:$hffo_n"
        fi
    done
}

# hexprof_sunreclaim_kb
# Print the unreclaimable slab size in kB from /proc/meminfo (kernel-side
# growth, unlike the system-wide MemAvailable).
hexprof_sunreclaim_kb() {
    awk '/^SUnreclaim:/ {print $2}' /proc/meminfo
}
