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

TESTNAME="KGSL_Cache_Ops_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

DEVICE="/dev/kgsl-3d0"
CLIENT="$TOOLS/kgsl_uapi_client.py"
TIMEOUT="900"
THREADS="auto"
LOOPS="200"
SIZE_KIB="64"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF2
Usage: $0 [options]
Overlapping KGSL cache maintenance clients on shared and private buffers.
  --device <path>  KGSL device node (default /dev/kgsl-3d0)
  --client <path>  KGSL UAPI python client (default Runner/utils/kgsl_uapi_client.py)
  --timeout <sec>  Maximum client runtime (default 900)
  --threads <v>  Worker threads, auto = one per online CPU (/sys/devices/system/cpu/online),
                 at least 2 (default auto)
  --loops <v>  Loops per thread (default 200)
  --size-kib <v>  Buffer size in KiB, at least 16 (default 64)
EOF2
}

# parse_args <arguments>...
# Parse explicit values before touching the device.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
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
            --device) DEVICE="$2" ;;
            --client) CLIENT="$2" ;;
            --timeout) TIMEOUT="$2" ;;
            --threads) THREADS="$2" ;;
            --loops) LOOPS="$2" ;;
            --size-kib) SIZE_KIB="$2" ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

trap kgsl_on_signal HUP INT TERM

parse_args "$@"

if ! printf '%s\n' "$TIMEOUT" | grep -Eq '^[1-9][0-9]{0,5}$'; then
    test_result_finish FAIL "--timeout must be a positive decimal integer"
fi
# The thread count is a DUT capacity: one thread per online CPU, detected here
# unless --threads names it. Two is the least that can overlap, not a target value.
case "$THREADS" in
    auto|0)
        THREADS=$(online_cpu_count)
        THREADS_SOURCE="detected, online CPUs (/sys/devices/system/cpu/online, else /proc/cpuinfo)"
        if [ "$THREADS" -lt 2 ]; then
            THREADS_SOURCE="$THREADS_SOURCE ($THREADS), raised to the overlap minimum 2"
            THREADS=2
        fi
        ;;
    *)
        if ! printf '%s\n' "$THREADS" | grep -Eq '^[1-9][0-9]{0,5}$'; then
            test_result_finish FAIL "--threads must be auto or a positive decimal integer, got $THREADS"
        fi
        THREADS_SOURCE="cli --threads"
        ;;
esac
if ! printf '%s\n' "$LOOPS" | grep -Eq '^[1-9][0-9]{0,8}$'; then
    test_result_finish FAIL "--loops must be a positive decimal integer"
fi
if ! printf '%s\n' "$SIZE_KIB" | grep -Eq '^[1-9][0-9]{1,6}$' || [ "$SIZE_KIB" -lt 16 ]; then
    test_result_finish FAIL "--size-kib must be a decimal integer of at least 16"
fi

# Seed the clock before the first step, so console timestamps match the job
# (boards boot at 1970 or the build date); durations stay monotonic.
if ! ensure_reasonable_clock; then
    log_warn "System clock is still before 2020: no usable RTC or kernel build time"
fi
wait_for_time_sync || true

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

log_info "Selection: device=$DEVICE client=$CLIENT timeout=${TIMEOUT}s threads=$THREADS loops=$LOOPS size_kib=$SIZE_KIB"
log_info "[config] threads=$THREADS source=$THREADS_SOURCE"
log_info "Environment: kernel=$(uname -r 2>/dev/null) machine=$(uname -m 2>/dev/null) cpus=$(nproc 2>/dev/null || echo unknown)"

kgsl_prepare "$DEVICE" "$CLIENT"

set -- "$CLIENT" concurrency --device "$DEVICE"
set -- "$@" --threads "$THREADS"
set -- "$@" --loops "$LOOPS"
set -- "$@" --size-kib "$SIZE_KIB"
kgsl_run_client "$OUT_DIR" "$TIMEOUT" "$@"
kgsl_finish "$OUT_DIR"
