#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Bounded repetition of the CMA accounting reads: CmaTotal stays constant,
# CmaFree stays within it, sysfs allocation counters never decrease, and file
# descriptors, kernel-held memory and the kernel log stay healthy.
#
# Kernel memory is sampled with system_resource_snapshot every SAMPLE_EVERY
# iterations and judged on its trend (system_resource_trend_growth): a read
# path that keeps kernel memory on every read shows up as steady growth of
# kernel_kb or sunreclaim_kb. MemAvailable is only logged: it moves with page
# cache and with services still starting after boot, which these reads do not
# touch.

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

TESTNAME="CMA_Accounting_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

MEMINFO="${CMA_MEMINFO:-/proc/meminfo}"
SYSFS_CMA="${CMA_SYSFS_DIR:-/sys/kernel/mm/cma}"
ITERATIONS="${ITERATIONS:-200}"
SAMPLE_EVERY="${SAMPLE_EVERY:-10}"
MAX_KERNEL_TREND_KB="${MAX_KERNEL_TREND_KB:-32768}"
MAX_UNRECLAIM_TREND_KB="${MAX_UNRECLAIM_TREND_KB:-4096}"

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--help]
ITERATIONS (default 200) comes from the environment or --iterations.
SKIP: no CmaTotal in /proc/meminfo. FAIL: any invariant breaks, reporting the
first failing iteration.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --iterations)
            if [ "$#" -lt 2 ]; then
                test_result_finish FAIL "--iterations needs a value"
            fi
            ITERATIONS="$2"
            shift 2
            ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$ITERATIONS" in ''|*[!0-9]*|0)
    test_result_finish FAIL "ITERATIONS '$ITERATIONS' must be a positive integer" ;;
esac
for setting in "SAMPLE_EVERY=$SAMPLE_EVERY" "MAX_KERNEL_TREND_KB=$MAX_KERNEL_TREND_KB" \
    "MAX_UNRECLAIM_TREND_KB=$MAX_UNRECLAIM_TREND_KB"; do
    case "${setting#*=}" in ''|*[!0-9]*|0)
        test_result_finish FAIL "${setting%%=*} '${setting#*=}' must be a positive integer" ;;
    esac
done

trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep cat ls; then
    test_result_finish SKIP "Image-provided utilities (awk, grep, cat, ls) are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR iterations=$ITERATIONS"
if ! grep -q '^CmaTotal:' "$MEMINFO" 2>/dev/null; then
    test_result_finish SKIP "$MEMINFO has no CmaTotal line, so the kernel is built without CONFIG_CMA"
fi

snap_counters() {
    for sd in "$SYSFS_CMA"/*; do
        [ -d "$sd" ] || continue
        for sf in alloc_pages_success alloc_pages_fail; do
            printf '%s/%s %s\n' "${sd##*/}" "$sf" "$(cat "$sd/$sf" 2>/dev/null)"
        done
    done
}
fd_count() { set -- /proc/$$/fd/*; echo "$#"; }

total0=$(awk '/^CmaTotal:/ {print $2}' "$MEMINFO")
if [ -z "$total0" ] || [ "$total0" -eq 0 ]; then
    test_result_finish FAIL "CmaTotal is '${total0:-empty}' kB: no CMA area registered"
fi
mem0=$(awk '/^MemAvailable:/ {print $2}' "$MEMINFO")
fd0=$(fd_count)
RESOURCES="$OUT_DIR/resources.log"
printf '0 %s\n' "$(system_resource_snapshot)" >"$RESOURCES"
snap_counters >"$OUT_DIR/counters-prev.txt"
ncounters=$(wc -l <"$OUT_DIR/counters-prev.txt" | tr -d ' ')
if [ "$ncounters" -eq 0 ]; then
    log_warn "No sysfs CMA counters under $SYSFS_CMA (CONFIG_CMA_SYSFS off?): counter monotonic check not run"
else
    log_info "sysfs counters tracked per iteration: $ncounters"
fi
scan_dmesg_errors "$OUT_DIR" 'cma|CMA' >/dev/null 2>&1
if [ -s "$OUT_DIR/dmesg_errors.log" ]; then
    cp "$OUT_DIR/dmesg_errors.log" "$OUT_DIR/dmesg_base.log"
else
    : >"$OUT_DIR/dmesg_base.log"
fi
log_info "baseline CmaTotal=$total0 kB MemAvailable=${mem0:-n/a} kB fds=$fd0"
log_info "iter CmaTotal CmaFree MemAvailable"

i=1
bad=0
while [ "$i" -le "$ITERATIONS" ]; do
    t=$(awk '/^CmaTotal:/ {print $2}' "$MEMINFO")
    f=$(awk '/^CmaFree:/ {print $2}' "$MEMINFO")
    m=$(awk '/^MemAvailable:/ {print $2}' "$MEMINFO")
    if [ "$i" -le 5 ] || [ $((i % 50)) -eq 0 ] || [ "$i" -eq "$ITERATIONS" ]; then
        log_info "$i $t $f ${m:-n/a}"
    fi
    if [ "$t" != "$total0" ]; then
        test_result_record FAIL "Iteration $i: CmaTotal changed from $total0 to '$t' kB"
        bad=1; break
    fi
    case "$f" in ''|*[!0-9]*)
        test_result_record FAIL "Iteration $i: CmaFree '$f' is not numeric"
        bad=1; break ;;
    esac
    if [ "$f" -gt "$t" ]; then
        test_result_record FAIL "Iteration $i: CmaFree $f kB exceeds CmaTotal $t kB"
        bad=1; break
    fi
    snap_counters >"$OUT_DIR/counters-cur.txt"
    if ! awk 'NR==FNR {p[$1]=$2; next} {c[$1]=$2} END {for (k in p) { if (!(k in c)) {print "counter " k " disappeared"; bad=1} else if (c[k] !~ /^[0-9]+$/ || c[k]+0 < p[k]+0) {print "counter " k " went " p[k] " -> " c[k]; bad=1} } exit bad}' \
        "$OUT_DIR/counters-prev.txt" "$OUT_DIR/counters-cur.txt" >"$OUT_DIR/counter-fail.txt"; then
        test_result_record FAIL "Iteration $i: $(head -1 "$OUT_DIR/counter-fail.txt")"
        bad=1; break
    fi
    mv "$OUT_DIR/counters-cur.txt" "$OUT_DIR/counters-prev.txt"
    if [ $((i % SAMPLE_EVERY)) -eq 0 ]; then
        printf '%s %s\n' "$i" "$(system_resource_snapshot)" >>"$RESOURCES"
    fi
    i=$((i + 1))
done
if [ "$bad" -eq 0 ]; then
    if [ "$ncounters" -gt 0 ]; then
        test_result_record PASS "$ITERATIONS iterations: CmaTotal constant at $total0 kB, CmaFree within it, $ncounters sysfs counters monotonic and present"
    else
        test_result_record PASS "$ITERATIONS iterations: CmaTotal constant at $total0 kB, CmaFree within it (sysfs counters not available, not checked)"
    fi
fi

fd1=$(fd_count)
if [ "$fd1" -gt "$fd0" ]; then
    test_result_record FAIL "File descriptors grew from $fd0 to $fd1 across $ITERATIONS iterations"
else
    test_result_record PASS "File descriptors steady ($fd0 -> $fd1)"
fi
mem1=$(awk '/^MemAvailable:/ {print $2}' "$MEMINFO")
log_info "MemAvailable ${mem0:-n/a} -> ${mem1:-n/a} kB (logged only, it moves with page cache and other processes)"
for counter in kernel_kb sunreclaim_kb; do
    limit=$MAX_KERNEL_TREND_KB
    label="Kernel-held memory"
    if [ "$counter" = sunreclaim_kb ]; then
        limit=$MAX_UNRECLAIM_TREND_KB
        label="Unreclaimable slab"
    fi
    trend=$(system_resource_trend_growth "$counter" "$RESOURCES" "$limit" iteration)
    case $? in
        0) test_result_record PASS "$label has no steady growth over $ITERATIONS iterations: $counter $trend, not both above +$limit kB" ;;
        1) test_result_record FAIL "$label grew steadily over $ITERATIONS iterations: $counter $trend, both above +$limit kB, iteration:kB $(system_resource_series_field "$RESOURCES" "$counter"): the CMA accounting reads may leak, see $RESOURCES" ;;
        *) log_info "$label growth was not judged: fewer than 2 increments with a readable $counter in $RESOURCES" ;;
    esac
done

scan_dmesg_errors "$OUT_DIR" 'cma|CMA' >/dev/null 2>&1
if [ "${DMESG_ACCESS_STATUS:-unknown}" = "available" ]; then
    grep -vxFf "$OUT_DIR/dmesg_base.log" "$OUT_DIR/dmesg_errors.log" >"$OUT_DIR/dmesg_new.log" 2>/dev/null
    if [ -s "$OUT_DIR/dmesg_new.log" ]; then
        head -20 "$OUT_DIR/dmesg_new.log"
        test_result_record FAIL "Kernel log gained CMA errors during the run, first: $(head -1 "$OUT_DIR/dmesg_new.log")"
    else
        test_result_record PASS "Kernel log gained no CMA errors during the run ($(wc -l <"$OUT_DIR/dmesg_base.log" | tr -d ' ') pre-existing ignored)"
    fi
else
    log_warn "Kernel log not accessible (${DMESG_ACCESS_STATUS:-unknown}), CMA error scan not run"
fi
test_result_finish
