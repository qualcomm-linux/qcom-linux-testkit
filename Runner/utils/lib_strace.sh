#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared helpers for the System/Strace_* suites. Source after functestlib.sh.
# Every helper prints what it did to stdout so a LAVA log alone explains a
# FAIL. Durations use get_monotonic_seconds/get_monotonic_ms (FF19).

STRACE_BIN=""
STRACE_REASON=""
STRACE_SLEEPER_PID=""

# Sleep a short, fractional time when supported, else one second.
strace_nap() {
    sleep 0.2 2>/dev/null || sleep 1
}

# strace_pid_alive PID: true for a live, non-zombie process.
strace_pid_alive() {
    spa_pid=$1
    [ -n "$spa_pid" ] || return 1
    if [ -r "/proc/$spa_pid/status" ]; then
        spa_state=$(awk '/^State:/ { print $2; exit }' "/proc/$spa_pid/status" 2>/dev/null)
        case "$spa_state" in
            ''|Z|X) return 1 ;;
        esac
        return 0
    fi
    kill -0 "$spa_pid" 2>/dev/null
}

# strace_tracer_pid PID: print TracerPid of PID (0 when none, "?" if unknown).
strace_tracer_pid() {
    stp_val=$(awk '/^TracerPid:/ { print $2; exit }' "/proc/$1/status" 2>/dev/null)
    printf '%s\n' "${stp_val:-?}"
}

# strace_dump LABEL FILE [LINES]: print the head of a file to the console.
strace_dump() {
    sd_max=${3:-15}
    [ -r "$2" ] || { log_info "[$1] (no file $2)"; return 0; }
    sd_total=$(awk 'END { print NR }' "$2" 2>/dev/null)
    log_info "[$1] $2 lines=${sd_total:-0} (first $sd_max shown)"
    sed -n "1,${sd_max}p" "$2" 2>/dev/null | while IFS= read -r sd_line || [ -n "$sd_line" ]; do
        log_info "[$1] $sd_line"
    done
    return 0
}

# strace_resolve: locate strace, print path and version.
# Returns 0 when found, 1 when absent.
strace_resolve() {
    STRACE_BIN=$(command -v strace 2>/dev/null) || STRACE_BIN=""
    if [ -z "$STRACE_BIN" ] || [ ! -x "$STRACE_BIN" ]; then
        STRACE_BIN=""
        return 1
    fi
    sr_ver=$("$STRACE_BIN" -V 2>&1 | sed -n '1p')
    log_info "strace binary=$STRACE_BIN version=${sr_ver:-unknown}"
    return 0
}

# strace_prereq RUN_DIR REQUIRE: finish SKIP/FAIL when strace is absent or
# cannot trace at all; print the identity of the target otherwise.
strace_prereq() {
    sp_dir=$1
    sp_require=$2
    log_info "target kernel=$(uname -r 2>/dev/null) machine=$(uname -m 2>/dev/null) uid=$(id -u 2>/dev/null)"
    if ! strace_resolve; then
        case "$sp_require" in
            1|true|TRUE|yes|YES)
                test_result_finish FAIL "strace is not installed but this image packages it (packagegroup-qcom-utilities-debug-utils); REQUIRE_STRACE=$sp_require"
                ;;
            *)
                test_result_finish SKIP "strace is not installed on this DUT; set REQUIRE_STRACE=true when the image must ship it"
                ;;
        esac
    fi
    sp_rc=0
    "$STRACE_BIN" -o "$sp_dir/probe.log" -- true >"$sp_dir/probe.out" 2>&1 || sp_rc=$?
    if [ "$sp_rc" -ne 0 ]; then
        strace_dump PROBE-OUT "$sp_dir/probe.out"
        if grep -qiE 'ptrace|Operation not permitted|Permission denied' "$sp_dir/probe.out" 2>/dev/null; then
            test_result_finish SKIP "ptrace is not permitted in this environment (strace -- true exit $sp_rc), see PROBE-OUT lines"
        fi
        test_result_finish FAIL "strace -- true failed with exit $sp_rc, see PROBE-OUT lines"
    fi
    log_info "strace can trace a trivial program (probe exit 0)"
    return 0
}

# strace_attach_allowed: return 0 when attaching to a foreign pid should work,
# 1 with STRACE_REASON set when ptrace_scope or privileges forbid it.
strace_attach_allowed() {
    saa_scope=$(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null) || saa_scope=absent
    saa_uid=$(id -u 2>/dev/null)
    log_info "yama ptrace_scope=$saa_scope uid=$saa_uid"
    case "$saa_scope" in
        3)
            STRACE_REASON="kernel.yama.ptrace_scope=3 forbids every attach"
            return 1
            ;;
        1|2)
            if [ "$saa_uid" != 0 ]; then
                STRACE_REASON="ptrace_scope=$saa_scope and uid=$saa_uid lacks CAP_SYS_PTRACE for a non-child pid"
                return 1
            fi
            ;;
    esac
    return 0
}

# strace_wait_grep FILE REGEX SECONDS: poll FILE for REGEX, bounded.
strace_wait_grep() {
    swg_end=$(( $(get_monotonic_ms) + $3 * 1000 ))
    while :; do
        if [ -r "$1" ] && grep -Eq "$2" "$1" 2>/dev/null; then
            return 0
        fi
        [ "$(get_monotonic_ms)" -lt "$swg_end" ] || return 1
        strace_nap
    done
}

# strace_stop PID: TERM, bounded wait, then KILL. Not-found is already clean.
strace_stop() {
    ss_pid=$1
    [ -n "$ss_pid" ] || return 0
    strace_pid_alive "$ss_pid" || { wait "$ss_pid" 2>/dev/null; return 0; }
    kill -TERM "$ss_pid" 2>/dev/null
    ss_n=0
    while [ "$ss_n" -lt 25 ] && strace_pid_alive "$ss_pid"; do
        strace_nap
        ss_n=$((ss_n + 1))
    done
    if strace_pid_alive "$ss_pid"; then
        kill -KILL "$ss_pid" 2>/dev/null
    fi
    wait "$ss_pid" 2>/dev/null
    return 0
}

# strace_start_sleeper: start a test-owned shell loop that sleeps 1 s per round.
# Sets STRACE_SLEEPER_PID.
strace_start_sleeper() {
    sh -c 'while :; do sleep 1; done' </dev/null >/dev/null 2>&1 &
    STRACE_SLEEPER_PID=$!
    strace_nap
    if ! strace_pid_alive "$STRACE_SLEEPER_PID"; then
        STRACE_REASON="test-owned sleeper pid $STRACE_SLEEPER_PID died at start"
        return 1
    fi
    log_info "sleeper started pid=$STRACE_SLEEPER_PID"
    return 0
}

# strace_stop_sleeper: terminate the sleeper and its sleep child.
strace_stop_sleeper() {
    [ -n "$STRACE_SLEEPER_PID" ] || return 0
    pkill -TERM -P "$STRACE_SLEEPER_PID" 2>/dev/null || true
    strace_stop "$STRACE_SLEEPER_PID"
    STRACE_SLEEPER_PID=""
    return 0
}

# strace_bounded SECONDS OUT ERR CMD...: run CMD in the background with a
# deadline. Returns the exit status of CMD, or 124 on timeout (CMD killed).
strace_bounded() {
    sb_limit=$1
    sb_out=$2
    sb_err=$3
    shift 3
    "$@" </dev/null >"$sb_out" 2>"$sb_err" &
    sb_pid=$!
    sb_end=$(( $(get_monotonic_seconds) + sb_limit ))
    while strace_pid_alive "$sb_pid"; do
        if [ "$(get_monotonic_seconds)" -ge "$sb_end" ]; then
            log_warn "timeout after ${sb_limit}s, killing pid $sb_pid"
            strace_stop "$sb_pid"
            return 124
        fi
        strace_nap
    done
    sb_rc=0
    wait "$sb_pid" || sb_rc=$?
    return "$sb_rc"
}

# strace_token_case DIR TOKEN TIMEOUT: trace "sh -c 'echo TOKEN > FILE'" with
# -f -e trace=execve,openat,write and verify the records. DIR/trace.log and
# DIR/out.txt are kept. Returns 0, or 1 with STRACE_REASON naming the check.
strace_token_case() {
    stc_dir=$1
    stc_token=$2
    stc_limit=${3:-30}
    stc_file="$stc_dir/out.txt"
    stc_log="$stc_dir/trace.log"
    mkdir -p "$stc_dir" || { STRACE_REASON="cannot create $stc_dir"; return 1; }
    rm -f "$stc_file" "$stc_log"
    log_info "cmd: strace -f -s 256 -o $stc_log -e trace=execve,openat,write -- sh -c 'echo $stc_token > $stc_file'"
    stc_rc=0
    strace_bounded "$stc_limit" "$stc_dir/stdout" "$stc_dir/stderr" \
        "$STRACE_BIN" -f -s 256 -o "$stc_log" -e trace=execve,openat,write -- \
        sh -c "echo $stc_token > $stc_file" || stc_rc=$?
    if [ "$stc_rc" -ne 0 ]; then
        STRACE_REASON="strace exit $stc_rc (0 expected) for token $stc_token"
        return 1
    fi
    if ! grep -Eq 'execve\("[^"]*sh"' "$stc_log"; then
        STRACE_REASON="no execve record for sh in $stc_log"
        return 1
    fi
    if ! grep 'openat(' "$stc_log" | grep -F "$stc_file" | grep -q 'O_WRONLY' ||
       ! grep 'openat(' "$stc_log" | grep -F "$stc_file" | grep -q 'O_CREAT'; then
        STRACE_REASON="no openat record of $stc_file with O_WRONLY|O_CREAT in $stc_log"
        return 1
    fi
    if ! grep -E '^([0-9]+ +)?write\(' "$stc_log" | grep -qF "$stc_token"; then
        STRACE_REASON="no write record carrying $stc_token in $stc_log"
        return 1
    fi
    stc_content=$(cat "$stc_file" 2>/dev/null)
    if [ "$stc_content" != "$stc_token" ]; then
        STRACE_REASON="file content '$stc_content' differs from token '$stc_token' (traced program disturbed)"
        return 1
    fi
    return 0
}

# strace_median VALUES...: print the median of integers.
strace_median() {
    printf '%s\n' "$@" | sort -n | awk '{ v[NR] = $1 } END { if (NR == 0) print 0; else print v[int((NR + 1) / 2)] }'
}

# strace_reason: print the reason set by the last failing helper.
strace_reason() {
    printf '%s\n' "$STRACE_REASON"
}

# strace_fd_count: number of open descriptors of this shell.
strace_fd_count() {
    find "/proc/$$/fd" -type l 2>/dev/null | awk 'END { print NR }'
}

# strace_child_count: number of live strace processes that are children of
# this shell (a leak after a finished case).
strace_child_count() {
    scc_n=0
    for scc_d in /proc/[0-9]*; do
        [ -r "$scc_d/comm" ] || continue
        scc_comm=$(cat "$scc_d/comm" 2>/dev/null) || continue
        [ "$scc_comm" = strace ] || continue
        scc_ppid=$(awk '/^PPid:/ { print $2; exit }' "$scc_d/status" 2>/dev/null)
        if [ "$scc_ppid" = "$$" ]; then
            scc_n=$((scc_n + 1))
        fi
    done
    printf '%s\n' "$scc_n"
}

# strace_syscall_set FILE: print the sorted unique syscall names of a trace log.
strace_syscall_set() {
    awk '{ s = $0; sub(/^[0-9]+ +/, "", s); if (match(s, /^[a-z_0-9]+\(/)) print substr(s, 1, RLENGTH - 1) }' "$1" 2>/dev/null | sort -u | tr '\n' ' '
}

# strace_attach_cycle SECONDS DETACH_SECONDS: attach to the running sleeper,
# require a nanosleep record, detach and verify. Return 0 or 1 with
# STRACE_REASON. Uses STRACE_SLEEPER_PID and STRACE_CYCLE_DIR.
strace_attach_cycle() {
    sac_wait=$1
    sac_detach=$2
    sac_log="$STRACE_CYCLE_DIR/attach.log"
    sac_err="$STRACE_CYCLE_DIR/attach.err"
    rm -f "$sac_log" "$sac_err"
    log_info "cmd: strace -f -o $sac_log -p $STRACE_SLEEPER_PID"
    "$STRACE_BIN" -f -o "$sac_log" -p "$STRACE_SLEEPER_PID" </dev/null >/dev/null 2>"$sac_err" &
    sac_pid=$!
    if ! strace_wait_grep "$sac_log" 'nanosleep' "$sac_wait"; then
        STRACE_REASON="no (clock_)nanosleep record within ${sac_wait}s of attaching to pid $STRACE_SLEEPER_PID"
        if strace_pid_alive "$sac_pid"; then
            strace_stop "$sac_pid"
        else
            wait "$sac_pid" 2>/dev/null
            STRACE_REASON="$STRACE_REASON; strace exited early (attach failure)"
        fi
        strace_dump ATTACH-LOG "$sac_log"
        strace_dump ATTACH-ERR "$sac_err"
        return 1
    fi
    sac_tracer=$(strace_tracer_pid "$STRACE_SLEEPER_PID")
    log_info "attached: nanosleep seen, TracerPid=$sac_tracer strace pid=$sac_pid"
    if [ "$sac_tracer" != "$sac_pid" ]; then
        STRACE_REASON="TracerPid of $STRACE_SLEEPER_PID is $sac_tracer while attached, expected strace pid $sac_pid"
        strace_stop "$sac_pid"
        return 1
    fi
    kill -TERM "$sac_pid" 2>/dev/null
    sac_end=$(( $(get_monotonic_seconds) + sac_detach ))
    while strace_pid_alive "$sac_pid"; do
        if [ "$(get_monotonic_seconds)" -ge "$sac_end" ]; then
            STRACE_REASON="strace pid $sac_pid did not exit within ${sac_detach}s of SIGTERM (detach hang)"
            strace_stop "$sac_pid"
            return 1
        fi
        strace_nap
    done
    wait "$sac_pid" 2>/dev/null
    strace_dump ATTACH-ERR "$sac_err" 5
    sac_tracer=$(strace_tracer_pid "$STRACE_SLEEPER_PID")
    if [ "$sac_tracer" != 0 ]; then
        STRACE_REASON="TracerPid of $STRACE_SLEEPER_PID is $sac_tracer after detach, expected 0"
        return 1
    fi
    strace_nap
    strace_nap
    if ! strace_pid_alive "$STRACE_SLEEPER_PID"; then
        STRACE_REASON="sleeper pid $STRACE_SLEEPER_PID died after detach"
        return 1
    fi
    sac_state=$(awk '/^State:/ { print $2; exit }' "/proc/$STRACE_SLEEPER_PID/status" 2>/dev/null)
    case "$sac_state" in
        T|t)
            STRACE_REASON="sleeper pid $STRACE_SLEEPER_PID is stopped (state $sac_state) after detach"
            return 1
            ;;
    esac
    log_info "detached: TracerPid=0 sleeper alive state=$sac_state"
    return 0
}
