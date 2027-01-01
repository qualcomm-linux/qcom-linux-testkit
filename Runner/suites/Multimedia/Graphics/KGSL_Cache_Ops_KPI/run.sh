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

TESTNAME="KGSL_Cache_Ops_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

DEVICE="/dev/kgsl-3d0"
CLIENT="$TOOLS/kgsl_uapi_client.py"
TIMEOUT="900"
SAMPLES="9"
WARMUP="2"
LOOPS="50"
SIZES_KIB="4 64 1024"
MAX_US=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF2
Usage: $0 [options]
KGSL cache sync ioctl latency per cache mode and size.
  --device <path>  KGSL device node (default /dev/kgsl-3d0)
  --client <path>  KGSL UAPI python client (default Runner/utils/kgsl_uapi_client.py)
  --timeout <sec>  Maximum client runtime (default 900)
  --samples <v>  Measured samples per point (default 9)
  --warmup <v>  Warm-up samples dropped, 0 allowed (default 2)
  --loops <v>  ioctls averaged per sample (default 50)
  --sizes-kib <v>  Space separated buffer sizes in KiB (default 4 64 1024)
  --max-us <v>  Optional median goal in microseconds (cached non-coherent buffers) (default unset)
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
            --samples) SAMPLES="$2" ;;
            --warmup) WARMUP="$2" ;;
            --loops) LOOPS="$2" ;;
            --sizes-kib) SIZES_KIB="$2" ;;
            --max-us) MAX_US="$2" ;;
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
if ! printf '%s\n' "$SAMPLES" | grep -Eq '^[1-9][0-9]{0,8}$'; then
    test_result_finish FAIL "--samples must be a positive decimal integer"
fi
if ! printf '%s\n' "$WARMUP" | grep -Eq '^[0-9]{1,9}$'; then
    test_result_finish FAIL "--warmup must be a non-negative decimal integer"
fi
if ! printf '%s\n' "$LOOPS" | grep -Eq '^[1-9][0-9]{0,8}$'; then
    test_result_finish FAIL "--loops must be a positive decimal integer"
fi
for s in $SIZES_KIB; do
    if ! printf '%s\n' "$s" | grep -Eq '^[1-9][0-9]{0,6}$'; then
        test_result_finish FAIL "--sizes-kib entry $s is not a positive integer"
    fi
done
[ -n "$SIZES_KIB" ] || test_result_finish FAIL "--sizes-kib is empty"
if [ -n "$MAX_US" ] && ! printf '%s\n' "$MAX_US" | grep -Eq '^[0-9]+([.][0-9]+)?$'; then
    test_result_finish FAIL "--max-us must be a non-negative number"
fi

# Seed the clock before the first step, so console timestamps match the job
# (boards boot at 1970 or the build date); durations stay monotonic.
if ! ensure_reasonable_clock; then
    log_warn "System clock is still before 2020: no usable RTC or kernel build time"
fi
wait_for_time_sync || true

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

log_info "Selection: device=$DEVICE client=$CLIENT timeout=${TIMEOUT}s samples=$SAMPLES warmup=$WARMUP loops=$LOOPS sizes_kib=$SIZES_KIB max_us=$MAX_US"
log_info "Environment: kernel=$(uname -r 2>/dev/null) machine=$(uname -m 2>/dev/null) cpus=$(nproc 2>/dev/null || echo unknown)"

kgsl_prepare "$DEVICE" "$CLIENT"

set -- "$CLIENT" kpi --device "$DEVICE"
set -- "$@" --samples "$SAMPLES"
set -- "$@" --warmup "$WARMUP"
set -- "$@" --loops "$LOOPS"
set -- "$@" --sizes-kib "$SIZES_KIB"
if [ -n "$MAX_US" ]; then
    set -- "$@" --max-us "$MAX_US"
fi
set -- "$@" --csv "$OUT_DIR/kgsl_cache_sync_kpi.csv"
kgsl_run_client "$OUT_DIR" "$TIMEOUT" "$@"
kgsl_finish "$OUT_DIR"
