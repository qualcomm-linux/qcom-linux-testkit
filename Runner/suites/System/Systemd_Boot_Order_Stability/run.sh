#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Repeat the boot ordering validation (default 10 iterations, optional duration) and check each round, immutability of boot timestamps and that PID 1 keeps its identity and descriptor count

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Systemd_Boot_Order_Stability"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"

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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    echo "$TESTNAME FAIL" >"$RES_FILE"
    exit 0
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_systemd_boot.sh"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

BOOT_TO="${BOOT_TO:-180}"
ITERATIONS="${ITERATIONS:-10}"
DURATION="${DURATION:-0}"
FD_GROWTH_MAX="${FD_GROWTH_MAX:-10}"
EVID="$SCRIPT_DIR/results/$TESTNAME"

usage() {
    cat <<USAGE
Usage: $0 [--boot-timeout S] [--iterations N] [--duration N] [--fd-growth-max N] [--help]

  --boot-timeout S  Bounded wait for is-system-running to report running or
                    degraded, 1 to 1800 (default $BOOT_TO, env BOOT_TO)
  --iterations      Snapshot and check rounds (default $ITERATIONS, env ITERATIONS)
  --duration        Extra seconds to keep iterating, 0 = none (default $DURATION, env DURATION)
  --fd-growth-max   Allowed growth of PID 1 open descriptors after warm-up
                    iteration 1 (default $FD_GROWTH_MAX, env FD_GROWTH_MAX)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --boot-timeout)
            [ "$#" -ge 2 ] || sdb_usage_error "--boot-timeout needs a value"
            BOOT_TO="$2"
            shift 2
            ;;
        --iterations)
            [ "$#" -ge 2 ] || sdb_usage_error "--iterations needs a value"
            ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            [ "$#" -ge 2 ] || sdb_usage_error "--duration needs a value"
            DURATION="$2"
            shift 2
            ;;
        --fd-growth-max)
            [ "$#" -ge 2 ] || sdb_usage_error "--fd-growth-max needs a value"
            FD_GROWTH_MAX="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage
            sdb_usage_error "unknown option: $1"
            ;;
    esac
done

if ! sdb_is_uint "$BOOT_TO" || [ "$BOOT_TO" -lt 1 ] || [ "$BOOT_TO" -gt 1800 ]; then
    sdb_usage_error "--boot-timeout must be 1 to 1800, got '$BOOT_TO'"
fi
if ! sdb_is_uint "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 500 ]; then
    sdb_usage_error "--iterations must be 1 to 500, got '$ITERATIONS'"
fi
if ! sdb_is_uint "$DURATION" || [ "$DURATION" -lt 0 ] || [ "$DURATION" -gt 3600 ]; then
    sdb_usage_error "--duration must be 0 to 3600, got '$DURATION'"
fi
if ! sdb_is_uint "$FD_GROWTH_MAX" || [ "$FD_GROWTH_MAX" -lt 0 ] || [ "$FD_GROWTH_MAX" -gt 1000 ]; then
    sdb_usage_error "--fd-growth-max must be 0 to 1000, got '$FD_GROWTH_MAX'"
fi

on_signal() {
    test_result_record FAIL "interrupted"
    test_result_finish
}
trap on_signal HUP INT TERM

log_info "Starting $TESTNAME (boot-timeout=${BOOT_TO}s iterations=$ITERATIONS duration=$DURATION fd-growth-max=$FD_GROWTH_MAX)"
ensure_reasonable_clock || log_warn "System clock is not plausible; --duration uses the monotonic clock"
wait_for_time_sync || log_info "System clock not synchronized; --duration uses the monotonic clock"
sdb_begin "$BOOT_TO" "$EVID"

# PID 1 always holds descriptors: an unreadable /proc/1/fd is reported as
# "unreadable", never counted as 0 descriptors.
pid1_fds() {
    proc_fd_count 1 || echo unreadable
}

PID1_START=$(awk '{ print $22 }' /proc/1/stat 2>/dev/null)
FD0=$(pid1_fds)
log_info "PID 1 start-time=$PID1_START open fds=$FD0"
# Kernel log window of the run: fault blocks raised by systemd processes or
# attributed to cgroup core code (kernel/cgroup/ or a cgroup_/css_ frame)
# are counted; memcg, obj_cgroup and cgroup BPF frames belong to the caller
# and are not, and other owners' blocks are printed.
KSCAN_MOD='kernel/cgroup/|(^|[^a-z_])(cgroup|css)_[a-z0-9_]+\+0x'
KSCAN_TASK='systemd|systemctl|systemd-analyze|\(sd-[a-z-]+\)'
KMARK=$(kernel_log_mark) || KMARK=""
log_info "Kernel log window mark: ${KMARK:-none (dmesg unavailable)}"
i=0
elapsed=0
extra=0
extra_start=""
fail_iter=0
FDB=""
loop_start=$(get_monotonic_seconds)
while :; do
    i=$((i + 1))
    tag="it$i"
    if ! sdb_take "$EVID" "$tag"; then
        fail_iter=$i
        test_result_record FAIL "iteration $i: no unit timestamps from systemctl"
        break
    fi
    sum=$(grep '^SUMMARY' "$SDB_ORDER_REPORT" | head -n 1)
    sdb_run "$EVID/state-$tag.txt" systemctl is-system-running
    state=$(head -n 1 "$EVID/state-$tag.txt")
    fds=$(pid1_fds)
    # descriptor baseline after warm-up iteration 1: socket-activated units
    # and the first snapshot legitimately open descriptors once
    if [ "$i" -eq 1 ]; then
        FDB=$fds
    fi
    echo "[iter $i] order_rc=$SDB_ORDER_RC target_rc=$SDB_TARGET_RC state=$state pid1_fds=$fds $sum"
    if [ "$SDB_ORDER_RC" -ne 0 ] || [ "$SDB_TARGET_RC" -ne 0 ]; then
        fail_iter=$i
        grep -h -E '^VIOLATION' "$SDB_ORDER_REPORT" "$SDB_TARGET_REPORT" | head -n 10
        test_result_record FAIL "iteration $i: ordering check failed (order rc=$SDB_ORDER_RC, target rc=$SDB_TARGET_RC): $sum"
        break
    fi
    case "$state" in
        running|degraded) ;;
        *)
            fail_iter=$i
            test_result_record FAIL "iteration $i: is-system-running='$state' after boot"
            break
            ;;
    esac
    if [ "$i" -gt 1 ]; then
        # a unit whose InactiveExit and NRestarts are unchanged was not
        # restarted, so its ActiveEnter must not move; an automatic restart
        # keeps InactiveExit (auto-restart is already activating) and only
        # raises NRestarts; a unit still activating in the first snapshot
        # (ActiveEnter 0) only finished starting later and is not compared
        awk -F '\t' 'FNR == NR { iex[$1] = $5; aem[$1] = $6; nr[$1] = $10 + 0; next }
            ($1 in iex) && aem[$1] > 0 && iex[$1] == $5 && nr[$1] == $10 + 0 && aem[$1] != $6 { printf "MOVED %s ActiveEnter %s -> %s (InactiveExit %s, NRestarts %d unchanged)\n", $1, aem[$1], $6, $5, $10 + 0 }' \
            "$EVID/units-it1.tsv" "$SDB_TABLE" >"$EVID/moved-$tag.txt"
        if [ -s "$EVID/moved-$tag.txt" ]; then
            fail_iter=$i
            head -n 10 "$EVID/moved-$tag.txt"
            test_result_record FAIL "iteration $i: boot timestamp changed without a restart: $(head -n 1 "$EVID/moved-$tag.txt")"
            break
        fi
    fi
    [ "$i" -ge "$ITERATIONS" ] || continue
    # --duration: extra seconds of iterating after the ITERATIONS rounds
    now=$(get_monotonic_seconds)
    [ -n "$extra_start" ] || extra_start=$now
    elapsed=$((now - loop_start))
    extra=$((now - extra_start))
    [ "$extra" -lt "$DURATION" ] || break
    sleep 1
done

if [ -n "$KMARK" ] && kernel_log_since "$KMARK" "$EVID/kernel-window.log"; then
    kernel_log_window_report "$EVID/kernel-window.log" "$KSCAN_MOD" "$EVID/kernel-scan" KERNEL "$KSCAN_TASK"
    kscan_rc=$?
else
    sdb_run "$EVID/dmesg-probe.txt" dmesg
    kprobe_rc=$?
    kprobe_msg=$(head -n 1 "$EVID/dmesg-probe.txt" 2>/dev/null)
    echo "[KERNEL-SCAN] kernel log window unavailable: mark='${KMARK}' dmesg=$(command -v dmesg || echo missing) exit=$kprobe_rc first line: ${kprobe_msg:-none}"
    kscan_rc=2
fi
case "$kscan_rc" in
    0) test_result_record FAIL "$KERNEL_SCAN_COUNTED kernel fault line(s) of systemd or cgroup code during the run, first: $KERNEL_SCAN_FIRST" ;;
    1) test_result_record PASS "no kernel fault block of systemd or cgroup code during the run" ;;
    *) test_result_record SKIP "kernel log scan not possible, an environment limit and not a systemd defect (dmesg exit=${kprobe_rc:-?}: ${kprobe_msg:-no output}, mark='${KMARK}', scan rc=$kscan_rc); ordering results above still decide" ;;
esac

PID1_END=$(awk '{ print $22 }' /proc/1/stat 2>/dev/null)
FD1=$(pid1_fds)
echo "[health] iterations=$i elapsed=${elapsed}s extra=${extra}s fail_iter=$fail_iter PID1 start-time $PID1_START -> $PID1_END, fds start $FD0, after iteration 1 ${FDB:-$FD0}, end $FD1 (max growth $FD_GROWTH_MAX from the iteration-1 baseline)"
if [ "$fail_iter" -eq 0 ]; then
    test_result_record PASS "$i iteration(s) each honoured After= and target ordering with unchanged boot timestamps"
fi
if [ "$PID1_START" != "$PID1_END" ]; then
    test_result_record FAIL "PID 1 was replaced during the run (start-time $PID1_START -> $PID1_END)"
elif ! is_unsigned_number "${FDB:-$FD0}" || ! is_unsigned_number "$FD1" || [ "${FDB:-$FD0}" -eq 0 ] || [ "$FD1" -eq 0 ]; then
    test_result_record FAIL "cannot list /proc/1/fd (descriptors read: after iteration 1 '${FDB:-$FD0}', end '$FD1'), PID 1 descriptor growth not measured"
elif [ "$((FD1 - ${FDB:-$FD0}))" -gt "$FD_GROWTH_MAX" ]; then
    test_result_record FAIL "PID 1 open descriptors grew from ${FDB:-$FD0} (after iteration 1) to $FD1 over $i iteration(s), limit $FD_GROWTH_MAX: $(proc_fd_top_targets 1 5)"
else
    test_result_record PASS "PID 1 unchanged, descriptors ${FDB:-$FD0} (after iteration 1) -> $FD1 (limit +$FD_GROWTH_MAX)"
fi

test_result_finish
