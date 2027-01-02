#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Session open/close lifecycle: repeated signed/unsigned PD sessions with the
# image fastrpc_test, checking every run, the /dev/fastrpc* descriptors and
# leftover clients after each cycle (Config 2/overlay build).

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

SUITE_NAME="FastRPC_PD_Session_Control_Lifecycle_Validation"
TESTNAME="$SUITE_NAME"
RES_FILE="$SCRIPT_DIR/${SUITE_NAME}.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$SUITE_NAME interrupted"' HUP INT TERM

fps_defaults

CYCLES="${CYCLES:-6}"
BUDGET="${BUDGET:-600}"

# usage
# Print the options. Returns 0.
usage() {
    cat <<USAGE
Usage: $0 [OPTIONS]

Opens and closes FastRPC sessions repeatedly, alternating signed and unsigned
PD order on every cycle with the image fastrpc_test. Every run must succeed,
and after each cycle no fastrpc_test client may still hold a /dev/fastrpc*
session and no leftover fastrpc_test process may remain compared with the
state after a warm-up cycle.

Suite options:
  --cycles N        open/close cycles per domain and PD [CYCLES], default $CYCLES
  --budget SEC      stop starting new cycles after this run time [BUDGET], default $BUDGET
  --help            this text

USAGE
    fps_common_usage
    echo "  (--payload-bin, --payload-skel-dir, --payload-url and --group-flag are not used by this suite: it runs only the image fastrpc_test)"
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
            --cycles)
                if [ "$#" -lt 2 ]; then
                    log_error "Missing value for $1"
                    return 1
                fi
                CYCLES="$2"
                shift 2
                ;;
            --budget)
                if [ "$#" -lt 2 ]; then
                    log_error "Missing value for $1"
                    return 1
                fi
                BUDGET="$2"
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
if [ -n "$FPS_PAYLOAD_BIN_OPT$FPS_PAYLOAD_SKEL_OPT$FPS_PAYLOAD_URL_OPT" ]; then
    log_info "Payload options are not used by this suite, it runs only the image fastrpc_test (payload-bin=${FPS_PAYLOAD_BIN_OPT:-unset} payload-skel-dir=${FPS_PAYLOAD_SKEL_OPT:-unset} payload-url=${FPS_PAYLOAD_URL_OPT:-unset})"
fi
if ! fps_posint "$CYCLES"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --cycles: $CYCLES"
fi
if ! fps_posint "$BUDGET"; then
    test_result_finish FAIL "$SUITE_NAME FAIL - invalid --budget: $BUDGET"
fi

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

# lifecycle_pass LABEL
# Run every target once, in the current FPS_ORDER, and record each run.
# Returns 0 when all runs passed.
lifecycle_pass() {
    lp_label="$1"
    lp_bad=0
    for tgt in $FPS_ORDER; do
        dom="${tgt%%:*}"
        pd="${tgt#*:}"
        tag="${lp_label}_$(domain_to_name "$dom")_$(fps_pd_name "$pd")"
        runlog="$OUT_DIR/$tag.log"
        log_info "[FPS-LAUNCH] $tag: $(fps_workload_cmd "$dom" "$pd") (timeout ${TIMEOUT}s)"
        fps_window_begin
        fps_run_image "$runlog" "$TIMEOUT" "$dom" "$pd"
        fps_verdict "$FPS_RC" "$runlog" "$TIMEOUT" "$dom"
        verdict="$FPS_VERDICT"
        reason="$FPS_VERDICT_REASON"
        if ! fps_window_check "$dom" "$OUT_DIR/$tag.kernel" "$tag"; then
            verdict="FAIL"
            reason="$FPS_WIN_REASON; test verdict was $FPS_VERDICT: $FPS_VERDICT_REASON"
        fi
        fps_note_result "$tgt" "$verdict"
        if [ "$verdict" = "PASS" ]; then
            log_info "[FPS-RESULT] $tag verdict=PASS $reason"
        elif [ "$verdict" = "SKIP" ]; then
            fps_show_log "$tag" "$runlog" 60 "$verdict"
            test_result_record SKIP "$tag: $reason"
        else
            fps_show_log "$tag" "$runlog" 60 "$verdict"
            test_result_record FAIL "$tag: $reason"
            lp_bad=1
        fi
    done
    return "$lp_bad"
}

fps_fd_check baseline baseline
FPS_ORDER="$FPS_TARGETS"
log_info "Warm-up cycle (not counted): every target once, FPS_ORDER=[$FPS_ORDER]"
if ! lifecycle_pass warmup; then
    test_result_finish FAIL "$SUITE_NAME FAIL - the warm-up run failed, no leak baseline can be taken: $TEST_RESULT_FIRST_FAIL"
fi
# A target whose warm-up run was a SKIP (every test not applicable) has
# nothing to cycle: it keeps its SKIP record and leaves the cycle order.
unproven="$(fps_unproven_targets)"
not_cycled=""
if [ -n "$unproven" ]; then
    kept=""
    for tgt in $FPS_TARGETS; do
        case " $unproven " in
            *" $tgt "*) ;;
            *) kept="${kept:+$kept }$tgt" ;;
        esac
    done
    log_info "Targets without a passing warm-up run, not cycled: [$unproven]"
    if [ -z "$kept" ]; then
        test_result_finish SKIP "$SUITE_NAME SKIP - no target had a passing warm-up run: $TEST_RESULT_FIRST_SKIP"
    fi
    FPS_TARGETS="$kept"
    not_cycled="; not cycled (warm-up SKIP): [$unproven]"
fi
fps_fd_check "after warm-up"
if [ "$FPS_FD_CLIENT" -gt 0 ]; then
    test_result_record FAIL "warm-up: a client still holds a FastRPC session after the warm-up: $FPS_FD_FIRST"
fi
base_procs="$(fps_client_procs)"
log_info "Baseline after warm-up: client_fds=$FPS_FD_CLIENT other_fds=$FPS_FD_OTHER client_procs=$base_procs"

start_s="$(get_monotonic_seconds)"
longest=1
done_cycles=0
printf 'cycle\torder\tclient_fds\tclient_procs\tseconds\n' >"$OUT_DIR/cycles.tsv"
cycle=1
while [ "$cycle" -le "$CYCLES" ]; do
    used="$(time_budget_fits "$start_s" "$BUDGET" "$longest")" || {
        log_warn "Run-time budget ${BUDGET}s reached after $done_cycles of $CYCLES cycles (used ${used}s), stopping"
        break
    }
    cyc_start="$(get_monotonic_seconds)"
    # Odd cycles run in discovery order, even cycles in reverse, so signed and
    # unsigned sessions follow each other in both orders.
    if [ $((cycle % 2)) -eq 1 ]; then
        FPS_ORDER="$FPS_TARGETS"
    else
        FPS_ORDER=""
        for tgt in $FPS_TARGETS; do
            FPS_ORDER="$tgt $FPS_ORDER"
        done
    fi
    log_info "Cycle $cycle/$CYCLES order=[$FPS_ORDER]"
    lifecycle_pass "cycle${cycle}" || true
    fps_fd_check "cycle $cycle"
    fds="$FPS_FD_CLIENT"
    procs="$(fps_client_procs)"
    cyc_s=$(($(get_monotonic_seconds) - cyc_start))
    [ "$cyc_s" -gt "$longest" ] && longest="$cyc_s"
    printf '%s\t%s\t%s\t%s\t%s\n' "$cycle" "$FPS_ORDER" "$fds" "$procs" "$cyc_s" >>"$OUT_DIR/cycles.tsv"
    log_info "[FPS-CYCLE] cycle=$cycle client_fds=$fds client_procs=$procs (baseline $base_procs) seconds=$cyc_s"
    if [ "$fds" -gt 0 ]; then
        test_result_record FAIL "cycle $cycle: a client still holds a FastRPC session after the cycle: $FPS_FD_FIRST"
    fi
    if [ "$procs" -gt "$base_procs" ]; then
        test_result_record FAIL "cycle $cycle: $procs fastrpc_test process(es) remain, baseline $base_procs"
    fi
    done_cycles=$((done_cycles + 1))
    cycle=$((cycle + 1))
done

log_file_with_label_escaped FPS-CYCLES "$OUT_DIR/cycles.tsv" 100
if [ "$done_cycles" -eq 0 ]; then
    test_result_finish FAIL "$SUITE_NAME FAIL - the ${BUDGET}s budget left no time for one counted cycle, raise --budget (BUDGET)"
fi
fps_finish "$SUITE_NAME" "$done_cycles/$CYCLES cycles over [$FPS_TARGETS]: every session ran and no client kept a session open$not_cycled"
