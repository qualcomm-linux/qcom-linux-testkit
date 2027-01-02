#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for the System/Systemd_Boot_Order_* suites: boot-completion wait,
# one-call snapshot of the unit timestamps held by PID 1, the ordering checker
# and the critical-chain parser.
#
# Snapshot table (tab separated, one unit per row):
#   id type after-list state InactiveExit ActiveEnter ActiveExit perpetual
#   InactiveEnter restarts
# the four timestamps are CLOCK_MONOTONIC microseconds, 0 = never happened;
# perpetual is the unit Perpetual property (yes, no, or - when not reported);
# restarts is the service NRestarts property (0 for other unit types).
#
# Ordering rule (systemd src/core/job.c job_is_runnable and transaction.c): the
# manager starts a job only after every job of its After= units that is in the
# same transaction has finished. So when both units ran in one boot and the
# dependency began activating no later than the unit (D.InactiveExit <=
# U.InactiveExit), the dependency must have finished no later than
# U.InactiveExit: at ActiveEnter, or for a oneshot without RemainAfterExit,
# which never becomes active (systemd src/core/service.c
# service_enter_exited_or_stop), at InactiveEnter, when its start job ends. A
# dependency that began after the unit was never queued with it, so it is
# reported as "late" and not counted as a violation. A service dependency that
# was restarted (NRestarts > 0) had its first start job fail, which releases
# the units ordered After= it (src/core/job.c); its timestamps belong to the
# restart, so such an edge is reported as "restarted" and not counted.

# shellcheck disable=SC2034 # SDB_SKIP_REASON and SDB_BOOT_STATE are read by the suites.
SDB_UNIT_TYPES="service,target,socket,mount,path,timer,swap"

# sdb_is_uint <value>: 0 when the value is a non-empty decimal number.
sdb_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# sdb_prereq: set SDB_SKIP_REASON and return 1 when the suite cannot run.
sdb_prereq() {
    SDB_SKIP_REASON=""
    sdb_comm=$(cat "${SDB_PROC1_COMM:-/proc/1/comm}" 2>/dev/null || true)
    if [ "$sdb_comm" != systemd ]; then
        SDB_SKIP_REASON="PID 1 is '${sdb_comm:-unreadable}', not systemd"
        return 1
    fi
    if [ "$(id -u 2>/dev/null)" != 0 ]; then
        SDB_SKIP_REASON="not running as root (uid $(id -u 2>/dev/null))"
        return 1
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        SDB_SKIP_REASON="systemctl is not installed"
        return 1
    fi
    if ! command -v systemd-analyze >/dev/null 2>&1; then
        SDB_SKIP_REASON="systemd-analyze is not installed (packagegroup-qcom-utilities on systemd images)"
        return 1
    fi
    return 0
}

# sdb_wait_boot <timeout-s>: poll is-system-running until boot is finished.
# Returns 0 for running or degraded, 1 on timeout while still starting,
# 3 when the manager reports another state (maintenance, stopping, offline).
sdb_wait_boot() {
    SDB_BOOT_STATE=""
    SDB_BOOT_WAITED=0
    sdb_w0=$(get_monotonic_seconds)
    echo "[cmd] $(shell_quote_argv "$(command -v systemctl)" is-system-running) (every 2 s for up to ${1} s on the monotonic clock, each call bounded to 30 s)"
    while :; do
        SDB_BOOT_STATE=$(run_with_timeout 30 systemctl is-system-running 2>/dev/null || true)
        SDB_BOOT_WAITED=$(($(get_monotonic_seconds) - sdb_w0))
        case "$SDB_BOOT_STATE" in
            running|degraded) return 0 ;;
            starting|initializing|"") ;;
            *) return 3 ;;
        esac
        if [ "$SDB_BOOT_WAITED" -ge "$1" ]; then
            return 1
        fi
        sleep 2
    done
}

# sdb_run <out-file> <cmd> [arg...]: print the command line (resolved path,
# shell quoted) before it runs, run it with stdout and stderr to <out-file>,
# then print its exit status. Returns the status of the command.
sdb_run() {
    sdb_rout=$1
    shift
    sdb_rbin=$(command -v "$1" 2>/dev/null) || sdb_rbin=$1
    shift
    echo "[cmd] $(shell_quote_argv "$sdb_rbin" "$@") >$(shell_quote_argv "$sdb_rout") 2>&1"
    "$sdb_rbin" "$@" >"$sdb_rout" 2>&1
    sdb_rrc=$?
    echo "[cmd] exit $sdb_rrc"
    return "$sdb_rrc"
}

# sdb_default_target <evidence-dir>: set DEFAULT_TARGET from systemctl
# get-default, empty when the command fails, with the command printed.
sdb_default_target() {
    DEFAULT_TARGET=""
    if sdb_run "$1/get-default.txt" systemctl get-default; then
        DEFAULT_TARGET=$(head -n 1 "$1/get-default.txt")
    fi
    log_info "Default target: ${DEFAULT_TARGET:-unknown} (get-default output: $(head -n 2 "$1/get-default.txt" 2>/dev/null | tr '\n' ' '))"
}

# sdb_prop <evidence-dir> <property> [unit]: set SDB_PROP to the property of
# the unit, or of the manager without [unit], with the command printed; empty
# when the command fails.
sdb_prop() {
    SDB_PROP=""
    sdb_pf="$1/prop-$2${3:+-$3}.txt"
    if [ -n "${3:-}" ]; then
        sdb_run "$sdb_pf" systemctl show -p "$2" -- "$3"
    else
        sdb_run "$sdb_pf" systemctl show -p "$2"
    fi || return 0
    SDB_PROP=$(sed -n "s/^$2=//p" "$sdb_pf" | head -n 1)
}

# sdb_list_units <out-file>: write unit names to <out-file>, one per line. One
# list-units call per unit type so a manager that rejects a comma separated -t
# list still answers; each command line and its exit status go to the console
# and stderr to $SDB_DIAG for the failure report.
sdb_list_units() {
    sdb_lout=$1
    : >"$sdb_lout"
    for sdb_t in $(printf '%s' "$SDB_UNIT_TYPES" | tr ',' ' '); do
        set -- list-units --all --plain --no-legend --no-pager --full -t "$sdb_t"
        echo "[cmd] $(shell_quote_argv "$(command -v systemctl)" "$@") 2>>$(shell_quote_argv "${SDB_DIAG:-/dev/null}")"
        systemctl "$@" >"$sdb_lout.raw" 2>>"${SDB_DIAG:-/dev/null}"
        sdb_lrc=$?
        echo "[cmd] exit $sdb_lrc, $(awk 'END { print NR }' "$sdb_lout.raw") line(s)"
        awk -v t="$sdb_t" '{ for (i = 1; i <= NF; i++) { p = index($i, "." t); if (p > 0 && p == length($i) - length(t)) { print $i; break } } }' \
            "$sdb_lout.raw" >>"$sdb_lout"
        rm -f "$sdb_lout.raw"
    done
}

# sdb_show_units <unit>...: print the properties of the given units; the
# command line and its exit status go to stderr, the systemctl stderr to
# $SDB_DIAG.
sdb_show_units() {
    # "--" ends the options: the root mount is named -.mount (and the root
    # slice -.slice), which systemctl would otherwise parse as an option and
    # reject the whole call with "invalid option -- '.'".
    set -- show --no-pager -p Id,Type,After,ActiveState,InactiveExitTimestampMonotonic,ActiveEnterTimestampMonotonic,ActiveExitTimestampMonotonic,Perpetual,InactiveEnterTimestampMonotonic,NRestarts -- "$@"
    echo "[cmd] $(shell_quote_argv "$(command -v systemctl)" "$@") 2>>$(shell_quote_argv "${SDB_DIAG:-/dev/null}")" >&2
    systemctl "$@" 2>>"${SDB_DIAG:-/dev/null}"
    sdb_src=$?
    echo "[cmd] exit $sdb_src" >&2
    return "$sdb_src"
}

# sdb_props_to_table: convert "Key=Value" blocks on stdin to the table rows.
# Blocks are separated by blank lines (as systemctl show prints them); Id= may
# appear anywhere inside its block.
sdb_props_to_table() {
    awk '
    function flush() {
        if (id != "")
            printf "%s\t%s\t%s\t%s\t%.0f\t%.0f\t%.0f\t%s\t%.0f\t%d\n", id, (ty == "" ? "-" : ty), (af == "" ? "-" : af), (st == "" ? "-" : st), iex, aem, aex, (pe == "" ? "-" : pe), ien, nr
        id = ""; ty = ""; af = ""; st = ""; iex = 0; aem = 0; aex = 0; pe = ""; ien = 0; nr = 0
    }
    /^$/ { flush(); next }
    {
        i = index($0, "="); if (i == 0) next
        k = substr($0, 1, i - 1); v = substr($0, i + 1)
        if (k == "Id") id = v
        else if (k == "Type") ty = v
        else if (k == "After") af = v
        else if (k == "ActiveState") st = v
        else if (k == "InactiveExitTimestampMonotonic") iex = v + 0
        else if (k == "ActiveEnterTimestampMonotonic") aem = v + 0
        else if (k == "ActiveExitTimestampMonotonic") aex = v + 0
        else if (k == "Perpetual") pe = v
        else if (k == "InactiveEnterTimestampMonotonic") ien = v + 0
        else if (k == "NRestarts") nr = v + 0
    }
    END { flush() }'
}

# sdb_show_batch <out-table> <count> <unit>...: append the rows of one batch.
# When the batch yields fewer rows than units (one bad name makes systemctl
# drop the whole call), every unit is shown on its own so no unit, such as
# sysinit.target, is silently lost; the shortfall and stderr go to the console.
sdb_show_batch() {
    sdb_out="$1"
    sdb_want="$2"
    shift 2
    sdb_tmp="${sdb_out}.batch"
    sdb_show_units "$@" | sdb_props_to_table >"$sdb_tmp"
    sdb_got=$(wc -l <"$sdb_tmp" | tr -d ' ')
    if [ "$sdb_got" -ge "$sdb_want" ]; then
        cat "$sdb_tmp" >>"$sdb_out"
        rm -f "$sdb_tmp"
        return 0
    fi
    echo "[sdb] batch of $sdb_want unit(s) gave $sdb_got row(s); showing each unit on its own"
    tail -n 5 "$SDB_DIAG" | sed 's/^/    stderr: /'
    for sdb_one in "$@"; do
        sdb_show_units "$sdb_one" | sdb_props_to_table >>"$sdb_out"
    done
    rm -f "$sdb_tmp"
    return 0
}

# sdb_snapshot <out-table>: write the snapshot table; returns 1 when empty.
# Unit names are shown in batches of 100 (a long argument list is not needed
# to be accepted by PID 1); a batch that yields nothing is retried per unit.
# On an empty result the counts and the stderr of systemctl are printed.
sdb_snapshot() {
    SDB_DIAG="${1}.diag"
    : >"$SDB_DIAG"
    sdb_all="${1}.names"
    sdb_list_units "$sdb_all"
    sdb_n=$(wc -l <"$sdb_all" | tr -d ' ')
    : >"$1"
    sdb_batch=""
    sdb_cnt=0
    while IFS= read -r sdb_u; do
        [ -n "$sdb_u" ] || continue
        sdb_batch="$sdb_batch $sdb_u"
        sdb_cnt=$((sdb_cnt + 1))
        if [ "$sdb_cnt" -ge 100 ]; then
            # shellcheck disable=SC2086
            sdb_show_batch "$1" "$sdb_cnt" $sdb_batch
            sdb_batch=""
            sdb_cnt=0
        fi
    done <"$sdb_all"
    if [ -n "$sdb_batch" ]; then
        # shellcheck disable=SC2086
        sdb_show_batch "$1" "$sdb_cnt" $sdb_batch
    fi
    if [ ! -s "$1" ] && [ "$sdb_n" -gt 0 ]; then
        echo "[sdb] batched show gave no rows for $sdb_n unit(s); retrying per unit (first 50)"
        for sdb_u in $(head -n 50 "$sdb_all"); do
            sdb_show_units "$sdb_u" | sdb_props_to_table >>"$1"
        done
    fi
    if [ ! -s "$1" ]; then
        echo "[sdb] snapshot empty: list-units named $sdb_n unit(s), table rows 0, systemctl: $(systemctl --version 2>&1 | head -n 1)"
        echo "[sdb] first unit names: $(head -n 5 "$sdb_all" | tr '\n' ' ')"
        echo "[sdb] systemctl stderr tail:"
        tail -n 15 "$SDB_DIAG" | sed 's/^/    /'
        return 1
    fi
    echo "[sdb] snapshot: $sdb_n unit(s) listed, $(wc -l <"$1" | tr -d ' ') row(s)"
    if [ "$(wc -l <"$1" | tr -d ' ')" -lt "$sdb_n" ]; then
        echo "[sdb] units without a row (first 10):"
        awk -F '\t' 'FNR == NR { have[$1] = 1; next } !($0 in have) { print "    " $0 }' "$1" "$sdb_all" | head -n 10
        tail -n 10 "$SDB_DIAG" | sed 's/^/    stderr: /'
    fi
    return 0
}

# sdb_check_order <table> <report>: check After= ordering of every unit that
# ran. Writes VIOLATION/LATE/RESTARTED/NOTRUN lines and one SUMMARY line to
# <report>.
# Returns 0 without violation and with at least one checked edge, 1 with a
# violation, 2 when the table has no started unit or no checked edge.
sdb_check_order() {
    awk -F '\t' '
    function fin(u) {
        if (aem[u] > 0) return aem[u]
        if (ty[u] == "oneshot" && ien[u] >= iex[u] && ien[u] > 0) return ien[u]
        return 0
    }
    { id[NR] = $1; ty[$1] = $2; af[$1] = $3; st[$1] = $4; iex[$1] = $5 + 0; aem[$1] = $6 + 0; aex[$1] = $7 + 0; ien[$1] = $9 + 0; nrs[$1] = $10 + 0; n = NR }
    END {
        for (r = 1; r <= n; r++) {
            u = id[r]
            if (iex[u] > 0 && fin(u) > 0) ran++
            else { notrun++; if (notrun <= 40) nr = nr " " u }
        }
        for (r = 1; r <= n; r++) {
            u = id[r]
            if (!(iex[u] > 0 && fin(u) > 0)) continue
            m = split(af[u], d, " ")
            for (k = 1; k <= m; k++) {
                x = d[k]
                if (x == "-" || x == u || !(x in iex)) continue
                if (!(iex[x] > 0 && fin(x) > 0)) continue
                edges++
                if (iex[x] > iex[u]) { late++; if (late <= 20) printf "LATE %s start=%.0f After %s start=%.0f (not queued with it)\n", u, iex[u], x, iex[x]; continue }
                if (fin(x) > iex[u] && nrs[x] > 0) {
                    # not a checked edge: the timestamps belong to the restart
                    edges--; rst++
                    if (rst <= 20) printf "RESTARTED %s start=%.0f After %s NRestarts=%d finished=%.0f (first start of the dependency failed, not counted)\n", u, iex[u], x, nrs[x], fin(x)
                    continue
                }
                if (fin(x) > iex[u]) {
                    viol++
                    printf "VIOLATION %s InactiveExit=%.0f After %s InactiveExit=%.0f finished=%.0f overlap_us=%.0f\n", u, iex[u], x, iex[x], fin(x), fin(x) - iex[u]
                }
            }
        }
        if (notrun > 0) printf "NOTRUN %d unit(s) never started or unfinished, first:%s\n", notrun, nr
        printf "SUMMARY units=%d ran=%d edges=%d violations=%d late=%d restarted=%d notrun=%d\n", n, ran, edges, viol, late, rst, notrun
        if (ran == 0 || edges == 0) exit 2
        exit (viol > 0 ? 1 : 0)
    }' "$1" >"$2"
}

# sdb_summary_field <report> <name>: value of a SUMMARY field.
sdb_summary_field() {
    awk -v k="$2" '$1 == "SUMMARY" { for (i = 2; i <= NF; i++) { split($i, a, "="); if (a[1] == k) { print a[2]; exit } } }' "$1"
}

# sdb_unit_field <table> <unit> <column>: one column (5 iex, 6 aem, 7 aex).
sdb_unit_field() {
    awk -F '\t' -v u="$2" -v c="$3" '$1 == u { print $c; exit }' "$1"
}

# sdb_check_targets <table> <report>: sysinit < basic < multi-user (< graphical
# when it started) by ActiveEnterTimestampMonotonic. One line per target.
# Returns 0 ordered, 1 violated, 2 a mandatory target never became active.
sdb_check_targets() {
    awk -F '\t' '
    { aem[$1] = $6 + 0 }
    END {
        n = split("sysinit.target basic.target multi-user.target graphical.target", t, " ")
        prev = ""; rc = 0
        for (i = 1; i <= n; i++) {
            u = t[i]
            if (aem[u] == 0) {
                if (i == 4) { printf "TARGET %s not started (optional)\n", u; continue }
                printf "TARGET %s never became active\n", u; rc = 2; continue
            }
            printf "TARGET %s ActiveEnter=%.0f\n", u, aem[u]
            if (prev != "" && aem[prev] > aem[u]) { printf "VIOLATION %s (%.0f) activated before %s (%.0f)\n", u, aem[u], prev, aem[prev]; if (rc == 0) rc = 1 }
            prev = u
        }
        exit rc
    }' "$1" >"$2"
}

# sdb_chain_ms: stdin = critical-chain output, stdout = "col unit ms" per
# chain line, ms from the text after "@" ("1min 2.5s", "950ms", "12us") and 1
# when a "+" duration follows. systemd src/analyze/analyze-critical-chain.c
# list_dependencies_print prints "@" as times->activating (InactiveExit) when
# the unit has a "+" duration and as times->activated (ActiveEnter) otherwise,
# both less the userspace start.
sdb_chain_ms() {
    awk '
    function tms(s,    n, a, i, t, v, tot) {
        n = split(s, a, " "); tot = 0
        for (i = 1; i <= n; i++) {
            t = a[i]
            if (t ~ /^[0-9.]+h$/) { v = t; sub(/h$/, "", v); tot += v * 3600000 }
            else if (t ~ /^[0-9.]+min$/) { v = t; sub(/min$/, "", v); tot += v * 60000 }
            else if (t ~ /^[0-9.]+ms$/) { v = t; sub(/ms$/, "", v); tot += v }
            else if (t ~ /^[0-9.]+us$/) { v = t; sub(/us$/, "", v); tot += v / 1000 }
            else if (t ~ /^[0-9.]+s$/) { v = t; sub(/s$/, "", v); tot += v * 1000 }
        }
        return tot
    }
    /^[^@]*[A-Za-z0-9_@\\:.-]+\.(target|service|mount|socket|path|timer|swap|slice|scope|device)[^@]*@/ {
        line = $0
        match(line, /[A-Za-z0-9_@\\:.-]+\.(target|service|mount|socket|path|timer|swap|slice|scope|device)/)
        col = RSTART; unit = substr(line, RSTART, RLENGTH)
        # the time follows the first "@" after the unit name: a template
        # instance (serial-getty@ttyMSM0.service) has its own "@"
        rest = substr(line, RSTART + RLENGTH)
        rest = substr(rest, index(rest, "@") + 1)
        # the tree is drawn with "`-" and "|-": drop that dash, so "`--.mount"
        # gives "-.mount" and "`-local-fs.target" gives "local-fs.target"
        if (col > 1 && substr(unit, 1, 1) == "-" && index("`|", substr(line, col - 1, 1)) > 0) {
            unit = substr(unit, 2); col++
        }
        p = index(rest, " +"); plus = 0
        if (p > 0) { rest = substr(rest, 1, p - 1); plus = 1 }
        printf "%d %s %.3f %d\n", col, unit, tms(rest), plus
    }'
}

# sdb_chain_check <chain-ms-file> <table> <report>: checks the critical-chain
# text against the unit timestamps.
# Parent: the nearest earlier chain line with a smaller column.
# VIOLATION: an entry printed later than its parent while its InactiveExit is
# not later than the parent InactiveExit (it was queued with the parent), or
# while either InactiveExit is unknown (missing from the table or zero).
# LATE (not a failure): both InactiveExit values are known and the entry began
# after the parent started. systemd analyze-critical-chain.c builds the tree
# from After= and filters only on the finish time, so such an After= unit
# (run-user-N.mount, wpa_supplicant.service on LAVA boards) is printed under
# its parent without an ordering guarantee.
# PERPETUAL (not a failure): the entry or its parent has Perpetual=yes. PID 1
# creates these units (-.slice, system.slice, -.mount, init.scope) active at
# startup (systemd src/core/slice.c slice_enumerate_perpetual, mount.c
# mount_enumerate_perpetual) and no job ever starts them, so their timestamps
# record enumeration order, not job ordering. Chain units missing from the
# snapshot (slices are not listed) are shown first and appended to <table>.
# Gap: the distance between an entry and the head in the chain text must equal
# the distance of their InactiveExit (entries with "+") or ActiveEnter
# timestamps within 2 ms, for non-oneshot units active in the table.
# Returns 0 consistent, 1 not, 2 empty chain.
sdb_chain_check() {
    awk -F '\t' 'FILENAME == ARGV[1] { have[$1] = 1; next } { split($0, f, " "); if (!(f[2] in have)) { have[f[2]] = 1; print f[2] } }' "$2" "$1" >"${3}.missing"
    if [ -s "${3}.missing" ]; then
        echo "[sdb] chain unit(s) not in the snapshot, shown on their own: $(tr '\n' ' ' <"${3}.missing")"
        while IFS= read -r sdb_cu; do
            sdb_show_units "$sdb_cu" | sdb_props_to_table >>"$2"
        done <"${3}.missing"
    fi
    rm -f "${3}.missing"
    awk -F '\t' -v tol=2 '
    FILENAME == ARGV[1] { split($0, f, " "); cn++; col[cn] = f[1]; cu[cn] = f[2]; cm[cn] = f[3] + 0; pl[cn] = f[4] + 0; next }
    { ty[$1] = $2; st[$1] = $4; iex[$1] = $5 + 0; aem[$1] = $6 + 0; pe[$1] = $8 }
    END {
        if (cn == 0) { print "CHAIN empty, no unit with an @ time"; exit 2 }
        rc = 0
        for (i = 1; i <= cn; i++) {
            par = 0
            for (j = i - 1; j >= 1; j--) if (col[j] < col[i]) { par = j; break }
            if (par > 0 && cm[i] > cm[par] + 0.001 && (pe[cu[i]] == "yes" || pe[cu[par]] == "yes")) {
                printf "PERPETUAL chain %s @%.3fms under %s @%.3fms: Perpetual=yes unit, created by PID 1 at startup and never started by a job, ordering not applicable\n", cu[i], cm[i], cu[par], cm[par]
            } else if (par > 0 && cm[i] > cm[par] + 0.001 && iex[cu[i]] > 0 && iex[cu[par]] > 0 && iex[cu[i]] > iex[cu[par]]) {
                printf "LATE chain %s @%.3fms began after its parent %s started, not queued with it, ordering not applicable\n", cu[i], cm[i], cu[par]
            } else if (par > 0 && cm[i] > cm[par] + 0.001) {
                printf "VIOLATION chain %s @%.3fms is later than its parent %s @%.3fms\n", cu[i], cm[i], cu[par], cm[par]; rc = 1
            }
            ki = pl[i] ? iex[cu[i]] : aem[cu[i]]; k1 = pl[1] ? iex[cu[1]] : aem[cu[1]]
            if (i > 1 && st[cu[i]] == "active" && ty[cu[i]] != "oneshot" && ki > 0 && k1 > 0 && st[cu[1]] == "active") {
                want = (k1 - ki) / 1000; got = cm[1] - cm[i]
                d = want - got; if (d < 0) d = -d
                checked++
                if (d > tol) { printf "VIOLATION chain gap head-%s: text %.3fms, timestamps %.3fms (diff %.3f > %d)\n", cu[i], got, want, d, tol; rc = 1 }
            }
        }
        printf "CHAIN entries=%d gap_checked=%d\n", cn, checked
        exit rc
    }' "$1" "$2" >"$3"
}

# sdb_show_report <label> <file> <max-lines>: print a report to the console.
sdb_show_report() {
    if [ -s "$2" ]; then
        echo "[$1] $(awk 'END { print NR }' "$2") line(s), first $3:"
        head -n "$3" "$2" | sed 's/^/    /'
    else
        echo "[$1] empty"
    fi
}

# sdb_begin <boot-timeout-s> <evidence-dir>: print the target identity, apply
# the SKIP rules and wait for the end of boot. Finishes the test with SKIP
# when a prerequisite is missing and with FAIL when boot did not finish
# (timeout, or a maintenance/stopping/offline manager state); returns 0
# otherwise.
sdb_begin() {
    mkdir -p "$2" || {
        test_result_record FAIL "cannot create evidence directory $2"
        test_result_finish
    }
    log_info "Target: $(uname -srm 2>/dev/null) host=$(hostname 2>/dev/null) uid=$(id -u 2>/dev/null) PID1=$(cat /proc/1/comm 2>/dev/null)"
    log_info "systemd: $(systemctl --version 2>/dev/null | head -n 1)"
    if ! sdb_prereq; then
        test_result_record SKIP "$SDB_SKIP_REASON"
        test_result_finish
    fi
    log_info "Waiting up to ${1}s for is-system-running (running or degraded)"
    sdb_wait_boot "$1"
    sdb_rc=$?
    case "$sdb_rc" in
        0) log_info "is-system-running: $SDB_BOOT_STATE" ;;
        1)
            test_result_record FAIL "boot did not finish within ${1}s (waited ${SDB_BOOT_WAITED}s), is-system-running='${SDB_BOOT_STATE}', jobs: $(systemctl list-jobs --no-pager 2>/dev/null | head -n 5 | tr '\n' ';')"
            test_result_finish
            ;;
        *)
            # maintenance (rescue or emergency target), stopping, offline:
            # PID 1 is systemd (checked above), so the boot did not complete
            test_result_record FAIL "boot did not complete: is-system-running='${SDB_BOOT_STATE}', failed units: $(systemctl list-units --failed --plain --no-legend --no-pager 2>/dev/null | awk '{ print $1 }' | head -n 5 | tr '\n' ' ')"
            test_result_finish
            ;;
    esac
    return 0
}

# sdb_take <evidence-dir> <tag>: snapshot, order check and target check with
# console output. Sets SDB_TABLE, SDB_ORDER_RC, SDB_TARGET_RC and the report
# paths. Returns 1 when the snapshot is empty.
sdb_take() {
    SDB_TABLE="$1/units-$2.tsv"
    SDB_ORDER_REPORT="$1/order-$2.txt"
    SDB_TARGET_REPORT="$1/targets-$2.txt"
    if ! sdb_snapshot "$SDB_TABLE"; then
        return 1
    fi
    sdb_check_order "$SDB_TABLE" "$SDB_ORDER_REPORT"
    SDB_ORDER_RC=$?
    sdb_check_targets "$SDB_TABLE" "$SDB_TARGET_REPORT"
    SDB_TARGET_RC=$?
    return 0
}

# sdb_judge_order <label>: record the verdict of the last sdb_take order check.
sdb_judge_order() {
    sdb_sum=$(grep '^SUMMARY' "$SDB_ORDER_REPORT" | head -n 1)
    echo "[order $1] $sdb_sum"
    grep -E '^(NOTRUN|LATE|RESTARTED)' "$SDB_ORDER_REPORT" | head -n 10 | sed 's/^/    /'
    case "$SDB_ORDER_RC" in
        0) test_result_record PASS "$1: After= ordering honoured ($sdb_sum)" ;;
        1)
            grep '^VIOLATION' "$SDB_ORDER_REPORT" | head -n 20 | sed 's/^/    /'
            test_result_record FAIL "$1: $(sdb_summary_field "$SDB_ORDER_REPORT" violations) After= ordering violation(s), first: $(grep -m 1 '^VIOLATION' "$SDB_ORDER_REPORT")"
            ;;
        *) test_result_record FAIL "$1: no checkable After= edge between started units ($sdb_sum)" ;;
    esac
}

# sdb_judge_targets <label>: record the verdict of the last target check.
sdb_judge_targets() {
    sed 's/^/    /' "$SDB_TARGET_REPORT"
    case "$SDB_TARGET_RC" in
        0) test_result_record PASS "$1: sysinit.target < basic.target < multi-user.target activation order" ;;
        1) test_result_record FAIL "$1: target order violated: $(grep -m 1 '^VIOLATION' "$SDB_TARGET_REPORT")" ;;
        *) test_result_record FAIL "$1: mandatory target never became active: $(grep -m 1 'never became' "$SDB_TARGET_REPORT")" ;;
    esac
}

# sdb_usage_error <message>: bad CLI option, publish FAIL.
sdb_usage_error() {
    test_result_record FAIL "$1"
    test_result_finish
}
