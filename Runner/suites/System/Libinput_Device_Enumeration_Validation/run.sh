#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Libinput_Device_Enumeration_Validation"
LAVA_CASE_ID="libinput_device_enumeration"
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

usage() {
    cat <<USAGE
Usage: $0 [--require-libinput true|false] [--timeout SECONDS]
  --require-libinput  FAIL instead of SKIP when libinput.so.10 is absent
                      (default: $REQUIRE_LIBINPUT)
  --timeout           bound of every libinput command (default: $LIBINPUT_TIMEOUT)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --require-libinput) REQUIRE_LIBINPUT="$2"; shift 2 ;;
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
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal"' HUP INT TERM

case "$REQUIRE_LIBINPUT" in
    true|1|yes) REQUIRE=1 ;;
    *) REQUIRE=0 ;;
esac
if ! is_unsigned_number "$LIBINPUT_TIMEOUT" || [ "$LIBINPUT_TIMEOUT" -eq 0 ]; then
    test_result_finish FAIL "invalid --timeout '$LIBINPUT_TIMEOUT', expected a positive integer"
fi

OUT="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT"
mkdir -p "$OUT" || test_result_finish FAIL "cannot create $OUT"

log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r)"
libinput_prepare "$REQUIRE" 0

# Method 1: the libinput tool, matched by kernel node.
if [ -n "$LI_BIN" ]; then
    if libinput_tool_nodes "$OUT/tool-nodes.txt"; then
        log_info "libinput list-devices reported: $(tr '\n' ' ' <"$OUT/tool-nodes.txt")"
        tm=""
        for n in $LI_REQ_NODES; do
            if grep -qx "$n" "$OUT/tool-nodes.txt"; then
                log_info "list-devices: $n listed"
            else
                tm="$tm $n"
            fi
        done
        if [ -n "$tm" ]; then
            log_file_tail_with_label LIBINPUT-LIST "$OUT/tool-nodes.txt.raw" 60
            test_result_record FAIL "libinput list-devices does not list tagged event node(s):$tm"
        else
            test_result_record PASS "libinput list-devices lists every tagged event node"
        fi
    else
        log_file_tail_with_label LIBINPUT-LIST "$OUT/tool-nodes.txt.raw" 40
        test_result_record FAIL "libinput list-devices failed (exit status above), no device list"
    fi
    DBG="$OUT/debug-events.txt"
    libinput_debug_events 3 "$DBG"
    dbg_rc=$?
    if [ "$dbg_rc" -eq 0 ] || [ "$dbg_rc" -eq 124 ] || [ "$dbg_rc" -eq 143 ]; then
        test_result_record PASS "libinput debug-events started and ran until the 3 s bound (exit $dbg_rc)"
    else
        log_file_tail_with_label LIBINPUT-DEBUG "$DBG" 40
        test_result_record FAIL "libinput debug-events exited with status $dbg_rc before the bound"
    fi
fi

# Method 2: the ctypes client (the only method without the tool).
if [ "$LI_HAVE_PY" -eq 1 ]; then
    # shellcheck disable=SC2086
    libinput_client_run "$LI_LIB" "$OUT/client.txt" --negative $LI_REQ_NODES
    crc=$?
    log_file_tail_with_label LIBINPUT-CLIENT "$OUT/client.txt" 60
    if [ "$crc" -ne 0 ]; then
        test_result_record FAIL "ctypes client could not create a libinput path context from $LI_LIB (exit $crc)"
    else
        cm=""
        for n in $LI_REQ_NODES; do
            base=$(basename "$n")
            if grep -q "^DEV 1 $n sysname=$base " "$OUT/client.txt"; then
                log_info "ctypes: $n added, sysname=$base"
            else
                cm="$cm $n"
            fi
        done
        if [ -n "$cm" ]; then
            test_result_record FAIL "libinput_path_add_device returned no device with a matching sysname for:$cm"
        else
            test_result_record PASS "libinput_path_add_device returned a device with matching sysname for every tagged node"
        fi
        if grep -q '^NEG 1 .* result=null' "$OUT/client.txt"; then
            test_result_record PASS "a nonexistent event path is rejected with NULL and the context stays usable"
        else
            test_result_record FAIL "libinput_path_add_device accepted a nonexistent event path"
        fi
    fi
fi

test_result_finish
