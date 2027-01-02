#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers shared by the LLCC client suites: LLCC interconnect vote sampling,
# CPU memory client, Weston display client and phased runs. Source after
# functestlib.sh and lib_interconnect.sh.
# Callers set OUT_DIR, DURATION, MEM_MB, INTERFACE, REQUIRED, CPU_PID and DISP_PID.
#
# Upstream llcc-qcom (drivers/soc/qcom/llcc-qcom.c) exposes no slice status,
# usage or perfmon file, so the observable is the interconnect: every client
# that reaches DDR through the LLCC votes on the LLCC nodes of the icc-rpmh
# providers (qns_llcc in the gem_noc, llcc_mc in the mc_virt), and
# interconnect_summary (drivers/interconnect/core.c) lists each request with
# its consumer device.

# shellcheck disable=SC2034 # Variables are read by the sourcing suite.
CPU_PID=""
DISP_PID=""
# LLCC nodes of the interconnect providers. Names carry "@<provider>" since
# the icc-rpmh dynamic node IDs; qhs_llcc is the configuration port, not the
# data path.
LLCC_ICC_NODE_ERE='(qns_llcc|llcc_mc)[[:alnum:]_]*(@[^[:space:]]*)?'
# Display-side consumers: MDSS and DPU (mdp0-mem, mdp1-mem) and the GPU (gfx-mem).
LLCC_DISP_ERE='[0-9a-f]+\.(display-subsystem|display-controller|mdss|mdp|gpu)'
# CPU-side consumers: the CPU OPP votes (cpuN), the CPU bandwidth monitors are
# added by llcc_prereqs.
LLCC_CPU_ERE='cpu[0-9]+'
LLCC_SUMMARY=""
LLCC_BWMON_DEVS=""

# stop_clients
# Stop the CPU and display clients, a client that is already gone is clean.
stop_clients() {
    for sc_pid in $CPU_PID $DISP_PID; do
        [ -n "$sc_pid" ] || continue
        kill "$sc_pid" 2>/dev/null || true
        wait "$sc_pid" 2>/dev/null || true
    done
    pkill -f "llcc_cpu_client" 2>/dev/null || true
    pkill memtester 2>/dev/null || true
    pkill weston-simple-egl 2>/dev/null || true
    pkill weston-simple-shm 2>/dev/null || true
    sc_n=0
    while clients_running && [ "$sc_n" -lt 10 ]; do
        sleep 1
        sc_n=$((sc_n + 1))
    done
    CPU_PID=""
    DISP_PID=""
}

# clients_running
# Return 0 while a memtester, python memory client or Weston simple client
# process is alive.
clients_running() {
    command -v pgrep >/dev/null 2>&1 || return 1
    pgrep -x memtester >/dev/null 2>&1 && return 0
    pgrep -f llcc_cpu_client >/dev/null 2>&1 && return 0
    pgrep -f weston-simple >/dev/null 2>&1 && return 0
    return 1
}


# llcc_consumer_top <consumer>
# Print the highest opp-peak-kBps of a CPU bandwidth monitor, the top vote
# keyed_samples_rise compares with, or "-" when it is not a monitor.
llcc_consumer_top() {
    lct_top=$(awk -v d="$1" '$1 == d { print $2; exit }' "$LLCC_BWMON_DEVS" 2>/dev/null)
    printf '%s\n' "${lct_top:--}"
}

# llcc_sample_phase <phase>
# Sample the LLCC node requests of every consumer about every 500 ms for
# $DURATION seconds into $OUT_DIR/votes.txt as "<phase> <consumer> <peak> <ms>"
# (interconnect_vote_sample_window, requests on other nodes ignored) and keep
# the raw snapshots in $OUT_DIR/raw_<phase>.txt for the aggregation check.
llcc_sample_phase() {
    lsp_out="$OUT_DIR/votes_$1.txt"
    rm -f "$lsp_out" "$lsp_out.raw"
    ICC_TRACE_NODE_ERE=$LLCC_ICC_NODE_ERE ICC_TRACE_KEEP_RAW=1 \
        interconnect_vote_sample_window "$1" "$LLCC_SUMMARY" '[^[:space:]]+' "$DURATION" "$lsp_out"
    lsp_rc=$?
    mv -f "$lsp_out.raw" "$OUT_DIR/raw_$1.txt" 2>/dev/null
    cat "$lsp_out" >>"$OUT_DIR/votes.txt" 2>/dev/null
    log_info "Phase $1: $(grep -c '^@ ' "$OUT_DIR/raw_$1.txt" 2>/dev/null) interconnect_summary snapshots, LLCC votes per consumer:"
    interconnect_trace_log "$lsp_out" "$1" "$1" 8 || log_warn "Phase $1: no LLCC node request was sampled"
    return "$lsp_rc"
}

# llcc_phase_consumers <phase> <consumer-ere>
# Print the consumers matching <consumer-ere> sampled on the LLCC nodes in <phase>.
llcc_phase_consumers() {
    LPC_WANT="^(${2})\$" awk -v ph="$1" '
        BEGIN { want = ENVIRON["LPC_WANT"] }
        $1 == ph && $2 ~ want && !($2 in seen) { seen[$2] = 1; print $2 }
    ' "$OUT_DIR/votes.txt" 2>/dev/null
}

# llcc_cpu_raised <phase>
# Compare the LLCC vote of every CPU-side consumer in <phase> with the idle
# phase (keyed_samples_rise: load median above the idle p90, or at the monitor
# top while idle is below it) and log one LLCC-RISE line each. Sets
# LLCC_RISE_DETAIL. Returns 0 when one consumer is raised, 2 when every
# consumer sat at its top at idle, 1 otherwise (also when none was sampled).
llcc_cpu_raised() {
    LLCC_RISE_DETAIL=""
    lcr_rc=1
    lcr_n=0
    lcr_top_n=0
    for lcr_c in $(llcc_phase_consumers "$1" "$LLCC_CPU_ERE"); do
        lcr_n=$((lcr_n + 1))
        lcr_r=$(keyed_samples_rise "$OUT_DIR/votes.txt" idle "$1" "$lcr_c" "$(llcc_consumer_top "$lcr_c")") || lcr_r="no-idle-sample"
        log_info "LLCC-RISE $1 $lcr_c: verdict idle_n idle_med idle_p90 idle_max load_n load_med load_max = $lcr_r"
        LLCC_RISE_DETAIL="$LLCC_RISE_DETAIL $lcr_c:${lcr_r%% *}"
        case "$lcr_r" in
            raised*) lcr_rc=0 ;;
            at-top*) lcr_top_n=$((lcr_top_n + 1)) ;;
        esac
    done
    if [ "$lcr_rc" != 0 ] && [ "$lcr_n" -gt 0 ] && [ "$lcr_top_n" -eq "$lcr_n" ]; then
        return 2
    fi
    return "$lcr_rc"
}

# llcc_disp_voting <phase>
# Print the display-side consumers whose median LLCC vote in <phase> is above
# zero as "<consumer>=<median>", one per line. Returns 1 when none is.
llcc_disp_voting() {
    ldv_stats=$(keyed_samples_stats "$OUT_DIR/votes_$1.txt" "$1" 2>/dev/null) || return 1
    printf '%s\n' "$ldv_stats" | LDV_WANT="^(${LLCC_DISP_ERE})\$" awk '
        BEGIN { want = ENVIRON["LDV_WANT"] }
        $1 ~ want && $4 + 0 > 0 { print $1 "=" $4; found = 1 }
        END { exit !found }
    '
}

# llcc_aggregate_check <phase>
# Check the raw snapshots of <phase> with interconnect_summary_aggregate_violations
# on the LLCC nodes only: a node peak below its highest request peak, or an
# average below the sum of its request averages, that is seen unchanged in two
# consecutive snapshots is a vote the provider dropped (one seen once is an
# icc_set_bw() update in flight and is only counted). Writes the confirmed
# violations to $OUT_DIR/aggregate_<phase>.confirmed and logs the first ten.
# Returns 0 when one is confirmed, 1 when none is, 2 when the snapshots are
# unreadable. Call it directly, it logs to stdout.
llcc_aggregate_check() {
    lac_raw="$OUT_DIR/raw_$1.txt"
    [ -s "$lac_raw" ] || return 2
    lac_rc=0
    interconnect_summary_aggregate_violations "$lac_raw" >"$OUT_DIR/aggregate_$1.txt" || lac_rc=$?
    [ "$lac_rc" -le 1 ] || return 2
    LAC_NODE="^node=(${LLCC_ICC_NODE_ERE})\$" awk '
        BEGIN { want = ENVIRON["LAC_NODE"] }
        $2 ~ want {
            n = substr($1, 10) + 0
            key = substr($0, length($1) + 2)
            sn[++c] = n
            sk[c] = key
            line[c] = $0
            seen[n, key] = 1
        }
        END {
            for (i = 1; i <= c; i++) {
                if ((sn[i] - 1, sk[i]) in seen) {
                    print line[i]
                    confirmed = 1
                } else if (!((sn[i] + 1, sk[i]) in seen)) {
                    torn++
                }
            }
            printf "LLCC node aggregation mismatches seen in one snapshot only (updates in flight)=%d\n", torn > "/dev/stderr"
            exit !confirmed
        }
    ' "$OUT_DIR/aggregate_$1.txt" >"$OUT_DIR/aggregate_$1.confirmed" 2>"$OUT_DIR/aggregate_$1.torn"
    lac_rc=$?
    log_info "Phase $1: $(cat "$OUT_DIR/aggregate_$1.torn" 2>/dev/null), confirmed=$(wc -l <"$OUT_DIR/aggregate_$1.confirmed")"
    head -n 10 "$OUT_DIR/aggregate_$1.confirmed" | while IFS= read -r lac_l; do log_info "  LLCC-AGGREGATE $1 $lac_l"; done
    return "$lac_rc"
}

# start_cpu_client <phase>
# Start the CPU memory client in the background. The memtester exit status is
# written to $OUT_DIR/cpu_client_<phase>.rc when it ends on its own.
start_cpu_client() {
    rm -f "$OUT_DIR/cpu_client_$1.rc"
    if command -v memtester >/dev/null 2>&1; then
        log_info "CPU client: memtester ${MEM_MB}M 1 pass, timeout $((DURATION + 5))s, log $OUT_DIR/memtester_$1.log"
        (
            memtester_run "$((DURATION + 5))" "$OUT_DIR/memtester_$1.log" "$MEM_MB"
            printf '%s\n' "$?" >"$OUT_DIR/cpu_client_$1.rc"
        ) &
    elif command -v python3 >/dev/null 2>&1; then
        log_info "CPU client: python3 memory eater llcc_cpu_client ${MEM_MB}M for $((DURATION + 5))s"
        python3 - "$MEM_MB" "$((DURATION + 5))" llcc_cpu_client >"$OUT_DIR/cpu_client_$1.log" 2>&1 <<'PYEOF' &
import sys, time
mb = int(sys.argv[1])
end = time.monotonic() + int(sys.argv[2])
buf = bytearray(mb << 20)
step = 4096
while time.monotonic() < end:
    for off in range(0, len(buf), step * 16):
        buf[off] = (buf[off] + 1) & 0xFF
        if time.monotonic() >= end:
            break
PYEOF
    else
        return 1
    fi
    CPU_PID=$!
    return 0
}

start_display_client() {
    if command -v weston-simple-egl >/dev/null 2>&1; then
        sd_bin=weston-simple-egl
    elif command -v weston-simple-shm >/dev/null 2>&1; then
        sd_bin=weston-simple-shm
    else
        return 1
    fi
    log_info "Display client: $sd_bin XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR WAYLAND_DISPLAY=$WAYLAND_DISPLAY timeout $((DURATION + 5))s"
    timeout "$((DURATION + 5))" "$sd_bin" >"$OUT_DIR/display_client.log" 2>&1 &
    DISP_PID=$!
    return 0
}

# run_phase <name> <cpu 0|1> <display 0|1>
# Run the selected clients for $DURATION seconds (none for the idle baseline)
# while llcc_sample_phase samples the LLCC node votes. Returns 1 after
# stopping every client when a client cannot start or the summary cannot be
# read.
run_phase() {
    rp_name=$1
    log_info "Phase $rp_name: cpu=$2 display=$3 duration=${DURATION}s summary=$LLCC_SUMMARY"
    if [ "$2" = 1 ]; then
        if ! start_cpu_client "$rp_name"; then
            stop_clients
            test_result_record FAIL "CPU client failed to start in phase $rp_name"
            return 1
        fi
    fi
    if [ "$3" = 1 ]; then
        if ! start_display_client; then
            stop_clients
            test_result_record FAIL "display client failed to start in phase $rp_name"
            return 1
        fi
    fi
    if ! llcc_sample_phase "$rp_name"; then
        stop_clients
        test_result_record FAIL "interconnect_summary could not be read in phase $rp_name: $LLCC_SUMMARY"
        return 1
    fi
    rp_disp_alive=1
    if [ "$3" = 1 ]; then
        kill -0 "$DISP_PID" 2>/dev/null || rp_disp_alive=0
    fi
    rp_cpu_alive=1
    if [ "$2" = 1 ]; then
        kill -0 "$CPU_PID" 2>/dev/null || rp_cpu_alive=0
    fi
    stop_clients
    if [ "$3" = 1 ] && [ "$rp_disp_alive" = 0 ]; then
        test_result_record FAIL "display client exited before the end of phase $rp_name: $(tail -n 3 "$OUT_DIR/display_client.log" 2>/dev/null | tr '\n' ' ')"
    fi
    if [ "$2" = 1 ]; then
        rp_log="$OUT_DIR/memtester_$rp_name.log"
        [ -s "$rp_log" ] || rp_log="$OUT_DIR/cpu_client_$rp_name.log"
        rp_rc=$(cat "$OUT_DIR/cpu_client_$rp_name.rc" 2>/dev/null)
        [ "$rp_cpu_alive" = 1 ] || log_info "CPU client ended before the end of phase $rp_name"
        log_info "CPU client phase $rp_name: exit status=${rp_rc:-none (stopped at phase end)} log tail: $(tail -n 2 "$rp_log" 2>/dev/null | tr '\n' ' ')"
        if grep -q 'FAILURE\|Traceback' "$rp_log" 2>/dev/null; then
            test_result_record FAIL "CPU client reported an error in phase $rp_name: $(grep -m 1 'FAILURE\|Traceback' "$rp_log")"
        elif [ -n "$rp_rc" ] && [ "$rp_rc" != 0 ] && [ "$rp_rc" != 124 ]; then
            test_result_record FAIL "CPU client exited with status $rp_rc in phase $rp_name: $(tail -n 2 "$rp_log" 2>/dev/null | tr '\n' ' ')"
        fi
    fi
    return 0
}

# llcc_prereqs
# Check the LLCC node and its driver, the interconnect summary and its LLCC
# nodes, the CPU-side voters, the display, the clients and memory, and
# resolve MEM_MB. Returns 1 with LLCC_SKIP_REASON set, and LLCC_SKIP_REQ=1
# when the missing item must FAIL (an LLCC node not bound to qcom-llcc, no
# LLCC interconnect node, no CPU-side voter although the device tree has
# bandwidth monitors, or an item --required makes mandatory), else 0.
llcc_prereqs() {
    # shellcheck disable=SC2034 # Read by the sourcing suite.
    LLCC_SKIP_REQ=0
    if ! dt_list_compatible_nodes '(^|[[:space:]])qcom,[[:alnum:]_-]+-llcc([[:space:]]|$)' regex >"$OUT_DIR/llcc_nodes.txt" 2>/dev/null; then
        LLCC_SKIP_REASON="no enabled Qualcomm LLCC node in the runtime device tree"
        return 1
    fi
    while IFS= read -r lp_node; do
        [ -n "$lp_node" ] || continue
        lp_dev=$(find_platform_device_for_dt_node "$lp_node" 2>/dev/null) || lp_dev=""
        lp_drv=""
        [ -n "$lp_dev" ] && lp_drv=$(platform_device_driver_name "$lp_dev" 2>/dev/null)
        log_info "LLCC node $lp_node: device=${lp_dev:-none} driver=${lp_drv:-none} compatible=$(dt_property_text "$lp_node" compatible 2>/dev/null)"
        if [ "$lp_drv" != qcom-llcc ]; then
            LLCC_SKIP_REQ=1
            LLCC_SKIP_REASON="LLCC node $lp_node is bound to '${lp_drv:-no driver}' instead of qcom-llcc (CONFIG_QCOM_LLCC), check dmesg for its probe error"
            return 1
        fi
    done <"$OUT_DIR/llcc_nodes.txt"
    # --required applies to the interconnect summary and the display only.
    LLCC_SKIP_REQ=$REQUIRED
    if [ "$INTERFACE" != auto ]; then
        LLCC_SUMMARY=$INTERFACE
    elif lp_dir=$(interconnect_debugfs_dir); then
        LLCC_SUMMARY="$lp_dir/interconnect_summary"
    else
        LLCC_SKIP_REASON="interconnect_summary is not readable under /sys/kernel/debug/interconnect (CONFIG_DEBUG_FS, CONFIG_INTERCONNECT, debugfs mounted)"
        return 1
    fi
    if ! cat "$LLCC_SUMMARY" >"$OUT_DIR/summary_probe.txt" 2>/dev/null || [ ! -s "$OUT_DIR/summary_probe.txt" ]; then
        LLCC_SKIP_REASON="interconnect summary $LLCC_SUMMARY is not readable"
        return 1
    fi
    LLCC_SKIP_REQ=1
    LP_NODE="^(${LLCC_ICC_NODE_ERE})\$" awk '
        BEGIN { want = ENVIRON["LP_NODE"] }
        /^[^[:space:]]/ && NF == 3 && $1 ~ want { print $1, $2, $3 }
    ' "$OUT_DIR/summary_probe.txt" >"$OUT_DIR/llcc_icc_nodes.txt"
    if [ ! -s "$OUT_DIR/llcc_icc_nodes.txt" ]; then
        LLCC_SKIP_REASON="qcom-llcc is bound but $LLCC_SUMMARY has no qns_llcc or llcc_mc node (interconnect provider of the LLCC path missing), nodes with llcc: $(grep -o '^[^[:space:]]*llcc[^[:space:]]*' "$OUT_DIR/summary_probe.txt" | tr '\n' ' ')"
        return 1
    fi
    log_info "LLCC interconnect nodes (node avg peak kBps):"
    while IFS= read -r lp_l; do log_info "  $lp_l"; done <"$OUT_DIR/llcc_icc_nodes.txt"
    # CPU bandwidth monitors vote the CPU to LLCC path; LLCC monitors count
    # every master and are logged only.
    LLCC_BWMON_DEVS="$OUT_DIR/bwmon_devices.txt"
    lp_bw_rc=0
    bwmon_bound_devices "$OUT_DIR/bwmon_nodes.txt" "$LLCC_BWMON_DEVS" >"$OUT_DIR/bwmon_unbound.txt" || lp_bw_rc=$?
    # Binding is the BWMON suites' verdict; here an unbound monitor is only
    # one voter less.
    if [ "$lp_bw_rc" = 1 ]; then
        while IFS= read -r lp_l; do log_warn "Bandwidth monitor not used: $lp_l"; done <"$OUT_DIR/bwmon_unbound.txt"
    fi
    lp_cpu_bw=""
    while read -r lp_bdev _ lp_bnode; do
        [ -n "$lp_bdev" ] || continue
        if bwmon_is_llcc "$lp_bnode"; then
            log_info "LLCC bandwidth monitor $lp_bdev ($lp_bnode): counts every master, logged only"
            continue
        fi
        lp_cpu_bw="$lp_cpu_bw $lp_bdev"
    done <"$LLCC_BWMON_DEVS"
    for lp_bdev in $lp_cpu_bw; do
        LLCC_CPU_ERE="$LLCC_CPU_ERE|$(printf '%s' "$lp_bdev" | sed 's/\./\\./g')"
    done
    log_info "CPU-side LLCC consumers: $LLCC_CPU_ERE; display-side: $LLCC_DISP_ERE"
    if ! interconnect_summary_consumer_rows "$OUT_DIR/summary_probe.txt" "$LLCC_CPU_ERE" |
        LP_NODE="^(${LLCC_ICC_NODE_ERE})\$" awk 'BEGIN { want = ENVIRON["LP_NODE"] } $2 ~ want { print; f = 1 } END { exit !f }' >"$OUT_DIR/cpu_rows.txt"; then
        LLCC_SKIP_REQ=0
        [ -s "$OUT_DIR/bwmon_nodes.txt" ] && LLCC_SKIP_REQ=1
        LLCC_SKIP_REASON="no CPU-side request (CPU OPP vote or CPU bandwidth monitor) on the LLCC interconnect nodes; device-tree bandwidth monitors: $(wc -l <"$OUT_DIR/bwmon_nodes.txt")"
        return 1
    fi
    log_info "CPU-side requests on the LLCC nodes (consumer node avg peak):"
    head -n 20 "$OUT_DIR/cpu_rows.txt" | while IFS= read -r lp_l; do log_info "  $lp_l"; done
    LLCC_SKIP_REQ=$REQUIRED
    if ! display_any_attached; then
        LLCC_SKIP_REASON="no connected display connector in /sys/class/drm"
        return 1
    fi
    log_info "Display: $(display_connected_summary 2>/dev/null)"
    if ! command -v weston-simple-egl >/dev/null 2>&1 && ! command -v weston-simple-shm >/dev/null 2>&1; then
        LLCC_SKIP_REASON="no Wayland display client (weston-simple-egl or weston-simple-shm) is installed"
        return 1
    fi
    if ! weston_pick_env_or_start "LLCC"; then
        LLCC_SKIP_REASON="no usable Weston compositor for the display client"
        return 1
    fi
    LLCC_SKIP_REQ=0
    if ! command -v memtester >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
        LLCC_SKIP_REASON="no memory client: neither memtester nor python3 is installed"
        return 1
    fi
    if [ "$MEM_MB" = auto ]; then
        llcc_kb=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null)
        if [ -z "$llcc_kb" ]; then
            LLCC_SKIP_REASON="MemAvailable is not readable in /proc/meminfo"
            return 1
        fi
        MEM_MB=$((llcc_kb / 2048))
        [ "$MEM_MB" -gt 1024 ] && MEM_MB=1024
    fi
    if [ "$MEM_MB" -lt 16 ]; then
        LLCC_SKIP_REASON="not enough free memory for the CPU client: ${MEM_MB} MB"
        return 1
    fi
    log_info "CPU client memory: ${MEM_MB} MB"
    : >"$OUT_DIR/votes.txt"
    return 0
}
