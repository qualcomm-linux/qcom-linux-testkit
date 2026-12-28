#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeated read-only watchdog sysfs reads stay stable, leak no kernel
# resources and leave the kernel log clean.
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

TESTNAME="Watchdog_Sysfs_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
trap 'test_result_finish FAIL "Watchdog sysfs stability interrupted"' HUP INT TERM

ITERATIONS=500
MAX_UNRECLAIM_GROWTH_KB=4096
MAX_KERNEL_MEM_GROWTH_KB=16384
MAX_UNRECLAIM_BYTES_PER_ITER=4096
# Leak gates, as in SoCinfo_Attribute_Stability_Validation. File handles
# and tasks are exact counts judged over the whole run. SUnreclaim and
# kernel-held memory are sampled every RESOURCE_EVERY iterations and judged
# over the second half, after one-time allocations: their growth against
# the limits above, and the SUnreclaim growth rate per iteration
# (system_resource_step_rate) once MIN_RATE_INTERVALS intervals exist. A
# watchdog attribute read keeps no allocation (sysfs_emit into the kernfs
# buffer), so the rate is the fork churn of the shell reads plus any leak.
# The socinfo suite measured 4 to 7 bytes per read on targets, up to about
# 1 kB per iteration of its 123 to 154 reads. An iteration here reads 13
# attributes per watchdog through about 60 short-lived processes, so the
# default of 4096 bytes per iteration leaves headroom for that churn and
# still flags about 320 bytes kept per attribute read. It is a first
# calibration: the PASS line reports the measured rate for LAVA runs.
MAX_FILE_HANDLE_GROWTH=128
MAX_TASK_GROWTH=32
RESOURCE_EVERY=25
MIN_RATE_INTERVALS=5

# usage
# Print supported options.
usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--max-unreclaim-growth-kb KB] [--max-kernel-mem-growth-kb KB]
          [--max-unreclaim-bytes-per-iteration B] [--help]

  --iterations          Read iterations over every watchdog, 1 to 100000
                        (default $ITERATIONS).
  --max-unreclaim-growth-kb
                        SUnreclaim growth allowed over the second half of the
                        run, 0 to 999999999 (default $MAX_UNRECLAIM_GROWTH_KB).
  --max-kernel-mem-growth-kb
                        Kernel-held memory growth allowed over the second half
                        of the run (default $MAX_KERNEL_MEM_GROWTH_KB).
  --max-unreclaim-bytes-per-iteration
                        Median and trimmed-mean SUnreclaim growth allowed per
                        iteration over the second half (default $MAX_UNRECLAIM_BYTES_PER_ITER).

Read-only: the watchdog device is never opened or armed.
EOF
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--max-unreclaim-growth-kb|--max-kernel-mem-growth-kb|--max-unreclaim-bytes-per-iteration)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --max-unreclaim-growth-kb) MAX_UNRECLAIM_GROWTH_KB="$2" ;;
                    --max-kernel-mem-growth-kb) MAX_KERNEL_MEM_GROWTH_KB="$2" ;;
                    *) MAX_UNRECLAIM_BYTES_PER_ITER="$2" ;;
                esac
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
is_decimal_in_range "$ITERATIONS" 1 100000 ||
    test_result_finish FAIL "--iterations '$ITERATIONS' must be an integer from 1 to 100000"
for limit in "$MAX_UNRECLAIM_GROWTH_KB" "$MAX_KERNEL_MEM_GROWTH_KB" "$MAX_UNRECLAIM_BYTES_PER_ITER"; do
    [ "$limit" = 0 ] || is_decimal_in_range "$limit" 1 999999999 ||
        test_result_finish FAIL "Resource limit '$limit' must be an integer from 0 to 999999999"
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mktemp date awk; then
    test_result_finish SKIP "Image utilities cat/mkdir/mktemp/date/awk are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) iterations=$ITERATIONS resource_every=$RESOURCE_EVERY"
scan_dmesg_errors "$OUT_DIR/kernel-before" "$WATCHDOG_KERNEL_LOG_REGEX" "" "$WATCHDOG_KERNEL_LOG_REGEX" >/dev/null 2>&1 || true
log_info "Kernel log baseline: DMESG_ACCESS_STATUS=${DMESG_ACCESS_STATUS:-unknown} provider=${DMESG_ACCESS_PROVIDER:-none} rc=${DMESG_ACCESS_RC:-unknown}"

# Baseline: the full attribute contract, then the invariant values that every
# iteration must read again.
valid=""
for d in $dirs; do
    name="${d##*/}"
    if ! watchdog_sysfs_attrs_valid "$d"; then
        test_result_record FAIL "$name: baseline invalid: $WATCHDOG_ATTR_REASON (values: $(watchdog_invariant_attrs "$d") $WATCHDOG_MUTABLE_VALUES)"
        continue
    fi
    watchdog_invariant_attrs "$d" >"$OUT_DIR/$name.base"
    log_info "$name baseline: $(cat "$OUT_DIR/$name.base") $WATCHDOG_MUTABLE_VALUES"
    valid="$valid $d"
done

SAMPLES="$OUT_DIR/samples.txt"
failed=""
done_iter=0
if [ -n "$valid" ]; then
    RES_BEFORE=$(system_resource_snapshot)
    # Every sample carries mono_ms, the get_monotonic_ms time it was taken,
    # so growth rates can also be given per second.
    printf '0 %s mono_ms=%s\n' "$RES_BEFORE" "$(get_monotonic_ms)" >"$OUT_DIR/resources.log"
    log_info "Resources before: $RES_BEFORE"
    KMEMLEAK=0
    if kmemleak_clear; then
        KMEMLEAK=1
        log_info "kmemleak is active, its current reports were cleared before the first iteration"
    else
        log_info "kmemleak is unavailable (needs CONFIG_DEBUG_KMEMLEAK and debugfs), leaks are checked through the resource counters only"
    fi
    log_every=$((ITERATIONS / 10))
    [ "$log_every" -gt 0 ] || log_every=1
    i=1
    while [ "$i" -le "$ITERATIONS" ]; do
        for d in $valid; do
            name="${d##*/}"
            case " $failed " in *" $name "*) continue ;; esac
            if [ ! -d "$d" ]; then
                test_result_record FAIL "$name: sysfs entry vanished at iteration $i"
                failed="$failed $name"
                continue
            fi
            cur=$(watchdog_invariant_attrs "$d")
            dyn_state=ok
            watchdog_mutable_attrs_valid "$d" || dyn_state="invalid: $WATCHDOG_ATTR_REASON"
            printf '%s %s %s %s (%s)\n' "$name" "$i" "$cur" "$WATCHDOG_MUTABLE_VALUES" "$dyn_state" >>"$SAMPLES"
            if [ "$i" -eq 1 ] || [ $((i % log_every)) -eq 0 ]; then
                log_info "$name iter $i: $cur $WATCHDOG_MUTABLE_VALUES"
            fi
            base=$(cat "$OUT_DIR/$name.base")
            if [ "$dyn_state" != ok ]; then
                test_result_record FAIL "$name: invalid mutable attributes at iteration $i: $WATCHDOG_ATTR_REASON"
                failed="$failed $name"
            elif [ "$cur" != "$base" ]; then
                test_result_record FAIL "$name: attributes changed at iteration $i: '$base' -> '$cur'"
                failed="$failed $name"
            fi
        done
        done_iter=$i
        if [ $((i % RESOURCE_EVERY)) -eq 0 ]; then
            printf '%s %s mono_ms=%s\n' "$i" "$(system_resource_snapshot)" "$(get_monotonic_ms)" >>"$OUT_DIR/resources.log"
        fi
        i=$((i + 1))
    done
    for d in $valid; do
        name="${d##*/}"
        case " $failed " in
            *" $name "*) ;;
            *) test_result_record PASS "$name: $done_iter iterations read stable invariant attributes ($(cat "$OUT_DIR/$name.base")) and valid timeout, state, timeleft and status" ;;
        esac
    done

    RES_AFTER=$(system_resource_snapshot)
    RES_AFTER_MS=$(get_monotonic_ms)
    # The last iterations count in the second half even when they end
    # between two samples.
    if [ $((done_iter % RESOURCE_EVERY)) -ne 0 ]; then
        printf '%s %s mono_ms=%s\n' "$done_iter" "$RES_AFTER" "$RES_AFTER_MS" >>"$OUT_DIR/resources.log"
    fi
    printf 'end %s mono_ms=%s\n' "$RES_AFTER" "$RES_AFTER_MS" >>"$OUT_DIR/resources.log"
    log_info "Resources after: $RES_AFTER"
    log_info "Resources over the whole run: $(system_resource_summary "$RES_BEFORE" "$RES_AFTER"), sunreclaim_kb $(system_resource_field "$RES_BEFORE" sunreclaim_kb) -> $(system_resource_field "$RES_AFTER" sunreclaim_kb). Total slab is logged only"
    if growth=$(system_resource_growth "$RES_BEFORE" "$RES_AFTER" "$MAX_FILE_HANDLE_GROWTH" "$MAX_TASK_GROWTH" - -); then
        test_result_record PASS "File handles $(system_resource_field "$RES_BEFORE" file_handles) -> $(system_resource_field "$RES_AFTER" file_handles) and tasks $(system_resource_field "$RES_BEFORE" tasks) -> $(system_resource_field "$RES_AFTER" tasks) over $done_iter iterations, within +$MAX_FILE_HANDLE_GROWTH and +$MAX_TASK_GROWTH"
    else
        test_result_record FAIL "File handles or tasks grew over $done_iter iterations: $(printf '%s\n' "$growth" | tr '\n' ';' | sed 's/;$//'), see $OUT_DIR/resources.log"
    fi
    # The second half, from the last sample at or before the middle.
    HALF="$OUT_DIR/resources-second-half.txt"
    if start=$(system_resource_series_from "$OUT_DIR/resources.log" $((done_iter / 2)) "$HALF"); then
        half=${start%% *}
        RES_MID=${start#* }
    else
        half=0
        RES_MID=$RES_BEFORE
    fi
    window="iterations $((half + 1))-$done_iter"
    log_info "Unreclaimable slab from iteration $half, iteration:kB: $(system_resource_series_field "$HALF" sunreclaim_kb)"
    if growth=$(system_resource_growth "$RES_MID" "$RES_AFTER" - - - "$MAX_KERNEL_MEM_GROWTH_KB" "$MAX_UNRECLAIM_GROWTH_KB"); then
        test_result_record PASS "Unreclaimable slab $(system_resource_field "$RES_MID" sunreclaim_kb) -> $(system_resource_field "$RES_AFTER" sunreclaim_kb) kB and kernel-held memory $(system_resource_field "$RES_MID" kernel_kb) -> $(system_resource_field "$RES_AFTER" kernel_kb) kB over $window, within +$MAX_UNRECLAIM_GROWTH_KB and +$MAX_KERNEL_MEM_GROWTH_KB kB"
    else
        log_file_with_label "resources" "$OUT_DIR/resources.log" 60
        test_result_record FAIL "Resources grew over $window: $(printf '%s\n' "$growth" | tr '\n' ';' | sed 's/;$//'), see $OUT_DIR/resources.log"
    fi
    if rate=$(system_resource_step_rate sunreclaim_kb "$HALF"); then
        r_med=$(printf '%s\n' "$rate" | awk '{ print $1 }')
        r_trim=$(printf '%s\n' "$rate" | awk '{ print $2 }')
        r_int=$(printf '%s\n' "$rate" | awk '{ print $3 }')
        r_span=$(printf '%s\n' "$rate" | awk '{ print $4 }')
        # Iterations per second over the same window turn bytes per
        # iteration into kB/s.
        if r_ips=$(system_resource_series_count_rate "$HALF"); then
            r_kbs="$(awk -v m="$r_med" -v t="$r_trim" -v r="$r_ips" 'BEGIN { printf "%.3f and %.3f", m * r / 1024, t * r / 1024 }') kB/s at $r_ips iterations/s"
        else
            r_kbs="kB/s unavailable"
        fi
        rate_text="median $r_med and trimmed mean $r_trim bytes per iteration ($r_kbs) over $r_int intervals spanning $r_span iterations"
        if [ "$r_int" -lt "$MIN_RATE_INTERVALS" ]; then
            test_result_record SKIP "Unreclaimable slab growth rate in $window is not judged, $rate_text: it needs $MIN_RATE_INTERVALS intervals of $RESOURCE_EVERY iterations, raise --iterations"
        elif awk -v s="$r_med" -v t="$r_trim" -v l="$MAX_UNRECLAIM_BYTES_PER_ITER" 'BEGIN { exit !(s > l || t > l) }'; then
            log_file_with_label "resources" "$HALF" 60
            test_result_record FAIL "Unreclaimable slab grew at a $rate_text in $window, above $MAX_UNRECLAIM_BYTES_PER_ITER: watchdog sysfs reads may leak, see $HALF"
        else
            test_result_record PASS "Unreclaimable slab growth in $window: $rate_text, within $MAX_UNRECLAIM_BYTES_PER_ITER"
        fi
    else
        test_result_record SKIP "Unreclaimable slab growth rate in $window is not judged: fewer than 3 readable samples, raise --iterations"
    fi

    # A leak in the read path would be allocated by kernfs or sysfs code on
    # behalf of the watchdog attributes.
    if [ "$KMEMLEAK" -eq 1 ]; then
        kmemleak_report "$OUT_DIR/kmemleak-watchdog.log" 'watchdog|wdt|kernfs_fop|kernfs_seq|sysfs_kf'
        case $? in
            0)
                log_file_with_label "kmemleak" "$OUT_DIR/kmemleak-watchdog.log" 30
                test_result_record FAIL "kmemleak reports unreferenced objects from watchdog, kernfs or sysfs read code, see $OUT_DIR/kmemleak-watchdog.log"
                ;;
            1)
                test_result_record PASS "kmemleak reports no unreferenced object from watchdog, kernfs or sysfs read code after $done_iter iterations (objects younger than 5 s are not yet reported)"
                ;;
            *)
                log_warn "The kmemleak scan could not run, leaks were checked through the resource counters only"
                ;;
        esac
    fi
fi

kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "the watchdog sysfs stability run" || true
for d in $dirs; do
    if [ ! -d "$d" ]; then
        test_result_record FAIL "${d##*/}: sysfs entry missing after the run"
    fi
done
test_result_finish
