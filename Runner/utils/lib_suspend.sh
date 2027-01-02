#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for validating one suspend/resume cycle. Users: Pre_Suspend_Check,
# Resume_Check, DCVS_Suspend_Resume_Restore_Validation and
# BWMON_Suspend_Resume_Validation. Requires functestlib.sh and lib_system.sh.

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

# suspend_fail_counters
# Prints "<name>=<value>" for every counter of the suspend statistics that
# counts a failure (fail and failed_*), space separated in name order, so
# two readings around a cycle compare as strings; read with
# suspend_read_counter from /sys/power/suspend_stats, else
# /sys/kernel/debug/suspend_stats. Unreadable counters read "?". Returns 1
# when neither source lists a counter.
suspend_fail_counters() {
    sfc_names=""
    if [ -d /sys/power/suspend_stats ]; then
        for sfc_file in /sys/power/suspend_stats/fail /sys/power/suspend_stats/failed_*; do
            [ -f "$sfc_file" ] && sfc_names="$sfc_names ${sfc_file##*/}"
        done
    elif [ -r /sys/kernel/debug/suspend_stats ]; then
        sfc_names=$(sed -n -e 's/^\(fail\): .*/\1/p' -e 's/^\(failed_[a-z_]*\): .*/\1/p' /sys/kernel/debug/suspend_stats 2>/dev/null | sort | tr '\n' ' ')
    fi
    [ -n "$(printf '%s' "$sfc_names" | tr -d ' ')" ] || return 1
    sfc_out=""
    for sfc_name in $sfc_names; do
        sfc_value=$(suspend_read_counter "$sfc_name") || sfc_value="?"
        sfc_out="${sfc_out:+$sfc_out }$sfc_name=$sfc_value"
    done
    printf '%s\n' "$sfc_out"
}

# suspend_fail_counters_moved BEFORE AFTER
# Print, space separated, "<name>=<a>-><b>" for each counter of two
# suspend_fail_counters readings that is readable in both and changed.
# A counter unreadable ("?") in either reading is not evidence and is
# skipped. Returns 0 when one moved, 1 when none did.
suspend_fail_counters_moved() {
    sfcm_out=$(printf '%s\n%s\n' "$1" "$2" | awk 'NR == 1 { for (i = 1; i <= NF; i++) { split($i, kv, "="); a[kv[1]] = kv[2] } next }
        { for (i = 1; i <= NF; i++) { split($i, kv, "="); n = kv[1]
            if ((n in a) && a[n] ~ /^[0-9]+$/ && kv[2] ~ /^[0-9]+$/ && a[n] != kv[2]) printf "%s%s=%s->%s", sep, n, a[n], kv[2]; sep = " " } }')
    [ -n "$sfcm_out" ] || return 1
    printf '%s\n' "$sfcm_out"
}

# suspend_log_cycle_evidence LOG
# Judge one suspend cycle from its kernel log (records since a mark taken
# before it), for a kernel whose suspend statistics cannot be read.
# pm_suspend() logs "PM: suspend entry (<mode>)" and "PM: suspend exit"
# around enter_state() whether it succeeded or not, so both lines prove
# only that the cycle ran; a failure is logged by suspend.c ("Some devices
# failed to suspend", "late/noirq suspend of devices failed"), the PM core
# ("failed to suspend ...: error <n>", "<callback>(): <fn> returns <n>")
# and the freezer ("Freezing ... failed|aborted"). Prints "complete" or
# "failed: <first failure line>". Returns 0 complete, 1 failed, 2 when LOG
# has no entry and exit pair (unreadable, empty or rotated).
suspend_log_cycle_evidence() {
    grep -q 'PM: suspend entry (' "$1" 2>/dev/null && grep -q 'PM: suspend exit' "$1" 2>/dev/null || return 2
    slce_bad=$(grep -m 1 -E 'Some devices failed to suspend|(late |noirq )?suspend of devices failed|failed to (suspend|resume|freeze|quiesce|thaw|restore|recover)[a-z ]*: error -?[0-9]+|\(\): [^ ]+ returns -?[0-9]+|Freezing [a-z ]+ (failed|aborted) after' "$1" 2>/dev/null)
    if [ -n "$slce_bad" ]; then
        printf 'failed: %s\n' "$slce_bad"
        return 1
    fi
    printf 'complete\n'
}

# suspend_wakeup_event_counts
# Print "<name> <event_count>" for every wakeup source in /sys/class/wakeup
# (CONFIG_PM_SLEEP), sorted by name, so two readings around a cycle can be
# compared with suspend_wakeup_events_moved. Returns 1 when none is
# readable.
suspend_wakeup_event_counts() {
    swec_out=$(for swec_d in /sys/class/wakeup/wakeup*; do
        [ -r "$swec_d/event_count" ] || continue
        swec_n=$(cat "$swec_d/name" 2>/dev/null) || continue
        swec_c=$(cat "$swec_d/event_count" 2>/dev/null) || continue
        printf '%s %s\n' "$(printf '%s' "$swec_n" | tr ' ' '_')" "$swec_c"
    done | sort)
    [ -n "$swec_out" ] || return 1
    printf '%s\n' "$swec_out"
}

# suspend_wakeup_events_moved BEFORE AFTER
# Print, space separated, "<name>+<n>" for each wakeup source whose
# event_count grew between two suspend_wakeup_event_counts files, the most
# active first and at most eight. Returns 1 when none grew.
suspend_wakeup_events_moved() {
    swem_out=$(awk 'NR == FNR { a[$1] = $2; next } ($1 in a) && $2 ~ /^[0-9]+$/ && a[$1] ~ /^[0-9]+$/ && $2 > a[$1] { print $2 - a[$1], $1 }' "$1" "$2" 2>/dev/null |
        sort -rn | head -n 8 | awk '{ printf "%s%s+%s", sep, $2, $1; sep = " " }')
    [ -n "$swem_out" ] || return 1
    printf '%s\n' "$swem_out"
}

# suspend_failure_detail
# Print what the kernel recorded about the last suspend failure and the
# last wakeup: "last_failed=[dev=<d> errno=<e> step=<s>]" from
# /sys/power/suspend_stats (fields it does not have are left out) and
# "wakeup_irq=<n>(<action>)" from /sys/power/pm_wakeup_irq, which the
# kernel sets when an interrupt aborted or ended the last suspend. Returns
# 1 when neither is readable.
suspend_failure_detail() {
    sfd_out=""
    sfd_lf=""
    for sfd_k in dev errno step; do
        sfd_v=$(head -n 1 "/sys/power/suspend_stats/last_failed_$sfd_k" 2>/dev/null | tr -s ' \t' '__')
        [ -n "$sfd_v" ] && sfd_lf="${sfd_lf:+$sfd_lf }$sfd_k=$sfd_v"
    done
    [ -z "$sfd_lf" ] || sfd_out="last_failed=[$sfd_lf]"
    sfd_irq=$(cat /sys/power/pm_wakeup_irq 2>/dev/null)
    if [ -n "$sfd_irq" ]; then
        sfd_act=$(awk -v irq="$sfd_irq:" '$1 == irq { print $NF; exit }' /proc/interrupts 2>/dev/null)
        sfd_out="${sfd_out:+$sfd_out }wakeup_irq=$sfd_irq${sfd_act:+($sfd_act)}"
    fi
    [ -n "$sfd_out" ] || return 1
    printf '%s\n' "$sfd_out"
}

# suspend_rtc_wake_cycle RTC SECONDS LOG
# Suspends to RAM in the mode /sys/power/mem_sleep selects and wakes after
# SECONDS through the alarm of RTC (a class name such as rtc0): with
# rtcwake when the image has it, else by arming
# /sys/class/rtc/RTC/wakealarm and writing "mem" to /sys/power/state. The
# rtcwake or /sys/power/state call is bounded to SECONDS plus 120 s of awake
# time, so a call that fails to suspend or hangs still ends with a verdict;
# the timer does not run while the system is suspended, so a board that does
# not wake cannot be recovered from userspace. The output goes to LOG.
# Returns 0 when the cycle returned without an error, 1 otherwise, 2 when
# neither path is usable (no rtcwake and no writable wakealarm).
suspend_rtc_wake_cycle() {
    srwc_rtc="$1"
    srwc_s="$2"
    srwc_log="$3"
    if command -v rtcwake >/dev/null 2>&1; then
        log_info "Suspend command (bounded to $((srwc_s + 120)) s awake): rtcwake -d $srwc_rtc -m mem -s $srwc_s"
        printf 'rtcwake -d %s -m mem -s %s\n' "$srwc_rtc" "$srwc_s" >"$srwc_log"
        run_with_bounded_timeout "$((srwc_s + 120))" rtcwake -d "$srwc_rtc" -m mem -s "$srwc_s" >>"$srwc_log" 2>&1
        return
    fi
    srwc_alarm="/sys/class/rtc/$srwc_rtc/wakealarm"
    [ -w "$srwc_alarm" ] || return 2
    log_info "Suspend commands (the last bounded to $((srwc_s + 120)) s awake): echo 0 > $srwc_alarm; echo +$srwc_s > $srwc_alarm; echo mem > /sys/power/state"
    printf 'wakealarm +%s on %s, mem to /sys/power/state\n' "$srwc_s" "$srwc_rtc" >"$srwc_log"
    { printf '0\n' >"$srwc_alarm"; } 2>>"$srwc_log" || return 1
    { printf '+%s\n' "$srwc_s" >"$srwc_alarm"; } 2>>"$srwc_log" || return 1
    # shellcheck disable=SC2016 # The child shell expands its argument.
    run_with_bounded_timeout "$((srwc_s + 120))" sh -c 'printf "mem\n" >/sys/power/state' >>"$srwc_log" 2>&1 || {
        printf '0\n' >"$srwc_alarm" 2>/dev/null
        return 1
    }
}

# suspend_ram_preflight [STATE]
# Checks that a suspend to RAM through /sys/power/state STATE (default mem)
# can run: suspend_ram_states_offered must list STATE, and
# suspend_pm_test_active must not select a PM test level, which would back
# out of every cycle while logging it as a success. Returns 0 when both hold.
# Otherwise prints the reason a suite reports as its SKIP and returns 1.
suspend_ram_preflight() {
    srp_state=${1:-mem}
    srp_states=$(suspend_ram_states_offered 2>/dev/null)
    case " $srp_states " in
        *" $srp_state "*) ;;
        *)
            printf '%s\n' "/sys/power/state offers no $srp_state state ([$srp_states]), the image cannot suspend to RAM"
            return 1
            ;;
    esac
    if srp_level=$(suspend_pm_test_active); then
        printf '%s\n' "/sys/power/pm_test selects '$srp_level', a write to /sys/power/state would back out before suspending"
        return 1
    fi
    return 0
}

# suspend_modes_offered MODES [STATE]
# Print, space separated, the mem_sleep variants a suspend test cycles
# through: for MODES "auto" each of s2idle and deep that /sys/power/mem_sleep
# offers (the selected one, or "default", when it lists neither); otherwise
# MODES itself. Each variant of an explicit MODES must be one
# suspend_mode_is_valid knows, must not conflict with /sys/power/state STATE
# (default mem, suspend_state_mode_conflict) and must be offered by
# /sys/power/mem_sleep. Returns 1, printing the first variant of MODES that
# fails one of these, when one does.
suspend_modes_offered() {
    smo_state=${2:-mem}
    if [ "$1" != auto ]; then
        for smo_m in $1; do
            if ! suspend_mode_is_valid "$smo_m" ||
                suspend_state_mode_conflict "$smo_state" "$smo_m" >/dev/null ||
                ! suspend_mem_sleep_offers "$smo_m"; then
                printf '%s\n' "$smo_m"
                return 1
            fi
        done
        printf '%s\n' "$1"
        return 0
    fi
    smo_out=""
    for smo_m in s2idle deep; do
        if suspend_mem_sleep_offers "$smo_m"; then
            smo_out="${smo_out:+$smo_out }$smo_m"
        fi
    done
    [ -n "$smo_out" ] || smo_out=$(suspend_selected_mem_sleep 2>/dev/null || printf 'default\n')
    printf '%s\n' "$smo_out"
}

# suspend_mem_sleep_save
# Prints the mem_sleep variant selected now (suspend_selected_mem_sleep),
# for suspend_mem_sleep_restore at the end of a run. Prints nothing when
# /sys/power/mem_sleep cannot be read, so nothing is restored later.
# Always returns 0.
suspend_mem_sleep_save() {
    suspend_selected_mem_sleep 2>/dev/null || :
}

# suspend_mem_sleep_select MODE [ERROR-FILE]
# Selects the mem_sleep variant MODE. "default", or a variant already
# selected, writes nothing. Returns 1 when the write fails; ERROR-FILE
# (default /dev/null) then holds the kernel's errno string, such as
# "Invalid argument" (sysfs_attr_write), and is empty otherwise.
suspend_mem_sleep_select() {
    smss_err=${2:-/dev/null}
    if [ "$1" = default ] || [ "$(suspend_selected_mem_sleep 2>/dev/null)" = "$1" ]; then
        [ "$smss_err" = /dev/null ] || : >"$smss_err"
        return 0
    fi
    sysfs_attr_write /sys/power/mem_sleep "$1" "$smss_err"
}

# suspend_mem_sleep_restore SAVED
# Puts back the variant suspend_mem_sleep_save printed. An empty SAVED (the
# selection could not be read at the start) restores nothing. Returns 1 when
# the write is refused (suspend_mem_sleep_select).
suspend_mem_sleep_restore() {
    [ -n "$1" ] || return 0
    suspend_mem_sleep_select "$1"
}

# suspend_rtc_alarm_select DEV
# Print the class name (such as rtc0) of the RTC whose alarm wakes the board
# for suspend_rtc_wake_cycle: DEV (/dev/rtcN), or for DEV "auto" the RTC
# rtc_select_device picks when it has a wakealarm, else the first RTC with a
# wakealarm. Runs rtc_capture_inventory itself when its counters are unset.
# Returns 1 when DEV is not an RTC character device, 2 when the chosen RTC
# has no wakealarm or none has one.
suspend_rtc_alarm_select() {
    [ -n "${RTC_USABLE_COUNT:-}" ] || rtc_capture_inventory /dev/null >/dev/null 2>&1 || :
    sras_name=""
    if [ "$1" != auto ]; then
        rtc_select_device "$1" >/dev/null 2>&1 || return 1
        sras_name=${SELECTED_RTC##*/}
    elif rtc_select_device auto >/dev/null 2>&1 && [ -e "/sys/class/rtc/${SELECTED_RTC##*/}/wakealarm" ]; then
        sras_name=${SELECTED_RTC##*/}
    else
        for sras_r in /sys/class/rtc/rtc*; do
            [ -e "$sras_r/wakealarm" ] || continue
            sras_name=${sras_r##*/}
            break
        done
    fi
    [ -n "$sras_name" ] && [ -e "/sys/class/rtc/$sras_name/wakealarm" ] || return 2
    printf '%s\n' "$sras_name"
}

# suspend_rtc_wake_cycle_checked RTC SECONDS PREFIX
# Run suspend_rtc_wake_cycle (output in PREFIX-suspend.log) and judge the
# cycle from the kernel's own accounting: the success counter must grow by
# one and no readable failure counter (suspend_fail_counters) may move,
# read with suspend_read_counter. An unreadable counter is not evidence:
# without a readable success counter the cycle is judged from its kernel
# log instead (suspend_log_cycle_evidence). The kernel log of the cycle
# goes to PREFIX-kernel.log, and for a cycle that did not complete its PM
# lines and the lines of the devices its PM failure lines name
# (suspend_failed_device_lines) to PREFIX-pm.log. Sets SUSPEND_CYCLE_ENTRY to the variant the
# kernel logged (suspend_entry_mode, "unlogged" without one),
# SUSPEND_CYCLE_MARK to the kernel_log_mark taken before it (for a caller's
# own kernel log judgement), SUSPEND_CYCLE_SECONDS to the time the call
# took and SUSPEND_CYCLE_NOTE to "rc=<n> success <a>-><b> entry=<mode>
# fail_counters=[<before>] -> [<after>] evidence=<suspend_stats|kernel-log|
# none>[ <detail>] wakeup_events=[<name>+<n> ...]", with the kernel's
# suspend_failure_detail appended for a cycle that did not complete and
# for one that returned before SECONDS (an early wakeup). The wakeup
# sources whose event_count grew during the cycle show what woke it or
# aborted it. Returns 0 when the cycle completed, 1 when it did not,
# 2 when the call returned 0 but neither the counters nor the kernel log
# can tell whether it completed.
# shellcheck disable=SC2034 # SUSPEND_CYCLE_* are this helper's output.
suspend_rtc_wake_cycle_checked() {
    srwcc_ok0=$(suspend_read_counter success || echo "?")
    srwcc_fail0=$(suspend_fail_counters || echo "unavailable")
    srwcc_mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
    SUSPEND_CYCLE_MARK=$srwcc_mark
    suspend_wakeup_event_counts >"$3-wakeup-before.txt" 2>/dev/null || : >"$3-wakeup-before.txt"
    srwcc_t0=$(get_monotonic_seconds)
    srwcc_rc=0
    suspend_rtc_wake_cycle "$1" "$2" "$3-suspend.log" || srwcc_rc=$?
    SUSPEND_CYCLE_SECONDS=$(($(get_monotonic_seconds) - srwcc_t0))
    srwcc_ok1=$(suspend_read_counter success || echo "?")
    srwcc_fail1=$(suspend_fail_counters || echo "unavailable")
    suspend_wakeup_event_counts >"$3-wakeup-after.txt" 2>/dev/null || : >"$3-wakeup-after.txt"
    srwcc_woke=$(suspend_wakeup_events_moved "$3-wakeup-before.txt" "$3-wakeup-after.txt" 2>/dev/null || printf 'none\n')
    kernel_log_since "$srwcc_mark" "$3-kernel.log" 2>/dev/null || : >"$3-kernel.log"
    SUSPEND_CYCLE_ENTRY=$(suspend_entry_mode "$3-kernel.log" 2>/dev/null || echo unlogged)
    SUSPEND_CYCLE_NOTE="rc=$srwcc_rc success $srwcc_ok0->$srwcc_ok1 entry=$SUSPEND_CYCLE_ENTRY fail_counters=[$srwcc_fail0] -> [$srwcc_fail1]"
    srwcc_ret=1
    if is_unsigned_number "$srwcc_ok0" && is_unsigned_number "$srwcc_ok1"; then
        SUSPEND_CYCLE_NOTE="$SUSPEND_CYCLE_NOTE evidence=suspend_stats"
        if srwcc_moved=$(suspend_fail_counters_moved "$srwcc_fail0" "$srwcc_fail1"); then
            SUSPEND_CYCLE_NOTE="$SUSPEND_CYCLE_NOTE moved=[$srwcc_moved]"
        elif [ "$srwcc_rc" -eq 0 ] && [ "$srwcc_ok1" -eq $((srwcc_ok0 + 1)) ]; then
            srwcc_ret=0
        fi
    else
        srwcc_ev_rc=0
        srwcc_ev=$(suspend_log_cycle_evidence "$3-kernel.log") || srwcc_ev_rc=$?
        case "$srwcc_ev_rc" in
            0)
                SUSPEND_CYCLE_NOTE="$SUSPEND_CYCLE_NOTE evidence=kernel-log 'PM: suspend entry' and 'PM: suspend exit' with no failure line"
                [ "$srwcc_rc" -ne 0 ] || srwcc_ret=0
                ;;
            1) SUSPEND_CYCLE_NOTE="$SUSPEND_CYCLE_NOTE evidence=kernel-log $srwcc_ev" ;;
            *)
                SUSPEND_CYCLE_NOTE="$SUSPEND_CYCLE_NOTE evidence=none (no readable suspend_stats success counter and no 'PM: suspend entry'/'PM: suspend exit' pair in the kernel log)"
                [ "$srwcc_rc" -ne 0 ] || srwcc_ret=2
                ;;
        esac
    fi
    SUSPEND_CYCLE_NOTE="$SUSPEND_CYCLE_NOTE wakeup_events=[$srwcc_woke]"
    if [ "$srwcc_ret" -ne 0 ] || [ "$SUSPEND_CYCLE_SECONDS" -lt "$2" ]; then
        srwcc_detail=$(suspend_failure_detail 2>/dev/null) &&
            SUSPEND_CYCLE_NOTE="$SUSPEND_CYCLE_NOTE $srwcc_detail"
    fi
    [ "$srwcc_ret" -eq 0 ] && return 0
    grep -E 'PM: |Freezing|suspend|resume|Wakeup pending|Abort' "$3-kernel.log" 2>/dev/null | tail -n 20 >"$3-pm.log" || :
    if suspend_failed_device_lines "$3-kernel.log" "$3-pm.log" >"$3-pm-devices.log" 2>/dev/null; then
        cat "$3-pm-devices.log" >>"$3-pm.log"
    fi
    return "$srwcc_ret"
}

# suspend_failed_device_lines LOG [EXCLUDE]
# Print, at most 20, the LOG lines of every device that a PM core failure
# line in LOG names, so the driver's own line for the failed step (xhci
# "Clearing Run/Stop bit failed", a regulator or clock error) is shown next
# to the PM lines. The PM core prints its failures through dev_err with the
# device prefix: "<driver> <device>: PM: failed to <verb>[ async]: error <n>"
# (pm_dev_err) and "<driver> <device>: PM: <function>(): <callback> returns
# <n>" (__suspend_report_result), drivers/base/power/main.c. Lines already
# in EXCLUDE are left out. Returns 1 when no failure line names a device.
suspend_failed_device_lines() {
    [ -r "$1" ] || return 1
    awk -v excl="${2:-}" '
        BEGIN { if (excl != "") while ((getline l < excl) > 0) seen[l] = 1 }
        FNR == NR {
            if (match($0, /: PM: (failed to [a-z ]+: error -?[0-9]+|[A-Za-z_]+\(\): .* returns -?[0-9]+)/)) {
                pre = substr($0, 1, RSTART - 1)
                sub(/^.*\] /, "", pre)
                n = split(pre, w, " ")
                if (n > 0 && !(w[n] in dev)) { dev[w[n]] = 1; ndev++ }
            }
            next
        }
        ndev && !($0 in seen) {
            for (d in dev) {
                if (index($0, " " d ":") || index($0, "] " d ":")) {
                    if (++out <= 20) print
                    seen[$0] = 1
                    break
                }
            }
        }
        END { exit ndev ? 0 : 1 }
    ' "$1" "$1"
}
