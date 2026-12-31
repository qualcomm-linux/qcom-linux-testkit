#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# FastRPC_CPZ_KPI: Measures the migrate_to_cpz wall time (ms) after warm-up over several verified samples per domain x PD and reports min/median/max.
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
. "$TOOLS/lib_fastrpc_cpz.sh"

TESTNAME="FastRPC_CPZ_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

cpz_defaults
WARMUP=1
SAMPLES=5
MAX_MEDIAN_MS=0

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Measures the migrate_to_cpz wall time (ms) after warm-up over several verified samples per domain x PD and reports min/median/max.

Options:
$(cpz_usage_common)
  --warmup <N>           warm-up runs, not measured (default 1)
  --samples <N>          measured runs (default 5)
  --max-median-ms <ms>   median goal, 0 = report only (default 0)
  -h, --help             show this help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --warmup|--samples|--max-median-ms)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value"
            case "$1" in
                --warmup) WARMUP="$2" ;;
                --samples) SAMPLES="$2" ;;
                *) MAX_MEDIAN_MS="$2" ;;
            esac
            shift 2
            ;;
        *)
            cpz_parse_common "$#" "$1" "${2:-}"
            case $? in
                0) shift 2 ;;
                2) test_result_finish FAIL "$TESTNAME FAIL - option $1 needs a value" ;;
                *) usage; test_result_finish FAIL "$TESTNAME FAIL - unknown option: $1" ;;
            esac
            ;;
    esac
done
bad=$(cpz_validate_common) || test_result_finish FAIL "$TESTNAME FAIL - invalid option: $bad"
for v in "$WARMUP" "$SAMPLES" "$MAX_MEDIAN_MS"; do
    cpz_is_uint "$v" || test_result_finish FAIL "$TESTNAME FAIL - --warmup, --samples and --max-median-ms need non-negative integers, got '$v'"
done
[ "$SAMPLES" -gt 0 ] || test_result_finish FAIL "$TESTNAME FAIL - --samples must be greater than zero"

trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM
RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "$TESTNAME FAIL - cannot create evidence directory"
log_info "[CPZ-SELECT] $TESTNAME bin=${CPZ_BIN:-none} app_dir=${CPZ_APP_DIR:-none} skel=$CPZ_SKEL_NAME args='$CPZ_ARGS' domain=${CPZ_DOMAIN_NAME:-auto} pd_mode=$CPZ_PD_MODE timeout=${CPZ_TIMEOUT}s warmup=$WARMUP samples=$SAMPLES max_median_ms=$MAX_MEDIAN_MS"
log_info "Kernel: $(uname -a 2>/dev/null || echo N/A)"
if [ "$(id -u 2>/dev/null)" != "0" ]; then
    test_result_finish SKIP "$TESTNAME SKIP - not root, FastRPC device nodes need root"
fi
cpz_prepare_payload "$RESULT_DIR"

# Globals read by the lib_fastrpc.sh selection helpers.
# shellcheck disable=SC2034
CLI_DOMAIN=""
CLI_DOMAIN_NAME="$CPZ_DOMAIN_NAME"
# shellcheck disable=SC2034
DOMAIN_MODE="all-supported"
PD_MODE="$CPZ_PD_MODE"
# shellcheck disable=SC2034
UNSIGNED_PD_FLAG=0
export CLI_DOMAIN CLI_DOMAIN_NAME DOMAIN_MODE PD_MODE UNSIGNED_PD_FLAG
fastrpc_setup_runtime_layout
cpz_targets "$RESULT_DIR"
if [ -s "$RESULT_DIR/noskel.txt" ]; then
    if [ -n "$CPZ_DOMAIN_NAME" ]; then
        test_result_finish FAIL "$TESTNAME FAIL - no usable DSP skeleton for the requested domain: $(tr '\n' ';' <"$RESULT_DIR/noskel.txt")"
    fi
    log_warn "domains without a payload skeleton for their DSP (not run):"
    cat "$RESULT_DIR/noskel.txt"
fi
if [ ! -s "$RESULT_DIR/targets.txt" ]; then
    if [ -s "$RESULT_DIR/noskel.txt" ]; then
        test_result_finish FAIL "$TESTNAME FAIL - the provided payload has no DSP skeleton usable on any runnable domain: $(tr '\n' ';' <"$RESULT_DIR/noskel.txt")"
    fi
    if [ -n "$CPZ_DOMAIN_NAME" ]; then
        test_result_finish FAIL "$TESTNAME FAIL - requested domain '$CPZ_DOMAIN_NAME' is unknown, not ready or has no /dev/fastrpc-* endpoint or requested PD"
    fi
    test_result_finish SKIP "$TESTNAME SKIP - no runnable FastRPC domain/PD (no running DSP remoteproc with a /dev/fastrpc-* endpoint and the requested PD)"
fi
log_info "targets (domain pd skel_dir):"
cat "$RESULT_DIR/targets.txt"
# Kernel side first: without a CPZ path in the driver, a run that does not
# succeed is a SKIP with this evidence; with one (or when it cannot be
# probed), it is a FAIL.
cpz_kernel_probe "$RESULT_DIR"
log_info "[CPZ-PROBE] driver CPZ path: $CPZ_PROBE ($CPZ_PROBE_EVIDENCE)"

KPI_FILE="$RESULT_DIR/kpi_results.tsv"
printf 'metric\tdomain\tpd\tunit\tsamples\tmin\tmedian\tmax\n' >"$KPI_FILE"
while read -r dom pd skel; do
    [ -n "$dom" ] || continue
    dname=$(domain_to_name "$dom")
    pdn=signed
    [ "$pd" = 1 ] && pdn=unsigned
    bad=""
    skipped=""
    samples="$RESULT_DIR/${dname}_${pdn}_samples.txt"
    : >"$samples"
    # WARMUP unmeasured runs, then SAMPLES measured runs; every run must pass.
    n=0
    while [ -z "$bad$skipped" ] && [ "$n" -lt $((WARMUP + SAMPLES)) ]; do
        n=$((n + 1))
        if [ "$n" -le "$WARMUP" ]; then
            kind="warm-up $n"
            out="$RESULT_DIR/${dname}_${pdn}_warmup$n"
        else
            kind="sample $((n - WARMUP))"
            out="$RESULT_DIR/${dname}_${pdn}_sample$((n - WARMUP))"
        fi
        kmark=$(kernel_log_mark 2>/dev/null) || kmark=""
        cpz_run "$dom" "$pd" "$skel" "$out"
        ok_line=$(cpz_success_line "$out/run.log")
        bad_line=$(cpz_failure_line "$out/run.log")
        unsup_line=$(cpz_unsupported_line "$out/run.log")
        setup_line=$(cpz_setup_failure_line "$out/run.log")
        refusal_line=$(cpz_refusal_line "$out/run.log")
        kwhy=$(fastrpc_kernel_window_check "$kmark" "$dom" "$out" "$dname/$pdn migrate_to_cpz")
        krc=$?
        state=$(cpz_rproc_state "$dom")
        seen=$unsup_line
        [ -n "$seen" ] || seen=$(tail -n 2 "$out/run.log" | tr '\n' ' ' | cut -c1-200)
        rdesc="no CPZ refusal line, output: $seen"
        [ -z "$refusal_line" ] || rdesc="CPZ refused: $refusal_line"
        ok_re=${CPZ_SUCCESS_RE:-$CPZ_DEFAULT_SUCCESS_RE}
        case "$state" in
            running|attached|unknown) state_ok=1 ;;
            *) state_ok=0 ;;
        esac
        if [ "$krc" -ne 0 ]; then
            v=FAIL
            why="$kwhy"
        elif [ "$state_ok" -eq 0 ]; then
            v=FAIL
            why="remoteproc of $dname is '$state' after the run"
        elif [ "$CPZ_RC" -eq 124 ]; then
            v=FAIL
            why="hang, the run exceeded the ${CPZ_TIMEOUT}s timeout"
        elif [ "$CPZ_RC" -gt 128 ] && [ "$CPZ_RC" -lt 160 ]; then
            v=FAIL
            why="migrate_to_cpz killed by signal (rc=$CPZ_RC)"
        elif [ "$CPZ_RC" -eq 126 ] || [ "$CPZ_RC" -eq 127 ]; then
            v=FAIL
            why="migrate_to_cpz did not reach the migration (rc=$CPZ_RC, not executable or not found): ${setup_line:-$seen}"
        elif [ "$CPZ_RC" -eq 0 ] && [ -n "$ok_line" ] && [ -z "$bad_line" ]; then
            v=PASS
            why="rc=0 and success line: $ok_line"
        elif [ -n "$setup_line" ]; then
            v=FAIL
            why="migrate_to_cpz did not reach the migration (rc=$CPZ_RC, loader, argument or FastRPC open error): $setup_line"
        elif [ "$CPZ_PROBE" = absent ] && [ -n "$refusal_line" ]; then
            v=SKIP
            why="no CPZ path in the FastRPC driver: $CPZ_PROBE_EVIDENCE; migrate_to_cpz rc=$CPZ_RC, CPZ refused: $refusal_line"
        elif [ -n "$bad_line" ]; then
            v=FAIL
            why="rc=$CPZ_RC, failure line: $bad_line"
        elif [ "$CPZ_RC" -ne 0 ]; then
            v=FAIL
            why="migrate_to_cpz exited rc=$CPZ_RC, driver CPZ probe $CPZ_PROBE, $rdesc"
        else
            v=FAIL
            why="exit 0 but no line matches the success regex: $ok_re"
        fi
        log_info "[CPZ-STEP] domain=$dname pd=$pdn verdict=$v reason='$why' remoteproc=$state elapsed_ms=$CPZ_MS probe=$CPZ_PROBE"
        if [ "$v" = SKIP ] && [ "$n" -eq 1 ]; then
            skipped="$why"
        elif [ "$v" != PASS ]; then
            bad="$kind invalid, measurement aborted: $why"
        elif [ "$n" -gt "$WARMUP" ]; then
            printf '%s\n' "$CPZ_MS" >>"$samples"
            log_info "[CPZ-KPI] $dname/$pdn $kind/$SAMPLES ${CPZ_MS} ms"
        fi
    done
    if [ -n "$skipped" ]; then
        test_result_record SKIP "$dname/$pdn migrate_to_cpz: $skipped"
        continue
    fi
    if [ -n "$bad" ]; then
        test_result_record FAIL "$dname/$pdn $bad"
        continue
    fi
    stats=$(cpz_stats "$samples")
    kmin=$(printf '%s\n' "$stats" | cut -d ' ' -f 1)
    kmed=$(printf '%s\n' "$stats" | cut -d ' ' -f 2)
    kmax=$(printf '%s\n' "$stats" | cut -d ' ' -f 3)
    printf 'migrate_to_cpz_wall_time\t%s\t%s\tms\t%s\t%s\t%s\t%s\n' "$dname" "$pdn" "$SAMPLES" "$kmin" "$kmed" "$kmax" >>"$KPI_FILE"
    log_info "[CPZ-KPI] workload=$CPZ_BIN domain=$dname pd=$pdn warmup=$WARMUP samples=$SAMPLES unit=ms min=$kmin median=$kmed max=$kmax goal_median=$MAX_MEDIAN_MS"
    if [ "$MAX_MEDIAN_MS" -gt 0 ] && [ "$kmed" -gt "$MAX_MEDIAN_MS" ]; then
        test_result_record FAIL "$dname/$pdn migrate_to_cpz median ${kmed}ms exceeds goal ${MAX_MEDIAN_MS}ms (min $kmin max $kmax)"
    else
        test_result_record PASS "$dname/$pdn migrate_to_cpz median ${kmed}ms min ${kmin}ms max ${kmax}ms over $SAMPLES samples"
    fi
done <"$RESULT_DIR/targets.txt"
log_info "KPI table: $KPI_FILE"
cat "$KPI_FILE"
test_result_finish
