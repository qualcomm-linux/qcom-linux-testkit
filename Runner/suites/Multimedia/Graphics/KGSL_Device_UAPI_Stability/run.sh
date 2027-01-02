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
TESTNAME="KGSL_Device_UAPI_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
trap 'test_result_finish FAIL "KGSL_Device_UAPI_Stability interrupted"' HUP INT TERM

DEVICE="/dev/kgsl-3d0"
CASE_TIMEOUT="900"
ITERATIONS="1000"
OPEN_ITERATIONS="50"
DURATION="0"
MAX_SLAB_GROWTH_KB="0"

# usage
# Print supported options without executing validation.
usage() {
    cat <<USAGE
Usage: $0 [options]
Bounded repetition: getproperty rounds plus open/mmap/close cycles with fd and thread drift checks.
  --device <path>        KGSL device node (default /dev/kgsl-3d0)
  --case-timeout <sec>   Deadline for the client run (default 900)
  --iterations <n>        getproperty rounds per cycle (default 1000)
  --open-iterations <n>   open, getproperty, memstore mmap, close cycles per round (default 50)
  --max-slab-growth-kb <n> FAIL when SUnreclaim grows more than n kB, 0 = report only (default 0)
  --duration <n>          Seconds to keep repeating rounds, 0 = one round (default 0)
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
            --case-timeout)
                CASE_TIMEOUT="$2"
                ;;
            --iterations)
                ITERATIONS="$2"
                ;;
            --open-iterations)
                OPEN_ITERATIONS="$2"
                ;;
            --max-slab-growth-kb)
                MAX_SLAB_GROWTH_KB="$2"
                ;;
            --duration)
                DURATION="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"


kgsl_require_uint --case-timeout "$CASE_TIMEOUT" 1
kgsl_require_uint --iterations "$ITERATIONS" 1
kgsl_require_uint --open-iterations "$OPEN_ITERATIONS" 1
kgsl_require_uint --max-slab-growth-kb "$MAX_SLAB_GROWTH_KB" 0
kgsl_require_uint --duration "$DURATION" 0
# The client checks the duration between rounds, so the last round, the
# interpreter start and the counter settle run past it: keep 60 s of margin.
if [ "$DURATION" -gt 0 ] && [ $((DURATION + 60)) -gt "$CASE_TIMEOUT" ]; then
    test_result_finish FAIL "--duration $DURATION needs --case-timeout of at least $((DURATION + 60)) (duration plus 60 s for the last round and client start), got --case-timeout $CASE_TIMEOUT"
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
log_info "KGSL_Device_UAPI_Stability device=$DEVICE ITERATIONS=$ITERATIONS OPEN_ITERATIONS=$OPEN_ITERATIONS DURATION=$DURATION timeout=${CASE_TIMEOUT}s evidence=$OUT_DIR"
log_info "kernel: $(uname -r 2>/dev/null)"

kgsl_run_case stability --iterations "$ITERATIONS" --open-iterations "$OPEN_ITERATIONS" --duration "$DURATION" --max-slab-growth-kb "$MAX_SLAB_GROWTH_KB"

test_result_finish
