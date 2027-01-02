#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# KPI: wall time of one FastRPC session run per runnable domain and PD, with
# warm-up, several samples and median/min/max (Config 2/overlay build).

INVOCATION_CWD="$PWD"

# ---------- Repo env + helpers ----------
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
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc_pdsession.sh"

SUITE_NAME="FastRPC_PD_Session_Control_Run_Latency_KPI"
TESTNAME="$SUITE_NAME"
RES_FILE="$SCRIPT_DIR/${SUITE_NAME}.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$SUITE_NAME interrupted"' HUP INT TERM

fps_defaults

SAMPLES="${SAMPLES:-5}"
WARMUP="${WARMUP:-1}"
GROUP="${GROUP:-remote_session_control}"
MAX_MEDIAN_MS="${MAX_MEDIAN_MS:-}"

# usage
# Print the options. Returns 0.
usage() {
    cat <<USAGE
Usage: $0 [OPTIONS]

Measures the wall time of one complete FastRPC test run (session open, the
payload group or image tests, session close) per runnable domain and PD, in
milliseconds: WARMUP discarded runs, then SAMPLES measured runs, reported as
median, min and max. Every run must pass, a failing run invalidates the
measurement. The workload is the payload group GROUP when provisioned and
advertised, else the image fastrpc_test. No goal is applied unless
--max-median-ms is given.

Suite options:
  --samples N          measured runs per target [SAMPLES], default $SAMPLES
  --warmup N           discarded runs per target [WARMUP], default $WARMUP
  --group NAME         payload group [GROUP], default $GROUP
  --max-median-ms N    optional goal for the median run time [MAX_MEDIAN_MS]
  --help               this text

USAGE
    fps_common_usage
}

# parse_args ARG...
# Parse the command line into the option globals.
# Returns 0 for valid input, 1 for invalid input, and exits after --help.
parse_args() {
    while [ "$#" -gt 0 ]; do
        fps_common_opt "$@"
        case $? in
            0)
                shift "$FPS_SHIFT"
                continue
                ;;
            2)
                return 1
                ;;
        esac
        case "$1" in
            --samples|--warmup|--group|--max-median-ms)
                if [ "$#" -lt 2 ]; then
                    log_error "Missing value for $1"
                    return 1
                fi
                case "$1" in
                    --samples) SAMPLES="$2" ;;
                    --warmup) WARMUP="$2" ;;
                    --group) GROUP="$2" ;;
                    --max-median-ms) MAX_MEDIAN_MS="$2" ;;
                esac
                shift 2
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                usage
                return 1
                ;;
        esac
    done
}

if ! parse_args "$@"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid command line, see the usage above"
fi
if ! fps_validate_common; then
    test_result_finish FAIL "$SUITE_NAME FAIL - $FPS_REASON"
fi
if ! fps_posint "$SAMPLES"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --samples: $SAMPLES"
fi
if ! is_unsigned_number "$WARMUP"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --warmup: $WARMUP"
fi
if [ -n "$MAX_MEDIAN_MS" ] && ! fps_posint "$MAX_MEDIAN_MS"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --max-median-ms: $MAX_MEDIAN_MS"
fi
case "$GROUP" in
    ""|*[!A-Za-z0-9_]*)
        test_result_finish FAIL "$SUITE_NAME FAIL - invalid --group: $GROUP"
        ;;
esac

cd "$SCRIPT_DIR" || test_result_finish FAIL "$SUITE_NAME cannot enter $SCRIPT_DIR"
if [ "$(id -u 2>/dev/null || echo 1)" -ne 0 ]; then
    test_result_finish SKIP "$SUITE_NAME SKIP - not root: FastRPC device nodes and remoteproc state are not usable"
fi
if ! fps_prepare "$SUITE_NAME"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - cannot create diagnostics under CWD=$INVOCATION_CWD"
fi

# Seed the wall clock and wait, bounded, for time synchronization before the
# first step; durations stay on the monotonic clock.
fps_clock_seed "$OUT_DIR"

if ! fps_payload_resolve "$OUT_DIR"; then
    log_info "Payload not usable ($FPS_REASON): the image fastrpc_test is measured"
fi

fps_discover_targets 1 "$OUT_DIR"
case $? in
    0)
        ;;
    1)
        test_result_finish SKIP "$SUITE_NAME SKIP - $FPS_REASON"
        ;;
    *)
        test_result_finish FAIL "$SUITE_NAME FAIL - $FPS_REASON"
        ;;
esac

BUILD="$(uname -r 2>/dev/null || echo unknown)"
log_info "KPI: wall time of one FastRPC run in ms, warmup=$WARMUP samples=$SAMPLES group=$GROUP kernel=$BUILD targets=[$FPS_TARGETS] goal=${MAX_MEDIAN_MS:-none}"

TABLE="$OUT_DIR/kpi.tsv"
printf 'domain\tpd\tworkload\tsamples\tmedian_ms\tmin_ms\tmax_ms\n' >"$TABLE"

for tgt in $FPS_TARGETS; do
    dom="${tgt%%:*}"
    pd="${tgt#*:}"
    dname="$(domain_to_name "$dom")"
    pname="$(fps_pd_name "$pd")"
    values=""
    wl=""
    invalid=""
    n=0
    total=$((WARMUP + SAMPLES))
    while [ "$n" -lt "$total" ]; do
        n=$((n + 1))
        tag="${dname}_${pname}_run${n}"
        runlog="$OUT_DIR/$tag.log"
        log_info "[FPS-LAUNCH] $tag: $(fps_workload_cmd "$dom" "$pd" "$GROUP") (timeout ${TIMEOUT}s)"
        fps_window_begin
        monotonic_ms_now
        t0="$MONOTONIC_MS"
        fps_run_workload "$runlog" "$TIMEOUT" "$dom" "$pd" "$GROUP"
        monotonic_ms_now
        t1="$MONOTONIC_MS"
        wl="$FPS_WL_KIND"
        fps_verdict "$FPS_RC" "$runlog" "$TIMEOUT" "$dom"
        verdict="$FPS_VERDICT"
        reason="$FPS_VERDICT_REASON"
        if ! fps_window_check "$dom" "$OUT_DIR/$tag.kernel" "$tag"; then
            verdict="FAIL"
            reason="$FPS_WIN_REASON; test verdict was $FPS_VERDICT: $FPS_VERDICT_REASON"
        fi
        ms=$((t1 - t0))
        if [ "$verdict" = "SKIP" ]; then
            fps_show_log "$tag" "$runlog" 60 "$verdict"
            invalid="skip"
            test_result_record SKIP "$dname $pname: not measured, run $n: $reason"
            break
        fi
        if [ "$verdict" != "PASS" ]; then
            fps_show_log "$tag" "$runlog" 60 "$verdict"
            invalid="run $n: $reason"
            break
        fi
        if [ "$n" -le "$WARMUP" ]; then
            log_info "[FPS-KPI] $dname $pname warm-up $n/$WARMUP ${ms} ms (discarded)"
        else
            log_info "[FPS-KPI] $dname $pname sample $((n - WARMUP))/$SAMPLES ${ms} ms workload=$wl"
            values="$values $ms"
        fi
    done
    [ "$invalid" = "skip" ] && continue
    if [ -n "$invalid" ]; then
        test_result_record FAIL "$dname $pname: measurement invalid, a run did not pass: $invalid"
        continue
    fi
    fps_note_result "$tgt" PASS
    # shellcheck disable=SC2086 # The sample list is space separated.
    stats="$(fps_stats $values)"
    median="$(printf '%s' "$stats" | awk '{print $1}')"
    min="$(printf '%s' "$stats" | awk '{print $2}')"
    max="$(printf '%s' "$stats" | awk '{print $3}')"
    cnt="$(printf '%s' "$stats" | awk '{print $4}')"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$dname" "$pname" "$wl" "$cnt" "$median" "$min" "$max" >>"$TABLE"
    log_info "[FPS-KPI-RESULT] $dname $pname workload=$wl samples=$cnt median=${median}ms min=${min}ms max=${max}ms kernel=$BUILD"
    if [ -n "$MAX_MEDIAN_MS" ] && [ "$median" -gt "$MAX_MEDIAN_MS" ]; then
        test_result_record FAIL "$dname $pname: median run time ${median} ms exceeds the goal of ${MAX_MEDIAN_MS} ms (min ${min}, max ${max}, $cnt samples)"
    else
        test_result_record PASS "$dname $pname: median ${median} ms, min ${min}, max ${max} ($cnt samples, workload $wl)"
    fi
done

log_info "KPI table ($TABLE):"
log_file_with_label_escaped FPS-KPI "$TABLE" 100

fps_finish "$SUITE_NAME" "median run time measured for every target with a passing run"
