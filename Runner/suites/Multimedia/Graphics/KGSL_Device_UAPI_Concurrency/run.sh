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
TESTNAME="KGSL_Device_UAPI_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
trap 'test_result_finish FAIL "KGSL_Device_UAPI_Concurrency interrupted"' HUP INT TERM

DEVICE="/dev/kgsl-3d0"
CASE_TIMEOUT="300"
THREADS="auto"
ITERATIONS="3000"

# usage
# Print supported options without executing validation.
usage() {
    cat <<USAGE
Usage: $0 [options]
Overlapping GETPROPERTY clients: start-gated threads, own and shared fds, data and overlap checked.
  --device <path>        KGSL device node (default /dev/kgsl-3d0)
  --case-timeout <sec>   Deadline for the client run (default 300)
  --threads <n|auto>      Worker threads (n >= 2); auto (or 0) = min(nproc,8) but at least 2 (default auto)
  --iterations <n>        Rounds of three getproperty calls per worker (default 3000)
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
            --threads)
                THREADS="$2"
                ;;
            --iterations)
                ITERATIONS="$2"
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
case "$THREADS" in
    auto|0)
        THREADS_ARG=0
        THREADS_NOTE="auto: client uses min(nproc,8), at least 2, nproc=$(nproc 2>/dev/null || echo unknown)"
        ;;
    *)
        kgsl_require_uint --threads "$THREADS" 2
        THREADS_ARG="$THREADS"
        THREADS_NOTE="set by --threads"
        ;;
esac
kgsl_require_uint --iterations "$ITERATIONS" 1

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
log_info "KGSL_Device_UAPI_Concurrency device=$DEVICE THREADS=$THREADS ($THREADS_NOTE) ITERATIONS=$ITERATIONS timeout=${CASE_TIMEOUT}s evidence=$OUT_DIR"
log_info "kernel: $(uname -r 2>/dev/null)"

kgsl_run_case concurrency --threads "$THREADS_ARG" --iterations "$ITERATIONS"

test_result_finish
