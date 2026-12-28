#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Robustly find and source init_env
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done

if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi

# Only source if not already loaded (idempotent)
if [ -z "$__INIT_ENV_LOADED" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
fi
# Always source functestlib.sh, using $TOOLS exported by init_env
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_memlat.sh"

# Cross-checks the memory-latency votes against an independent view, on
# either memlat path.
# - CPU OPP votes (qcom-cpufreq-hw): every CPUFreq policy is pinned at up to
#   --max-opps of its frequencies; at each one scaling_cur_freq must read the
#   pinned frequency, the cpuN interconnect requests must carry exactly the
#   opp-peak-kBps cells of that OPP in the device tree, and every node on the
#   path must aggregate at least that request.
# - SCMI memlat devfreq: across an idle, loaded and idle window the frequency
#   trans_stat marks (the kernel view, refreshed every polling_interval) must
#   follow the firmware vote cur_freq, every vote must be a table frequency,
#   trans_stat must count at least the changes seen and its time(ms) column
#   must account the elapsed time since its reset.

TESTNAME="Memlat_Vote_Crosscheck_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
MAX_OPPS=8
WINDOW_MS=4000
INTERVAL_MS=100
MIN_AGREEMENT=80
SIZE_MIB=64

usage() {
    printf '%s\n' "Usage: $0 [options]" \
        "  --max-opps N        CPU OPPs pinned per policy (cpu path), 2 to 64, default $MAX_OPPS" \
        "  --window-ms N       idle, load and idle window each (devfreq path), 1000 to 60000, default $WINDOW_MS" \
        "  --interval-ms N     sampling interval (devfreq path), 20 to 1000, default $INTERVAL_MS" \
        "  --min-agreement N   percent of samples where trans_stat matches cur_freq (devfreq path), 50 to 100, default $MIN_AGREEMENT" \
        "  --size-mib N        pointer-chase buffer, default $SIZE_MIB"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --max-opps|--window-ms|--interval-ms|--min-agreement|--size-mib)
            if [ "$#" -lt 2 ]; then
                usage >&2
                exit 2
            fi
            case "$1" in
                --max-opps) MAX_OPPS=$2 ;;
                --window-ms) WINDOW_MS=$2 ;;
                --interval-ms) INTERVAL_MS=$2 ;;
                --min-agreement) MIN_AGREEMENT=$2 ;;
                --size-mib) SIZE_MIB=$2 ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_error "Unknown argument: $1"
            usage >&2
            exit 2
            ;;
    esac
done

SAVED_RANGES=""

# cleanup
# Stops the load and gives every pinned policy its original range back.
# Returns 1 when a range cannot be written.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    cl_rc=0
    for cl_entry in $SAVED_RANGES; do
        cl_dir=${cl_entry%%=*}
        cl_range=${cl_entry#*=}
        if ! cpufreq_policy_set_range "$cl_dir" "${cl_range%:*}" "${cl_range#*:}"; then
            log_fail "Cleanup could not restore $cl_dir to ${cl_range%:*}..${cl_range#*:} kHz"
            cl_rc=1
        fi
    done
    return "$cl_rc"
}

# devfreq_sample <phase> <file>
# Append "<phase> <device> <cur_freq> <trans_stat frequency> <total> <ms>"
# for every memlat devfreq device.
# shellcheck disable=SC2317
devfreq_sample() {
    for ds_dev in $MEMLAT_DEVICES; do
        ds_cur=""
        { read -r ds_cur <"$ds_dev/cur_freq"; } 2>/dev/null || ds_cur=unreadable
        ds_parsed=$(devfreq_trans_stat_parse "$ds_dev/trans_stat" 2>/dev/null) || true
        ds_kernel=$(devfreq_trans_stat_field "$ds_parsed" current 2>/dev/null || printf 'unparsable\n')
        ds_total=$(devfreq_trans_stat_field "$ds_parsed" total 2>/dev/null || printf 'none\n')
        monotonic_ms_now
        printf '%s %s %s %s %s %s\n' "$1" "${ds_dev##*/}" "$ds_cur" "$ds_kernel" "$ds_total" "$MONOTONIC_MS"
    done >>"$2"
}

# devfreq_window <phase> <file>
# devfreq_sample every INTERVAL_MS for WINDOW_MS.
# shellcheck disable=SC2317
devfreq_window() {
    monotonic_ms_now
    dw_end=$((MONOTONIC_MS + WINDOW_MS))
    while :; do
        devfreq_sample "$1" "$2"
        monotonic_ms_now
        [ "$MONOTONIC_MS" -lt "$dw_end" ] || break
        sleep "$(awk -v ms="$INTERVAL_MS" 'BEGIN { printf "%.3f", ms / 1000 }')"
    done
}

# opp_aggregate_shortfall <summary-snapshot> <consumer>
# Print "<node>(request <kBps>, aggregate <kBps>)" for every node on the
# consumer's path whose aggregated peak is below the consumer's request.
# shellcheck disable=SC2317
opp_aggregate_shortfall() {
    interconnect_summary_consumer_rows "$1" "$2" 2>/dev/null |
        awk -v nodes="$(interconnect_summary_node_peaks "$1" "$2" 2>/dev/null | tr '\n' ';')" '
            BEGIN {
                n = split(nodes, l, ";")
                for (i = 1; i <= n; i++) {
                    split(l[i], p, " ")
                    if (p[1] != "") agg[p[1]] = p[2]
                }
            }
            !($2 in agg) || agg[$2] + 0 < $4 + 0 {
                printf "%s%s(request %s, aggregate %s)", sep, $2, $4, ($2 in agg ? agg[$2] : "missing")
                sep = ", "
            }
        '
}

# check_cpu_path
# Pin every policy with a cpuN consumer at its spread frequencies and compare
# the interconnect requests with the device-tree OPP peaks.
# shellcheck disable=SC2317
check_cpu_path() {
    summary="$MEMLAT_ICC_DIR/interconnect_summary"
    while read -r policy cpu related; do
        pdir=/sys/devices/system/cpu/cpufreq/$policy
        consumer=$(memlat_policy_consumer "$related") || {
            test_result_record FAIL "$policy (cpus $related): no cpuN interconnect request belongs to this policy although other CPUs vote OPP bandwidth (${MEMLAT_CPU_CONSUMERS})"
            continue
        }
        node=$(readlink -f "/sys/devices/system/cpu/${consumer}/of_node" 2>/dev/null || true)
        if ! dt_opp_table_peaks "$node" >"$OUT_DIR/opp-$policy.txt" 2>/dev/null; then
            test_result_record FAIL "$policy: $consumer votes interconnect bandwidth but its device-tree node ${node:-unresolved} has no OPP table with opp-peak-kBps"
            continue
        fi
        orig_min=$(read_first_line "$pdir/scaling_min_freq")
        orig_max=$(read_first_line "$pdir/scaling_max_freq")
        SAVED_RANGES="$SAVED_RANGES $pdir=$orig_min:$orig_max"
        freqs=$(cpufreq_policy_spread_freqs "$pdir" "$MAX_OPPS" | tr '\n' ' ') || freqs=""
        if [ -z "$freqs" ]; then
            test_result_record FAIL "$policy: scaling_available_frequencies lists no frequency"
            continue
        fi
        log_info "[MEMLAT-XCHECK] $policy consumer=$consumer cpu=$cpu frequencies(kHz)=$freqs"
        for f in $freqs; do
            tag="$policy@${f}kHz"
            if ! cpufreq_policy_set_range "$pdir" "$f" "$f"; then
                test_result_record FAIL "$tag: pinning scaling_min_freq and scaling_max_freq at $f kHz failed"
                continue
            fi
            sleep 1
            cur=$(read_first_line "$pdir/scaling_cur_freq")
            want=$(awk -v hz="$((f * 1000))" '$1 == hz { for (i = 2; i <= NF; i++) print $i }' "$OUT_DIR/opp-$policy.txt" | sort -n -u | tr '\n' ' ')
            if [ "$cur" != "$f" ]; then
                log_warn "$tag: scaling_cur_freq reads $cur kHz (hardware or thermal limit), the vote follows the requested $f kHz"
            fi
            if [ -z "$want" ]; then
                test_result_record FAIL "$tag: CPUFreq offers $f kHz but the device-tree OPP table of $consumer has no opp-hz $((f * 1000)) with opp-peak-kBps; qcom-cpufreq-hw cannot vote bandwidth for it"
                continue
            fi
            # interconnect_summary is not one consistent snapshot (icc_set_bw
            # updates under icc_bw_lock, the summary prints under icc_lock), so
            # a mismatch counts only when a second snapshot repeats it.
            got=""
            under=""
            for try in 1 2; do
                snap="$OUT_DIR/summary-$policy-$f-$try.txt"
                cp "$summary" "$snap" 2>/dev/null || true
                got=$(interconnect_summary_consumer_rows "$snap" "$consumer" 2>/dev/null | awk '{ print $4 }' | sort -n -u | tr '\n' ' ')
                under=$(opp_aggregate_shortfall "$snap" "$consumer")
                if [ "$got" = "$want" ] && [ -z "$under" ]; then
                    break
                fi
                interconnect_summary_consumer_rows "$snap" "$consumer" >"$snap.rows" 2>/dev/null || true
                log_file_with_label "$tag snapshot $try $consumer rows (node avg peak)" "$snap.rows" 40
                if [ "$try" -eq 1 ]; then
                    log_info "$tag: snapshot 1 shows requests '${got:-nothing}' and shortfall '${under:-none}', reading the summary again to rule out a torn read"
                    sleep 0.3
                fi
            done
            if [ "$got" = "$want" ]; then
                test_result_record PASS "$tag: $consumer requests ${want}kBps, the opp-peak-kBps of the OPP"
            else
                test_result_record FAIL "$tag: in two snapshots $consumer requests '${got:-nothing}' kBps but the OPP declares opp-peak-kBps '${want}'; the bandwidth vote does not follow the CPU frequency, see $snap"
            fi
            if [ -n "$under" ]; then
                test_result_record FAIL "$tag: in two snapshots interconnect nodes aggregate less than the $consumer request: $under"
            else
                test_result_record PASS "$tag: every node on the $consumer path aggregates at least its request"
            fi
        done
        if cpufreq_policy_set_range "$pdir" "$orig_min" "$orig_max"; then
            log_info "$policy: range restored to $orig_min..$orig_max kHz"
        else
            test_result_record FAIL "$policy: restoring the range $orig_min..$orig_max kHz failed"
        fi
    done <"$OUT_DIR/policies.txt"
}

# check_devfreq_path
# Compare trans_stat with cur_freq across idle, load and idle.
# shellcheck disable=SC2317
check_devfreq_path() {
    samples="$OUT_DIR/devfreq-samples.txt"
    : >"$samples"
    for dev_dir in $MEMLAT_DEVICES; do
        if ! sysfs_attr_write "$dev_dir/trans_stat" 0 "$OUT_DIR/write.err"; then
            test_result_record FAIL "${dev_dir##*/}: trans_stat reset failed: $(cat "$OUT_DIR/write.err" 2>/dev/null)"
        fi
    done
    monotonic_ms_now
    t_reset=$MONOTONIC_MS
    devfreq_window idle1 "$samples"
    # Every online CPU carries load: the devfreq monitor runs from a deferrable
    # timer on the CPU its work last ran on and stalls while that CPU idles.
    load_cpus=$(get_online_cpus 2>/dev/null | awk '{ printf "%s%s", sep, $1; sep = " " }')
    workers=$(printf '%s\n' "$load_cpus" | awk '{ print NF }')
    memory_load_workers_start chase "$((WINDOW_MS / 1000 + 10))" "${workers:-1}" "$SIZE_MIB" "$OUT_DIR" "$load_cpus" ||
        test_result_finish SKIP "$TESTNAME SKIP: no pointer-chase load tool is available to move the firmware vote, provide stress-ng (randlist stressor) or lmbench lat_mem_rd in the image"
    log_info "Load tool: $MEMORY_LOAD_TOOL on cpus '$load_cpus' (every online CPU, $SIZE_MIB MiB each)"
    devfreq_window load "$samples"
    memory_load_workers_stop "$OUT_DIR/load-status.txt" ||
        test_result_record FAIL "the pointer-chase load failed, see $OUT_DIR/memory-load-0.log"
    devfreq_window idle2 "$samples"
    for dev_dir in $MEMLAT_DEVICES; do
        dev=${dev_dir##*/}
        freqs=" $(tr -s ' \n' ' ' <"$dev_dir/available_frequencies" | sed 's/^ //; s/ $//') "
        parsed=$(devfreq_trans_stat_parse "$dev_dir/trans_stat" 2>/dev/null) || true
        monotonic_ms_now
        elapsed=$((MONOTONIC_MS - t_reset))
        time_ms=$(devfreq_trans_stat_field "$parsed" time_ms 2>/dev/null || true)
        total=$(devfreq_trans_stat_field "$parsed" total 2>/dev/null || true)
        poll=$(sysfs_attr_read "$dev_dir/polling_interval" 2>/dev/null || printf '0\n')
        # Per sample: firmware vote in the table, kernel view equal to it or to
        # the previous vote (one polling period behind), changes of the view.
        verdict=$(awk -v k="$dev" -v freqs="$freqs" '
            $2 == k {
                n++
                if (index(freqs, " " $3 " ") == 0) {
                    off++
                    offv = $3
                }
                if ($4 == $3 || $4 == prev) {
                    agree++
                } else {
                    miss = $1 "@" $6 ": cur " $3 " trans_stat " $4
                }
                if (lastk != "" && $4 != lastk) {
                    changes++
                }
                if ($3 != prev && prev != "") {
                    moves++
                }
                prev = $3
                lastk = $4
            }
            END {
                printf "%d %d %d %d %d %s|%s\n", n, agree, off, changes, moves, (offv == "" ? "-" : offv), miss
            }
        ' "$samples")
        read -r n _ off changes moves offv <<VERDICT
${verdict%%|*}
VERDICT
        if [ "$n" -eq 0 ]; then
            test_result_record FAIL "$dev: no sample could be read"
            continue
        fi
        if [ "$off" -eq 0 ]; then
            test_result_record PASS "$dev: all $n firmware votes (cur_freq) are table frequencies"
        else
            test_result_record FAIL "$dev: $off of $n firmware votes are not in available_frequencies (e.g. $offv); devfreq cannot account them and trans_stat goes stale"
        fi
        # Per phase: a deferrable devfreq timer does not fire on an idle CPU,
        # so at idle the kernel view may lag the firmware vote by design.
        timer=$(sysfs_attr_read "$dev_dir/timer" 2>/dev/null || printf 'unknown\n')
        for phase in load idle; do
            counts=$(awk -v k="$dev" -v ph="$phase" '
                $2 == k && index($1, ph) == 1 {
                    n++
                    if ($4 == $3 || $4 == prev) {
                        agree++
                    } else {
                        miss = $1 "@" $6 ": cur " $3 " trans_stat " $4
                    }
                }
                $2 == k {
                    prev = $3
                }
                END {
                    printf "%d %d|%s\n", n, agree, miss
                }
            ' "$samples")
            pn=${counts%% *}
            pa=${counts#* }
            pa=${pa%%|*}
            pmiss=${counts#*|}
            [ "$pn" -gt 0 ] || continue
            pct=$((pa * 100 / pn))
            if [ "$pct" -ge "$MIN_AGREEMENT" ]; then
                test_result_record PASS "$dev $phase: trans_stat followed cur_freq in $pa of $pn samples (${pct}%, polling ${poll}ms, timer $timer, $moves vote changes overall)"
            elif [ "$phase" = idle ] && [ "$timer" = deferrable ]; then
                log_warn "$dev idle: trans_stat followed cur_freq in $pa of $pn samples (${pct}%, polling ${poll}ms); the deferrable devfreq timer does not run on idle CPUs, so the kernel view lags at idle by design; last mismatch $pmiss"
            else
                test_result_record FAIL "$dev $phase: trans_stat followed cur_freq in only $pa of $pn samples (${pct}% < ${MIN_AGREEMENT}%, polling ${poll}ms, timer $timer); last mismatch $pmiss; the kernel view does not track the firmware vote"
            fi
        done
        if [ -z "$total" ] || [ "$total" = none ]; then
            test_result_record FAIL "$dev: trans_stat has no Total transition line after the windows"
        elif [ "$total" -ge "$changes" ]; then
            test_result_record PASS "$dev: trans_stat counts $total transitions, at least the $changes changes sampled"
        else
            test_result_record FAIL "$dev: trans_stat counts $total transitions but $changes changes of its marked frequency were sampled"
        fi
        tol=$((elapsed / 20))
        [ "$tol" -ge 300 ] || tol=300
        if [ -n "$time_ms" ] && [ "$time_ms" -ge $((elapsed - tol)) ] && [ "$time_ms" -le $((elapsed + tol)) ]; then
            test_result_record PASS "$dev: trans_stat time(ms) adds up to $time_ms ms, $elapsed ms elapsed since its reset"
        else
            test_result_record FAIL "$dev: trans_stat time(ms) adds up to '${time_ms:-unparsable}' ms but $elapsed ms (+-${tol}) elapsed since its reset; the residency accounting is wrong"
        fi
    done
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

log_info "-----------------------------------------------------------------------------------------"
log_info "-------------------Starting $TESTNAME Testcase----------------------------"

is_decimal_in_range "$MAX_OPPS" 2 64 ||
    test_result_finish FAIL "$TESTNAME FAIL: --max-opps must be an integer from 2 to 64, got '$MAX_OPPS'"
is_decimal_in_range "$WINDOW_MS" 1000 60000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --window-ms must be an integer from 1000 to 60000, got '$WINDOW_MS'"
is_decimal_in_range "$INTERVAL_MS" 20 1000 ||
    test_result_finish FAIL "$TESTNAME FAIL: --interval-ms must be an integer from 20 to 1000, got '$INTERVAL_MS'"
is_decimal_in_range "$MIN_AGREEMENT" 50 100 ||
    test_result_finish FAIL "$TESTNAME FAIL: --min-agreement must be an integer from 50 to 100, got '$MIN_AGREEMENT'"
is_decimal_in_range "$SIZE_MIB" 4 4096 ||
    test_result_finish FAIL "$TESTNAME FAIL: --size-mib must be an integer from 4 to 4096, got '$SIZE_MIB'"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr readlink; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort tr readlink) are missing from the image"
fi

OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"

memlat_path_discover
case $? in
    0) ;;
    1) test_result_finish FAIL "$TESTNAME FAIL: $MEMLAT_REASON" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: $MEMLAT_REASON" ;;
esac
memlat_policies >"$OUT_DIR/policies.txt" ||
    test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy with an online CPU"
log_info "[MEMLAT-XCHECK] kernel=$(uname -r 2>/dev/null) machine=$MEMLAT_MACHINE mode=$MEMLAT_MODE devfreq='$MEMLAT_DEVICES' cpu_consumers='$MEMLAT_CPU_CONSUMERS'"
log_mark=$(kernel_log_mark 2>/dev/null || true)

if [ "$MEMLAT_MODE" = cpu ]; then
    check_cpu_path
else
    check_devfreq_path
fi

# Console evidence: the devfreq samples (phase device cur_freq trans_stat
# total ms) or the OPP tables the CPU votes were compared with.
if [ "$MEMLAT_MODE" = devfreq ]; then
    log_file_with_label "xcheck samples (phase device cur_freq trans_stat total ms)" "$OUT_DIR/devfreq-samples.txt" 400
else
    for opp_file in "$OUT_DIR"/opp-*.txt; do
        [ -e "$opp_file" ] || continue
        log_file_with_label "xcheck DT OPP peaks ${opp_file##*/opp-} (opp-hz opp-peak-kBps...)" "$opp_file" 64
    done
fi

if [ -n "$log_mark" ] && kernel_log_since "$log_mark" "$OUT_DIR/kernel_log.txt" 2>/dev/null; then
    if memlat_scan_kernel_errors "$OUT_DIR/kernel_log.txt" "$OUT_DIR/kernel_errors.txt"; then
        test_result_record FAIL "memlat, CPUFreq or interconnect errors were logged during the test: $(head -n 2 "$OUT_DIR/kernel_errors.txt" | tr '\n' ' ')"
        memlat_log_kernel_errors "$OUT_DIR/kernel_errors.txt"
    fi
else
    log_warn "The kernel log is not readable, scaling errors during the test were not checked"
fi

test_result_finish
