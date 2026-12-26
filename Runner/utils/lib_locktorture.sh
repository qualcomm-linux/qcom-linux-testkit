#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared helpers for the locktorture (kernel/locking/locktorture.c) suites.
# Needs functestlib.sh sourced first.

# Signatures of a lock-related kernel problem, matched only when the block or
# line names the locktorture code (FF01).
# Overridable for host tests.
LT_SYS_MODULE=${LT_SYS_MODULE:-/sys/module/locktorture}
LT_MODULE_REGEX='lock_torture|locktorture|torture_(spin|mutex|rw|rtmutex|ww)'
LT_STALL_REGEX='rcu.*(detected stall|self-detected stall)|blocked for more than [0-9]+ seconds|soft lockup'

# lt_detect
# Sets LT_STATE to module (loadable, parameters settable), builtin (parameters
# only settable on the kernel command line) or absent. Returns 0 for module.
lt_detect() {
    LT_STATE=absent
    if command -v modinfo >/dev/null 2>&1 && modinfo locktorture >/dev/null 2>&1; then
        LT_STATE=module
    elif [ -n "$(find "/lib/modules/$(uname -r 2>/dev/null)" -name 'locktorture.ko*' 2>/dev/null | head -n 1)" ]; then
        LT_STATE=module
    elif [ -d "$LT_SYS_MODULE" ] && [ ! -e "$LT_SYS_MODULE/initstate" ]; then
        LT_STATE=builtin
    fi
    [ "$LT_STATE" = module ]
}

# lt_loaded
lt_loaded() {
    [ -e "$LT_SYS_MODULE/initstate" ] || [ -d "$LT_SYS_MODULE/holders" ]
}

# lt_unload
# Remove the module, treating "not loaded" as already clean. Returns 1 when it
# stays loaded.
lt_unload() {
    lt_loaded || return 0
    rmmod locktorture >"${LT_OUT:-/tmp}/rmmod.log" 2>&1 || true
    lt_loaded && return 1
    return 0
}

# lt_uptime_cs
# Uptime in centiseconds from /proc/uptime (0 when unreadable).
lt_uptime_cs() {
    lu_v=$(awk '{ printf "%d", $1 * 100 }' /proc/uptime 2>/dev/null)
    printf '%s\n' "${lu_v:-0}"
}

# lt_default_writers <online-cpu-count>
lt_default_writers() {
    printf '%s\n' $(($1 * 2))
}

# lt_parse_log <kernel-log-file>
# Sets LT_END (SUCCESS, FAILURE, LOCK_HOTPLUG or empty), LT_WRITES, LT_WFAIL,
# LT_READS (empty when the lock type has no readers) and LT_STATS (number of
# writer statistic lines, periodic plus final).
lt_parse_log() {
    LT_END=$(sed -n 's/.*End of test: *\([A-Z_]*\).*/\1/p' "$1" | tail -n 1)
    lt_w=$(sed -n 's/.*Writes: *Total: *\([0-9][0-9]*\).*Fail: *\([0-9][0-9]*\).*/\1 \2/p' "$1" | tail -n 1)
    LT_WRITES=${lt_w% *}
    LT_WFAIL=${lt_w#* }
    [ -n "$lt_w" ] || LT_WFAIL=""
    LT_READS=$(sed -n 's/.*Reads *: *Total: *\([0-9][0-9]*\).*/\1/p' "$1" | tail -n 1)
    LT_STATS=$(grep -c 'Writes: *Total:' "$1" 2>/dev/null || true)
    [ -n "$LT_STATS" ] || LT_STATS=0
}

# lt_scan_faults <kernel-log-file> <output-file>
# Writes locktorture-attributed fault blocks (lockdep, BUG, WARNING) and
# stall lines naming the module to <output-file>. Returns 0 when it is empty.
lt_scan_faults() {
    : >"$2"
    kernel_log_filter_faults "$1" "$LT_MODULE_REGEX" >>"$2" 2>/dev/null || true
    # A stall header rarely names the module: keep it when the module shows up
    # in the stack frames (symbol+0x..) that follow it (up to LT_STALL_CONTEXT lines) or on it.
    awk -v stall="$LT_STALL_REGEX" -v mod="$LT_MODULE_REGEX" -v ctx="${LT_STALL_CONTEXT:-60}" '
        function flush(  i) { if (n > 0 && hit) { for (i = 1; i <= n; i++) print buf[i] } n = 0; hit = 0; left = 0 }
        $0 ~ stall { flush(); n = 1; buf[1] = $0; left = ctx; hit = ($0 ~ mod); next }
        left > 0 { left--; n++; buf[n] = $0; if ($0 ~ mod && $0 ~ /\+0x/) hit = 1; if (left == 0) flush(); next }
        END { flush() }
    ' "$1" >>"$2" 2>/dev/null || true
    [ ! -s "$2" ]
}

# lt_run <type> <seconds> <writers> <readers|-> <stat-interval> <tag> [extra module args]
# Load locktorture with the parameters, keep it running <seconds> while
# checking it stays loaded, unload it and parse the kernel log window.
# Evidence: $LT_OUT/<tag>.{modprobe,window,faults}.log. Sets LT_RC (modprobe),
# LT_ALIVE (1 when still loaded at the end of the run), LT_RMRC, LT_ELAPSED,
# LT_SPAN_CS (modprobe start to rmmod end, centiseconds) and
# the lt_parse_log variables. Returns 0 when the module ran, 1 when the load
# failed, 2 when the kernel log is unavailable.
lt_run() {
    lr_type=$1
    lr_secs=$2
    lr_nw=$3
    lr_nr=$4
    lr_stat=$5
    lr_tag=$6
    shift 6
    lr_args="torture_type=$lr_type nwriters_stress=$lr_nw stat_interval=$lr_stat"
    [ "$lr_nr" = - ] || lr_args="$lr_args nreaders_stress=$lr_nr"
    lr_args="$lr_args $*"
    LT_WINDOW="$LT_OUT/$lr_tag.window.log"
    LT_ALIVE=0
    LT_RMRC=0
    LT_ELAPSED=0
    LT_SPAN_CS=0
    lr_mark=$(kernel_log_mark) || return 2
    log_info "[$lr_tag] modprobe locktorture $lr_args (run ${lr_secs}s)"
    lr_cs0=$(lt_uptime_cs)
    # shellcheck disable=SC2086 # Space-separated module parameters.
    modprobe locktorture $lr_args >"$LT_OUT/$lr_tag.modprobe.log" 2>&1
    LT_RC=$?
    lr_t0=$(get_monotonic_seconds)
    if [ "$LT_RC" -ne 0 ]; then
        log_info "[$lr_tag] modprobe rc=$LT_RC: $(head -n 3 "$LT_OUT/$lr_tag.modprobe.log" | tr '\n' ' ')"
        kernel_log_since "$lr_mark" "$LT_WINDOW" || return 2
        lt_parse_log "$LT_WINDOW"
        lt_unload || true
        return 1
    fi
    LT_ALIVE=1
    while [ $(($(get_monotonic_seconds) - lr_t0)) -lt "$lr_secs" ]; do
        if ! lt_loaded; then
            LT_ALIVE=0
            break
        fi
        sleep 1
    done
    LT_ELAPSED=$(($(get_monotonic_seconds) - lr_t0))
    lt_loaded || LT_ALIVE=0
    rmmod locktorture >"$LT_OUT/$lr_tag.rmmod.log" 2>&1
    LT_RMRC=$?
    # Writers run from modprobe to rmmod: that is the rate denominator.
    # shellcheck disable=SC2034 # Read by the KPI suite.
    LT_SPAN_CS=$(($(lt_uptime_cs) - lr_cs0))
    kernel_log_since "$lr_mark" "$LT_WINDOW" || return 2
    lt_parse_log "$LT_WINDOW"
    lt_scan_faults "$LT_WINDOW" "$LT_OUT/$lr_tag.faults.log" || true
    log_info "[$lr_tag] alive=$LT_ALIVE elapsed=${LT_ELAPSED}s rmmod_rc=$LT_RMRC end='${LT_END:-none}' writes=${LT_WRITES:-?} write_fail=${LT_WFAIL:-?} reads=${LT_READS:--} stat_lines=$LT_STATS"
    return 0
}

# lt_judge <tag> <seconds> <stat-interval> <label>
# Record one PASS or FAIL for the last lt_run, from the evidence of every
# observable: the module stayed loaded, rmmod worked, the verdict line says
# SUCCESS, writes happened with zero failures, statistics were printed and the
# window holds no locktorture-attributed fault. Returns 1 on FAIL.
lt_judge() {
    lj_tag=$1
    lj_secs=$2
    lj_stat=$3
    lj_why=""
    [ "$LT_ALIVE" -eq 1 ] || lj_why="$lj_why module unloaded itself before ${lj_secs}s (elapsed ${LT_ELAPSED}s);"
    [ "$LT_RMRC" -eq 0 ] || lj_why="$lj_why rmmod rc=$LT_RMRC ($(head -n 1 "$LT_OUT/$lj_tag.rmmod.log" 2>/dev/null));"
    case "$LT_END" in
        SUCCESS) ;;
        '') lj_why="$lj_why no 'End of test' line in the kernel log window;" ;;
        *) lj_why="$lj_why 'End of test: $LT_END';" ;;
    esac
    if ! is_unsigned_number "$LT_WRITES" || [ "$LT_WRITES" -eq 0 ]; then
        lj_why="$lj_why no writer acquisitions counted (Total='${LT_WRITES:-}');"
    elif [ "$LT_WFAIL" != 0 ]; then
        lj_why="$lj_why writer lock failures=$LT_WFAIL;"
    fi
    lj_want=$((lj_secs / lj_stat))
    [ "$lj_want" -le 1 ] || lj_want=$((lj_want - 1))
    [ "$lj_want" -ge 1 ] || lj_want=1
    [ "$LT_STATS" -ge "$lj_want" ] || lj_why="$lj_why only $LT_STATS statistic lines, expected >= $lj_want;"
    if [ -s "$LT_OUT/$lj_tag.faults.log" ]; then
        head -n 30 "$LT_OUT/$lj_tag.faults.log"
        lj_why="$lj_why kernel fault attributed to locktorture (see $LT_OUT/$lj_tag.faults.log);"
    fi
    if [ -n "$lj_why" ]; then
        test_result_record FAIL "$4:$lj_why"
        return 1
    fi
    test_result_record PASS "$4: End of test SUCCESS, writes=$LT_WRITES fail=$LT_WFAIL stat_lines=$LT_STATS elapsed=${LT_ELAPSED}s"
}

# lt_prepare <required-types-label>
# Common SKIP gating. Finishes the test with SKIP when locktorture is absent,
# built in, held by someone else, or the kernel log is unreadable.
lt_prepare() {
    if ! lt_detect; then
        case "$LT_STATE" in
            builtin) test_result_finish SKIP "locktorture is built in (CONFIG_LOCK_TORTURE_TEST=y): module parameters cannot be set at runtime" ;;
            *) test_result_finish SKIP "locktorture not built: CONFIG_LOCK_TORTURE_TEST absent (no module in /lib/modules/$(uname -r), no /sys/module/locktorture)" ;;
        esac
    fi
    command -v modprobe >/dev/null 2>&1 || test_result_finish SKIP "modprobe not available to load locktorture"
    [ "$(id -u 2>/dev/null)" = 0 ] || test_result_finish SKIP "root required to load and unload locktorture"
    if lt_loaded && ! lt_unload; then
        test_result_finish SKIP "locktorture already loaded by another owner and cannot be unloaded"
    fi
}
