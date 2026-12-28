#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Helpers for the Qualcomm qcom_stats DDR statistics debugfs interface.
#
# drivers/soc/qcom/qcom_stats.c creates <debugfs>/qcom_stats/ddr_stats for
# qcom,rpmh-stats nodes when the always-on processor publishes the DDR stats
# magic key in message RAM. Each read sends the QMP "ddr freqsync" request
# when the node references an AOSS QMP, so durations are current. Lines are:
#   DDR LPM Stat Name:0x<name>\tcount:<n>\tDuration (ticks):<ticks>
#   DDR Freq <mhz>Mhz:\tCP IDX:<idx>\tcount:<n>\tDuration (ticks):<ticks>
# Frequency entries with a zero count are not printed. Durations are in Arm
# generic timer ticks.

# shellcheck disable=SC2034 # DDR_STATS_* results are read by sourcing runners.
DDR_STATS_REASON=""

# ddr_stats_dt_nodes <output-file>
# List enabled qcom stats DT nodes as "<node-dir>|<compatible>" lines.
# Returns 1 when no node is present.
ddr_stats_dt_nodes() {
    dsdn_list=$(dt_list_compatible_nodes '(^|[[:space:]])qcom,([[:alnum:]]+-)?rpmh?-stats([[:space:]]|$)' regex) || return 1
    : >"$1"
    for dsdn_node in $dsdn_list; do
        printf '%s|%s\n' "$dsdn_node" "$(dt_property_text "$dsdn_node" compatible 2>/dev/null | tr '\n' ' ')" >>"$1"
    done
    [ -s "$1" ]
}

# ddr_stats_layout_has_ddr <compatible-list>
# Return 0 when the driver match data for the compatible exports ddr_stats.
# Only the generic qcom,rpmh-stats layout sets ddr_stats_offset; the
# sdm845 RPMh layout and RPM layouts do not.
ddr_stats_layout_has_ddr() {
    case " $1 " in
        *" qcom,sdm845-rpmh-stats "*) return 1 ;;
        *" qcom,rpmh-stats "*) return 0 ;;
    esac
    return 1
}

# ddr_stats_parse <ddr_stats-file> <normalized-output> <malformed-output>
# Read ddr_stats once and normalize each entry to one line:
#   lpm <name-hex> <count> <duration-ticks>
#   freq <mhz>:<cp-idx> <count> <duration-ticks>
# Lines matching neither format are written to the malformed file.
# Returns: 0 parsed with at least one entry, 1 read failure, 2 malformed or
# empty content. Sets DDR_STATS_REASON on failure.
ddr_stats_parse() {
    DDR_STATS_REASON=""
    dsp_raw="$2.raw"
    if ! cat "$1" >"$dsp_raw" 2>"$2.err"; then
        DDR_STATS_REASON="reading $1 failed: $(head -n 1 "$2.err" 2>/dev/null)"
        return 1
    fi
    awk -v bad="$3" '
        {
            line = $0
            gsub(/\t/, " ", line)
            if (line ~ /^[[:space:]]*$/) {
                next
            }
            if (match(line, /^DDR LPM Stat Name:0x[0-9a-fA-F]+ +count:[0-9]+ +Duration \(ticks\):[0-9]+ *$/)) {
                split(line, w, " ")
                sub(/^Name:/, "", w[4])
                name = w[4]
                sub(/^count:/, "", w[5])
                count = w[5]
                sub(/^\(ticks\):/, "", w[7])
                dur = w[7]
                print "lpm", tolower(name), count, dur
                entries++
                next
            }
            if (match(line, /^DDR Freq [0-9]+Mhz: +CP IDX:[0-9]+ +count:[0-9]+ +Duration \(ticks\):[0-9]+ *$/)) {
                split(line, w, " ")
                mhz = w[3]
                sub(/Mhz:$/, "", mhz)
                cp = w[5]
                sub(/^IDX:/, "", cp)
                count = w[6]
                sub(/^count:/, "", count)
                dur = w[8]
                sub(/^\(ticks\):/, "", dur)
                print "freq", mhz ":" cp, count, dur
                entries++
                next
            }
            print $0 > bad
            badn++
        }
        END {
            if (badn > 0) {
                exit 2
            }
            if (entries == 0) {
                exit 3
            }
        }
    ' "$dsp_raw" >"$2"
    dsp_rc=$?
    case "$dsp_rc" in
        0)
            return 0
            ;;
        2)
            DDR_STATS_REASON="$1 has lines in neither the LPM nor the frequency format, first: $(head -n 1 "$3")"
            return 2
            ;;
        *)
            DDR_STATS_REASON="$1 reported no DDR LPM or frequency entries"
            return 2
            ;;
    esac
}

# ddr_stats_compare <before> <after> <delta-output>
# Compare two normalized snapshots. Every entry of the first snapshot must
# still be present with non-decreasing count and duration. Writes one line per
# entry of the second snapshot: "<type> <key> <count-delta> <duration-delta>".
# Snapshots may also carry "sleep" lines from qcom_sleep_stats_append.
# Sets DDR_STATS_FREQ_TICKS (sum of frequency duration deltas),
# DDR_STATS_LPM_COUNT (sum of LPM count deltas) and DDR_STATS_REASON.
# Returns 0 when monotonic, 1 when an entry vanished or went backwards.
ddr_stats_compare() {
    DDR_STATS_REASON=""
    DDR_STATS_FREQ_TICKS=0
    DDR_STATS_LPM_COUNT=0
    awk -v out="$3" '
        FNR == NR {
            key = $1 " " $2
            bc[key] = $3
            bd[key] = $4
            next
        }
        {
            key = $1 " " $2
            seen[key] = 1
            pc = (key in bc) ? bc[key] : 0
            pd = (key in bd) ? bd[key] : 0
            dc = $3 - pc
            dd = $4 - pd
            if (dc < 0 || dd < 0) {
                printf "regressed %s count %s->%s duration %s->%s\n", key, pc, $3, pd, $4
                bad = 1
            }
            printf "%s %s %.0f %.0f\n", $1, $2, dc, dd > out
            if ($1 == "freq") {
                ft += dd
            } else if ($1 == "lpm") {
                lc += dc
            }
        }
        END {
            for (k in bc) {
                if (!(k in seen)) {
                    printf "vanished %s count %s duration %s\n", k, bc[k], bd[k]
                    bad = 1
                }
            }
            printf "totals %.0f %.0f\n", ft, lc
            exit bad
        }
    ' "$1" "$2" >"$3.check"
    dsc_rc=$?
    dsc_totals=$(awk '$1 == "totals" { print $2, $3 }' "$3.check")
    DDR_STATS_FREQ_TICKS=${dsc_totals% *}
    DDR_STATS_LPM_COUNT=${dsc_totals#* }
    if [ "$dsc_rc" -ne 0 ]; then
        DDR_STATS_REASON=$(grep -v '^totals ' "$3.check" | head -n 1)
        return 1
    fi
    return 0
}

# ddr_stats_avg_mhz <delta-file>
# Print the residency-weighted average DDR frequency in MHz of a delta file,
# or nothing when no frequency residency accumulated.
ddr_stats_avg_mhz() {
    awk '
        $1 == "freq" && $4 > 0 {
            split($2, k, ":")
            w += $4
            s += k[1] * $4
        }
        END {
            if (w > 0) {
                printf "%.0f\n", s / w
            }
        }
    ' "$1"
}

# ddr_stats_freq_total <snapshot>
# Print the total frequency residency ticks of a normalized snapshot.
ddr_stats_freq_total() {
    awk '$1 == "freq" { t += $4 } END { printf "%.0f\n", t }' "$1"
}

# ddr_stats_wait_advance <ddr_stats-file> <reference> <output> <timeout-s> <malformed> [vote-samples] [vote-seconds]
# Without a freqsync the always-on processor publishes frequency residency
# when DDR changes frequency. Sample once a second until the total frequency
# residency exceeds that of the <reference> snapshot, leaving the last sample
# in <output>. With [vote-samples], each sample from the second second until
# [vote-seconds] (default <timeout-s>) also appends one
# ddr_stats_icc_ddr_votes snapshot to [vote-samples], so the DDR vote is
# sampled across a load running meanwhile. Sets DDR_STATS_WAITED to the
# monotonic seconds waited. Returns 0 when it advanced, 1 on timeout and 2
# when a read fails (DDR_STATS_REASON).
ddr_stats_wait_advance() {
    dswa_ref=$(ddr_stats_freq_total "$2")
    dswa_start=$(get_monotonic_seconds)
    DDR_STATS_WAITED=0
    while :; do
        ddr_stats_parse "$1" "$3" "$5" || return 2
        DDR_STATS_WAITED=$(($(get_monotonic_seconds) - dswa_start))
        if [ -n "${6:-}" ] && [ "$DDR_STATS_WAITED" -ge 1 ] && [ "$DDR_STATS_WAITED" -le "${7:-$4}" ]; then
            ddr_stats_icc_ddr_votes_sample "$6" || true
        fi
        [ "$(ddr_stats_freq_total "$3")" -gt "$dswa_ref" ] && return 0
        [ "$DDR_STATS_WAITED" -lt "$4" ] || return 1
        sleep 1
    done
}

# ddr_stats_icc_ddr_votes <output>
# Write "<node> <avg> <peak>" for the DDR (ebi) nodes of the interconnect
# summary to <output>. These aggregated bandwidth votes set the DDR
# frequency. Providers with dynamic node IDs name them "ebi@<provider>". Returns 1 when the summary is unreadable or lists no ebi node,
# with the cause in DDR_STATS_ICC_REASON.
ddr_stats_icc_ddr_votes() {
    DDR_STATS_ICC_REASON=""
    : >"$1"
    if ! dsiv_dir=$(interconnect_debugfs_dir); then
        DDR_STATS_ICC_REASON="interconnect_summary and interconnect_graph are not readable under /sys/kernel/debug/interconnect"
        return 1
    fi
    awk '
        /^[^[:space:]-]/ && $1 ~ /(^|_)ebi([.@_]|$)/ && NF >= 3 {
            print $1, $(NF - 1), $NF
            found = 1
        }
        END {
            exit !found
        }' "$dsiv_dir/interconnect_summary" >"$1" 2>/dev/null && return 0
    dsiv_nodes=$(awk '/^[^[:space:]-]/ && NF >= 3 { n++ } END { print n + 0 }' \
        "$dsiv_dir/interconnect_summary" 2>/dev/null)
    DDR_STATS_ICC_REASON="$dsiv_dir/interconnect_summary lists ${dsiv_nodes:-0} nodes but no ebi node"
    return 1
}

# ddr_stats_icc_ddr_votes_sample <samples>
# Append one ddr_stats_icc_ddr_votes snapshot ("<node> <avg> <peak>" lines)
# to <samples>. Returns 1, with DDR_STATS_ICC_REASON, when the votes are
# unreadable.
ddr_stats_icc_ddr_votes_sample() {
    ddr_stats_icc_ddr_votes "$1.snap" || return 1
    cat "$1.snap" >>"$1"
}

# ddr_stats_icc_ddr_votes_sample_until <samples> <deadline>
# Append one ddr_stats_icc_ddr_votes snapshot to <samples> once a second
# until the monotonic second <deadline> (get_monotonic_seconds), and return
# only then, also when the votes are unreadable, so the call can stand in for
# the sleep of a measurement window.
ddr_stats_icc_ddr_votes_sample_until() {
    while [ "$(get_monotonic_seconds)" -lt "$2" ]; do
        ddr_stats_icc_ddr_votes_sample "$1" || true
        sleep 1
    done
}

# ddr_stats_icc_ddr_votes_median <samples> <output>
# Write "<node> <avg> <peak>" to <output> for each DDR node of <samples>
# (ddr_stats_icc_ddr_votes_sample snapshots), with the lower median of its
# avg and of its peak votes over the snapshots, in first-seen node order, so
# a vote that one snapshot caught in a transition does not decide a note.
# Sets DDR_STATS_ICC_SNAPSHOTS to the number of snapshots of the least
# sampled node. Returns 1, leaving <output> empty, when <samples> has none.
ddr_stats_icc_ddr_votes_median() {
    DDR_STATS_ICC_SNAPSHOTS=0
    : >"$2"
    [ -s "$1" ] || return 1
    awk '
        # sorted_at(a, c, r): sort a[1..c] in place, return the r-th smallest.
        function sorted_at(a, c, r,    i, j, x) {
            for (i = 2; i <= c; i++) {
                x = a[i]
                for (j = i - 1; j >= 1 && a[j] > x; j--) a[j + 1] = a[j]
                a[j + 1] = x
            }
            return a[r]
        }
        NF >= 3 && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
            if (!($1 in c)) order[++nodes] = $1
            k = ++c[$1]
            avg[$1, k] = $2 + 0
            peak[$1, k] = $3 + 0
        }
        END {
            for (i = 1; i <= nodes; i++) {
                n = order[i]
                split("", a)
                split("", p)
                for (k = 1; k <= c[n]; k++) {
                    a[k] = avg[n, k]
                    p[k] = peak[n, k]
                }
                r = int((c[n] + 1) / 2)
                printf "%s %.0f %.0f\n", n, sorted_at(a, c[n], r), sorted_at(p, c[n], r)
            }
        }
    ' "$1" >"$2"
    [ -s "$2" ] || return 1
    DDR_STATS_ICC_SNAPSHOTS=$(awk '{ c[$1]++ } END { for (n in c) if (!m || c[n] < m) m = c[n]; print m + 0 }' "$1")
}

# ddr_stats_icc_ddr_consumers <output>
# Write the consumer rows of the DDR (ebi) nodes of the interconnect summary,
# "<node> <consumer> <avg> <peak>" in kBps sorted by peak, highest first, so
# a test can name the client that holds the DDR vote. Returns 1 when the
# summary is unreadable or lists no consumer of an ebi node.
ddr_stats_icc_ddr_consumers() {
    : >"$1"
    dsic_dir=$(interconnect_debugfs_dir) || return 1
    awk '
        /^[^[:space:]-]/ {
            node = ($1 ~ /(^|_)ebi([.@_]|$)/) ? $1 : ""
            next
        }
        node != "" && /^[[:space:]]+[^[:space:]]/ && NF >= 3 && $NF ~ /^[0-9]+$/ && $(NF - 1) ~ /^[0-9]+$/ {
            print node, $1, $(NF - 1), $NF
        }' "$dsic_dir/interconnect_summary" 2>/dev/null | sort -k4,4nr >"$1"
    [ -s "$1" ]
}

# ddr_stats_icc_unsynced_providers
# Print the platform devices of the Qualcomm interconnect providers whose
# state_synced reads 0, space separated. Until sync_state runs, a provider
# keeps its nodes at the boot-time bandwidth whatever the consumers vote.
# Returns 1 when none is unsynced or state_synced is not exposed.
ddr_stats_icc_unsynced_providers() {
    dsiu_out=""
    dsiu_nodes=$(dt_list_qcom_icc_provider_nodes 2>/dev/null) || return 1
    for dsiu_node in $dsiu_nodes; do
        dsiu_dev=$(find_platform_device_for_dt_node "$dsiu_node" 2>/dev/null) || continue
        [ "$(read_first_line "$dsiu_dev/state_synced")" = 0 ] && dsiu_out="$dsiu_out ${dsiu_dev##*/}"
    done
    [ -n "$dsiu_out" ] || return 1
    printf '%s\n' "${dsiu_out# }"
}

# ddr_stats_vote_note <before-votes> <during-votes> [label]
# Print why no residency was published, from two ddr_stats_icc_ddr_votes
# files (or ddr_stats_icc_ddr_votes_median results) for before and during a
# memory load. [label], such as "median of 9 snapshots", says how the votes
# were taken. When either file is empty, print DDR_STATS_ICC_REASON instead.
ddr_stats_vote_note() {
    if [ ! -s "$1" ] || [ ! -s "$2" ]; then
        [ -n "${DDR_STATS_ICC_REASON:-}" ] || return 0
        printf 'the interconnect DDR vote is unknown: %s\n' "$DDR_STATS_ICC_REASON"
        return 0
    fi
    dsvn_before=$(tr '\n' ' ' <"$1")
    dsvn_during=$(tr '\n' ' ' <"$2")
    dsvn_label=${3:+${3}; }
    if [ "$dsvn_before" = "$dsvn_during" ]; then
        printf 'the interconnect DDR vote (%snode avg peak, kBps: %s) did not change under the load, so nothing asked DDR to change frequency\n' "$dsvn_label" "${dsvn_before% }"
    else
        printf 'the interconnect DDR vote (%snode avg peak, kBps) changed under the load (%s-> %s) but the always-on processor published no residency\n' "$dsvn_label" "$dsvn_before" "${dsvn_during% }"
    fi
}

# ddr_stats_ticks_above <delta-file> <mhz>
# Print the frequency residency ticks of a delta file accumulated at DDR
# frequencies above <mhz>, 0 when there are none.
ddr_stats_ticks_above() {
    awk -v floor="$2" '
        $1 == "freq" && $4 > 0 {
            split($2, k, ":")
            if (k[1] + 0 > floor + 0) {
                t += $4
            }
        }
        END {
            printf "%.0f\n", t
        }
    ' "$1"
}

# ddr_stats_freq_count <delta-file>
# Print the number of distinct DDR frequencies with residency in a delta file.
ddr_stats_freq_count() {
    awk '
        $1 == "freq" && $4 > 0 {
            split($2, k, ":")
            if (!(k[1] in seen)) {
                seen[k[1]] = 1
                n++
            }
        }
        END {
            print n + 0
        }
    ' "$1"
}

# ddr_stats_load_rise <idle-delta> <load-delta> <snapshot>
# Classify whether DDR scaled up under load, from the idle and load window
# delta files and the latest normalized <snapshot>. Prints
#   "<state> <top-mhz> <idle-median-mhz> <idle-p90-mhz> <idle-share-above>
#    <load-share-above> <load-median-mhz> <idle-share-top> <load-share-top>
#    <listed> <idle-share-above-median> <load-share-above-median>"
# where the medians and <idle-p90-mhz> are residency-weighted nearest-rank
# percentiles (the lowest frequency with at least 50% or 90% of the window's
# residency at or below it), the shares above are the percentage of each
# window's residency above <idle-p90-mhz>, the shares top are the percentage
# at <top-mhz>, <top-mhz> is the highest frequency <snapshot> lists,
# <listed> is the number of frequencies it lists and the shares above median
# are the percentage of each window's residency above <idle-median-mhz>.
# ddr_stats hides frequencies never used since boot, so <top-mhz> is the
# highest one used so far. The rule is modelled on the median-above-idle-p90
# rule BWMON and MEMLAT use for sampled votes, in this order:
#   single  <snapshot> lists one frequency: DDR has not changed frequency
#           since boot, so it did not scale under the load either.
#   at-top  the idle median is <top-mhz>: DDR already sat at its ceiling
#           while idle, so it could not scale higher.
#   raised  the load window spends more than twice the idle share of its
#           residency above <idle-p90-mhz>, and at least 10% (the share the
#           p90 leaves above it), so a sliver of time above a single idle
#           level is not a rise; or the load median is <top-mhz> while the
#           idle median is below it; or, when <idle-p90-mhz> is <top-mhz>
#           (more than 10% of idle at the top, nothing can lie above it),
#           the load share above <idle-median-mhz>, or at <top-mhz>, is
#           more than twice the idle share there. Idle keeps at most half
#           of its residency above its median, so a load that moves most of
#           its residency up to a middle level counts as well as one that
#           moves it to the top.
#   flat    otherwise. A load window that only repeats the idle mix is not a
#           rise.
# Returns 1 when either window has no frequency residency.
ddr_stats_load_rise() {
    awk '
        # wpct(r, t, num, den): the lowest frequency of residency map r
        # (total t) with at least num/den of t at or below it.
        function wpct(r, t, num, den,    f, fs, n, a, b, x, cum) {
            n = 0
            for (f in r) fs[++n] = f + 0
            for (a = 2; a <= n; a++) {
                x = fs[a]
                for (b = a - 1; b >= 1 && fs[b] > x; b--) fs[b + 1] = fs[b]
                fs[b + 1] = x
            }
            cum = 0
            for (a = 1; a <= n; a++) {
                cum += r[fs[a]]
                if (cum * den >= t * num) return fs[a]
            }
            return fs[n]
        }
        FILENAME == ARGV[3] {
            if ($1 == "freq") {
                split($2, k, ":")
                if (!((k[1] + 0) in listed)) {
                    listed[k[1] + 0] = 1
                    nl++
                }
                if (k[1] + 0 > top) top = k[1] + 0
            }
            next
        }
        $1 == "freq" && $4 > 0 {
            split($2, k, ":")
            if (FILENAME == ARGV[1]) {
                it += $4
                ir[k[1] + 0] += $4
            } else {
                lt += $4
                lr[k[1] + 0] += $4
            }
        }
        END {
            if (!it || !lt || !top) exit 1
            imed = wpct(ir, it, 1, 2)
            p90 = wpct(ir, it, 9, 10)
            lmed = wpct(lr, lt, 1, 2)
            for (f in ir) if (f + 0 > p90) ia += ir[f]
            for (f in lr) if (f + 0 > p90) la += lr[f]
            for (f in ir) if (f + 0 >= top) itop += ir[f]
            for (f in lr) if (f + 0 >= top) ltop += lr[f]
            for (f in ir) if (f + 0 > imed) iam += ir[f]
            for (f in lr) if (f + 0 > imed) lam += lr[f]
            ishare = 100 * ia / it
            lshare = 100 * la / lt
            itshare = 100 * itop / it
            ltshare = 100 * ltop / lt
            imshare = 100 * iam / it
            lmshare = 100 * lam / lt
            if (nl < 2) state = "single"
            else if (imed >= top) state = "at-top"
            else if (lshare > 2 * ishare && lshare >= 10) state = "raised"
            else if (lmed >= top) state = "raised"
            else if (p90 >= top && (lmshare > 2 * imshare || ltshare > 2 * itshare)) state = "raised"
            else state = "flat"
            printf "%s %d %d %d %.1f %.1f %d %.1f %.1f %d %.1f %.1f\n", state, top, imed, p90, ishare, lshare, lmed, itshare, ltshare, nl, imshare, lmshare
        }
    ' "$1" "$2" "$3"
}

# ddr_stats_kernel_errors <kernel-log> <output>
# Write to <output> the qcom_stats and AOSS QMP errors of a kernel log
# excerpt: fault blocks through these drivers (kernel_log_filter_faults) and
# their dev_err lines, such as "qcom_aoss_qmp c300000.power-management: ucore
# did not ack channel" from a failed freqsync. Returns 0 when one was found,
# 1 when none was, 2 when the log is unreadable.
ddr_stats_kernel_errors() {
    [ -r "$1" ] || return 2
    kernel_log_filter_faults "$1" 'qcom_stats|qcom_ddr_stats|qcom_aoss|qmp_send' >"$2.faults" 2>/dev/null || : >"$2.faults"
    {
        cat "$2.faults"
        kernel_log_select_lines "$1" \
            '(^|[]:][[:space:]]*)(qcom_stats|qcom_aoss_qmp) [^ ]+: .*([Aa]ck|[Oo]pen|[Ff]ail|[Tt]ime(d)? ?out|[Ii]nvalid|[Uu]nsupported|[Uu]nable|match)' \
            "$2.faults" || true
    } >"$2"
    [ -s "$2" ]
}

# ddr_stats_residency_table <delta-file>
# Print "<mhz>MHz=<percent>%" for each frequency with residency in the delta.
ddr_stats_residency_table() {
    awk '
        $1 == "freq" && $4 > 0 {
            split($2, k, ":")
            r[k[1]] += $4
            w += $4
        }
        END {
            for (m in r) {
                printf "%sMHz=%.1f%%\n", m, 100 * r[m] / w
            }
        }
    ' "$1" | sort -t M -k 1,1n | tr '\n' ' '
}

# qcom_sleep_stat_field <stat-file> <Count|Accumulated Duration>
# Print one field of a qcom_stats sleep stats file such as ddr, aosd or cxsd.
qcom_sleep_stat_field() {
    awk -v want="$2" '
        index($0, want ":") == 1 {
            v = substr($0, length(want) + 2)
            gsub(/[[:space:]]/, "", v)
            if (v ~ /^[0-9]+$/) {
                print v
                found = 1
            }
            exit
        }
        END {
            exit !found
        }
    ' "$1" 2>/dev/null
}

# ddr_stats_load_start <seconds> <workers> <dir>
# Start bounded memory bandwidth workers: each copies 16 MiB blocks from
# /dev/zero to /dev/null until a monotonic deadline <seconds> away. PIDs are
# kept in DDR_STATS_LOAD_PIDS, and ddr_stats_load_wait reaps them.
# Kept for existing callers. New code uses memory_load_workers_start and
# memory_load_workers_stop (functestlib), which forward the stop to the
# running tool and report each worker's status.
# These helpers hide a failed dd worker and leave a running dd after
# ddr_stats_load_stop.
# TODO: remove ddr_stats_load_start/wait/stop once the DDR_Freq_Response_KPI,
# DDR_Stats_Concurrent_Read_Validation and DDR_Stats_Stability_Validation
# suites use memory_load_workers_start/stop and check MEMORY_LOAD_FAILED;
# ddr_stats_ticks_above then has no caller either.
ddr_stats_load_start() {
    DDR_STATS_LOAD_PIDS=""
    DDR_STATS_LOAD_SECONDS=$1
    DDR_STATS_LOAD_DIR=$3
    dsls_i=0
    while [ "$dsls_i" -lt "$2" ]; do
        (
            dsls_end=$(($(get_monotonic_seconds) + $1))
            while [ "$(get_monotonic_seconds)" -lt "$dsls_end" ]; do
                dd if=/dev/zero of=/dev/null bs=16M count=32 2>/dev/null || exit 1
            done
        ) >"$3/load-worker-$dsls_i.log" 2>&1 &
        DDR_STATS_LOAD_PIDS="$DDR_STATS_LOAD_PIDS $!"
        dsls_i=$((dsls_i + 1))
    done
}

# ddr_stats_load_wait
# Wait for the load workers through wait_pids_bounded, at most 30s past the
# load duration, with each "<pid> <status>" in <dir>/load-status.txt.
# Returns 1 when a worker failed or had to be stopped.
ddr_stats_load_wait() {
    [ -n "${DDR_STATS_LOAD_PIDS:-}" ] || return 0
    dslw_rc=0
    # shellcheck disable=SC2086 # One word per PID.
    wait_pids_bounded "$((DDR_STATS_LOAD_SECONDS + 30))" "$DDR_STATS_LOAD_DIR/load-status.txt" \
        $DDR_STATS_LOAD_PIDS || dslw_rc=1
    awk '$2 != 0 { bad = 1 } END { exit bad }' "$DDR_STATS_LOAD_DIR/load-status.txt" || dslw_rc=1
    DDR_STATS_LOAD_PIDS=""
    return "$dslw_rc"
}

# ddr_stats_load_stop
# Stop any remaining load workers, for cleanup callbacks.
ddr_stats_load_stop() {
    for dsls_pid in $DDR_STATS_LOAD_PIDS; do
        kill "$dsls_pid" 2>/dev/null || true
    done
    for dsls_pid in $DDR_STATS_LOAD_PIDS; do
        wait "$dsls_pid" 2>/dev/null || true
    done
    DDR_STATS_LOAD_PIDS=""
}

# ddr_stats_locate <evidence-dir>
# Find the ddr_stats file of the bound qcom_stats device. Loads a modular
# qcom_stats driver when it is not bound (DDR_STATS_MODULE_LOADED=1) and mounts
# debugfs when needed (through debugfs_root_mount_owned). Call
# ddr_stats_release from cleanup. Sets DDR_STATS_FILE, DDR_STATS_DIR,
# DDR_STATS_DEVICE (the sysfs platform device of the stats node),
# DDR_STATS_REASON and DDR_STATS_FREQSYNC (1 when the node has qcom,qmp, so
# every read refreshes the durations, else 0). Without qcom,qmp it sets
# DDR_STATS_QMP_HINT to the device-tree change that would enable freqsync,
# and DDR_STATS_QMP_MISSING=1 when an AOSS QMP node exists that the stats
# node could reference, so stale residency is a fixable DT integration gap.
# Returns: 0 found, 2 not applicable or unavailable prerequisite, including
# firmware that publishes no ddr_stats, 1 failure on applicable hardware.
ddr_stats_locate() {
    DDR_STATS_FILE=""
    DDR_STATS_FREQSYNC=""
    DDR_STATS_QMP_HINT=""
    DDR_STATS_QMP_MISSING=0
    DDR_STATS_DIR=""
    DDR_STATS_DEVICE=""
    DDR_STATS_REASON=""
    dsl_nodes="$1/qcom-stats-nodes.log"
    if ! ddr_stats_dt_nodes "$dsl_nodes"; then
        DDR_STATS_REASON="No enabled qcom,rpmh-stats or qcom,*rpm-stats node is present in the runtime device tree"
        return 2
    fi
    while IFS='|' read -r dsl_node dsl_compat; do
        log_info "[ddr-stats DT] node=$dsl_node compatible=$dsl_compat"
    done <"$dsl_nodes"
    dsl_node=""
    while IFS='|' read -r dsl_n dsl_compat; do
        if ddr_stats_layout_has_ddr "$dsl_compat"; then
            dsl_node=$dsl_n
            break
        fi
    done <"$dsl_nodes"
    if [ -z "$dsl_node" ]; then
        DDR_STATS_REASON="The qcom stats node layout exports no DDR statistics (only qcom,rpmh-stats does): $(cut -d'|' -f2 "$dsl_nodes" | tr '\n' ' ')"
        return 2
    fi
    if ! dsl_dev=$(find_platform_device_for_dt_node "$dsl_node"); then
        DDR_STATS_REASON="qcom,rpmh-stats node $dsl_node has no platform device"
        return 1
    fi
    DDR_STATS_DEVICE=$dsl_dev
    dsl_drv=$(platform_device_driver_name "$dsl_dev" || true)
    if [ -z "$dsl_drv" ]; then
        dsl_cfg=$(kernel_config_state CONFIG_QCOM_STATS 2>/dev/null || printf '%s\n' unknown)
        if [ "$dsl_cfg" != y ] && ! is_module_loaded qcom_stats &&
           command -v modprobe >/dev/null 2>&1 && modprobe qcom_stats >/dev/null 2>&1; then
            DDR_STATS_MODULE_LOADED=1
            log_info "Loaded the qcom_stats module for this test"
            dsl_drv=$(platform_device_driver_name "$dsl_dev" || true)
        fi
        if [ -z "$dsl_drv" ]; then
            case "$dsl_cfg" in
                n)
                    DDR_STATS_REASON="CONFIG_QCOM_STATS is disabled although the device tree declares qcom,rpmh-stats; enable CONFIG_QCOM_STATS"
                    ;;
                *)
                    DDR_STATS_REASON="$(basename "$dsl_dev") is not bound to qcom_stats (CONFIG_QCOM_STATS=$dsl_cfg), check the module and the AOSS QMP dependency"
                    ;;
            esac
            return 1
        fi
    fi
    if [ "$dsl_drv" != qcom_stats ]; then
        DDR_STATS_REASON="$(basename "$dsl_dev") is bound to unexpected driver $dsl_drv"
        return 1
    fi
    log_info "[ddr-stats] $(basename "$dsl_dev") is bound to qcom_stats"
    if [ -e "$dsl_node/qcom,qmp" ]; then
        DDR_STATS_FREQSYNC=1
        log_info "[ddr-stats] $dsl_node has qcom,qmp, each read requests a duration freqsync from the always-on processor"
    else
        DDR_STATS_FREQSYNC=0
        dsl_aoss=$(dt_list_compatible_nodes '(^|[[:space:]])qcom,([a-z0-9]+-)?aoss-qmp([[:space:]]|$)' regex 2>/dev/null | head -n 1)
        if [ -n "$dsl_aoss" ]; then
            DDR_STATS_QMP_MISSING=1
            DDR_STATS_QMP_HINT="the stats node ${dsl_node##*/} has no qcom,qmp although AOSS QMP ${dsl_aoss##*/} exists, add qcom,qmp = <&aoss_qmp> to it so each read requests a freqsync"
        else
            DDR_STATS_QMP_HINT="the stats node ${dsl_node##*/} has no qcom,qmp and the device tree has no AOSS QMP node, so reads cannot request a freqsync"
        fi
        log_info "[ddr-stats] $dsl_node has no qcom,qmp, durations are only as fresh as the always-on processor's own updates"
    fi
    if ! debugfs_root_mount_owned; then
        DDR_STATS_REASON="debugfs is not mounted and cannot be mounted on /sys/kernel/debug; CONFIG_DEBUG_FS and root access are needed to read qcom_stats"
        return 2
    fi
    DDR_STATS_DIR="$DEBUGFS_ROOT/qcom_stats"
    if [ ! -d "$DDR_STATS_DIR" ]; then
        DDR_STATS_REASON="qcom_stats is bound but $DDR_STATS_DIR is missing or not readable by uid $(id -u)"
        if [ "$(id -u)" -ne 0 ]; then
            return 2
        fi
        return 1
    fi
    DDR_STATS_FILE="$DDR_STATS_DIR/ddr_stats"
    if [ ! -e "$DDR_STATS_FILE" ]; then
        DDR_STATS_REASON="$DDR_STATS_FILE is missing: the always-on processor firmware does not publish the DDR stats magic key in message RAM"
        return 2
    fi
    return 0
}

# ddr_stats_release
# Undo ddr_stats_locate side effects: unmount an owned debugfs mount and
# unload a qcom_stats module loaded by the test. Returns 1 on failure.
ddr_stats_release() {
    dsr_rc=0
    debugfs_release_owned_mount || dsr_rc=1
    if [ "${DDR_STATS_MODULE_LOADED:-0}" -eq 1 ]; then
        if modprobe -r qcom_stats >/dev/null 2>&1; then
            DDR_STATS_MODULE_LOADED=0
        else
            dsr_rc=1
        fi
    fi
    return "$dsr_rc"
}

# qcom_sleep_stats_append <stats-dir> <snapshot>
# Append "sleep <name> <count> <accumulated-ticks>" for each SoC sleep stats
# file of a qcom,rpmh-stats node (ddr, aosd, cxsd) present in <stats-dir> to
# a normalized ddr_stats snapshot, so ddr_stats_compare checks them too. The
# driver adds the time of an ongoing sleep to the accumulated duration, so
# both fields only grow. Returns 1 when a present file cannot be read and 2
# when it lacks the Count or Accumulated Duration field (DDR_STATS_REASON).
qcom_sleep_stats_append() {
    for qssa_name in ddr aosd cxsd; do
        qssa_file="$1/$qssa_name"
        [ -e "$qssa_file" ] || continue
        if ! cat "$qssa_file" >"$2.sleep" 2>"$2.sleep.err"; then
            DDR_STATS_REASON="reading $qssa_file failed: $(head -n 1 "$2.sleep.err" 2>/dev/null)"
            return 1
        fi
        if ! awk -v n="$qssa_name" '
            $1 == "Count:" && $2 ~ /^[0-9]+$/ { c = $2 }
            $1 == "Accumulated" && $2 == "Duration:" && $3 ~ /^[0-9]+$/ { a = $3 }
            END {
                if (c == "" || a == "") {
                    exit 1
                }
                print "sleep", n, c, a
            }' "$2.sleep" >>"$2"; then
            DDR_STATS_REASON="$qssa_file has no numeric Count or Accumulated Duration field: $(tr '\n' ' ' <"$2.sleep")"
            return 2
        fi
    done
    return 0
}

# ddr_stats_sample <ddr_stats-file> <stats-dir> <snapshot> <malformed>
# Take one normalized snapshot of ddr_stats plus the SoC sleep stats.
# Returns the ddr_stats_parse or qcom_sleep_stats_append status, with
# DDR_STATS_REASON set on failure.
ddr_stats_sample() {
    ddr_stats_parse "$1" "$3" "$4" || return $?
    qcom_sleep_stats_append "$2" "$3"
}

# ddr_stats_read_loop <ddr_stats-file> <stats-dir> <end-monotonic-s> <interval> <prefix>
# Reader worker for concurrency tests. Samples ddr_stats and the SoC sleep
# stats every <interval> seconds (fractions allowed) until the monotonic
# deadline and checks every sample against this reader's previous one. Writes
# "reads=<n> status=<ok|read-error|regressed>" to <prefix>.summary, the first
# problem to <prefix>.problem and keeps the last sample in <prefix>.last.
# Returns 1 on the first read error or counter regression.
ddr_stats_read_loop() {
    dsrl_reads=0
    dsrl_status=ok
    : >"$5.problem"
    rm -f "$5.last"
    while [ "$(get_monotonic_seconds)" -lt "$3" ]; do
        if ! ddr_stats_sample "$1" "$2" "$5.cur" "$5.malformed"; then
            dsrl_status=read-error
            printf 'read %s: %s\n' "$((dsrl_reads + 1))" "$DDR_STATS_REASON" >"$5.problem"
            break
        fi
        dsrl_reads=$((dsrl_reads + 1))
        if [ -f "$5.last" ] && ! ddr_stats_compare "$5.last" "$5.cur" "$5.delta"; then
            dsrl_status=regressed
            printf 'read %s: %s\n' "$dsrl_reads" "$DDR_STATS_REASON" >"$5.problem"
            cp "$5.last" "$5.before-regression" 2>/dev/null || true
            cp "$5.cur" "$5.after-regression" 2>/dev/null || true
            break
        fi
        mv -f "$5.cur" "$5.last" || {
            dsrl_status=read-error
            printf 'read %s: cannot keep the sample in %s.last\n' "$dsrl_reads" "$5" >"$5.problem"
            break
        }
        sleep "$4" 2>/dev/null || sleep 1
    done
    printf 'reads=%s status=%s\n' "$dsrl_reads" "$dsrl_status" >"$5.summary"
    [ "$dsrl_status" = ok ]
}

# ddr_stats_dominant_mhz <delta-file>
# Print the DDR frequency in MHz with the most residency in a delta file, or
# nothing when no frequency residency accumulated.
ddr_stats_dominant_mhz() {
    awk '
        $1 == "freq" && $4 > 0 {
            split($2, k, ":")
            r[k[1]] += $4
        }
        END {
            for (m in r) {
                if (r[m] > best) {
                    best = r[m]
                    top = m
                }
            }
            if (best > 0) {
                print top
            }
        }
    ' "$1"
}

# ddr_stats_icc_vote_level <votes-file>
# Print "<avg-sum> <peak-max>" in kBps over the ebi nodes of a
# ddr_stats_icc_ddr_votes file. Returns 1 when the file lists no node.
ddr_stats_icc_vote_level() {
    awk '
        $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
            a += $2
            if ($3 > p) {
                p = $3
            }
            n++
        }
        END {
            if (!n) {
                exit 1
            }
            printf "%.0f %.0f\n", a, p
        }' "$1" 2>/dev/null
}
