#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_display.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kgsl.sh"
TESTNAME="KGSL_Device_UAPI_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
trap 'test_result_finish FAIL "KGSL UAPI validation interrupted"' HUP INT TERM

DEVICE="/dev/kgsl-3d0"
CASES="all"
CASE_TIMEOUT="45"
TOTAL_BUDGET="900"
ALL_CASES="version version_size device_info mmu_interrupt gpu_model speed_bin truncated_buffer null_buffer invalid_type shadow_map shadow_refused read_write malformed_ioctl fork_fd multi_open ptrace_peek"

# usage
# Print supported options without executing validation.
usage() {
    cat <<USAGE
Usage: $0 [options]
Validate the KGSL device UAPI (GETPROPERTY, memstore mapping, malformed ioctls,
fork, many opens, ptrace) through the bundled python3 ctypes client.
  --device <path>        KGSL device node (default /dev/kgsl-3d0)
  --cases <list>         Comma separated sub-cases or all (default all):
                         $ALL_CASES
  --case-timeout <sec>   Deadline for one sub-case (default 45)
  --total-budget <sec>   Deadline for all sub-cases (default 900); cases not
                         started by then FAIL as not run
USAGE
}

# parse_args <arguments>...
# Parse explicit values before touching the device.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ] || [ "$1" = -h ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --device)
                DEVICE="$2"
                ;;
            --cases)
                CASES="$2"
                ;;
            --case-timeout)
                CASE_TIMEOUT="$2"
                ;;
            --total-budget)
                TOTAL_BUDGET="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"


kgsl_require_uint --case-timeout "$CASE_TIMEOUT" 1 999999
kgsl_require_uint --total-budget "$TOTAL_BUDGET" 1 999999
if [ "$CASES" = all ]; then
    CASES="$ALL_CASES"
else
    CASES=$(printf '%s\n' "$CASES" | tr ',' ' ')
    for c in $CASES; do
        case " $ALL_CASES " in
            *" $c "*) ;;
            *) test_result_finish FAIL "Unknown sub-case=$c, supported: $ALL_CASES" ;;
        esac
    done
fi
# Seed the wall clock once before the first measurement; durations stay
# monotonic because NTP can still step the clock.
ensure_reasonable_clock || true
if ! wait_for_time_sync; then
    log_warn "system clock is not synchronized, log timestamps may be inconsistent"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies grep awk sed tr mkdir mktemp date; then
    test_result_finish SKIP "Required shell tools are unavailable"
fi
CLIENT="$TOOLS/kgsl_uapi_client.py"
if ! command -v python3 >/dev/null 2>&1; then
    test_result_finish SKIP "python3 is not installed, the KGSL UAPI client cannot run"
fi
if [ ! -r "$CLIENT" ]; then
    test_result_finish FAIL "Bundled client $CLIENT is missing"
fi
if [ ! -c "$DEVICE" ]; then
    kgsl_device_absent_finish "$DEVICE"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
log_info "KGSL UAPI validation device=$DEVICE cases=$CASES timeout=${CASE_TIMEOUT}s evidence=$OUT_DIR"
if [ -e /sys/class/kgsl/kgsl-3d0/device ]; then
    log_info "KGSL device link: $(readlink -f /sys/class/kgsl/kgsl-3d0/device 2>/dev/null)"
fi
log_info "kernel: $(uname -r 2>/dev/null)"

START_TS=$(get_monotonic_seconds)
for case_name in $CASES; do
    now_ts=$(get_monotonic_seconds)
    elapsed=$((now_ts - START_TS))
    if [ "$elapsed" -ge "$TOTAL_BUDGET" ]; then
        test_result_record FAIL "$case_name: not run, total budget ${TOTAL_BUDGET}s used up (elapsed=${elapsed}s)"
        continue
    fi
    kgsl_run_case "$case_name"
done
log_info "KGSL UAPI validation elapsed=$(( $(get_monotonic_seconds) - START_TS ))s budget=${TOTAL_BUDGET}s"

test_result_finish
