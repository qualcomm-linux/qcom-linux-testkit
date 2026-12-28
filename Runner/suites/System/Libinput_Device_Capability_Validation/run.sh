#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Libinput_Device_Capability_Validation"
LAVA_CASE_ID="libinput_device_capability"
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
  Compares the capabilities libinput reports for every tagged event node
  with the classes udev assigned (keyboard, pointer, touch, tablet).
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

OUT="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT"
mkdir -p "$OUT" || test_result_finish FAIL "cannot create $OUT"

log_info "Starting $TESTNAME on $(uname -n) kernel $(uname -r)"
libinput_prepare "$REQUIRE" 0
if [ "$LI_HAVE_PY" -ne 1 ]; then
    test_result_finish SKIP "python3 is not installed, the capability query uses the libinput C API through ctypes"
fi

# shellcheck disable=SC2086
libinput_client_run "$LI_LIB" "$OUT/client.txt" $LI_REQ_NODES
crc=$?
log_file_tail_with_label LIBINPUT-CLIENT "$OUT/client.txt" 60
if [ "$crc" -ne 0 ]; then
    test_result_finish FAIL "ctypes client could not create a libinput path context from $LI_LIB (exit $crc)"
fi

checked=0
for n in $LI_REQ_NODES; do
    line=$(grep "^DEV 1 $n " "$OUT/client.txt" | head -n 1)
    if [ -z "$line" ]; then
        test_result_record FAIL "$n was not enumerated, its capabilities cannot be compared"
        continue
    fi
    got=$(printf '%s\n' "$line" | sed -n 's/.* caps=\([^ ]*\) .*/\1/p' | tr ',' ' ')
    want=$(libinput_class_caps "$n")
    log_info "$n libinput caps=[$got] udev-implied caps=[$want]"
    if [ "$got" = "none" ]; then
        test_result_record FAIL "$n has no libinput capability although udev tags it ID_INPUT=1 ($want)"
        continue
    fi
    miss=""
    for w in $want; do
        case " $got " in
            *" $w "*) : ;;
            *) miss="$miss $w" ;;
        esac
    done
    checked=$((checked + 1))
    if [ -n "$miss" ]; then
        test_result_record FAIL "$n lacks libinput capability$miss implied by its udev tags (libinput reports: $got)"
    else
        test_result_record PASS "$n capabilities [$got] cover the udev-implied set [$want]"
    fi
done
if [ "$checked" -eq 0 ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_finish SKIP "no node produced a capability comparison"
fi
test_result_finish
