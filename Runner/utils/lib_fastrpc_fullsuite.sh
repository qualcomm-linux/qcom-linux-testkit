#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers of the FastRPC_Full_Suite_* suites: run the complete test list of the
# fastrpc_test client (every test library of the test directory) per DSP domain
# and protection domain (PD), parse one result line per test, and judge each
# group by the client's own verdict, the kernel log of the group window and
# the state of the domain remoteproc.
#
# Client contract (qualcomm/fastrpc test/fastrpc_test.c): for each regular file
# whose name contains ".so" in its test library directory the client loads it,
# calls run_test(domain, unsigned_pd) and prints "[PASS] name", "[SKIP] name
# (not applicable ...)" or "[FAIL] name (error code: 0x..)", then a summary
# with "Total tests run/Passed/Failed/Skipped". Exit status: 0 all applicable
# passed, the failed count when tests failed, -1 (255) when no test ran, when
# every test was skipped ("WARNING: All tests were skipped") or for a bad
# option. A library that cannot be loaded or has no run_test symbol is only
# reported on stderr and is not counted.
#
# Needs functestlib.sh, lib_diag.sh and lib_fastrpc.sh sourced first.
# The FFS_* option variables and the lib_fastrpc.sh policy globals set here are
# read by the sourcing runners and by lib_fastrpc.sh.
# shellcheck disable=SC2034

# ffs_usage
# Print the options shared by every FastRPC_Full_Suite_* runner.
ffs_usage() {
    cat <<'USAGE'
Common options (environment default in brackets):
  --bin PATH            fastrpc_test binary [FASTRPC_TEST_BIN, else <bin-dir>/fastrpc_test]
  --bin-dir DIR         directory holding fastrpc_test [/usr/bin]
  --skel-dir DIR        DSP test skeleton base directory [FASTRPC_TEST_SKEL_DIR]
  --url URL             tarball with the test payload [FASTRPC_TEST_URL]
  --arch v68|v75        fastrpc_test -a value, empty keeps the client default
  --domains LIST        domain names, comma or space separated (adsp,cdsp,cdsp1,gdsp0), default: discovered
  --pd signed|unsigned|both   protection domain selection [both; Inventory uses signed]
  --timeout SEC         timeout of one fastrpc_test group [120]
  --deadline SEC        wall-clock budget of the whole run, no new group starts after it [600]
  --healthcheck-timeout SEC   timeout of fastrpc-healthcheck [15]
  --iterations N        Stability: iterations [3]
  --duration SEC        Stability: minimum run time, 0 = iterations only [0]
  --clients auto|N      Concurrency: simultaneous clients per domain and PD; auto sizes
                        each domain from its free FastRPC sessions [auto]
  --samples N           KPI: measured samples per group [3]
  --warmup N            KPI: discarded warm-up runs per group [1]
  --goal-max-seconds S  KPI: goal for the median group time, 0 = report only [0]
  --max-sunreclaim-growth-kb KB  Stability: slab growth goal over the run, 0 = report only [0]
  -h, --help            this text
USAGE
}

# ffs_is_uint VALUE: succeed for a non-empty decimal number.
ffs_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# ffs_defaults
# Set every option variable to its default, taking the documented environment
# overrides. Output: globals only.
ffs_defaults() {
    FFS_BIN="${FASTRPC_TEST_BIN:-}"
    FFS_BIN_DIR="${BIN_DIR:-/usr/bin}"
    FFS_SKEL_DIR="${FASTRPC_TEST_SKEL_DIR:-}"
    FFS_URL="${FASTRPC_TEST_URL:-}"
    FFS_ARCH=""
    FFS_DOMAINS=""
    FFS_PD="both"
    FFS_TIMEOUT=120
    FFS_DEADLINE=600
    FFS_HC_TIMEOUT=15
    FFS_ITERATIONS=3
    FFS_DURATION=0
    FFS_CLIENTS=auto
    FFS_SAMPLES=3
    FFS_WARMUP=1
    FFS_GOAL_S=0
    FFS_MAX_SLAB_KB=0
    FFS_ARG_ERR=""
    FFS_ARG_HELP=0
}

# ffs_parse_args ARG...
# Parse the common options. Returns 0 when valid, 1 with FFS_ARG_ERR set for an
# unknown option, a missing value or a malformed number; FFS_ARG_HELP=1 for -h.
ffs_parse_args() {
    ffs_defaults
    while [ "$#" -gt 0 ]; do
        fpa_opt="$1"
        case "$fpa_opt" in
            -h|--help)
                FFS_ARG_HELP=1
                return 0
                ;;
            --bin|--bin-dir|--skel-dir|--url|--arch|--domains|--pd|--timeout|--deadline|--healthcheck-timeout|--iterations|--duration|--clients|--samples|--warmup|--goal-max-seconds|--max-sunreclaim-growth-kb)
                if [ "$#" -lt 2 ]; then
                    FFS_ARG_ERR="option $fpa_opt needs a value"
                    return 1
                fi
                fpa_val="$2"
                shift 2
                ;;
            *)
                FFS_ARG_ERR="unknown option: $fpa_opt"
                return 1
                ;;
        esac
        case "$fpa_opt" in
            --bin) if [ -n "$fpa_val" ]; then FFS_BIN="$fpa_val"; fi ;;
            --bin-dir) if [ -n "$fpa_val" ]; then FFS_BIN_DIR="$fpa_val"; fi ;;
            --skel-dir) if [ -n "$fpa_val" ]; then FFS_SKEL_DIR="$fpa_val"; fi ;;
            --url) if [ -n "$fpa_val" ]; then FFS_URL="$fpa_val"; fi ;;
            --arch)
                case "$fpa_val" in
                    ''|v68|v75) FFS_ARCH="$fpa_val" ;;
                    *)
                        FFS_ARG_ERR="invalid --arch: $fpa_val (v68 or v75)"
                        return 1
                        ;;
                esac
                ;;
            --domains) FFS_DOMAINS="$(printf '%s' "$fpa_val" | tr ',' ' ')" ;;
            --pd)
                case "$fpa_val" in
                    signed|unsigned|both) FFS_PD="$fpa_val" ;;
                    *)
                        FFS_ARG_ERR="invalid --pd: $fpa_val (signed, unsigned or both)"
                        return 1
                        ;;
                esac
                ;;
            --clients)
                case "$fpa_val" in
                    ''|auto) FFS_CLIENTS=auto ;;
                    *)
                        if ! ffs_is_uint "$fpa_val" || [ "$fpa_val" -lt 1 ]; then
                            FFS_ARG_ERR="invalid value for --clients: '$fpa_val' (auto or a number of at least 1)"
                            return 1
                        fi
                        FFS_CLIENTS="$fpa_val"
                        ;;
                esac
                ;;
            *)
                if ! ffs_is_uint "$fpa_val"; then
                    FFS_ARG_ERR="invalid value for $fpa_opt: '$fpa_val' (decimal number)"
                    return 1
                fi
                case "$fpa_opt" in
                    --timeout|--deadline|--healthcheck-timeout|--iterations|--samples)
                        if [ "$fpa_val" -lt 1 ]; then
                            FFS_ARG_ERR="invalid value for $fpa_opt: $fpa_val (at least 1)"
                            return 1
                        fi
                        ;;
                esac
                case "$fpa_opt" in
                    --timeout) FFS_TIMEOUT="$fpa_val" ;;
                    --deadline) FFS_DEADLINE="$fpa_val" ;;
                    --healthcheck-timeout) FFS_HC_TIMEOUT="$fpa_val" ;;
                    --iterations) FFS_ITERATIONS="$fpa_val" ;;
                    --duration) FFS_DURATION="$fpa_val" ;;
                    --samples) FFS_SAMPLES="$fpa_val" ;;
                    --warmup) FFS_WARMUP="$fpa_val" ;;
                    --goal-max-seconds) FFS_GOAL_S="$fpa_val" ;;
                    --max-sunreclaim-growth-kb) FFS_MAX_SLAB_KB="$fpa_val" ;;
                esac
                ;;
        esac
    done
    return 0
}

# ffs_cleanup
# Result cleanup hook: stop background clients that are still running. The
# fastrpc_test process and its timeout watcher run below each ffs_exec
# subshell, so their descendants are saved first and stopped by PID and start
# time (TERM, then KILL after 1 s), then the number still alive is logged.
ffs_cleanup() {
    fc_saved=""
    if [ -n "${FFS_PIDS:-}" ]; then
        # shellcheck disable=SC2086 # FFS_PIDS is a list of numeric PIDs
        fc_saved="$(process_descendants $FFS_PIDS 2>/dev/null)" || fc_saved=""
    fi
    for fc_pid in ${FFS_PIDS:-}; do
        kill "$fc_pid" 2>/dev/null || true
    done
    if [ -n "$fc_saved" ]; then
        process_kill_saved TERM "$fc_saved"
        sleep 1
        process_kill_saved KILL "$fc_saved"
        log_info "[FFS] cleanup: stopped the client processes, $(process_saved_alive "$fc_saved") still alive"
    fi
    FFS_PIDS=""
    return 0
}

# ffs_install_traps
# Publish FAIL when the run is interrupted and stop background clients.
ffs_install_traps() {
    TEST_RESULT_CLEANUP=ffs_cleanup
    trap 'test_result_finish FAIL "interrupted by a signal before a verdict was reached"' HUP INT TERM
}

# ffs_seed_clock
# Seed the wall clock once before the first test step: LAVA boards boot at
# 1970 or at the image build date. ensure_reasonable_clock (RTC, then the
# kernel build time) and wait_for_time_sync (functestlib.sh) set it, so log
# stamps can be correlated with the job. Durations stay on ffs_now_ms, since
# NTP can still step the clock after this.
ffs_seed_clock() {
    log_info "[FFS] clock before seeding: $(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)"
    ensure_reasonable_clock || log_warn "[FFS] ensure_reasonable_clock could not set a plausible time"
    wait_for_time_sync || log_info "[FFS] time not synchronized, continuing with the seeded clock"
    log_info "[FFS] clock after seeding: $(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)"
}

# ffs_now_ms: monotonic milliseconds on stdout.
ffs_now_ms() {
    get_monotonic_ms 2>/dev/null || awk '{ printf "%d\n", $1 * 1000 }' /proc/uptime
}

# ffs_deadline_reached
# Succeed when the --deadline budget of the run is used up.
ffs_deadline_reached() {
    [ "${FFS_DEADLINE:-0}" -gt 0 ] || return 1
    fdr_now="$(ffs_now_ms)"
    [ $(( (fdr_now - FFS_START_MS) / 1000 )) -ge "$FFS_DEADLINE" ]
}

# ffs_find_binary
# Resolve the client binary into FFS_RUN_DIR and FFS_BIN_NAME. Returns 0 when
# found, 1 otherwise with FFS_MISSING_REASON naming the exact missing item and
# FFS_MISSING_CLASS the verdict (SKIP, or FAIL when the mapped package set of a
# host distribution could not provide it). When the default
# /usr/bin/fastrpc_test is missing and the run is root, the shared provider
# installs the distro's "fastrpc" package set (Runner/config/pkg_command_map.conf:
# fastrpc-support fastrpc-tests on Debian and Ubuntu); image-managed systems
# (Yocto) have no mapping and keep the image content.
ffs_find_binary() {
    FFS_MISSING_REASON=""
    FFS_MISSING_CLASS=SKIP
    if [ -n "$FFS_URL" ] && [ -z "$FFS_BIN" ]; then
        log_info "Fetching the test payload: $FFS_URL"
        if ! extract_tar_from_url "$FFS_URL"; then
            FFS_MISSING_REASON="FASTRPC_TEST_URL $FFS_URL could not be fetched or extracted"
            return 1
        fi
        FFS_BIN="$(find "${LOG_DIR:-.}" -type f -name fastrpc_test -print 2>/dev/null | head -n 1)"
        if [ -z "$FFS_BIN" ]; then
            FFS_MISSING_REASON="fastrpc_test is not part of the payload from FASTRPC_TEST_URL $FFS_URL"
            return 1
        fi
    fi
    if [ -z "$FFS_BIN" ]; then
        FFS_BIN="$FFS_BIN_DIR/fastrpc_test"
    fi
    if [ "$FFS_BIN" = /usr/bin/fastrpc_test ] && [ ! -x "$FFS_BIN" ] && [ "$(id -u 2>/dev/null)" = 0 ]; then
        if ! command -v pkg_ensure_host_distro_package_set_present >/dev/null 2>&1 &&
            [ -f "${TOOLS:-}/lib_pkg_provider.sh" ]; then
            # shellcheck disable=SC1091
            . "$TOOLS/lib_pkg_provider.sh"
        fi
        if command -v pkg_ensure_host_distro_package_set_present >/dev/null 2>&1; then
            log_info "[FFS] $FFS_BIN missing, step=package-recovery set=fastrpc (pkg_ensure_host_distro_package_set_present fastrpc)"
            pkg_ensure_host_distro_package_set_present fastrpc
            ffb_rc=$?
            log_info "[FFS] package-recovery set=fastrpc rc=$ffb_rc"
            case "$ffb_rc" in
                0)
                    if [ ! -x "$FFS_BIN" ]; then
                        FFS_MISSING_CLASS=FAIL
                        FFS_MISSING_REASON="the mapped FastRPC package set was installed but $FFS_BIN is still missing"
                        return 1
                    fi
                    ;;
                2)
                    FFS_MISSING_REASON="FASTRPC_TEST_BIN $FFS_BIN not found and this OS has no FastRPC package-set mapping (image-managed: the Yocto multimedia images ship it in fastrpc-tests; or use --bin, --bin-dir or --url)"
                    return 1
                    ;;
                *)
                    FFS_MISSING_CLASS=FAIL
                    FFS_MISSING_REASON="FASTRPC_TEST_BIN $FFS_BIN not found and installing the mapped FastRPC package set failed (rc=$ffb_rc)"
                    return 1
                    ;;
            esac
        fi
    fi
    if [ ! -f "$FFS_BIN" ] || [ ! -x "$FFS_BIN" ]; then
        FFS_MISSING_REASON="FASTRPC_TEST_BIN $FFS_BIN not found or not executable"
        return 1
    fi
    FFS_RUN_DIR="$(dirname "$FFS_BIN")"
    FFS_BIN_NAME="$(basename "$FFS_BIN")"
    return 0
}

# ffs_require_root
# Finish SKIP when not root: the FastRPC device nodes and dmesg need it.
ffs_require_root() {
    if [ "$(id -u 2>/dev/null)" != "0" ]; then
        test_result_finish SKIP "not root (uid $(id -u 2>/dev/null)), FastRPC endpoints and the kernel log need root"
    fi
}

# ffs_pd_name PD: signed or unsigned.
ffs_pd_name() {
    case "$1" in
        0) printf 'signed' ;;
        1) printf 'unsigned' ;;
        *) printf 'unknown' ;;
    esac
}

# ffs_accept_unverified_build_id TSV
# fastrpc-healthcheck reports an online domain as unsupported when it cannot
# read the DSP firmware or shell build ID (offload_block_reason() in quic/fastrpc
# test/fastrpc_healthcheck.c: no "CRMBuild" string in the firmware file). That
# is missing provenance metadata, not a refused offload, so the domain stays
# eligible and the call tests decide. A firmware/shell build mismatch, an
# offline DSP and missing modules or libraries keep it excluded. Rewrites the
# support column of those records of the parsed healthcheck TSV to "yes" and
# logs each one. Returns 0.
ffs_accept_unverified_build_id() {
    [ -s "$1" ] || return 0
    fau_tmp="$1.accept"
    awk -F '\t' -v OFS='\t' -v logf="$fau_tmp.log" '
        $2 == "online" && $5 != "yes" &&
        ($6 == "Missing firmware build ID" || $6 == "Missing shell build ID") {
            print "[FFS] healthcheck marked " $1 " unsupported only for \"" $6 "\" (build provenance, not an offload refusal); keeping it eligible, the call tests decide" > logf
            $5 = "yes"
        }
        { print }
    ' "$1" >"$fau_tmp" || {
        rm -f "$fau_tmp" "$fau_tmp.log"
        return 0
    }
    if [ -s "$fau_tmp.log" ]; then
        while IFS= read -r fau_line; do
            log_warn "$fau_line"
        done <"$fau_tmp.log"
    fi
    mv "$fau_tmp" "$1"
    rm -f "$fau_tmp.log"
}

# ffs_discover
# Select the runnable domain and PD combinations into FFS_COMBOS (one
# "domain_id:pd" word each) and the not runnable ones into FFS_NOT_RUNNABLE
# (one "name: reason" line each). Uses the shared lib_fastrpc.sh discovery.
ffs_discover() {
    CLI_DOMAIN=""
    CLI_DOMAIN_NAME=""
    UNSIGNED_PD_FLAG=0
    DOMAIN_MODE="all-supported"
    VERBOSE=0
    export CLI_DOMAIN CLI_DOMAIN_NAME UNSIGNED_PD_FLAG VERBOSE
    case "$FFS_PD" in
        signed) PD_MODE="signed-only" ;;
        unsigned) PD_MODE="unsigned-only" ;;
        *) PD_MODE="both" ;;
    esac
    FFS_COMBOS=""
    FFS_NOT_RUNNABLE=""
    FFS_DOMAIN_LIST=""

    ensure_usr_lib_dsp_symlinks
    fd_hc_log="$FFS_OUT/fastrpc_healthcheck.log"
    FASTRPC_HEALTHCHECK_TSV="$FFS_OUT/fastrpc_healthcheck.tsv"
    export FASTRPC_HEALTHCHECK_TSV
    fastrpc_capture_healthcheck "$fd_hc_log" "$FFS_HC_TIMEOUT"
    fd_hc_rc=$?
    case "$fd_hc_rc" in
        0)
            if fastrpc_parse_healthcheck "$fd_hc_log" "$FASTRPC_HEALTHCHECK_TSV"; then
                export FASTRPC_HEALTHCHECK_DSP_LIB_DIR
                FFS_CAPABILITY_SOURCE="fastrpc-healthcheck"
                fastrpc_log_healthcheck_records
                ffs_accept_unverified_build_id "$FASTRPC_HEALTHCHECK_TSV"
            else
                rm -f "$FASTRPC_HEALTHCHECK_TSV"
                test_result_finish FAIL "fastrpc-healthcheck produced malformed output: $FASTRPC_HEALTHCHECK_PARSE_ERROR"
            fi
            ;;
        2)
            rm -f "$FASTRPC_HEALTHCHECK_TSV"
            FFS_CAPABILITY_SOURCE="runtime-fallback"
            log_info "[FFS] fastrpc-healthcheck not installed, using remoteproc and endpoint discovery"
            ;;
        *)
            rm -f "$FASTRPC_HEALTHCHECK_TSV"
            test_result_finish FAIL "fastrpc-healthcheck execution failed, see $fd_hc_log"
            ;;
    esac

    if [ -n "$FFS_SKEL_DIR" ]; then
        if [ ! -d "$FFS_SKEL_DIR" ]; then
            test_result_finish SKIP "FASTRPC_TEST_SKEL_DIR $FFS_SKEL_DIR not found"
        fi
        FASTRPC_SKEL_BASE="$FFS_SKEL_DIR"
        export FASTRPC_SKEL_BASE
    fi
    FASTRPC_UNSIGNED_PD=0
    fastrpc_setup_runtime_layout

    fd_explicit=0
    if [ -n "$FFS_DOMAINS" ]; then
        fd_explicit=1
        for fd_n in $FFS_DOMAINS; do
            fd_id="$(name_to_domain "$fd_n")"
            if [ -z "$fd_id" ]; then
                test_result_finish FAIL "invalid domain name '$fd_n', valid: adsp cdsp cdsp1 gdsp0 (see fastrpc_domain_table)"
            fi
            FFS_DOMAIN_LIST="$(append_unique "$FFS_DOMAIN_LIST" "$fd_id")"
        done
    else
        FFS_DOMAIN_LIST="$(discover_supported_domains)"
    fi
    if [ -z "$FFS_DOMAIN_LIST" ]; then
        test_result_finish SKIP "no FastRPC domain discovered (no ready remoteproc with a FastRPC endpoint), source=$FFS_CAPABILITY_SOURCE"
    fi

    for fd_d in $FFS_DOMAIN_LIST; do
        fd_name="$(domain_to_name "$fd_d")"
        fd_label="$(domain_to_endpoint_label "$fd_d")"
        if ! fastrpc_domain_ready "$fd_d"; then
            FFS_NOT_RUNNABLE="${FFS_NOT_RUNNABLE}${fd_name}: remoteproc not running or not ready
"
            continue
        fi
        if ! fastrpc_domain_endpoint_available "$fd_d"; then
            FFS_NOT_RUNNABLE="${FFS_NOT_RUNNABLE}${fd_name}: endpoint /dev/fastrpc-${fd_label}[-secure] absent
"
            continue
        fi
        if [ -z "$(fastrpc_domain_system_library_path "$fd_d" || true)" ]; then
            FFS_NOT_RUNNABLE="${FFS_NOT_RUNNABLE}${fd_name}: runtime library $(fastrpc_domain_field "$fd_d" 7) missing, checked=$FASTRPC_LIB_SYS_DIRS_CHECKED
"
            continue
        fi
        fd_pds="$(effective_pds_for_domain "$fd_d")"
        if [ -z "$fd_pds" ]; then
            FFS_NOT_RUNNABLE="${FFS_NOT_RUNNABLE}${fd_name}: requested PD ($FFS_PD) not supported, supported=$(domain_supported_pds "$fd_d")
"
            continue
        fi
        for fd_pd in $fd_pds; do
            FFS_COMBOS="$FFS_COMBOS ${fd_d}:${fd_pd}"
        done
    done
    if [ "$fd_explicit" -eq 1 ] || [ -n "$FFS_NOT_RUNNABLE" ]; then
        printf '%s' "$FFS_NOT_RUNNABLE" | while IFS= read -r fd_line; do
            [ -n "$fd_line" ] && log_skip "[FFS] not runnable: $fd_line"
        done
    fi
    return 0
}

# ffs_prepare TESTNAME
# Common start of a suite that drives real domains: root, output directory,
# binary, runtime layout, discovery, artifact check. Finishes SKIP with the
# exact missing item when the suite cannot run. Sets FFS_OUT, FFS_COMBOS.
ffs_prepare() {
    ffs_install_traps
    ffs_seed_clock
    FFS_START_MS="$(ffs_now_ms)"
    if ! ffs_find_binary; then
        test_result_finish "$FFS_MISSING_CLASS" "$FFS_MISSING_REASON"
    fi
    ffs_require_root
    FFS_OUT="$(test_create_run_directory "$PWD/results/$1")" || test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$1"
    log_info "[FFS] target: $(uname -a 2>/dev/null)"
    log_info "[FFS] client: $FFS_BIN ($(ls -l "$FFS_BIN" 2>/dev/null)) timeout=${FFS_TIMEOUT}s deadline=${FFS_DEADLINE}s pd=$FFS_PD arch=${FFS_ARCH:-default}"
    ffs_discover
    if [ -z "$FFS_COMBOS" ]; then
        test_result_finish SKIP "no domain is runnable: $(printf '%s' "$FFS_NOT_RUNNABLE" | tr '\n' ';')"
    fi
    if ! fastrpc_validate_runtime_artifacts; then
        test_result_finish SKIP "FastRPC test artifacts incomplete: $FASTRPC_ARTIFACT_ERROR (test skeletons via FASTRPC_TEST_SKEL_DIR)"
    fi
    log_info "[FFS] combinations:$FFS_COMBOS"
}

# ffs_combo_tag COMBO: "ADSP_signed" from "0:0".
ffs_combo_tag() {
    printf '%s_%s' "$(domain_to_name "${1%%:*}")" "$(ffs_pd_name "${1##*:}")"
}

# ffs_exec DOMAIN PD LOG RCFILE
# Run the full test list once, bounded by FFS_TIMEOUT, output to LOG and the
# exit status to RCFILE. Safe to run in the background: it gives the timeout
# watchdog a private TMPDIR.
ffs_exec() {
    fe_dom="$1"
    fe_pd="$2"
    fe_log="$3"
    fe_rcf="$4"
    (
        TMPDIR="$fe_log.tmp"
        mkdir -p "$TMPDIR" 2>/dev/null || true
        export TMPDIR
        set -- -d "$fe_dom" -t linux -U "$fe_pd"
        [ -n "$FFS_ARCH" ] && set -- "$@" -a "$FFS_ARCH"
        cd "$FFS_RUN_DIR" || exit 127
        diag_run_with_timeout "$FFS_TIMEOUT" "./$FFS_BIN_NAME" "$@"
    ) >"$fe_log" 2>&1
    printf '%s\n' "$?" >"$fe_rcf"
}

# ffs_parse_tests LOG OUT: write "name STATUS" for every result line of LOG.
ffs_parse_tests() {
    awk '/^\[(PASS|FAIL|SKIP)\]/ {
        st = substr($1, 2, length($1) - 2)
        print $2, st
    }' "$1" >"$2"
}

# ffs_judge TAG DOMAIN LOG RC
# Judge one finished group from its output and exit status. Sets FFS_VERDICT
# (PASS, FAIL, SKIP), FFS_REASON, FFS_N_PASS/FAIL/SKIP (result lines) and
# FFS_TESTS (file with "name STATUS" lines). Prints the per-test table.
ffs_judge() {
    fj_tag="$1"
    fj_dom="$2"
    fj_log="$3"
    fj_rc="$4"
    FFS_TESTS="$fj_log.tests"
    FFS_VERDICT=PASS
    FFS_REASON=""
    ffs_parse_tests "$fj_log" "$FFS_TESTS"
    FFS_N_PASS=$(grep -c ' PASS$' "$FFS_TESTS" 2>/dev/null) || FFS_N_PASS=0
    FFS_N_FAIL=$(grep -c ' FAIL$' "$FFS_TESTS" 2>/dev/null) || FFS_N_FAIL=0
    FFS_N_SKIP=$(grep -c ' SKIP$' "$FFS_TESTS" 2>/dev/null) || FFS_N_SKIP=0
    fj_lines=$((FFS_N_PASS + FFS_N_FAIL + FFS_N_SKIP))
    fj_counts="$(extract_test_summary_counts "$fj_log")"
    fj_total="${fj_counts%%:*}"
    fj_rest="${fj_counts#*:}"
    fj_spass="${fj_rest%%:*}"
    fj_rest="${fj_rest#*:}"
    fj_sfail="${fj_rest%%:*}"
    fj_sskip="${fj_rest#*:}"
    log_info "[FFS-GROUP] $fj_tag rc=$fj_rc result_lines=$fj_lines (pass=$FFS_N_PASS fail=$FFS_N_FAIL skip=$FFS_N_SKIP) summary total=$fj_total passed=$fj_spass failed=$fj_sfail skipped=$fj_sskip"
    while IFS=' ' read -r fj_name fj_st; do
        [ -n "$fj_name" ] && log_info "[FFS-TEST] $fj_tag $fj_name $fj_st"
    done <"$FFS_TESTS"

    if [ "$fj_rc" = "124" ]; then
        FFS_VERDICT=FAIL
        FFS_REASON="$fj_tag timed out after ${FFS_TIMEOUT}s (hang), $fj_lines test result lines seen before the timeout"
    elif fj_why="$(fastrpc_invocation_domain_unsupported_reason "$fj_log" "$fj_dom")"; then
        FFS_VERDICT=FAIL
        FFS_REASON="$fj_tag: domain $fj_dom is not supported by the installed fastrpc_test ($fj_why)"
    elif [ "$FFS_N_FAIL" -gt 0 ] || [ "$fj_sfail" -gt 0 ]; then
        FFS_VERDICT=FAIL
        FFS_REASON="$fj_tag: failing test(s): $(grep ' FAIL$' "$FFS_TESTS" | awk '{ printf "%s ", $1 }') (rc=$fj_rc)"
    elif fj_load="$(grep -E "Error loading |Symbol 'run_test' not found" "$fj_log" 2>/dev/null | head -n 5)" && [ -n "$fj_load" ]; then
        FFS_VERDICT=FAIL
        FFS_REASON="$fj_tag: test library failed to load, its tests did not run: $(printf '%s' "$fj_load" | tr '\n' ';')"
    elif [ "$fj_total" -gt 0 ] && [ "$fj_total" -ne "$fj_lines" ]; then
        FFS_VERDICT=FAIL
        FFS_REASON="$fj_tag: summary reports $fj_total tests but $fj_lines result lines were printed"
    elif [ "$fj_total" -gt 0 ] && { [ "$fj_spass" -ne "$FFS_N_PASS" ] || [ "$fj_sskip" -ne "$FFS_N_SKIP" ]; }; then
        FFS_VERDICT=FAIL
        FFS_REASON="$fj_tag: summary passed/skipped $fj_spass/$fj_sskip differ from the result lines $FFS_N_PASS/$FFS_N_SKIP"
    elif [ "$fj_rc" = "0" ]; then
        if [ "$fj_total" -eq 0 ] || [ "$FFS_N_PASS" -eq 0 ]; then
            FFS_VERDICT=FAIL
            FFS_REASON="$fj_tag: exit 0 without any passed test (total=$fj_total passed=$FFS_N_PASS)"
        elif ! fastrpc_log_reports_success "$fj_log"; then
            FFS_VERDICT=FAIL
            FFS_REASON="$fj_tag: exit 0 but no 'All applicable tests PASSED' line"
        else
            FFS_REASON="$fj_tag: $FFS_N_PASS passed, $FFS_N_SKIP not applicable"
        fi
    elif [ "$fj_total" -gt 0 ] && [ "$FFS_N_PASS" -eq 0 ] && [ "$FFS_N_SKIP" -eq "$fj_total" ] &&
         [ "$fj_rc" = "255" ] && grep -q 'All tests were skipped' "$fj_log"; then
        FFS_VERDICT=SKIP
        FFS_REASON="$fj_tag: all $fj_total tests report not applicable to this hardware"
    else
        FFS_VERDICT=FAIL
        FFS_REASON="$fj_tag: fastrpc_test exited $fj_rc (total=$fj_total passed=$FFS_N_PASS), no test summary or failing exit"
    fi
    if [ "$FFS_VERDICT" = FAIL ]; then
        log_fail "[FFS] $FFS_REASON"
        log_info "[FFS] output tail of $fj_tag (last 40 lines of $fj_log):"
        tail -n 40 "$fj_log" 2>/dev/null | while IFS= read -r fj_l; do
            printf '[FFS-OUT] %s\n' "$fj_l"
        done
    fi
}

# Kernel window rules of ffs_window_check: a DSP crash or recovery line, an SMMU
# stream the SMMU blocked or faulted (arm-smmu "Blocked unknown Stream ID",
# "Unhandled context fault": a DSP access through a compute-cb stream that the
# DT does not map), and the modules whose fault blocks kernel_fault_report counts.
FFS_CRASH_ERE='remoteproc[0-9]*: .*(crash detected|recovering|fatal error|handling crash)'
FFS_SMMU_ERE='arm-smmu [^ ]*: (Blocked unknown Stream ID|Unhandled context fault)'
FFS_FAULT_MODULES='fastrpc|adsprpc|cdsprpc|sdsprpc|remoteproc|rproc|q6v5|arm-smmu|qcom_iommu|apps_smmu'

# ffs_window_open: start the kernel log window of a group or a concurrent set.
ffs_window_open() {
    FFS_MARK="$(kernel_log_mark 2>/dev/null)" || FFS_MARK=""
}

# ffs_domain_state DOMAIN: remoteproc state of the domain, empty when unknown.
ffs_domain_state() {
    fds_rec="$(fastrpc_remoteproc_domain_state "$1" 2>/dev/null)" || fds_rec=""
    printf '%s' "${fds_rec%%|*}"
}

# ffs_window_check TAG DIR DOMAIN...
# Check the kernel log since ffs_window_open and the domain remoteprocs.
# Returns 0 clean, 1 fault, crash or remoteproc not running, 2 not verifiable.
# FFS_KERN_REASON holds the console reason.
ffs_window_check() {
    fw_tag="$1"
    fw_dir="$2"
    shift 2
    FFS_KERN_REASON=""
    mkdir -p "$fw_dir" 2>/dev/null || true
    for fw_d in "$@"; do
        fw_state="$(ffs_domain_state "$fw_d")"
        log_info "[FFS-RPROC] $fw_tag domain=$(domain_to_name "$fw_d") state=${fw_state:-unknown}"
        if ! fastrpc_remoteproc_state_up "$fw_state"; then
            FFS_KERN_REASON="$fw_tag: $(domain_to_name "$fw_d") remoteproc state is '${fw_state:-unknown}' after the group, expected running or attached"
            return 1
        fi
    done
    if [ -z "$FFS_MARK" ] || ! kernel_log_since "$FFS_MARK" "$fw_dir/dmesg-delta.log"; then
        FFS_KERN_REASON="$fw_tag: kernel log window unavailable, a clean log cannot be claimed"
        return 2
    fi
    fw_lines="$(wc -l <"$fw_dir/dmesg-delta.log" 2>/dev/null)" || fw_lines=0
    log_info "[FFS-KLOG] $fw_tag window=$KERNEL_LOG_SINCE_STATUS lines=$fw_lines"
    log_info "[FFS-SCAN] $fw_tag source=kernel log since the group start ($fw_dir/dmesg-delta.log) lines=$fw_lines reported-not-judged='(fastrpc|compute-cb@) and (error|fail|No session available)' counted-crash='$FFS_CRASH_ERE' counted-smmu='$FFS_SMMU_ERE' counted-fault=kernel_fault_report modules '$FFS_FAULT_MODULES'"
    # FastRPC driver error lines (compute-cb unmap errors, session refusals) are
    # printed as evidence, not judged: "unmmap pt ... ERROR" is logged in nearly
    # every job, passing or failing (meta-qcom#3312), and a refused session
    # already fails the client, which ffs_judge reports.
    fw_kerr="$(grep -E 'fastrpc|compute-cb@' "$fw_dir/dmesg-delta.log" 2>/dev/null | grep -E -i 'error|fail|No session available')" || fw_kerr=""
    if [ -n "$fw_kerr" ]; then
        log_info "[FFS-KERR] $fw_tag FastRPC driver error lines=$(printf '%s\n' "$fw_kerr" | awk 'END { print NR }') (reported, not judged; first 10 below)"
        printf '%s\n' "$fw_kerr" | head -n 10 | while IFS= read -r fw_l; do
            printf '[FFS-KERR] %s\n' "$fw_l"
        done
    fi
    fw_nkerr=0
    if [ -n "$fw_kerr" ]; then
        fw_nkerr="$(printf '%s\n' "$fw_kerr" | awk 'END { print NR }')"
    fi
    fw_crash="$(grep -E "$FFS_CRASH_ERE" "$fw_dir/dmesg-delta.log" 2>/dev/null)" || fw_crash=""
    if [ -n "$fw_crash" ]; then
        printf '%s\n' "$fw_crash" | head -n 10 | while IFS= read -r fw_l; do
            printf '[FFS-CRASH] counted (rule: DSP crash or recovery) %s\n' "$fw_l"
        done
        log_info "[FFS-SCAN] $fw_tag summary collected=$fw_lines reported-not-judged=$fw_nkerr counted-crash=$(printf '%s\n' "$fw_crash" | awk 'END { print NR }')"
        FFS_KERN_REASON="$fw_tag: a DSP crash or recovery was logged during the group, first: $(printf '%s\n' "$fw_crash" | head -n 1)"
        return 1
    fi
    fw_smmu="$(grep -E "$FFS_SMMU_ERE" "$fw_dir/dmesg-delta.log" 2>/dev/null)" || fw_smmu=""
    if [ -n "$fw_smmu" ]; then
        printf '%s\n' "$fw_smmu" | head -n 10 | while IFS= read -r fw_l; do
            printf '[FFS-SMMU] counted (rule: SMMU blocked or faulted stream) %s\n' "$fw_l"
        done
        log_info "[FFS-SCAN] $fw_tag summary collected=$fw_lines reported-not-judged=$fw_nkerr counted-crash=0 counted-smmu=$(printf '%s\n' "$fw_smmu" | awk 'END { print NR }')"
        FFS_KERN_REASON="$fw_tag: the SMMU blocked or faulted a stream during the group, first: $(printf '%s\n' "$fw_smmu" | head -n 1)"
        return 1
    fi
    if kernel_fault_report "$fw_dir/dmesg-delta.log" "$FFS_FAULT_MODULES" "$fw_dir" "FastRPC group $fw_tag"; then
        fw_first="$(head -n 1 "$fw_dir/kernel-faults.log" 2>/dev/null)"
        log_info "[FFS-SCAN] $fw_tag summary collected=$fw_lines reported-not-judged=$fw_nkerr counted-crash=0 counted-fault=yes"
        FFS_KERN_REASON="$fw_tag: kernel fault attributed to FastRPC, remoteproc or SMMU during the group, first: $fw_first"
        return 1
    elif [ "$?" -eq 2 ]; then
        FFS_KERN_REASON="$fw_tag: kernel fault scan could not read the window"
        return 2
    fi
    log_info "[FFS-SCAN] $fw_tag summary collected=$fw_lines reported-not-judged=$fw_nkerr counted-crash=0 counted-fault=0"
    return 0
}

# ffs_apply_kernel TAG KRC
# Fold the kernel check result into FFS_VERDICT: a fault or crash is FAIL, an
# unverifiable window turns a PASS into SKIP, a FAIL stays FAIL.
ffs_apply_kernel() {
    case "$2" in
        0) ;;
        1)
            FFS_VERDICT=FAIL
            FFS_REASON="${FFS_REASON:+$FFS_REASON; }$FFS_KERN_REASON"
            log_fail "[FFS] $FFS_KERN_REASON"
            ;;
        *)
            log_warn "[FFS] $FFS_KERN_REASON"
            if [ "$FFS_VERDICT" = PASS ]; then
                FFS_VERDICT=SKIP
                FFS_REASON="$FFS_KERN_REASON"
            fi
            ;;
    esac
}

# ffs_run_group COMBO TAGSUFFIX
# Run one domain and PD group end to end: window, execute, judge, kernel and
# remoteproc check. Sets FFS_VERDICT, FFS_REASON, FFS_TAG, FFS_ELAPSED_MS,
# FFS_LOG, FFS_TESTS and the counters of ffs_judge.
ffs_run_group() {
    fg_combo="$1"
    fg_dom="${fg_combo%%:*}"
    fg_pd="${fg_combo##*:}"
    FFS_TAG="$(ffs_combo_tag "$fg_combo")${2:+_$2}"
    fg_dir="$FFS_OUT/$FFS_TAG"
    mkdir -p "$fg_dir" 2>/dev/null || true
    FFS_LOG="$fg_dir/fastrpc_test.log"
    log_info "[FFS] step=run group=$FFS_TAG cmd=./$FFS_BIN_NAME -d $fg_dom -t linux -U $fg_pd${FFS_ARCH:+ -a $FFS_ARCH} timeout=${FFS_TIMEOUT}s"
    ffs_window_open
    fg_t0="$(ffs_now_ms)"
    ffs_exec "$fg_dom" "$fg_pd" "$FFS_LOG" "$fg_dir/rc"
    fg_t1="$(ffs_now_ms)"
    FFS_ELAPSED_MS=$((fg_t1 - fg_t0))
    fg_rc="$(cat "$fg_dir/rc" 2>/dev/null)"
    ffs_judge "$FFS_TAG" "$fg_dom" "$FFS_LOG" "${fg_rc:-1}"
    ffs_window_check "$FFS_TAG" "$fg_dir" "$fg_dom"
    ffs_apply_kernel "$FFS_TAG" "$?"
    log_info "[FFS] group=$FFS_TAG verdict=$FFS_VERDICT elapsed_ms=$FFS_ELAPSED_MS reason=$FFS_REASON"
}

# ffs_session_rejected LOG DMESG DOMAIN_ID
# 0 when the client could not open a FastRPC device session and the kernel
# refused one on the client's own channel in the window: the client printed
# "ERROR 0x72: Unable to create FastRPC session" (AEE_ECONNREFUSED, returned
# by libadsprpc fastrpc_session_open when open_device_node fails) and DMESG
# has "<rproc>...: No session available" (fastrpc_device_open, -EBUSY when
# fastrpc_session_alloc finds every session of the channel used) with the
# rproc prefix of DOMAIN_ID. A DSP-side error code (0x800004xx) or a refusal
# on another channel is not a session refusal of this client.
ffs_session_rejected() {
    grep -q 'ERROR 0x72: Unable to create FastRPC session' "$1" 2>/dev/null || return 1
    fsr_pref="$(ffs_domain_rproc "$3")"
    [ -n "$fsr_pref" ] || return 1
    grep -F "$fsr_pref" "$2" 2>/dev/null | grep -q 'No session available'
}

# ffs_domain_rproc DOMAIN_ID
# Print the remoteproc device name ("26300000.remoteproc") whose FastRPC
# channel serves DOMAIN_ID: the compute-cb platform devices of the channel are
# named "<rproc>:glink-edge:fastrpc:compute-cb@N" and their DT parent label is
# the domain label. Empty when no such device exists.
ffs_domain_rproc() {
    fdr_label="$(domain_to_endpoint_label "$1")"
    [ -n "$fdr_label" ] || return 0
    for fdr_dev in /sys/bus/platform/devices/*compute-cb@*; do
        [ -r "$fdr_dev/of_node/../label" ] || continue
        if [ "$(tr -d '\000' <"$fdr_dev/of_node/../label" 2>/dev/null)" = "$fdr_label" ]; then
            fdr_name="${fdr_dev##*/}"
            printf '%s\n' "${fdr_name%%:*}"
            return 0
        fi
    done
    return 0
}

# ffs_domain_sessions DOMAIN_ID
# Print "<sessions> <busy> <cbs> <bound>" for the FastRPC channel of DOMAIN_ID,
# from the driver of the running kernel (drivers/misc/fastrpc.c):
# fastrpc_cb_init adds one session per probed qcom,fastrpc-compute-cb child of
# the channel node, up to FASTRPC_MAX_SESSIONS (14), and fastrpc_rpmsg_probe
# then copies the last ADSP session FASTRPC_DUP_SESSIONS (4) times, within the
# same limit. cbs: compute-cb platform devices whose DT parent label is the
# domain label; bound: those bound to the driver (a session exists only for
# a probed CB). busy: open descriptors of /dev/fastrpc-<label> and
# /dev/fastrpc-<label>-secure held by running processes, since
# fastrpc_device_open takes one session per open (secure and non-secure nodes
# share the channel's sessions). Returns 0, or 2 when no compute-cb device of
# the label exists (capacity not readable).
ffs_domain_sessions() {
    fdsn_label="$(domain_to_endpoint_label "$1")"
    [ -n "$fdsn_label" ] || return 2
    fdsn_n=0
    fdsn_b=0
    for fdsn_dev in /sys/bus/platform/devices/*compute-cb@*; do
        [ -r "$fdsn_dev/of_node/../label" ] || continue
        fdsn_l="$(tr -d '\000' <"$fdsn_dev/of_node/../label" 2>/dev/null)"
        if [ "$fdsn_l" = "$fdsn_label" ]; then
            fdsn_n=$((fdsn_n + 1))
            if [ -e "$fdsn_dev/driver" ]; then
                fdsn_b=$((fdsn_b + 1))
            fi
        fi
    done
    [ "$fdsn_n" -gt 0 ] || return 2
    fdsn_s="$fdsn_b"
    if [ "$1" = 0 ] && [ "$fdsn_s" -gt 0 ]; then
        fdsn_s=$((fdsn_s + 4))
    fi
    if [ "$fdsn_s" -gt 14 ]; then
        fdsn_s=14
    fi
    # shellcheck disable=SC2012 # ls -l prints the fd link targets in one process on GNU and BusyBox
    fdsn_busy="$(ls -l /proc/[0-9]*/fd 2>/dev/null | awk -v n="/dev/fastrpc-$fdsn_label" '$NF == n || $NF == n "-secure" { c++ } END { print c + 0 }')"
    ffs_is_uint "$fdsn_busy" || fdsn_busy=0
    printf '%s %s %s %s\n' "$fdsn_s" "$fdsn_busy" "$fdsn_n" "$fdsn_b"
}

# ffs_record VERDICT REASON: record one group verdict in the result counters.
ffs_record() {
    test_result_record "$1" "$2"
}

# ffs_median FILE: median of the numbers one per line in FILE (integers).
ffs_median() {
    sort -n "$1" | awk '{ v[NR] = $1 } END {
        if (NR == 0) { print 0; exit }
        if (NR % 2) print v[(NR + 1) / 2]
        else printf "%d\n", (v[NR / 2] + v[NR / 2 + 1]) / 2
    }'
}

# ffs_test_lib_dirs: directories of the discovered test libraries, one per line.
# The list is printed with a trailing newline: read fails on an unterminated last line.
ffs_test_lib_dirs() {
    printf '%s\n' "${FASTRPC_RESOLVED_LIB_TEST_PATH:-}" | tr ':' '\n' | while IFS= read -r fl_d; do
        [ -n "$fl_d" ] && [ -d "$fl_d" ] && printf '%s\n' "$fl_d"
    done
}

# ffs_inventory_check TAG LOG TESTS DIRS_FILE
# Cross-check a finished group against the test library directory: every
# reported test is a file there, none is reported twice, and when exactly one
# directory holds test libraries every regular *.so* file there is either
# reported or named by a load error. Prints findings; returns 0 consistent,
# 1 inconsistent (FFS_INV_REASON set), 2 nothing to compare.
ffs_inventory_check() {
    fi_tag="$1"
    fi_log="$2"
    fi_tests="$3"
    fi_dirs="$4"
    FFS_INV_REASON=""
    fi_ndirs=0
    fi_dir=""
    while IFS= read -r fi_d; do
        [ -n "$fi_d" ] || continue
        if find "$fi_d" -maxdepth 1 \( -type f -o -type l \) -name '*.so*' 2>/dev/null | grep -q .; then
            fi_ndirs=$((fi_ndirs + 1))
            fi_dir="$fi_d"
        fi
    done <"$fi_dirs"
    if [ "$fi_ndirs" -eq 0 ]; then
        FFS_INV_REASON="no test library directory with *.so files is known"
        return 2
    fi
    fi_bad=""
    fi_dup="$(awk '{ print $1 }' "$fi_tests" | sort | uniq -d | tr '\n' ' ')"
    [ -z "$fi_dup" ] || fi_bad="$fi_bad duplicate result lines: $fi_dup;"
    while IFS=' ' read -r fi_n fi_s; do
        [ -n "$fi_n" ] || continue
        fi_found=0
        while IFS= read -r fi_d; do
            [ -n "$fi_d" ] && [ -f "$fi_d/$fi_n" ] && fi_found=1
        done <"$fi_dirs"
        [ "$fi_found" -eq 1 ] || fi_bad="$fi_bad reported test $fi_n is in no test library directory;"
    done <"$fi_tests"
    fi_unused=""
    if [ "$fi_ndirs" -eq 1 ]; then
        for fi_f in "$fi_dir"/*.so*; do
            if [ ! -f "$fi_f" ]; then
                continue
            fi
            # fastrpc_test scans only regular files (d_type DT_REG), so a
            # symlink (libx.so -> libx.so.1.0) is never a test of the client
            if [ -L "$fi_f" ]; then
                continue
            fi
            fi_b="$(basename "$fi_f")"
            if grep -q "^$fi_b " "$fi_tests"; then
                continue
            fi
            if grep -F -q "$fi_b" "$fi_log"; then
                log_info "[FFS-INV] $fi_tag $fi_b not run, the client logged a load problem for it"
                continue
            fi
            fi_unused="$fi_unused $fi_b"
        done
        [ -z "$fi_unused" ] || fi_bad="$fi_bad test libraries present but neither run nor reported:$fi_unused;"
    else
        log_info "[FFS-INV] $fi_tag $fi_ndirs directories hold test libraries, directory completeness not compared"
    fi
    if [ -n "$fi_bad" ]; then
        FFS_INV_REASON="$fi_tag:$fi_bad"
        return 1
    fi
    return 0
}
