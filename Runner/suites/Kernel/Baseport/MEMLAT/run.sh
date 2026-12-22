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

# A memory-latency-bound load (lmbench lat_mem_rd) on every CPU must raise
# the memory votes that follow the CPUs. qcom-next has two such paths:
# - SCMI memlat (drivers/devfreq/scmi-qcom-memlat-devfreq.c): CPUCP firmware
#   scales DDR, LLCC and DDR QoS, exposed as devfreq devices with the
#   "remote" governor whose cur_freq is read back from the firmware.
# - CPU OPP bandwidth votes (qcom-cpufreq-hw): CPU nodes with interconnects
#   and opp-peak-kBps, where each CPUFreq policy CPU votes the bandwidth of
#   its current OPP on its DDR and L3 paths (interconnect_summary "cpuN" rows).
# The idle baseline is taken with every CPUFreq policy capped at
# cpuinfo_min_freq, the cap is lifted for the load window, and the load median
# of every vote must rise above that baseline's range (keyed_samples_rise).
# Each memlat bus gets its own result.

TESTNAME="MEMLAT"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
LOAD_SECONDS=10
BASELINE_SAMPLES=15
CAP_STATE=""

usage() {
    printf '%s\n' "Usage: $0 [--load-seconds N]" \
        "  --load-seconds N  latency load and vote sampling window in seconds, at least 3, default $LOAD_SECONDS"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --load-seconds)
            [ "$#" -ge 2 ] || {
                usage >&2
                exit 2
            }
            LOAD_SECONDS=$2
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

# cleanup
# Stops the load workers and restores the CPUFreq limits this run capped.
# Returns 1 when a limit cannot be restored.
# shellcheck disable=SC2317
cleanup() {
    memory_load_workers_stop >/dev/null 2>&1 || true
    [ -n "$CAP_STATE" ] || return 0
    cpufreq_policies_restore_max "$CAP_STATE"
}

# sample_votes <phase>
# Appends "<phase> <key> <value>" lines for the selected memory votes: the
# cur_freq (Hz or level) of every memlat devfreq device, with the
# scaling_cur_freq of every CPUFreq policy as "cpufreq:<policy>", or the peak
# kBps of every "cpuN" request row as "cpuN@<node>".
# shellcheck disable=SC2317
sample_votes() {
    if [ "$mode" = devfreq ]; then
        for sv_dev in $memlat_devices; do
            sv_freq=$(read_first_line "$sv_dev/cur_freq")
            is_unsigned_number "$sv_freq" && printf '%s %s %s\n' "$1" "${sv_dev##*/}" "$sv_freq" >>"$samples_file"
        done
        for sv_policy in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do
            sv_freq=$(read_first_line "$sv_policy/scaling_cur_freq")
            is_unsigned_number "$sv_freq" && printf '%s cpufreq:%s %s\n' "$1" "${sv_policy##*/}" "$sv_freq" >>"$samples_file"
        done
        return 0
    fi
    printf '=== %s\n' "$1" >>"$summary_log"
    cat "$icc_dir/interconnect_summary" >>"$summary_log" 2>/dev/null || return 1
    interconnect_summary_consumer_rows "$icc_dir/interconnect_summary" "$cpu_consumers" |
        awk -v phase="$1" '{ print phase, $1 "@" $2, $4 }' >>"$samples_file"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

log_info "-----------------------------------------------------------------------------------------"
log_info "-------------------Starting $TESTNAME Testcase----------------------------"

case "$LOAD_SECONDS" in
    ''|*[!0-9]*|[0-2])
        test_result_finish FAIL "$TESTNAME FAIL: --load-seconds must be an integer of at least 3, got '$LOAD_SECONDS'"
        ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort find od tr readlink dirname; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort find od tr readlink dirname) are missing from the image"
fi
# lmbench lat_mem_rd is the latency load, bw_mem or dd the fallback.
CHECK_DEPS_NO_EXIT=1 check_dependencies lat_mem_rd >/dev/null 2>&1 || true

OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"
samples_file="$OUT_DIR/memlat_samples.txt"
summary_log="$OUT_DIR/interconnect_summary.log"
: >"$samples_file"
: >"$summary_log"

dt_root=$(dt_runtime_root 2>/dev/null || true)
machine=$(dt_property_text "$dt_root" compatible 2>/dev/null || printf '%s\n' unknown)

# SCMI memlat: devfreq devices with the remote governor, and the CPUCP SCMI
# vendor protocol node (protocol@80) that the driver binds to.
memlat_devices=$(devfreq_devices_by_governor remote 2>/dev/null | tr '\n' ' ')
scmi_vendor=""
for scmi_node in $(dt_list_compatible_nodes arm,scmi fixed 2>/dev/null); do
    dt_property_text "$scmi_node" compatible 2>/dev/null | grep -Eq '(^|[[:space:]])arm,scmi([[:space:]]|$)' || continue
    if [ -d "$scmi_node/protocol@80" ] && dt_node_enabled "$scmi_node/protocol@80"; then
        scmi_vendor="$scmi_node/protocol@80"
    fi
done

# CPU OPP bandwidth votes: CPU nodes declaring interconnects.
dt_cpu_icc=""
for cpu_dir in /sys/devices/system/cpu/cpu[0-9]*; do
    cpu_node=$(readlink -f "$cpu_dir/of_node" 2>/dev/null) || continue
    dt_node_has_property "$cpu_node" interconnects && dt_cpu_icc="$dt_cpu_icc ${cpu_dir##*/}"
done
dt_cpu_icc=${dt_cpu_icc# }

icc_dir=$(interconnect_debugfs_dir 2>/dev/null || true)
cpu_consumers=""
if [ -n "$icc_dir" ]; then
    cpu_consumers=$(interconnect_summary_consumer_peaks "$icc_dir/interconnect_summary" 'cpu[0-9]+' 2>/dev/null |
        awk '{ printf "%s%s", sep, $1; sep = "|" }')
fi

log_info "[MEMLAT] machine=$machine memlat_devfreq='${memlat_devices% }' scmi_vendor_protocol=${scmi_vendor:-none} dt_cpu_interconnects='${dt_cpu_icc:-none}' icc_cpu_consumers='${cpu_consumers:-none}'"

memlat_config=$(kernel_config_value CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ 2>/dev/null || printf '%s\n' "CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ unknown")

mode=""
if [ -n "$memlat_devices" ]; then
    mode=devfreq
elif [ -n "$scmi_vendor" ] &&
     case "$memlat_config" in *=y|*=m) true ;; *) false ;; esac; then
    test_result_finish FAIL "$TESTNAME FAIL: $memlat_config and the device tree enables the SCMI vendor protocol $scmi_vendor, but no devfreq device uses the remote (memlat) governor, check dmesg for scmi-qcom-devfreq-memlat probe errors and the CPUCP firmware memlat support"
elif [ -n "$dt_cpu_icc" ]; then
    [ -n "$icc_dir" ] ||
        test_result_finish SKIP "$TESTNAME SKIP: CPU nodes ($dt_cpu_icc) declare interconnects but /sys/kernel/debug/interconnect/interconnect_summary is not readable, mount debugfs on /sys/kernel/debug (CONFIG_DEBUG_FS) to read their votes"
    [ -n "$cpu_consumers" ] ||
        test_result_finish FAIL "$TESTNAME FAIL: CPU nodes ($dt_cpu_icc) declare interconnects but interconnect_summary has no cpuN request, so CPUFreq does not vote OPP bandwidth, check the CPU OPP tables (opp-peak-kBps) and dmesg for qcom-cpufreq-hw errors"
    mode=cpu
else
    test_result_finish SKIP "$TESTNAME SKIP: no memory-latency scaling path on $machine: no devfreq device uses the remote (SCMI memlat) governor ($memlat_config, SCMI vendor protocol@80 node: ${scmi_vendor:-none}) and no CPU node declares interconnects; MEMLAT needs CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ with a CPUCP protocol@80 node in the device tree, or CPU OPP tables with opp-peak-kBps DDR/L3 votes"
fi

if [ "$mode" = devfreq ]; then
    for dev in $memlat_devices; do
        log_info "[MEMLAT] devfreq ${dev##*/}: governor=$(read_first_line "$dev/governor") cur_freq=$(read_first_line "$dev/cur_freq") available='$(read_first_line "$dev/available_frequencies")'"
    done
else
    for consumer in $(printf '%s\n' "$cpu_consumers" | tr '|' ' '); do
        policy=$(readlink -f "/sys/devices/system/cpu/$consumer/cpufreq" 2>/dev/null || true)
        log_info "[MEMLAT] $consumer votes for ${policy##*/}: $(interconnect_summary_consumer_rows "$icc_dir/interconnect_summary" "$consumer" | awk '{ printf "%s%s=%s", sep, $2, $4; sep = " " }')"
    done
fi

log_mark=$(kernel_log_mark 2>/dev/null || true)

# Idle baseline at the lowest CPU OPPs.
CAP_STATE="$OUT_DIR/cpufreq_caps.txt"
capped=0
if cpufreq_policies_cap_min "$CAP_STATE"; then
    capped=1
    sleep 2
    log_info "CPUFreq capped at cpuinfo_min_freq for the baseline: $(for p in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do printf '%s=%s ' "${p##*/}" "$(read_first_line "$p/scaling_cur_freq")"; done)"
else
    cap_rc=$?
    cpufreq_policies_restore_max "$CAP_STATE" || true
    if [ "$cap_rc" -eq 2 ]; then
        log_info "No CPUFreq policy, the baseline uses the current CPU frequencies"
    else
        log_warn "CPUFreq limits could not be capped, the baseline uses the current CPU frequencies"
    fi
fi

sample_index=0
while [ "$sample_index" -lt "$BASELINE_SAMPLES" ]; do
    sample_votes baseline || true
    sleep 1
    sample_index=$((sample_index + 1))
done

if ! cpufreq_policies_restore_max "$CAP_STATE"; then
    test_result_record FAIL "The original CPUFreq scaling_max_freq limits could not be restored after the baseline, see $CAP_STATE"
fi

workers=$(get_online_cpus 2>/dev/null | awk 'END { print NR }')
[ "${workers:-0}" -gt 0 ] || workers=1
size_mib=$(memory_load_size_mib "$workers" 32) || size_mib=16
if ! memory_load_workers_start latency "$LOAD_SECONDS" "$workers" "$size_mib" "$OUT_DIR"; then
    test_result_finish SKIP "$TESTNAME SKIP: no memory load tool is available, provide lmbench lat_mem_rd (or bw_mem or dd) in the image"
fi
case "$MEMORY_LOAD_TOOL" in
    lat_mem_rd*)
        ;;
    *)
        log_warn "lat_mem_rd is not available, using $MEMORY_LOAD_TOOL: this is a bandwidth load, so latency-only memlat monitors are not exercised"
        ;;
esac
log_info "Latency load: $workers worker(s) of $MEMORY_LOAD_TOOL on ${size_mib} MiB buffers for ${LOAD_SECONDS}s"

# The first second lets CPUFreq and the memlat firmware ramp.
sleep 1
sample_index=1
while [ "$sample_index" -lt "$LOAD_SECONDS" ]; do
    sample_votes load || true
    sleep 1
    sample_index=$((sample_index + 1))
done

if ! memory_load_workers_stop; then
    test_result_record FAIL "$MEMORY_LOAD_FAILED of $workers memory load worker(s) failed, so the load did not run as intended: $(tail -q -n 1 "$OUT_DIR"/memory-load-*.log 2>/dev/null | sort -u | head -n 2 | tr '\n' ' ')"
fi

if ! grep -q '^load ' "$samples_file" || ! grep -q '^baseline ' "$samples_file"; then
    test_result_finish FAIL "$TESTNAME FAIL: no $mode vote was sampled in both the baseline and the load window, see $samples_file and $summary_log"
fi
baseline_note="idle baseline"
[ "$capped" -eq 1 ] && baseline_note="baseline at cpuinfo_min_freq"

# One result per memlat bus: each must rise on its own, keyed_samples_rise
# compares its load median with its idle range and its top frequency.
if [ "$mode" = devfreq ]; then
    # First pass: the verdict of every bus, so that a flat bus can be judged
    # against the buses that rose in the same run.
    rise_file="$OUT_DIR/memlat_rise.txt"
    : >"$rise_file"
    for dev in $memlat_devices; do
        name=${dev##*/}
        top=$(devfreq_max_available_freq "$dev" 2>/dev/null || printf '%s\n' -)
        rise=$(keyed_samples_rise "$samples_file" baseline load "$name" "$top") || rise=unsampled
        printf '%s %s %s\n' "$dev" "$top" "$rise" >>"$rise_file"
    done
    rose_buses=$(awk '$3 == "raised" { n = $1; sub(/.*\//, "", n); printf "%s%s", sep, n; sep = " " }' "$rise_file")
    # The scaling_cur_freq median and maximum of each CPUFreq policy under
    # the load. A policy counts as at cpuinfo_max_freq by its load median, the
    # statistic the bus verdicts use, so one sample at the maximum is not
    # evidence that a frequency threshold held.
    cpu_peak=""
    cpu_at_max=0
    for policy in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do
        pmax=$(read_first_line "$policy/cpuinfo_max_freq")
        prise=$(keyed_samples_rise "$samples_file" baseline load "cpufreq:${policy##*/}") || continue
        # shellcheck disable=SC2086 # One word per field of the verdict line.
        set -- $prise
        cpu_peak="$cpu_peak ${policy##*/}=$7/$8/${pmax:-?}"
        if is_unsigned_number "$pmax" && [ "$7" -ge "$pmax" ]; then
            cpu_at_max=1
        fi
    done
    cpu_peak="load median/max/cpuinfo_max_freq kHz:${cpu_peak:- none sampled}"
    # The ddr bus holding its top for most of the load (load median at the
    # top), from an idle median below it. Each SCMI memlat monitor raises its
    # top ddr level at the same CPU frequency threshold as its ddr-qos boost
    # level, with a stricter memory-boundness ceiling, so this shows that the
    # boost condition held.
    ddr_top_note=$(awk '{ n = $1; sub(/.*\//, "", n) } n == "ddr" && $3 != "at-top" && $3 != "unsampled" && $2 ~ /^[0-9]+$/ && $9 + 0 >= $2 + 0 { print "ddr held its top " $2 " (load median) under the load" }' "$rise_file")
    case "$MEMORY_LOAD_TOOL" in
        lat_mem_rd*) latency_load=1 ;;
        *) latency_load=0 ;;
    esac
    while read -r dev top rise; do
        name=${dev##*/}
        if [ "$rise" = unsampled ]; then
            test_result_record FAIL "memlat bus $name: cur_freq was not readable in both windows, see $samples_file"
            continue
        fi
        # shellcheck disable=SC2086 # One word per field of the verdict line.
        set -- $rise
        detail="$name under $MEMORY_LOAD_TOOL load from the $baseline_note: idle median/p90/max $3/$4/$5 over $2 samples, load median/max $7/$8 over $6 samples, top $top"
        case "$1" in
            raised)
                test_result_record PASS "memlat raised the frequency of $detail"
                continue
                ;;
        esac
        levels=$(read_first_line "$dev/available_frequencies" | wc -w | tr -d ' ')
        if [ "$1" = at-top ]; then
            # The memlat maps tie each memory level to the CPU frequency, so
            # with every CPUFreq policy at cpuinfo_min_freq a bus at its top
            # is a stuck vote. Without the cap the CPUs may have voted it up.
            if [ "$capped" -eq 1 ] && [ "${levels:-0}" -ge 2 ]; then
                test_result_record FAIL "memlat bus $name stayed at its top $top with every CPUFreq policy capped at cpuinfo_min_freq, so its vote does not follow the CPUs: $detail; check trans_stat under /sys/class/devfreq/$name and the CPUCP memlat firmware"
            else
                why="the baseline could not be taken with CPUFreq capped at cpuinfo_min_freq"
                [ "$capped" -eq 0 ] || why="it lists ${levels:-0} available frequency"
                test_result_record SKIP "memlat bus was already at its top frequency while idle and $why, so it could not rise: $detail"
            fi
            continue
        fi
        others=$(printf '%s\n' "$rose_buses" | tr ' ' '\n' | grep -Fvx "$name" | tr '\n' ' ' | sed 's/ $//')
        if [ "$levels" -eq 2 ] && [ "$cpu_at_max" -eq 0 ] && [ -z "$ddr_top_note" ]; then
            # A two-level bus (such as ddr-qos, levels 1 and 100) is a boost
            # vote that the firmware raises only above a per-monitor CPU
            # frequency threshold, which the kernel does not expose. Neither
            # a policy load median at cpuinfo_max_freq nor the ddr bus load
            # median at its top shows that the threshold was crossed.
            test_result_record SKIP "memlat boost bus $name did not leave its base level, but neither a CPUFreq policy had its load median at its cpuinfo_max_freq ($cpu_peak) nor did the ddr bus hold its top (load median) under the load, so its per-monitor CPU frequency threshold may not have been crossed: $detail"
        else
            evidence="$cpu_peak"
            if [ "$latency_load" -eq 0 ]; then
                # memlat follows memory-latency-bound samples. A streaming
                # bw_mem or dd load stalls on memory as well, so a bus that
                # ignores it is still a failure, named with its load.
                evidence="load was $MEMORY_LOAD_TOOL, the bandwidth fallback because lat_mem_rd is not in the image; $evidence"
            fi
            if [ -n "$ddr_top_note" ] && [ "$levels" -eq 2 ]; then
                evidence="$ddr_top_note; $evidence"
            fi
            if [ -n "$others" ]; then
                evidence="other memlat bus(es) that rose: $others; $evidence"
            fi
            test_result_record FAIL "memlat did not raise the median frequency of $detail ($evidence); check trans_stat under /sys/class/devfreq/$name and dmesg for scmi-qcom-devfreq-memlat errors"
        fi
    done <"$rise_file"
else
    for consumer in $(printf '%s\n' "$cpu_consumers" | tr '|' ' '); do
        policy=$(readlink -f "/sys/devices/system/cpu/$consumer/cpufreq" 2>/dev/null || true)
        rows=$(awk -v c="$consumer@" 'index($2, c) == 1 { print $2 }' "$samples_file" | sort -u)
        rose=""
        stuck=""
        for key in $rows; do
            rise=$(keyed_samples_rise "$samples_file" baseline load "$key") || continue
            # shellcheck disable=SC2086 # One word per field of the verdict line.
            set -- $rise
            note="${key#*@} idle median/max $3/$5 -> load median/max $7/$8 kBps"
            if [ "$1" = raised ]; then
                rose="$rose; $note"
            else
                stuck="$stuck; $note"
            fi
        done
        detail="$consumer (${policy##*/}) under $workers worker(s) of $MEMORY_LOAD_TOOL from the $baseline_note"
        if [ -n "$rose" ]; then
            test_result_record PASS "$detail raised its OPP bandwidth vote:${rose#;}"
            continue
        fi
        if [ -z "$stuck" ]; then
            test_result_record FAIL "$detail: no vote row was sampled in both windows, see $summary_log"
            continue
        fi
        cpu_node=$(readlink -f "/sys/devices/system/cpu/$consumer/of_node" 2>/dev/null || true)
        opp_span=$(dt_opp_table_peaks "$cpu_node" 2>/dev/null | awk 'NR == 1 { $1 = ""; low = $0 } { $1 = ""; high = $0 } END { if (NR) print (low == high) ? "flat" : "varies" }')
        if [ "$opp_span" = flat ]; then
            test_result_record SKIP "$detail could not change its vote, its OPP table votes the same bandwidth at every OPP:${stuck#;}"
        elif [ "$capped" -ne 1 ]; then
            test_result_record SKIP "$detail did not change its vote, and CPUFreq could not be capped for a low baseline, so it may already be at its top OPP:${stuck#;}"
        else
            test_result_record FAIL "$detail did not raise its OPP bandwidth vote:${stuck#;}; check ${policy##*/} scaling_cur_freq under load and dmesg for qcom-cpufreq-hw bandwidth errors"
        fi
    done
fi

if [ -n "$log_mark" ] && kernel_log_since "$log_mark" "$OUT_DIR/kernel_log.txt" 2>/dev/null; then
    if grep -E '(scmi-qcom-devfreq-memlat|qcom-cpufreq-hw) [^ ]+: |cpufreq: ' "$OUT_DIR/kernel_log.txt" | grep -Ei 'fail|error|timed out|timeout' >"$OUT_DIR/memlat_kernel_errors.txt"; then
        test_result_record FAIL "memory scaling errors were logged during the test: $(head -n 2 "$OUT_DIR/memlat_kernel_errors.txt" | tr '\n' ' ')"
    fi
else
    log_info "The kernel log is not readable, memlat and CPUFreq errors during the test were not checked"
fi

test_result_finish
