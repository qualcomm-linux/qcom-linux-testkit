#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that a CPU memory client and a display client use the last level
# cache at the same time: the downstream or posted LLCC slice status or
# perfmon counters must grow under each client alone, keep growing when both
# run together, and the kernel log must stay clean.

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

  --duration S     Seconds of each phase (cpu only, display only, both),
                   5 to 300 (default $DURATION).
  --mem-mb N|auto  Memory the CPU client locks and tests, auto is 1024 capped
                   at half of MemAvailable (default $MEM_MB).
  --interface P    LLCC slice status or perfmon file or directory, auto
                   searches debugfs and sysfs (default $INTERFACE).
  --required 0|1   1 reports FAIL instead of SKIP when the LLCC slice
                   interface or the display is missing (default $REQUIRED).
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
# shellcheck disable=SC2034 # Read by lib_llcc_clients.sh.
SLICE_LIST="$OUT_DIR/slice_files.txt"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME duration=$DURATION mem-mb=$MEM_MB interface=$INTERFACE required=$REQUIRED"
log_info "Target: $(uname -srm) cores=$(nproc 2>/dev/null)"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies find grep awk sort sleep kill; then
    test_result_finish SKIP "required base utilities are unavailable"
fi

if ! llcc_prereqs; then
    test_result_finish_unavailable "$LLCC_SKIP_REQ" "$LLCC_SKIP_REASON"
fi

ensure_reasonable_clock || true
wait_for_time_sync || log_warn "System clock is not synchronized, timestamps in the kernel log window may be off"

mark=$(kernel_log_mark 2>/dev/null || true)

# The idle phase (no client, Weston present) is the baseline: a counter counts
# as client-driven only when it grows more than twice its idle growth.
run_phase idle 0 0 || test_result_finish FAIL "idle phase could not run"
run_phase cpu 1 0 || test_result_finish FAIL "CPU phase could not run"
run_phase display 0 1 || test_result_finish FAIL "display phase could not run"
run_phase both 1 1 || test_result_finish FAIL "concurrent phase could not run"

driven_list cpu >"$OUT_DIR/grown_cpu.txt"
driven_list display >"$OUT_DIR/grown_display.txt"
driven_list both >"$OUT_DIR/grown_both.txt"

if [ -s "$OUT_DIR/grown_cpu.txt" ]; then
    test_result_record PASS "LLCC counters grew above the idle baseline under the CPU client: $(wc -l <"$OUT_DIR/grown_cpu.txt") slice file(s)"
else
    test_result_record FAIL "no LLCC slice counter grew above its idle growth under the CPU memory client alone (deltas in the LLCC-DELTA lines above)"
fi
if [ -s "$OUT_DIR/grown_display.txt" ]; then
    test_result_record PASS "LLCC counters grew above the idle baseline under the display client: $(wc -l <"$OUT_DIR/grown_display.txt") slice file(s)"
else
    test_result_record FAIL "no LLCC slice counter grew above its idle growth under the display client alone (deltas in the LLCC-DELTA lines above)"
fi

starved=""
cat "$OUT_DIR/grown_cpu.txt" "$OUT_DIR/grown_display.txt" | sort -u >"$OUT_DIR/grown_single.txt"
while IFS= read -r st_f; do
    [ -n "$st_f" ] || continue
    if ! grep -qxF "$st_f" "$OUT_DIR/grown_both.txt"; then
        starved="$starved $st_f"
    fi
done <"$OUT_DIR/grown_single.txt"
if [ -n "$starved" ]; then
    test_result_record FAIL "LLCC slice counter(s) that grew under one client stopped growing with both clients: $starved"
elif [ -s "$OUT_DIR/grown_both.txt" ]; then
    test_result_record PASS "every slice counter active under one client kept growing with both clients: $(wc -l <"$OUT_DIR/grown_both.txt") file(s)"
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
