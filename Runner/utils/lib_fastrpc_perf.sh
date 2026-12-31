#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# FastRPC performance and latency engine shared by the FastRPC_Perf_Latency_*
# suites. A suite sets FPP_MODE (functional, kpi or stability), the result
# directory and calls fpp_cli then fpp_execute. Requires functestlib.sh,
# and lib_fastrpc.sh to be sourced first.
#
# The payload is invoked once per domain, protection domain and test group as:
# $FASTRPC_TEST_BIN $FPP_ARGS, where FPP_ARGS may use the tokens {DOMAIN}
# (numeric id), {PD} (0 signed, 1 unsigned), {GROUP}.
# Default payload: the stock fastrpc_test of the overlay image (also used by
# lib_fastrpc.sh and FastRPC_Runtime_Validation), run as
# "fastrpc_test -d DOMAIN -t linux -U PD", which prints
# "All tests completed successfully" on success. Its KPI is the end-to-end wall
# clock of each transaction (process start, PD setup, calls; not per-call latency), measured here from /proc/uptime (10 ms ticks).
# A richer payload (FASTRPC_TEST_BIN/FASTRPC_TEST_URL) may report each test as
# "[PASS] name", "[FAIL] name" or "[SKIP] name" and each measurement as
# "metric: value unit" (us, ns, ms, s, MB/s, GB/s, KB/s, calls/s, ops/s).

# shellcheck disable=SC2034 # read by the suite run.sh files
FPP_DEFAULT_GROUPS="linux"
# shellcheck disable=SC2034
FPP_DEFAULT_ARGS="-d {DOMAIN} -t {GROUP} -U {PD}"
# shellcheck disable=SC2034
FPP_DEFAULT_BIN="/usr/bin/fastrpc_test"
FPP_FAULT_MODULES='fastrpc|adsprpc|cdsprpc|remoteproc|q6v5|smmu|glink|rpmsg'
FPP_CRASH_ERE='(remoteproc[0-9]*|rproc)[^[:alnum:]].*(crash|fatal error|recovery|recovering)|fatal error received|crash detected'

# fpp_valid_word WORD
# Accept only a safe token (letters, digits, underscore, dash, dot). Returns 0 or 1.
fpp_valid_word() {
    case "$1" in
        ''|*[!A-Za-z0-9_.-]*) return 1 ;;
    esac
    return 0
}

# fpp_is_uint VALUE
# Returns 0 when VALUE is a non-empty decimal integer.
fpp_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# fpp_substitute_args TEMPLATE DOMAIN PD GROUP
# Replace {DOMAIN}, {PD} and {GROUP} in the argument template. Output on stdout.
fpp_substitute_args() {
    printf '%s\n' "$1" | sed -e "s/{DOMAIN}/$2/g" -e "s/{PD}/$3/g" -e "s/{GROUP}/$4/g"
}

# fpp_parse_tests LOG
# Print "pass fail skip" counts of the [PASS]/[FAIL]/[SKIP] lines of LOG.
fpp_parse_tests() {
    awk '
        /^[[:space:]]*\[PASS\]/ { p++ }
        /^[[:space:]]*\[FAIL\]/ { f++ }
        /^[[:space:]]*\[SKIP\]/ { s++ }
        END { printf "%d %d %d\n", p, f, s }
    ' "$1"
}

# fpp_extract_kpi LOG
# Print one "metric|value|unit" row per "name: number unit" measurement line.
fpp_extract_kpi() {
    sed -n -E 's/^[[:space:]]*(KPI[[:space:]]*:?[[:space:]]*)?([A-Za-z_][A-Za-z0-9_. \/-]*[A-Za-z0-9_])[[:space:]]*[:=][[:space:]]*([0-9]+(\.[0-9]+)?)[[:space:]]*(us|usec|ns|ms|sec|s|MB\/s|GB\/s|KB\/s|calls\/s|ops\/s)([^A-Za-z0-9\/].*)?$/\2|\3|\5/p' "$1" |
        awk -F '|' '{ gsub(/[[:space:]]+/, "_", $1); print $1 "|" $2 "|" $3 }'
}

# fpp_stats VALUES_FILE
# Print "n min median max" for the numbers, one per line, in VALUES_FILE.
fpp_stats() {
    sort -n "$1" | awk '
        { v[NR] = $1 }
        END {
            if (NR == 0) { print "0 0 0 0"; exit }
            m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
            printf "%d %s %s %s\n", NR, v[1], m, v[NR]
        }
    '
}

# fpp_goal_lookup GOAL_FILE DOMAIN GROUP METRIC
# Print "op value unit" of the first goal row matching the cell. Rows are
# "domain group metric unit op value" with * wildcards and # comments, op is
# max or min. Returns 0 when a row matched, 1 otherwise.
fpp_goal_lookup() {
    fgl_file="$1"
    [ -r "$fgl_file" ] || return 1
    while read -r gd gg gm gu go gv _rest; do
        case "$gd" in
            ''|'#'*) continue ;;
        esac
        [ "$gd" = "*" ] || [ "$gd" = "$2" ] || continue
        [ "$gg" = "*" ] || [ "$gg" = "$3" ] || continue
        [ "$gm" = "*" ] || [ "$gm" = "$4" ] || continue
        printf '%s %s %s\n' "$go" "$gv" "$gu"
        return 0
    done <"$fgl_file"
    return 1
}

# fpp_goal_met OP GOAL VALUE
# Returns 0 when VALUE satisfies the goal (max: VALUE <= GOAL, min: VALUE >= GOAL).
fpp_goal_met() {
    awk -v op="$1" -v g="$2" -v v="$3" 'BEGIN {
        if (op == "max") exit !(v + 0 <= g + 0)
        if (op == "min") exit !(v + 0 >= g + 0)
        exit 2
    }'
}

# fpp_endpoint_for DOMAIN
# Print the /dev/fastrpc-* path of a numeric domain.
fpp_endpoint_for() {
    printf '%s/fastrpc-%s\n' "${FPP_DEV_DIR:-/dev}" "$(fastrpc_domain_field "$1" 3)"
}

# fpp_select_domains SPEC
# Print the numeric domain ids selected by SPEC: "auto" (ADSP, CDSP, CDSP1,
# GDSP0 with a registered endpoint) or a list of names or ids separated by
# commas or spaces. Returns 1 on an unknown name.
fpp_select_domains() {
    fsd_spec="$1"
    fsd_out=""
    if [ "$fsd_spec" = "auto" ]; then
        for fsd_id in 0 3 4 5; do
            [ -e "$(fpp_endpoint_for "$fsd_id")" ] || continue
            fsd_out="$fsd_out $fsd_id"
        done
        printf '%s\n' "$fsd_out" | sed 's/^ //'
        return 0
    fi
    for fsd_tok in $(printf '%s' "$fsd_spec" | tr ',' ' '); do
        if fpp_is_uint "$fsd_tok" && [ -n "$(fastrpc_domain_field "$fsd_tok" 2)" ]; then
            fsd_id="$fsd_tok"
        else
            fsd_id="$(name_to_domain "$fsd_tok")"
        fi
        [ -n "$fsd_id" ] || return 1
        fsd_out="$fsd_out $fsd_id"
    done
    printf '%s\n' "$fsd_out" | sed 's/^ //'
}

# fpp_domain_not_ready DOMAIN
# Print why DOMAIN cannot run (missing or inaccessible endpoint, remoteproc not
# running) and return 0, or return 1 silently when it is runnable.
fpp_domain_not_ready() {
    fdn_ep="$(fpp_endpoint_for "$1")"
    if [ ! -e "$fdn_ep" ]; then
        printf 'endpoint %s is not registered\n' "$fdn_ep"
        return 0
    fi
    # FPP_DEV_DIR relocates the endpoints for the host test, regular files stand in there.
    if { [ -z "${FPP_DEV_DIR:-}" ] && [ ! -c "$fdn_ep" ]; } || [ ! -r "$fdn_ep" ] || [ ! -w "$fdn_ep" ]; then
        printf 'endpoint %s is not an accessible character device\n' "$fdn_ep"
        return 0
    fi
    fdn_rec="$(fastrpc_remoteproc_domain_state "$1")" || fdn_rec=""
    if [ -n "$fdn_rec" ]; then
        fdn_state="${fdn_rec%%|*}"
        if [ "$fdn_state" != "running" ]; then
            printf 'remoteproc for %s is %s, not running (%s)\n' "$(domain_to_name "$1")" "$fdn_state" "$fdn_rec"
            return 0
        fi
    fi
    return 1
}

# fpp_rproc_state DOMAIN
# Print the remoteproc state of DOMAIN, or "unknown" when none is visible.
fpp_rproc_state() {
    frs_rec="$(fastrpc_remoteproc_domain_state "$1")" || frs_rec=""
    if [ -z "$frs_rec" ]; then
        printf 'unknown\n'
        return 0
    fi
    printf '%s\n' "${frs_rec%%|*}"
}

# fpp_print_packages
# Print the installed fastrpc* packages, when a package database is queryable.
fpp_print_packages() {
    if command -v dpkg-query >/dev/null 2>&1; then
        dpkg-query -W 'fastrpc*' 2>/dev/null | sed 's/^/[FASTRPC-PKG] /'
    elif command -v rpm >/dev/null 2>&1; then
        rpm -qa 'fastrpc*' 2>/dev/null | sed 's/^/[FASTRPC-PKG] /'
    fi
    return 0
}

# fpp_recover_payload
# The default test binary is missing: install the mapped "fastrpc" package set
# (lib_pkg_provider.sh, Runner/config/pkg_command_map.conf) on a distro whose
# image does not ship it, as CDSP/fastrpc_test does. Sets FPP_MISSING and
# returns 0 when the binary is now usable, 1 when the recovery failed, 2 when
# no recovery applies (image-managed OS such as Yocto, or no mapping).
fpp_recover_payload() {
    if ! command -v pkg_ensure_host_distro_package_set_present >/dev/null 2>&1 &&
       [ -n "${TOOLS:-}" ] && [ -f "$TOOLS/lib_pkg_provider.sh" ]; then
        # shellcheck disable=SC1091
        . "$TOOLS/lib_pkg_provider.sh"
    fi
    if ! command -v pkg_ensure_host_distro_package_set_present >/dev/null 2>&1; then
        FPP_MISSING="FASTRPC_TEST_BIN $FASTRPC_TEST_BIN not found or not executable, and the package provider library is unavailable"
        return 2
    fi
    log_info "FASTRPC_TEST_BIN $FASTRPC_TEST_BIN is unavailable, attempting the mapped fastrpc package set recovery"
    pkg_ensure_host_distro_package_set_present fastrpc
    frp_rc=$?
    fpp_print_packages
    case "$frp_rc" in
        0)
            if [ -f "$FASTRPC_TEST_BIN" ] && [ -x "$FASTRPC_TEST_BIN" ]; then
                log_info "FastRPC package set recovered, using $FASTRPC_TEST_BIN"
                FPP_MISSING=""
                return 0
            fi
            FPP_MISSING="the fastrpc package set was installed but $FASTRPC_TEST_BIN is still unavailable"
            return 1
            ;;
        2)
            FPP_MISSING="FASTRPC_TEST_BIN $FASTRPC_TEST_BIN not found or not executable, and no package recovery applies to this OS (image-managed or unmapped): the image packaging must ship fastrpc_test"
            return 2
            ;;
    esac
    FPP_MISSING="failed to recover the mapped fastrpc package set (fastrpc-support fastrpc-tests) for $FASTRPC_TEST_BIN"
    return 1
}

# fpp_resolve_payload
# Locate the test binary and skeleton directory. Sets FPP_BIN and FPP_BIN_DIR.
# A missing default binary is recovered through fpp_recover_payload.
# Returns 0 when usable, 1 when a recovery failed, 2 with FPP_MISSING naming
# the missing item.
fpp_resolve_payload() {
    FPP_MISSING=""
    if [ -n "${FASTRPC_TEST_URL:-}" ] && [ ! -x "${FASTRPC_TEST_BIN:-}" ]; then
        log_info "Fetching payload from FASTRPC_TEST_URL=$FASTRPC_TEST_URL"
        extract_tar_from_url "$FASTRPC_TEST_URL" || log_warn "FASTRPC_TEST_URL payload could not be fetched or extracted"
        fpp_found="$(find "${LOG_DIR:-.}" -type f -name "$(basename "${FASTRPC_TEST_BIN:-fastrpc_test}")" 2>/dev/null | head -n 1)"
        if [ -n "$fpp_found" ]; then
            FASTRPC_TEST_BIN="$fpp_found"
            chmod +x "$FASTRPC_TEST_BIN" 2>/dev/null || true
        fi
    fi
    if [ ! -f "${FASTRPC_TEST_BIN:-}" ] || [ ! -x "$FASTRPC_TEST_BIN" ]; then
        FPP_MISSING="FASTRPC_TEST_BIN ${FASTRPC_TEST_BIN:-<unset>} not found or not executable"
        if [ "${FASTRPC_TEST_BIN:-}" != "$FPP_DEFAULT_BIN" ] || [ -n "${FASTRPC_TEST_URL:-}" ]; then
            return 2
        fi
        fpp_recover_payload || return $?
    fi
    FPP_BIN="$FASTRPC_TEST_BIN"
    FPP_BIN_DIR="$(dirname "$FPP_BIN")"
    if [ -n "${FASTRPC_TEST_SKEL_DIR:-}" ]; then
        if [ ! -d "$FASTRPC_TEST_SKEL_DIR" ] ||
           [ -z "$(find "$FASTRPC_TEST_SKEL_DIR" -name '*.so' 2>/dev/null | head -n 1)" ]; then
            FPP_MISSING="test skel directory $FASTRPC_TEST_SKEL_DIR holds no DSP skeleton (*.so)"
            return 2
        fi
    fi
    return 0
}

# fpp_skel_path DOMAIN
# Print the DSP_LIBRARY_PATH for DOMAIN: its own subdirectory of the skeleton
# directory when present, else the directory itself. Prints nothing when unset.
fpp_skel_path() {
    [ -n "${FASTRPC_TEST_SKEL_DIR:-}" ] || return 0
    fsp_sub="$FASTRPC_TEST_SKEL_DIR/$(fastrpc_domain_field "$1" 3)"
    if [ -d "$fsp_sub" ]; then
        printf '%s\n' "$fsp_sub"
    else
        printf '%s\n' "$FASTRPC_TEST_SKEL_DIR"
    fi
}

# fpp_run_bounded SECONDS COMMAND [ARGS...]
# Run COMMAND and stop it after SECONDS. Polls once a second and reaps every
# helper it starts, so no orphaned timer outlives the call.
# Returns the command status, or 124 when it was stopped.
fpp_run_bounded() {
    frb_limit="$1"
    shift
    "$@" &
    frb_pid=$!
    frb_t=0
    while kill -0 "$frb_pid" 2>/dev/null; do
        if [ "$frb_t" -ge "$frb_limit" ]; then
            kill -TERM "$frb_pid" 2>/dev/null || true
            sleep 1
            kill -KILL "$frb_pid" 2>/dev/null || true
            wait "$frb_pid" 2>/dev/null
            return 124
        fi
        sleep 1
        frb_t=$((frb_t + 1))
    done
    wait "$frb_pid"
}

# fpp_uptime_cs
# Print the uptime in centiseconds from /proc/uptime (no date %N needed).
fpp_uptime_cs() {
    awk '{ printf "%d\n", $1 * 100 }' /proc/uptime 2>/dev/null
}

# fpp_budget_exceeded
# Returns 0 when the overall wall-clock budget FPP_BUDGET (seconds, 0 = none)
# since FPP_T_START is used up.
fpp_budget_exceeded() {
    [ "${FPP_BUDGET:-0}" -gt 0 ] || return 1
    [ $(( $(get_monotonic_seconds) - FPP_T_START )) -ge "$FPP_BUDGET" ]
}

# fpp_cell DOMAIN PD GROUP LABEL
# Run one group once on one domain and protection domain and judge it. Sets
# FPP_CELL_STATUS (PASS, FAIL or SKIP) and FPP_CELL_REASON. The log is
# $FPP_RESULT_DIR/LABEL.log, kernel evidence is under $FPP_RESULT_DIR/LABEL.k.
# KPI rows of the run are left in $FPP_RESULT_DIR/LABEL.kpi.
fpp_cell() {
    fc_dom="$1"; fc_pd="$2"; fc_grp="$3"; fc_label="$4"
    fc_log="$FPP_RESULT_DIR/$fc_label.log"
    fc_kdir="$FPP_RESULT_DIR/$fc_label.k"
    mkdir -p "$fc_kdir" 2>/dev/null || true
    FPP_CELL_STATUS=FAIL
    FPP_CELL_REASON=""
    fc_args="$(fpp_substitute_args "$FPP_ARGS" "$fc_dom" "$fc_pd" "$fc_grp")"

    fc_mark="$(kernel_log_mark)" || fc_mark=""
    if [ -z "$fc_mark" ]; then
        FPP_CELL_STATUS=SKIP
        FPP_CELL_REASON="kernel log is not readable (dmesg), a clean kernel log cannot be proven"
        return 0
    fi
    fc_before="$(fpp_rproc_state "$fc_dom")"
    fc_skel="$(fpp_skel_path "$fc_dom")"
    fc_t0="$(fpp_uptime_cs)"
    log_info "RUN domain=$(domain_to_name "$fc_dom") pd=$fc_pd group=$fc_grp timeout=${FPP_TIMEOUT}s rproc_before=$fc_before cmd=$FPP_BIN $fc_args"
    (
        cd "$FPP_BIN_DIR" || exit 127
        if [ -n "$fc_skel" ]; then
            DSP_LIBRARY_PATH="$fc_skel${DSP_LIBRARY_PATH:+;$DSP_LIBRARY_PATH}"
            export DSP_LIBRARY_PATH
        fi
        # shellcheck disable=SC2086 # the argument template is split on purpose
        fpp_run_bounded "$FPP_TIMEOUT" "$FPP_BIN" $fc_args
    ) >"$fc_log" 2>&1
    fc_rc=$?

    fc_t1="$(fpp_uptime_cs)"
    fc_after="$(fpp_rproc_state "$fc_dom")"
    kernel_log_since "$fc_mark" "$fc_kdir/kernel-during-test.log" || : >"$fc_kdir/kernel-during-test.log"
    fc_counts="$(fpp_parse_tests "$fc_log")"
    # shellcheck disable=SC2086
    set -- $fc_counts
    fc_p="$1"; fc_f="$2"; fc_s="$3"
    fpp_extract_kpi "$fc_log" >"$FPP_RESULT_DIR/$fc_label.kpi"
    if fpp_is_uint "$fc_t0" && fpp_is_uint "$fc_t1" && [ "$fc_t1" -ge "$fc_t0" ]; then
        printf 'transaction_wall_time|%s|ms\n' $(( (fc_t1 - fc_t0) * 10 )) >>"$FPP_RESULT_DIR/$fc_label.kpi"
    fi
    fc_nkpi="$(wc -l <"$FPP_RESULT_DIR/$fc_label.kpi" | tr -d ' ')"
    log_info "RESULT rc=$fc_rc tests pass=$fc_p fail=$fc_f skip=$fc_s kpi_rows=$fc_nkpi rproc_after=$fc_after"

    fc_reason=""
    if kernel_fault_report "$fc_kdir/kernel-during-test.log" "$FPP_FAULT_MODULES" "$fc_kdir" "the FastRPC $fc_grp run"; then
        fc_reason="kernel fault attributed to FastRPC/remoteproc/SMMU: $(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$fc_kdir/kernel-faults.log" | cut -c1-160)"
    elif grep -Eiq "$FPP_CRASH_ERE" "$fc_kdir/kernel-during-test.log"; then
        fc_reason="DSP crash or recovery in the kernel log: $(grep -Ei -m 1 "$FPP_CRASH_ERE" "$fc_kdir/kernel-during-test.log" | cut -c1-160)"
    elif [ "$fc_before" = running ] && [ "$fc_after" != running ]; then
        fc_reason="remoteproc of $(domain_to_name "$fc_dom") was running before and is $fc_after after the run"
    elif [ "$fc_rc" -eq 124 ]; then
        fc_reason="group $fc_grp hung and was stopped after ${FPP_TIMEOUT}s"
    elif [ "$fc_rc" -eq 127 ] || [ "$fc_rc" -eq 126 ]; then
        fc_reason="test binary could not be executed (rc=$fc_rc)"
    elif [ "$fc_f" -gt 0 ]; then
        fc_reason="$fc_f test(s) reported [FAIL]: $(grep -m 3 '^[[:space:]]*\[FAIL\]' "$fc_log" | tr '\n' ';' | cut -c1-200)"
    elif [ "$fc_rc" -ne 0 ]; then
        fastrpc_invocation_domain_unsupported_reason "$fc_log" "$fc_dom" >"$fc_kdir/unsupported" 2>/dev/null || : >"$fc_kdir/unsupported"
        if [ -s "$fc_kdir/unsupported" ]; then
            FPP_CELL_STATUS=SKIP
            FPP_CELL_REASON="test payload cannot represent domain $(domain_to_name "$fc_dom"): $(cat "$fc_kdir/unsupported")"
            return 0
        fi
        fc_reason="test binary exited with rc=$fc_rc without a [FAIL] line"
    elif [ "$fc_p" -eq 0 ] && fastrpc_log_reports_success "$fc_log"; then
        fc_p=1
    elif [ "$fc_p" -eq 0 ]; then
        if [ "$fc_s" -gt 0 ]; then
            FPP_CELL_STATUS=SKIP
            FPP_CELL_REASON="every test of group $fc_grp reported [SKIP] ($fc_s), not applicable to this hardware"
            return 0
        fi
        fc_reason="group $fc_grp exited 0 but reported no [PASS] test, nothing was verified"
    fi
    if [ -n "$fc_reason" ]; then
        FPP_CELL_REASON="$fc_reason"
        # The deciding payload line (e.g. "ERROR 0x80000416: Unable to create
        # FastRPC session") can sit above the tail, so print the error lines
        # first (first 20), then the FastRPC/remoteproc kernel lines of the run
        # (last 20), then the tail.
        log_info "Error lines of $fc_log (first 20):"
        grep -E 'ERROR 0x|Unable to|error code|^[[:space:]]*\[FAIL\]' "$fc_log" 2>/dev/null | head -n 20 |
            while IFS= read -r fc_line; do log_info "  ! $fc_line"; done
        log_info "FastRPC/remoteproc kernel lines during the run (last 20):"
        grep -Ei 'fastrpc|remoteproc|q6v5|compute-cb|PDM:' "$fc_kdir/kernel-during-test.log" 2>/dev/null | tail -n 20 |
            while IFS= read -r fc_line; do log_info "  k $fc_line"; done
        log_info "Last lines of $fc_log:"
        tail -n 25 "$fc_log" | while IFS= read -r fc_line; do log_info "  | $fc_line"; done
        return 0
    fi
    FPP_CELL_STATUS=PASS
    FPP_CELL_REASON="group $fc_grp: $fc_p test(s) passed, $fc_s skipped, kernel log clean, remoteproc $fc_after"
    return 0
}

# fpp_cli ARGS...
# Parse the options shared by the suites. Unknown options return 1.
fpp_cli() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --bin) FASTRPC_TEST_BIN="$2"; shift 2 ;;
            --skel-dir) FASTRPC_TEST_SKEL_DIR="$2"; shift 2 ;;
            --url) FASTRPC_TEST_URL="$2"; shift 2 ;;
            --args) FPP_ARGS="$2"; shift 2 ;;
            --domains) FPP_DOMAINS="$2"; shift 2 ;;
            --pds) FPP_PDS="$2"; shift 2 ;;
            --groups) FPP_GROUPS="$2"; shift 2 ;;
            --timeout) FPP_TIMEOUT="$2"; shift 2 ;;
            --goal-file) FPP_GOAL_FILE="$2"; shift 2 ;;
            --samples) FPP_SAMPLES="$2"; shift 2 ;;
            --warmup) FPP_WARMUP="$2"; shift 2 ;;
            --iterations) FPP_ITERATIONS="$2"; shift 2 ;;
            --duration) FPP_DURATION="$2"; shift 2 ;;
            --budget) FPP_BUDGET="$2"; shift 2 ;;
            *) return 1 ;;
        esac
    done
    return 0
}

# fpp_validate_config
# Check the parsed options. Prints the problem and returns 1 when invalid.
fpp_validate_config() {
    for fvc_n in "$FPP_TIMEOUT" "$FPP_SAMPLES" "$FPP_WARMUP" "$FPP_ITERATIONS" "$FPP_DURATION" "${FPP_BUDGET:-0}"; do
        fpp_is_uint "$fvc_n" || { printf 'numeric option has a non-integer value: %s\n' "$fvc_n"; return 1; }
    done
    [ "$FPP_TIMEOUT" -gt 0 ] || { printf 'timeout must be positive\n'; return 1; }
    [ "$FPP_SAMPLES" -gt 0 ] || { printf 'samples must be positive\n'; return 1; }
    [ "$FPP_ITERATIONS" -gt 0 ] || { printf 'iterations must be positive\n'; return 1; }
    for fvc_g in $(printf '%s' "$FPP_GROUPS" | tr ',' ' '); do
        fpp_valid_word "$fvc_g" || { printf 'invalid group name: %s\n' "$fvc_g"; return 1; }
    done
    case "$FPP_PDS" in
        both|signed|unsigned) ;;
        *) printf 'pds must be both, signed or unsigned: %s\n' "$FPP_PDS"; return 1 ;;
    esac
    if [ -n "$FPP_GOAL_FILE" ] && [ ! -r "$FPP_GOAL_FILE" ]; then
        printf 'goal file %s is not readable\n' "$FPP_GOAL_FILE"
        return 1
    fi
    return 0
}

# fpp_pd_list DOMAIN
# Print the protection domains (0 signed, 1 unsigned) selected and supported by DOMAIN.
fpp_pd_list() {
    fpl_supported="$(fastrpc_domain_field "$1" 6)"
    fpl_out=""
    for fpl_pd in $fpl_supported; do
        case "$FPP_PDS:$fpl_pd" in
            both:*|signed:0|unsigned:1) fpl_out="$fpl_out $fpl_pd" ;;
        esac
    done
    printf '%s\n' "$fpl_out" | sed 's/^ //'
}

# fpp_open_fds
# Print the number of open file descriptors of this shell.
fpp_open_fds() {
    find "/proc/$$/fd" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' '
}

# fpp_record_kpi LABEL DOMAIN GROUP SAMPLE_COUNT
# Aggregate the .kpi rows of the sample runs of LABEL into a table and goal verdicts.
fpp_record_kpi() {
    frk_label="$1"; frk_dom="$2"; frk_grp="$3"; frk_n="$4"
    frk_all="$FPP_RESULT_DIR/$frk_label.allkpi"
    : >"$frk_all"
    frk_i=1
    while [ "$frk_i" -le "$frk_n" ]; do
        cat "$FPP_RESULT_DIR/$frk_label.s$frk_i.kpi" >>"$frk_all" 2>/dev/null || true
        frk_i=$((frk_i + 1))
    done
    if [ ! -s "$frk_all" ]; then
        test_result_record FAIL "$frk_label: group $frk_grp passed but printed no 'metric: value unit' line, the measurement is invalid"
        return 0
    fi
    cut -d '|' -f 1,3 "$frk_all" | sort -u >"$FPP_RESULT_DIR/$frk_label.metrics"
    while IFS='|' read -r frk_m frk_u; do
        grep "^$frk_m|.*|$frk_u\$" "$frk_all" | cut -d '|' -f 2 >"$FPP_RESULT_DIR/$frk_label.vals"
        read -r frk_cnt frk_min frk_med frk_max <<EOS
$(fpp_stats "$FPP_RESULT_DIR/$frk_label.vals")
EOS
        printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$frk_label" "$frk_grp" "$frk_m" "$frk_u" "$frk_cnt" "$frk_min" "$frk_med" "$frk_max" >>"$FPP_RESULT_DIR/kpi-table.txt"
        log_info "KPI $frk_label metric=$frk_m unit=$frk_u samples=$frk_cnt min=$frk_min median=$frk_med max=$frk_max"
        if [ -n "$FPP_GOAL_FILE" ]; then
            if frk_goal="$(fpp_goal_lookup "$FPP_GOAL_FILE" "$(domain_to_name "$frk_dom")" "$frk_grp" "$frk_m")"; then
                read -r frk_op frk_gv frk_gu <<EOS
$frk_goal
EOS
                if [ "$frk_gu" != "$frk_u" ]; then
                    test_result_record FAIL "$frk_label $frk_m: goal unit $frk_gu differs from the measured unit $frk_u, the goal is invalid"
                elif fpp_goal_met "$frk_op" "$frk_gv" "$frk_med"; then
                    test_result_record PASS "$frk_label $frk_m median $frk_med $frk_u meets goal $frk_op $frk_gv"
                else
                    test_result_record FAIL "$frk_label $frk_m median $frk_med $frk_u misses goal $frk_op $frk_gv (min $frk_min, max $frk_max)"
                fi
            fi
        fi
    done <"$FPP_RESULT_DIR/$frk_label.metrics"
}

# fpp_execute
# Run the selected matrix in FPP_MODE and record the verdicts. Needs FPP_RESULT_DIR.
fpp_execute() {
    if ! isroot; then
        test_result_finish SKIP "FastRPC endpoints and kernel log need root, run as root"
    fi
    if ! fpp_msg="$(fpp_validate_config)"; then
        test_result_finish FAIL "Invalid option: $fpp_msg"
    fi
    # Seed the wall clock (RTC, then the kernel build time) and give time
    # synchronization a bounded chance before a package recovery (TLS) and the
    # first run, so console timestamps are real. Durations stay monotonic: NTP
    # can still step the clock after it was seeded.
    ensure_reasonable_clock || :
    wait_for_time_sync || log_warn "System clock is not synchronized; run times are still measured monotonically"
    if fpp_resolve_payload; then
        fpp_prc=0
    else
        fpp_prc=$?
    fi
    case "$fpp_prc" in
        0) ;;
        1) test_result_finish FAIL "$FPP_MISSING" ;;
        *) test_result_finish SKIP "$FPP_MISSING (provide FASTRPC_TEST_BIN, FASTRPC_TEST_SKEL_DIR or FASTRPC_TEST_URL)" ;;
    esac
    if ! fpp_doms="$(fpp_select_domains "$FPP_DOMAINS")"; then
        test_result_finish FAIL "Unknown domain in --domains '$FPP_DOMAINS'"
    fi
    if [ -z "$fpp_doms" ]; then
        test_result_finish SKIP "No FastRPC domain endpoint (/dev/fastrpc-*) is registered for auto selection"
    fi
    fpp_grps="$(printf '%s' "$FPP_GROUPS" | tr ',' ' ')"
    log_info "Selection: mode=$FPP_MODE bin=$FPP_BIN skel=${FASTRPC_TEST_SKEL_DIR:-<unset>} domains=$fpp_doms pds=$FPP_PDS groups=$fpp_grps timeout=${FPP_TIMEOUT}s goal_file=${FPP_GOAL_FILE:-<none>}"
    log_info "Payload: $FPP_BIN (Yocto: overlay image; native distros: the fastrpc-tests package)"
    : >"$FPP_RESULT_DIR/kpi-table.txt"

    fpp_iter=1
    fpp_fds0="$(fpp_open_fds)"
    fpp_mem0="$(awk '/MemAvailable/ {print $2}' /proc/meminfo 2>/dev/null)"
    fpp_t0="$(get_monotonic_seconds)"
    FPP_T_START="$fpp_t0"
    fpp_budget_hit=""
    fpp_failed_iter=""
    fastrpc_setup_runtime_layout
    while :; do
        for fpp_dom in $fpp_doms; do
            fpp_dname="$(domain_to_name "$fpp_dom")"
            if fpp_why="$(fpp_domain_not_ready "$fpp_dom")"; then
                [ "$fpp_iter" -eq 1 ] && test_result_record SKIP "$fpp_dname is not runnable: $fpp_why"
                continue
            fi
            fpp_pds="$(fpp_pd_list "$fpp_dom")"
            if [ -z "$fpp_pds" ]; then
                [ "$fpp_iter" -eq 1 ] && test_result_record SKIP "$fpp_dname supports no protection domain matching --pds $FPP_PDS"
                continue
            fi
            for fpp_pd in $fpp_pds; do
                for fpp_grp in $fpp_grps; do
                    if fpp_budget_exceeded; then
                        fpp_budget_hit=1
                        test_result_record SKIP "wall-clock budget ${FPP_BUDGET}s used up at iteration $fpp_iter, not run: domain $fpp_dname pd $fpp_pd group $fpp_grp and everything after it"
                        break 3
                    fi
                    fpp_label="${FPP_MODE}_${fpp_dname}_pd${fpp_pd}_${fpp_grp}"
                    [ "$FPP_MODE" = stability ] && fpp_label="${fpp_label}_it$fpp_iter"
                    if [ "$FPP_MODE" = kpi ]; then
                        fpp_kpi_cell "$fpp_dom" "$fpp_pd" "$fpp_grp" "$fpp_label"
                        continue
                    fi
                    fpp_cell "$fpp_dom" "$fpp_pd" "$fpp_grp" "$fpp_label"
                    case "$FPP_CELL_STATUS" in
                        PASS) test_result_record PASS "$fpp_label: $FPP_CELL_REASON" ;;
                        SKIP) test_result_record SKIP "$fpp_label: $FPP_CELL_REASON" ;;
                        *)
                            test_result_record FAIL "$fpp_label (iteration $fpp_iter): $FPP_CELL_REASON, log $FPP_RESULT_DIR/$fpp_label.log"
                            fpp_failed_iter="$fpp_iter"
                            [ "$FPP_MODE" = stability ] && break 2
                            ;;
                    esac
                done
            done
            if [ "$FPP_MODE" = stability ] && [ -n "$fpp_failed_iter" ]; then
                break
            fi
        done
        if [ "$FPP_MODE" = stability ] && [ -n "$fpp_failed_iter" ]; then
            break
        fi
        [ "$FPP_MODE" = stability ] || break
        [ -z "$fpp_budget_hit" ] || break
        fpp_now="$(get_monotonic_seconds)"
        fpp_fds="$(fpp_open_fds)"
        fpp_mem="$(awk '/MemAvailable/ {print $2}' /proc/meminfo 2>/dev/null)"
        log_info "HEALTH iteration=$fpp_iter elapsed=$((fpp_now - fpp_t0))s fds=$fpp_fds (start $fpp_fds0) MemAvailable_kB=${fpp_mem:-?} (start ${fpp_mem0:-?}, informational)"
        if [ "$fpp_iter" -ge "$FPP_ITERATIONS" ] &&
           { [ "$FPP_DURATION" -eq 0 ] || [ $((fpp_now - fpp_t0)) -ge "$FPP_DURATION" ]; }; then
            break
        fi
        fpp_iter=$((fpp_iter + 1))
    done
    if [ "$FPP_MODE" = stability ] && [ -z "$fpp_failed_iter" ] && [ -z "$fpp_budget_hit" ]; then
        fpp_fds="$(fpp_open_fds)"
        if [ "$fpp_fds" -gt "$fpp_fds0" ]; then
            test_result_record FAIL "runner leaked file descriptors across $fpp_iter iteration(s): $fpp_fds0 -> $fpp_fds"
        elif [ "$TEST_RESULT_PASS_COUNT" -gt 0 ]; then
            test_result_record PASS "$fpp_iter iteration(s) completed, file descriptors stable ($fpp_fds0 -> $fpp_fds)"
        fi
    fi
    if [ -s "$FPP_RESULT_DIR/kpi-table.txt" ]; then
        log_info "KPI table (cell|group|metric|unit|samples|min|median|max):"
        while IFS= read -r fpp_row; do log_info "  $fpp_row"; done <"$FPP_RESULT_DIR/kpi-table.txt"
    fi
    return 0
}

# fpp_kpi_cell DOMAIN PD GROUP LABEL
# Warm up, sample and record the KPI rows of one cell.
fpp_kpi_cell() {
    fkc_dom="$1"; fkc_pd="$2"; fkc_grp="$3"; fkc_label="$4"
    fkc_i=1
    fkc_total=$((FPP_WARMUP + FPP_SAMPLES))
    fkc_n=0
    while [ "$fkc_i" -le "$fkc_total" ]; do
        if fpp_budget_exceeded; then
            test_result_record SKIP "$fkc_label: wall-clock budget ${FPP_BUDGET}s used up before run $fkc_i/$fkc_total, cell not measured"
            return 0
        fi
        fpp_cell "$fkc_dom" "$fkc_pd" "$fkc_grp" "$fkc_label.r$fkc_i"
        if [ "$FPP_CELL_STATUS" != PASS ]; then
            if [ "$FPP_CELL_STATUS" = SKIP ]; then
                test_result_record SKIP "$fkc_label: $FPP_CELL_REASON"
            else
                test_result_record FAIL "$fkc_label run $fkc_i/$fkc_total: $FPP_CELL_REASON, log $FPP_RESULT_DIR/$fkc_label.r$fkc_i.log"
            fi
            return 0
        fi
        if [ "$fkc_i" -gt "$FPP_WARMUP" ]; then
            fkc_n=$((fkc_n + 1))
            cp "$FPP_RESULT_DIR/$fkc_label.r$fkc_i.kpi" "$FPP_RESULT_DIR/$fkc_label.s$fkc_n.kpi"
        fi
        fkc_i=$((fkc_i + 1))
    done
    fpp_record_kpi "$fkc_label" "$fkc_dom" "$fkc_grp" "$fkc_n"
    if ! grep -q "^$fkc_label|" "$FPP_RESULT_DIR/kpi-table.txt" 2>/dev/null; then
        return 0
    fi
    test_result_record PASS "$fkc_label: $fkc_n sample(s) after $FPP_WARMUP warm-up run(s) measured, kernel log clean"
}
