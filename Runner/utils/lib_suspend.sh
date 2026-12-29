#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for validating suspend/resume cycles. Users: Pre_Suspend_Check,
# Resume_Check and Watchdog_Suspend_Resume_Concurrency. Requires
# functestlib.sh and lib_system.sh.

# suspend_mode_is_valid MODE
# Returns 0 for a suspend-to-RAM variant the tests know: default, s2idle,
# shallow or deep.
suspend_mode_is_valid() {
    case "$1" in
        default|s2idle|shallow|deep)
            return 0
            ;;
    esac
    return 1
}

# suspend_state_mode_conflict STATE MODE
# Returns 0, and prints the reason, when a write of STATE to /sys/power/state
# cannot produce a cycle in MODE. "mem" uses whatever /sys/power/mem_sleep
# selects, so it matches every MODE; "freeze" is always s2idle and "standby"
# always shallow; "disk" is hibernation, not suspend to RAM.
suspend_state_mode_conflict() {
    ssmc_state="$1"
    ssmc_mode="$2"

    [ -n "$ssmc_state" ] && [ -n "$ssmc_mode" ] || return 1
    [ "$ssmc_mode" = "default" ] && [ "$ssmc_state" != "disk" ] && return 1

    case "$ssmc_state" in
        mem)
            return 1
            ;;
        freeze)
            [ "$ssmc_mode" = "s2idle" ] && return 1
            ;;
        standby)
            [ "$ssmc_mode" = "shallow" ] && return 1
            ;;
    esac
    printf '%s\n' "sleep state $ssmc_state cannot run a $ssmc_mode suspend"
    return 0
}

# suspend_uint VALUE
# Prints VALUE as a decimal number without leading zeros, so that shell
# arithmetic does not read it as octal. Returns 1, printing nothing, when
# VALUE is not a non-negative integer.
suspend_uint() {
    system_is_uint "$1" || return 1
    su_value=$(printf '%s\n' "$1" | sed 's/^0*//')
    printf '%s\n' "${su_value:-0}"
}

# suspend_state_get FILE KEY
# Prints the value of the first KEY=VALUE line in FILE, the state file that
# Pre_Suspend_Check writes. The file is parsed rather than sourced: it may be
# left over from an earlier run and must not be able to run code. KEY is
# matched literally. Prints nothing, and returns 0, when KEY is absent or
# empty; returns 1 when FILE cannot be read.
suspend_state_get() {
    [ -r "$1" ] || return 1
    awk -v key="$2" '
        index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }
    ' "$1"
}

# suspend_read_counter NAME
# Prints the counter NAME (e.g. success, fail, failed_resume) as a decimal
# number, from /sys/power/suspend_stats/NAME (v5.4 and later), else from the
# "NAME: <n>" line of /sys/kernel/debug/suspend_stats (older kernels, with
# debugfs mounted). The counters are cumulative for the boot. Returns 1,
# printing nothing, when the counter is missing, unreadable or not a
# non-negative integer, so that callers can tell an unavailable counter from
# zero. The number check (suspend_uint) needs lib_system.sh: when the caller
# has not sourced it, it is sourced from $TOOLS, and without it the reason
# is printed to stderr instead of the counter silently reading as missing.
suspend_read_counter() {
    src_raw=$(cat "/sys/power/suspend_stats/$1" 2>/dev/null) ||
        src_raw=$(sed -n "s/^$1: *//p" /sys/kernel/debug/suspend_stats 2>/dev/null | head -n 1)
    [ -n "$src_raw" ] || return 1
    if ! command -v system_is_uint >/dev/null 2>&1; then
        if [ -n "${TOOLS:-}" ] && [ -r "$TOOLS/lib_system.sh" ]; then
            # shellcheck disable=SC1091
            . "$TOOLS/lib_system.sh"
        fi
        if ! command -v system_is_uint >/dev/null 2>&1; then
            printf 'suspend_read_counter: %s reads "%s", but lib_system.sh (system_is_uint) is not sourced and %s is not readable, so it cannot be checked\n' "$1" "$src_raw" "${TOOLS:-\$TOOLS}/lib_system.sh" >&2
            return 1
        fi
    fi
    suspend_uint "$src_raw"
}

# suspend_wakeup_evidence_log LABEL
# Logs, prefixed with LABEL, what ended the last system suspend, for a cycle
# that resumed early or not at all: /sys/power/pm_wakeup_irq with its
# /proc/interrupts action, every suspend_stats counter (suspend_read_counter;
# a counter that cannot be read is logged as unavailable, never as 0), the
# last failed device, errno and step, the PM test level and the last PM,
# wakeup and suspend kernel log lines (without LAVA protocol lines, which
# the lava-signal kmsg transport writes there). Always returns 0.
suspend_wakeup_evidence_log() {
    swel_irq=$(head -n 1 /sys/power/pm_wakeup_irq 2>/dev/null) || swel_irq=""
    swel_action=""
    if [ -n "$swel_irq" ] && system_is_uint "$swel_irq"; then
        swel_action=$(awk -v irq="$swel_irq:" '$1 == irq { print $NF; exit }' /proc/interrupts 2>/dev/null)
    fi
    swel_counters=""
    for swel_name in success fail failed_freeze failed_prepare failed_suspend failed_suspend_late \
        failed_suspend_noirq failed_resume failed_resume_early failed_resume_noirq; do
        swel_value=$(suspend_read_counter "$swel_name" 2>/dev/null) || swel_value=unavailable
        swel_counters="$swel_counters $swel_name=$swel_value"
    done
    swel_last=""
    for swel_name in last_failed_dev last_failed_errno last_failed_step; do
        swel_value=$(head -n 1 "/sys/power/suspend_stats/$swel_name" 2>/dev/null) || swel_value=unavailable
        swel_last="$swel_last $swel_name=${swel_value:-none}"
    done
    swel_pm_test=$(suspend_pm_test_active)
    case "$?" in
        0) ;;
        1) swel_pm_test=none ;;
        *) swel_pm_test=unreadable ;;
    esac
    log_info "$1: pm_wakeup_irq=${swel_irq:-none}${swel_action:+ ($swel_action)} pm_test=$swel_pm_test"
    log_info "$1: suspend_stats:$swel_counters"
    log_info "$1: suspend_stats:$swel_last"
    log_info "$1: kernel log: $(dmesg 2>/dev/null | grep -i -E 'PM: |wakeup|suspend|resume' | grep -v -F '<LAVA_' | tail -n 8 | tr '\n' '|')"
    return 0
}

# suspend_regex_is_valid REGEX
# Returns 0 when grep -E accepts REGEX.
suspend_regex_is_valid() {
    printf '\n' | grep -qE -- "$1" 2>/dev/null
    [ "$?" -le 1 ]
}

# suspend_log_boundary SNAPSHOT
# Prints the printk timestamp of the newest record in SNAPSHOT, e.g.
# "40.126218". Records stamped later were logged after the snapshot was
# taken. Returns 1, printing nothing, when SNAPSHOT has no timestamps
# (CONFIG_PRINTK_TIME disabled, or a journal capture).
suspend_log_boundary() {
    slb_ts=$(sed -n 's/^\[ *\([0-9][0-9]*\.[0-9][0-9]*\)\].*/\1/p' "$1" 2>/dev/null | tail -n 1)
    [ -n "$slb_ts" ] || return 1
    printf '%s\n' "$slb_ts"
}

# suspend_log_slice SNAPSHOT BOUNDARY OUTPUT
# Writes the records of SNAPSHOT logged after BOUNDARY (a timestamp from
# suspend_log_boundary) to OUTPUT. Lines without a timestamp belong to the
# record above them. Returns:
#   0 - OUTPUT holds every record logged after BOUNDARY
#   2 - the oldest retained record is newer than BOUNDARY: the ring buffer
#       dropped records after the boundary, so OUTPUT may be incomplete
#   3 - SNAPSHOT has no timestamps; OUTPUT is empty
suspend_log_slice() {
    sls_snapshot="$1"
    sls_boundary="$2"
    sls_output="$3"

    : >"$sls_output"
    awk -v boundary="$sls_boundary" -v out="$sls_output" '
        match($0, /^\[ *[0-9]+\.[0-9]+\]/) {
            ts = substr($0, 2, RLENGTH - 2) + 0
            if (!seen) { first = ts; seen = 1 }
            after = (ts > boundary + 0)
        }
        seen && after { print > out }
        END {
            if (!seen) exit 3
            if (first > boundary + 0) exit 2
            exit 0
        }
    ' "$sls_snapshot"
}

# suspend_entry_mode LOG
# Prints the variant named by the last "PM: suspend entry (<mode>)" record in
# LOG: s2idle, shallow or deep. Returns 1 when LOG has no such record, e.g.
# on kernels older than v4.15, which do not log it.
suspend_entry_mode() {
    sem_mode=$(sed -n 's/.*PM: suspend entry (\([a-z0-9]*\)).*/\1/p' "$1" 2>/dev/null | tail -n 1)
    [ -n "$sem_mode" ] || return 1
    printf '%s\n' "$sem_mode"
}

# suspend_selected_mem_sleep
# Prints the variant /sys/power/mem_sleep selects, shown there in brackets,
# e.g. "deep" for "s2idle [deep]". Returns 1 when it cannot be read.
suspend_selected_mem_sleep() {
    ssms_mode=$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' /sys/power/mem_sleep 2>/dev/null)
    [ -n "$ssms_mode" ] || return 1
    printf '%s\n' "$ssms_mode"
}

# suspend_mem_sleep_offers MODE
# Returns 0 when /sys/power/mem_sleep lists MODE, selected or not.
suspend_mem_sleep_offers() {
    tr -d '[]' </sys/power/mem_sleep 2>/dev/null | grep -qw -- "$1"
}

# suspend_ram_states_offered
# Prints the sleep states /sys/power/state offers, e.g. "freeze mem disk".
# The kernel creates the file with CONFIG_PM even when it offers no state,
# so its presence proves nothing. Returns:
#   0 - at least one suspend-to-RAM state (freeze, standby or mem) is offered
#   1 - /sys/power/state is missing or unreadable; prints nothing
#   2 - none is offered, e.g. an empty file or only "disk"
suspend_ram_states_offered() {
    [ -r /sys/power/state ] || return 1
    srso_states=$(cat /sys/power/state 2>/dev/null) || return 1
    printf '%s\n' "$srso_states"
    printf '%s\n' "$srso_states" | grep -qwE 'freeze|standby|mem' || return 2
}

# suspend_pm_test_active
# Returns 0, and prints the level, when /sys/power/pm_test selects a PM test
# level other than "none", e.g. "freezer". At those levels a write to
# /sys/power/state stops short of suspending, waits a few seconds and then
# backs out, yet the kernel logs the entry and exit markers and counts the
# cycle as a success, so it would pass as a real suspend/resume. Returns 1
# when no test level is selected, including kernels without CONFIG_PM_DEBUG,
# which have no pm_test file. Returns 2, printing nothing, when the file
# exists but its selection cannot be read.
suspend_pm_test_active() {
    [ -e /sys/power/pm_test ] || return 1
    spta_level=$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' /sys/power/pm_test 2>/dev/null)
    [ -n "$spta_level" ] || return 2
    [ "$spta_level" = "none" ] && return 1
    printf '%s\n' "$spta_level"
}

# suspend_pm_test_logged LOG
# Returns 0 when LOG holds the message the kernel prints while a PM test
# level holds a cycle back ("suspend debug: Waiting for N second(s)."), so
# a debug transition is caught even if pm_test was reset afterwards.
suspend_pm_test_logged() {
    grep -q 'suspend debug: Waiting for' "$1" 2>/dev/null
}

# suspend_drop_lava_lines FILE
# Removes the LAVA test shell protocol lines ("<LAVA_SIGNAL_...>",
# "<LAVA_TEST_RUNNER ...>") from FILE. With the "lava-signal: kmsg"
# transport they are written to the kernel log, and a captured record that
# is printed again would be parsed by LAVA a second time. They are not
# kernel messages, so nothing is lost. Returns 1 when FILE cannot be
# rewritten.
suspend_drop_lava_lines() {
    grep -vF '<LAVA_' "$1" >"$1.tmp"
    [ "$?" -le 1 ] && mv "$1.tmp" "$1" && return 0
    rm -f "$1.tmp"
    return 1
}

# suspend_inhibit_power_key SECONDS WHO [ERRLOG]
# Takes a systemd-logind inhibitor lock on the power key for SECONDS, so that
# a power button press used to wake the machine is not also handled by
# logind, which powers off by default. The lock is held by a detached
# process, so it outlives the calling test. WHO names the holder in
# "systemd-inhibit --list" and must not contain spaces. Prints the PID of the
# process holding the lock, and nothing else. The error output of
# systemd-inhibit goes to ERRLOG, which is truncated first, so that the
# caller can report why a lock was not taken. Returns:
#   1 - systemd-inhibit is not installed
#   2 - the lock did not show up in "systemd-inhibit --list"
suspend_inhibit_power_key() {
    sipk_seconds="$1"
    sipk_who="$2"
    sipk_errlog="${3:-/dev/null}"

    : >"$sipk_errlog" 2>/dev/null || sipk_errlog=/dev/null
    command -v systemd-inhibit >/dev/null 2>&1 || return 1

    # A new session keeps the lock from being torn down with the test shell.
    # Every inherited descriptor is closed: init_env keeps the original
    # stdout in fd 3, and a lock holding it would keep whoever reads the
    # test output waiting until the lock expires.
    sipk_launcher="nohup"
    command -v setsid >/dev/null 2>&1 && sipk_launcher=setsid
    "$sipk_launcher" systemd-inhibit --what=handle-power-key --mode=block \
        --who="$sipk_who" --why="power key wakes the machine from suspend" \
        sleep "$sipk_seconds" </dev/null >/dev/null 2>>"$sipk_errlog" \
        3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &

    # setsid may fork, so take the PID from logind rather than from $!.
    sipk_tries=5
    while [ "$sipk_tries" -gt 0 ]; do
        if sipk_pid=$(suspend_power_key_inhibitor_pid "$sipk_who" 2>>"$sipk_errlog"); then
            printf '%s\n' "$sipk_pid"
            return 0
        fi
        sipk_tries=$((sipk_tries - 1))
        sleep 1
    done
    return 2
}

# suspend_power_key_inhibitor_pid WHO
# Prints the PID of the process holding a blocking power key inhibitor lock
# taken by WHO. Returns 1 when there is none. Errors of systemd-inhibit go to
# stderr.
suspend_power_key_inhibitor_pid() {
    spkip_pid=$(systemd-inhibit --list --no-pager --no-legend |
        awk -v who="$1" '$1 == who && $6 == "handle-power-key" && $NF == "block" { print $4; exit }')
    [ -n "$spkip_pid" ] || return 1
    printf '%s\n' "$spkip_pid"
}

# suspend_release_power_key PID WHO
# Releases the lock taken by suspend_inhibit_power_key with the same WHO.
# Does nothing unless logind still lists PID as the holder of WHO's power key
# lock, so a recorded PID that was since reused, even by another
# systemd-inhibit, cannot hit an unrelated process. The caller must also
# make sure PID was recorded in the current boot.
suspend_release_power_key() {
    system_is_uint "$1" || return 1
    [ -n "$2" ] || return 1
    [ "$(cat "/proc/$1/comm" 2>/dev/null)" = "systemd-inhibit" ] || return 1
    [ "$(suspend_power_key_inhibitor_pid "$2" 2>/dev/null)" = "$1" ] || return 1
    kill "$1" 2>/dev/null
}
