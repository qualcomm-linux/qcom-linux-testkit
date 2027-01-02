#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers for suites that drive the kernel lock implementations from user
# space: futexes (kernel/futex, kernel/locking/rtmutex.c), file locks
# (fs/locks.c) and the sleeping locks and spinlocks behind rename, page
# faults and pipes. They launch the bundled lock_client.py, record its CHECK
# lines as subchecks and scan the kernel log for lock faults.
# Source after functestlib.sh.

# Kernel log scan for lock faults. Headers the lock debug options and lockup
# detectors print (kernel/locking/spinlock_debug.c, rwsem.c DEBUG_RWSEMS_WARN_ON,
# lockdep, kernel/hung_task.c, kernel/watchdog*.c, RCU stall warnings), and
# WARN sites in the exercised code. A header counts when its text or a stack
# frame of its block matches.
LOCK_FAULT_ERE='soft lockup|hard LOCKUP|blocked for more than|detected stall|detected stalls|self-detected stall|BUG: spinlock|spinlock_debug|DEBUG_RWSEMS|kernel/locking/|kernel/futex/|circular locking|recursive locking|bad unlock balance|held lock freed|scheduling while atomic|sleeping function called from invalid context|workqueue lockup|fs/locks\.c|fs/namei\.c|fs/pipe\.c|mm/mmap_lock|futex_|rt_mutex|posix_lock_inode|flock_lock_inode'
LOCK_MODULE_ERE='futex|locks|rcu|watchdog|hung_task'
LOCK_BENIGN_ERE='dummy regulator|supply [^ ]+ not found|using dummy regulator'

# lock_need_uint <option-name> <value> <minimum>
# Return 0 when <value> is a decimal integer of at least <minimum>, else set
# LOCK_REASON to an actionable message and return 1.
# shellcheck disable=SC2034 # LOCK_REASON is read by callers.
lock_need_uint() {
    case "$2" in
        ''|*[!0-9]*)
            LOCK_REASON="$1 must be a decimal number, got '$2'"
            return 1
            ;;
    esac
    if [ "$2" -lt "$3" ]; then
        LOCK_REASON="$1 must be at least $3, got $2"
        return 1
    fi
    return 0
}

# lock_count_default <value> <factor> <option-name>
# Set LOCK_COUNT to <value>, or to online CPUs x <factor> when <value> is
# empty, "auto" or "null", and LOCK_COUNT_SOURCE to which, for the launch log.
# shellcheck disable=SC2034 # LOCK_COUNT and LOCK_COUNT_SOURCE are read by callers.
lock_count_default() {
    case "$1" in
        ''|auto|null)
            lcd_cpus=$(online_cpu_count)
            LOCK_COUNT=$((lcd_cpus * $2))
            LOCK_COUNT_SOURCE="detected: $lcd_cpus online CPUs x $2"
            ;;
        *)
            LOCK_COUNT=$1
            LOCK_COUNT_SOURCE="$3 override"
            ;;
    esac
}

# lock_client_prepare <output-dir>
# Find python3 (recovered through the package provider on native distros,
# image-provided on Yocto) and the bundled client, then run its probe.
# Sets LOCK_CLIENT; the probe log is LOCK_CLIENT_LOG. Returns 0 when ready, 1 when
# python3 is missing, 3 when the probe reports the futex or ctypes support
# unavailable, 2 on a client error; LOCK_REASON then says why.
# shellcheck disable=SC2034 # LOCK_REASON is read by callers.
lock_client_prepare() {
    LOCK_REASON=""
    LOCK_CLIENT="${TOOLS:-}/lock_client.py"
    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3; then
        LOCK_REASON="python3 is not available: the lock suites drive the kernel through the bundled Runner/utils/lock_client.py (Yocto: python3 comes with packagegroup-qcom-test-pkgs python3-dbus; native distros: the python3 package)"
        return 1
    fi
    if [ ! -r "$LOCK_CLIENT" ]; then
        LOCK_REASON="bundled client $LOCK_CLIENT is missing from the testkit checkout"
        return 2
    fi
    lock_client_run probe "$1" 60 probe
    case "$LOCK_CLIENT_STATUS" in
        OK) return 0 ;;
        UNAVAILABLE) LOCK_REASON="lock client probe: $LOCK_CLIENT_REASON"; return 3 ;;
        *) LOCK_REASON="lock client probe ended $LOCK_CLIENT_STATUS: $LOCK_CLIENT_REASON"; return 2 ;;
    esac
}

# lock_client_start <label> <output-dir> <timeout-s> <subcommand> [args...]
# Print the launch as a rerunnable command line and start the client in the
# background under a timeout (in its own session when setsid exists, so its
# workers die with it), with stdout and stderr in <output-dir>/<label>.log.
# Sets LOCK_CLIENT_PID. Collect it with lock_client_finish.
lock_client_start() {
    lcs_label="$1"
    lcs_log="$2/$1.log"
    lcs_timeout="$3"
    shift 3
    lcs_cmd="python3 '$LOCK_CLIENT'"
    for lcs_arg in "$@"; do
        lcs_cmd="$lcs_cmd '$lcs_arg'"
    done
    log_info "[LOCK-LAUNCH] $lcs_label: cd '$PWD' && timeout $lcs_timeout $lcs_cmd"
    lcs_session=0
    command -v setsid >/dev/null 2>&1 && lcs_session=1
    MANAGED_TIMEOUT_USE_SESSION=$lcs_session run_with_timeout "$lcs_timeout" \
        python3 "$LOCK_CLIENT" "$@" >"$lcs_log" 2>&1 &
    LOCK_CLIENT_PID=$!
}

# lock_client_finish <label> <output-dir> <pid> <timeout-s>
# Wait for a client lock_client_start started, replay its log and set
# LOCK_CLIENT_LOG, LOCK_CLIENT_RC, LOCK_CLIENT_STATUS (OK, FAIL, UNAVAILABLE,
# ERROR, TIMEOUT or CRASH) and LOCK_CLIENT_REASON. Returns the exit status.
# shellcheck disable=SC2034 # LOCK_CLIENT_* are read by callers.
lock_client_finish() {
    LOCK_CLIENT_LOG="$2/$1.log"
    wait "$3"
    LOCK_CLIENT_RC=$?
    log_file_with_label "$1" "$LOCK_CLIENT_LOG" 600
    lcf_status=$(sed -n 's/^status=//p' "$LOCK_CLIENT_LOG" | tail -n 1)
    LOCK_CLIENT_REASON=""
    case "$lcf_status" in
        OK) LOCK_CLIENT_STATUS=OK ;;
        FAIL) LOCK_CLIENT_STATUS=FAIL ;;
        UNAVAILABLE*|ERROR*)
            LOCK_CLIENT_STATUS=${lcf_status%% *}
            LOCK_CLIENT_REASON=$(printf '%s\n' "$lcf_status" | sed -n 's/^[A-Z]* reason=//p')
            ;;
        *)
            if [ "$LOCK_CLIENT_RC" -eq 124 ]; then
                LOCK_CLIENT_STATUS=TIMEOUT
                LOCK_CLIENT_REASON="no verdict within ${4}s, see $LOCK_CLIENT_LOG"
            else
                LOCK_CLIENT_STATUS=CRASH
                LOCK_CLIENT_REASON="exit $LOCK_CLIENT_RC without a status line, last line: $(tail -n 1 "$LOCK_CLIENT_LOG" 2>/dev/null)"
            fi
            ;;
    esac
    log_info "[LOCK-LAUNCH] $1: rc=$LOCK_CLIENT_RC status=$LOCK_CLIENT_STATUS${LOCK_CLIENT_REASON:+ reason=$LOCK_CLIENT_REASON} log=$LOCK_CLIENT_LOG"
    # Backtraces of worker processes a signal killed, and of the client itself
    # when it died without a verdict.
    sed -n 's/^crashed_pid=//p' "$LOCK_CLIENT_LOG" >"$2/$1.crashed" 2>/dev/null
    while read -r lcf_pid lcf_signal; do
        log_warn "[LOCK-LAUNCH] $1: worker $lcf_pid crashed ($lcf_signal)"
        coredump_log_backtrace "$lcf_pid" "$1" "$2" 10 </dev/null || true
    done <"$2/$1.crashed"
    if [ "$LOCK_CLIENT_STATUS" = CRASH ] && [ "$LOCK_CLIENT_RC" -gt 128 ]; then
        lcf_pid=$(lock_kv "$LOCK_CLIENT_LOG" client_pid)
        [ -n "$lcf_pid" ] && { coredump_log_backtrace "$lcf_pid" "$1" "$2" 10 || true; }
    fi
    return "$LOCK_CLIENT_RC"
}

# lock_client_run <label> <output-dir> <timeout-s> <subcommand> [args...]
# lock_client_start, then lock_client_finish: run the client to its end.
lock_client_run() {
    lock_client_start "$@"
    lock_client_finish "$1" "$2" "$LOCK_CLIENT_PID" "$3"
}

# lock_record_checks <client-log> [prefix] [count]
# Record every "CHECK name=... result=... expected=... observed=..." line of
# <client-log> as a PASS or FAIL subcheck named "<prefix><name>"; with
# "count" only count them, for a caller that records one verdict per round
# (the client log replay already shows each line). Sets LOCK_CHECKS_SEEN,
# LOCK_CHECKS_FAILED and LOCK_CHECKS_FIRST_FAIL.
lock_record_checks() {
    LOCK_CHECKS_SEEN=0
    LOCK_CHECKS_FAILED=0
    LOCK_CHECKS_FIRST_FAIL=""
    while read -r lrc_line; do
        case "$lrc_line" in
            "CHECK name="*) ;;
            *) continue ;;
        esac
        lrc_name=$(printf '%s\n' "$lrc_line" | sed -n 's/^CHECK name=\([^ ]*\) .*/\1/p')
        lrc_result=$(printf '%s\n' "$lrc_line" | sed -n 's/.* result=\([A-Z]*\) .*/\1/p')
        lrc_expected=$(printf '%s\n' "$lrc_line" | sed -n 's/.* expected=\(.*\) observed=.*/\1/p')
        lrc_observed=$(printf '%s\n' "$lrc_line" | sed -n 's/.* observed=\(.*\)$/\1/p')
        LOCK_CHECKS_SEEN=$((LOCK_CHECKS_SEEN + 1))
        if [ "$lrc_result" = PASS ]; then
            [ "${3:-}" = count ] ||
                test_result_record PASS "${2:-}$lrc_name: $lrc_observed (expected $lrc_expected)"
        else
            LOCK_CHECKS_FAILED=$((LOCK_CHECKS_FAILED + 1))
            [ -n "$LOCK_CHECKS_FIRST_FAIL" ] ||
                LOCK_CHECKS_FIRST_FAIL="${2:-}$lrc_name: observed $lrc_observed, expected $lrc_expected"
            [ "${3:-}" = count ] ||
                test_result_record FAIL "${2:-}$lrc_name: observed $lrc_observed, expected $lrc_expected"
        fi
    done <"$1"
}

# lock_proc_locks_in_dir <dir> <output-file>
# Write the /proc/locks lines that refer to an inode of a regular file
# directly in <dir> (lock leaks after the holders ended). Returns 0 when there
# are some, 1 when none, 2 when /proc/locks or <dir> is unreadable.
lock_proc_locks_in_dir() {
    [ -r /proc/locks ] && [ -d "$1" ] || return 2
    lpl_inodes=""
    for lpl_file in "$1"/*; do
        [ -f "$lpl_file" ] || continue
        lpl_ino=$(stat -c %i "$lpl_file" 2>/dev/null) || return 2
        lpl_inodes="$lpl_inodes $lpl_ino"
    done
    awk -v inodes="$lpl_inodes" '
        BEGIN { n = split(inodes, a, " "); for (i = 1; i <= n; i++) want[a[i]] = 1 }
        {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^[0-9a-f]+:[0-9a-f]+:[0-9]+$/) {
                    split($i, f, ":")
                    if (f[3] in want) { print; break }
                }
            }
        }' /proc/locks >"$2" 2>/dev/null || return 2
    [ -s "$2" ]
}

# lock_kv <client-log> <key>
# Print the value of the last "<key>=value" line of <client-log>.
lock_kv() {
    sed -n "s/^$2=//p" "$1" | tail -n 1
}

# lock_kernel_scan <output-dir> <mark>
# Scan the kernel log logged after kernel_log_mark printed <mark> for hung
# tasks, soft and hard lockups, RCU stalls, spinlock and rwsem debug reports,
# lockdep reports and WARN/BUG blocks in the exercised lock code, through the
# annotated scan_dmesg_errors. Returns 0 when something counted (see
# DMESG_ERROR_COUNT and DMESG_FIRST_ERROR), 1 for a clean window and 2 when
# the kernel log is unreadable.
lock_kernel_scan() {
    if scan_dmesg_errors "$1" "$LOCK_MODULE_ERE" "$LOCK_BENIGN_ERE" "$LOCK_FAULT_ERE" "$2"; then
        return 0
    fi
    [ "${DMESG_ACCESS_STATUS:-unknown}" = available ] || return 2
    return 1
}

# lock_detector_inventory
# Print the running kernel's lock debug and lockup detector options (the debug
# image adds them through kernel/configs/debug.config) and the hung-task
# timeout, so the log shows which detectors watched the run. Sets
# LOCK_DETECTORS to the enabled ones.
lock_detector_inventory() {
    LOCK_DETECTORS=""
    for ldi_opt in DEBUG_SPINLOCK DEBUG_RWSEMS DEBUG_MUTEXES PROVE_LOCKING DETECT_HUNG_TASK \
                   SOFTLOCKUP_DETECTOR HARDLOCKUP_DETECTOR RCU_STALL_COMMON DEBUG_ATOMIC_SLEEP; do
        ldi_line=$(kernel_config_value "CONFIG_$ldi_opt" 2>/dev/null) || ldi_line="CONFIG_$ldi_opt=unknown"
        case "${ldi_line#*=}" in
            y|m) LOCK_DETECTORS="$LOCK_DETECTORS${LOCK_DETECTORS:+ }$ldi_opt" ;;
        esac
        log_info "[LOCK-DETECTORS] $ldi_line"
    done
    if [ -r /proc/sys/kernel/hung_task_timeout_secs ]; then
        log_info "[LOCK-DETECTORS] hung_task_timeout_secs=$(cat /proc/sys/kernel/hung_task_timeout_secs 2>/dev/null)"
    fi
    log_info "[LOCK-DETECTORS] enabled: ${LOCK_DETECTORS:-none}"
}

# lock_kpi_goal <label> <value> <goal> <unit> <min|max>
# With an empty <goal> log that the value is reported only. Otherwise record
# PASS when <value> meets it (at least <goal> for min, at most for max) and
# FAIL when it does not.
lock_kpi_goal() {
    if [ -z "$3" ]; then
        log_info "$1: $2 $4 (no goal set, reported only)"
        return 0
    fi
    if awk -v v="$2" -v g="$3" -v d="$5" 'BEGIN { exit !(d == "min" ? v >= g : v <= g) }'; then
        test_result_record PASS "$1: $2 $4 meets the goal of $5 $3 $4"
    else
        test_result_record FAIL "$1: $2 $4 misses the goal of $5 $3 $4"
    fi
}
