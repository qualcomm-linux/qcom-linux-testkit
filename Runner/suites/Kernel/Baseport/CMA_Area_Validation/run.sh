#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that the Contiguous Memory Allocator is enabled and consistent:
# /proc/meminfo CmaTotal/CmaFree, the per-area sysfs allocation counters and
# (debug build) the per-area debugfs geometry, cross-checked against each other.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="CMA_Area_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

MEMINFO="${CMA_MEMINFO:-/proc/meminfo}"
SYSFS_CMA="${CMA_SYSFS_DIR:-/sys/kernel/mm/cma}"
DEBUGFS_CMA="${CMA_DEBUGFS_DIR:-/sys/kernel/debug/cma}"

usage() {
    cat <<EOF2
Usage: $0 [--help]

Checks /proc/meminfo CmaTotal/CmaFree, /sys/kernel/mm/cma/*/alloc_pages_*
and, when debugfs is available (debug build), /sys/kernel/debug/cma/*.
SKIP: the kernel has no CMA accounting (no CmaTotal line in /proc/meminfo).
FAIL: CMA is built in but no area is registered, or any value is inconsistent.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep cat; then
    test_result_finish SKIP "Image-provided utilities (awk, grep, cat) for the CMA check are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "meminfo=$MEMINFO sysfs=$SYSFS_CMA debugfs=$DEBUGFS_CMA"

if ! grep -q '^CmaTotal:' "$MEMINFO" 2>/dev/null; then
    test_result_finish SKIP "$MEMINFO has no CmaTotal line, so the kernel is built without CONFIG_CMA"
fi
grep '^Cma' "$MEMINFO" >"$OUT_DIR/meminfo-cma.txt"
cat "$OUT_DIR/meminfo-cma.txt"
cma_total=$(awk '/^CmaTotal:/ {print $2}' "$MEMINFO")
cma_free=$(awk '/^CmaFree:/ {print $2}' "$MEMINFO")
case "$cma_total" in ''|*[!0-9]*)
    test_result_finish FAIL "CmaTotal value '$cma_total' in $MEMINFO is not a number" ;;
esac
case "$cma_free" in ''|*[!0-9]*)
    test_result_record FAIL "CmaFree value '$cma_free' in $MEMINFO is missing or not a number"
    cma_free=0 ;;
esac

if [ "$cma_total" -eq 0 ]; then
    test_result_record FAIL "CmaTotal is 0 kB: CMA is built in but no CMA area is registered (no default cma= or reserved-memory reusable region)"
else
    test_result_record PASS "CmaTotal is $cma_total kB"
fi
if [ "$cma_free" -gt "$cma_total" ]; then
    test_result_record FAIL "CmaFree $cma_free kB exceeds CmaTotal $cma_total kB"
else
    test_result_record PASS "CmaFree $cma_free kB is within CmaTotal $cma_total kB"
fi

# sysfs per-area allocation counters
n_sys=0
if [ -d "$SYSFS_CMA" ]; then
    for d in "$SYSFS_CMA"/*; do
        [ -d "$d" ] || continue
        n_sys=$((n_sys + 1))
        name=${d##*/}
        bad=0
        for f in alloc_pages_success alloc_pages_fail release_pages_success; do
            if [ ! -r "$d/$f" ]; then
                [ "$f" = release_pages_success ] && continue
                test_result_record FAIL "CMA area $name: $d/$f is not readable"
                bad=1
                continue
            fi
            v=$(cat "$d/$f" 2>/dev/null)
            echo "sysfs $name $f=$v"
            case "$v" in ''|*[!0-9]*)
                test_result_record FAIL "CMA area $name: $f='$v' is not a decimal counter"
                bad=1 ;;
            esac
        done
        if [ "$bad" -eq 0 ]; then
            test_result_record PASS "CMA area $name: sysfs allocation counters are numeric"
        fi
    done
    if [ "$n_sys" -eq 0 ]; then
        test_result_record FAIL "$SYSFS_CMA exists but lists no CMA area while CmaTotal is $cma_total kB"
    fi
else
    log_info "$SYSFS_CMA absent (CONFIG_CMA_SYSFS off), sysfs counters not checked"
fi

# debugfs geometry and cross-check against CmaTotal
if [ -d "$DEBUGFS_CMA" ]; then
    page_kb=$(( $(getconf PAGESIZE 2>/dev/null || echo 4096) / 1024 ))
    sum_pages=0
    n_dbg=0
    for d in "$DEBUGFS_CMA"/*; do
        [ -d "$d" ] || continue
        n_dbg=$((n_dbg + 1))
        name=${d##*/}
        count=$(cat "$d/count" 2>/dev/null)
        used=$(cat "$d/used" 2>/dev/null)
        base=$(cat "$d/base_pfn" 2>/dev/null)
        opb=$(cat "$d/order_per_bit" 2>/dev/null)
        echo "debugfs $name count=$count used=$used base_pfn=$base order_per_bit=$opb"
        ok=1
        for v in "$count" "$used" "$base" "$opb"; do
            case "$v" in ''|*[!0-9]*) ok=0 ;; esac
        done
        if [ "$ok" -eq 0 ]; then
            test_result_record FAIL "CMA area $name: debugfs count/used/base_pfn/order_per_bit are missing or not numeric"
            continue
        fi
        if [ "$count" -eq 0 ] || [ "$used" -gt "$count" ]; then
            test_result_record FAIL "CMA area $name: inconsistent geometry count=$count used=$used pages"
            continue
        fi
        sum_pages=$((sum_pages + count))
        test_result_record PASS "CMA area $name: $count pages ($((count * page_kb)) kB), $used used, base_pfn $base"
    done
    if [ "$n_dbg" -eq 0 ]; then
        test_result_record FAIL "$DEBUGFS_CMA lists no CMA area while CmaTotal is $cma_total kB"
    elif [ $((sum_pages * page_kb)) -ne "$cma_total" ]; then
        test_result_record FAIL "Sum of debugfs CMA areas is $((sum_pages * page_kb)) kB but /proc/meminfo CmaTotal is $cma_total kB"
    else
        test_result_record PASS "Sum of $n_dbg debugfs CMA areas equals CmaTotal ($cma_total kB)"
    fi
    if [ "$n_sys" -gt 0 ] && [ "$n_sys" -ne "$n_dbg" ]; then
        test_result_record FAIL "sysfs lists $n_sys CMA areas but debugfs lists $n_dbg"
    fi
else
    log_info "$DEBUGFS_CMA absent (debugfs not mounted or CONFIG_CMA_DEBUGFS off), geometry cross-check not run"
fi

# kernel log
scan_dmesg_errors "$OUT_DIR" 'cma|CMA' >/dev/null 2>&1
if [ "${DMESG_ACCESS_STATUS:-unknown}" = "available" ]; then
    if [ -s "$OUT_DIR/dmesg_errors.log" ]; then
        head -20 "$OUT_DIR/dmesg_errors.log"
        test_result_record FAIL "Kernel log has CMA errors, first: $(head -1 "$OUT_DIR/dmesg_errors.log")"
    else
        test_result_record PASS "Kernel log has no CMA errors"
    fi
else
    log_warn "Kernel log not accessible (${DMESG_ACCESS_STATUS:-unknown}), CMA error scan not run"
fi

test_result_finish
