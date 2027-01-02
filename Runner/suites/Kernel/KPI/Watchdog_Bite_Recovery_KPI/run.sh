#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Timing of an APPS hardware watchdog bite and of the system recovery after
# it. The feeder is stopped (the watchdog is closed without the magic
# character, noop pretimeout governor), so the kernel stays alive and logs
# the bark. Measured: the bark delay after the last ping against
# timeout - pretimeout (kernel timestamps), the time from the last ping to
# the next boot (wall clock, only when it was synchronized on both sides),
# per remote processor the boot to "is now up" time and its own start time
# (kernel timestamps), and the boot to readiness of its rpmsg channels, of
# the QRTR services and of the FastRPC nodes, sampled from early boot by a
# testkit unit. Results go to kpi.csv and the console; goals are optional.
#
# Three phases share one state directory. --phase arm records the watchdog and
# the subsystems, switches download_mode and kdump off, selects the noop
# governor, installs the boot timeline unit, has systemd release the watchdog
# and records the feeder stop. Its result is published by the next YAML step,
# then --phase trigger closes the watchdog after --delay seconds, timed by
# wdtbite_trigger_pending so that the job's next boot step sees the new boot.
# --phase verify runs in the next boot.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_system.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_reboot_cycle.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_crashdump.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_watchdog_bite.sh"

TESTNAME="Watchdog_Bite_Recovery_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# The trigger phase runs after the arm result was published and must not
# replace it, so it keeps its own result file.
case " $* " in
    *" --phase trigger "*) RES_FILE="$SCRIPT_DIR/$TESTNAME-trigger.res" ;;
esac
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PHASE=arm
STATE_DIR="$PWD/results/$TESTNAME/state"
WATCHDOG=auto
ALLOW_SDI=0
TIMELINE_SECONDS=240
MAX_BARK_ERROR_MS=""
MAX_RESET_SECONDS=""
MAX_REMOTEPROC_SECONDS=""
MAX_READY_SECONDS=""
ARMED=0
PSTORE_MOUNTED=0

usage() {
    cat <<EOT
Usage: $0 [--phase arm|trigger|verify] [--state-dir DIR] [--delay SECONDS]
          [--watchdog auto|watchdogN] [--allow-sdi 0|1]
          [--timeline-seconds SECONDS] [--max-bark-error-ms MS]
          [--max-reset-seconds S] [--max-remoteproc-seconds S]
          [--max-ready-seconds S] [--fallback-reboot 0|1] [--help]

  --phase                   arm prepares the feeder stop, trigger stops
                            feeding the watchdog so it bites, verify
                            measures the next boot (default $PHASE).
  --state-dir               State shared by both phases; it must survive the
                            reset (default \$PWD/results/$TESTNAME/state).
  --delay                   Seconds between the start of --phase trigger
                            and the feeder stop (default $REBOOT_DELAY).
  --watchdog                Watchdog to bite: auto picks the only one or the
                            one systemd holds (default $WATCHDOG).
  --allow-sdi               1 bites even when SDI stays at the firmware
                            default, which can leave the target in RAM dump
                            mode (default $ALLOW_SDI).
  --timeline-seconds        Boot age up to which the subsystems are sampled
                            (default $TIMELINE_SECONDS).
  --max-bark-error-ms       Optional goal: largest difference between the bark
                            delay and timeout - pretimeout.
  --max-reset-seconds       Optional goal: last ping to the next kernel start.
  --max-remoteproc-seconds  Optional goal: boot to "is now up" of every
                            remote processor.
  --max-ready-seconds       Optional goal: boot to readiness of every rpmsg,
                            QRTR and FastRPC item.
  --fallback-reboot         1 reboots the target when arm does not trigger
                            the bite, so a job waiting for the next boot
                            proceeds (default $REBOOT_FALLBACK).

No goal applies unless given. DESTRUCTIVE: the watchdog resets the SoC. Run
--phase arm, then --phase trigger, wait for the target to boot again, then
run --phase verify from the same directory.
EOT
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--delay|--watchdog|--allow-sdi|--timeline-seconds|--max-bark-error-ms|--max-reset-seconds|--max-remoteproc-seconds|--max-ready-seconds|--fallback-reboot)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --delay) REBOOT_DELAY=$2 ;;
                --watchdog) WATCHDOG=$2 ;;
                --allow-sdi) ALLOW_SDI=$2 ;;
                --timeline-seconds) TIMELINE_SECONDS=$2 ;;
                --max-bark-error-ms) MAX_BARK_ERROR_MS=$2 ;;
                --max-reset-seconds) MAX_RESET_SECONDS=$2 ;;
                --max-remoteproc-seconds) MAX_REMOTEPROC_SECONDS=$2 ;;
                --max-ready-seconds) MAX_READY_SECONDS=$2 ;;
                --fallback-reboot) REBOOT_FALLBACK=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$PHASE" in
    arm|trigger|verify) ;;
    *) test_result_finish FAIL "--phase must be arm, trigger or verify, got '$PHASE'" ;;
esac
for opt in "delay:$REBOOT_DELAY" "timeline-seconds:$TIMELINE_SECONDS"; do
    case "${opt#*:}" in
        ''|0|*[!0-9]*) test_result_finish FAIL "--${opt%%:*} must be a positive number of seconds, got '${opt#*:}'" ;;
    esac
done
for opt in "max-bark-error-ms:$MAX_BARK_ERROR_MS" "max-reset-seconds:$MAX_RESET_SECONDS" \
           "max-remoteproc-seconds:$MAX_REMOTEPROC_SECONDS" "max-ready-seconds:$MAX_READY_SECONDS"; do
    [ -z "${opt#*:}" ] || decimal_greater_than "${opt#*:}" 0 ||
        test_result_finish FAIL "--${opt%%:*} must be a positive number, got '${opt#*:}'"
done
for opt in "allow-sdi:$ALLOW_SDI" "fallback-reboot:$REBOOT_FALLBACK"; do
    case "${opt#*:}" in
        0|1) ;;
        *) test_result_finish FAIL "--${opt%%:*} must be 0 or 1, got '${opt#*:}'" ;;
    esac
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep head cat dmesg find sort wc; then
    test_result_finish SKIP "Image-provided utilities for watchdog bite timing are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
reboot_state_init "$STATE_DIR" || test_result_finish FAIL "Cannot use state directory $STATE_DIR"
log_info "Phase $PHASE, evidence $OUT_DIR, state $REBOOT_STATE_DIR"
log_info "Target: $(uname -r) on $(tr -d '\000' </proc/device-tree/model 2>/dev/null || printf 'unknown model')"

# cleanup
# Undo the arm changes and remove the timeline unit when no bite was
# scheduled; in the verify phase remove the timeline unit and the UEFI
# variable probe. Unmount a pstore mounted by this run.
cleanup() {
    cleanup_rc=0
    if [ "$PHASE" = arm ] && [ "$ARMED" -eq 0 ]; then
        wdtbite_timeline_remove || cleanup_rc=1
        wdtbite_arm_undo "$OUT_DIR" || cleanup_rc=1
        reboot_arm_cleanup "$OUT_DIR"
        ARMED=1
    fi
    if [ "$PHASE" = verify ]; then
        wdtbite_timeline_remove || cleanup_rc=1
        reboot_efi_probe_remove "$OUT_DIR" || true
    fi
    if [ "$PSTORE_MOUNTED" -eq 1 ]; then
        umount /sys/fs/pstore 2>/dev/null || log_warn "Could not unmount the pstore mounted by this test"
        PSTORE_MOUNTED=0
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Watchdog bite timing interrupted"' HUP INT TERM

# kpi_row <metric> <value> <unit> <goal> <note>
# Append a row to kpi.csv and log it; record FAIL when <goal> is set and
# <value> exceeds it.
kpi_row() {
    printf '%s,%s,%s,%s,%s\n' "$1" "$2" "$3" "${4:-none}" "$5" >>"$KPI_CSV"
    log_info "KPI $1 = $2 $3 (goal ${4:-none})${5:+: $5}"
    if [ -n "$4" ] && decimal_greater_than "$2" "$4"; then
        test_result_record FAIL "$1 is $2 $3, over the goal of $4 $3"
    fi
}

if [ "$PHASE" = trigger ]; then
    ARMED=1
    wdtbite_trigger_pending "$OUT_DIR/trigger.log"
    case $? in
        0)
            log_info "$WDTBITE_REASON"
            exit 0
            ;;
        2)
            log_info "$WDTBITE_REASON, nothing to trigger"
            exit 0
            ;;
    esac
    test_result_finish FAIL "$WDTBITE_REASON"
fi

if pstore_state=$(reboot_pstore_mount); then
    [ "$pstore_state" = mounted ] && PSTORE_MOUNTED=1
else
    log_warn "pstore is not mounted at /sys/fs/pstore and could not be mounted"
fi

if [ "$PHASE" = arm ]; then
    TRIGGER_LOG="$OUT_DIR/trigger.log"
    reboot_state_reset || test_result_finish FAIL "Cannot write $REBOOT_STATE_FILE"
    if [ "$(id -u)" -ne 0 ]; then
        wdtbite_arm_finish SKIP "Taking the watchdog from systemd needs root" "$TRIGGER_LOG"
    fi
    wdtbite_select_watchdog "$WATCHDOG"
    case $? in
        0) ;;
        2) wdtbite_arm_finish SKIP "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
        *) wdtbite_arm_finish FAIL "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
    esac
    pretimeout=0
    [ ! -e "$WDTBITE_DIR/pretimeout" ] || pretimeout=$(kernel_attribute_value "$WDTBITE_DIR/pretimeout" 2>/dev/null)
    is_unsigned_number "$pretimeout" || pretimeout=0
    if [ "$(kernel_attribute_value "$WDTBITE_DIR/nowayout" 2>/dev/null)" = 1 ]; then
        wdtbite_arm_finish SKIP "${WDTBITE_DIR##*/} has nowayout=1: once systemd closes it, it keeps running unfed until the trigger" "$TRIGGER_LOG"
    fi
    wdtbite_pstore_arm "$OUT_DIR"
    governor=-
    [ "$pretimeout" -eq 0 ] || [ ! -e "$WDTBITE_DIR/pretimeout_governor" ] || governor=noop
    wdtbite_arm_prepare "$OUT_DIR" "$ALLOW_SDI" "$governor" 0
    case $? in
        0) ;;
        2) wdtbite_arm_finish SKIP "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
        *) wdtbite_arm_finish FAIL "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
    esac
    if ! wdtbite_timeline_install "$TIMELINE_SECONDS"; then
        wdtbite_arm_finish FAIL "The next boot cannot be sampled: $WDTBITE_REASON" "$TRIGGER_LOG"
    fi
    log_info "Boot timeline unit $(reboot_state_get timeline_unit || true): samples the next boot up to ${TIMELINE_SECONDS}s for $(awk -F '|' '$3 == "running" || $3 == "attached" { printf "%s ", $2 }' "$REBOOT_STATE_DIR/before/remoteproc.txt")and their rpmsg, QRTR and FastRPC items"
    if watchdog_dev_holders "${WDTBITE_DIR##*/}" "$WDTBITE_NODE" >/dev/null 2>&1; then
        watchdog_systemd_release "$WDTBITE_DIR" "$WDTBITE_NODE" "$OUT_DIR/systemd"
        case $? in
            0) ;;
            2) wdtbite_arm_finish SKIP "${WDTBITE_DIR##*/} cannot be taken over (FF04): $WATCHDOG_SYSTEMD_REASON" "$TRIGGER_LOG" ;;
            *) wdtbite_arm_finish FAIL "${WDTBITE_DIR##*/} could not be taken from systemd: $WATCHDOG_SYSTEMD_REASON" "$TRIGGER_LOG" ;;
        esac
    else
        log_info "Nobody holds $WDTBITE_NODE, the trigger opens it directly"
    fi
    timeout=$(kernel_attribute_value "$WDTBITE_DIR/timeout" 2>/dev/null) || timeout=""
    if ! is_unsigned_number "$timeout" || [ "$timeout" -eq 0 ]; then
        wdtbite_arm_finish FAIL "${WDTBITE_DIR##*/} reports no usable timeout ('$timeout')" "$TRIGGER_LOG"
    fi
    reboot_state_set stop_timeout "$timeout"
    reboot_state_set stop_pretimeout "$pretimeout"
    reboot_state_set min_bite "$((timeout - 1))"
    if ! wdtbite_arm_pending feeder-stop "$REBOOT_DELAY" "$WDTBITE_NODE" "$timeout"; then
        wdtbite_arm_finish FAIL "Cannot record the pending feeder stop in $REBOOT_STATE_FILE" "$TRIGGER_LOG"
    fi
    ARMED=1
    wdtbite_arm_finish PASS "Armed: ${WDTBITE_DIR##*/} released by systemd (timeout ${timeout}s, pretimeout ${pretimeout}s, governor $governor), download_mode off (SDI $(reboot_state_get sdi_state || printf 'n/a')); --phase trigger closes it without the magic character ${REBOOT_DELAY}s after it starts; run --phase verify after the watchdog reset" "$TRIGGER_LOG"
fi

# Verify phase.
KPI_CSV="$OUT_DIR/kpi.csv"
printf 'metric,value,unit,goal,note\n' >"$KPI_CSV" || test_result_finish FAIL "Cannot write $KPI_CSV"
reboot_verify_start "the watchdog bite" "the feeder stop did not happen or"
wdtbite_verify_trigger || true
ensure_reasonable_clock || true
wait_for_time_sync 60 || true
wdtbite_verify_watchdog 60 || true
wdtbite_verify_cardreset
timeout=$(reboot_state_get stop_timeout || true)
pretimeout=$(reboot_state_get stop_pretimeout || printf '0')
is_unsigned_number "$pretimeout" || pretimeout=0

# Bark delay: the close pings once and logs "did not stop"; the bark comes
# timeout - pretimeout seconds later (qcom-wdt programs bark_time so).
klog="$REBOOT_STATE_DIR/trigger-klog.txt"
if [ -s "$klog" ]; then
    log_info "Kernel lines the trigger kept until the bite:"
    sed 's/^/    /' "$klog"
fi
if [ "$pretimeout" -gt 0 ]; then
    t_close=$(kernel_log_first_seconds "$klog" 'watchdog did not stop') || t_close=""
    t_bark=$(kernel_log_first_seconds "$klog" 'pretimeout event') || t_bark=""
    if [ -z "$t_close" ] || [ -z "$t_bark" ]; then
        test_result_record FAIL "The bark delay is not measurable: the armed boot logged ${t_close:+no 'pretimeout event'}${t_close:-no 'watchdog did not stop!'} before the bite (noop governor, pretimeout ${pretimeout}s), see $klog"
    elif bark_ms=$(kernel_seconds_delta_ms "$t_close" "$t_bark"); then
        want_ms=$(((timeout - pretimeout) * 1000))
        err_ms=$(awk -v a="$bark_ms" -v b="$want_ms" 'BEGIN { d = a - b; if (d < 0) d = -d; printf "%.3f\n", d }')
        kpi_row bark_delay "$bark_ms" ms "" "last ping at ${t_close}s, bark at ${t_bark}s, expected $want_ms ms"
        kpi_row bark_error "$err_ms" ms "$MAX_BARK_ERROR_MS" "difference to timeout ${timeout}s - pretimeout ${pretimeout}s"
        test_result_record PASS "Bark ${bark_ms} ms after the last ping, timeout - pretimeout is ${want_ms} ms"
    else
        test_result_record FAIL "The bark at ${t_bark}s precedes the last ping at ${t_close}s"
    fi
else
    log_info "${WDTBITE_DIR##*/} has no pretimeout, so there is no bark to time"
fi

# Last ping to the next boot, by the wall clock.
wdtbite_verify_reset_time "$(reboot_state_get min_bite || printf '0')"
reset=$(reboot_state_get reset_seconds || true)
if is_unsigned_number "$reset"; then
    kpi_row last_ping_to_boot "$reset" s "$MAX_RESET_SECONDS" "bite after ${timeout}s, then firmware and boot loader, by the wall clock in whole seconds"
else
    printf 'last_ping_to_boot,,s,%s,%s\n' "${MAX_RESET_SECONDS:-none}" "$reset" >>"$KPI_CSV"
    log_info "KPI last_ping_to_boot: $reset"
fi

# Remote processors: kernel printk times of this boot.
bootlog="$OUT_DIR/boot-printk.log"
if ! kernel_boot_log_capture "$bootlog" printk; then
    test_result_record FAIL "This boot's kernel log with printk times does not reach the boot banner ($KERNEL_BOOT_LOG_SOURCE), the remote processor times cannot be read"
fi
before="$REBOOT_STATE_DIR/before"
awk -F '|' '$3 == "running" || $3 == "attached" { print $2 }' "$before/remoteproc.txt" >"$OUT_DIR/remoteprocs.txt"
while read -r name; do
    [ -n "$name" ] || continue
    t_up=$(kernel_log_first_seconds "$bootlog" "remote processor $name is now (up|attached)") || t_up=""
    t_on=$(kernel_log_first_seconds "$bootlog" "(powering up|attaching to) $name\$") || t_on=""
    if [ -z "$t_up" ]; then
        test_result_record FAIL "Remote processor $name ran before the bite, but this boot logged no 'remote processor $name is now up' (state now: $(remoteproc_state_summary))"
        continue
    fi
    kpi_row "remoteproc_${name}_boot_to_up" "$t_up" s "$MAX_REMOTEPROC_SECONDS" "kernel time of 'remote processor $name is now up'"
    if [ -n "$t_on" ] && start_ms=$(kernel_seconds_delta_ms "$t_on" "$t_up"); then
        kpi_row "remoteproc_${name}_start_to_up" "$start_ms" ms "" "from 'powering up $name' at ${t_on}s"
    fi
done <"$OUT_DIR/remoteprocs.txt"

# rpmsg, QRTR and FastRPC readiness from the boot timeline unit, once it
# has finished: every item is back or the boot is --timeline-seconds old.
tl="$REBOOT_STATE_DIR/timeline.txt"
while ! grep -q '^end ' "$tl" 2>/dev/null &&
      [ "$(reboot_uptime_seconds)" -le $((TIMELINE_SECONDS + 15)) ]; do
    sleep 2
done
systemctl stop "$WDTBITE_TIMELINE_UNIT" >/dev/null 2>&1 || true
wdtbite_timeline_remove || log_warn "The boot timeline unit stays installed"
if [ -s "$tl" ] && ! grep -q '^end ' "$tl"; then
    test_result_record FAIL "The boot timeline unit did not finish by ${TIMELINE_SECONDS}s of boot (last line: $(tail -n 1 "$tl"))"
fi
if [ ! -s "$tl" ]; then
    test_result_record FAIL "The boot timeline unit $WDTBITE_TIMELINE_UNIT did not write $tl in this boot: $(journalctl -b -u "$WDTBITE_TIMELINE_UNIT" --no-pager 2>/dev/null | tail -n 3 | tr '\n' ' ')"
else
    log_info "Boot timeline ($tl):"
    sed 's/^/    /' "$tl"
    first=$(awk '$1 == "start" { print $2; exit }' "$tl")
    while read -r item at prev; do
        case "$item" in
            start|end|remoteproc:*) continue ;;
        esac
        if [ "$at" = timeout ]; then
            test_result_record FAIL "${item%%:*} ${item#*:} was not back when the boot was ${TIMELINE_SECONDS}s old (sampled from ${first}s)"
            continue
        fi
        note="first sample without it; previous sample ${prev}s"
        [ "$prev" != "$first" ] || note="already back at the first sample, ${first}s after boot (an upper bound)"
        kpi_row "$(printf '%s' "$item" | tr ':' '_')_boot_to_ready" "$at" s "$MAX_READY_SECONDS" "$note"
    done <"$tl"
fi
wdtbite_kdump_restore
case $? in
    0) test_result_record PASS "The crash kernel that was loaded before the arm phase is loaded again" ;;
    1) test_result_record FAIL "$WDTBITE_REASON" ;;
esac
log_info "KPI table: $KPI_CSV"
sed 's/^/    /' "$KPI_CSV"
test_result_finish
