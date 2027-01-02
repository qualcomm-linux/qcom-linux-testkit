#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC FARF runtime logging: per runnable DSP domain and PD, compare a
# fastrpc_test run without a .farf file against a run with the file placed in
# a temporary directory prepended to the DSP library paths, then remove the
# file and require the DSP messages to stop.

INVOCATION_CWD="$PWD"

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"

while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done

if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_diag.sh"

SUITE_NAME="FastRPC_FARF_Runtime_Logging"
TESTNAME="$SUITE_NAME"

# --- Tunables (env or CLI) -------------------------------------------------
DOMAIN_NAME="${DOMAIN_NAME:-}"            # empty: every runnable domain
PD_MODE="${PD_MODE:-both}"                # both|signed-only|unsigned-only
BIN_DIR="${BIN_DIR:-/usr/bin}"            # directory containing fastrpc_test
TIMEOUT="${TIMEOUT:-120}"                 # per fastrpc_test run (s)
SETTLE="${SETTLE:-2}"                     # delay for daemon logs to flush (s)
FARF_NAME="${FARF_NAME:-fastrpc_test.farf}"
FARF_CONTENT="${FARF_CONTENT:-0x1f}"      # runtime mask, all levels
# DSP-originated lines only. The library relays DSP text (adspmsgd, quic/fastrpc
# src/adspmsgd.c readMessage, logged as "adsprpc:<DSP text>") and the DSP text
# starts with its domain: ADSP, CDSP, CDSP1, GDSP0, GPDSP0 ... Newer DSP images
# put id fields first ("adsprpc:380081:285:  ADSP:[DS]: ..."), older ones such
# as the QCS6490 DSPs put the domain first ("adsprpc:ADSP:fastrpc_uprocess.c:
# ..."). The second alternative is a DSP source file right after the prefix,
# with no domain: the legacy adspmsgd printf format ("adsprpc: hap_example.c:
# 77:0x1a: ...") and the Shikra CDSP format ("adsprpc:fastrpc_uprocess.c:
# <line>:<id>:<id>: ..."). Host library lines, such as the fastrpc_mem.c and
# apps_mem_imp.c remote_munmap errors, name an absolute source path
# (/usr/src/debug/fastrpc/...) that the file name class does not match. They
# vary from run to run, so counting every new line made the after-removal
# check FAIL intermittently.
FARF_PATTERN="${FARF_PATTERN:-adsprpc:([^ ]*[ :] *)?[A-Z]*DSP[0-9]*:|adsprpc: ?[A-Za-z_0-9.]+\.c:[0-9]+:}"
DEADLINE="${DEADLINE:-600}"               # whole-run budget (s), must stay under the CI limit
# host-side library lines about the farf config itself, not DSP messages
HOST_EXCLUDE="${HOST_EXCLUDE:-log_config|Config file|Setting log mask|Couldn.t find file|Invalid FARF|apps_std|fastrpc_apps_user|listener|rpcmem|fastrpc_test\\.c|fastrpc_config|mod_table|remotectl|adsp_current_process}"

usage() {
    cat >&2 <<EOF
Usage: $0 [options]
  --domain-name NAME   Test one domain, e.g. adsp, cdsp, gdsp0 (default: all runnable)
  --pd-mode MODE       both, signed-only or unsigned-only (default: $PD_MODE)
  --bin-dir DIR        Directory containing fastrpc_test (default: $BIN_DIR)
  --timeout SEC        Timeout of each fastrpc_test run (default: $TIMEOUT)
  --settle SEC         Delay before collecting daemon logs (default: $SETTLE)
  --farf-name NAME     Name of the .farf file (default: $FARF_NAME)
  --farf-content STR   Content of the .farf file (default: $FARF_CONTENT)
  --farf-pattern ERE   Lines counted as DSP FARF messages (default: adsprpc lines with a DSP domain or DSP source file prefix)
  --deadline SEC       Stop starting new domain/PD runs after SEC (default: $DEADLINE)
  --result-name NAME   Testcase and result file name (default: $SUITE_NAME)
Each option has an environment variable named after it in capitals.
EOF
}

ARG_ERROR=""
require_value() {
    if [ "$2" -lt 2 ]; then
        ARG_ERROR="Missing value for $1"
        return 1
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --domain-name) require_value "$1" $# || break; DOMAIN_NAME="$2"; shift 2 ;;
        --pd-mode) require_value "$1" $# || break; PD_MODE="$2"; shift 2 ;;
        --bin-dir) require_value "$1" $# || break; BIN_DIR="$2"; shift 2 ;;
        --timeout) require_value "$1" $# || break; TIMEOUT="$2"; shift 2 ;;
        --settle) require_value "$1" $# || break; SETTLE="$2"; shift 2 ;;
        --farf-name) require_value "$1" $# || break; FARF_NAME="$2"; shift 2 ;;
        --farf-content) require_value "$1" $# || break; FARF_CONTENT="$2"; shift 2 ;;
        --farf-pattern) require_value "$1" $# || break; FARF_PATTERN="$2"; shift 2 ;;
        --deadline) require_value "$1" $# || break; DEADLINE="$2"; shift 2 ;;
        --result-name) require_value "$1" $# || break; TESTNAME="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) ARG_ERROR="Unknown argument: $1"; break ;;
    esac
done

if ! test_result_valid_name "$TESTNAME"; then
    log_error "Invalid --result-name $TESTNAME"
    exit 1
fi
RES_FILE="$INVOCATION_CWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

log_info "------------------- Starting $TESTNAME Testcase ----------------------------"

if [ -n "$ARG_ERROR" ]; then
    log_fail "$ARG_ERROR"
    usage
    test_result_finish FAIL "Invalid or incomplete argument, see usage"
fi

case "$PD_MODE" in
    both|signed-only|unsigned-only) ;;
    *) test_result_finish FAIL "Unsupported --pd-mode $PD_MODE, use both, signed-only or unsigned-only" ;;
esac
for farf_num in "$TIMEOUT" "$SETTLE" "$DEADLINE"; do
    case "$farf_num" in
        ''|*[!0-9]*) test_result_finish FAIL "--timeout, --settle and --deadline require decimal seconds, got '$farf_num'" ;;
    esac
done
if [ "$TIMEOUT" -lt 1 ]; then
    test_result_finish FAIL "--timeout must be at least 1"
fi
case "$FARF_NAME" in
    ''|*/*) test_result_finish FAIL "--farf-name must be a plain file name, got '$FARF_NAME'" ;;
esac

log_info "Tunables: DOMAIN_NAME=${DOMAIN_NAME:-all} PD_MODE=$PD_MODE BIN_DIR=$BIN_DIR TIMEOUT=$TIMEOUT SETTLE=$SETTLE FARF_NAME=$FARF_NAME FARF_CONTENT=$FARF_CONTENT FARF_PATTERN=$FARF_PATTERN HOST_EXCLUDE=$HOST_EXCLUDE DEADLINE=$DEADLINE"

if [ "$(id -u 2>/dev/null)" != "0" ]; then
    test_result_finish SKIP "Root is required to run fastrpc_test and read kernel and daemon logs"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort mkdir mktemp cat find tr dmesg; then
    test_result_finish SKIP "Image lacks the shell tools this suite needs"
fi
if [ ! -x "$BIN_DIR/fastrpc_test" ]; then
    test_result_finish SKIP "fastrpc_test is unavailable, expected $BIN_DIR/fastrpc_test"
fi
# Seed the wall clock and wait for the time sync once, so log timestamps and
# the diagnostics directory name are correlatable; durations stay monotonic.
# The KPI and Stability wrappers wait once themselves and pass TIME_SYNC_WAIT=0.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync || log_info "Clock not synchronized (no time source or not yet synced), durations use the monotonic clock"

OUT_DIR=$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create diagnostics under CWD=$INVOCATION_CWD"
log_info "Diagnostics: $OUT_DIR"

FARF_TMP=""
farf_cleanup() {
    if [ -n "$FARF_TMP" ]; then
        rm -rf "${FARF_TMP:?}"
        FARF_TMP=""
    fi
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=farf_cleanup
trap farf_cleanup 0
trap 'test_result_finish FAIL "FARF runtime logging interrupted"' HUP INT TERM
FARF_TMP=$(mktemp -d "${TMPDIR:-/tmp}/farf.XXXXXX") ||
    test_result_finish FAIL "Cannot create a temporary directory for the .farf file"

# farf_remove: delete the .farf file of this run
farf_remove() {
    rm -f "${FARF_TMP:?}/${FARF_NAME:?}"
}

# --- Capability and domain discovery --------------------------------------
FASTRPC_HEALTHCHECK_TSV="$OUT_DIR/fastrpc_healthcheck.tsv"
export FASTRPC_HEALTHCHECK_TSV
fastrpc_capture_healthcheck "$OUT_DIR/fastrpc_healthcheck.log" 15
case $? in
    0)
        if fastrpc_parse_healthcheck "$OUT_DIR/fastrpc_healthcheck.log" "$FASTRPC_HEALTHCHECK_TSV"; then
            fastrpc_log_healthcheck_records
            fastrpc_healthcheck_keep_online "$FASTRPC_HEALTHCHECK_TSV"
        else
            rm -f "$FASTRPC_HEALTHCHECK_TSV"
            test_result_finish FAIL "fastrpc-healthcheck produced malformed output, see $OUT_DIR/fastrpc_healthcheck.log"
        fi
        ;;
    2)
        rm -f "$FASTRPC_HEALTHCHECK_TSV"
        log_info "fastrpc-healthcheck not installed, using remoteproc and /dev/fastrpc-* discovery"
        ;;
    *)
        rm -f "$FASTRPC_HEALTHCHECK_TSV"
        test_result_finish FAIL "fastrpc-healthcheck failed, see $OUT_DIR/fastrpc_healthcheck.log"
        ;;
esac

fastrpc_setup_runtime_layout
# shellcheck disable=SC2034 # Consumed by lib_fastrpc.sh helpers.
RUN_BIN="$BIN_DIR/fastrpc_test"
if ! fastrpc_validate_runtime_artifacts; then
    test_result_finish SKIP "FastRPC test artifacts are incomplete: $FASTRPC_ARTIFACT_ERROR"
fi

# shellcheck disable=SC2034 # Consumed by lib_fastrpc.sh helpers.
UNSIGNED_PD_FLAG=0
# shellcheck disable=SC2034 # Consumed by lib_fastrpc.sh helpers.
CLI_DOMAIN_NAME="$DOMAIN_NAME"
# shellcheck disable=SC2034 # Consumed by lib_fastrpc.sh helpers.
CLI_DOMAIN=""
# shellcheck disable=SC2034 # Consumed by lib_fastrpc.sh helpers.
DOMAIN_MODE="all-supported"
if [ -n "$DOMAIN_NAME" ]; then
    # shellcheck disable=SC2034 # Consumed by lib_fastrpc.sh helpers.
    DOMAIN_MODE="single"
fi
DOMAINS="$(resolve_domains_to_test)"
if [ -z "$DOMAINS" ]; then
    if [ -n "$DOMAIN_NAME" ]; then
        test_result_finish FAIL "Requested domain '$DOMAIN_NAME' is not a known FastRPC domain or is not available"
    fi
    test_result_finish SKIP "No runnable FastRPC domain was discovered (healthcheck, else remoteproc plus /dev/fastrpc-*)"
fi
log_info "Candidate domains: $DOMAINS"

# --- helpers ---------------------------------------------------------------
# farf_snapshot PREFIX: capture the log sources that can carry DSP FARF output.
# Journal: only the FastRPC daemons and the client (never system-wide, so
# unrelated services logging "foo.c:123" are not counted). The kernel log is
# not a source: the kernel never relays DSP FARF text, so its fastrpc,
# remoteproc and rpmsg lines cannot prove the DSP emitted anything.
FARF_COMMS="adsprpcd cdsprpcd gdsprpcd sdsprpcd fastrpc_test"
farf_snapshot() {
    : >"$1.journal"
    if command -v journalctl >/dev/null 2>&1; then
        for fs_comm in $FARF_COMMS; do
            if [ -n "${2:-}" ]; then
                # window read: only entries after the cursor taken before the run
                fs_cur=$(cat "$2.cursor.$fs_comm" 2>/dev/null || :)
                if [ -n "$fs_cur" ]; then
                    journalctl --no-pager -o cat --after-cursor="$fs_cur" "_COMM=$fs_comm" >>"$1.journal" 2>/dev/null || :
                else
                    # no entry of this daemon existed before the run: all are new
                    journalctl --no-pager -o cat -n 2000 "_COMM=$fs_comm" >>"$1.journal" 2>/dev/null || :
                fi
            else
                journalctl --no-pager -o cat -n 2000 "_COMM=$fs_comm" >>"$1.journal" 2>/dev/null || :
            fi
        done
    fi
}

# farf_mark PREFIX: remember the journal position of every daemon so the run
# window is read by cursor, not by diffing line text (repeated identical FARF
# lines of earlier runs must still count as new).
farf_mark() {
    if command -v journalctl >/dev/null 2>&1; then
        for fm_comm in $FARF_COMMS; do
            journalctl --no-pager -o cat -n 1 --show-cursor "_COMM=$fm_comm" 2>/dev/null |
                sed -n 's/^-- cursor: //p' >"$1.cursor.$fm_comm" || :
        done
    fi
}

# farf_norm FILE: mask hex values (handles, addresses, which carry letters),
# then digits, so timings, pids, handles and counts do not look new
farf_norm() {
    sed -e 's/0[xX][0-9a-fA-F][0-9a-fA-F]*/#/g' -e 's/[0-9][0-9]*/#/g' "$1"
}

# farf_run PREFIX DOMAIN PD [FARF_DIR]
# Run one fastrpc_test transaction, optionally with FARF_DIR prepended to every
# DSP library path. Writes PREFIX.client, PREFIX.new (candidate FARF lines from
# the client output and from log lines new since the run began) and
# PREFIX.host (excluded host-side lines). Returns the transaction status.
farf_run() {
    fr_prefix="$1"
    fr_domain="$2"
    fr_pd="$3"
    fr_dir="${4:-}"

    farf_mark "$fr_prefix.before"
    (
        if [ -n "$fr_dir" ]; then
            for fr_var in DSP_LIBRARY_PATH ADSP_LIBRARY_PATH CDSP_LIBRARY_PATH SDSP_LIBRARY_PATH; do
                eval "fr_cur=\${$fr_var:-}"
                if [ -n "$fr_cur" ]; then
                    eval "$fr_var=\"\$fr_dir;\$fr_cur\""
                else
                    eval "$fr_var=\"\$fr_dir\""
                fi
                # shellcheck disable=SC2163
                export "$fr_var"
            done
        fi
        log_info "[FARF] $(basename "$fr_prefix"): running (cd $BIN_DIR && ./fastrpc_test -d $fr_domain -t linux -U $fr_pd) bound ${TIMEOUT}s, DSP_LIBRARY_PATH=${DSP_LIBRARY_PATH:-}, output $fr_prefix.client"
        fr_t0=$(get_monotonic_ms)
        fastrpc_run_transaction "$BIN_DIR" "$TIMEOUT" "$fr_prefix.client" -d "$fr_domain" -t linux -U "$fr_pd"
        echo "$FASTRPC_TRANSACTION_RC" >"$fr_prefix.rc"
        # transaction time only, without the log snapshots and the settle delay
        echo $(($(get_monotonic_ms) - fr_t0)) >"$fr_prefix.ms"
    )
    fr_rc=$(cat "$fr_prefix.rc" 2>/dev/null || echo 255)
    log_info "[FARF] $(basename "$fr_prefix") fastrpc_test rc=$fr_rc transaction_ms=$(cat "$fr_prefix.ms" 2>/dev/null || echo na)"
    sleep "$SETTLE"
    farf_snapshot "$fr_prefix.after" "$fr_prefix.before"
    {
        cat "$fr_prefix.client"
        cat "$fr_prefix.after.journal" 2>/dev/null
    } >"$fr_prefix.all" 2>/dev/null
    sed 's/^\[[ 0-9.]*\] *//' "$fr_prefix.all" | grep -E -e "$FARF_PATTERN" >"$fr_prefix.cand" 2>/dev/null || : >"$fr_prefix.cand"
    grep -E -e "$HOST_EXCLUDE" "$fr_prefix.cand" >"$fr_prefix.host" 2>/dev/null || : >"$fr_prefix.host"
    grep -E -v -e "$HOST_EXCLUDE" "$fr_prefix.cand" >"$fr_prefix.new" 2>/dev/null || : >"$fr_prefix.new"
    return "$fr_rc"
}

# farf_count_new BASELINE_PREFIX PREFIX: count lines of PREFIX.new whose
# digit-masked form is absent from BASELINE_PREFIX.new, keep them in PREFIX.dsp
farf_count_new() {
    farf_norm "$1.new" >"$2.base.norm"
    farf_norm "$2.new" >"$2.run.norm"
    if [ -s "$2.base.norm" ]; then
        grep -Fxv -f "$2.base.norm" "$2.run.norm" >"$2.dsp" 2>/dev/null || : >"$2.dsp"
    else
        cp "$2.run.norm" "$2.dsp"
    fi
    awk 'END { print NR }' "$2.dsp"
}

# farf_scan_report TAG PHASE PREFIX: print the FARF line scan of one run. The
# sources are PREFIX.client (client output) and PREFIX.after.journal (journal
# of $FARF_COMMS after the pre-run cursor). It prints the lines read, the
# FARF_PATTERN matches, each match dropped as a host library line
# (HOST_EXCLUDE) or, after the baseline, as a digit-masked line the baseline
# also logged, each counted line (at most 20 of each kind) and the summary.
farf_scan_report() {
    fsr_read=$(awk 'END { print NR }' "$3.all" 2>/dev/null)
    fsr_cand=$(awk 'END { print NR }' "$3.cand" 2>/dev/null)
    fsr_host=$(awk 'END { print NR }' "$3.host" 2>/dev/null)
    log_info "[FARF-SCAN] $1 $2: read ${fsr_read:-0} line(s) of $3.client and $3.after.journal, ${fsr_cand:-0} match FARF_PATTERN, ${fsr_host:-0} dropped by HOST_EXCLUDE"
    head -n 20 "$3.host" 2>/dev/null | while IFS= read -r farf_line; do
        log_info "[FARF-SCAN]   benign (HOST_EXCLUDE) | $farf_line"
    done
    if [ ! -f "$3.dsp" ]; then
        log_info "[FARF-SCAN] $1 $2 summary: collected=${fsr_cand:-0} benign=${fsr_host:-0} reference=$(awk 'END { print NR }' "$3.new" 2>/dev/null) (the baseline lines are the reference set, not counted)"
        return 0
    fi
    fsr_dsp=$(awk 'END { print NR }' "$3.dsp" 2>/dev/null)
    fsr_norm=$(awk 'END { print NR }' "$3.run.norm" 2>/dev/null)
    fsr_inbase=$((${fsr_norm:-0} - ${fsr_dsp:-0}))
    if [ -s "$3.base.norm" ]; then
        grep -Fx -f "$3.base.norm" "$3.run.norm" 2>/dev/null | head -n 20 | while IFS= read -r farf_line; do
            log_info "[FARF-SCAN]   benign (digit-masked line also in the baseline) | $farf_line"
        done
    fi
    head -n 20 "$3.dsp" 2>/dev/null | while IFS= read -r farf_line; do
        log_info "[FARF-SCAN]   counted (FARF_PATTERN, not HOST_EXCLUDE, not in the baseline) | $farf_line"
    done
    log_info "[FARF-SCAN] $1 $2 summary: collected=${fsr_cand:-0} benign=$((${fsr_host:-0} + fsr_inbase)) (host ${fsr_host:-0}, in baseline $fsr_inbase) counted=${fsr_dsp:-0}"
}

# farf_show LABEL FILE: print the first lines of FILE to the console
farf_show() {
    log_info "$1: $2 (first 15 lines)"
    head -n 15 "$2" 2>/dev/null | while IFS= read -r farf_line; do
        log_info "  | $farf_line"
    done
}

# farf_show_errors LABEL FILE: print, tagged [FARF-ERR], every host library
# line (/src/<file>.c:<line>:), every DSP error line and every other
# ERROR/Error/fail/0x8000xxxx line of a failed run's client output or journal
# window (at most 400, the count is printed when capped), then its last 60
# lines. fastrpc_test runs several library sessions per run (multithreading,
# hap_example, calculator), so a window of the first and last lines misses the
# failing middle session; printing every host line keeps the failing step (PD
# spawn, skel load, adspmsgd start or stop, apps_mem) on the console.
farf_show_errors() {
    fse_re='/src/[a-z_0-9]+\.c:[0-9]+:|adsprpc:.*([Ee]rror|ERROR|[Ff]ail)|ERROR|Error|error|fail|0x8000'
    fse_total=$(grep -c -E -e "$fse_re" "$2" 2>/dev/null) || fse_total=0
    log_info "[FARF-ERR] $1: $2 ($fse_total host library and error line(s), at most 400 printed, then the last 60 lines)"
    grep -E -e "$fse_re" "$2" 2>/dev/null | head -n 400 | while IFS= read -r farf_line; do
        log_info "[FARF-ERR]   err | $farf_line"
    done
    [ "$fse_total" -gt 400 ] && log_info "[FARF-ERR] $1: $((fse_total - 400)) more host library and error line(s) not printed, see $2"
    tail -n 60 "$2" 2>/dev/null | while IFS= read -r farf_line; do
        log_info "[FARF-ERR]  tail | $farf_line"
    done
}

# farf_show_distinct LABEL FILE: print the distinct kinds of line of FILE
# (grouped with digits and hex values masked) with their counts, most frequent
# first, so a FAIL shows every kind of line the run logged and not only the
# first ones. Each kind is printed as its first raw instance, so the decisive
# values (ioctl ret, flags, nErr, file:line) stay on the console.
farf_show_distinct() {
    log_info "$1: $2 (distinct lines grouped with digits masked, count first, first raw instance shown, at most 40)"
    [ -r "$2" ] || return 0
    awk '{
        k = $0
        gsub(/0[xX][0-9a-fA-F]+/, "#", k)
        gsub(/[0-9]+/, "#", k)
        if (!(k in n)) { first[k] = $0; order[++kinds] = k }
        n[k]++
    }
    END { for (i = 1; i <= kinds; i++) printf "%7d %s\n", n[order[i]], first[order[i]] }' "$2" |
        sort -rn | head -n 40 | while IFS= read -r farf_line; do
        log_info "  | $farf_line"
    done
}

# --- per domain / PD -------------------------------------------------------
tested=0
T_START=$(get_monotonic_seconds)
deadline_hit=0
for dom in $DOMAINS; do
    [ "$deadline_hit" -eq 0 ] || break
    dname=$(domain_to_name "$dom")
    if ! fastrpc_domain_ready "$dom"; then
        if [ -n "$DOMAIN_NAME" ]; then
            test_result_record FAIL "$dname: requested domain is not ready (remoteproc not running)"
        else
            test_result_record SKIP "$dname: domain is not runnable, see the FASTRPC-CAPABILITY line above"
        fi
        continue
    fi
    rtlib=$(fastrpc_domain_system_library_path "$dom") || rtlib=""
    if [ -z "$rtlib" ]; then
        test_result_record SKIP "$dname: runtime library $(fastrpc_domain_field "$dom" 7) not found in $FASTRPC_LIB_SYS_DIRS_CHECKED"
        continue
    fi
    if ! grep -a -q -e 'log_config' -e 'Invalid FARF logmask' -e '\.farf' "$rtlib"; then
        test_result_record SKIP "$dname: $rtlib has no runtime FARF config (log_config) strings, the library cannot honour a .farf file"
        continue
    fi
    pds=$(effective_pds_for_domain "$dom")
    if [ -z "$pds" ]; then
        test_result_record SKIP "$dname: no requested PD mode ($PD_MODE) is supported"
        continue
    fi
    for pd in $pds; do
        if [ $(($(get_monotonic_seconds) - T_START)) -ge "$DEADLINE" ]; then
            test_result_record FAIL "$dname-pd$pd and later domain/PD runs not started: the ${DEADLINE}s budget was used up (each fastrpc_test run is bounded by --timeout $TIMEOUT), raise --deadline or narrow --domain-name"
            deadline_hit=1
            break
        fi
        tag="$dname-pd$pd"
        d="$OUT_DIR/$tag"
        mkdir -p "$d"
        log_info "[FARF] $tag: library=$rtlib"

        farf_remove
        farf_run "$d/baseline" "$dom" "$pd"
        brc=$?
        log_info "[FARF] $tag baseline rc=$brc candidate_lines=$(awk 'END{print NR}' "$d/baseline.new") host_lines=$(awk 'END{print NR}' "$d/baseline.host")"
        farf_scan_report "$tag" baseline "$d/baseline"
        if [ "$brc" -ne 0 ]; then
            log_file_with_label_escaped FASTRPC "$d/baseline.client" 80
            farf_show_errors "$tag baseline-client" "$d/baseline.client"
            farf_show_errors "$tag baseline-journal" "$d/baseline.after.journal"
            test_result_record FAIL "$tag: baseline fastrpc_test run without .farf failed, exit status $brc, see $d/baseline.client"
            continue
        fi

        printf '%s\n' "$FARF_CONTENT" >"$FARF_TMP/$FARF_NAME"
        log_info "[FARF] $tag: wrote $FARF_TMP/$FARF_NAME content='$FARF_CONTENT' (read back: $(cat "$FARF_TMP/$FARF_NAME"))"
        farf_run "$d/farf" "$dom" "$pd" "$FARF_TMP"
        frc=$?
        n_on=$(farf_count_new "$d/baseline" "$d/farf")
        log_info "[FARF] $tag with-file rc=$frc dsp_lines_absent_from_baseline=$n_on"
        farf_scan_report "$tag" with-file "$d/farf"
        farf_remove
        if [ "$frc" -ne 0 ]; then
            log_file_with_label_escaped FASTRPC "$d/farf.client" 80
            farf_show_errors "$tag farf-client" "$d/farf.client"
            farf_show_errors "$tag farf-journal" "$d/farf.after.journal"
            test_result_record FAIL "$tag: fastrpc_test failed with the .farf file, exit status $frc, see $d/farf.client"
            continue
        fi
        if [ "$n_on" -eq 0 ]; then
            farf_show "$tag baseline-candidates" "$d/baseline.new"
            farf_show "$tag host-config-lines" "$d/farf.host"
            farf_show "$tag with-file-client-output" "$d/farf.client"
            farf_show_distinct "$tag baseline-journal-new" "$d/baseline.after.journal"
            farf_show_distinct "$tag with-file-journal-new" "$d/farf.after.journal"
            # The library found the file but could not start the DSP message
            # relay (log_config.c "adspmsgd not supported", adspmsgd.c
            # "adspmsgd_init failed"): name that line as the deciding evidence.
            msgd=$(cat "$d/farf.after.journal" "$d/farf.client" 2>/dev/null |
                grep -m 1 -E 'adspmsgd not supported|adspmsgd_init failed|adspmsgd[^ ]*: *Error' || true)
            if [ -n "$msgd" ]; then
                log_info "[FARF] $tag: the DSP message relay did not start: $msgd"
                test_result_record FAIL "$tag: $rtlib found $FARF_NAME=$FARF_CONTENT but the DSP message relay did not start ('$msgd'), so no DSP message arrived, see $d"
            else
                test_result_record FAIL "$tag: $rtlib supports runtime FARF but no DSP message absent from the baseline arrived with $FARF_NAME=$FARF_CONTENT (client, daemon journal), see $d"
            fi
            continue
        fi
        farf_show "$tag farf-lines" "$d/farf.dsp"
        farf_show "$tag farf-lines-raw" "$d/farf.new"

        farf_run "$d/removed" "$dom" "$pd" "$FARF_TMP"
        rrc=$?
        n_off=$(farf_count_new "$d/baseline" "$d/removed")
        log_info "[FARF] $tag after-removal rc=$rrc dsp_lines_absent_from_baseline=$n_off"
        farf_scan_report "$tag" after-removal "$d/removed"
        if [ "$rrc" -ne 0 ]; then
            log_file_with_label_escaped FASTRPC "$d/removed.client" 80
            farf_show_errors "$tag removed-client" "$d/removed.client"
            farf_show_errors "$tag removed-journal" "$d/removed.after.journal"
            test_result_record FAIL "$tag: fastrpc_test failed after the .farf file was removed, exit status $rrc, see $d/removed.client"
            continue
        fi
        if [ "$n_off" -ne 0 ]; then
            farf_show "$tag persisting-lines" "$d/removed.dsp"
            test_result_record FAIL "$tag: $n_off FARF message(s) still arrive after $FARF_NAME was removed, the mask was not restored, first: $(head -n 1 "$d/removed.dsp" | cut -c1-200) (see $d/removed.dsp)"
            continue
        fi
        tested=$((tested + 1))
        test_result_record PASS "$tag: $n_on DSP FARF line(s) only with $FARF_NAME, 0 after removal, all runs passed"
    done
done

if [ "$tested" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No domain/PD combination could be exercised, see the SKIP reasons above"
fi
test_result_finish
