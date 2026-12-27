#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# lib_systemctl_unit.sh - helpers for the Systemctl_Enable_Disable_* suites.
#
# The helpers create uniquely named, test-owned service units, drive
# "systemctl enable/disable/mask/unmask" with a bounded deadline per call and
# compare is-enabled, ActiveState/SubState and the wants/ symlink state with
# the expected values. Every call, its exit status and its output are printed
# to the console. Needs functestlib.sh to be sourced first.
#
# Test hook: SCU_ETC_DIR and SCU_RUN_DIR redirect the unit directories and
# SCU_HOST_TEST=1 skips the PID 1 and root checks. They exist for the host
# fixture, which drives the helpers with a stub systemctl.

# shellcheck disable=SC2034 # SCU_* values are this sourced library's public outputs.
SCU_ETC_DIR="${SCU_ETC_DIR:-/etc/systemd/system}"
SCU_RUN_DIR="${SCU_RUN_DIR:-/run/systemd/system}"
SCU_CTL_TIMEOUT="${SCU_CTL_TIMEOUT:-20}"
SCU_UNITS=""
SCU_UNIT=""
SCU_UNIT_SEQ=0
SCU_OUT=""
SCU_LOG=""
SCU_WORK=""
SCU_RC=0
SCU_TIMED_OUT=0
SCU_SKIP_REASON=""
SCU_ETC_WRITABLE=0
SCU_UNIT_DIR=""
SCU_SCOPE=""
SCU_ENABLED_STATE=enabled
SCU_CTL_MS=0
SCU_STAT_N=0
SCU_STAT_MIN=0
SCU_STAT_MED=0
SCU_STAT_MAX=0

# scu_setup <work-dir> <ctl-timeout-seconds>
# Create the evidence directory and select the bounded deadline of each call.
scu_setup() {
    SCU_WORK="$1"
    case "$2" in
        ''|*[!0-9]*|0*) return 2 ;;
    esac
    SCU_CTL_TIMEOUT="$2"
    # Short polls so that a call of a few ms is not held for a whole second
    # (the helper keeps one-second polls when sleep has no fractions).
    BOUNDED_TIMEOUT_POLL_INTERVAL="${BOUNDED_TIMEOUT_POLL_INTERVAL:-0.05}"
    export BOUNDED_TIMEOUT_POLL_INTERVAL
    mkdir -p "$SCU_WORK" || return 1
    SCU_OUT="$SCU_WORK/last_systemctl.out"
    SCU_LOG="$SCU_WORK/systemctl_calls.log"
    : > "$SCU_LOG" || return 1
    : > "$SCU_OUT" || return 1
    return 0
}

# scu_uint_ok <value> <min> <max>: succeed for a decimal integer in range.
scu_uint_ok() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 9 ] || return 1
    [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

# scu_dir_writable <dir>: succeed when a file can be created in <dir>.
scu_dir_writable() {
    sdw_probe="$1/.qcom-testkit-probe.$$"
    if ( : > "$sdw_probe" ) 2>/dev/null; then
        rm -f "${sdw_probe:?}"
        return 0
    fi
    return 1
}

# scu_preflight
# Sets SCU_SKIP_REASON and fails when the suite does not apply. Records whether
# the persistent unit directory is writable in SCU_ETC_WRITABLE and picks the
# directory that receives the test unit in SCU_UNIT_DIR. SCU_SCOPE (empty or
# --runtime) and SCU_ENABLED_STATE give the enable scope the cycles use.
scu_preflight() {
    SCU_SKIP_REASON=""
    if [ "${SCU_HOST_TEST:-0}" != 1 ]; then
        if ! systemd_service_is_applicable; then
            SCU_SKIP_REASON="$SYSTEMD_SERVICE_APPLICABILITY_REASON"
            return 1
        fi
        if [ "$(id -u 2>/dev/null)" != 0 ]; then
            SCU_SKIP_REASON="root is required to change unit enablement (uid $(id -u 2>/dev/null))"
            return 1
        fi
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        SCU_SKIP_REASON="systemctl is not installed on the DUT"
        return 1
    fi
    if ! mkdir -p "$SCU_RUN_DIR" 2>/dev/null || ! scu_dir_writable "$SCU_RUN_DIR"; then
        SCU_SKIP_REASON="$SCU_RUN_DIR is not writable, runtime units cannot be created"
        return 1
    fi
    if [ -d "$SCU_ETC_DIR" ] && scu_dir_writable "$SCU_ETC_DIR"; then
        SCU_ETC_WRITABLE=1
        SCU_UNIT_DIR="$SCU_ETC_DIR"
        SCU_SCOPE=""
        SCU_ENABLED_STATE=enabled
    else
        # enable writes its links next to the unit's scope: with a read-only
        # /etc the cycles run in the runtime scope (links under /run).
        SCU_ETC_WRITABLE=0
        SCU_UNIT_DIR="$SCU_RUN_DIR"
        SCU_SCOPE="--runtime"
        SCU_ENABLED_STATE=enabled-runtime
    fi
    log_info "Unit directories: persistent=$SCU_ETC_DIR (writable=$SCU_ETC_WRITABLE) runtime=$SCU_RUN_DIR; test unit directory=$SCU_UNIT_DIR; enable scope: ${SCU_SCOPE:-persistent} (expected is-enabled $SCU_ENABLED_STATE)"
    return 0
}

# scu_oneline: the last systemctl output as one bounded line.
scu_oneline() {
    tr '\n' ' ' < "$SCU_OUT" 2>/dev/null | cut -c1-240
}

# scu_ctl <systemctl args...>
# Run systemctl with the per-call deadline. Sets SCU_RC, SCU_TIMED_OUT, SCU_CTL_MS (duration) and
# leaves the combined output in $SCU_OUT. Call it directly, never in $(...).
scu_ctl() {
    BOUNDED_TIMEOUT_EXPIRED=0
    monotonic_ms_now
    sc_t0=$MONOTONIC_MS
    run_with_bounded_timeout "$SCU_CTL_TIMEOUT" systemctl --no-pager "$@" > "$SCU_OUT" 2>&1
    SCU_RC=$?
    monotonic_ms_now
    SCU_CTL_MS=$((MONOTONIC_MS - sc_t0))
    SCU_TIMED_OUT=${BOUNDED_TIMEOUT_EXPIRED:-0}
    {
        printf '$ systemctl %s (rc=%s timed_out=%s)\n' "$*" "$SCU_RC" "$SCU_TIMED_OUT"
        cat "$SCU_OUT"
    } >> "$SCU_LOG" 2>/dev/null
    log_info "systemctl $* -> rc=$SCU_RC timed_out=$SCU_TIMED_OUT out='$(scu_oneline)'"
    return "$SCU_RC"
}

# scu_new_unit <tag>
# Reserve a unique test-owned unit name in SCU_UNIT and register it for cleanup.
scu_new_unit() {
    SCU_UNIT_SEQ=$((SCU_UNIT_SEQ + 1))
    SCU_UNIT="qcom-linux-testkit-$1-$$-$SCU_UNIT_SEQ.service"
    SCU_UNITS="$SCU_UNITS $SCU_UNIT"
}

# scu_write_unit <unit> <dir> <install|static>
# Write a Type=simple sleep unit. "install" carries [Install] WantedBy=
# multi-user.target, "static" has no [Install] section.
scu_write_unit() {
    swu_sleep=$(command -v sleep 2>/dev/null)
    [ -n "$swu_sleep" ] || swu_sleep=/bin/sleep
    {
        printf '[Unit]\nDescription=qcom-linux-testkit systemctl enable/disable test unit\n\n'
        printf '[Service]\nType=simple\nExecStart=%s 3600\n' "$swu_sleep"
        if [ "$3" = install ]; then
            printf '\n[Install]\nWantedBy=multi-user.target\n'
        fi
    } > "$2/$1" || return 1
    return 0
}

# scu_create_unit <unit> <dir> <install|static>
# Write the unit and daemon-reload; the unit must be loadable afterwards.
scu_create_unit() {
    if ! scu_write_unit "$1" "$2" "$3"; then
        test_result_record FAIL "cannot write $2/$1"
        return 1
    fi
    if ! scu_ctl daemon-reload || [ "$SCU_TIMED_OUT" -eq 1 ]; then
        test_result_record FAIL "daemon-reload after creating $2/$1 failed (rc=$SCU_RC timed_out=$SCU_TIMED_OUT): $(scu_oneline)"
        return 1
    fi
    log_info "Created $3 unit $2/$1"
    return 0
}

# scu_link_path <unit> <dir>: the multi-user.target.wants entry of <unit>.
scu_link_path() {
    printf '%s/multi-user.target.wants/%s\n' "$2" "$1"
}

# scu_check_rc <label> <ok|fail|any>
# Evaluate the last scu_ctl. Records FAIL on a timeout or an rc that does not
# match the expectation.
scu_check_rc() {
    scr_label="$1"
    scr_expect="$2"
    if [ "$SCU_TIMED_OUT" -eq 1 ]; then
        test_result_record FAIL "$scr_label: systemctl exceeded its ${SCU_CTL_TIMEOUT}s deadline"
        return 1
    fi
    case "$scr_expect" in
        ok)
            if [ "$SCU_RC" -ne 0 ]; then
                test_result_record FAIL "$scr_label: systemctl failed rc=$SCU_RC: $(scu_oneline)"
                return 1
            fi
            ;;
        fail)
            if [ "$SCU_RC" -eq 0 ]; then
                test_result_record FAIL "$scr_label: systemctl succeeded (rc=0) but was expected to be refused: $(scu_oneline)"
                return 1
            fi
            ;;
    esac
    return 0
}

# scu_expect_enabled <unit> <expected-state> <label>
# is-enabled prints the state on stdout and returns non-zero for several valid
# states, so only the printed first line is compared.
scu_expect_enabled() {
    see_unit="$1"
    scu_ctl is-enabled "$see_unit"
    if [ "$SCU_TIMED_OUT" -eq 1 ]; then
        test_result_record FAIL "$3: is-enabled $see_unit exceeded its ${SCU_CTL_TIMEOUT}s deadline"
        return 1
    fi
    see_got=$(head -n 1 "$SCU_OUT" 2>/dev/null)
    if [ "$see_got" != "$2" ]; then
        test_result_record FAIL "$3: is-enabled $see_unit = '$see_got', expected '$2' (rc=$SCU_RC)"
        return 1
    fi
    test_result_record PASS "$3: is-enabled $see_unit = $2"
    return 0
}

# scu_expect_active <unit> <ActiveState> <SubState> <label>
scu_expect_active() {
    sea_unit="$1"
    scu_ctl show "$sea_unit" --property=LoadState --property=ActiveState --property=SubState
    if [ "$SCU_TIMED_OUT" -eq 1 ] || [ "$SCU_RC" -ne 0 ]; then
        test_result_record FAIL "$4: systemctl show $sea_unit failed rc=$SCU_RC timed_out=$SCU_TIMED_OUT"
        return 1
    fi
    sea_active=$(sed -n 's/^ActiveState=//p' "$SCU_OUT" | head -n 1)
    sea_sub=$(sed -n 's/^SubState=//p' "$SCU_OUT" | head -n 1)
    if [ "$sea_active" != "$2" ] || [ "$sea_sub" != "$3" ]; then
        test_result_record FAIL "$4: $sea_unit ActiveState=$sea_active SubState=$sea_sub, expected $2/$3"
        return 1
    fi
    test_result_record PASS "$4: $sea_unit is $2/$3"
    return 0
}

# scu_expect_load <unit> <LoadState> <label>
scu_expect_load() {
    scu_ctl show "$1" --property=LoadState
    sel_got=$(sed -n 's/^LoadState=//p' "$SCU_OUT" | head -n 1)
    if [ "$sel_got" != "$2" ]; then
        test_result_record FAIL "$3: $1 LoadState='$sel_got', expected '$2'"
        return 1
    fi
    test_result_record PASS "$3: $1 LoadState=$2"
    return 0
}

# scu_expect_link <unit> <dir> <present|absent> <label>
# present: multi-user.target.wants/<unit> is a symlink resolving to the unit
# file that was created. absent: neither a link nor a file is there.
scu_expect_link() {
    sxl_path=$(scu_link_path "$1" "$2")
    case "$3" in
        present)
            if [ ! -L "$sxl_path" ]; then
                test_result_record FAIL "$4: $sxl_path is not a symlink (ls: $(ls -ld "$sxl_path" 2>&1))"
                return 1
            fi
            sxl_target=$(readlink -f "$sxl_path" 2>/dev/null)
            sxl_want=$(readlink -f "$SCU_UNIT_DIR/$1" 2>/dev/null)
            if [ -z "$sxl_target" ] || [ "$sxl_target" != "$sxl_want" ]; then
                test_result_record FAIL "$4: $sxl_path resolves to '$sxl_target', expected '$sxl_want'"
                return 1
            fi
            test_result_record PASS "$4: $sxl_path -> $sxl_target"
            ;;
        absent)
            if [ -e "$sxl_path" ] || [ -L "$sxl_path" ]; then
                test_result_record FAIL "$4: $sxl_path still exists: $(ls -ld "$sxl_path" 2>&1)"
                return 1
            fi
            test_result_record PASS "$4: $sxl_path is absent"
            ;;
    esac
    return 0
}

# scu_cleanup
# Idempotent restoration of everything the suite created: stop, disable (both
# scopes), unmask, remove unit files and links, daemon-reload. A unit that is
# already gone counts as clean. Fails only when test-owned files remain.
scu_cleanup() {
    [ -n "$SCU_UNITS" ] || return 0
    command -v systemctl >/dev/null 2>&1 || return 0
    sc_left=0
    for sc_unit in $SCU_UNITS; do
        scu_ctl disable --now "$sc_unit" >/dev/null 2>&1
        scu_ctl disable --runtime "$sc_unit" >/dev/null 2>&1
        scu_ctl stop "$sc_unit" >/dev/null 2>&1
        scu_ctl unmask "$sc_unit" >/dev/null 2>&1
        scu_ctl unmask --runtime "$sc_unit" >/dev/null 2>&1
        for sc_dir in "$SCU_ETC_DIR" "$SCU_RUN_DIR"; do
            rm -f "${sc_dir:?}/${sc_unit:?}" "${sc_dir:?}/multi-user.target.wants/${sc_unit:?}" 2>/dev/null
            if [ -e "$sc_dir/$sc_unit" ] || [ -L "$sc_dir/$sc_unit" ] ||
               [ -L "$sc_dir/multi-user.target.wants/$sc_unit" ]; then
                log_fail "cleanup: $sc_dir still holds state for $sc_unit"
                sc_left=1
            fi
        done
    done
    scu_ctl daemon-reload >/dev/null 2>&1
    for sc_unit in $SCU_UNITS; do
        scu_ctl reset-failed "$sc_unit" >/dev/null 2>&1
    done
    SCU_UNITS=""
    [ "$sc_left" -eq 0 ]
}

# scu_stop_unit <unit> <label>: stop must succeed.
scu_stop_unit() {
    scu_ctl stop "$1"
    scu_check_rc "$2" ok
}

# scu_stats <file-with-one-number-per-line>
# Sets SCU_STAT_N/MIN/MED/MAX.
scu_stats() {
    ss_line=$(sort -n "$1" 2>/dev/null | awk '{a[NR]=$1} END{ if (NR==0) {print "0 0 0 0"; exit} if (NR%2) m=a[(NR+1)/2]; else m=(a[NR/2]+a[NR/2+1])/2; printf "%d %s %s %s\n", NR, a[1], m, a[NR] }')
    IFS=' ' read -r SCU_STAT_N SCU_STAT_MIN SCU_STAT_MED SCU_STAT_MAX <<EOF
$ss_line
EOF
}

# scu_pid1_fds: number of open descriptors of PID 1, empty when unreadable.
scu_pid1_fds() {
    [ -d /proc/1/fd ] || return 1
    spf_n=0
    for spf_fd in /proc/1/fd/*; do
        [ -e "$spf_fd" ] || [ -L "$spf_fd" ] || continue
        spf_n=$((spf_n + 1))
    done
    printf '%s\n' "$spf_n"
}

# scu_cycle_once <tag>: one full enable/--now/disable/--now round trip with
# every state verified; sets SCU_CYCLE_FAIL to the first mismatch (empty = ok).
# Uses the unit named in SCU_UNIT, which must exist in SCU_UNIT_DIR.
scu_cycle_once() {
    SCU_CYCLE_FAIL=""
    scc_unit="$SCU_UNIT"
    scc_before=${TEST_RESULT_FAIL_COUNT:-0}
    scu_ctl enable ${SCU_SCOPE:+"$SCU_SCOPE"} "$scc_unit"
    scu_check_rc "[$1] enable" ok
    scu_expect_enabled "$scc_unit" "$SCU_ENABLED_STATE" "[$1] enable"
    scu_expect_link "$scc_unit" "$SCU_UNIT_DIR" present "[$1] enable"
    scu_ctl disable ${SCU_SCOPE:+"$SCU_SCOPE"} "$scc_unit"
    scu_check_rc "[$1] disable" ok
    scu_expect_enabled "$scc_unit" disabled "[$1] disable"
    scu_expect_link "$scc_unit" "$SCU_UNIT_DIR" absent "[$1] disable"
    scu_ctl enable ${SCU_SCOPE:+"$SCU_SCOPE"} --now "$scc_unit"
    scu_check_rc "[$1] enable --now" ok
    scu_expect_active "$scc_unit" active running "[$1] enable --now"
    scu_ctl disable ${SCU_SCOPE:+"$SCU_SCOPE"} --now "$scc_unit"
    scu_check_rc "[$1] disable --now" ok
    scu_expect_enabled "$scc_unit" disabled "[$1] disable --now"
    scu_expect_active "$scc_unit" inactive dead "[$1] disable --now"
    scu_ctl enable --runtime "$scc_unit"
    scu_check_rc "[$1] enable --runtime" ok
    scu_expect_enabled "$scc_unit" enabled-runtime "[$1] enable --runtime"
    scu_ctl disable --runtime "$scc_unit"
    scu_check_rc "[$1] disable --runtime" ok
    scu_expect_enabled "$scc_unit" disabled "[$1] disable --runtime"
    if [ "${TEST_RESULT_FAIL_COUNT:-0}" -ne "$scc_before" ]; then
        SCU_CYCLE_FAIL="$TEST_RESULT_FIRST_FAIL"
        return 1
    fi
    return 0
}
