#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# shellcheck disable=SC2034
# Helpers for the Ptest_Package_* suites: locate ptest-runner and a package's
# ptest directory, run ptest-runner with a bound, and parse its
# PASS:/FAIL:/SKIP: and BEGIN:/END: lines.
#
# Environment: PTEST_ROOT (default /usr/lib) is the directory that holds
# <package>/ptest/run-ptest, as ptest-runner's -d option.

# ptest_log_dir_init <dir>: create the evidence directory.
ptest_log_dir_init() {
    mkdir -p "$1" 2>/dev/null
}

# ptest_valid_name <name>: package names are plain file names.
ptest_valid_name() {
    case "$1" in
        ""|*[!A-Za-z0-9._+-]*) return 1 ;;
    esac
    return 0
}

# ptest_prereq <package> <root>
# Sets PT_SKIP_REASON and returns 1 when ptest-runner or the package ptest is
# absent. Returns 0 otherwise.
ptest_prereq() {
    pp_pkg="$1"
    pp_root="$2"
    PT_SKIP_REASON=""
    if ! command -v ptest-runner >/dev/null 2>&1; then
        PT_SKIP_REASON="ptest-runner not found: this image installs no ptest packages (no qcom image adds ptest-runner or the ptest-pkgs image feature; OSTree/SOTA builds also opt the ptest distro feature out)"
        return 1
    fi
    if [ ! -d "$pp_root/$pp_pkg/ptest" ]; then
        PT_SKIP_REASON="$pp_root/$pp_pkg/ptest is absent: package $pp_pkg has no ptest subpackage installed (the image does not install ${pp_pkg}-ptest)"
        return 1
    fi
    return 0
}

# ptest_run <package> <root> <timeout-s> <logfile>
# Runs "ptest-runner -d ROOT -t TIMEOUT PACKAGE", output to <logfile> and the
# console tail. The outer bound is the runner timeout plus a 60 s grace via
# timeout(1) when available. Sets PT_RC and PT_ELAPSED_MS.
ptest_run() {
    pr_pkg="$1"
    pr_root="$2"
    pr_to="$3"
    pr_log="$4"
    pr_outer=$((pr_to + 60))
    pr_t0=$(get_monotonic_ms)
    log_info "Command: ptest-runner -d $pr_root -t $pr_to $pr_pkg (outer bound ${pr_outer}s)"
    if command -v timeout >/dev/null 2>&1; then
        timeout "$pr_outer" ptest-runner -d "$pr_root" -t "$pr_to" "$pr_pkg" >"$pr_log" 2>&1
        PT_RC=$?
    else
        ptest-runner -d "$pr_root" -t "$pr_to" "$pr_pkg" >"$pr_log" 2>&1
        PT_RC=$?
    fi
    pr_t1=$(get_monotonic_ms)
    PT_ELAPSED_MS=$((pr_t1 - pr_t0))
}

# ptest_parse <package> <logfile> <failnames-file>
# Sets PT_PASS PT_FAIL PT_SKIP PT_BEGIN PT_END (0/1) and writes the FAIL
# names (one per line) to <failnames-file>.
ptest_parse() {
    pa_pkg="$1"
    pa_log="$2"
    pa_fail="$3"
    PT_PASS=$(grep -c '^PASS:' "$pa_log" 2>/dev/null)
    PT_FAIL=$(grep -c '^FAIL:' "$pa_log" 2>/dev/null)
    PT_SKIP=$(grep -c '^SKIP:' "$pa_log" 2>/dev/null)
    PT_PASS=${PT_PASS:-0}
    PT_FAIL=${PT_FAIL:-0}
    PT_SKIP=${PT_SKIP:-0}
    grep '^FAIL:' "$pa_log" 2>/dev/null | sed 's/^FAIL:[[:space:]]*//; s/[[:space:]]*$//' >"$pa_fail"
    PT_BEGIN=0
    PT_END=0
    if grep "^BEGIN: " "$pa_log" 2>/dev/null | grep -Fq "/$pa_pkg/ptest"; then
        PT_BEGIN=1
    fi
    if grep "^END: " "$pa_log" 2>/dev/null | grep -Fq "/$pa_pkg/ptest"; then
        PT_END=1
    fi
}

# ptest_is_expected <name> <comma-separated expected list>
# Returns 0 when the FAIL name equals a listed name or its first word does.
ptest_is_expected() {
    pie_name="$1"
    pie_list="$2"
    [ -n "$pie_list" ] || return 1
    pie_first=${pie_name%% *}
    awk -v n="$pie_name" -v f="$pie_first" -v l="$pie_list" 'BEGIN {
        k = split(l, a, ",")
        for (i = 1; i <= k; i++) {
            gsub(/^[ \t]+|[ \t]+$/, "", a[i])
            if (a[i] != "" && (a[i] == n || a[i] == f)) exit 0
        }
        exit 1
    }'
    return $?
}

# ptest_classify_fails <failnames-file> <expected-list>
# Sets PT_UNEXPECTED (count) and PT_KNOWN (count) and prints each FAIL name
# with its classification.
ptest_classify_fails() {
    pc_file="$1"
    pc_exp="$2"
    PT_UNEXPECTED=0
    PT_KNOWN=0
    [ -s "$pc_file" ] || return 0
    while IFS= read -r pc_name; do
        [ -n "$pc_name" ] || continue
        if ptest_is_expected "$pc_name" "$pc_exp"; then
            PT_KNOWN=$((PT_KNOWN + 1))
            log_info "FAIL (expected, known): $pc_name"
        else
            PT_UNEXPECTED=$((PT_UNEXPECTED + 1))
            log_info "FAIL (unexpected): $pc_name"
        fi
    done <"$pc_file"
}

# ptest_verdict <package> <rc>
# Needs ptest_parse and ptest_classify_fails output. Sets PT_VERDICT and
# PT_REASON. FAIL on a missing BEGIN/END marker, an unexpected
# FAIL line, or a non-zero runner status that expected FAIL lines do not
# explain.
ptest_verdict() {
    pv_pkg="$1"
    pv_rc="$2"
    PT_VERDICT=PASS
    PT_REASON="END marker reached, pass=$PT_PASS fail=$PT_FAIL (known=$PT_KNOWN) skip=$PT_SKIP rc=$pv_rc"
    if [ "$PT_BEGIN" -ne 1 ]; then
        PT_VERDICT=FAIL
        PT_REASON="$pv_pkg: no BEGIN marker in ptest-runner output (rc=$pv_rc): the package was not run"
    elif [ "$PT_END" -ne 1 ]; then
        PT_VERDICT=FAIL
        PT_REASON="$pv_pkg: no END marker (rc=$pv_rc): ptest timed out or crashed"
    elif [ "$PT_UNEXPECTED" -gt 0 ]; then
        PT_VERDICT=FAIL
        PT_REASON="$pv_pkg: $PT_UNEXPECTED unexpected FAIL line(s), pass=$PT_PASS fail=$PT_FAIL rc=$pv_rc"
    elif [ "$pv_rc" -ne 0 ] && [ "$PT_KNOWN" -eq 0 ]; then
        PT_VERDICT=FAIL
        PT_REASON="$pv_pkg: ptest-runner exited $pv_rc with no FAIL line to explain it"
    fi
}

# ptest_show_tail <logfile> [lines]: print the output tail to the console.
ptest_show_tail() {
    log_info "---- ptest-runner output tail ($1) ----"
    tail -n "${2:-40}" "$1" 2>/dev/null
    log_info "---- end of tail ----"
}

# ptest_env_report: console identity of the target.
ptest_env_report() {
    log_info "Target: $(uname -srm 2>/dev/null)"
    pe_rn=$(command -v ptest-runner 2>/dev/null)
    log_info "ptest-runner: ${pe_rn:-not found}"
    if command -v getenforce >/dev/null 2>&1; then
        log_info "SELinux mode: $(getenforce 2>/dev/null) (not changed by this suite)"
    fi
    pe_root=$(awk '$2=="/" {print $4; exit}' /proc/mounts 2>/dev/null)
    log_info "Root mount options: ${pe_root:-unknown}"
}

# ptest_count_procs: print the number of live ptest-runner or run-ptest
# processes, read from /proc/<pid>/comm and cmdline.
ptest_count_procs() {
    cp_n=0
    for cp_d in /proc/[0-9]*; do
        [ -r "$cp_d/comm" ] || continue
        cp_c=$(cat "$cp_d/comm" 2>/dev/null)
        case "$cp_c" in
            ptest-runner|run-ptest) cp_n=$((cp_n + 1)) ;;
        esac
    done
    printf '%s\n' "$cp_n"
}

# ptest_median <file>: print the median of the integers, one per line, in <file>.
ptest_median() {
    sort -n "$1" | awk '{ v[NR] = $1 } END {
        if (NR == 0) { print 0; exit }
        if (NR % 2) print v[(NR + 1) / 2]
        else printf "%d\n", (v[NR / 2] + v[NR / 2 + 1]) / 2 }'
}

# ptest_require_positive <option-name> <value>
# Finish with FAIL when the value is not a positive integer.
ptest_require_positive() {
    if ! is_unsigned_number "$2" || [ "$2" -lt 1 ]; then
        test_result_finish FAIL "invalid $1 value '$2': a positive integer is required"
    fi
}
