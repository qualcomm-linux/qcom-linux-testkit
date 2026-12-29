#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Libinput_Debug_Events_Validation"
LAVA_CASE_ID="libinput_debug_events"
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
LIBINPUT_TIMEOUT="${LIBINPUT_TIMEOUT:-20}"
export LIBINPUT_TIMEOUT
EVENTS_SECONDS="${EVENTS_SECONDS:-3}"

usage() {
    cat <<USAGE
Usage: $0 [--require-libinput true|false] [--timeout SECONDS] [--seconds N]
  Runs 'libinput debug-events' for N seconds (default $EVENTS_SECONDS) and
  checks it announces every tagged node (DEVICE_ADDED), then checks that a
  nonexistent --device path is rejected. Uses the libinput tool when installed,
  otherwise the same events from the library API (ctypes, python3).
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --require-libinput) REQUIRE_LIBINPUT="$2"; shift 2 ;;
        --timeout) LIBINPUT_TIMEOUT="$2"; shift 2 ;;
        --seconds) EVENTS_SECONDS="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *)
            usage >&2
            test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM

case "$REQUIRE_LIBINPUT" in
    true|1|yes) REQUIRE=1 ;;
    *) REQUIRE=0 ;;
esac
if ! is_unsigned_number "$EVENTS_SECONDS" || [ "$EVENTS_SECONDS" -eq 0 ]; then
    test_result_finish FAIL "invalid --seconds '$EVENTS_SECONDS', expected a positive integer"
fi

OUT="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT"
mkdir -p "$OUT" || test_result_finish FAIL "cannot create $OUT"

log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r)"
libinput_prepare "$REQUIRE" 0

DBG="$OUT/debug-events.txt"
if [ -n "$LI_BIN" ]; then
    log_info "Method: libinput tool $LI_BIN"
    log_info "Running: timeout $EVENTS_SECONDS libinput debug-events"
    libinput_debug_events "$EVENTS_SECONDS" "$DBG"
    rc=$?
    log_file_tail_with_label LIBINPUT-DEBUG "$DBG" 60
    # 124 (GNU) and 143 (BusyBox, SIGTERM) are the expected end of a bounded run.
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ "$rc" -ne 143 ]; then
        test_result_finish FAIL "libinput debug-events exited with status $rc before the $EVENTS_SECONDS s bound"
    fi
    test_result_record PASS "libinput debug-events ran until the bound (exit $rc)"

    for n in $LI_REQ_NODES; do
        base=$(basename "$n")
        if grep -q -E "(^|[[:space:]])-?${base}[[:space:]]+DEVICE_ADDED" "$DBG"; then
            test_result_record PASS "debug-events announced DEVICE_ADDED for $base"
        else
            test_result_record FAIL "debug-events did not announce DEVICE_ADDED for $base within $EVENTS_SECONDS s"
        fi
    done

    BAD="$OUT/bad-device.txt"
    log_info "Running: timeout $LIBINPUT_TIMEOUT libinput debug-events --device $LIBINPUT_INPUT_DIR/event_none_x"
    timeout "$LIBINPUT_TIMEOUT" libinput debug-events --device "$LIBINPUT_INPUT_DIR/event_none_x" >"$BAD" 2>&1
    brc=$?
    log_file_tail_with_label LIBINPUT-BAD-DEVICE "$BAD" 20
    if [ "$brc" -eq 124 ] || [ "$brc" -eq 143 ]; then
        test_result_record FAIL "debug-events with a nonexistent --device kept running until the timeout instead of failing"
    elif [ "$brc" -eq 0 ]; then
        test_result_record FAIL "debug-events with a nonexistent --device exited 0"
    else
        test_result_record PASS "debug-events rejects a nonexistent --device (exit $brc)"
    fi
    test_result_finish
fi

# No libinput tool on the image (libinput-tools is not packaged): the same
# events debug-events prints come from the library API. A path context is
# created, every tagged node is added, libinput_dispatch runs and
# libinput_get_event is drained for LIBINPUT_EVENT_DEVICE_ADDED.
log_info "Method: ctypes client on $LI_LIB (libinput tool not installed)"
# shellcheck disable=SC2086
libinput_client_run "$LI_LIB" "$DBG" --events --negative $LI_REQ_NODES
crc=$?
log_file_tail_with_label LIBINPUT-EVENTS "$DBG" 60
case "$crc" in
    0) : ;;
    3) test_result_finish FAIL "libinput path context could not be created from $LI_LIB (client exit 3)" ;;
    4) test_result_finish FAIL "libinput library $LI_LIB could not be loaded by the ctypes client (LOADFAIL, exit 4)" ;;
    124) test_result_finish FAIL "ctypes client timed out after $LIBINPUT_TIMEOUT s (exit 124), see LIBINPUT-EVENTS tail" ;;
    *) test_result_finish FAIL "ctypes client script error (exit $crc), see LIBINPUT-EVENTS tail" ;;
esac
test_result_record PASS "libinput path context created and dispatched through the library API"

for n in $LI_REQ_NODES; do
    base=$(basename "$n")
    if grep -q "^EVT 1 DEVICE_ADDED $base\$" "$DBG"; then
        test_result_record PASS "library queued DEVICE_ADDED for $base"
    else
        test_result_record FAIL "no DEVICE_ADDED event for $base after libinput_path_add_device and libinput_dispatch"
    fi
done

if grep -q '^NEG 1 .* result=null' "$DBG"; then
    test_result_record PASS "a nonexistent event path is rejected with NULL"
else
    test_result_record FAIL "libinput_path_add_device accepted a nonexistent event path"
fi
test_result_finish
