#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Libinput_Device_Enumeration_Stability"
LAVA_CASE_ID="libinput_device_enumeration_stability"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"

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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    echo "$LAVA_CASE_ID FAIL" > "$RES_FILE"
    exit 0
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_libinput.sh"

REQUIRE_LIBINPUT="${REQUIRE_LIBINPUT:-false}"
LIBINPUT_TIMEOUT="${LIBINPUT_TIMEOUT:-60}"
export LIBINPUT_TIMEOUT
ITERATIONS="${ITERATIONS:-50}"
DURATION="${DURATION:-0}"

cleanup_load() { :; }

usage() {
    cat <<USAGE
Usage: $0 [--require-libinput true|false] [--iterations N] [--duration SECONDS]
          [--timeout SECONDS]
  Creates and destroys a libinput path context N times (default $ITERATIONS),
  or until DURATION seconds elapsed when given, enumerating every tagged
  node each time. Every iteration must add the same nodes, leave no leaked
  file descriptor and the kernel log must stay free of new input errors.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --require-libinput) REQUIRE_LIBINPUT="$2"; shift 2 ;;
        --iterations) ITERATIONS="$2"; shift 2 ;;
        --duration) DURATION="$2"; shift 2 ;;
        --timeout) LIBINPUT_TIMEOUT="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *)
            usage >&2
            test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
trap 'cleanup_load; test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM

case "$REQUIRE_LIBINPUT" in
    true|1|yes) REQUIRE=1 ;;
    *) REQUIRE=0 ;;
esac
libinput_check_uint ITERATIONS "$ITERATIONS"
libinput_check_uint DURATION "$DURATION"
libinput_check_uint LIBINPUT_TIMEOUT "$LIBINPUT_TIMEOUT"
if [ "$ITERATIONS" -lt 1 ]; then
    test_result_finish FAIL "ITERATIONS must be at least 1"
fi

OUT="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT"
mkdir -p "$OUT" || test_result_finish FAIL "cannot create $OUT"

log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r), iterations=$ITERATIONS duration=${DURATION}s"
libinput_prepare "$REQUIRE" 0
if [ "$LI_HAVE_PY" -ne 1 ]; then
    test_result_finish SKIP "python3 is not installed, the stability client is a ctypes client"
fi
NREQ=$(libinput_count_nodes)
KBASE=$(libinput_kernel_baseline)
MEM0=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null)

# Rounds of 10 passes keep one client process per round; DURATION bounds rounds.
START=$(get_monotonic_seconds)
done_iter=0
round=0
while :; do
    left=$((ITERATIONS - done_iter))
    if [ "$DURATION" -gt 0 ]; then
        now=$(get_monotonic_seconds)
        if [ $((now - START)) -ge "$DURATION" ]; then
            break
        fi
        left=10
    elif [ "$left" -le 0 ]; then
        break
    fi
    if [ "$left" -gt 10 ]; then
        left=10
    fi
    round=$((round + 1))
    # shellcheck disable=SC2086
    libinput_client_run "$LI_LIB" "$OUT/round-$round.txt" --repeat "$left" $LI_REQ_NODES
    rc=$?
    ok=$(grep -c "^ITER [0-9]* created=1 added=$NREQ failed=0 " "$OUT/round-$round.txt")
    fd_first=$(sed -n 's/^ITER 1 .* fds=//p' "$OUT/round-$round.txt")
    fd_last=$(grep '^ITER ' "$OUT/round-$round.txt" | tail -n 1 | sed -n 's/.* fds=//p')
    log_info "round $round: iterations $((done_iter + 1))..$((done_iter + left)) rc=$rc good=$ok/$left fds first=$fd_first last=$fd_last"
    if [ "$rc" -ne 0 ] || [ "$ok" -ne "$left" ]; then
        log_file_tail_with_label "LIBINPUT-round-$round" "$OUT/round-$round.txt" 40
        test_result_finish FAIL "round $round (iterations $((done_iter + 1))..$((done_iter + left))): exit $rc, only $ok of $left passes enumerated all $NREQ nodes"
    fi
    if [ "$fd_first" != "$fd_last" ]; then
        log_file_tail_with_label "LIBINPUT-round-$round" "$OUT/round-$round.txt" 40
        test_result_finish FAIL "round $round leaked file descriptors: $fd_first open at pass 1, $fd_last after pass $left"
    fi
    done_iter=$((done_iter + left))
done
ELAPSED=$(( $(get_monotonic_seconds) - START ))
MEM1=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null)
log_info "completed $done_iter iterations in $ELAPSED s, MemAvailable ${MEM0:-?} kB -> ${MEM1:-?} kB (reported, not gated: system-wide)"
test_result_record PASS "$done_iter create/add/unref iterations each enumerated all $NREQ nodes with stable descriptor count"

errs=$(libinput_new_kernel_errors "$KBASE")
if [ -n "$errs" ]; then
    printf '%s\n' "$errs" | head -n 20
    test_result_record FAIL "new input/evdev kernel errors during the stability run"
else
    test_result_record PASS "no new input/evdev kernel errors during the stability run"
fi
test_result_finish
