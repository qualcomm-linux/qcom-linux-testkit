#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# shellcheck disable=SC2034,SC2154 # Globals are read by the suites and lib_fastrpc.sh.
# Shared helpers of the FastRPC protection-domain (PD) and session-control
# suites. Needs functestlib.sh, lib_diag.sh and lib_fastrpc.sh to be sourced
# first. Every function and global starts with fps_ or FPS_.

# Kernel messages that belong to FastRPC and the DSP remoteprocs. A fault block
# counts only when its header, call trace or work function names one of them.
FPS_FAULT_RE='fastrpc|adsprpc|cdsprpc|sdsprpc|compute-cb|remoteproc|qcom_q6v5|rpmsg_'
# A DSP crash or recovery message, further restricted to the remoteproc name.
FPS_CRASH_RE='crash detected in|fatal error received|watchdog (expired|bite)|handling crash|recovering'

# fps_posint VALUE
# Returns 0 for a positive decimal integer.
fps_posint() {
    case "$1" in
        ''|*[!0-9]*|0|0[0-9]*)
            return 1
            ;;
    esac
    return 0
}

# fps_defaults
# Set the options shared by every suite to their defaults. The environment
# names are the ones of the YAML parameters, so a standalone run behaves like
# the LAVA job.
# shellcheck disable=SC2034 # The globals are read by the callers and lib_fastrpc.sh.
fps_defaults() {
    CLI_DOMAIN=""
    CLI_DOMAIN_NAME=""
    DOMAIN_MODE="all-supported"
    PD_MODE="${PD_MODE:-both}"
    UNSIGNED_PD_FLAG=0
    VERBOSE=0
    TIMEOUT="${TIMEOUT:-120}"
    HEALTHCHECK_TIMEOUT="${HEALTHCHECK_TIMEOUT:-15}"
    BIN_DIR="${BIN_DIR:-/usr/bin}"
    FPS_PAYLOAD_BIN_OPT="${FASTRPC_TEST_BIN:-}"
    FPS_PAYLOAD_SKEL_OPT="${FASTRPC_TEST_SKEL_DIR:-}"
    FPS_PAYLOAD_URL_OPT="${FASTRPC_TEST_URL:-}"
    FPS_GROUP_FLAG="${FASTRPC_TEST_GROUP_FLAG:--g}"
    FPS_PAYLOAD_OK=0
    FPS_HELP_FILE=""
    FPS_SHIFT=2
}

# fps_common_opt ARG...
# Consume one option shared by every suite. Sets FPS_SHIFT to the number of
# arguments used. Returns 0 when consumed, 1 for an unknown option, 2 when the
# value is missing.
fps_common_opt() {
    case "$1" in
        --domain-name|--domain|--pd-mode|--timeout|--healthcheck-timeout|--bin-dir|--payload-bin|--payload-skel-dir|--payload-url|--group-flag)
            ;;
        *)
            return 1
            ;;
    esac
    if [ "$#" -lt 2 ]; then
        log_error "Missing value for $1"
        return 2
    fi
    case "$1" in
        --domain-name) CLI_DOMAIN_NAME="$2" ;;
        --domain) CLI_DOMAIN="$2" ;;
        --pd-mode) PD_MODE="$2" ;;
        --timeout) TIMEOUT="$2" ;;
        --healthcheck-timeout) HEALTHCHECK_TIMEOUT="$2" ;;
        --bin-dir) BIN_DIR="$2" ;;
        --payload-bin) FPS_PAYLOAD_BIN_OPT="$2" ;;
        --payload-skel-dir) FPS_PAYLOAD_SKEL_OPT="$2" ;;
        --payload-url) FPS_PAYLOAD_URL_OPT="$2" ;;
        --group-flag) FPS_GROUP_FLAG="$2" ;;
    esac
    FPS_SHIFT=2
    return 0
}

# fps_common_usage
# Print the shared options.
fps_common_usage() {
    cat <<'EOF2'
Shared options (environment name in brackets):
  --domain-name NAME      adsp|cdsp|cdsp1|gdsp0|gdsp1 [FASTRPC_DOMAIN_NAME], default: every runnable domain
  --domain ID             numeric domain id [FASTRPC_DOMAIN]
  --pd-mode MODE          both|signed-only|unsigned-only [PD_MODE], default both
  --timeout SEC           bound of one test-binary run [TIMEOUT], default 120
  --healthcheck-timeout S bound of fastrpc-healthcheck [HEALTHCHECK_TIMEOUT], default 15
  --bin-dir DIR           directory of the image fastrpc_test [BIN_DIR], default /usr/bin
  --payload-bin PATH      FastRPC test binary with the PD/session groups [FASTRPC_TEST_BIN]
  --payload-skel-dir DIR  DSP test skeletons of the payload [FASTRPC_TEST_SKEL_DIR]
  --payload-url URL       tarball with the payload, fetched when --payload-bin is unset [FASTRPC_TEST_URL]
  --group-flag FLAG       option of the payload that selects a group [FASTRPC_TEST_GROUP_FLAG], default -g
EOF2
}

# fps_validate_common
# Check the values of the shared options. Prints the reason on failure.
# Returns 0 when valid, 1 otherwise.
fps_validate_common() {
    if ! fps_posint "$TIMEOUT"; then
        FPS_REASON="invalid --timeout: $TIMEOUT"
        return 1
    fi
    if ! fps_posint "$HEALTHCHECK_TIMEOUT"; then
        FPS_REASON="invalid --healthcheck-timeout: $HEALTHCHECK_TIMEOUT"
        return 1
    fi
    case "$PD_MODE" in
        both|signed-only|unsigned-only)
            ;;
        *)
            FPS_REASON="invalid --pd-mode: $PD_MODE, use both, signed-only or unsigned-only"
            return 1
            ;;
    esac
    case "$FPS_GROUP_FLAG" in
        -[A-Za-z]|--[A-Za-z]*)
            ;;
        *)
            FPS_REASON="invalid --group-flag: $FPS_GROUP_FLAG"
            return 1
            ;;
    esac
    return 0
}

# fps_payload_resolve OUT_DIR
# Locate the payload binary and its DSP skeleton directory. Sets
# FPS_PAYLOAD_BIN, FPS_PAYLOAD_SKEL and FPS_PAYLOAD_OK=1 on success.
# Returns 0 when usable, 1 otherwise with the exact missing item in FPS_REASON.
fps_payload_resolve() {
    fpr_out="$1"
    FPS_PAYLOAD_OK=0
    FPS_PAYLOAD_BIN=""
    FPS_PAYLOAD_SKEL=""
    FPS_REASON=""
    fpr_bin="$FPS_PAYLOAD_BIN_OPT"

    if [ -z "$fpr_bin" ] && [ -n "$FPS_PAYLOAD_URL_OPT" ]; then
        LOG_DIR="$fpr_out/payload"
        export LOG_DIR
        mkdir -p "$LOG_DIR" 2>/dev/null || true
        if extract_tar_from_url "$FPS_PAYLOAD_URL_OPT"; then
            fpr_bin="$(find "$LOG_DIR" -type f -name fastrpc_test 2>/dev/null | head -n 1)"
            if [ -z "$fpr_bin" ]; then
                FPS_REASON="FASTRPC_TEST_URL $FPS_PAYLOAD_URL_OPT was extracted but holds no fastrpc_test"
                return 1
            fi
            if [ -z "$FPS_PAYLOAD_SKEL_OPT" ]; then
                FPS_PAYLOAD_SKEL_OPT="$(dirname "$fpr_bin")"
            fi
        else
            FPS_REASON="FASTRPC_TEST_URL $FPS_PAYLOAD_URL_OPT could not be fetched or extracted, provision FASTRPC_TEST_BIN instead"
            return 1
        fi
    fi

    if [ -z "$fpr_bin" ]; then
        FPS_REASON="FASTRPC_TEST_BIN is not set and no FASTRPC_TEST_URL was given: the FastRPC test payload with the PD and session groups is not provisioned"
        return 1
    fi
    if [ ! -f "$fpr_bin" ] || [ ! -x "$fpr_bin" ]; then
        FPS_REASON="FASTRPC_TEST_BIN $fpr_bin not found or not executable"
        return 1
    fi
    if [ -n "$FPS_PAYLOAD_SKEL_OPT" ] && [ ! -d "$FPS_PAYLOAD_SKEL_OPT" ]; then
        FPS_REASON="FASTRPC_TEST_SKEL_DIR $FPS_PAYLOAD_SKEL_OPT not found"
        return 1
    fi
    FPS_PAYLOAD_BIN="$fpr_bin"
    FPS_PAYLOAD_SKEL="$FPS_PAYLOAD_SKEL_OPT"
    FPS_HELP_FILE="$fpr_out/payload-help.txt"
    fps_run_bounded 5 "$FPS_PAYLOAD_BIN" --help >"$FPS_HELP_FILE" 2>&1 || true
    if [ ! -s "$FPS_HELP_FILE" ]; then
        fps_run_bounded 5 "$FPS_PAYLOAD_BIN" -h >"$FPS_HELP_FILE" 2>&1 || true
    fi
    FPS_PAYLOAD_OK=1
    log_info "[FPS-PAYLOAD] bin=$FPS_PAYLOAD_BIN skel=${FPS_PAYLOAD_SKEL:-none} group_flag=$FPS_GROUP_FLAG help_bytes=$(wc -c <"$FPS_HELP_FILE" 2>/dev/null | tr -d ' ')"
    return 0
}

# fps_group_supported GROUP
# Succeeds when the payload help names both the group-selection flag and the
# group, so the group is run only through an interface the binary advertises.
# Sets FPS_REASON when it does not.
fps_group_supported() {
    FPS_REASON=""
    if [ ! -s "${FPS_HELP_FILE:-}" ]; then
        FPS_REASON="payload $FPS_PAYLOAD_BIN prints no help, the interface that selects group $1 cannot be verified"
        return 1
    fi
    if ! grep -q -F -e "$FPS_GROUP_FLAG" "$FPS_HELP_FILE"; then
        FPS_REASON="payload help does not list the group option $FPS_GROUP_FLAG, set FASTRPC_TEST_GROUP_FLAG"
        return 1
    fi
    if ! grep -q -i -F -e "$1" "$FPS_HELP_FILE"; then
        FPS_REASON="payload help does not list group $1"
        return 1
    fi
    return 0
}

# fps_healthcheck_online_override TSV
# fastrpc-healthcheck reports support=no for a DSP that is online when it
# cannot read metadata such as the firmware build ID, although the DSP still
# serves FastRPC sessions. Mark every online record supported again, with its
# original support and reason logged, so the domain is selected and the runs
# decide; a domain without its /dev/fastrpc-* endpoint is still excluded by
# fps_discover_targets. Returns 0.
fps_healthcheck_online_override() {
    fho_tsv="$1"
    [ -s "$fho_tsv" ] || return 0
    awk -F '\t' '$2 == "online" && $5 != "yes" {
        print "[FPS-DISCOVERY] domain=" $1 " healthcheck support=" $5 " reason=" $6 ": the DSP is online, the domain is kept and its FastRPC runs decide"
    }' "$fho_tsv" | while IFS= read -r fho_line; do
        log_info "$fho_line"
    done
    awk -F '\t' -v OFS='\t' '$2 == "online" && $5 != "yes" { $5 = "yes"; $6 = "overridden-online:" $6 } { print }' \
        "$fho_tsv" >"$fho_tsv.tmp" && mv "$fho_tsv.tmp" "$fho_tsv"
    return 0
}

# fps_discover_targets NEED_IMAGE OUT_DIR
# Resolve the runnable domain and PD pairs. Sets FPS_TARGETS to a
# space-separated "domain:pd" list. NEED_IMAGE=1 requires the image
# fastrpc_test and its libraries. Returns 0 when at least one pair is runnable,
# 1 for a SKIP and 2 for a FAIL, both with FPS_REASON.
fps_discover_targets() {
    fdt_need_image="$1"
    fdt_out="$2"
    FPS_TARGETS=""
    FPS_REASON=""
    RUN_BIN="${BIN_DIR}/fastrpc_test"
    RUN_DIR="$BIN_DIR"
    export UNSIGNED_PD_FLAG VERBOSE CLI_DOMAIN CLI_DOMAIN_NAME

    if [ "$fdt_need_image" = 1 ] && [ ! -x "$RUN_BIN" ]; then
        FPS_REASON="fastrpc_test is unavailable, expected=$RUN_BIN, provision the test binary or select its directory with --bin-dir"
        return 1
    fi

    ensure_usr_lib_dsp_symlinks

    FASTRPC_HEALTHCHECK_TSV="$fdt_out/fastrpc_healthcheck.tsv"
    export FASTRPC_HEALTHCHECK_TSV
    fastrpc_capture_healthcheck "$fdt_out/fastrpc_healthcheck.log" "$HEALTHCHECK_TIMEOUT"
    fdt_hc=$?
    fdt_source="runtime-fallback"
    case "$fdt_hc" in
        0)
            if fastrpc_parse_healthcheck "$fdt_out/fastrpc_healthcheck.log" "$FASTRPC_HEALTHCHECK_TSV"; then
                export FASTRPC_HEALTHCHECK_DSP_LIB_DIR
                fdt_source="fastrpc-healthcheck"
                fastrpc_log_healthcheck_records
                fps_healthcheck_online_override "$FASTRPC_HEALTHCHECK_TSV"
            else
                rm -f "$FASTRPC_HEALTHCHECK_TSV"
                FPS_REASON="installed fastrpc-healthcheck produced malformed output, reason=$FASTRPC_HEALTHCHECK_PARSE_ERROR artifact=$fdt_out/fastrpc_healthcheck.log"
                return 2
            fi
            ;;
        1)
            rm -f "$FASTRPC_HEALTHCHECK_TSV"
            FPS_REASON="installed fastrpc-healthcheck execution failed, artifact=$fdt_out/fastrpc_healthcheck.log"
            return 2
            ;;
        *)
            rm -f "$FASTRPC_HEALTHCHECK_TSV"
            ;;
    esac
    log_info "[FPS-DISCOVERY] capability_source=$fdt_source"

    fastrpc_setup_runtime_layout

    fdt_explicit=0
    if [ -n "$CLI_DOMAIN_NAME" ] || [ -n "$CLI_DOMAIN" ] ||
       [ -n "${FASTRPC_DOMAIN_NAME:-}" ] || [ -n "${FASTRPC_DOMAIN:-}" ]; then
        fdt_explicit=1
    fi

    fdt_domains="$(resolve_domains_to_test)"
    if [ -z "$fdt_domains" ]; then
        if [ "$fdt_explicit" -eq 1 ]; then
            FPS_REASON="the selected domain is invalid or has no FastRPC domain mapping"
        else
            FPS_REASON="no mapped FastRPC domain detected (no DSP remoteproc with a FastRPC endpoint)"
        fi
        return 1
    fi

    fdt_notes=""
    for fdt_d in $fdt_domains; do
        fdt_name="$(domain_to_name "$fdt_d")"
        if ! fastrpc_domain_ready "$fdt_d"; then
            fdt_notes="$fdt_notes $fdt_name:remoteproc-not-ready"
            log_info "[FPS-DISCOVERY] domain=$fdt_name eligible=no reason=runtime-not-ready"
            continue
        fi
        if ! fastrpc_domain_endpoint_available "$fdt_d"; then
            fdt_notes="$fdt_notes $fdt_name:endpoint-absent"
            log_info "[FPS-DISCOVERY] domain=$fdt_name eligible=no reason=endpoint-absent expected=/dev/fastrpc-$(domain_to_endpoint_label "$fdt_d")[-secure]"
            continue
        fi
        if [ "$fdt_need_image" = 1 ] && [ -z "$(fastrpc_domain_system_library_path "$fdt_d" || true)" ]; then
            fdt_notes="$fdt_notes $fdt_name:runtime-library-missing"
            log_info "[FPS-DISCOVERY] domain=$fdt_name eligible=no reason=runtime-library-missing expected=$(fastrpc_domain_field "$fdt_d" 7)"
            continue
        fi
        fdt_pds="$(effective_pds_for_domain "$fdt_d")"
        if [ -z "$fdt_pds" ]; then
            fdt_notes="$fdt_notes $fdt_name:requested-pd-unsupported"
            log_info "[FPS-DISCOVERY] domain=$fdt_name eligible=no reason=requested-pd-unsupported requested=$(requested_pds) supported=$(domain_supported_pds "$fdt_d")"
            continue
        fi
        for fdt_p in $fdt_pds; do
            FPS_TARGETS="$FPS_TARGETS $fdt_d:$fdt_p"
        done
        log_info "[FPS-DISCOVERY] domain=$fdt_name eligible=yes pd_values=$fdt_pds"
    done
    FPS_TARGETS="${FPS_TARGETS# }"

    if [ -z "$FPS_TARGETS" ]; then
        FPS_REASON="no selected domain is runnable:$fdt_notes"
        return 1
    fi
    if [ "$fdt_need_image" = 1 ] && ! fastrpc_validate_runtime_artifacts; then
        FPS_TARGETS=""
        FPS_REASON="shared FastRPC test artifacts are incomplete: $FASTRPC_ARTIFACT_ERROR"
        return 1
    fi
    log_info "[FPS-DISCOVERY] targets (domain:pd)=$FPS_TARGETS"
    return 0
}

# fps_pd_name PD
fps_pd_name() {
    case "$1" in
        0) printf 'signed' ;;
        1) printf 'unsigned' ;;
        *) printf 'pd%s' "$1" ;;
    esac
}

# fps_run_bounded TIMEOUT COMMAND [ARG...]
# Run COMMAND for at most TIMEOUT seconds, like diag_run_with_timeout, and
# return its exit status, 124 on timeout. The caller is resumed by wait as
# soon as COMMAND exits, so the run-latency KPI is not quantized by the 0.1 s
# polling of run_with_managed_timeout. The watchdog polls COMMAND once a
# second and ends on its own when COMMAND is gone, so its teardown never
# depends on a signal arriving after a trap was set: a run that ends in time
# never waits for TIMEOUT (at most a 1 s sleep outlives it). The timeout
# marker lives in the run's evidence directory (OUT_DIR, else the invocation
# CWD), never in /tmp. When FPS_RUN_PIDFILE is set, the pid and the basename
# of COMMAND are written there, so the host library's journal lines of that
# run can be shown.
fps_run_bounded() {
    frb_timeout="$1"
    shift
    "$@" &
    frb_pid=$!
    if [ -n "${FPS_RUN_PIDFILE:-}" ]; then
        printf '%s %s\n' "$frb_pid" "${1##*/}" >"$FPS_RUN_PIDFILE" 2>/dev/null || true
    fi
    frb_mark="${OUT_DIR:-${INVOCATION_CWD:-.}}/.fps_timeout.$$.$frb_pid"
    rm -f "$frb_mark" 2>/dev/null || true
    (
        frb_end=$(($(get_monotonic_ms) + frb_timeout * 1000))
        while kill -0 "$frb_pid" 2>/dev/null; do
            if [ "$(get_monotonic_ms)" -ge "$frb_end" ]; then
                : >"$frb_mark"
                kill -TERM "$frb_pid" 2>/dev/null
                sleep 1 2>/dev/null
                if kill -0 "$frb_pid" 2>/dev/null; then
                    kill -KILL "$frb_pid" 2>/dev/null
                fi
                exit 0
            fi
            sleep 1 2>/dev/null
        done
    ) &
    frb_watchdog=$!
    wait "$frb_pid"
    frb_rc=$?
    # KILL, not TERM: it can be neither lost to a trap nor ignored, so the
    # caller is resumed at once (the watchdog's 1 s sleep ends on its own).
    kill -KILL "$frb_watchdog" 2>/dev/null
    wait "$frb_watchdog" 2>/dev/null
    if [ -f "$frb_mark" ]; then
        rm -f "$frb_mark"
        return 124
    fi
    return "$frb_rc"
}

# fps_run_payload LOG TIMEOUT DOMAIN PD GROUP
# Run one group of the payload binary. Output in LOG, exit status in FPS_RC
# (124 on timeout).
fps_run_payload() {
    frp_log="$1"
    frp_timeout="$2"
    frp_dom="$3"
    frp_pd="$4"
    frp_group="$5"
    frp_dir="$(dirname "$FPS_PAYLOAD_BIN")"
    frp_name="$(basename "$FPS_PAYLOAD_BIN")"
    (
        cd "$frp_dir" || exit 127
        FPS_RUN_PIDFILE="$frp_log.pid"
        if [ -n "$FPS_PAYLOAD_SKEL" ]; then
            # Local to this subshell on purpose: only the payload run sees it.
            # shellcheck disable=SC2030
            DSP_LIBRARY_PATH="$(fastrpc_merge_dsp_paths "$FPS_PAYLOAD_SKEL" "${DSP_LIBRARY_PATH:-}")"
            export DSP_LIBRARY_PATH
        fi
        LD_LIBRARY_PATH="$frp_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        export LD_LIBRARY_PATH
        fps_run_bounded "$frp_timeout" "./$frp_name" -d "$frp_dom" -U "$frp_pd" -t linux "$FPS_GROUP_FLAG" "$frp_group"
    ) >"$frp_log" 2>&1
    FPS_RC=$?
}

# fps_run_image LOG TIMEOUT DOMAIN PD [ARG...]
# Run the image fastrpc_test for one domain and PD. Extra ARG... follow -U.
fps_run_image() {
    fri_log="$1"
    fri_timeout="$2"
    fri_dom="$3"
    fri_pd="$4"
    shift 4
    (
        cd "$BIN_DIR" || exit 127
        FPS_RUN_PIDFILE="$fri_log.pid"
        fps_run_bounded "$fri_timeout" ./fastrpc_test -d "$fri_dom" -t linux -U "$fri_pd" "$@"
    ) >"$fri_log" 2>&1
    FPS_RC=$?
}

# fps_workload_cmd DOMAIN PD [GROUP]
# Print the command line fps_run_workload runs for DOMAIN, PD and GROUP, so a
# runner can log it before the launch and the run can be repeated by hand.
fps_workload_cmd() {
    if [ -n "${3:-}" ] && [ "$FPS_PAYLOAD_OK" -eq 1 ] && fps_group_supported "$3"; then
        fwd_env=""
        if [ -n "$FPS_PAYLOAD_SKEL" ]; then
            # The inherited value, the same one fps_run_payload merges in its
            # own subshell (SC2030 there); that subshell does not change it here.
            # shellcheck disable=SC2031
            fwd_env="DSP_LIBRARY_PATH='$(fastrpc_merge_dsp_paths "$FPS_PAYLOAD_SKEL" "${DSP_LIBRARY_PATH:-}")' "
        fi
        printf 'cd %s && %s./%s -d %s -U %s -t linux %s %s\n' "$(dirname "$FPS_PAYLOAD_BIN")" "$fwd_env" \
            "$(basename "$FPS_PAYLOAD_BIN")" "$1" "$2" "$FPS_GROUP_FLAG" "$3"
    else
        printf 'cd %s && ./fastrpc_test -d %s -t linux -U %s\n' "$BIN_DIR" "$1" "$2"
    fi
}

# fps_run_workload LOG TIMEOUT DOMAIN PD [GROUP]
# Run GROUP of the payload when it is usable and advertised, else the image
# fastrpc_test. Sets FPS_WL_KIND to "payload:<group>" or "image".
fps_run_workload() {
    frw_group="${5:-}"
    if [ -n "$frw_group" ] && [ "$FPS_PAYLOAD_OK" -eq 1 ] && fps_group_supported "$frw_group"; then
        FPS_WL_KIND="payload:$frw_group"
        fps_run_payload "$1" "$2" "$3" "$4" "$frw_group"
    else
        FPS_WL_KIND="image"
        fps_run_image "$1" "$2" "$3" "$4"
    fi
}

# fps_parse_log LOG
# Count the per-test [PASS], [FAIL] and [SKIP] lines of one run and read the
# summary the binary prints. Sets FPS_PASSED, FPS_FAILED, FPS_SKIPPED and
# FPS_FAILED_NAMES. A failure is the larger of the per-test and summary counts.
# shellcheck disable=SC2034 # Read by the callers.
fps_parse_log() {
    fpl_log="$1"
    FPS_PASSED=0
    FPS_FAILED=0
    FPS_SKIPPED=0
    FPS_FAILED_NAMES=""
    [ -r "$fpl_log" ] || return 1
    FPS_PASSED="$(grep -c '^[[:space:]]*\[PASS\]' "$fpl_log")" || FPS_PASSED=0
    FPS_FAILED="$(grep -c '^[[:space:]]*\[FAIL\]' "$fpl_log")" || FPS_FAILED=0
    FPS_SKIPPED="$(grep -c '^[[:space:]]*\[SKIP\]' "$fpl_log")" || FPS_SKIPPED=0
    FPS_FAILED_NAMES="$(grep '^[[:space:]]*\[FAIL\]' "$fpl_log" | head -n 5 | tr '\n' ';')"
    fpl_counts="$(extract_test_summary_counts "$fpl_log")"
    fpl_sp="$(printf '%s' "$fpl_counts" | awk -F: '{print $2}')"
    fpl_sf="$(printf '%s' "$fpl_counts" | awk -F: '{print $3}')"
    fpl_ss="$(printf '%s' "$fpl_counts" | awk -F: '{print $4}')"
    [ "$FPS_PASSED" -gt 0 ] || FPS_PASSED="$fpl_sp"
    [ "$FPS_SKIPPED" -gt 0 ] || FPS_SKIPPED="$fpl_ss"
    [ "$fpl_sf" -le "$FPS_FAILED" ] || FPS_FAILED="$fpl_sf"
    return 0
}

# fps_verdict RC LOG TIMEOUT DOMAIN_ID
# Judge one run from its exit status and parsed output. Sets FPS_VERDICT to
# PASS, FAIL or SKIP and FPS_VERDICT_REASON. A run whose tests are all skipped
# is a SKIP, a run with no parsable test result never passes.
# shellcheck disable=SC2034 # Read by the callers.
fps_verdict() {
    fv_rc="$1"
    fv_log="$2"
    fv_timeout="$3"
    FPS_VERDICT="FAIL"
    FPS_VERDICT_REASON=""
    fps_parse_log "$fv_log"
    fv_counts="passed=$FPS_PASSED failed=$FPS_FAILED skipped=$FPS_SKIPPED rc=$fv_rc"
    if [ "$fv_rc" -eq 124 ]; then
        FPS_VERDICT_REASON="hang: no completion within ${fv_timeout}s ($fv_counts)"
        return 0
    fi
    if [ "$fv_rc" -eq 127 ]; then
        FPS_VERDICT_REASON="test binary could not be started ($fv_counts)"
        return 0
    fi
    if [ "$fv_rc" -ge 128 ] && [ "$fv_rc" -ne 255 ]; then
        FPS_VERDICT_REASON="test binary was killed by signal $((fv_rc - 128)) ($fv_counts)"
        return 0
    fi
    fv_unsup="$(fastrpc_invocation_domain_unsupported_reason "$fv_log" "$4" || true)"
    if [ -n "$fv_unsup" ]; then
        FPS_VERDICT_REASON="test client cannot represent domain $4: $fv_unsup ($fv_counts)"
        return 0
    fi
    if [ "$FPS_FAILED" -gt 0 ]; then
        FPS_VERDICT_REASON="$FPS_FAILED failing test(s): $FPS_FAILED_NAMES ($fv_counts)"
        return 0
    fi
    if [ "$FPS_PASSED" -eq 0 ] && [ "$FPS_SKIPPED" -gt 0 ]; then
        FPS_VERDICT="SKIP"
        FPS_VERDICT_REASON="every test reported not applicable to this hardware ($fv_counts)"
        return 0
    fi
    if [ "$FPS_PASSED" -eq 0 ]; then
        FPS_VERDICT_REASON="no per-test result could be parsed from the output ($fv_counts)"
        return 0
    fi
    if [ "$fv_rc" -ne 0 ]; then
        FPS_VERDICT_REASON="tests passed but the binary exited non-zero ($fv_counts)"
        return 0
    fi
    FPS_VERDICT="PASS"
    FPS_VERDICT_REASON="$fv_counts"
    return 0
}

# fps_session_refused RC LOG
# Succeeds when one run was refused a FastRPC session as a whole: it exited
# non-zero, no test passed and the client reported that it could not create
# the session. A run that passed some tests and then failed one is not a
# refusal. Call fps_parse_log (or fps_verdict) on LOG first.
fps_session_refused() {
    [ "$1" -ne 0 ] || return 1
    [ "$FPS_PASSED" -eq 0 ] || return 1
    grep -q 'Unable to create FastRPC session' "$2" 2>/dev/null
}

# fps_show_host_log TAG LOG
# Print the host FastRPC library's own journal lines of the run whose output
# is LOG (its pid and command basename are in LOG.pid, written by
# fps_run_bounded). The library logs its errors (domain_init, the DSP-side
# dlopen) to syslog, not to the client output, so without them a failed open
# shows only the error code. Lines naming a source location (file.c:line) are
# printed, at most 200. Entries are matched on _PID (from the kernel socket
# credentials) and SYSLOG_IDENTIFIER (parsed from the message: the library
# calls syslog() without openlog(), so it is the basename of argv[0]); both
# are present even when the client exited before journald read /proc, unlike
# _COMM. No clock is compared, so a suspend earlier in the boot cannot hide
# the lines; another entry matches only if a process of the same name reused
# the pid earlier in this boot.
fps_show_host_log() {
    fsh_pid=""
    fsh_ident=""
    [ -r "$2.pid" ] && read -r fsh_pid fsh_ident <"$2.pid"
    if [ -z "$fsh_pid" ] || [ -z "$fsh_ident" ]; then
        log_info "[FPS-HOSTLOG] $1: no client pid and name recorded for $2, host library lines not collected"
        return 0
    fi
    if ! command -v journalctl >/dev/null 2>&1; then
        log_info "[FPS-HOSTLOG] $1: journalctl not available, host library lines of pid $fsh_pid not collected"
        return 0
    fi
    journalctl --sync >/dev/null 2>&1 || true
    journalctl -b --no-pager -o short-monotonic "_PID=$fsh_pid" "SYSLOG_IDENTIFIER=$fsh_ident" >"$2.journal" 2>/dev/null || true
    fsh_all="$(grep -c -E '^\[ *[0-9]+\.[0-9]+\]' "$2.journal" 2>/dev/null)"
    fsh_hit="$(grep -c -E '[A-Za-z_0-9]+\.c:[0-9]+' "$2.journal" 2>/dev/null)"
    fsh_hit="${fsh_hit:-0}"
    fsh_shown="$fsh_hit"
    [ "$fsh_shown" -gt 200 ] && fsh_shown=200
    fsh_miss=$((${fsh_all:-0} - fsh_hit))
    [ "$fsh_miss" -lt 0 ] && fsh_miss=0
    log_info "[FPS-HOSTLOG] $1: source=journalctl -b -o short-monotonic _PID=$fsh_pid SYSLOG_IDENTIFIER=$fsh_ident entries=${fsh_all:-0} filter=<file>.c:<line> (source-location lines of the host library) matched=$fsh_hit shown=$fsh_shown cap=200 not_matched=$fsh_miss"
    if [ "$fsh_hit" -gt 0 ]; then
        grep -E '[A-Za-z_0-9]+\.c:[0-9]+' "$2.journal" 2>/dev/null | head -n 200 >"$2.host" || true
        log_file_with_label_escaped "$1-host" "$2.host" 200
    fi
}

# fps_show_log LABEL LOG [LINES [VERDICT]]
# Print the head of a run output on the console, with a truncation note.
# Unless VERDICT (the step verdict; default FPS_VERDICT, the client verdict)
# is PASS, the host library lines of the run follow (fps_show_host_log).
fps_show_log() {
    log_file_with_label_escaped "$1" "$2" "${3:-60}"
    [ "${4:-${FPS_VERDICT:-}}" = "PASS" ] || fps_show_host_log "$1" "$2"
    fsl_total="$(awk 'END { print NR }' "$2" 2>/dev/null)"
    if [ "${fsl_total:-0}" -gt "${3:-60}" ]; then
        log_info "$1: output truncated on the console ($fsl_total lines in $2), the per-test and summary lines that decide the verdict follow"
        grep -E '\[(PASS|FAIL|SKIP)\]|Total tests run|Passed:|Failed:|Skipped:|RESULT:|ERROR 0x|All tests were skipped|No tests were found' "$2" 2>/dev/null >"$2.verdict-lines" || true
        log_file_with_label_escaped "$1-verdict" "$2.verdict-lines" 40
    fi
}

# fps_window_begin
# Start the kernel log window of one step. Sets FPS_MARK, empty when the kernel
# log is unavailable.
fps_window_begin() {
    FPS_MARK="$(kernel_log_mark 2>/dev/null)" || FPS_MARK=""
}

# fps_rproc_record DOMAIN
# Print the "state|path|firmware|name" record of the domain's remoteproc.
fps_rproc_record() {
    fastrpc_remoteproc_domain_state "$1" 2>/dev/null || true
}

# fps_window_check DOMAIN OUT_DIR WHAT
# End the step started by fps_window_begin. Fails on a fault block attributed
# to FastRPC or the remoteprocs, on a crash or recovery message of the
# domain's remoteproc, and on a remoteproc that is not running. Returns 0 when
# clean and 1 otherwise, with FPS_WIN_REASON naming the first counted line.
# Prints the scan parameters, every counted and every dropped line with its
# rule, and a summary on the console either way.
fps_window_check() {
    fwc_dom="$1"
    fwc_dir="$2"
    fwc_what="$3"
    FPS_WIN_REASON=""
    fwc_bad=0
    mkdir -p "$fwc_dir" 2>/dev/null || true

    fwc_rec="$(fps_rproc_record "$fwc_dom")"
    fwc_state="${fwc_rec%%|*}"
    fwc_rname="$(printf '%s' "$fwc_rec" | awk -F'|' '{print $4}')"

    if [ -z "$FPS_MARK" ]; then
        log_warn "$fwc_what: kernel log window unavailable (dmesg unreadable), kernel faults unverified"
    elif kernel_log_since "$FPS_MARK" "$fwc_dir/kernel-window.log"; then
        if [ "$KERNEL_LOG_SINCE_STATUS" = "lost" ]; then
            log_warn "$fwc_what: kernel log window start left the ring buffer, whole retained log scanned"
        fi
        fwc_lines="$(awk 'END { print NR }' "$fwc_dir/kernel-window.log" 2>/dev/null)"
        log_info "[FPS-SCAN] $fwc_what: source=kernel log since the step start (window=${KERNEL_LOG_SINCE_STATUS:-mark}) lines=${fwc_lines:-0} fault_attribution=/$FPS_FAULT_RE/ crash_rule=/$FPS_CRASH_RE/ remoteproc=${fwc_rname:-any}"
        fwc_krc=0
        kernel_fault_report "$fwc_dir/kernel-window.log" "$FPS_FAULT_RE" "$fwc_dir" "$fwc_what" || fwc_krc=$?
        fwc_nf=0
        fwc_no=0
        if [ -s "$fwc_dir/kernel-faults.log" ]; then
            fwc_nf="$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$fwc_dir/kernel-faults.log" 2>/dev/null)" || fwc_nf=0
        fi
        if [ -s "$fwc_dir/kernel-other-faults.log" ]; then
            fwc_no="$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$fwc_dir/kernel-other-faults.log" 2>/dev/null)" || fwc_no=0
        fi
        if [ "$fwc_krc" -eq 0 ]; then
            fwc_first="$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$fwc_dir/kernel-faults.log" 2>/dev/null | cut -c1-200)"
            [ -n "$fwc_first" ] || fwc_first="$(sed -n 1p "$fwc_dir/kernel-faults.log" | cut -c1-200)"
            FPS_WIN_REASON="kernel fault attributed to FastRPC or remoteproc during $fwc_what, first: $fwc_first"
            fwc_bad=1
        fi
        grep -i -E -e "$FPS_CRASH_RE" "$fwc_dir/kernel-window.log" >"$fwc_dir/dsp-crash-all.log" 2>/dev/null || true
        if [ -n "$fwc_rname" ]; then
            # Whole word: "cdsp" must not claim a "cdsp1" line.
            fwc_word="(^|[^[:alnum:]_])${fwc_rname}([^[:alnum:]_]|\$)"
            grep -i -E -e "$fwc_word" "$fwc_dir/dsp-crash-all.log" >"$fwc_dir/dsp-crash.log" 2>/dev/null || true
            grep -i -v -E -e "$fwc_word" "$fwc_dir/dsp-crash-all.log" >"$fwc_dir/dsp-crash-other.log" 2>/dev/null || true
        else
            cp "$fwc_dir/dsp-crash-all.log" "$fwc_dir/dsp-crash.log"
            : >"$fwc_dir/dsp-crash-other.log"
        fi
        fwc_nc="$(awk 'END { print NR }' "$fwc_dir/dsp-crash-all.log" 2>/dev/null)"
        fwc_nd="$(awk 'END { print NR }' "$fwc_dir/dsp-crash.log" 2>/dev/null)"
        fwc_nb="$(awk 'END { print NR }' "$fwc_dir/dsp-crash-other.log" 2>/dev/null)"
        if [ -s "$fwc_dir/dsp-crash-other.log" ]; then
            log_info "$fwc_what: crash or recovery lines of another remoteproc than ${fwc_rname}, not counted (rule: not the domain's remoteproc):"
            log_file_with_label_escaped DSP-CRASH-OTHER "$fwc_dir/dsp-crash-other.log" 20
        fi
        if [ -s "$fwc_dir/dsp-crash.log" ]; then
            log_info "$fwc_what: crash or recovery lines of ${fwc_rname:-a remoteproc}, counted (rule: crash_rule and the domain's remoteproc):"
            log_file_with_label_escaped DSP-CRASH "$fwc_dir/dsp-crash.log" 20
            fwc_first="$(sed -n 1p "$fwc_dir/dsp-crash.log" | cut -c1-200)"
            FPS_WIN_REASON="${FPS_WIN_REASON:+$FPS_WIN_REASON; }DSP ${fwc_rname:-remoteproc} crash or recovery logged during $fwc_what, first: $fwc_first"
            fwc_bad=1
        fi
        log_info "[FPS-SCAN] $fwc_what: summary lines=${fwc_lines:-0} fault_headers_counted=$fwc_nf fault_headers_not_counted=$fwc_no crash_lines_collected=${fwc_nc:-0} crash_lines_not_counted=${fwc_nb:-0} crash_lines_counted=${fwc_nd:-0}"
    else
        log_warn "$fwc_what: kernel log could not be read, kernel faults unverified"
    fi

    if [ -z "$fwc_rec" ]; then
        log_warn "$fwc_what: no remoteproc record for $(domain_to_name "$fwc_dom"), running state unverified"
    elif [ "$fwc_state" != "running" ]; then
        FPS_WIN_REASON="${FPS_WIN_REASON:+$FPS_WIN_REASON; }$(domain_to_name "$fwc_dom") remoteproc state=$fwc_state after $fwc_what, expected running ($fwc_rec)"
        fwc_bad=1
    else
        log_info "$fwc_what: $(domain_to_name "$fwc_dom") remoteproc running"
    fi
    return "$fwc_bad"
}

# fps_fd_check WHAT [baseline]
# List every process that holds a /dev/fastrpc* descriptor and print each one
# with its pid, comm and descriptor count. Only fastrpc_test processes count:
# they are the clients the suites start, and once a client has exited the
# kernel has closed its descriptors, so a counted holder is a client that is
# still alive with a session open. Other holders (the *rpcd daemons, sensor or
# audio PD clients of the image) are printed as not counted. With "baseline",
# the fastrpc_test holders found are remembered in FPS_FD_BASE_PIDS as present
# before this run (e.g. left by an earlier suite) and are never counted, here
# or later. Sets FPS_FD_CLIENT (counted descriptors), FPS_FD_OTHER (not counted
# descriptors) and FPS_FD_FIRST (the first counted holder, empty when none).
fps_fd_check() {
    [ "${2:-}" = "baseline" ] && FPS_FD_BASE_PIDS=""
    FPS_FD_CLIENT=0
    FPS_FD_OTHER=0
    FPS_FD_FIRST=""
    # shellcheck disable=SC2012 # Only the link targets are matched.
    ffk_list="$(ls -l /proc/[0-9]*/fd/ 2>/dev/null | awk '
        /^\/proc\/[0-9]+\/fd\/?:$/ { pid = $0; sub(/^\/proc\//, "", pid); sub(/\/.*/, "", pid); next }
        /-> \/dev\/fastrpc/ { if (pid != "") n[pid]++ }
        END { for (p in n) print p, n[p] }')"
    while read -r ffk_pid ffk_n; do
        [ -n "$ffk_pid" ] || continue
        ffk_comm="$(cat "/proc/$ffk_pid/comm" 2>/dev/null)"
        if [ "$ffk_comm" = "fastrpc_test" ] && [ "${2:-}" = "baseline" ]; then
            FPS_FD_BASE_PIDS="${FPS_FD_BASE_PIDS:+$FPS_FD_BASE_PIDS }$ffk_pid"
            FPS_FD_OTHER=$((FPS_FD_OTHER + ffk_n))
            log_warn "[FPS-FD] $1: pid=$ffk_pid comm=$ffk_comm fds=$ffk_n not counted (rule: present at baseline, not started by this run)"
        elif [ "$ffk_comm" = "fastrpc_test" ] && case " ${FPS_FD_BASE_PIDS:-} " in *" $ffk_pid "*) true ;; *) false ;; esac; then
            FPS_FD_OTHER=$((FPS_FD_OTHER + ffk_n))
            log_info "[FPS-FD] $1: pid=$ffk_pid comm=$ffk_comm fds=$ffk_n not counted (rule: present at baseline, not started by this run)"
        elif [ "$ffk_comm" = "fastrpc_test" ]; then
            FPS_FD_CLIENT=$((FPS_FD_CLIENT + ffk_n))
            log_info "[FPS-FD] $1: pid=$ffk_pid comm=$ffk_comm fds=$ffk_n counted (rule: a suite client still holds a session)"
            [ -n "$FPS_FD_FIRST" ] || FPS_FD_FIRST="pid $ffk_pid ($ffk_comm) holds $ffk_n /dev/fastrpc* descriptor(s)"
        else
            FPS_FD_OTHER=$((FPS_FD_OTHER + ffk_n))
            log_info "[FPS-FD] $1: pid=$ffk_pid comm=${ffk_comm:-?} fds=$ffk_n not counted (rule: not a client this suite started)"
        fi
    done <<EOF_FFK
$ffk_list
EOF_FFK
    log_info "[FPS-FD] $1: summary client_fds=$FPS_FD_CLIENT other_fds=$FPS_FD_OTHER"
}

# fps_note_result TARGET VERDICT
# Remember that TARGET ("domain:pd") had a run with VERDICT. Only PASS is kept.
fps_note_result() {
    [ "$2" = "PASS" ] || return 0
    case " ${FPS_PASSED_TARGETS:-} " in
        *" $1 "*) ;;
        *) FPS_PASSED_TARGETS="${FPS_PASSED_TARGETS:+$FPS_PASSED_TARGETS }$1" ;;
    esac
}

# fps_unproven_targets
# Print the targets of FPS_TARGETS that had no passing run.
fps_unproven_targets() {
    fut_out=""
    for fut_t in $FPS_TARGETS; do
        case " ${FPS_PASSED_TARGETS:-} " in
            *" $fut_t "*) ;;
            *) fut_out="${fut_out:+$fut_out }$fut_t" ;;
        esac
    done
    printf '%s' "$fut_out"
}

# fps_finish SUITE PASS_TEXT [FAIL_TEXT]
# End the suite. FAIL when a FAIL was recorded (FAIL_TEXT, else the first
# recorded FAIL). A target with no passing run gets a SKIP record (every run
# of it was a SKIP, e.g. fastrpc_test reported each test not applicable); when
# no target passed at all the suite is a SKIP, so a run where nothing passed is
# never a PASS. Otherwise PASS with PASS_TEXT and the unproven targets named.
fps_finish() {
    if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
        test_result_finish FAIL "${3:-$1 FAIL - $TEST_RESULT_FIRST_FAIL}"
    fi
    ff_unproven="$(fps_unproven_targets)"
    for ff_t in $ff_unproven; do
        test_result_record SKIP "target $ff_t ($(domain_to_name "${ff_t%%:*}") $(fps_pd_name "${ff_t#*:}")): no passing run (not exercised, or every run of it a SKIP)"
    done
    if [ -z "${FPS_PASSED_TARGETS:-}" ]; then
        test_result_finish SKIP "$1 SKIP - no target had a passing run: ${TEST_RESULT_FIRST_SKIP:-nothing was run}"
    fi
    ff_counts="(passed=${TEST_RESULT_PASS_COUNT:-0} failed=0 skipped=${TEST_RESULT_SKIP_COUNT:-0})"
    if [ -n "$ff_unproven" ]; then
        test_result_finish PASS "$1 PASS - $2; no passing run, SKIP: [$ff_unproven] $ff_counts"
    fi
    test_result_finish PASS "$1 PASS - $2 $ff_counts"
}

# fps_client_procs
# Print how many fastrpc_test processes exist.
fps_client_procs() {
    grep -s -l -x -- 'fastrpc_test' /proc/[0-9]*/comm 2>/dev/null | awk 'END { print NR }'
}

# fps_stats VALUE...
# Print "median min max count" of the numbers.
fps_stats() {
    printf '%s\n' "$@" | sort -n | awk '
        NF { a[++n] = $1 }
        END {
            if (n == 0) { print "0 0 0 0"; exit }
            m = (n % 2) ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2
            printf "%d %d %d %d\n", m, a[1], a[n], n
        }'
}

# fps_clock_seed OUT_DIR
# Seed the wall clock with ensure_reasonable_clock (RTC, then the kernel build
# time; diagnostics in OUT_DIR/clock_diag.txt) and wait, bounded, with
# wait_for_time_sync, so the console timestamps of the run can be correlated
# with the job. NTP can still step the clock later, so every duration stays on
# the monotonic helpers. Never fails the run.
fps_clock_seed() {
    CLOCK_DIAG_FILE="$1/clock_diag.txt"
    export CLOCK_DIAG_FILE
    if ! ensure_reasonable_clock; then
        log_warn "System clock is still invalid after seeding ($(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)), console timestamps are not wall-clock; durations use the monotonic clock"
    fi
    wait_for_time_sync || true
    log_info "Wall clock at start: $(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)"
}

# fps_prepare SUITE
# Create the evidence directory below $INVOCATION_CWD/results. Sets OUT_DIR.
# Returns 1 when it cannot be created.
fps_prepare() {
    OUT_DIR="$(test_create_run_directory "${INVOCATION_CWD:-.}/results/$1")" || return 1
    log_info "Diagnostics: $OUT_DIR"
    log_info "Kernel: $(uname -a 2>/dev/null || echo N/A)"
    return 0
}
