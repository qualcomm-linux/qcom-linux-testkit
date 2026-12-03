#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for validating one suspend/resume cycle. Users: Pre_Suspend_Check
# and Resume_Check. Requires functestlib.sh and lib_system.sh.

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
