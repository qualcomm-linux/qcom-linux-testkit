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

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pcie_rebind.sh"

TESTNAME="PCIe_Endpoint_Rebind_Negative_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$PWD/results/$TESTNAME"
TIMEOUT="20"
BDFS=""
EXCLUDE=""
ALLOW_STORAGE=0
WORKER_PIDS=""

usage() {
    cat <<EOF
Usage: $0 [options]
  --timeout N  seconds to wait for each remove, re-enumeration and settle (default 20)
  --bdfs "<bdf> ..."   only test these endpoints (default: every safe endpoint)
  --exclude "<bdf> ..." never touch these endpoints
  --allow-storage 0|1  also test storage endpoints when the root device cannot
                       be traced to a block device (default 0)
  -h, --help           show this help
The root file system device and the default-route network device are never
touched. Needs root. Disruptive to the endpoint only (not a reset).
EOF
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

cleanup() {
    for cl_pid in $WORKER_PIDS; do
        kill "$cl_pid" 2>/dev/null || true
    done
    pcirb_restore
    rm -f "${PCIRB_DMESG_FILE:-}"
}
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
    case "$1" in
        --timeout) TIMEOUT="${2:-}"; shift 2 ;;
        --bdfs) BDFS="${2:-}"; shift 2 ;;
        --exclude) EXCLUDE="${2:-}"; shift 2 ;;
        --allow-storage) ALLOW_STORAGE="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "usage requested, nothing run" ;;
        *) usage; test_result_finish FAIL "unknown option '$1'" ;;
    esac
done

if ! pcirb_is_uint "$TIMEOUT" || [ "$TIMEOUT" -lt 1 ]; then
    test_result_finish FAIL "invalid --timeout '$TIMEOUT' (positive integer)"
fi

case "$ALLOW_STORAGE" in
    0|1) ;;
    *) test_result_finish FAIL "invalid --allow-storage '$ALLOW_STORAGE' (0 or 1)" ;;
esac
# shellcheck disable=SC2034
PCIRB_BDFS="$BDFS"
# shellcheck disable=SC2034
PCIRB_EXCLUDE="$EXCLUDE"
# shellcheck disable=SC2034
PCIRB_ALLOW_STORAGE="$ALLOW_STORAGE"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME Testcase"
log_info "Configuration: timeout=$TIMEOUT bdfs='${BDFS:-all}' exclude='${EXCLUDE:-none}' allow_storage=$ALLOW_STORAGE"

pcirb_prepare "$OUT_DIR"
pcirb_dmesg_mark
if [ "${PCIRB_DMESG_OK:-0}" != 1 ]; then
    log_warn "dmesg is not readable, kernel log checks will SKIP"
fi

# pcirb_baseline <bdf>: print the recorded baseline snapshot.
baseline_of() {
    cat "$OUT_DIR/baseline_$1.txt"
}

# set_list: sorted list of every PCI function (for invariance checks).
set_list() {
    find "$PCIRB_SYSFS/bus/pci/devices" -mindepth 1 -maxdepth 1 2>/dev/null | sed 's,.*/,,' | sort
}
SET_BEFORE="$(set_list)"
printf '%s\n' "$SET_BEFORE" >"$OUT_DIR/functions_before.txt"

check_set_invariance() {
    SET_AFTER="$(set_list)"
    if [ "$SET_AFTER" = "$SET_BEFORE" ]; then
        test_result_record PASS "$1: PCI function set unchanged ($(printf '%s\n' "$SET_AFTER" | wc -l | tr -d ' ') functions)"
    else
        printf '%s\n' "$SET_AFTER" >"$OUT_DIR/functions_after_$2.txt"
        test_result_record FAIL "$1: PCI function set changed (before/after in $OUT_DIR, missing: $(printf '%s\n%s\n' "$SET_BEFORE" "$SET_AFTER" | sort | uniq -u | tr '\n' ' '))"
    fi
}


other_driver() {
    for od_d in "$PCIRB_SYSFS"/bus/pci/drivers/*; do
        [ -w "$od_d/unbind" ] || continue
        if [ "$(basename "$od_d")" != "$1" ]; then
            printf '%s\n' "$od_d"
            return 0
        fi
    done
    return 1
}

# expect_reject <label> <value> <file> <bdf>: the write must fail and the
# endpoint must be unchanged.
expect_reject() {
    er_base="$(baseline_of "$4")"
    if pcirb_write "$2" "$3"; then
        test_result_record FAIL "$1: write '$2' to $3 was accepted, expected an error"
        pcirb_touch "$4" "$er_base"
        pcirb_restore || true
        return
    fi
    log_info "$1: rejected as expected ($PCIRB_REASON)"
    if [ -d "$(pcirb_dev "$4")" ] && pcirb_compare "$er_base" "$(pcirb_snapshot "$4")"; then
        test_result_record PASS "$1: rejected and $4 unchanged"
    else
        test_result_record FAIL "$1: rejected but $4 changed: $PCIRB_REASON"
    fi
}

# expect_noop <label> <value> <file> <bdf>: the write succeeds and nothing changes.
expect_noop() {
    en_base="$(baseline_of "$4")"
    if ! pcirb_write "$2" "$3"; then
        test_result_record FAIL "$1: $PCIRB_REASON"
        return
    fi
    if [ -d "$(pcirb_dev "$4")" ] && pcirb_compare "$en_base" "$(pcirb_snapshot "$4")"; then
        test_result_record PASS "$1: accepted as a no-op and $4 unchanged"
    else
        test_result_record FAIL "$1: $4 changed after write '$2': $PCIRB_REASON"
        pcirb_touch "$4" "$en_base"
        pcirb_restore || true
    fi
}

BOGUS="ffff:ff:1f.7"
for bdf in $PCIRB_ELIGIBLE; do
    base="$(baseline_of "$bdf")"
    drv="$(pcirb_field "$base" drv)"
    log_info "== endpoint $bdf: $base"
    expect_reject "remove with invalid value" "x" "$(pcirb_dev "$bdf")/remove" "$bdf"
    expect_noop "remove with 0" 0 "$(pcirb_dev "$bdf")/remove" "$bdf"
    expect_noop "rescan with 0" 0 "$PCIRB_SYSFS/bus/pci/rescan" "$bdf"
    expect_reject "rescan with invalid value" "x" "$PCIRB_SYSFS/bus/pci/rescan" "$bdf"
    if [ -z "$drv" ]; then
        test_result_record SKIP "$bdf has no bound driver, driver attribute negatives not run"
        continue
    fi
    ddir="$PCIRB_SYSFS/bus/pci/drivers/$drv"
    if [ ! -w "$ddir/unbind" ] || [ ! -w "$ddir/bind" ]; then
        test_result_record SKIP "$bdf driver $drv has no writable bind/unbind"
        continue
    fi
    expect_reject "unbind of nonexistent $BOGUS" "$BOGUS" "$ddir/unbind" "$bdf"
    expect_reject "bind of nonexistent $BOGUS" "$BOGUS" "$ddir/bind" "$bdf"
    expect_reject "bind of already bound $bdf" "$bdf" "$ddir/bind" "$bdf"
    expect_reject "unbind with garbage" "not-a-bdf" "$ddir/unbind" "$bdf"
    if odir=$(other_driver "$drv"); then
        expect_reject "unbind of $bdf through foreign driver $(basename "$odir")" "$bdf" "$odir/unbind" "$bdf"
    else
        test_result_record SKIP "$bdf foreign-driver unbind not run: no other PCI driver with unbind"
    fi
    if [ "$(pcirb_field "$(pcirb_snapshot "$bdf")" drv)" = "$drv" ]; then
        test_result_record PASS "$bdf still bound to $drv after all negatives"
    else
        test_result_record FAIL "$bdf lost driver $drv after negative writes"
    fi
done

check_set_invariance "end of run" end
pcirb_kernel_check negative "$OUT_DIR"
test_result_finish
