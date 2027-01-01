#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that a CPU memory client and a display client use the last level
# cache path at the same time: on the LLCC interconnect nodes (qns_llcc,
# llcc_mc) the CPU client must raise a CPU-side vote above idle, the display
# path must hold its vote, both must hold together, the provider must
# aggregate both votes, and the kernel log must stay clean.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
[ -f "$TOOLS/lib_display.sh" ] && . "$TOOLS/lib_display.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_interconnect.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_llcc_clients.sh"

TESTNAME="LLCC_Client_Concurrency_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

OUT_DIR="$SCRIPT_DIR/results"
DURATION=20
MEM_MB=auto
INTERFACE=auto
REQUIRED=0

usage() {
    cat <<EOF2
Usage: $0 [options]

  --duration S     Seconds of each phase (idle, cpu only, display only,
                   both), 5 to 300 (default $DURATION). Votes are sampled
                   about every 500 ms.
  --mem-mb N|auto  Memory the CPU client locks and tests, auto is 1024 capped
                   at half of MemAvailable (default $MEM_MB).
  --interface P    interconnect_summary file, auto is the debugfs one
                   (default $INTERFACE).
  --required 0|1   1 reports FAIL instead of SKIP when the interconnect
                   summary or the display is missing (default $REQUIRED).
EOF2
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --duration|--mem-mb|--interface|--required)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --duration) DURATION=$2 ;;
                    --mem-mb) MEM_MB=$2 ;;
                    --interface) INTERFACE=$2 ;;
                    --required) REQUIRED=$2 ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                test_result_finish SKIP "help requested"
                ;;
            *)
                usage
                test_result_finish FAIL "unknown option: $1"
                ;;
        esac
    done
    case "$DURATION" in
        ''|*[!0-9]*) test_result_finish FAIL "--duration must be an integer: $DURATION" ;;
    esac
    if [ "$DURATION" -lt 5 ] || [ "$DURATION" -gt 300 ]; then
        test_result_finish FAIL "--duration must be 5 to 300: $DURATION"
    fi
    case "$MEM_MB" in
        auto) ;;
        ''|*[!0-9]*) test_result_finish FAIL "--mem-mb must be auto or an integer: $MEM_MB" ;;
    esac
    case "$REQUIRED" in
        0|1) ;;
        *) test_result_finish FAIL "--required must be 0 or 1: $REQUIRED" ;;
    esac
}

on_interrupt() {
    stop_clients
    test_result_finish FAIL "interrupted"
}
trap on_interrupt HUP INT TERM
parse_args "$@"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME duration=$DURATION mem-mb=$MEM_MB interface=$INTERFACE required=$REQUIRED"
log_info "Target: $(uname -srm) cores=$(nproc 2>/dev/null)"

# Seed the clock before the first logged verdict, durations stay monotonic.
ensure_reasonable_clock || true
wait_for_time_sync || log_warn "System clock is not synchronized, timestamps in the kernel log window may be off"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies find grep awk sort sleep kill cat; then
    test_result_finish SKIP "required base utilities are unavailable"
fi

if ! llcc_prereqs; then
    test_result_finish_unavailable "$LLCC_SKIP_REQ" "$LLCC_SKIP_REASON"
fi

mark=$(kernel_log_mark 2>/dev/null || true)

# The idle phase (no client, Weston present) is the baseline of the CPU rise.
run_phase idle 0 0 || test_result_finish FAIL "idle phase could not run"
run_phase cpu 1 0 || test_result_finish FAIL "CPU phase could not run"
run_phase display 0 1 || test_result_finish FAIL "display phase could not run"
run_phase both 1 1 || test_result_finish FAIL "concurrent phase could not run"

cpu_rc=0
llcc_cpu_raised cpu || cpu_rc=$?
case "$cpu_rc" in
    0) test_result_record PASS "CPU client raised a CPU-side LLCC vote above idle:$LLCC_RISE_DETAIL" ;;
    2) log_warn "every CPU-side LLCC vote sat at its top already at idle, the CPU rise cannot be judged:$LLCC_RISE_DETAIL" ;;
    *) test_result_record FAIL "CPU client raised no CPU-side LLCC vote above the idle p90:${LLCC_RISE_DETAIL:- no CPU-side consumer sampled} (LLCC-RISE lines above)" ;;
esac

if disp_votes=$(llcc_disp_voting display); then
    test_result_record PASS "display path holds its LLCC vote under the display client: $(printf '%s' "$disp_votes" | tr '\n' ' ')"
else
    test_result_record FAIL "no display-side consumer (MDSS, DPU or GPU) held a vote on the LLCC nodes under the display client (VOTES lines above)"
fi
for dc in $(llcc_phase_consumers display "$LLCC_DISP_ERE"); do
    log_info "LLCC-RISE display $dc (informational, display votes follow the planes, not the client load): $(keyed_samples_rise "$OUT_DIR/votes.txt" idle display "$dc" 2>/dev/null || echo no-idle-sample)"
done

both_cpu_rc=0
llcc_cpu_raised both || both_cpu_rc=$?
both_disp=""
both_disp=$(llcc_disp_voting both) || both_disp=""
if [ "$cpu_rc" = 0 ] && [ "$both_cpu_rc" != 0 ]; then
    test_result_record FAIL "with both clients no CPU-side LLCC vote stayed above idle, the display client starved it:$LLCC_RISE_DETAIL"
elif [ -z "$both_disp" ]; then
    test_result_record FAIL "with both clients no display-side consumer held a vote on the LLCC nodes"
elif [ "$both_cpu_rc" = 0 ] || [ "$cpu_rc" = 2 ]; then
    test_result_record PASS "CPU-side and display-side LLCC votes held together:$LLCC_RISE_DETAIL display $(printf '%s' "$both_disp" | tr '\n' ' ')"
fi

agg_bad=""
for ph in idle cpu display both; do
    agg_rc=0
    llcc_aggregate_check "$ph" || agg_rc=$?
    if [ "$agg_rc" = 0 ]; then
        agg_bad="$agg_bad phase $ph: $(head -n 1 "$OUT_DIR/aggregate_$ph.confirmed");"
    elif [ "$agg_rc" = 2 ]; then
        agg_bad="$agg_bad phase $ph: snapshots unreadable;"
    fi
done
if [ -n "$agg_bad" ]; then
    test_result_record FAIL "an LLCC node kept less than its requests in two consecutive snapshots:$agg_bad"
else
    test_result_record PASS "every LLCC node aggregated all its requests (peak at least the highest request, average at least their sum) in every phase"
fi

if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    kernel_fault_report "$OUT_DIR/kernel-during-test.log" 'llcc|qcom-llcc|drm|msm|dpu' "$OUT_DIR" "the LLCC client run"
    faults=$?
    if [ "$faults" -eq 0 ]; then
        test_result_record FAIL "kernel fault during the LLCC client run: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    elif [ "$faults" -eq 1 ]; then
        test_result_record PASS "no LLCC, display or memory fault in the kernel log during the run"
    fi
else
    log_warn "Kernel log is unavailable, faults during the run were not checked"
fi

test_result_finish
