#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure the delay from a keepalive to the bark ("watchdogN: pretimeout
# event") against timeout - pretimeout over N samples with the noop
# governor, and report median, min and max in ms and a CSV. Destructive: a
# missed bark leaves the board to the bite only if the client fails to ping.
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
. "$TOOLS/lib_watchdog.sh"

TESTNAME="Watchdog_Bark_Latency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=watchdog_session_cleanup
trap 'watchdog_session_cleanup' EXIT
trap 'watchdog_session_cleanup; test_result_finish FAIL "Watchdog bark latency KPI interrupted, magic close sent and governor restored"' HUP INT TERM PIPE

SAMPLES=5
TIMEOUT=10
PRETIMEOUT=5
TOLERANCE_MS=500
RELEASE_SYSTEMD=1

# usage
# Print supported options.
usage() {
    cat <<EOF2
Usage: $0 [--samples N] [--timeout S] [--pretimeout S] [--tolerance-ms MS] [--release-systemd 0|1] [--help]

  --samples          Barks to measure, 1 to 50 (default $SAMPLES).
  --timeout          Watchdog timeout, 4 to 120, capped to max_timeout (default $TIMEOUT).
  --pretimeout       Pretimeout, 2 to 60, capped to timeout/2 (default $PRETIMEOUT).
  --tolerance-ms     Largest allowed |latency - (timeout - pretimeout)| of any
                     sample, 1 to 10000 (default $TOLERANCE_MS).
  --release-systemd  1 hands a watchdog that PID 1 systemd holds for
                     RuntimeWatchdogSec over to the test and restores it
                     afterwards (default $RELEASE_SYSTEMD).

Destructive: run on a board reserved for it, in a fresh boot. Selects the noop
pretimeout governor and, for each sample, pings the watchdog with
Runner/utils/watchdog_ioctl_client.py and waits without pinging until the
kernel logs "watchdogN: pretimeout event", then pings at once. The latency is
the /dev/kmsg time of the event minus the CLOCK_MONOTONIC_RAW time of the ping
(both on one clock through a /dev/kmsg marker). Prints the samples, median,
min and max in ms and writes them to bark_latency.csv. FAIL when a bark is
missed or a sample is off by more than --tolerance-ms. Needs root and python3.
EOF2
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --samples|--timeout|--pretimeout|--tolerance-ms|--release-systemd)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                case "$1" in
                    --samples) SAMPLES="$2" ;;
                    --timeout) TIMEOUT="$2" ;;
                    --pretimeout) PRETIMEOUT="$2" ;;
                    --tolerance-ms) TOLERANCE_MS="$2" ;;
                    --release-systemd) RELEASE_SYSTEMD="$2" ;;
                esac
                shift 2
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
is_decimal_in_range "$SAMPLES" 1 50 || test_result_finish FAIL "--samples '$SAMPLES' must be an integer from 1 to 50"
is_decimal_in_range "$TIMEOUT" 4 120 || test_result_finish FAIL "--timeout '$TIMEOUT' must be an integer from 4 to 120"
is_decimal_in_range "$PRETIMEOUT" 2 60 || test_result_finish FAIL "--pretimeout '$PRETIMEOUT' must be an integer from 2 to 60"
is_decimal_in_range "$TOLERANCE_MS" 1 10000 || test_result_finish FAIL "--tolerance-ms '$TOLERANCE_MS' must be an integer from 1 to 10000"
case "$RELEASE_SYSTEMD" in
    0|1) ;;
    *) test_result_finish FAIL "--release-systemd '$RELEASE_SYSTEMD' must be 0 or 1" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mkfifo awk sed sort grep dmesg python3; then
    test_result_finish SKIP "Image utilities cat/mkdir/mkfifo/awk/sed/sort/grep/dmesg/python3 are unavailable; python3 ships in qcom-multimedia-image through packagegroup-qcom-test-pkgs (python3-dbus)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ensure_reasonable_clock || log_warn "The wall clock is not set; all durations here are monotonic"
wait_for_time_sync 20 || log_info "Clock not synchronized within 20 s; durations here are monotonic"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
uid=$(id -u 2>/dev/null || printf 'unknown')
[ "$uid" = 0 ] || test_result_finish SKIP "Writing pretimeout_governor and opening /dev/watchdogN need root (uid=$uid)"
boot_id=$(kernel_attribute_value /proc/sys/kernel/random/boot_id 2>/dev/null) || boot_id=unknown
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) samples=$SAMPLES timeout=$TIMEOUT pretimeout=$PRETIMEOUT tolerance=${TOLERANCE_MS}ms release_systemd=$RELEASE_SYSTEMD boot_id=$boot_id kernel=$(uname -r)"
scan_dmesg_errors "$OUT_DIR/kernel-before" "$WATCHDOG_KERNEL_LOG_REGEX" "" "$WATCHDOG_KERNEL_LOG_REGEX" >/dev/null 2>&1 || true

exercised=0
for d in $dirs; do
    name="${d##*/}"
    wdir="$OUT_DIR/$name"
    mkdir -p "$wdir"
    watchdog_bark_session_open "$d" "$wdir" "$RELEASE_SYSTEMD" "$TIMEOUT" "$PRETIMEOUT"
    case $? in
        0) ;;
        2)
            test_result_record SKIP "$WATCHDOG_BARK_REASON"
            watchdog_session_cleanup || true
            continue
            ;;
        *)
            test_result_record FAIL "$WATCHDOG_BARK_REASON"
            watchdog_session_cleanup || true
            continue
            ;;
    esac
    exercised=$((exercised + 1))
    expect=$WATCHDOG_BARK_MS
    csv="$wdir/bark_latency.csv"
    printf 'watchdog,sample,timeout_s,pretimeout_s,expected_ms,latency_ms,deviation_ms,irq_delta\n' >"$csv"
    irq=$(watchdog_bark_irq) || irq=""
    log_info "$name: bark IRQ ${irq:-not found} affinity=$(cat "/proc/irq/$irq/effective_affinity_list" 2>/dev/null || printf 'n/a')"
    missed=0
    off=0
    i=1
    while [ "$i" -le "$SAMPLES" ]; do
        irq0=""
        [ -z "$irq" ] || irq0=$(watchdog_irq_total "$irq")
        watchdog_session_cmd barkwait "$WATCHDOG_BARK_WAIT_MS"
        found=$(watchdog_session_field found) || found=""
        lat=$(watchdog_session_field latency_ms) || lat=""
        irqd=n/a
        [ -z "$irq" ] || irqd=$(($(watchdog_irq_total "$irq") - irq0))
        if [ "$found" != 1 ]; then
            test_result_record FAIL "$name: sample $i: no bark within $WATCHDOG_BARK_WAIT_MS ms of the keepalive (expected after $expect ms, wdt_bark IRQ delta $irqd): $WATCHDOG_SESSION_REPLY"
            printf '%s,%s,%s,%s,%s,,,%s\n' "$name" "$i" "$WATCHDOG_BARK_TIMEOUT" "$WATCHDOG_BARK_PRETIMEOUT" "$expect" "$irqd" >>"$csv"
            missed=$((missed + 1))
        else
            dev=$(awk -v l="$lat" -v e="$expect" 'BEGIN { printf "%.1f", l - e }')
            printf '%s,%s,%s,%s,%s,%s,%s,%s\n' "$name" "$i" "$WATCHDOG_BARK_TIMEOUT" "$WATCHDOG_BARK_PRETIMEOUT" "$expect" "$lat" "$dev" "$irqd" >>"$csv"
            log_info "$name: sample $i latency=${lat} ms expected=${expect} ms deviation=${dev} ms irq_delta=$irqd"
            if awk -v d="$dev" -v t="$TOLERANCE_MS" 'BEGIN { exit !(d > t || d < -t) }'; then
                off=$((off + 1))
            fi
        fi
        i=$((i + 1))
    done
    watchdog_bark_dmesg "$SAMPLES"
    log_info "$name: CSV $csv"
    while IFS= read -r line; do
        log_info "CSV: $line"
    done <"$csv"
    stats=$(awk -F, 'NR > 1 && $6 != "" { print $6 }' "$csv" | sort -n | awk '
        { v[NR] = $1 }
        END {
            if (NR == 0) { print "n=0"; exit }
            med = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
            printf "n=%d median_ms=%.1f min_ms=%.1f max_ms=%.1f", NR, med, v[1], v[NR]
        }')
    log_info "KPI $name bark latency: $stats expected_ms=$expect tolerance_ms=$TOLERANCE_MS timeout=$WATCHDOG_BARK_TIMEOUT pretimeout=$WATCHDOG_BARK_PRETIMEOUT"
    if [ "$missed" -eq 0 ] && [ "$off" -eq 0 ]; then
        test_result_record PASS "$name: $SAMPLES barks, latency $stats against timeout - pretimeout = $expect ms (tolerance $TOLERANCE_MS ms)"
    elif [ "$off" -gt 0 ]; then
        test_result_record FAIL "$name: $off of $SAMPLES samples deviate more than $TOLERANCE_MS ms from $expect ms: $stats"
    fi
    released=${WATCHDOG_SYSTEMD_RELEASED:-0}
    if ! watchdog_bark_session_close "$d"; then
        test_result_record FAIL "$name: $WATCHDOG_BARK_REASON"
    fi
    watchdog_governor_restore || true
    [ "$released" -ne 1 ] || watchdog_systemd_restore || true
done

boot_id2=$(kernel_attribute_value /proc/sys/kernel/random/boot_id 2>/dev/null) || boot_id2=unknown
if [ "$boot_id2" != "$boot_id" ]; then
    test_result_record FAIL "boot_id changed from $boot_id to $boot_id2 during the test, the board was reset"
fi
kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "the bark latency KPI" \
    'watchdog did not stop|Failed to stop watchdog' || true
if [ "$exercised" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No watchdog could be armed for a bark: ${TEST_RESULT_FIRST_SKIP:-see the log}"
fi
test_result_finish
