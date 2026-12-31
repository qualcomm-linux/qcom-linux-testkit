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

TESTNAME="PCIe_Endpoint_Rebind_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$PWD/results/$TESTNAME"
ITERATIONS="10"
DURATION="120"
TIMEOUT="20"
MAX_SLAB_GROWTH_KB=""
BDFS=""
EXCLUDE=""
ALLOW_STORAGE=0
WORKER_PIDS=""

usage() {
    cat <<EOF
Usage: $0 [options]
  --iterations N  iterations of rebind + remove/rescan per endpoint (default 10)
  --duration N  seconds ceiling for the loop (default 120)
  --timeout N  seconds to wait for each remove, re-enumeration and settle (default 20)
  --max-slab-growth-kb N  optional goal for SUnreclaim growth in kB (unset: report only) (default )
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
        --iterations) ITERATIONS="${2:-}"; shift 2 ;;
        --duration) DURATION="${2:-}"; shift 2 ;;
        --timeout) TIMEOUT="${2:-}"; shift 2 ;;
        --max-slab-growth-kb) MAX_SLAB_GROWTH_KB="${2:-}"; shift 2 ;;
        --bdfs) BDFS="${2:-}"; shift 2 ;;
        --exclude) EXCLUDE="${2:-}"; shift 2 ;;
        --allow-storage) ALLOW_STORAGE="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "usage requested, nothing run" ;;
        *) usage; test_result_finish FAIL "unknown option '$1'" ;;
    esac
done

if ! pcirb_is_uint "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ]; then
    test_result_finish FAIL "invalid --iterations '$ITERATIONS' (positive integer)"
fi
if ! pcirb_is_uint "$DURATION" || [ "$DURATION" -lt 1 ]; then
    test_result_finish FAIL "invalid --duration '$DURATION' (positive integer)"
fi
if ! pcirb_is_uint "$TIMEOUT" || [ "$TIMEOUT" -lt 1 ]; then
    test_result_finish FAIL "invalid --timeout '$TIMEOUT' (positive integer)"
fi
if [ -n "$MAX_SLAB_GROWTH_KB" ] && ! pcirb_is_uint "$MAX_SLAB_GROWTH_KB"; then
    test_result_finish FAIL "invalid --max-slab-growth-kb '$MAX_SLAB_GROWTH_KB' (non-negative integer)"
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
log_info "Configuration: iterations=$ITERATIONS duration=$DURATION timeout=$TIMEOUT max_slab_growth_kb=$MAX_SLAB_GROWTH_KB bdfs='${BDFS:-all}' exclude='${EXCLUDE:-none}' allow_storage=$ALLOW_STORAGE"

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


mem_kb() {
    awk -v k="$1:" '$1 == k { print $2 }' /proc/meminfo
}
proc_count() {
    find /proc -mindepth 1 -maxdepth 1 -name '[0-9]*' | wc -l | tr -d ' '
}
# child_count: processes whose parent is this shell. System-wide counts also
# move with kernel worker threads and services starting after boot, so only
# test-owned children are judged.
child_count() {
    cat /proc/[0-9]*/stat 2>/dev/null |
        awk -v p="$$" '{ sub(/.*\) /, ""); if ($2 == p) n++ } END { print n + 0 }'
}
fd_count() {
    find /proc/$$/fd -mindepth 1 2>/dev/null | wc -l | tr -d ' '
}

MEM0=$(mem_kb MemAvailable)
SLAB0=$(mem_kb SUnreclaim)
PROC0=$(proc_count)
CHILD0=$(child_count)
FD0=$(fd_count)
log_info "start: MemAvailable=${MEM0}kB SUnreclaim=${SLAB0}kB procs=$PROC0 children=$CHILD0 fds=$FD0"
START=$(pcirb_now_cs)
END=$((START + DURATION * 100))
IT=1
FIRST_FAIL=""
printf 'iter\tbdf\tmethod\tms\tstatus\tmem_avail_kb\tsunreclaim_kb\n' >"$OUT_DIR/iterations.tsv"
while [ "$IT" -le "$ITERATIONS" ] && [ "$(pcirb_now_cs)" -lt "$END" ]; do
    for bdf in $PCIRB_ELIGIBLE; do
        base="$(baseline_of "$bdf")"
        for method in rebind remove; do
            if [ "$method" = rebind ]; then
                pcirb_rebind "$bdf" "$base" "$TIMEOUT"
                rc=$?
            else
                pcirb_remove_rescan "$bdf" "$base" "$TIMEOUT"
                rc=$?
            fi
            st=ok
            if [ "$rc" = 2 ]; then
                st=unsupported
            elif [ "$rc" != 0 ]; then
                st=FAIL
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$IT" "$bdf" "$method" "$((PCIRB_LAST_CS * 10))" "$st" "$(mem_kb MemAvailable)" "$(mem_kb SUnreclaim)" >>"$OUT_DIR/iterations.tsv"
            if [ "$rc" = 1 ]; then
                FIRST_FAIL="iteration $IT $bdf $method: $PCIRB_REASON (baseline '$base', last '${PCIRB_SNAP:-none}')"
                break 3
            fi
        done
    done
    IT=$((IT + 1))
done
DONE=$((IT - 1))
if [ -n "$FIRST_FAIL" ]; then
    DONE=$((IT - 1))
    test_result_record FAIL "first failing $FIRST_FAIL"
    pcirb_restore || true
else
    if [ "$DONE" -lt 1 ]; then
        test_result_record FAIL "no iteration completed within DURATION=$DURATION s"
    else
        if grep -q "$(printf '\tok\t')" "$OUT_DIR/iterations.tsv"; then
            test_result_record PASS "$DONE iterations: every rebind and remove/rescan restored the same BDF, ids, driver and link"
        else
            test_result_record SKIP "no rebind or remove/rescan could run (driver without unbind and no remove)"
        fi
    fi
fi
head -n 30 "$OUT_DIR/iterations.tsv" | while IFS= read -r line; do
    log_info "iter: $line"
done

MEM1=$(mem_kb MemAvailable)
SLAB1=$(mem_kb SUnreclaim)
PROC1=$(proc_count)
CHILD1=$(child_count)
FD1=$(fd_count)
log_info "end: MemAvailable=${MEM1}kB SUnreclaim=${SLAB1}kB procs=$PROC1 children=$CHILD1 fds=$FD1 (system-wide procs reported, not judged)"
if [ "$FD1" -gt "$((FD0 + 2))" ]; then
    test_result_record FAIL "shell file descriptors grew from $FD0 to $FD1"
fi
if [ "$CHILD1" -gt "$CHILD0" ]; then
    test_result_record FAIL "processes left by the test: children of the test shell grew from $CHILD0 to $CHILD1"
fi
if [ -n "$MAX_SLAB_GROWTH_KB" ] && [ -n "$SLAB0" ] && [ -n "$SLAB1" ]; then
    if [ "$((SLAB1 - SLAB0))" -gt "$MAX_SLAB_GROWTH_KB" ]; then
        test_result_record FAIL "SUnreclaim grew $((SLAB1 - SLAB0)) kB over $DONE iterations, goal $MAX_SLAB_GROWTH_KB kB"
    else
        test_result_record PASS "SUnreclaim growth $((SLAB1 - SLAB0)) kB within goal $MAX_SLAB_GROWTH_KB kB"
    fi
else
    log_info "SUnreclaim growth $((${SLAB1:-0} - ${SLAB0:-0})) kB (no --max-slab-growth-kb goal supplied, not judged)"
fi
for bdf in $PCIRB_ELIGIBLE; do
    if [ ! -d "$(pcirb_dev "$bdf")" ] || ! pcirb_compare "$(baseline_of "$bdf")" "$(pcirb_snapshot "$bdf")"; then
        test_result_record FAIL "$bdf not healthy at end of run: ${PCIRB_REASON:-absent}"
    fi
done
check_set_invariance "end of run" end
pcirb_kernel_check stability "$OUT_DIR"
test_result_finish
