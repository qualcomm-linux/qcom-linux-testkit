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

TESTNAME="PCIe_Endpoint_Rebind_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$PWD/results/$TESTNAME"
CYCLES="3"
TIMEOUT="20"
BDFS=""
EXCLUDE=""
ALLOW_STORAGE=0
WORKER_PIDS=""

usage() {
    cat <<EOF
Usage: $0 [options]
  --cycles N  number of cycles per endpoint and method (default 3)
  --timeout N  seconds to wait for each remove, re-enumeration and settle (default 20)
  --bdfs "<bdf> ..."   only test these endpoints (default: every safe endpoint)
  --exclude "<bdf> ..." never touch these endpoints
  --allow-storage 0|1  also test storage endpoints when the root device cannot
                       be traced to a block device (default 0)
  -h, --help           show this help
Devices behind mounted file systems (network ones included), swap and the
default-route network link are never touched. Needs root. Disruptive to the endpoint only (not a reset).
EOF
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

cleanup() {
    for cl_pid in $WORKER_PIDS; do
        kill "$cl_pid" 2>/dev/null || true
    done
    pcirb_cleanup_run
}
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
    case "$1" in
        --cycles) CYCLES="${2:-}"; shift 2 ;;
        --timeout) TIMEOUT="${2:-}"; shift 2 ;;
        --bdfs) BDFS="${2:-}"; shift 2 ;;
        --exclude) EXCLUDE="${2:-}"; shift 2 ;;
        --allow-storage) ALLOW_STORAGE="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "usage requested, nothing run" ;;
        *) usage; test_result_finish FAIL "unknown option '$1'" ;;
    esac
done

if ! pcirb_is_uint "$CYCLES" || [ "$CYCLES" -lt 1 ]; then
    test_result_finish FAIL "invalid --cycles '$CYCLES' (positive integer)"
fi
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
log_info "Configuration: cycles=$CYCLES timeout=$TIMEOUT bdfs='${BDFS:-all}' exclude='${EXCLUDE:-none}' allow_storage=$ALLOW_STORAGE"

pcirb_clock_prepare
pcirb_prepare "$OUT_DIR"
pcirb_dmesg_mark "$OUT_DIR"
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


run_kind() {
    rk_bdf="$1"
    rk_kind="$2"
    rk_base="$(baseline_of "$rk_bdf")"
    rk_i=1
    rk_rc=0
    while [ "$rk_i" -le "$CYCLES" ]; do
        if [ "$rk_kind" = rebind ]; then
            pcirb_rebind "$rk_bdf" "$rk_base" "$TIMEOUT"
            rk_rc=$?
        else
            pcirb_remove_rescan "$rk_bdf" "$rk_base" "$TIMEOUT"
            rk_rc=$?
        fi
        if [ "$rk_rc" -ne 0 ]; then
            break
        fi
        log_info "$rk_bdf $rk_kind cycle $rk_i/$CYCLES ok in $((PCIRB_LAST_CS * 10)) ms: $PCIRB_SNAP"
        printf '%s\t%s\t%s\t%s\t%s\n' "$rk_bdf" "$rk_kind" "$rk_i" "$((PCIRB_LAST_CS * 10))" "$PCIRB_SNAP" >>"$OUT_DIR/cycles.tsv"
        rk_i=$((rk_i + 1))
    done
    case "$rk_rc" in
        0)
            if [ -n "$(pcirb_field "$rk_base" drv)" ]; then
                rk_what="driver $(pcirb_field "$rk_base" drv) bound again"
            else
                rk_what="no driver bound before or after"
            fi
            test_result_record PASS "$rk_bdf $rk_kind x$CYCLES: same BDF, vendor:device and class, $rk_what, link not degraded ($PCIRB_SNAP)"
            ;;
        2) test_result_record SKIP "$rk_bdf $rk_kind not run: $PCIRB_REASON" ;;
        *)
            test_result_record FAIL "$rk_bdf $rk_kind cycle $rk_i/$CYCLES: $PCIRB_REASON (last snapshot '${PCIRB_SNAP:-none}', baseline '$rk_base')"
            pcirb_restore || true
            return 1
            ;;
    esac
    return 0
}

for bdf in $PCIRB_ELIGIBLE; do
    log_info "== endpoint $bdf: $(baseline_of "$bdf")"
    run_kind "$bdf" rebind
    if [ ! -d "$(pcirb_dev "$bdf")" ]; then
        continue
    fi
    run_kind "$bdf" remove
done

# Plain rescan with nothing removed must not change any function.
if pcirb_write 1 "$PCIRB_SYSFS/bus/pci/rescan"; then
    check_set_invariance "idempotent rescan" rescan
    for bdf in $PCIRB_ELIGIBLE; do
        if [ ! -d "$(pcirb_dev "$bdf")" ]; then
            continue
        fi
        if pcirb_compare "$(baseline_of "$bdf")" "$(pcirb_snapshot "$bdf")"; then
            test_result_record PASS "$bdf unchanged after idempotent rescan"
        else
            test_result_record FAIL "$bdf after idempotent rescan: $PCIRB_REASON"
        fi
    done
else
    test_result_record FAIL "idempotent rescan: $PCIRB_REASON"
fi

check_set_invariance "end of run" end
pcirb_kernel_check functional "$OUT_DIR"
test_result_finish
