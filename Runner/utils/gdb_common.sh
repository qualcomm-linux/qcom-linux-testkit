#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared helpers for the GDB suites (System/GDB_*).

# gdb_find: set GDB_BIN to the gdb path, return 1 when absent. Call it
# directly, not in a command substitution. On Yocto gdb is
# image-managed (packagegroup-qcom-utilities) and never installed. The
# Debian, Ubuntu and CentOS images do not ship gdb; there the shared package
# provider installs it (Runner/config/pkg_command_map.conf), with its package
# log on the console, unless dependency recovery is disabled
# (TESTKIT_IMAGE_ONLY=1). Sets GDB_IMAGE_MANAGED to 0 on those distributions.
gdb_find() {
    GDB_IMAGE_MANAGED=1
    if [ -n "${TOOLS:-}" ] && [ -f "$TOOLS/lib_pkg_provider.sh" ]; then
        # shellcheck disable=SC1091
        . "$TOOLS/lib_pkg_provider.sh"
        pkg_apply_runtime_dependency_policy
        pkg_package_recovery_supported_os "$(pkg_detect_os_id)" && GDB_IMAGE_MANAGED=0
    fi
    if ! command -v gdb >/dev/null 2>&1 && [ "$GDB_IMAGE_MANAGED" = 0 ] &&
       [ "${CHECK_DEPS_RECOVER:-0}" = 1 ]; then
        CHECK_DEPS_NO_EXIT=1 check_dependencies gdb || true
    fi
    GDB_BIN=$(command -v gdb 2>/dev/null) || GDB_BIN=""
    [ -n "$GDB_BIN" ]
}

# gdb_missing_finish REQUIRE: finish the test when gdb is absent. On an
# image-managed (Yocto) image REQUIRE true is a FAIL, else a SKIP; on a
# distribution whose image does not ship gdb a failed install is a SKIP.
gdb_missing_finish() {
    if [ "${GDB_IMAGE_MANAGED:-1}" = 1 ]; then
        if gdb_is_true "$1"; then
            test_result_finish FAIL "gdb not found in PATH but REQUIRE_GDB=$1 (packagegroup-qcom-utilities ships it)"
        fi
        test_result_finish SKIP "gdb not found in PATH (image-managed); set REQUIRE_GDB=true when the image must ship it"
    fi
    test_result_finish SKIP "gdb is not shipped by the $(pkg_detect_os_id) image and was not installed (dependency recovery=${CHECK_DEPS_RECOVER:-0}; see the package log above)"
}

# gdb_ptrace_scope: print kernel.yama.ptrace_scope or "absent".
gdb_ptrace_scope() {
    if [ -r /proc/sys/kernel/yama/ptrace_scope ]; then
        cat /proc/sys/kernel/yama/ptrace_scope
    else
        echo absent
    fi
}

# gdb_run_bounded OUT SECS CMD...: run CMD with stdin from /dev/null and its
# output in OUT, stopping it after SECS through run_with_bounded_timeout_capture.
# Completion is polled every 20 ms (every second when sleep has no fractional
# support), so a caller timing the run is not held for a whole poll second.
# At the deadline the process state is kept in OUT.process and its wait state
# (State, wchan, syscall, kernel stack) is printed to the console.
# Call directly, not in a command substitution; the caller installs
# runner_install_bounded_timeout_cleanup. Returns the command status, 124 when
# the deadline expired and 125 when the run could not be started or stopped.
gdb_run_bounded() {
    _gb_out=$1
    _gb_secs=$2
    shift 2
    _gb_poll=${BOUNDED_TIMEOUT_POLL_INTERVAL:-}
    BOUNDED_TIMEOUT_POLL_INTERVAL=0.02
    BOUNDED_TIMEOUT_EXPIRED=0
    run_with_bounded_timeout_capture "$_gb_secs" "$_gb_out.process" \
        "$@" </dev/null >"$_gb_out" 2>&1
    _gb_rc=$?
    BOUNDED_TIMEOUT_POLL_INTERVAL=$_gb_poll
    if [ "$BOUNDED_TIMEOUT_EXPIRED" -eq 1 ]; then
        log_warn "$1 did not finish within ${_gb_secs}s, its wait state:"
        bounded_timeout_log_wait_state "gdb-wait" "$_gb_out.process"
        return 124
    fi
    if [ "$_gb_rc" -eq 124 ]; then
        # The command itself exited 124: keep that apart from our deadline.
        return 1
    fi
    return "$_gb_rc"
}

# gdb_attach_denied FILE: return 0 when the gdb output in FILE shows that the
# kernel refused the ptrace attach. gdb prints "Could not attach to process"
# for every refused PTRACE_ATTACH, followed by the errno text, which varies
# with the gdb release (EPERM shows as "Operation not permitted" or, through
# gdb's own error path, "Inappropriate ioctl for device").
gdb_attach_denied() {
    grep -Eqi 'Could not attach to process|ptrace: (Operation not permitted|Permission denied)|Cannot (change|set) .*personality|Error disabling address space randomization: Operation not permitted' "$1"
}

# gdb_tail FILE: print the last 40 lines of FILE to the console.
gdb_tail() {
    log_info "---- tail of $1 ----"
    tail -n 40 "$1" 2>/dev/null | while IFS= read -r _gb_l; do
        log_info "$_gb_l"
    done
}

# gdb_is_true VALUE
gdb_is_true() {
    case "$1" in
        1|true|TRUE|yes|YES) return 0 ;;
    esac
    return 1
}

# gdb_seed_clock: seed the wall clock before the first test step so console
# timestamps can be correlated with the kernel log.
gdb_seed_clock() {
    ensure_reasonable_clock || log_warn "wall clock still invalid, console timestamps are unreliable"
    wait_for_time_sync 20 || log_info "time sync not confirmed, console timestamps may be unreliable"
}
