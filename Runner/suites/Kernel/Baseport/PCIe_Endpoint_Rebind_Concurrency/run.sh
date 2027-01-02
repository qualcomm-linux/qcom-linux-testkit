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

TESTNAME="PCIe_Endpoint_Rebind_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$PWD/results/$TESTNAME"
WORKERS="auto"
ROUNDS="10"
LOAD="1"
TIMEOUT="20"
BDFS=""
EXCLUDE=""
ALLOW_STORAGE=0
WORKER_PIDS=""

usage() {
    cat <<EOF
Usage: $0 [options]
  --workers N|auto  concurrent rescan writers, limited to nproc
                    (default auto: one per online CPU, from nproc)
  --rounds N  operations per worker (default 10)
  --load 0|1  1 runs one CPU busy loop per core meanwhile (default 1)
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
        --workers) WORKERS="${2:-}"; shift 2 ;;
        --rounds) ROUNDS="${2:-}"; shift 2 ;;
        --load) LOAD="${2:-}"; shift 2 ;;
        --timeout) TIMEOUT="${2:-}"; shift 2 ;;
        --bdfs) BDFS="${2:-}"; shift 2 ;;
        --exclude) EXCLUDE="${2:-}"; shift 2 ;;
        --allow-storage) ALLOW_STORAGE="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "usage requested, nothing run" ;;
        *) usage; test_result_finish FAIL "unknown option '$1'" ;;
    esac
done

if [ "$WORKERS" != "auto" ] && { ! pcirb_is_uint "$WORKERS" || [ "$WORKERS" -lt 1 ]; }; then
    test_result_finish FAIL "invalid --workers '$WORKERS' (positive integer or auto)"
fi
if ! pcirb_is_uint "$ROUNDS" || [ "$ROUNDS" -lt 1 ]; then
    test_result_finish FAIL "invalid --rounds '$ROUNDS' (positive integer)"
fi
if ! pcirb_is_uint "$TIMEOUT" || [ "$TIMEOUT" -lt 1 ]; then
    test_result_finish FAIL "invalid --timeout '$TIMEOUT' (positive integer)"
fi
case "$LOAD" in
    0|1) ;;
    *) test_result_finish FAIL "invalid --load '$LOAD' (0 or 1)" ;;
esac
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
log_info "Configuration: workers=$WORKERS rounds=$ROUNDS load=$LOAD timeout=$TIMEOUT bdfs='${BDFS:-all}' exclude='${EXCLUDE:-none}' allow_storage=$ALLOW_STORAGE"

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


NPROC=$(nproc 2>/dev/null || echo 1)
if [ "$WORKERS" = "auto" ]; then
    WORKERS=$NPROC
    log_info "WORKERS=auto: one rescan writer per online CPU, nproc=$NPROC"
elif [ "$WORKERS" -gt "$NPROC" ]; then
    log_info "WORKERS=$WORKERS limited to nproc=$NPROC"
    WORKERS=$NPROC
fi
if [ "$WORKERS" -lt 2 ]; then
    log_info "WORKERS=$WORKERS raised to 2, the minimum for overlapping rescans"
    WORKERS=2
fi
log_info "concurrency: $WORKERS rescan workers x $ROUNDS rounds, one rebind worker per endpoint, CPU load=$LOAD"

# Rebind workers touch the endpoints, so register them for cleanup first.
for bdf in $PCIRB_ELIGIBLE; do
    pcirb_touch "$bdf" "$(baseline_of "$bdf")"
done

rescan_worker() {
    rw_id="$1"
    rw_i=0
    rw_fail=0
    while [ "$rw_i" -lt "$ROUNDS" ]; do
        if ! pcirb_write 1 "$PCIRB_SYSFS/bus/pci/rescan"; then
            printf 'round %s: %s\n' "$rw_i" "$PCIRB_REASON" >>"$OUT_DIR/worker_rescan_$rw_id.log"
            rw_fail=$((rw_fail + 1))
        fi
        rw_i=$((rw_i + 1))
    done
    printf '%s\n' "$rw_fail" >"$OUT_DIR/worker_rescan_$rw_id.rc"
}

rebind_worker() {
    rbw_bdf="$1"
    rbw_i=0
    rbw_base="$(baseline_of "$rbw_bdf")"
    while [ "$rbw_i" -lt "$ROUNDS" ]; do
        pcirb_rebind "$rbw_bdf" "$rbw_base" "$TIMEOUT"
        rbw_rc=$?
        if [ "$rbw_rc" != 0 ]; then
            printf '%s round %s rc=%s: %s\n' "$rbw_bdf" "$rbw_i" "$rbw_rc" "$PCIRB_REASON" >"$OUT_DIR/worker_rebind_$rbw_bdf.log"
            printf '%s\n' "$rbw_rc" >"$OUT_DIR/worker_rebind_$rbw_bdf.rc"
            return 0
        fi
        rbw_i=$((rbw_i + 1))
    done
    printf '0\n' >"$OUT_DIR/worker_rebind_$rbw_bdf.rc"
}

LOAD_PIDS=""
if [ "$LOAD" = 1 ]; then
    li=0
    while [ "$li" -lt "$NPROC" ]; do
        ( while :; do :; done ) &
        LOAD_PIDS="$LOAD_PIDS $!"
        li=$((li + 1))
    done
    WORKER_PIDS="$LOAD_PIDS"
fi

PIDS=""
w=1
while [ "$w" -le "$WORKERS" ]; do
    rescan_worker "$w" &
    PIDS="$PIDS $!"
    w=$((w + 1))
done
for bdf in $PCIRB_ELIGIBLE; do
    rebind_worker "$bdf" &
    PIDS="$PIDS $!"
done
WORKER_PIDS="$WORKER_PIDS $PIDS"
log_info "workers started: $PIDS"
for pid in $PIDS; do
    wait "$pid" || log_warn "worker pid $pid exited non-zero"
done
for pid in $LOAD_PIDS; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
done
WORKER_PIDS=""

w=1
while [ "$w" -le "$WORKERS" ]; do
    rcf="$OUT_DIR/worker_rescan_$w.rc"
    if [ -f "$rcf" ] && [ "$(cat "$rcf")" = 0 ]; then
        test_result_record PASS "rescan worker $w: $ROUNDS concurrent rescans all accepted"
    else
        log_info "worker $w: $(head -n 5 "$OUT_DIR/worker_rescan_$w.log" 2>/dev/null)"
        test_result_record FAIL "rescan worker $w: failed or did not finish (rc file '$(cat "$rcf" 2>/dev/null)')"
    fi
    w=$((w + 1))
done
for bdf in $PCIRB_ELIGIBLE; do
    rcf="$OUT_DIR/worker_rebind_$bdf.rc"
    rc="$(cat "$rcf" 2>/dev/null)"
    case "$rc" in
        0) test_result_record PASS "rebind worker $bdf: $ROUNDS rebinds during concurrent rescans, state restored" ;;
        2) test_result_record SKIP "rebind worker $bdf: $(cat "$OUT_DIR/worker_rebind_$bdf.log" 2>/dev/null)" ;;
        *) test_result_record FAIL "rebind worker $bdf: $(cat "$OUT_DIR/worker_rebind_$bdf.log" 2>/dev/null || echo 'no result')" ;;
    esac
    if [ -d "$(pcirb_dev "$bdf")" ] && pcirb_compare "$(baseline_of "$bdf")" "$(pcirb_snapshot "$bdf")"; then
        test_result_record PASS "$bdf isolated: identity, driver and link match the baseline after the run"
    else
        test_result_record FAIL "$bdf after concurrent run: ${PCIRB_REASON:-absent}"
    fi
done
check_set_invariance "concurrent run" end
pcirb_kernel_check concurrency "$OUT_DIR"
test_result_finish
