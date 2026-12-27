#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Concurrent read-only watchdog sysfs readers see consistent attributes.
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

TESTNAME="Watchdog_Sysfs_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
trap 'test_result_finish FAIL "Watchdog sysfs concurrency interrupted"' HUP INT TERM

# usage
# Print supported options.
usage() {
    cat <<EOF
Usage: $0 [--workers N] [--reads N] [--help]

  --workers  Parallel readers per watchdog, 1 to 1024, capped at 4 x the
             online CPU count (default $WORKERS).
  --reads    Attribute-set reads per worker, 1 to 100000 (default $READS).

Read-only: the watchdog device is never opened or armed. Each read covers
the invariant attributes and timeout, state, timeleft and status; timeleft
and status take the watchdog lock and call into the driver.
EOF
}

WORKERS=4
READS=50
# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --workers)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for --workers"
                WORKERS="$2"
                shift 2
                continue
                ;;
            --reads)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for --reads"
                READS="$2"
                shift 2
                continue
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                test_result_finish FAIL "Unsupported option: $1"
                ;;
        esac
    done
}
parse_args "$@"
is_decimal_in_range "$WORKERS" 1 1024 ||
    test_result_finish FAIL "--workers '$WORKERS' must be an integer from 1 to 1024"
is_decimal_in_range "$READS" 1 100000 ||
    test_result_finish FAIL "--reads '$READS' must be an integer from 1 to 100000"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mktemp date awk; then
    test_result_finish SKIP "Image utilities cat/mkdir/mktemp/date/awk are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
ncpu=$(online_cpu_count)
maxw=$((ncpu * 4))
if [ "$WORKERS" -gt "$maxw" ]; then
    log_info "WORKERS=$WORKERS capped to $maxw (4 x online CPUs=$ncpu)"
    WORKERS=$maxw
fi
# A sysfs read that blocks on the watchdog lock must not hang the run. One
# second per read is far above the milliseconds a read takes.
WORKER_TIMEOUT=$((30 + READS))
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) workers=$WORKERS reads_per_worker=$READS online_cpus=$ncpu worker_timeout=${WORKER_TIMEOUT}s"
scan_dmesg_errors "$OUT_DIR/kernel-before" "$WATCHDOG_KERNEL_LOG_REGEX" "" "$WATCHDOG_KERNEL_LOG_REGEX" >/dev/null 2>&1 || true
log_info "Kernel log baseline: DMESG_ACCESS_STATUS=${DMESG_ACCESS_STATUS:-unknown} provider=${DMESG_ACCESS_PROVIDER:-none} rc=${DMESG_ACCESS_RC:-unknown}"
for d in $dirs; do
    name="${d##*/}"
    if ! watchdog_sysfs_attrs_valid "$d"; then
        test_result_record FAIL "$name: baseline invalid: $WATCHDOG_ATTR_REASON (values: $(watchdog_invariant_attrs "$d") $WATCHDOG_MUTABLE_VALUES)"
        continue
    fi
    base=$(watchdog_invariant_attrs "$d")
    log_info "$name baseline: $base $WATCHDOG_MUTABLE_VALUES"
    pids=""
    w=1
    while [ "$w" -le "$WORKERS" ]; do
        wf="$OUT_DIR/$name-worker$w.txt"
        ws="$OUT_DIR/$name-worker$w.stats"
        : >"$wf"
        : >"$ws"
        (
            t0=$(get_monotonic_ms)
            n=0
            rc=0
            while [ "$n" -lt "$READS" ]; do
                cur=$(watchdog_invariant_attrs "$d")
                n=$((n + 1))
                if ! watchdog_mutable_attrs_valid "$d"; then
                    printf 'worker %s read %s: invalid mutable attributes [%s]: %s\n' "$w" "$n" "$WATCHDOG_MUTABLE_VALUES" "$WATCHDOG_ATTR_REASON" >"$wf"
                    rc=1
                    break
                fi
                if [ "$cur" != "$base" ]; then
                    printf 'worker %s read %s: observed [%s] expected [%s]\n' "$w" "$n" "$cur" "$base" >"$wf"
                    rc=1
                    break
                fi
            done
            printf '%s %s %s\n' "$w" "$n" "$(($(get_monotonic_ms) - t0))" >"$ws"
            exit "$rc"
        ) &
        pids="$pids $!"
        w=$((w + 1))
    done
    # shellcheck disable=SC2086 # One argument per worker pid.
    wait_pids_bounded "$WORKER_TIMEOUT" "$OUT_DIR/$name-workers.status" $pids
    failed=$(awk '$2 != 0 { n++ } END { print n + 0 }' "$OUT_DIR/$name-workers.status")
    hung=$(awk '$2 == 124 { n++ } END { print n + 0 }' "$OUT_DIR/$name-workers.status")
    for wf in "$OUT_DIR/$name"-worker*.txt; do
        if [ -s "$wf" ]; then
            log_info "MISMATCH $(cat "$wf")"
        fi
    done
    # Per worker: reads done, elapsed time and read rate.
    total=0
    w=1
    while [ "$w" -le "$WORKERS" ]; do
        stats=$(cat "$OUT_DIR/$name-worker$w.stats" 2>/dev/null)
        wn=$(printf '%s\n' "$stats" | awk '{ print $2 }')
        wms=$(printf '%s\n' "$stats" | awk '{ print $3 }')
        if is_unsigned_number "$wn" && is_unsigned_number "$wms"; then
            total=$((total + wn))
            log_info "$name worker $w: reads=$wn elapsed_ms=$wms reads_per_s=$(awk -v n="$wn" -v ms="$wms" 'BEGIN { printf "%.1f", (ms > 0 ? n * 1000 / ms : 0) }')"
        else
            log_info "$name worker $w: no completion record (stopped at the ${WORKER_TIMEOUT}s deadline or killed)"
        fi
        w=$((w + 1))
    done
    log_info "$name workers=$WORKERS failed=$failed hung=$hung reads_done=$total of $((WORKERS * READS)) base='$base'"
    if [ "$hung" -gt 0 ]; then
        test_result_record FAIL "$name: $hung of $WORKERS concurrent readers did not finish $READS reads within ${WORKER_TIMEOUT}s, a sysfs read may block on the watchdog lock"
    elif [ "$failed" -eq 0 ] && [ "$total" -eq $((WORKERS * READS)) ]; then
        test_result_record PASS "$name: $WORKERS concurrent readers x $READS reads saw identical invariant attributes ($base) and valid timeout, state, timeleft and status"
    else
        test_result_record FAIL "$name: $failed of $WORKERS concurrent readers saw changed or invalid attributes (base '$base'), $total of $((WORKERS * READS)) reads done; see MISMATCH lines"
    fi
done
kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "concurrent watchdog sysfs reads" || true
test_result_finish
