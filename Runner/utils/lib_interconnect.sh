#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Interconnect vote tracing, interconnect_summary consistency checks and
# Qualcomm bandwidth monitor (qcom-bwmon, drivers/soc/qcom/icc-bwmon.c)
# discovery, with qcom_bwmon_update tracing per test phase. Source after
# functestlib.sh, whose interconnect_debugfs_dir, dt_list_compatible_nodes,
# dt_opp_table_peaks, find_platform_device_for_dt_node,
# platform_device_driver_name, get_clock_ns, get_monotonic_seconds, the
# keyed_samples_* and tracefs_instance_* helpers it uses.

# Compatibles of the CPU and LLCC bandwidth monitors qcom-bwmon binds.
BWMON_COMPATIBLE_ERE='(^|[[:space:]])qcom,([[:alnum:]_-]+-(cpu|llcc)-bwmon|msm8998-bwmon|sdm845-bwmon)([[:space:]]|$)'

# bwmon_bound_devices <nodes-out> <devices-out>
# Find every enabled bandwidth monitor node of the runtime device tree and
# write its directory to <nodes-out>. For each one bound to qcom-bwmon, write
# "<device> <top-peak-kBps> <node>" to <devices-out>, the top being the highest
# opp-peak-kBps of its OPP table ("-" when the table is unreadable). Print one
# "<node> <reason>" line on stdout for each node without a platform device or
# bound to another driver. Returns 2 when the device tree has no such node,
# 1 when a node is not bound to qcom-bwmon, 0 when all of them are.
bwmon_bound_devices() {
    : >"$1" || return 1
    : >"$2" || return 1
    # A fixed-string scan is fast, the expression then keeps the exact compatibles.
    dt_list_compatible_nodes bwmon fixed 2>/dev/null |
        while IFS= read -r bbd_node; do
            dt_property_text "$bbd_node" compatible 2>/dev/null | grep -Eq "$BWMON_COMPATIBLE_ERE" &&
                printf '%s\n' "$bbd_node"
        done >"$1"
    [ -s "$1" ] || return 2
    bbd_rc=0
    while IFS= read -r bbd_node; do
        [ -n "$bbd_node" ] || continue
        if ! bbd_dev=$(find_platform_device_for_dt_node "$bbd_node"); then
            printf '%s %s\n' "$bbd_node" "has no platform device, check CONFIG_QCOM_ICC_BWMON and the node's reg and interrupts"
            bbd_rc=1
            continue
        fi
        bbd_drv=$(platform_device_driver_name "$bbd_dev" 2>/dev/null || true)
        if [ "$bbd_drv" != qcom-bwmon ]; then
            printf '%s %s\n' "$bbd_node" "is bound to '${bbd_drv:-no driver}' instead of qcom-bwmon, check dmesg for its probe error"
            bbd_rc=1
            continue
        fi
        bbd_top=-
        if bbd_peaks=$(dt_opp_table_peaks "$bbd_node"); then
            bbd_top=$(printf '%s\n' "$bbd_peaks" | awk '$2 + 0 > max + 0 { max = $2 } END { print max + 0 }')
        fi
        printf '%s %s %s\n' "${bbd_dev##*/}" "$bbd_top" "$bbd_node" >>"$2"
    done <"$1"
    return "$bbd_rc"
}

# bwmon_opp_peaks <node>
# Print the distinct opp-peak-kBps values of the first interconnect path of
# the OPP table of bandwidth monitor <node>, ascending, the only votes
# qcom-bwmon can make (bwmon_intr_thread selects an OPP and
# dev_pm_opp_set_opp votes its bandwidth). Returns 1 when the table is
# unreadable.
bwmon_opp_peaks() {
    bop_table=$(dt_opp_table_peaks "$1") || return 1
    printf '%s\n' "$bop_table" | awk '$2 ~ /^[0-9]+$/ { print $2 }' | sort -un
}

# bwmon_consumer_ere <devices-file>
# Print an extended regular expression matching exactly the device names in
# the first column of <devices-file>, dots escaped, for the
# interconnect_summary consumer helpers. Returns 1 for an empty file.
bwmon_consumer_ere() {
    [ -s "${1:-}" ] || return 1
    awk '{ gsub(/\./, "\\.", $1); printf "%s%s", sep, $1; sep = "|" } END { printf "\n" }' "$1"
}

# bwmon_drivers_bound <devices-file>
# Returns 0 when every device listed in <devices-file> is still bound to
# qcom-bwmon, otherwise prints the ones that are not and returns 1.
bwmon_drivers_bound() {
    bdb_rc=0
    while read -r bdb_dev _; do
        [ -n "$bdb_dev" ] || continue
        bdb_drv=$(readlink "/sys/bus/platform/devices/$bdb_dev/driver" 2>/dev/null)
        if [ "${bdb_drv##*/}" != qcom-bwmon ]; then
            printf '%s\n' "$bdb_dev"
            bdb_rc=1
        fi
    done <"$1"
    return "$bdb_rc"
}

# bwmon_is_llcc <node>
# Returns 0 when bandwidth monitor <node> is an LLCC monitor, which counts the
# DDR traffic of every master, not of one CPU cluster. Only the first, most
# specific compatible (qcom,<soc>-llcc-bwmon) decides: the BWMONv5 fallback
# qcom,sc7280-llcc-bwmon also follows some CPU monitors, such as
# qcom,shikra-cpu-bwmon.
bwmon_is_llcc() {
    dt_property_text "${1:-}" compatible 2>/dev/null | awk '{ print $1; exit }' |
        grep -Eq '^qcom,[[:alnum:]_-]+-llcc-bwmon$'
}

# bwmon_idle_reference <file> <device> <highest|majority>
# Print the settled idle vote of <device> from the "<device> <median-kBps>"
# lines of <file>, one line per idle window: the highest median, or the lower
# median of the medians (the level most idle windows sit at, which a vote held
# in a minority of the windows cannot move). Returns 1 when <device> has no
# line.
bwmon_idle_reference() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] || return 1
    awk -v d="$2" -v how="${3:-highest}" '
        $1 == d && $2 ~ /^[0-9]+$/ { v[++n] = $2 + 0 }
        END {
            if (n == 0) exit 1
            for (a = 2; a <= n; a++) {
                x = v[a]
                for (b = a - 1; b >= 1 && v[b] > x; b--) v[b + 1] = v[b]
                v[b + 1] = x
            }
            print (how == "majority") ? v[int((n + 1) / 2)] : v[n]
        }
    ' "$1"
}

# bwmon_idle_baseline <summary> <consumer-ere> <windows> <seconds> <trace> <medians> <phase> [dense]
# Sample <windows> consecutive idle windows of <seconds> each into <trace>,
# the last one as <phase> and the earlier ones as "<phase>-<n>", and append
# one "<device> <median-kBps>" line per device and window to <medians>.
# With [dense] each window is one continuous interconnect_vote_trace, which
# sees a vote that toggles between OPPs every few tens of ms, else one
# interconnect_vote_sample_window snapshot about every 500 ms; sample the
# windows judged against this baseline the same way. Taken before the first
# load, "bwmon_idle_reference <medians> <device> majority" is then a settled
# idle vote that neither a vote held into a minority of these windows nor
# any later window can move. Returns 3 for an invalid window count, else as
# the sampler.
bwmon_idle_baseline() {
    is_unsigned_number "${3:-}" && [ "$3" -gt 0 ] && [ -n "${7:-}" ] || return 3
    is_unsigned_number "${4:-}" || return 3
    bib_n=1
    while [ "$bib_n" -le "$3" ]; do
        bib_phase="$7-$bib_n"
        [ "$bib_n" -lt "$3" ] || bib_phase=$7
        if [ "${8:-}" = dense ]; then
            bib_t0=$(get_clock_ns) || return 1
            interconnect_vote_trace "$bib_phase" "$1" "$2" "$bib_t0" "$(($4 * 1000))" "$5" || return $?
        else
            interconnect_vote_sample_window "$bib_phase" "$1" "$2" "$4" "$5" || return $?
        fi
        keyed_samples_stats "$5" "$bib_phase" 2>/dev/null | awk '{ print $1, $4 }' >>"$6"
        bib_n=$((bib_n + 1))
    done
    return 0
}

# bwmon_hold_detail <trace> <phase> <device> [min-samples] [min-span-ms] [cause]
# Describe for a failure message how <device> stayed above its settled idle
# vote in <phase> of an interconnect_vote_trace file, from the trailing
# segment of the window: the samples from the last vote change to the end.
# The vote moves only on a zone 1 or zone 3 interrupt; zone 0 has none, so
# once the traffic drops to zero it is held where the last interrupt left it
# (kernel#1732), also after a partial fall. A trailing segment of at least
# [min-samples] (default 10) samples spanning at least [min-span-ms]
# (default 1000) ms is such a hold; a shorter one means the vote was still
# changing at the end. The window must be traced densely
# (interconnect_vote_trace): interconnect_vote_sample_window takes about 6
# samples in 3 s, too few for the defaults. A window shorter than 2 s
# cannot have a 1000 ms trailing segment; bwmon_hold_min_span_ms gives the
# [min-span-ms] for it. [cause] replaces "the zero-traffic hold of
# kernel#1732" after a hold, e.g. for a vote that a load did not raise, and
# then drops the "not ..." clause of a vote still changing and the "fall"
# of too few samples, for a window that is not a fall window.
# Returns 0 for a hold, 1 for a vote still changing, 2 for an unchanged vote
# with too few samples, 3 when <device> has no sample in <phase>.
bwmon_hold_detail() {
    bhd_trace=$1
    bhd_phase=$2
    bhd_dev=$3
    bhd_min_n=${4:-10}
    bhd_min_ms=${5:-1000}
    bhd_own_cause=${6:-}
    bhd_cause=${6:-the zero-traffic hold of kernel#1732}
    # Fields: samples, changes, trailing samples, trailing start/end ms, vote.
    bhd_sum=$(awk -v p="$bhd_phase" -v d="$bhd_dev" '
        $1 == p && $2 == d {
            n++
            if (n == 1 || $3 != v) {
                if (n > 1) ch++
                v = $3
                t0 = $4
                tn = 0
            }
            tn++
            t1 = $4
        }
        END { if (n) printf "%d %d %d %.0f %.0f %s\n", n, ch + 0, tn, t0, t1, v }
    ' "$bhd_trace" 2>/dev/null)
    [ -n "$bhd_sum" ] || return 3
    # shellcheck disable=SC2086 # Six words.
    set -- $bhd_sum
    bhd_span=$(($5 - $4))
    if [ "$3" -ge "$bhd_min_n" ] && [ "$bhd_span" -ge "$bhd_min_ms" ]; then
        if [ "$2" -eq 0 ]; then
            printf 'it was held at %s kBps without a vote change in all %s samples over %s ms, %s\n' "$6" "$1" "$bhd_span" "$bhd_cause"
        else
            printf 'it was held at %s kBps without a vote change from %s ms to the end of the window, %s samples over %s ms after %s earlier change(s) (ms:vote %s), %s\n' "$6" "$4" "$3" "$bhd_span" "$2" "$(keyed_samples_changes "$bhd_trace" "$bhd_phase" "$bhd_dev" 8 || true)" "$bhd_cause"
        fi
        return 0
    fi
    if [ "$2" -gt 0 ]; then
        if [ -n "$bhd_own_cause" ]; then
            printf 'it was still changing at the end of the window, last change at %s ms (ms:vote %s)\n' "$4" "$(keyed_samples_changes "$bhd_trace" "$bhd_phase" "$bhd_dev" 8 || true)"
        else
            printf 'it was still changing above it at the end of the window, last change at %s ms (ms:vote %s), not the zero-traffic hold of kernel#1732\n' "$4" "$(keyed_samples_changes "$bhd_trace" "$bhd_phase" "$bhd_dev" 8 || true)"
        fi
        return 1
    fi
    bhd_missed="a fall the sampling missed"
    [ -z "$bhd_own_cause" ] || bhd_missed="one that moved between samples"
    printf 'it read %s kBps in all %s samples over %s ms, too few (%s samples over %s ms needed) to tell a held vote from %s\n' "$6" "$1" "$bhd_span" "$bhd_min_n" "$bhd_min_ms" "$bhd_missed"
    return 2
}

# bwmon_hold_min_span_ms <window-ms>
# Print the [min-span-ms] for bwmon_hold_detail on a window of <window-ms>:
# 1000, or half the window when it is shorter than 2000 ms, so a trailing
# segment can reach it and a held vote is not always "too few" samples.
# Returns 1 for a <window-ms> that is not a positive integer.
bwmon_hold_min_span_ms() {
    case "${1:-}" in
        ''|*[!0-9]*|0) return 1 ;;
    esac
    if [ "$1" -lt 2000 ]; then
        printf '%s\n' "$(($1 / 2))"
    else
        printf '1000\n'
    fi
}

# bwmon_idle_baseline_log <medians> <devices-file>
# Log with log_info, per device of <devices-file>, the idle-window medians of a
# bwmon_idle_baseline <medians> file and the settled idle vote, their lower
# median.
bwmon_idle_baseline_log() {
    while read -r bibl_dev _; do
        bibl_meds=$(awk -v d="$bibl_dev" '$1 == d { printf "%s%s", s, $2; s = " " }' "$1")
        bibl_ref=$(bwmon_idle_reference "$1" "$bibl_dev" majority) || bibl_ref=unsampled
        log_info "[BWMON-IDLE] $bibl_dev idle-window medians ${bibl_meds:-none} kBps, settled idle vote $bibl_ref kBps"
    done <"$2"
}

# bwmon_vote_judge <trace> <device> <idle-phase> <load-phase> <recover-phase|-> <ref-kBps|-> <top-kBps|-> [llcc]
# Judge one idle, load and recovery sequence of <device> in an
# interconnect_vote_trace file from the per-phase keyed_samples_stats. The
# vote rose when the load median is above the idle median, or above the
# settled idle vote <ref> when that is higher, so one sample above idle does
# not count. The idle maximum is no reference: a densely
# traced idle window that follows a load starts with the loaded vote for the
# few ms the driver needs to vote down, a transient of another master can
# reach any OPP, and a load that saturates the top OPP cannot exceed either.
# A load median at the top OPP therefore counts as raised whenever that
# reference is below it. It fell when the recovery minimum reached the
# settled idle vote <ref> (the idle median when "-"): a monitor that gets no
# down interrupt keeps its vote, after at most a partial fall, to the end of
# the window and never reaches it.
# For an LLCC monitor, whose idle vote follows the traffic of every DDR master,
# [llcc] is a number for the highest settled idle median of the run, which the
# recovery minimum may reach instead, or "any" when there is no such band, in
# which case the recovery median must be below the load median; "-" (default)
# for a CPU monitor. Print one line
# "<verdict> <idle min med max> <load min med max> <recover min med max> <ref>"
# with the verdict ok, ambient (an LLCC fall to its ambient level), top (the
# rise reference is at the top OPP, the vote cannot rise), no-rise, no-fall or
# unsampled. Returns 0 for ok and ambient, 1 for no-rise and no-fall, 2 for top,
# 3 for unsampled or invalid input.
bwmon_vote_judge() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] && [ -n "${4:-}" ] || return 3
    bvj_i=$(keyed_samples_stats "$1" "$3" 2>/dev/null | awk -v d="$2" '$1 == d { print $3, $4, $5 }')
    bvj_l=$(keyed_samples_stats "$1" "$4" 2>/dev/null | awk -v d="$2" '$1 == d { print $3, $4, $5 }')
    bvj_r="- - -"
    if [ "${5:--}" != - ]; then
        bvj_r=$(keyed_samples_stats "$1" "$5" 2>/dev/null | awk -v d="$2" '$1 == d { print $3, $4, $5 }')
    fi
    if [ -z "$bvj_i" ] || [ -z "$bvj_l" ] || [ -z "$bvj_r" ]; then
        printf 'unsampled %s %s %s %s\n' "${bvj_i:-- - -}" "${bvj_l:-- - -}" "${bvj_r:-- - -}" "${6:--}"
        return 3
    fi
    awk -v i="$bvj_i" -v l="$bvj_l" -v r="$bvj_r" -v ref="${6:--}" -v top="${7:--}" -v llcc="${8:--}" '
        BEGIN {
            split(i, I, " ")
            split(l, L, " ")
            split(r, R, " ")
            if (ref !~ /^[0-9]+$/) ref = I[2]
            base = (ref + 0 > I[2] + 0) ? ref + 0 : I[2] + 0
            v = "ok"
            if (top ~ /^[0-9]+$/ && base >= top + 0) {
                v = "top"
            } else if (L[2] + 0 <= base) {
                v = "no-rise"
            } else if (R[1] != "-" && R[1] + 0 > ref + 0) {
                if (llcc ~ /^[0-9]+$/ && R[1] + 0 <= llcc + 0) v = "ambient"
                else if (llcc == "any" && R[2] + 0 < L[2] + 0) v = "ambient"
                else v = "no-fall"
            }
            print v, i, l, r, ref
            exit (v == "ok" || v == "ambient") ? 0 : (v == "top") ? 2 : 1
        }
    '
}

# bwmon_irq_total <devices-file>
# Print the sum of the /proc/interrupts counters of every interrupt line whose
# action list names a device of <devices-file>. CPU bandwidth monitors of one
# SoC may share a line (IRQF_SHARED), so the total is per monitor set, not per
# monitor. Prints 0 when no line matches.
bwmon_irq_total() {
    awk -v list="$1" '
        BEGIN {
            while ((getline line < list) > 0) {
                split(line, f, " ")
                if (f[1] != "") want[f[1]] = 1
            }
            close(list)
        }
        $1 ~ /^[0-9]+:$/ {
            hit = 0
            for (d in want) {
                if (index($0, d) > 0) hit = 1
            }
            if (!hit) next
            for (i = 2; i <= NF && $i ~ /^[0-9]+$/; i++) total += $i
        }
        END { print total + 0 }
    ' /proc/interrupts 2>/dev/null || printf '0\n'
}

# bwmon_irq_lines <devices-file>
# Print one "irq=<n> count=<total> actions=<a,b>" line per /proc/interrupts
# line whose action list names a device of <devices-file>, so a log shows
# which monitors share an interrupt line and how often it fired. Returns 1
# when no line matches.
bwmon_irq_lines() {
    awk -v list="$1" '
        BEGIN {
            while ((getline line < list) > 0) {
                split(line, f, " ")
                if (f[1] != "") want[f[1]] = 1
            }
            close(list)
        }
        $1 ~ /^[0-9]+:$/ {
            acts = ""
            for (d in want) {
                if (index($0, d) > 0) acts = acts (acts == "" ? "" : ",") d
            }
            if (acts == "") next
            total = 0
            for (i = 2; i <= NF && $i ~ /^[0-9]+$/; i++) total += $i
            irq = $1
            sub(/:$/, "", irq)
            printf "irq=%s count=%d actions=%s\n", irq, total, acts
            found = 1
        }
        END { exit !found }
    ' /proc/interrupts 2>/dev/null
}

# bwmon_load_irq_delta <devices-file> <seconds> <workers> <size-MiB> <dir>
# Run <workers> memory bandwidth load workers (memory_load_workers_start) for
# <seconds> and set BWMON_IRQ_DELTA to the interrupts the bandwidth monitors
# of <devices-file> raised meanwhile (bwmon_irq_total before and after), the
# evidence that qcom-bwmon samples traffic and votes. Per interrupt line
# (bwmon_irq_lines; monitors may share one), "irq=<n> delta=<count>
# actions=<a,b>" lines go to <dir>/bwmon-irq-deltas.txt, and the worker logs
# to <dir>. Call it directly, not in a command substitution, so a cleanup
# trap can stop MEMORY_LOAD_PIDS. Returns 0 when the load ran, 1 when no
# memory load tool is available, 2 when a worker failed (MEMORY_LOAD_FAILED)
# and the delta does not reflect the intended load.
# shellcheck disable=SC2034 # BWMON_IRQ_DELTA is read by the calling suite.
bwmon_load_irq_delta() {
    BWMON_IRQ_DELTA=""
    mkdir -p "$5" 2>/dev/null || return 1
    bwmon_irq_lines "$1" >"$5/bwmon-irq-before.txt" || :
    blid_before=$(bwmon_irq_total "$1")
    memory_load_workers_start bandwidth "$2" "$3" "$4" "$5" || return 1
    sleep "$2"
    blid_rc=0
    memory_load_workers_stop || blid_rc=2
    BWMON_IRQ_DELTA=$(($(bwmon_irq_total "$1") - blid_before))
    bwmon_irq_lines "$1" >"$5/bwmon-irq-after.txt" || :
    awk '
        FNR == NR { split($2, c, "="); before[$1] = c[2]; next }
        { split($2, c, "="); printf "%s delta=%d %s\n", $1, c[2] - before[$1], $3 }
    ' "$5/bwmon-irq-before.txt" "$5/bwmon-irq-after.txt" >"$5/bwmon-irq-deltas.txt" 2>/dev/null || :
    return "$blid_rc"
}

# bwmon_trace_start <name>
# Create a private trace instance <name> recording icc_bwmon:qcom_bwmon_update
# and switch it on, so a suite can see the bandwidth every monitor measured
# behind each vote. Sets BWMON_TRACE_DIR to the instance directory. Returns 1
# when tracefs instances are unavailable, 2 when the kernel has no
# qcom_bwmon_update event.
# shellcheck disable=SC2034 # BWMON_TRACE_DIR is read by the calling suite.
bwmon_trace_start() {
    BWMON_TRACE_DIR=""
    bts_dir=$(tracefs_instance_create "$1") || return 1
    if ! tracefs_instance_enable_events "$bts_dir" icc_bwmon/qcom_bwmon_update >/dev/null; then
        tracefs_instance_remove "$bts_dir" || true
        return 2
    fi
    : >"$bts_dir/trace" 2>/dev/null || true
    if ! printf '1\n' >"$bts_dir/tracing_on" 2>/dev/null; then
        tracefs_instance_remove "$bts_dir" || true
        return 1
    fi
    BWMON_TRACE_DIR=$bts_dir
    return 0
}

# bwmon_trace_mark <phase>
# Write "testkit_phase=<phase>" to the trace_marker of BWMON_TRACE_DIR, so
# bwmon_update_events_by_phase can attribute the following events to
# <phase>. Does nothing without an instance.
bwmon_trace_mark() {
    [ -n "${BWMON_TRACE_DIR:-}" ] || return 0
    printf 'testkit_phase=%s\n' "$1" >"$BWMON_TRACE_DIR/trace_marker" 2>/dev/null || true
    return 0
}

# bwmon_trace_stop <out-file>
# Switch tracing off, save the trace of BWMON_TRACE_DIR to <out-file> and
# remove the instance. Sets BWMON_TRACE_OVERRUNS to the events the ring buffer
# dropped. Returns 1 when the trace could not be read.
# shellcheck disable=SC2034 # BWMON_TRACE_OVERRUNS is read by the calling suite.
bwmon_trace_stop() {
    BWMON_TRACE_OVERRUNS=0
    [ -n "${BWMON_TRACE_DIR:-}" ] || return 1
    printf '0\n' >"$BWMON_TRACE_DIR/tracing_on" 2>/dev/null || true
    btp_rc=0
    cat "$BWMON_TRACE_DIR/trace" >"$1" 2>/dev/null || btp_rc=1
    BWMON_TRACE_OVERRUNS=$(tracefs_instance_overruns "$BWMON_TRACE_DIR" 2>/dev/null || printf '0\n')
    tracefs_instance_remove "$BWMON_TRACE_DIR" || true
    BWMON_TRACE_DIR=""
    return "$btp_rc"
}

# bwmon_update_first_target <trace-file> <device> <phase> <le|gt> <kBps>
# Print the milliseconds from the bwmon_trace_mark of <phase> to the first
# qcom_bwmon_update event of <device> in that phase whose new target (the up
# threshold minus one) is at or below (le) or above (gt) <kBps>: the time
# the driver changed its vote, from the trace clock, independent of how
# often interconnect_summary was read. Returns 1 when no event matches.
bwmon_update_first_target() {
    [ -r "${1:-}" ] || return 1
    case "${4:-}" in
        le|gt) ;;
        *) return 1 ;;
    esac
    is_unsigned_number "${5:-}" || return 1
    awk -v dev="$2" -v ph="$3" -v op="$4" -v lim="$5" '
        function ts(    i) {
            for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+:$/) return substr($i, 1, length($i) - 1) + 0
            return -1
        }
        index($0, "tracing_mark_write: testkit_phase=") {
            p = $0
            sub(/.*testkit_phase=/, "", p)
            sub(/[[:space:]]+$/, "", p)
            if (inph) exit
            if (p == ph) {
                inph = 1
                t0 = ts()
            }
            next
        }
        inph && t0 >= 0 && index($0, "qcom_bwmon_update:") && index($0, "name=" dev " ") {
            for (i = 1; i <= NF; i++) if ($i ~ /^up_kbps=/) up = substr($i, 9) + 0
            if ((op == "le" && up - 1 <= lim + 0) || (op == "gt" && up - 1 > lim + 0)) {
                t = ts()
                if (t < 0) exit
                printf "%.0f\n", (t - t0) * 1000
                found = 1
                exit
            }
        }
        END { exit !found }
    ' "$1"
}

# bwmon_update_events_by_phase <trace-file> <device>
# Print one "<phase> events=<n> meas_kBps=<min>/<median>/<max> last=<meas>/<up>/<down>"
# line per bwmon_trace_mark phase of <trace-file> in which <device> logged
# qcom_bwmon_update events, the bandwidth the hardware measured behind its
# votes and the thresholds it was left with, or "<phase> events=0" for a
# marked phase without an event. Events before the first marker belong to
# phase "-". Returns 1 when the file has no event and no marker of <device>.
bwmon_update_events_by_phase() {
    [ -r "${1:-}" ] || return 1
    awk -v dev="$2" '
        function addphase(p) {
            if (!(p in seen)) {
                seen[p] = 1
                order[++np] = p
            }
        }
        BEGIN { phase = "-" }
        index($0, "tracing_mark_write: testkit_phase=") {
            phase = $0
            sub(/.*testkit_phase=/, "", phase)
            sub(/[[:space:]]+$/, "", phase)
            addphase(phase)
            next
        }
        index($0, "qcom_bwmon_update:") && index($0, "name=" dev " ") {
            meas = up = down = ""
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^meas_kbps=/) meas = substr($i, 11) + 0
                else if ($i ~ /^up_kbps=/) up = substr($i, 9) + 0
                else if ($i ~ /^down_kbps=/) down = substr($i, 11) + 0
            }
            if (meas == "") next
            addphase(phase)
            n[phase]++
            v[phase, n[phase]] = meas
            last[phase] = meas "/" up "/" down
            any = 1
        }
        END {
            for (k = 1; k <= np; k++) {
                p = order[k]
                c = n[p] + 0
                if (!c) {
                    if (p != "-") printf "%s events=0\n", p
                    continue
                }
                for (a = 1; a <= c; a++) w[a] = v[p, a]
                for (a = 2; a <= c; a++) {
                    x = w[a]
                    for (b = a - 1; b >= 1 && w[b] > x; b--) w[b + 1] = w[b]
                    w[b + 1] = x
                }
                printf "%s events=%d meas_kBps=%d/%d/%d last=%s\n", p, c, w[1], w[int((c + 1) / 2)], w[c], last[p]
            }
            exit !(any || np)
        }
    ' "$1"
}

# bwmon_update_events_phase_text <events-file> <phase>
# Print the line of <phase> in a bwmon_update_events_by_phase output file as
# "<n> event(s), meas min/median/max <a>/<b>/<c> kBps, last meas/up/down
# <m>/<u>/<d> kBps", or "0 events" for a phase without an event. Returns 1
# when <events-file> has no line for <phase>.
bwmon_update_events_phase_text() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] || return 1
    awk -v p="$2" '
        $1 == p {
            n = meas = last = ""
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^events=/) n = substr($i, 8) + 0
                else if ($i ~ /^meas_kBps=/) meas = substr($i, 11)
                else if ($i ~ /^last=/) last = substr($i, 6)
            }
            if (!n) printf "0 events\n"
            else printf "%d event(s)%s%s\n", n, (meas != "") ? ", meas min/median/max " meas " kBps" : "", (last != "") ? ", last meas/up/down " last " kBps" : ""
            found = 1
            exit
        }
        END { exit !found }
    ' "$1"
}

# interconnect_vote_trace <phase> <summary-file> <consumer-ere> <t0-ns> <duration-ms> <out>
# Snapshot <summary-file> as fast as the shell allows until <duration-ms>
# after <t0-ns> (a get_clock_ns reading), or exactly once for a duration of
# 0, and append, for every snapshot, one
# "<phase> <consumer> <peak-kBps> <ms-since-t0>" line per consumer matching
# <consumer-ere>, its highest request peak as interconnect_summary_consumer_peaks
# reports it. With ICC_TRACE_KEEP_RAW=1 the raw snapshots, each after an
# "@ <ns>" line, are appended to <out>.raw. Adds the number of snapshots to
# ICC_TRACE_POLLS (reset it to 0 to count one trace). Call it directly, not in
# a command substitution. Returns 1 when the clock or the summary is
# unreadable, 3 for invalid input.
# shellcheck disable=SC2034 # ICC_TRACE_POLLS is read by the calling suite.
interconnect_vote_trace() {
    [ -n "${1:-}" ] && [ -r "${2:-}" ] && [ -n "${3:-}" ] && [ -n "${6:-}" ] || return 3
    is_unsigned_number "${4:-}" && is_unsigned_number "${5:-}" || return 3
    is_unsigned_number "${ICC_TRACE_POLLS:-}" || ICC_TRACE_POLLS=0
    ivt_raw="$6.part.$$"
    : >"$ivt_raw" || return 1
    ivt_end=$(($4 + $5 * 1000000))
    ivt_n=0
    while :; do
        ivt_now=$(get_clock_ns) || return 1
        [ "$ivt_n" -eq 0 ] || [ "$ivt_now" -lt "$ivt_end" ] || break
        printf '@ %s\n' "$ivt_now" >>"$ivt_raw"
        cat "$2" >>"$ivt_raw" 2>/dev/null || return 1
        ivt_n=$((ivt_n + 1))
        [ "$5" -gt 0 ] || break
    done
    ICC_TRACE_POLLS=$((ICC_TRACE_POLLS + ivt_n))
    ICT_WANT="^(${3})\$" awk -v phase="$1" -v t0="$4" '
        function flush(    i) {
            for (i = 1; i <= n; i++) printf "%s %s %s %.0f\n", phase, order[i], peak[order[i]], ms
            n = 0
            split("", peak)
        }
        BEGIN { want = ENVIRON["ICT_WANT"] }
        $1 == "@" && NF == 2 {
            if (started) flush()
            started = 1
            ms = ($2 - t0) / 1000000
            node = ""
            next
        }
        /^[^[:space:]]/ {
            node = (NF == 3) ? $1 : ""
            next
        }
        node != "" && NF == 4 && $1 ~ want && $4 ~ /^[0-9]+$/ {
            if (!($1 in peak)) {
                order[++n] = $1
                peak[$1] = $4
            } else if ($4 + 0 > peak[$1] + 0) {
                peak[$1] = $4
            }
        }
        END { if (started) flush() }
    ' "$ivt_raw" >>"$6"
    ivt_rc=$?
    if [ "${ICC_TRACE_KEEP_RAW:-0}" = 1 ]; then
        cat "$ivt_raw" >>"$6.raw" 2>/dev/null || ivt_rc=1
    fi
    rm -f "$ivt_raw"
    return "$ivt_rc"
}

# interconnect_vote_sample_window <phase> <summary-file> <consumer-ere> <seconds> <out>
# Take one interconnect_vote_trace snapshot of <phase> about every 500 ms for
# <seconds> of monotonic time, with the sample times counted from the start of
# the window, for phases long enough that a continuous trace would be large.
# Returns as interconnect_vote_trace, 3 also for a non-numeric <seconds>.
interconnect_vote_sample_window() {
    is_unsigned_number "${4:-}" || return 3
    ivsw_t0=$(get_clock_ns) || return 1
    ivsw_end=$(($(get_monotonic_ms) + $4 * 1000))
    while [ "$(get_monotonic_ms)" -lt "$ivsw_end" ]; do
        interconnect_vote_trace "$1" "$2" "$3" "$ivsw_t0" 0 "$5" || return $?
        sleep 0.5 2>/dev/null || sleep 1
    done
    return 0
}

# interconnect_trace_log <trace> <phase> [label] [max-changes]
# Log one line per consumer of <phase> of an interconnect_vote_trace file
# with log_info: the sample count, the min/median/max vote in kBps and the
# vote changes as "<ms>:<old>-><new>" (keyed_samples_changes, at most
# [max-changes], default 12), the times counted from the trace's t0, so the
# console log shows how each vote moved without the evidence files. Returns 1
# when the phase has no sample.
interconnect_trace_log() {
    itl_stats=$(keyed_samples_stats "$1" "$2") || return 1
    printf '%s\n' "$itl_stats" | while read -r itl_dev itl_n itl_min itl_med itl_max; do
        itl_changes=$(keyed_samples_changes "$1" "$2" "$itl_dev" "${4:-12}" || true)
        log_info "[VOTES] ${3:-$2} $itl_dev: $itl_n samples, kBps min/median/max $itl_min/$itl_med/$itl_max, ms:vote $itl_changes"
    done
    return 0
}

# interconnect_trace_last <trace> <phase>
# Print "<consumer> <peak-kBps>" with the last sample of every consumer in
# <phase> of an interconnect_vote_trace file. Returns 1 when the phase has no
# sample, 3 for an unreadable file.
interconnect_trace_last() {
    [ -r "${1:-}" ] || return 3
    awk -v phase="$2" '
        $1 == phase && NF >= 3 {
            if (!($2 in last)) order[++n] = $2
            last[$2] = $3
        }
        END {
            for (i = 1; i <= n; i++) print order[i], last[order[i]]
            exit !n
        }
    ' "$1"
}

# interconnect_trace_poll_period_ms <trace> <phase>
# Print the median interval in ms between consecutive snapshots of <phase>,
# the time resolution of the crossings measured from that phase. Returns 1
# when the phase has fewer than two snapshots.
interconnect_trace_poll_period_ms() {
    [ -r "${1:-}" ] || return 3
    awk -v phase="$2" '$1 == phase && !($4 in seen) { seen[$4] = 1; print $4 }' "$1" |
        sort -n | awk '
            NR > 1 { d[++n] = $1 - prev }
            { prev = $1 }
            END {
                if (n == 0) exit 1
                # Sort the intervals for the median.
                for (i = 2; i <= n; i++) {
                    v = d[i]
                    for (j = i - 1; j >= 1 && d[j] > v; j--) d[j + 1] = d[j]
                    d[j + 1] = v
                }
                m = (n % 2) ? d[(n + 1) / 2] : (d[n / 2] + d[n / 2 + 1]) / 2
                printf "%.1f\n", m
            }
        '
}

# interconnect_summary_aggregate_violations <snapshots-file>
# Check every interconnect_summary snapshot of <snapshots-file> (snapshots
# separated by lines starting with "===" or "@ ") against the interconnect
# core aggregation: a node's peak is the highest peak of its requests and its
# average the sum of their averages (icc_std_aggregate, qcom_icc_aggregate of
# icc-rpmh and icc-rpm), raised to the initial floor before sync_state, so a
# settled node never shows less than its listed requests. icc_summary_show()
# holds icc_lock while icc_set_bw() updates the requests and re-aggregates the
# nodes under icc_bw_lock, so a snapshot taken during an update can show a
# request ahead of its node; callers that read while votes change confirm a
# violation in the next snapshot. Print one
# "snapshot=<n> node=<node> <field> node=<kBps> requests=<kBps>" line per
# violation and set nothing else. Returns 0 when a violation is found, 1 when
# every node is consistent, 2 when no node line was parsed, 3 for an
# unreadable file.
interconnect_summary_aggregate_violations() {
    [ -r "${1:-}" ] || return 3
    awk '
        function check() {
            if (node == "") return
            if (rpeak + 0 > npeak + 0) {
                printf "snapshot=%d node=%s peak node=%s requests=%s\n", snap, node, npeak, rpeak
                bad = 1
            }
            if (ravg + 0 > navg + 0) {
                printf "snapshot=%d node=%s avg node=%s requests=%s\n", snap, node, navg, ravg
                bad = 1
            }
            node = ""
        }
        /^===/ || /^@ / {
            check()
            snap++
            next
        }
        /^[^[:space:]]/ {
            check()
            if (NF == 3 && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/) {
                node = $1
                navg = $2
                npeak = $3
                ravg = 0
                rpeak = 0
                nodes++
            }
            next
        }
        node != "" && NF == 4 && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {
            ravg += $3
            if ($4 + 0 > rpeak + 0) rpeak = $4
        }
        END {
            check()
            if (!nodes) exit 2
            exit !bad
        }
    ' "$1"
}

# interconnect_summary_readers_start <summary-file> <seconds> <readers> <dir>
# Start <readers> background readers that snapshot <summary-file> until a
# monotonic deadline <seconds> away. Reader i checks every snapshot with
# interconnect_summary_aggregate_violations as it goes. A violation seen again
# unchanged in the reader's next snapshot outlived any vote update in flight
# and is appended to <dir>/icc-reader-<i>.violations; one seen only once is a
# snapshot torn by a concurrent icc_set_bw() and is appended to
# <dir>/icc-reader-<i>.torn. The reader keeps the last snapshot in
# <dir>/icc-reader-<i>.txt, writes the snapshot count to
# <dir>/icc-reader-<i>.count and exits 1 when a read fails or no snapshot
# parses. Sets ICC_READER_PIDS. Call it directly, not in a command
# substitution, and reap the readers with wait_pids_bounded. Returns 3 for
# invalid input.
# shellcheck disable=SC2034 # ICC_READER_PIDS is read by the calling suite.
interconnect_summary_readers_start() {
    ICC_READER_PIDS=""
    [ -r "${1:-}" ] && [ -d "${4:-}" ] || return 3
    is_unsigned_number "${2:-}" && is_unsigned_number "${3:-}" || return 3
    isrs_i=0
    while [ "$isrs_i" -lt "$3" ]; do
        (
            isrr_base="$4/icc-reader-$isrs_i"
            : >"$isrr_base.violations"
            : >"$isrr_base.torn"
            : >"$isrr_base.prev"
            isrr_end=$(($(get_monotonic_seconds) + $2))
            isrr_n=0
            isrr_rc=0
            while [ "$(get_monotonic_seconds)" -lt "$isrr_end" ]; do
                if ! cat "$1" >"$isrr_base.txt"; then
                    isrr_rc=1
                    break
                fi
                isrr_n=$((isrr_n + 1))
                interconnect_summary_aggregate_violations "$isrr_base.txt" |
                    sed 's/^snapshot=[0-9]* //' >"$isrr_base.cur"
                if [ -s "$isrr_base.cur" ] || [ -s "$isrr_base.prev" ]; then
                    # Confirmed: the same violation in two snapshots in a row.
                    awk -v n="$isrr_n" -v conf="$isrr_base.violations" -v torn="$isrr_base.torn" '
                        FILENAME == ARGV[1] { prev[$0] = 1; next }
                        {
                            cur[$0] = 1
                            if ($0 in prev) print "snapshot=" n " " $0 >>conf
                        }
                        END {
                            for (k in prev)
                                if (!(k in cur)) print "snapshot=" n - 1 " " k >>torn
                        }
                    ' "$isrr_base.prev" "$isrr_base.cur"
                fi
                mv -f "$isrr_base.cur" "$isrr_base.prev"
                # A snapshot without a node line is an unreadable summary.
                grep -q '^[^[:space:]-][^[:space:]]* *[0-9][0-9]* *[0-9][0-9]*$' "$isrr_base.txt" || isrr_rc=1
            done
            printf '%s\n' "$isrr_n" >"$isrr_base.count"
            exit "$isrr_rc"
        ) >/dev/null 2>"$4/icc-reader-$isrs_i.err" &
        ICC_READER_PIDS="$ICC_READER_PIDS $!"
        isrs_i=$((isrs_i + 1))
    done
    return 0
}

# interconnect_summary_consumer_split_votes <snapshots-file> <consumer-ere>
# For every snapshot of <snapshots-file> (separated by "@ " or "===" lines)
# print "snapshot=<n> <consumer> peaks=<a,b,...>" when the request rows of one
# consumer matching <consumer-ere> carry different peaks in that snapshot and,
# unchanged, in the next one. icc_set_bw() writes the same vote into the
# request of every node of a path, so a single-path consumer such as a
# bandwidth monitor settles on one value; it does so under icc_bw_lock, not
# the icc_lock interconnect_summary is printed under, so a split seen in one
# snapshot only is an update in flight and is not reported. Returns 0 when a
# split is found, 1 when none is, 3 for an unreadable file or an empty
# expression.
interconnect_summary_consumer_split_votes() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] || return 3
    ISCSV_WANT="^(${2})\$" awk '
        function flush(    c, k) {
            split("", cur)
            for (c in vals) {
                if (nvals[c] > 1) {
                    k = c SUBSEP vals[c]
                    cur[k] = 1
                    if (k in prev) {
                        printf "snapshot=%d %s peaks=%s\n", snap, c, vals[c]
                        bad = 1
                    }
                }
            }
            split("", prev)
            for (k in cur) prev[k] = 1
            split("", vals)
            split("", nvals)
            split("", seen)
        }
        BEGIN { want = ENVIRON["ISCSV_WANT"] }
        /^@ / || /^===/ {
            flush()
            snap++
            node = ""
            next
        }
        /^[^[:space:]]/ {
            node = (NF == 3) ? $1 : ""
            next
        }
        node != "" && NF == 4 && $1 ~ want && $4 ~ /^[0-9]+$/ {
            if (!(($1, $4) in seen)) {
                seen[$1, $4] = 1
                vals[$1] = (nvals[$1]++ ? vals[$1] "," : "") $4
            }
        }
        END {
            flush()
            exit !bad
        }
    ' "$1"
}

# bwmon_update_events_check <trace-file> <device> <opp-peaks-file>
# Check the icc_bwmon:qcom_bwmon_update events of <device> in <trace-file>
# against its OPP table, one peak per line in <opp-peaks-file>, following
# bwmon_intr_thread(): the target is the lowest OPP at or above meas_kbps, or
# the highest OPP when meas_kbps exceeds it, up_kbps is target + 1 and
# down_kbps the highest OPP below the target, or the target itself when no
# OPP is lower. Print "events=<n> bad=<n>" and then one "bad: <event> ..."
# line per inconsistent event (the first 20). Returns 0 when every event is
# consistent, 1 when one is not, 2 when the device has no event, 3 for an
# unreadable file.
bwmon_update_events_check() {
    [ -r "${1:-}" ] && [ -r "${3:-}" ] || return 3
    awk -v dev="$2" '
        FNR == NR {
            if ($1 ~ /^[0-9]+$/) opp[++n] = $1 + 0
            next
        }
        index($0, "qcom_bwmon_update:") && index($0, "name=" dev " ") {
            meas = up = down = ""
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^meas_kbps=/) meas = substr($i, 11) + 0
                else if ($i ~ /^up_kbps=/) up = substr($i, 9) + 0
                else if ($i ~ /^down_kbps=/) down = substr($i, 11) + 0
            }
            if (meas == "" || up == "" || down == "") next
            events++
            target = opp[n]
            for (i = 1; i <= n; i++) {
                if (opp[i] >= meas) {
                    target = opp[i]
                    break
                }
            }
            lower = target
            for (i = n; i >= 1; i--) {
                if (opp[i] < target) {
                    lower = opp[i]
                    break
                }
            }
            if (up != target + 1 || down != lower) {
                bad++
                if (bad <= 20) line[bad] = sprintf("bad: meas_kbps=%d up_kbps=%d down_kbps=%d expected up_kbps=%d down_kbps=%d", meas, up, down, target + 1, lower)
            }
        }
        END {
            printf "events=%d bad=%d\n", events, bad
            for (i = 1; i <= bad && i <= 20; i++) print line[i]
            if (!n) exit 3
            if (!events) exit 2
            exit (bad > 0)
        }
    ' "$3" "$1"
}

# interconnect_kernel_log_check <log-mark> <out-dir>
# Save the kernel log since <log-mark> (kernel_log_mark) to
# <out-dir>/kernel-during-test.log and its interconnect and bandwidth monitor
# errors and attributed faults to <out-dir>/kernel-faults.log, through
# interconnect_scan_kernel_faults. Returns 0 when the window is clean, 1 when
# faults were found, 2 when the kernel log is unavailable.
interconnect_kernel_log_check() {
    [ -n "${1:-}" ] || return 2
    kernel_log_since "$1" "$2/kernel-during-test.log" 2>/dev/null || return 2
    if interconnect_scan_kernel_faults "$2/kernel-during-test.log" "$2/kernel-faults.log"; then
        return 1
    fi
    return 0
}

# interconnect_scan_kernel_faults <kernel-log> <output-file>
# Write the qcom-bwmon, interconnect core and Qualcomm interconnect provider
# error messages of a kernel log window to <output-file>, followed by the
# fault reports (BUG, Oops, WARNING) kernel_log_filter_faults attributes to
# that code through their header or stack. Returns 0 when such lines were
# found.
interconnect_scan_kernel_faults() {
    {
        grep -E 'qcom-bwmon [^ ]+: |interconnect|icc[-_ ]|qnoc|bcm[-_]voter|osm[-_]l3|epss[-_]l3' "$1" 2>/dev/null |
            grep -Ei 'fail|error|timed out|timeout|unable|invalid|-EINVAL|-ETIMEDOUT' |
            grep -Evi -- '-517|EPROBE_DEFER|deferred probe|Modules linked in'
        kernel_log_filter_faults "$1" 'bwmon|interconnect|icc_|qcom_icc|bcm_voter|rpmh|osm_l3|epss' 2>/dev/null
    } >"$2"
    [ -s "$2" ]
}

# interconnect_cpu_opp_vote <summary-file> <cpu> <opp-peaks-file> <freq-kHz>
# Compare the interconnect requests of CPU device cpu<cpu> in one
# interconnect_summary snapshot with the opp-peak-kBps of the OPP at
# <freq-kHz> in <opp-peaks-file> (dt_opp_table_peaks of the CPU node).
# qcom-cpufreq-hw votes exactly those peaks with every frequency it sets
# (qcom_cpufreq_set_bw() -> dev_pm_opp_set_opp()). Print "got=<peaks>
# want=<peaks>", each the distinct values ascending, comma separated.
# Returns 0 when they match, 1 when they differ, 2 when <freq-kHz> is not
# an OPP of the table and 3 when cpu<cpu> has no request in the snapshot.
interconnect_cpu_opp_vote() {
    icov_got=$(interconnect_summary_consumer_rows "$1" "cpu$2" 2>/dev/null | awk '{ print $4 }' | sort -n -u | tr '\n' ',')
    icov_want=$(awk -v hz="$(($4 * 1000))" '$1 == hz { for (i = 2; i <= NF; i++) print $i }' "$3" 2>/dev/null | sort -n -u | tr '\n' ',')
    printf 'got=%s want=%s\n' "${icov_got%,}" "${icov_want%,}"
    [ -n "$icov_got" ] || return 3
    [ -n "$icov_want" ] || return 2
    [ "$icov_got" = "$icov_want" ]
}
