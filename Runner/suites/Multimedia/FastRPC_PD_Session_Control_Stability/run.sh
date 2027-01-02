#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Bounded repetition of FastRPC session workloads over every runnable domain and
# PD with per-iteration success, descriptor, process, DSP state and kernel log
# checks (Config 2/overlay build).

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

SUITE_NAME="FastRPC_PD_Session_Control_Stability"
TESTNAME="$SUITE_NAME"
RES_FILE="$SCRIPT_DIR/${SUITE_NAME}.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$SUITE_NAME interrupted"' HUP INT TERM

fps_defaults

ITERATIONS="${ITERATIONS:-5}"
DURATION="${DURATION:-0}"
BUDGET="${BUDGET:-600}"
STAB_GROUPS="${STAB_GROUPS:-remote_session_control mcdm dl version}"
MAX_KERNEL_GROWTH_KB="${MAX_KERNEL_GROWTH_KB:-}"

# usage
# Print the options. Returns 0.
usage() {
    cat <<USAGE
Usage: $0 [OPTIONS]

Repeats FastRPC session workloads on every runnable domain and PD. Each
iteration rotates through the payload groups when the payload is provisioned
(else the image fastrpc_test) and must succeed. Descriptors of /dev/fastrpc*,
leftover clients, DSP state and the kernel log are checked every iteration,
and the first failing iteration is reported.

Suite options:
  --iterations N    iterations [ITERATIONS], default $ITERATIONS
  --duration SEC    run until SEC seconds elapsed instead, 0 = use --iterations [DURATION], default $DURATION
  --budget SEC      stop starting iterations after this run time [BUDGET], default $BUDGET
  --groups "LIST"   payload groups rotated per iteration [STAB_GROUPS], default: $STAB_GROUPS
  --max-kernel-growth-kb N  optional ceiling of steady kernel memory growth over the run [MAX_KERNEL_GROWTH_KB]; logged only when unset
  --help            this text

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
            --iterations|--duration|--budget|--groups|--max-kernel-growth-kb)
                if [ "$#" -lt 2 ]; then
                    log_error "Missing value for $1"
                    return 1
                fi
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --duration) DURATION="$2" ;;
                    --budget) BUDGET="$2" ;;
                    --groups) STAB_GROUPS="$2" ;;
                    --max-kernel-growth-kb) MAX_KERNEL_GROWTH_KB="$2" ;;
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
if ! fps_posint "$ITERATIONS"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --iterations: $ITERATIONS"
fi
if ! is_unsigned_number "$DURATION"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --duration: $DURATION"
fi
if ! fps_posint "$BUDGET"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --budget: $BUDGET"
fi
if [ -n "$MAX_KERNEL_GROWTH_KB" ] && ! is_unsigned_number "$MAX_KERNEL_GROWTH_KB"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --max-kernel-growth-kb: $MAX_KERNEL_GROWTH_KB"
fi
for sg in $STAB_GROUPS; do
    case "$sg" in
        *[!A-Za-z0-9_]*)
            test_result_finish FAIL "$SUITE_NAME FAIL - invalid group name in --groups: $sg"
            ;;
    esac
done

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
    log_info "Payload not usable ($FPS_REASON): the iterations run the image fastrpc_test"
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

ngroups=0
for sg in $STAB_GROUPS; do
    ngroups=$((ngroups + 1))
done
log_info "Selection: iterations=$ITERATIONS duration=${DURATION}s budget=${BUDGET}s groups=[$STAB_GROUPS] targets=[$FPS_TARGETS] timeout=${TIMEOUT}s"

# group_for INDEX
# Print the INDEXth (0-based, wrapping) group of the rotation, empty when none.
group_for() {
    [ "$ngroups" -gt 0 ] || return 0
    gf_n=$((${1} % ngroups))
    gf_i=0
    for gf_g in $STAB_GROUPS; do
        if [ "$gf_i" -eq "$gf_n" ]; then
            printf '%s' "$gf_g"
            return 0
        fi
        gf_i=$((gf_i + 1))
    done
}

SERIES="$OUT_DIR/resources.series"
: >"$SERIES"
TABLE="$OUT_DIR/iterations.tsv"
printf 'iteration\tseconds\tfastrpc_fds\tclient_procs\ttasks\tmem_available_kb\tkernel_kb\tverdict\n' >"$TABLE"

start_s="$(get_monotonic_seconds)"
longest=1
iter=1
done_iters=0
base_fds=""
base_procs=""
first_fail=""
while :; do
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(get_monotonic_seconds) - start_s)) -lt "$DURATION" ] || break
    else
        [ "$iter" -le "$ITERATIONS" ] || break
    fi
    used="$(time_budget_fits "$start_s" "$BUDGET" "$longest")" || {
        log_warn "Run-time budget ${BUDGET}s reached after $done_iters iteration(s) (used ${used}s), stopping"
        break
    }
    it_start="$(get_monotonic_seconds)"
    it_bad=0
    idx=0
    for tgt in $FPS_TARGETS; do
        dom="${tgt%%:*}"
        pd="${tgt#*:}"
        grp="$(group_for $((iter - 1 + idx)))"
        idx=$((idx + 1))
        tag="iter${iter}_$(domain_to_name "$dom")_$(fps_pd_name "$pd")"
        runlog="$OUT_DIR/$tag.log"
        log_info "[FPS-LAUNCH] $tag: $(fps_workload_cmd "$dom" "$pd" "$grp") (timeout ${TIMEOUT}s)"
        fps_window_begin
        fps_run_workload "$runlog" "$TIMEOUT" "$dom" "$pd" "$grp"
        wl="$FPS_WL_KIND"
        fps_verdict "$FPS_RC" "$runlog" "$TIMEOUT" "$dom"
        verdict="$FPS_VERDICT"
        reason="$FPS_VERDICT_REASON"
        if ! fps_window_check "$dom" "$OUT_DIR/$tag.kernel" "$tag"; then
            verdict="FAIL"
            reason="$FPS_WIN_REASON; test verdict was $FPS_VERDICT: $FPS_VERDICT_REASON"
        fi
        log_info "[FPS-RESULT] iteration=$iter $tag workload=$wl verdict=$verdict $reason"
        if [ "$verdict" != "PASS" ]; then
            fps_show_log "$tag" "$runlog" 60
            test_result_record "$verdict" "iteration $iter $tag ($wl): $reason"
            [ "$verdict" = "FAIL" ] && it_bad=1
        fi
    done
    fds="$(fps_fd_count)"
    procs="$(fps_client_procs)"
    snap="$(system_resource_snapshot)"
    printf '%s %s\n' "$iter" "$snap" >>"$SERIES"
    tasks="$(printf '%s\n' "$snap" | tr ' ' '\n' | sed -n 's/^tasks=//p')"
    memav="$(printf '%s\n' "$snap" | tr ' ' '\n' | sed -n 's/^mem_available_kb=//p')"
    kkb="$(printf '%s\n' "$snap" | tr ' ' '\n' | sed -n 's/^kernel_kb=//p')"
    if [ -z "$base_fds" ]; then
        base_fds="$fds"
        base_procs="$procs"
        log_info "Baseline after iteration 1: fastrpc_fds=$base_fds client_procs=$base_procs"
    else
        if [ "$fds" -gt "$base_fds" ]; then
            test_result_record FAIL "iteration $iter: /dev/fastrpc* descriptors grew from $base_fds to $fds after all clients exited"
            it_bad=1
        fi
        if [ "$procs" -gt "$base_procs" ]; then
            test_result_record FAIL "iteration $iter: $procs fastrpc_test process(es) remain, baseline $base_procs"
            it_bad=1
        fi
    fi
    it_s=$(($(get_monotonic_seconds) - it_start))
    [ "$it_s" -gt "$longest" ] && longest="$it_s"
    it_verdict="PASS"
    if [ "$it_bad" -eq 1 ]; then
        it_verdict="FAIL"
        [ -n "$first_fail" ] || first_fail="$iter"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$iter" "$it_s" "$fds" "$procs" "$tasks" "$memav" "$kkb" "$it_verdict" >>"$TABLE"
    log_info "[FPS-ITER] iteration=$iter seconds=$it_s fastrpc_fds=$fds client_procs=$procs tasks=$tasks mem_available_kb=$memav verdict=$it_verdict"
    done_iters=$((done_iters + 1))
    iter=$((iter + 1))
done

log_file_with_label_escaped FPS-ITERATIONS "$TABLE" 200
if [ "$done_iters" -eq 0 ]; then
    test_result_finish FAIL "$SUITE_NAME FAIL - the ${BUDGET}s budget left no time for one iteration, raise --budget (BUDGET)"
fi

if [ "$done_iters" -ge 4 ]; then
    log_info "kernel_kb per iteration: $(system_resource_series_field "$SERIES" kernel_kb)"
    growth="$(system_resource_trend_growth kernel_kb "$SERIES" "${MAX_KERNEL_GROWTH_KB:-0}" iteration)"
    grc=$?
    log_info "Kernel memory trend: $growth"
    if [ -n "$MAX_KERNEL_GROWTH_KB" ] && [ "$grc" -eq 1 ]; then
        test_result_record FAIL "steady kernel memory growth over $done_iters iterations above ${MAX_KERNEL_GROWTH_KB} kB: $growth"
    fi
else
    log_info "Kernel memory trend not judged: $done_iters iteration(s), at least 4 are needed"
fi

if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish PASS "$SUITE_NAME PASS - $done_iters iteration(s) over [$FPS_TARGETS], every run passed, descriptors stayed at $base_fds"
fi
test_result_finish FAIL "$SUITE_NAME FAIL - first failing iteration ${first_fail:-n/a}: $TEST_RESULT_FIRST_FAIL"
