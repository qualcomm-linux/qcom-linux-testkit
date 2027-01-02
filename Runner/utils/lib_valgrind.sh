#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for the Valgrind memcheck suites. QLI images ship valgrind and
# python3 but no compiler, so the defects come from valgrind_workload.py
# (python3 ctypes). Sourced after functestlib.sh.

VG_WORKLOAD_PY="${VG_WORKLOAD_PY:-${TOOLS:-.}/valgrind_workload.py}"
VG_OPTS_BASE="--tool=memcheck --leak-check=full --errors-for-leak-kinds=definite --num-callers=12"
VG_SIZE_RE="4093|4091|4089|4087|4083|4084|4081|4079|4077|4075|4073|4057"

# vg_find_memcheck: print the first memcheck-* tool file of a valgrind libdir.
vg_find_memcheck() {
    for vgf_dir in "${VALGRIND_LIB:-}" /usr/libexec/valgrind /usr/lib/valgrind \
        /usr/lib64/valgrind /usr/lib/aarch64-linux-gnu/valgrind /usr/lib/*/valgrind; do
        [ -n "$vgf_dir" ] || continue
        for vgf_tool in "$vgf_dir"/memcheck-*; do
            if [ -f "$vgf_tool" ]; then
                printf '%s\n' "$vgf_tool"
                return 0
            fi
        done
    done
    return 1
}

# vg_recover_tools: on Debian, Ubuntu and CentOS install a missing valgrind or
# python3 through the shared package provider (Runner/config/pkg_command_map.conf).
# Yocto images stay image-managed: nothing is installed there.
vg_recover_tools() {
    VG_RECOVER_NOTE=""
    if ! command -v pkg_ensure_command >/dev/null 2>&1 &&
       [ -n "${TOOLS:-}" ] && [ -f "$TOOLS/lib_pkg_provider.sh" ]; then
        # shellcheck disable=SC1091
        . "$TOOLS/lib_pkg_provider.sh"
    fi
    for vgrt_fn in pkg_detect_os_id pkg_package_recovery_supported_os \
        pkg_check_dependencies_recover_enabled pkg_ensure_command; do
        command -v "$vgrt_fn" >/dev/null 2>&1 || return 0
    done
    vgrt_os=$(pkg_detect_os_id)
    if ! pkg_package_recovery_supported_os "$vgrt_os"; then
        log_info "valgrind/python3: image-provided on os=$vgrt_os (no package recovery)"
        return 0
    fi
    if [ "${CHECK_DEPS_RECOVER:-1}" != 1 ] || ! pkg_check_dependencies_recover_enabled; then
        log_info "valgrind/python3: package recovery disabled on os=$vgrt_os"
        return 0
    fi
    for vgrt_cmd in valgrind python3; do
        command -v "$vgrt_cmd" >/dev/null 2>&1 && continue
        log_info "os=$vgrt_os: $vgrt_cmd missing, installing it through the package provider"
        if ! pkg_ensure_command "$vgrt_cmd"; then
            log_warn "os=$vgrt_os: package recovery for $vgrt_cmd failed"
            VG_RECOVER_NOTE="${VG_RECOVER_NOTE:+$VG_RECOVER_NOTE; }the os=$vgrt_os image does not ship $vgrt_cmd and the package provider install of it failed (no network uplink or no such package: see the provider lines above)"
        fi
    done
    return 0
}

# shellcheck disable=SC2034 # VG_SKIP_REASON is read by the suites.
# vg_prereq: set VG_BIN, VG_PY, VG_MEMCHECK and VG_SKIP_REASON. Return 1 to SKIP.
vg_prereq() {
    VG_SKIP_REASON=""
    vg_recover_tools
    VG_BIN=$(command -v valgrind 2>/dev/null || true)
    VG_PY=$(command -v python3 2>/dev/null || true)
    if [ -z "$VG_BIN" ]; then
        VG_SKIP_REASON="valgrind is not installed (not found in PATH=$PATH)${VG_RECOVER_NOTE:+; $VG_RECOVER_NOTE}"
        return 1
    fi
    VG_MEMCHECK=$(vg_find_memcheck || true)
    if [ -z "$VG_MEMCHECK" ]; then
        VG_SKIP_REASON="valgrind $VG_BIN has no memcheck tool (no lib*/valgrind/memcheck-* file)"
        return 1
    fi
    if [ -z "$VG_PY" ]; then
        VG_SKIP_REASON="python3 is not installed, the ctypes workload cannot run${VG_RECOVER_NOTE:+; $VG_RECOVER_NOTE}"
        return 1
    fi
    if ! "$VG_PY" -c 'import ctypes, mmap' >/dev/null 2>&1; then
        VG_SKIP_REASON="python3 $VG_PY cannot import ctypes and mmap (python3-ctypes package missing), the workload cannot run"
        return 1
    fi
    if [ ! -f "$VG_WORKLOAD_PY" ]; then
        VG_SKIP_REASON="workload script $VG_WORKLOAD_PY is missing"
        return 1
    fi
    return 0
}

# vg_identity: print the tool identity for the console log.
vg_identity() {
    log_info "valgrind: $VG_BIN ($("$VG_BIN" --version 2>&1 | head -n 1))"
    log_info "memcheck tool: $VG_MEMCHECK"
    log_info "python3: $VG_PY ($("$VG_PY" --version 2>&1 | head -n 1))"
    log_info "target: $(uname -srm 2>/dev/null) nproc=$(nproc 2>/dev/null || echo ?)"
}

# vg_expect <mode>: set VG_PATS (patterns joined with @@, all must match in one
# memcheck error block of the normalised log) for a defect mode.
vg_expect() {
    case "$1" in
        leak) VG_PATS='(^|[^0-9])4093 bytes in 1 blocks are definitely lost' ;;
        invalid_read) VG_PATS='Invalid read of size 1@@ 0 bytes after a block of size 4091 alloc.d' ;;
        invalid_write) VG_PATS='Invalid write of size 1@@ 0 bytes after a block of size 4091 alloc.d' ;;
        double_free) VG_PATS='Invalid free\(\)@@ 0 bytes inside a block of size 4089 free.d' ;;
        mismatched) VG_PATS='Mismatched free\(\) / delete / delete \[\]@@ 0 bytes inside a block of size 4087 alloc.d' ;;
        struct_overflow) VG_PATS='Invalid write of size 4@@ 0 bytes after a block of size 4083 alloc.d' ;;
        array_overflow) VG_PATS='Invalid write of size 4@@ 0 bytes after a block of size 4084 alloc.d' ;;
        array_underflow) VG_PATS='Invalid write of size 4@@ 4 bytes before a block of size 4084 alloc.d' ;;
        use_after_free) VG_PATS='Invalid read of size 1@@ 0 bytes inside a block of size 4081 free.d' ;;
        uninit) VG_PATS='Syscall param write\(buf\) points to uninitialised byte@@ inside a block of size 4077 alloc.d' ;;
        bad_free_offset) VG_PATS='Invalid free\(\)@@ 16 bytes inside a block of size 4075 alloc.d' ;;
        leak_indirect) VG_PATS='(^|[^0-9])(4073 bytes in 1 blocks|[0-9]+ \(4073 direct, 4057 indirect\) bytes in 1 blocks) are definitely lost' ;;
        leak_reachable) VG_PATS='(^|[^0-9])4079 bytes in 1 blocks are still reachable' ;;
        *) VG_PATS=""; return 1 ;;
    esac
    return 0
}

# vg_normalise <in> <out>: drop the ==pid== prefix and thousands separators.
vg_normalise() {
    sed -e 's/^==[0-9]*== \{0,1\}//' -e ':a' -e 's/\([0-9]\),\([0-9][0-9][0-9]\)/\1\2/g' -e 'ta' "$1" >"$2"
}

# vg_block_match <normalised log> <patterns joined with @@>
# Succeeds when one blank-line separated block matches every pattern.
vg_block_match() {
    VG_AWK_PATS="$2" awk 'BEGIN { RS = ""; n = split(ENVIRON["VG_AWK_PATS"], p, "@@") }
        { ok = 1; for (i = 1; i <= n; i++) if ($0 !~ p[i]) { ok = 0; break }
          if (ok) { found = 1; exit } }
        END { exit(found ? 0 : 1) }' "$1"
}

# vg_run <mode> <tag> [extra valgrind options]
# Run one workload under memcheck. Sets VG_RC, VG_LOG (raw), VG_NORM, VG_OUT
# (workload stdout), VG_MS (wall time). Valgrind and workload output go to the
# console in bounded form.
vg_run() {
    vgr_mode="$1"
    vgr_tag="$2"
    shift 2
    VG_LOG="$VG_DIR/$vgr_tag.vg.log"
    VG_NORM="$VG_DIR/$vgr_tag.norm.log"
    VG_OUT="$VG_DIR/$vgr_tag.out.log"
    vgr_cmd="$VG_BIN $VG_OPTS_BASE $* --error-exitcode=${VG_EXITCODE:-99} --log-file=$VG_LOG $VG_PY $VG_WORKLOAD_PY $vgr_mode"
    if command -v timeout >/dev/null 2>&1; then
        vgr_cmd="timeout ${VG_TIMEOUT:-300} $vgr_cmd"
    fi
    log_info "run $vgr_tag: Running: PYTHONMALLOC=malloc PYTHONDONTWRITEBYTECODE=1 $vgr_cmd >$VG_OUT 2>&1"
    vgr_start=$(get_monotonic_ms)
    # shellcheck disable=SC2086 # option words are intentionally split
    if command -v timeout >/dev/null 2>&1; then
        PYTHONMALLOC=malloc PYTHONDONTWRITEBYTECODE=1 timeout "${VG_TIMEOUT:-300}" \
            "$VG_BIN" $VG_OPTS_BASE "$@" --error-exitcode="${VG_EXITCODE:-99}" \
            --log-file="$VG_LOG" "$VG_PY" "$VG_WORKLOAD_PY" "$vgr_mode" >"$VG_OUT" 2>&1
    else
        PYTHONMALLOC=malloc PYTHONDONTWRITEBYTECODE=1 \
            "$VG_BIN" $VG_OPTS_BASE "$@" --error-exitcode="${VG_EXITCODE:-99}" \
            --log-file="$VG_LOG" "$VG_PY" "$VG_WORKLOAD_PY" "$vgr_mode" >"$VG_OUT" 2>&1
    fi
    VG_RC=$?
    VG_MS=$(($(get_monotonic_ms) - vgr_start))
    [ -f "$VG_LOG" ] || : >"$VG_LOG"
    vg_normalise "$VG_LOG" "$VG_NORM"
    log_info "run $vgr_tag: mode=$vgr_mode rc=$VG_RC time_ms=$VG_MS opts='$VG_OPTS_BASE $*'"
    log_info "run $vgr_tag: workload output: $(vg_out_excerpt 200)"
}

# vg_out_excerpt [chars]: the workload output of the last run on one line,
# cut to [chars] (default 160), for the verdict messages.
vg_out_excerpt() {
    tr '\n' ' ' <"$VG_OUT" 2>/dev/null | cut -c1-"${1:-160}"
}

# vg_dump <tag>: bounded tail of the valgrind report for a failing case.
vg_dump() {
    log_info "---- $1 memcheck report tail (last 60 lines of $VG_NORM) ----"
    tail -n 60 "$VG_NORM"
    log_info "---- end of $1 report ----"
}

# vg_workload_unavailable: succeed when the workload said a library is missing.
vg_workload_unavailable() {
    grep -q 'WORKLOAD-UNAVAILABLE' "$VG_OUT" 2>/dev/null
}

# vg_case_detect <label> <mode> [extra valgrind options]
# Record PASS when memcheck reported the defect of <mode> with its expected
# kind and size, FAIL when it did not, SKIP when the workload library is absent.
vg_case_detect() {
    vgc_label="$1"
    vgc_mode="$2"
    shift 2
    if ! vg_expect "$vgc_mode"; then
        test_result_record FAIL "$vgc_label: no expectation for mode $vgc_mode"
        return 1
    fi
    vg_run "$vgc_mode" "$vgc_label" "$@"
    if vg_workload_unavailable; then
        test_result_record SKIP "$vgc_label: $(grep WORKLOAD-UNAVAILABLE "$VG_OUT" | head -n 1)"
        return 2
    fi
    if ! grep -q "WORKLOAD-DONE mode=$vgc_mode" "$VG_OUT"; then
        vg_dump "$vgc_label"
        test_result_record FAIL "$vgc_label: workload did not complete (rc=$VG_RC, output: $(vg_out_excerpt))"
        return 1
    fi
    if vg_block_match "$VG_NORM" "$VG_PATS"; then
        log_info "$vgc_label: matched block with: $VG_PATS"
        test_result_record PASS "$vgc_label: memcheck reported the defect (rc=$VG_RC, $(printf '%s' "$VG_PATS" | sed 's/@@/ + /g'))"
        return 0
    fi
    vg_dump "$vgc_label"
    test_result_record FAIL "$vgc_label: memcheck missed the defect, expected one report block matching: $(printf '%s' "$VG_PATS" | sed 's/@@/ + /g')"
    return 1
}

# vg_control_clean <tag>: succeed when no report mentions a test block size.
# Prints the matching lines on failure.
vg_control_clean() {
    vgcc_hits=$(grep -E "(block of size|bytes in|direct,|indirect) *(${VG_SIZE_RE})([^0-9]|$)|(^|[^0-9])(${VG_SIZE_RE}) (bytes in|direct)" "$VG_NORM" | head -n 10)
    if [ -n "$vgcc_hits" ]; then
        printf '%s\n' "$vgcc_hits"
        return 1
    fi
    return 0
}

# vg_summary_line <tag>: print the ERROR SUMMARY line of the last run.
vg_summary_line() {
    grep -E 'ERROR SUMMARY|definitely lost:|indirectly lost:|still reachable:' "$VG_NORM" | head -n 6
}

# vg_mem_available_kb / vg_fd_count: resource health probes.
vg_mem_available_kb() {
    awk '/^MemAvailable:/ { print $2; found = 1 } END { if (!found) print 0 }' /proc/meminfo 2>/dev/null
}

vg_fd_count() {
    vgfd_n=0
    for vgfd_f in "/proc/$$"/fd/*; do
        [ -e "$vgfd_f" ] && vgfd_n=$((vgfd_n + 1))
    done
    printf '%s\n' "$vgfd_n"
}

# vg_leftover_procs: count valgrind or workload processes still alive.
vg_leftover_procs() {
    if command -v pgrep >/dev/null 2>&1; then
        pgrep 'memcheck-' 2>/dev/null | wc -l
    else
        echo 0
    fi
}

# vg_kill_tree <pid>: TERM the descendants of a client subshell (timeout,
# valgrind, python3), then the pid itself. Missing processes are fine.
vg_kill_tree() {
    vgk_pid="$1"
    if command -v pgrep >/dev/null 2>&1; then
        for vgk_child in $(pgrep -P "$vgk_pid" 2>/dev/null); do
            vg_kill_tree "$vgk_child"
        done
    fi
    kill "$vgk_pid" 2>/dev/null || true
}

# vg_median_of <numbers...>: print the median.
vg_median_of() {
    printf '%s\n' "$@" | sort -n | awk '{ a[NR] = $1 } END { if (NR == 0) print 0; else if (NR % 2) print a[(NR + 1) / 2]; else printf "%d\n", (a[NR / 2] + a[NR / 2 + 1]) / 2 }'
}

# vg_error_count <normalised log>: print N of "ERROR SUMMARY: N errors", or -1.
vg_error_count() {
    vgec_n=$(sed -n 's/^ERROR SUMMARY: \([0-9][0-9]*\) errors.*/\1/p' "$1" | tail -n 1)
    printf '%s\n' "${vgec_n:--1}"
}

# vg_init_dir <name>: create the per-run evidence directory VG_DIR under
# $PWD/results and the VG_OUT_DIR used for the console-visible tables.
vg_init_dir() {
    VG_DIR="${VG_RESULTS_DIR:-$PWD/results}/$1"
    rm -rf "$VG_DIR"
    mkdir -p "$VG_DIR" || return 1
}
