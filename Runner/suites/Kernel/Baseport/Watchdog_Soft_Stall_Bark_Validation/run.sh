#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stall userspace with a SCHED_FIFO busy loop on every online CPU while a
# userspace feeder keeps an armed watchdog: the stall outlasts
# timeout - pretimeout, so the bark is logged (noop governor), and ends by a
# monotonic deadline well before the bite, after which the feeder resumes
# and no reset happens. Destructive: a stall past the bite resets the board.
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

TESTNAME="Watchdog_Soft_Stall_Bark_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

# stall_cleanup
# Cleanup and EXIT trap: magic close, governor and systemd hand-back
# (watchdog_session_cleanup), then the SCHED_FIFO loops are stopped and
# sched_rt_runtime_us is restored (cpu_rt_stall_stop, safe to call twice),
# then the fair server runtimes (sched_fair_server_restore, also safe twice).
stall_cleanup() {
    sc_rc=0
    sc_saved=${CPU_RT_STALL_SAVED:-}
    if ! cpu_rt_stall_stop; then
        test_result_record FAIL "SAFETY: /proc/sys/kernel/sched_rt_runtime_us was not restored to $sc_saved; run 'echo $sc_saved > /proc/sys/kernel/sched_rt_runtime_us'"
        sc_rc=1
    fi
    sc_fair=${SCHED_FAIR_SERVER_SAVED:-}
    if ! sched_fair_server_restore; then
        test_result_record FAIL "SAFETY: the fair server runtimes (cpu:ns) $sc_fair were not restored under debugfs sched/fair_server/cpuN/runtime"
        sc_rc=1
    fi
    watchdog_session_cleanup || sc_rc=1
    return "$sc_rc"
}
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=stall_cleanup
trap 'stall_cleanup' EXIT
trap 'stall_cleanup; test_result_finish FAIL "Watchdog soft stall test interrupted, magic close sent, governor and RT runtime restored"' HUP INT TERM PIPE

TIMEOUT=20
PRETIMEOUT=10
PRIORITY=50
FEED_MS=1000
RELEASE_SYSTEMD=1

# usage
# Print supported options.
usage() {
    cat <<EOF2
Usage: $0 [--timeout S] [--pretimeout S] [--priority P] [--feed-ms MS] [--release-systemd 0|1] [--help]

  --timeout          Watchdog timeout, 12 to 120, capped to max_timeout (default $TIMEOUT).
  --pretimeout       Pretimeout, 6 to 60, capped to timeout/2 (default $PRETIMEOUT).
  --priority         SCHED_FIFO priority of the busy loops, 1 to 98 (default $PRIORITY).
  --feed-ms          Keepalive period of the userspace feeder, 200 to 2000 (default $FEED_MS).
  --release-systemd  1 hands a watchdog that PID 1 systemd holds for
                     RuntimeWatchdogSec over to the test and restores it
                     afterwards (default $RELEASE_SYSTEMD).

Destructive: run on a board reserved for it, in a fresh boot. Selects the noop
pretimeout governor, arms the watchdog with a feeder thread in
Runner/utils/watchdog_ioctl_client.py, switches the fair deadline server
off through debugfs (sched_fair_server_disable), then cpu_rt_stall_start sets
sched_rt_runtime_us to -1 and runs one SCHED_FIFO busy loop per online CPU
for timeout - pretimeout plus a third of the pretimeout (2 to 4 s). Each loop
ends by itself on a /proc/uptime deadline, at least feed period + 2 s before
the bite. PASS needs: the loops ran to their deadline, the feeder was starved for longer
than timeout - pretimeout, one bark was logged about timeout - pretimeout after
its last keepalive, the feeder resumed and the timeleft recovered, and the
board did not reset. sched_rt_runtime_us, timeout, pretimeout and governor are
restored, and so are the fair server runtimes. Needs root, python3, chrt,
taskset and debugfs.
EOF2
}

# parse_args <arguments...>
# Reject unsupported arguments with a published FAIL result.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --timeout|--pretimeout|--priority|--feed-ms|--release-systemd)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
                case "$1" in
                    --timeout) TIMEOUT="$2" ;;
                    --pretimeout) PRETIMEOUT="$2" ;;
                    --priority) PRIORITY="$2" ;;
                    --feed-ms) FEED_MS="$2" ;;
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
is_decimal_in_range "$TIMEOUT" 12 120 || test_result_finish FAIL "--timeout '$TIMEOUT' must be an integer from 12 to 120"
is_decimal_in_range "$PRETIMEOUT" 6 60 || test_result_finish FAIL "--pretimeout '$PRETIMEOUT' must be an integer from 6 to 60"
is_decimal_in_range "$PRIORITY" 1 98 || test_result_finish FAIL "--priority '$PRIORITY' must be an integer from 1 to 98"
is_decimal_in_range "$FEED_MS" 200 2000 || test_result_finish FAIL "--feed-ms '$FEED_MS' must be an integer from 200 to 2000"
case "$RELEASE_SYSTEMD" in
    0|1) ;;
    *) test_result_finish FAIL "--release-systemd '$RELEASE_SYSTEMD' must be 0 or 1" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat mkdir mkfifo awk sed grep dmesg python3 chrt taskset; then
    test_result_finish SKIP "Image utilities cat/mkdir/mkfifo/awk/sed/grep/dmesg/python3/chrt/taskset are unavailable; python3 and util-linux (chrt, taskset) ship in qcom-multimedia-image through packagegroup-qcom-test-pkgs"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ensure_reasonable_clock || log_warn "The wall clock is not set; all durations here are monotonic"
wait_for_time_sync 20 || log_info "Clock not synchronized within 20 s; durations here are monotonic"

dirs=$(watchdog_sysfs_dirs)
[ -n "$dirs" ] || watchdog_finish_unregistered "$OUT_DIR"
uid=$(id -u 2>/dev/null || printf 'unknown')
[ "$uid" = 0 ] || test_result_finish SKIP "SCHED_FIFO loops, sched_rt_runtime_us and /dev/watchdogN need root (uid=$uid)"
cpus=$(get_online_cpus | tr '\n' ',')
cpus=${cpus%,}
boot_id=$(kernel_attribute_value /proc/sys/kernel/random/boot_id 2>/dev/null) || boot_id=unknown
log_info "Selection: watchdogs=$(printf '%s\n' "$dirs" | wc -l) timeout=$TIMEOUT pretimeout=$PRETIMEOUT priority=$PRIORITY feed=${FEED_MS}ms online_cpus=$cpus release_systemd=$RELEASE_SYSTEMD boot_id=$boot_id kernel=$(uname -r)"
log_info "Lockup detectors: watchdog_thresh=$(cat /proc/sys/kernel/watchdog_thresh 2>/dev/null || printf 'n/a') rcu_cpu_stall_timeout=$(cat /sys/module/rcupdate/parameters/rcu_cpu_stall_timeout 2>/dev/null || printf 'n/a') sched_rt_period_us=$(cat /proc/sys/kernel/sched_rt_period_us 2>/dev/null || printf 'n/a')"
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
    T=$WATCHDOG_BARK_TIMEOUT
    P=$WATCHDOG_BARK_PRETIMEOUT
    bark_s=$((T - P))
    # The loops end within one second before their deadline (whole seconds
    # of /proc/uptime), so 2 s past the bark point make the stall outlast it.
    # The bite comes T s after the last keepalive, at most one feed period
    # before the stall starts; keep 2 s more between the stall end and it.
    extra=$((P / 3))
    [ "$extra" -le 4 ] || extra=4
    [ "$extra" -ge 2 ] || extra=2
    stall=$((bark_s + extra))
    feed_s=$(((FEED_MS + 999) / 1000))
    if [ $((stall + feed_s + 2)) -gt "$T" ]; then
        test_result_record SKIP "$name: max_timeout=$(kernel_attribute_value "$d/max_timeout" 2>/dev/null) leaves timeout ${T}s and pretimeout ${P}s, too short for a stall of ${stall}s that outlasts the bark by 2 s and ends $((feed_s + 2))s before the bite"
        watchdog_bark_session_close "$d" || true
        watchdog_session_cleanup || true
        continue
    fi
    log_info "$name: stall ${stall}s = bark after ${bark_s}s + ${extra}s; the bite is ${T}s after the last keepalive, at least $((T - stall - feed_s))s after the stall ends"
    exercised=$((exercised + 1))
    bad=0
    watchdog_session_cmd feed "$FEED_MS"
    sleep 3
    watchdog_session_cmd mark
    watchdog_session_cmd feedstat
    pings0=$(watchdog_session_field pings) || pings0=0
    log_info "$name: cpu_rt_stall_start $stall $PRIORITY (sched_rt_runtime_us=$(kernel_attribute_value /proc/sys/kernel/sched_rt_runtime_us 2>/dev/null) before)"
    stall_t0=$(get_monotonic_ms)
    stalled=0
    # The fair deadline server would keep running the feeder (SCHED_OTHER)
    # for 50 ms of every second under the SCHED_FIFO loops; switch it off for
    # the stall only, so the stall is a real one.
    fair_rc=0
    sched_fair_server_disable || fair_rc=$?
    case "$fair_rc" in
        0) log_info "$name: fair server off for the stall (saved cpu:ns $SCHED_FAIR_SERVER_SAVED)" ;;
        2) log_info "$name: $SCHED_FAIR_SERVER_REASON, RT throttling alone decides" ;;
        *)
            if [ "$(kernel_config_state CONFIG_DEBUG_FS 2>/dev/null)" = y ]; then
                test_result_record FAIL "$name: the fair server could not be switched off, so SCHED_FIFO loops cannot starve the feeder: $SCHED_FAIR_SERVER_REASON"
            else
                test_result_record SKIP "$name: the fair server cannot be switched off without debugfs, so SCHED_FIFO loops cannot starve the feeder: $SCHED_FAIR_SERVER_REASON"
            fi
            bad=1
            ;;
    esac
    if [ "$fair_rc" -ne 1 ] && cpu_rt_stall_start "$stall" "$PRIORITY"; then
        log_info "$name: SCHED_FIFO $PRIORITY loops $CPU_RT_STALL_PIDS on CPUs $CPU_RT_STALL_CPUS, sched_rt_runtime_us=-1 (saved $CPU_RT_STALL_SAVED)"
        for stall_pid in $CPU_RT_STALL_PIDS; do
            wait "$stall_pid" 2>/dev/null || true
        done
        stall_ms=$(($(get_monotonic_ms) - stall_t0))
        stalled=1
        stall_saved=$CPU_RT_STALL_SAVED
        fair_saved=${SCHED_FAIR_SERVER_SAVED:-}
        if cpu_rt_stall_stop; then
            log_info "$name: the loops ended after $stall_ms ms, sched_rt_runtime_us restored to $stall_saved"
        else
            test_result_record FAIL "SAFETY: $name: sched_rt_runtime_us was not restored to $stall_saved after the stall"
            bad=1
        fi
        if sched_fair_server_restore; then
            [ -z "$fair_saved" ] || log_info "$name: fair server runtimes restored (cpu:ns $fair_saved); kernel: $(dmesg 2>/dev/null | grep -E 'Fair server (en|dis)abled' | tail -n 2 | tr '\n' '|')"
        else
            test_result_record FAIL "SAFETY: $name: the fair server runtimes (cpu:ns) $fair_saved were not restored"
            bad=1
        fi
        if [ "$stall_ms" -lt $(((stall - 1) * 1000)) ]; then
            test_result_record FAIL "$name: the SCHED_FIFO loops on CPUs $cpus ended after $stall_ms ms, before their ${stall}s deadline"
            bad=1
        fi
    elif [ "$fair_rc" -ne 1 ]; then
        test_result_record FAIL "$name: the soft stall could not start: $CPU_RT_STALL_REASON"
        cpu_rt_stall_stop || true
        sched_fair_server_restore || test_result_record FAIL "SAFETY: $name: the fair server runtimes were not restored"
        bad=1
    fi
    # Without a stall there is nothing to judge; the start failure is the FAIL.
    if [ "$stalled" -eq 1 ]; then
        # Let the feeder run again before judging it.
        sleep 2
        watchdog_session_cmd feedstat
        gap=$(watchdog_session_field max_gap_ms) || gap=""
        gap_start=$(watchdog_session_field gap_start_raw_ms) || gap_start=""
        since=$(watchdog_session_field since_last_ms) || since=""
        pings1=$(watchdog_session_field pings) || pings1=0
        watchdog_session_cmd barkcount
        barks=$(watchdog_session_field barks) || barks=""
        bark_raw=$(watchdog_session_field raw_ms) || bark_raw=none
        watchdog_session_cmd get timeleft
        tl=$(watchdog_session_field timeleft) || tl=""
        watchdog_bark_dmesg 3
        if ! is_unsigned_number "$gap" || [ "$gap" -le $((bark_s * 1000)) ]; then
            test_result_record FAIL "$name: the feeder was not starved past the bark point: longest gap ${gap} ms, timeout - pretimeout = $((bark_s * 1000)) ms (SCHED_FIFO loops on CPUs $cpus for ${stall}s, sched_rt_runtime_us=-1)"
            bad=1
        fi
        lat=""
        first_bark=${bark_raw%%,*}
        if [ "$barks" != 1 ]; then
            test_result_record FAIL "$name: $barks pretimeout events logged during the soft stall, expected exactly 1 (feeder gap ${gap} ms, bark expected ${bark_s}s after the last keepalive)"
            bad=1
        elif is_unsigned_number "$gap_start" && is_unsigned_number "$first_bark"; then
            lat=$((first_bark - gap_start))
            dev=$((lat - bark_s * 1000))
            if [ "${dev#-}" -gt 1000 ]; then
                test_result_record FAIL "$name: the bark came $lat ms after the last keepalive before the stall, expected $((bark_s * 1000)) ms (+-1000)"
                bad=1
            else
                log_info "$name: bark $lat ms after the last keepalive before the stall (expected $((bark_s * 1000)) ms)"
            fi
        fi
        if [ "$pings1" -le "$pings0" ] || ! is_unsigned_number "$since" || [ "$since" -gt $((FEED_MS * 2 + 500)) ]; then
            test_result_record FAIL "$name: the feeder did not resume after the stall: pings $pings0 -> $pings1, last keepalive ${since} ms ago (period ${FEED_MS} ms)"
            bad=1
        fi
        if ! is_unsigned_number "$tl" || [ "$tl" -lt $((T - 3)) ] || [ "$tl" -gt "$T" ]; then
            test_result_record FAIL "$name: timeleft=$tl after the feeder resumed, expected $((T - 3))..$T"
            bad=1
        fi
        [ "$bad" -eq 1 ] ||
            test_result_record PASS "$name: SCHED_FIFO loops on CPUs $cpus starved the feeder for $gap ms (> ${bark_s}s), one bark was logged ${lat:-?} ms after the last keepalive with the noop governor, the loops ended after ${stall_ms:-?} ms by their deadline, before the bite, the feeder resumed (pings $pings0 -> $pings1) and timeleft=$tl"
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
# RCU, soft lockup and hung task reports during the stall are the stall's
# own effect (every CPU busy for timeout - pretimeout + up to 4 s, below the
# 20 s soft lockup and 21 s RCU stall defaults); they are printed, not judged.
log_info "Lockup and stall reports in the kernel log: $(dmesg 2>/dev/null | grep -E 'rcu.*stall|soft lockup|hard LOCKUP|blocked for more than|RT throttling' | tail -n 5 | tr '\n' ' ')"
kernel_log_record_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$WATCHDOG_KERNEL_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "the soft stall test" \
    'watchdog did not stop|Failed to stop watchdog' || true
if [ "$exercised" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No watchdog could be armed for the soft stall: ${TEST_RESULT_FIRST_SKIP:-see the log}"
fi
test_result_finish
