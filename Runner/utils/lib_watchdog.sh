#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Watchdog ioctl session and pretimeout governor helpers for the watchdog
# functional suites. A session is Runner/utils/watchdog_ioctl_client.py
# holding /dev/watchdogN open: the shell sends one command per line on
# descriptor 7 and reads one reply line on descriptor 8, so each run.sh keeps
# its steps and verdicts in straight-line shell. The client stops the
# watchdog with the magic close on "close", on end of input and on
# TERM/INT/HUP. Source after functestlib.sh.

WATCHDOG_CLIENT="${TOOLS:-.}/watchdog_ioctl_client.py"
WATCHDOG_SESSION_OPEN=0
WATCHDOG_GOVERNOR_CHANGED=0

# watchdog_session_start <char-device> <sysfs-dir> <work-dir> [rt-priority]
# Start a session on <char-device>; opening it arms the watchdog. The client
# reads <sysfs-dir> for the state fields of its replies and runs SCHED_FIFO
# at [rt-priority] when given, so its own pings are not delayed. Logs the
# open reply. Sets WATCHDOG_SESSION_REPLY and, on failure,
# WATCHDOG_SESSION_REASON and WATCHDOG_SESSION_ERRNO (such as EBUSY while
# systemd holds the device). Returns 0 when open, 1 otherwise.
# shellcheck disable=SC2317,SC2034 # The WATCHDOG_SESSION_* values are output for the caller.
watchdog_session_start() {
    WATCHDOG_SESSION_REASON=""
    WATCHDOG_SESSION_ERRNO=""
    if [ "$WATCHDOG_SESSION_OPEN" = 1 ]; then
        WATCHDOG_SESSION_REASON="a watchdog session is already open"
        return 1
    fi
    wss_cmd="$3/watchdog-session.cmd"
    wss_reply="$3/watchdog-session.reply"
    WATCHDOG_SESSION_ERR="$3/watchdog-session.err"
    rm -f "$wss_cmd" "$wss_reply"
    if ! mkfifo "$wss_cmd" "$wss_reply" 2>"$WATCHDOG_SESSION_ERR"; then
        WATCHDOG_SESSION_REASON="mkfifo in $3 failed: $(cat "$WATCHDOG_SESSION_ERR" 2>/dev/null)"
        return 1
    fi
    wss_rt=""
    [ -z "${4:-}" ] || wss_rt="--rt-priority $4"
    log_info "Watchdog session: python3 $WATCHDOG_CLIENT session --dev $1 --sysfs $2 $wss_rt"
    # shellcheck disable=SC2086 # wss_rt is empty or two words.
    python3 "$WATCHDOG_CLIENT" session --dev "$1" --sysfs "$2" $wss_rt \
        <"$wss_cmd" >"$wss_reply" 2>"$WATCHDOG_SESSION_ERR" &
    WATCHDOG_SESSION_PID=$!
    # The client opens the command FIFO first, then the reply FIFO, in the
    # same order as these opens, so neither side blocks for ever.
    if ! { command exec 7>"$wss_cmd"; } 2>/dev/null || ! { command exec 8<"$wss_reply"; } 2>/dev/null; then
        WATCHDOG_SESSION_REASON="cannot open the session FIFOs in $3"
        kill "$WATCHDOG_SESSION_PID" 2>/dev/null
        return 1
    fi
    WATCHDOG_SESSION_OPEN=1
    if ! read -r WATCHDOG_SESSION_REPLY <&8; then
        WATCHDOG_SESSION_REPLY=""
    fi
    log_info "[wdt] < ${WATCHDOG_SESSION_REPLY:-no reply}"
    case "$WATCHDOG_SESSION_REPLY" in
        "OK op=open"*) return 0 ;;
    esac
    WATCHDOG_SESSION_ERRNO=$(watchdog_session_field errno)
    WATCHDOG_SESSION_REASON="opening $1 failed: ${WATCHDOG_SESSION_REPLY:-the client exited without a reply: $(tail -n 3 "$WATCHDOG_SESSION_ERR" 2>/dev/null | tr '\n' ' ')}"
    watchdog_session_close_fds
    return 1
}

# watchdog_session_close_fds
# Close the session descriptors and reap the client. Internal to the
# session helpers.
# shellcheck disable=SC2317
watchdog_session_close_fds() {
    exec 7>&- 8<&-
    WATCHDOG_SESSION_OPEN=0
    wait "$WATCHDOG_SESSION_PID" 2>/dev/null
    wscf_rc=$?
    rm -f "${WATCHDOG_SESSION_ERR%.err}.cmd" "${WATCHDOG_SESSION_ERR%.err}.reply"
    return "$wscf_rc"
}

# watchdog_session_cmd <command> [argument]...
# Send one command to the open session and read its reply into
# WATCHDOG_SESSION_REPLY, logging both. Returns 0 for an OK reply, 1 for an
# ERR reply and 2 when no session is open or the client ended (no reply).
# shellcheck disable=SC2317,SC2034 # WATCHDOG_SESSION_REPLY is output for the caller.
watchdog_session_cmd() {
    WATCHDOG_SESSION_REPLY=""
    [ "$WATCHDOG_SESSION_OPEN" = 1 ] || return 2
    log_info "[wdt] > $*"
    # A write to the command FIFO after the client ended raises SIGPIPE in
    # this shell, so check first that the client is not gone or a zombie
    # (state Z in /proc/<pid>/stat; its comm has no spaces).
    wsc_state=$(awk '{ print $3 }' "/proc/$WATCHDOG_SESSION_PID/stat" 2>/dev/null) || wsc_state=""
    case "$wsc_state" in
        ""|Z|X)
            log_info "[wdt] < the client (pid $WATCHDOG_SESSION_PID) has ended: $(tail -n 3 "$WATCHDOG_SESSION_ERR" 2>/dev/null | tr '\n' ' ')"
            return 2
            ;;
    esac
    if ! { printf '%s\n' "$*" >&7; } 2>/dev/null; then
        log_info "[wdt] < the client is gone: $(tail -n 3 "$WATCHDOG_SESSION_ERR" 2>/dev/null | tr '\n' ' ')"
        return 2
    fi
    if ! read -r WATCHDOG_SESSION_REPLY <&8; then
        log_info "[wdt] < no reply, the client ended: $(tail -n 3 "$WATCHDOG_SESSION_ERR" 2>/dev/null | tr '\n' ' ')"
        return 2
    fi
    log_info "[wdt] < $WATCHDOG_SESSION_REPLY"
    case "$WATCHDOG_SESSION_REPLY" in
        OK*) return 0 ;;
    esac
    return 1
}

# watchdog_session_field <key> [reply]
# Print the value of "<key>=<value>" in [reply], by default the last
# WATCHDOG_SESSION_REPLY. Returns 1 when the key is absent.
# shellcheck disable=SC2317
watchdog_session_field() {
    printf '%s\n' "${2-$WATCHDOG_SESSION_REPLY}" | awk -v k="$1" '
        { for (i = 1; i <= NF; i++) if (index($i, k "=") == 1) { print substr($i, length(k) + 2); found = 1; exit } }
        END { exit !found }'
}

# watchdog_session_stop
# Stop the watchdog with the magic close and end the session. Does nothing
# and returns 0 without an open session, so cleanup and traps can always
# call it. Sets WATCHDOG_SESSION_REASON. Returns 1 when the client did not
# confirm the magic close (it had ended, or the V write failed).
# shellcheck disable=SC2317,SC2034 # WATCHDOG_SESSION_REASON is output for the caller.
watchdog_session_stop() {
    [ "$WATCHDOG_SESSION_OPEN" = 1 ] || return 0
    WATCHDOG_SESSION_REASON=""
    wsst_rc=0
    watchdog_session_cmd close
    case "$WATCHDOG_SESSION_REPLY" in
        "OK op=close magic=sent"*) ;;
        *)
            WATCHDOG_SESSION_REASON="the magic close was not confirmed: ${WATCHDOG_SESSION_REPLY:-no reply, the client had ended: $(tail -n 3 "$WATCHDOG_SESSION_ERR" 2>/dev/null | tr '\n' ' ')}"
            wsst_rc=1
            ;;
    esac
    watchdog_session_close_fds || wsst_rc=1
    return "$wsst_rc"
}

# watchdog_session_acquire <sysfs-dir> <char-device> <work-dir> <release-systemd 0|1> [rt-priority]
# watchdog_session_start, handing a PID 1 systemd RuntimeWatchdogSec hold
# over with watchdog_systemd_release when the device is busy and
# <release-systemd> is 1, like watchdog_dev_acquire. The caller ends with
# watchdog_session_cleanup. Sets WATCHDOG_ACQUIRE_REASON. Returns 0 when
# open; 2 when another process holds it and the hand-off was not requested
# or does not apply; 1 when the open or the hand-off failed.
# shellcheck disable=SC2317,SC2034 # WATCHDOG_ACQUIRE_REASON is output for the caller.
watchdog_session_acquire() {
    WATCHDOG_ACQUIRE_REASON=""
    watchdog_session_start "$2" "$1" "$3" "${5:-}" && return 0
    if [ "$WATCHDOG_SESSION_ERRNO" != EBUSY ]; then
        WATCHDOG_ACQUIRE_REASON=$WATCHDOG_SESSION_REASON
        return 1
    fi
    wsa_holders=$(watchdog_dev_holders "${1##*/}" "$2" 2>/dev/null) || wsa_holders="not visible"
    wsa_held="$2 is held open by another process (EBUSY, holders: $wsa_holders)"
    if [ "$4" != 1 ]; then
        WATCHDOG_ACQUIRE_REASON="$wsa_held and the systemd hand-off was not requested"
        return 2
    fi
    watchdog_systemd_release "$1" "$2" "$3/systemd"
    case $? in
        0) ;;
        2)
            WATCHDOG_ACQUIRE_REASON="$wsa_held and the systemd hand-off does not apply: $WATCHDOG_SYSTEMD_REASON"
            return 2
            ;;
        *)
            WATCHDOG_ACQUIRE_REASON="$wsa_held and the systemd hand-off failed: $WATCHDOG_SYSTEMD_REASON"
            watchdog_systemd_restore || true
            return 1
            ;;
    esac
    watchdog_session_start "$2" "$1" "$3" "${5:-}" && return 0
    WATCHDOG_ACQUIRE_REASON="opening $2 failed after systemd released it: $WATCHDOG_SESSION_REASON"
    watchdog_systemd_restore || true
    return 1
}

# watchdog_pretimeout_capable <sysfs-dir>
# Return 0 when the watchdog has a hardware pretimeout: options has
# WDIOF_PRETIMEOUT (0x0200) and the pretimeout attribute exists. Otherwise
# return 2 with WATCHDOG_PRETIMEOUT_REASON naming the identity and options
# (gunyah_wdt, for example, declares no WDIOF_PRETIMEOUT, and qcom-wdt
# drops it when the DT gives no bark interrupt), or 1 when the option is
# declared but the attribute is missing.
# shellcheck disable=SC2317,SC2034 # WATCHDOG_PRETIMEOUT_REASON is output for the caller.
watchdog_pretimeout_capable() {
    wpc_opt=$(kernel_attribute_value "$1/options" 2>/dev/null) || wpc_opt=""
    wpc_id=$(kernel_attribute_value "$1/identity" 2>/dev/null) || wpc_id=""
    WATCHDOG_PRETIMEOUT_REASON=""
    wpc_bit="not set"
    if watchdog_hex_value "$wpc_opt" && [ $((wpc_opt & 0x0200)) -ne 0 ]; then
        [ -e "$1/pretimeout" ] && return 0
        WATCHDOG_PRETIMEOUT_REASON="${1##*/} (identity '$wpc_id') declares WDIOF_PRETIMEOUT (options=$wpc_opt) but has no pretimeout attribute"
        return 1
    fi
    WATCHDOG_PRETIMEOUT_REASON="${1##*/} (identity '$wpc_id', options=${wpc_opt:-unreadable}) has no hardware pretimeout: WDIOF_PRETIMEOUT (0x0200) $wpc_bit"
    return 2
}

# watchdog_governor_set <sysfs-dir> <governor> <error-file>
# Write <governor> to pretimeout_governor and read it back. Sets
# WATCHDOG_GOVERNOR_VALUE to the value read back and WATCHDOG_GOVERNOR_REASON
# on failure. Returns 0 when it reads back <governor>, 1 when the write was
# refused (the errno text in the reason), 2 when it reads back another value.
# shellcheck disable=SC2317,SC2034 # The WATCHDOG_GOVERNOR_* values are output for the caller.
watchdog_governor_set() {
    WATCHDOG_GOVERNOR_REASON=""
    wgs_rc=0
    sysfs_attr_write "$1/pretimeout_governor" "$2" "$3" || wgs_rc=1
    WATCHDOG_GOVERNOR_VALUE=$(kernel_attribute_value "$1/pretimeout_governor" 2>/dev/null) || WATCHDOG_GOVERNOR_VALUE=unreadable
    if [ "$wgs_rc" -ne 0 ]; then
        WATCHDOG_GOVERNOR_REASON="writing '$2' to $1/pretimeout_governor was refused ($(cat "$3" 2>/dev/null)), it reads '$WATCHDOG_GOVERNOR_VALUE'"
        log_info "[sysfs] $1/pretimeout_governor <- $2: $WATCHDOG_GOVERNOR_REASON"
        return 1
    fi
    log_info "[sysfs] $1/pretimeout_governor <- $2: ok, reads back '$WATCHDOG_GOVERNOR_VALUE'"
    if [ "$WATCHDOG_GOVERNOR_VALUE" != "$2" ]; then
        WATCHDOG_GOVERNOR_REASON="$1/pretimeout_governor accepted '$2' but reads back '$WATCHDOG_GOVERNOR_VALUE'"
        return 2
    fi
    return 0
}

# watchdog_available_governors <sysfs-dir>
# Print the pretimeout governors in pretimeout_available_governors as one
# space-separated line. The kernel prints one name per line
# (watchdog_pretimeout_available_governors_get), so the whole file is read,
# not only its first line. Returns 1 when the attribute is unreadable.
# shellcheck disable=SC2317
watchdog_available_governors() {
    [ -r "$1/pretimeout_available_governors" ] || return 1
    awk '{ for (i = 1; i <= NF; i++) printf "%s%s", (n++ ? " " : ""), $i } END { print "" }' \
        "$1/pretimeout_available_governors" 2>/dev/null
}

# watchdog_governor_select_noop <sysfs-dir> <error-file>
# Before a test lets a bark happen: save pretimeout_governor, select noop
# (which only logs "watchdogN: pretimeout event") and read it back, so the
# bark cannot panic the board through the panic governor, the qcom.config
# default (CONFIG_WATCHDOG_PRETIMEOUT_DEFAULT_GOV_PANIC=y). Register
# watchdog_governor_restore (watchdog_session_cleanup) first. Sets
# WATCHDOG_GOVERNOR_SAVED and WATCHDOG_GOVERNOR_REASON. Returns 0 when noop
# reads back; 2 when the governor ABI is absent (CONFIG_WATCHDOG_PRETIMEOUT_GOV
# not set) or noop is not in pretimeout_available_governors; 1 when the
# selection failed. Never stop pinging unless it returned 0.
# shellcheck disable=SC2317,SC2034 # The WATCHDOG_GOVERNOR_* values are output for the caller.
watchdog_governor_select_noop() {
    WATCHDOG_GOVERNOR_REASON=""
    if [ ! -e "$1/pretimeout_governor" ] || [ ! -e "$1/pretimeout_available_governors" ]; then
        wgsn_cfg=$(kernel_config_state CONFIG_WATCHDOG_PRETIMEOUT_GOV 2>/dev/null) || wgsn_cfg="unset or kernel config unreadable"
        WATCHDOG_GOVERNOR_REASON="$1 has no pretimeout_governor/pretimeout_available_governors (CONFIG_WATCHDOG_PRETIMEOUT_GOV=$wgsn_cfg)"
        return 2
    fi
    wgsn_avail=$(watchdog_available_governors "$1") || wgsn_avail=unreadable
    case " $wgsn_avail " in
        *" noop "*) ;;
        *)
            wgsn_cfg=$(kernel_config_state CONFIG_WATCHDOG_PRETIMEOUT_GOV_NOOP 2>/dev/null) || wgsn_cfg="unset or kernel config unreadable"
            WATCHDOG_GOVERNOR_REASON="noop is not in $1/pretimeout_available_governors ('$wgsn_avail', CONFIG_WATCHDOG_PRETIMEOUT_GOV_NOOP=$wgsn_cfg), so a bark cannot be let happen without the risk of a panic"
            return 2
            ;;
    esac
    if ! WATCHDOG_GOVERNOR_SAVED=$(kernel_attribute_value "$1/pretimeout_governor" 2>/dev/null) || [ -z "$WATCHDOG_GOVERNOR_SAVED" ]; then
        WATCHDOG_GOVERNOR_REASON="$1/pretimeout_governor is unreadable or empty"
        return 1
    fi
    WATCHDOG_GOVERNOR_DIR=$1
    WATCHDOG_GOVERNOR_ERR=$2
    WATCHDOG_GOVERNOR_CHANGED=1
    if ! watchdog_governor_set "$1" noop "$2"; then
        return 1
    fi
    log_info "${1##*/}: pretimeout governor $WATCHDOG_GOVERNOR_SAVED -> noop (available: $wgsn_avail)"
    return 0
}

# watchdog_governor_restore
# Select the governor saved by watchdog_governor_select_noop again and read
# it back. Does nothing and returns 0 when nothing was changed, so cleanup
# and traps can always call it. Records FAIL and returns 1 when it does not
# read back, because a later bark would then not panic as configured.
# shellcheck disable=SC2317
watchdog_governor_restore() {
    [ "${WATCHDOG_GOVERNOR_CHANGED:-0}" = 1 ] || return 0
    WATCHDOG_GOVERNOR_CHANGED=0
    if watchdog_governor_set "$WATCHDOG_GOVERNOR_DIR" "$WATCHDOG_GOVERNOR_SAVED" "$WATCHDOG_GOVERNOR_ERR"; then
        log_info "${WATCHDOG_GOVERNOR_DIR##*/}: pretimeout governor restored to $WATCHDOG_GOVERNOR_SAVED"
        return 0
    fi
    test_result_record FAIL "SAFETY: the pretimeout governor of ${WATCHDOG_GOVERNOR_DIR##*/} was not restored to '$WATCHDOG_GOVERNOR_SAVED': $WATCHDOG_GOVERNOR_REASON. Run 'echo $WATCHDOG_GOVERNOR_SAVED > $WATCHDOG_GOVERNOR_DIR/pretimeout_governor' or reboot"
    return 1
}

# watchdog_session_cleanup
# Cleanup for the session suites, for TEST_RESULT_CLEANUP and the EXIT trap:
# watchdog_session_stop (magic close), then watchdog_governor_restore, then
# watchdog_systemd_restore. Records FAIL and returns 1 when one of them
# failed.
# shellcheck disable=SC2317
watchdog_session_cleanup() {
    wscl_rc=0
    if ! watchdog_session_stop; then
        test_result_record FAIL "SAFETY: $WATCHDOG_SESSION_REASON; the watchdog may still be armed and unfed"
        wscl_rc=1
    fi
    watchdog_governor_restore || wscl_rc=1
    watchdog_systemd_restore || wscl_rc=1
    return "$wscl_rc"
}

# watchdog_bark_irq
# Print the Linux IRQ number whose /proc/interrupts action is wdt_bark, the
# qcom-wdt pretimeout (bark) interrupt. Returns 1 when there is none.
# shellcheck disable=SC2317
watchdog_bark_irq() {
    awk '$NF == "wdt_bark" { sub(":", "", $1); print $1; found = 1; exit } END { exit !found }' /proc/interrupts 2>/dev/null
}

# watchdog_irq_total <irq>
# Print the sum over all CPUs of the /proc/interrupts counters of <irq>.
# Returns 1 when the IRQ is not listed.
# shellcheck disable=SC2317
watchdog_irq_total() {
    awk -v irq="$1:" '
        NR == 1 { ncpu = NF; next }
        $1 == irq { for (i = 2; i <= ncpu + 1; i++) s += $i; found = 1; exit }
        END { if (found) print s + 0; exit !found }' /proc/interrupts 2>/dev/null
}

# watchdog_stage_plan <sysfs-dir> <want-timeout> <want-pretimeout>
# Fit a bark test into the watchdog limits: WATCHDOG_PLAN_TIMEOUT is
# <want-timeout> capped to max_timeout, WATCHDOG_PLAN_PRETIMEOUT is
# <want-pretimeout> capped to timeout/2, so the bark (timeout - pretimeout
# after the last keepalive) and the bite stay at least timeout/2 apart, and
# WATCHDOG_PLAN_BARK_MS is the expected bark delay. WATCHDOG_PLAN_WAIT_MS is
# how long to wait for the bark: the bark delay plus half the pretimeout,
# at most 3 s, so the wait ends at least half the pretimeout before the
# bite. Returns 1 with WATCHDOG_PLAN_REASON when no plan leaves a pretimeout
# of 2 s or more.
# shellcheck disable=SC2317,SC2034 # The WATCHDOG_PLAN_* values are output for the caller.
watchdog_stage_plan() {
    WATCHDOG_PLAN_REASON=""
    wsp_max=$(kernel_attribute_value "$1/max_timeout" 2>/dev/null) || wsp_max=""
    wsp_min=$(kernel_attribute_value "$1/min_timeout" 2>/dev/null) || wsp_min=""
    if ! is_unsigned_number "$wsp_max" || ! is_unsigned_number "$wsp_min"; then
        WATCHDOG_PLAN_REASON="min_timeout='$wsp_min' or max_timeout='$wsp_max' is not a number"
        return 1
    fi
    WATCHDOG_PLAN_TIMEOUT=$2
    [ "$wsp_max" -eq 0 ] || [ "$WATCHDOG_PLAN_TIMEOUT" -le "$wsp_max" ] || WATCHDOG_PLAN_TIMEOUT=$wsp_max
    [ "$WATCHDOG_PLAN_TIMEOUT" -ge "$wsp_min" ] || WATCHDOG_PLAN_TIMEOUT=$wsp_min
    WATCHDOG_PLAN_PRETIMEOUT=$3
    [ "$WATCHDOG_PLAN_PRETIMEOUT" -le $((WATCHDOG_PLAN_TIMEOUT / 2)) ] || WATCHDOG_PLAN_PRETIMEOUT=$((WATCHDOG_PLAN_TIMEOUT / 2))
    if [ "$WATCHDOG_PLAN_PRETIMEOUT" -lt 2 ]; then
        WATCHDOG_PLAN_REASON="timeout $WATCHDOG_PLAN_TIMEOUT s (requested $2, max_timeout=$wsp_max) leaves a pretimeout below 2 s, too short to let a bark happen and keep the bite away"
        return 1
    fi
    WATCHDOG_PLAN_BARK_MS=$(((WATCHDOG_PLAN_TIMEOUT - WATCHDOG_PLAN_PRETIMEOUT) * 1000))
    wsp_slack=$((WATCHDOG_PLAN_PRETIMEOUT * 500))
    [ "$wsp_slack" -le 3000 ] || wsp_slack=3000
    WATCHDOG_PLAN_WAIT_MS=$((WATCHDOG_PLAN_BARK_MS + wsp_slack))
    return 0
}

# watchdog_set_reply_check <name> <value>
# Judge the WATCHDOG_SESSION_REPLY of "set <name> <value>" (name timeout or
# pretimeout) that was expected to be accepted: the ioctl returned <value>
# (WDIOC_SETTIMEOUT writes the timeout back), WDIOC_GET<NAME> and the sysfs
# <name> attribute read <value>, the state attribute reads active, and the
# WDIOC_GETTIMELEFT and sysfs timeleft values are numbers not above the
# timeout in force. After a timeout change, which pings the watchdog, the
# timeleft must also be at least the new timeout - 1 (one second of
# rounding), so a timeout that the hardware did not take is caught.
# Sets WATCHDOG_CHECK_REASON. Returns 0 when every check holds, 1 otherwise.
# shellcheck disable=SC2317,SC2034 # WATCHDOG_CHECK_REASON is output for the caller.
watchdog_set_reply_check() {
    wsrc_r=$WATCHDOG_SESSION_REPLY
    WATCHDOG_CHECK_REASON=""
    case "$wsrc_r" in
        OK*) ;;
        *)
            WATCHDOG_CHECK_REASON="set $1 $2 was refused: $wsrc_r"
            return 1
            ;;
    esac
    wsrc_to=$(watchdog_session_field ioctl_timeout "$wsrc_r") || wsrc_to=""
    for wsrc_key in returned "$1" "sysfs_$1"; do
        [ "$wsrc_key" = returned ] && [ "$1" != timeout ] && continue
        wsrc_v=$(watchdog_session_field "$wsrc_key" "$wsrc_r") || wsrc_v=missing
        [ "$wsrc_v" = "$2" ] ||
            WATCHDOG_CHECK_REASON="${WATCHDOG_CHECK_REASON:+$WATCHDOG_CHECK_REASON; }$wsrc_key=$wsrc_v, expected $2"
    done
    wsrc_state=$(watchdog_session_field sysfs_state "$wsrc_r") || wsrc_state=missing
    [ "$wsrc_state" = active ] ||
        WATCHDOG_CHECK_REASON="${WATCHDOG_CHECK_REASON:+$WATCHDOG_CHECK_REASON; }sysfs state=$wsrc_state, expected active"
    for wsrc_key in ioctl_timeleft sysfs_timeleft; do
        wsrc_v=$(watchdog_session_field "$wsrc_key" "$wsrc_r") || continue
        if ! is_unsigned_number "$wsrc_v" || ! is_unsigned_number "$wsrc_to"; then
            WATCHDOG_CHECK_REASON="${WATCHDOG_CHECK_REASON:+$WATCHDOG_CHECK_REASON; }$wsrc_key='$wsrc_v' with timeout '$wsrc_to' not numbers"
        elif [ "$wsrc_v" -gt "$wsrc_to" ]; then
            WATCHDOG_CHECK_REASON="${WATCHDOG_CHECK_REASON:+$WATCHDOG_CHECK_REASON; }$wsrc_key=$wsrc_v above timeout=$wsrc_to"
        elif [ "$1" = timeout ] && [ "$2" -ge 2 ] && [ "$wsrc_v" -lt $(($2 - 1)) ]; then
            WATCHDOG_CHECK_REASON="${WATCHDOG_CHECK_REASON:+$WATCHDOG_CHECK_REASON; }$wsrc_key=$wsrc_v right after the timeout was set to $2 (and pinged), expected at least $(($2 - 1))"
        fi
    done
    [ -z "$WATCHDOG_CHECK_REASON" ]
}

# watchdog_reject_reply_check <name> <value> <errno-name> <unchanged-value>
# Judge the WATCHDOG_SESSION_REPLY of "set <name> <value>" that the watchdog
# core must refuse: an ERR reply with <errno-name> (EINVAL for a value
# outside the limits, EOPNOTSUPP without the capability) and WDIOC_GET<NAME>
# and, when present, the sysfs attribute still reading <unchanged-value>.
# Sets WATCHDOG_CHECK_REASON. Returns 0 when it holds, 1 otherwise.
# shellcheck disable=SC2317,SC2034 # WATCHDOG_CHECK_REASON is output for the caller.
watchdog_reject_reply_check() {
    wrrc_r=$WATCHDOG_SESSION_REPLY
    WATCHDOG_CHECK_REASON=""
    case "$wrrc_r" in
        ERR*) ;;
        *)
            WATCHDOG_CHECK_REASON="set $1 $2 was accepted, expected $3: $wrrc_r"
            return 1
            ;;
    esac
    wrrc_e=$(watchdog_session_field errno "$wrrc_r") || wrrc_e=missing
    [ "$wrrc_e" = "$3" ] ||
        WATCHDOG_CHECK_REASON="set $1 $2 failed with $wrrc_e, expected $3"
    for wrrc_key in "$1" "sysfs_$1"; do
        wrrc_v=$(watchdog_session_field "$wrrc_key" "$wrrc_r") || continue
        [ "$wrrc_v" = "$4" ] ||
            WATCHDOG_CHECK_REASON="${WATCHDOG_CHECK_REASON:+$WATCHDOG_CHECK_REASON; }$wrrc_key=$wrrc_v after the refused set, expected it unchanged at $4"
    done
    [ -z "$WATCHDOG_CHECK_REASON" ]
}

# watchdog_timeout_values <min> <max> [typical]...
# Print, ascending and once each, the timeouts to set: every value from
# <min> to <max> when the range has at most 64 values, otherwise <min>,
# <min>+1, <max>-1, <max>, max/2 and each [typical] value inside the range.
# shellcheck disable=SC2317
watchdog_timeout_values() {
    wtv_min=$1
    wtv_max=$2
    shift 2
    if [ $((wtv_max - wtv_min)) -lt 64 ]; then
        awk -v a="$wtv_min" -v b="$wtv_max" 'BEGIN { for (i = a; i <= b; i++) print i }'
        return 0
    fi
    for wtv_v in "$wtv_min" $((wtv_min + 1)) $((wtv_max / 2)) $((wtv_max - 1)) "$wtv_max" "$@"; do
        [ "$wtv_v" -ge "$wtv_min" ] && [ "$wtv_v" -le "$wtv_max" ] && printf '%s\n' "$wtv_v"
    done | sort -n -u
}

# watchdog_bark_session_open <sysfs-dir> <work-dir> <release-systemd 0|1> <timeout> <pretimeout> [bark 0|1]
# Prepare a watchdog for a test that runs it armed and, with [bark] 1 (the
# default), lets its pretimeout (bark) happen: the character device and the
# sysfs contract are checked (watchdog_sysfs_attrs_valid), nowayout must be
# 0, the watchdog must have a hardware pretimeout (watchdog_pretimeout_capable),
# the pretimeout governor is switched to noop and read back
# (watchdog_governor_select_noop), the timeout and pretimeout are fitted to
# the limits (watchdog_stage_plan), the device is opened in a session
# (watchdog_session_acquire) and both are set and checked
# (watchdog_set_reply_check). With [bark] 0 a watchdog without a pretimeout
# is armed with its timeout alone and the governor is left alone. Register
# watchdog_session_cleanup first. Sets WATCHDOG_NODE, WATCHDOG_BARK_TIMEOUT,
# _PRETIMEOUT (0 without one), _MS (expected bark delay), _WAIT_MS,
# _SAVED_TIMEOUT, _SAVED_PRETIMEOUT, WATCHDOG_BARK_CAPABLE (1 when a bark
# can be let happen) and WATCHDOG_BARK_REASON. Returns 0 when armed; 2 when
# the test does not apply (nowayout=1, no pretimeout with [bark] 1, no
# governor ABI in a kernel without CONFIG_WATCHDOG_PRETIMEOUT_GOV, another
# holder); 1 when a step failed.
# shellcheck disable=SC2317,SC2034 # The WATCHDOG_* values are output for the caller.
watchdog_bark_session_open() {
    wbso_name="${1##*/}"
    wbso_bark="${6:-1}"
    WATCHDOG_BARK_REASON=""
    WATCHDOG_BARK_CAPABLE=0
    if ! WATCHDOG_NODE=$(watchdog_provider_node "$1"); then
        WATCHDOG_BARK_REASON="$wbso_name: no character device /dev/$wbso_name, or its identity is unreadable"
        return 1
    fi
    if ! watchdog_sysfs_attrs_valid "$1"; then
        WATCHDOG_BARK_REASON="$wbso_name: sysfs attributes invalid before the test: $WATCHDOG_ATTR_REASON"
        return 1
    fi
    log_info "$wbso_name: node=$WATCHDOG_NODE $(watchdog_invariant_attrs "$1") $WATCHDOG_MUTABLE_VALUES"
    if [ "$(kernel_attribute_value "$1/nowayout")" = 1 ]; then
        WATCHDOG_BARK_REASON="$wbso_name: nowayout=1 (CONFIG_WATCHDOG_NOWAYOUT=$(kernel_config_state CONFIG_WATCHDOG_NOWAYOUT 2>/dev/null || printf 'unknown')), a magic close cannot stop it once opened, so $WATCHDOG_NODE is not opened"
        return 2
    fi
    watchdog_pretimeout_capable "$1"
    case $? in
        0) WATCHDOG_BARK_CAPABLE=1 ;;
        1)
            WATCHDOG_BARK_REASON=$WATCHDOG_PRETIMEOUT_REASON
            return 1
            ;;
        *)
            if [ "$wbso_bark" = 1 ]; then
                WATCHDOG_BARK_REASON="$WATCHDOG_PRETIMEOUT_REASON, so no bark can be let happen"
                return 2
            fi
            log_info "$WATCHDOG_PRETIMEOUT_REASON: armed with its timeout alone, the bark checks do not apply"
            ;;
    esac
    if [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ]; then
        watchdog_governor_select_noop "$1" "$2/governor.err"
        case $? in
            0) ;;
            2)
                wbso_cfg=$(kernel_config_state CONFIG_WATCHDOG_PRETIMEOUT_GOV 2>/dev/null) || wbso_cfg=""
                WATCHDOG_BARK_REASON="$wbso_name: $WATCHDOG_GOVERNOR_REASON"
                # The governor ABI is part of a kernel built with the option.
                [ "$wbso_cfg" = y ] && return 1
                return 2
                ;;
            *)
                WATCHDOG_BARK_REASON="$wbso_name: selecting the noop pretimeout governor failed, nothing armed: $WATCHDOG_GOVERNOR_REASON"
                return 1
                ;;
        esac
        if ! watchdog_stage_plan "$1" "$4" "$5"; then
            WATCHDOG_BARK_REASON="$wbso_name: $WATCHDOG_PLAN_REASON"
            return 1
        fi
    else
        WATCHDOG_PLAN_TIMEOUT=$4
        wbso_max=$(kernel_attribute_value "$1/max_timeout")
        [ "$wbso_max" -eq 0 ] || [ "$WATCHDOG_PLAN_TIMEOUT" -le "$wbso_max" ] || WATCHDOG_PLAN_TIMEOUT=$wbso_max
        WATCHDOG_PLAN_PRETIMEOUT=0
        WATCHDOG_PLAN_BARK_MS=0
        WATCHDOG_PLAN_WAIT_MS=0
    fi
    WATCHDOG_BARK_TIMEOUT=$WATCHDOG_PLAN_TIMEOUT
    WATCHDOG_BARK_PRETIMEOUT=$WATCHDOG_PLAN_PRETIMEOUT
    WATCHDOG_BARK_MS=$WATCHDOG_PLAN_BARK_MS
    WATCHDOG_BARK_WAIT_MS=$WATCHDOG_PLAN_WAIT_MS
    WATCHDOG_BARK_SAVED_TIMEOUT=$(kernel_attribute_value "$1/timeout")
    WATCHDOG_BARK_SAVED_PRETIMEOUT=$(kernel_attribute_value "$1/pretimeout" 2>/dev/null) || WATCHDOG_BARK_SAVED_PRETIMEOUT=0
    log_info "$wbso_name: plan timeout=$WATCHDOG_BARK_TIMEOUT pretimeout=$WATCHDOG_BARK_PRETIMEOUT bark after ${WATCHDOG_BARK_MS} ms, bark wait ${WATCHDOG_BARK_WAIT_MS} ms (requested $4/$5; saved $WATCHDOG_BARK_SAVED_TIMEOUT/$WATCHDOG_BARK_SAVED_PRETIMEOUT)"
    watchdog_session_acquire "$1" "$WATCHDOG_NODE" "$2" "$3"
    case $? in
        0) ;;
        2)
            WATCHDOG_BARK_REASON="$wbso_name: $WATCHDOG_ACQUIRE_REASON"
            [ "$3" = 1 ] || WATCHDOG_BARK_REASON="$WATCHDOG_BARK_REASON; --release-systemd 1 (YAML RELEASE_SYSTEMD) hands a PID 1 systemd hold over to the test"
            return 2
            ;;
        *)
            WATCHDOG_BARK_REASON="$wbso_name: $WATCHDOG_ACQUIRE_REASON"
            return 1
            ;;
    esac
    # The pretimeout goes to 0 first, so no intermediate timeout puts the
    # bark at or before the keepalive.
    if [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ]; then
        watchdog_session_cmd set pretimeout 0
        if ! watchdog_set_reply_check pretimeout 0; then
            WATCHDOG_BARK_REASON="$wbso_name: $WATCHDOG_CHECK_REASON"
            return 1
        fi
    fi
    watchdog_session_cmd set timeout "$WATCHDOG_BARK_TIMEOUT"
    if ! watchdog_set_reply_check timeout "$WATCHDOG_BARK_TIMEOUT"; then
        WATCHDOG_BARK_REASON="$wbso_name: $WATCHDOG_CHECK_REASON"
        return 1
    fi
    if [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ]; then
        watchdog_session_cmd set pretimeout "$WATCHDOG_BARK_PRETIMEOUT"
        if ! watchdog_set_reply_check pretimeout "$WATCHDOG_BARK_PRETIMEOUT"; then
            WATCHDOG_BARK_REASON="$wbso_name: $WATCHDOG_CHECK_REASON"
            return 1
        fi
    fi
    return 0
}

# watchdog_bark_session_close <sysfs-dir>
# End a watchdog_bark_session_open session: set the saved timeout and
# pretimeout back (pretimeout 0 first), stop the watchdog with the magic
# close and check that state reads inactive. The governor and the systemd
# hold are restored by watchdog_session_cleanup. Sets WATCHDOG_BARK_REASON.
# Returns 0 when all of it held, 1 otherwise.
# shellcheck disable=SC2317,SC2034 # WATCHDOG_BARK_REASON is output for the caller.
watchdog_bark_session_close() {
    WATCHDOG_BARK_REASON=""
    if [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ]; then
        watchdog_session_cmd set pretimeout 0 ||
            WATCHDOG_BARK_REASON="pretimeout 0 refused: $WATCHDOG_SESSION_REPLY"
    fi
    watchdog_session_cmd set timeout "$WATCHDOG_BARK_SAVED_TIMEOUT" ||
        WATCHDOG_BARK_REASON="${WATCHDOG_BARK_REASON:+$WATCHDOG_BARK_REASON; }timeout $WATCHDOG_BARK_SAVED_TIMEOUT not restored: $WATCHDOG_SESSION_REPLY"
    if [ "$WATCHDOG_BARK_CAPABLE" -eq 1 ]; then
        watchdog_session_cmd set pretimeout "$WATCHDOG_BARK_SAVED_PRETIMEOUT" ||
            WATCHDOG_BARK_REASON="${WATCHDOG_BARK_REASON:+$WATCHDOG_BARK_REASON; }pretimeout $WATCHDOG_BARK_SAVED_PRETIMEOUT not restored: $WATCHDOG_SESSION_REPLY"
    fi
    watchdog_session_stop ||
        WATCHDOG_BARK_REASON="${WATCHDOG_BARK_REASON:+$WATCHDOG_BARK_REASON; }$WATCHDOG_SESSION_REASON"
    wbsc_state=$(kernel_attribute_value "$1/state" 2>/dev/null) || wbsc_state=unreadable
    log_info "${1##*/} after magic close: state=$wbsc_state timeout=$(kernel_attribute_value "$1/timeout") pretimeout=$(kernel_attribute_value "$1/pretimeout" 2>/dev/null || printf 'none')"
    [ "$wbsc_state" = inactive ] ||
        WATCHDOG_BARK_REASON="${WATCHDOG_BARK_REASON:+$WATCHDOG_BARK_REASON; }state='$wbsc_state' after the magic close, expected inactive"
    [ -z "$WATCHDOG_BARK_REASON" ]
}

# watchdog_bark_dmesg <count>
# Log the last <count> "pretimeout event" lines of the kernel log, the
# evidence of the noop governor, with their kernel timestamps.
# shellcheck disable=SC2317
watchdog_bark_dmesg() {
    wbd_lines=$(dmesg 2>/dev/null | grep 'pretimeout event' | tail -n "$1")
    log_info "Kernel log pretimeout events (last $1): ${wbd_lines:-none}"
}
