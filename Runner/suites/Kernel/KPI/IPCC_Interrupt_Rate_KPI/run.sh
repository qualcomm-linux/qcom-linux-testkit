#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
fi
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_ipcc.sh"

TESTNAME="IPCC_Interrupt_Rate_KPI"
cd "$SCRIPT_DIR" || exit 1
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
RESULT_DIR="$SCRIPT_DIR/results"
PROC_INTERRUPTS=/proc/interrupts
SAMPLES=5
WINDOW=3
WARMUP=1
MIN_RATE=""
BURST=1000
LOOKUP_TIMEOUT=5
REQUIRED=0

usage() {
    echo "Usage: $0 [--samples N] [--window S] [--warmup N] [--min-rate IRQ_PER_S] [--burst N] [--lookup-timeout S] [--required 0|1]"
}
while [ $# -gt 0 ]; do
    case "$1" in
        --samples) [ $# -ge 2 ] || { usage >&2; exit 2; }; SAMPLES="$2"; shift 2 ;;
        --window) [ $# -ge 2 ] || { usage >&2; exit 2; }; WINDOW="$2"; shift 2 ;;
        --warmup) [ $# -ge 2 ] || { usage >&2; exit 2; }; WARMUP="$2"; shift 2 ;;
        --min-rate) [ $# -ge 2 ] || { usage >&2; exit 2; }; MIN_RATE="$2"; shift 2 ;;
        --burst) [ $# -ge 2 ] || { usage >&2; exit 2; }; BURST="$2"; shift 2 ;;
        --lookup-timeout) [ $# -ge 2 ] || { usage >&2; exit 2; }; LOOKUP_TIMEOUT="$2"; shift 2 ;;
        --required) [ $# -ge 2 ] || { usage >&2; exit 2; }; REQUIRED="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done
for v in "$SAMPLES" "$WINDOW" "$WARMUP" "$BURST" "$LOOKUP_TIMEOUT"; do
    case "$v" in ''|*[!0-9]*) echo "numeric option expected, got '$v'" >&2; exit 2 ;; esac
done
case "$MIN_RATE" in
    '') ;;
    *[!0-9.]*|.*|*.|*.*.*) echo "--min-rate expects irq/s such as 5 or 0.5, got '$MIN_RATE'" >&2; exit 2 ;;
esac
if [ "$SAMPLES" -lt 1 ] || [ "$WINDOW" -lt 1 ] || [ "$BURST" -lt 1 ] || [ "$LOOKUP_TIMEOUT" -lt 1 ]; then
    echo "--samples, --window, --burst and --lookup-timeout must be >= 1" >&2
    exit 2
fi
case "$REQUIRED" in 0|1) ;; *) echo "--required must be 0 or 1" >&2; exit 2 ;; esac

GEN_PID=""
GEN_STOP="$RESULT_DIR/generator.stop"
# The lookup in progress when the generator is stopped can wait 10 s per
# GLINK edge for an intent. Set per IPCRTR edge once they are known.
GEN_GRACE=$((LOOKUP_TIMEOUT + 15))
GEN_STOPPED=1
cleanup() {
    if [ -n "$GEN_PID" ]; then
        if ! ipcc_qrtr_drive_stop "$gen_dir" "$GEN_STOP" "$GEN_GRACE" "$GEN_PID"; then
            GEN_STOPPED=0
            log_warn "QRTR generator still running ${GEN_GRACE}s after the stop request, stopped with its lookup loop"
        fi
        GEN_PID=""
    fi
    return 0
}
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted"' HUP INT TERM

rm -rf "$RESULT_DIR"
mkdir -p "$RESULT_DIR" || exit 1
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# Intent request timeouts are counted from here, not since boot.
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)

nodes="$RESULT_DIR/ipcc_nodes.log"
ipcc_dt_nodes >"$nodes" 2>/dev/null || true
if [ ! -s "$nodes" ]; then
    test_result_finish_unavailable "$REQUIRED" "$TESTNAME: no enabled qcom IPCC node in the device tree (required=$REQUIRED)"
fi

a="$RESULT_DIR/a.log"
b="$RESULT_DIR/b.log"
ipcc_irq_snapshot "$PROC_INTERRUPTS" "$a" || test_result_finish FAIL "$TESTNAME FAIL: cannot read $PROC_INTERRUPTS"
if [ ! -s "$a" ]; then
    test_result_finish FAIL "$TESTNAME FAIL: IPCC node present but no interrupt with chip ipcc in $PROC_INTERRUPTS"
fi
glink_irqs=$(ipcc_snapshot_count "$a" "$IPCC_GLINK_IRQ_NAME")
log_info "ipcc child interrupts: $(wc -l <"$a" | tr -d ' '), named $IPCC_GLINK_IRQ_NAME: $glink_irqs"
if [ "$glink_irqs" -eq 0 ]; then
    test_result_finish_unavailable "$REQUIRED" "$TESTNAME: no $IPCC_GLINK_IRQ_NAME interrupt on the ipcc irqchip, no GLINK edge to drive IPCC traffic through (required=$REQUIRED)"
fi
endpoints="$RESULT_DIR/qrtr_endpoints.log"
ipcc_qrtr_endpoints "$endpoints"
rc=$?
while IFS='|' read -r ep_dev ep_path ep_drv; do
    log_info "QRTR endpoint: $ep_dev driver=$ep_drv ($ep_path)"
done <"$endpoints"
case "$rc" in
    0) ;;
    1) test_result_finish_unavailable "$REQUIRED" "$TESTNAME: no rpmsg IPCRTR channel under /sys/bus/rpmsg/devices, no remote opened QRTR to drive IPCC traffic (start the remoteprocs) (required=$REQUIRED)" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: a remote opened the GLINK IPCRTR channel but it is not bound to qcom_smd_qrtr (load qrtr-smd): $(awk -F '|' '$3 != "qcom_smd_qrtr" { printf "%s%s driver=%s", sep, $2, $3; sep = ", " }' "$endpoints")" ;;
esac
GEN_GRACE=$((LOOKUP_TIMEOUT + 10 * $(wc -l <"$endpoints" | tr -d ' ') + 5))
# Per-edge glink-smem deltas show which remote stopped answering.
edge_map="$RESULT_DIR/qrtr_edge_hwirqs.log"
if ipcc_qrtr_edge_hwirqs "$endpoints" "$nodes" >"$edge_map"; then
    log_info "$IPCC_GLINK_IRQ_NAME interrupts of the IPCRTR edges (from the glink-edge DT interrupts): $(tr '|\n' '= ' <"$edge_map" | sed 's/ $//')"
else
    log_info "the glink-edge DT interrupts of the IPCRTR edges cannot be read, per-interrupt deltas are reported by hwirq"
fi

# Probe the generator once before measuring.
gen_dir="$RESULT_DIR/generator"
progress="$RESULT_DIR/generator.progress"
ipcc_qrtr_drive 1 "$gen_dir" "$LOOKUP_TIMEOUT"
rc=$?
case "$rc" in
    0) ;;
    2) test_result_finish_unavailable "$REQUIRED" "$TESTNAME: no QRTR lookup provider (need qrtr-lookup in PATH, or python3 with $TOOLS/qrtr_lookup.py) or no QRTR kernel support (required=$REQUIRED)" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: QRTR lookup through ${QRTR_LOOKUP_PROVIDER:-none} failed rc=$rc within ${LOOKUP_TIMEOUT}s although an IPCRTR endpoint is bound, $(ipcc_glink_stall_evidence "$endpoints" "$LOG_MARK" "$progress" "$gen_dir/lookup.log")" ;;
esac
log_info "Generator: QRTR lookups back to back through ${QRTR_LOOKUP_PROVIDER:-unknown} (${QRTR_LOOKUP_COMMAND:-}) until the measurement ends, in bounded runs of up to $BURST, each client close sends DEL_CLIENT to the remote QRTR nodes over GLINK; nodes listed: $(ipcc_qrtr_lookup_nodes "$gen_dir/lookup.log")"
log_info "Measurement: window=${WINDOW}s samples=$SAMPLES warmup=$WARMUP; base build"
# shellcheck disable=SC2046 # device name list
log_re="$(ipcc_kernel_log_regex $(ipcc_qrtr_edges "$endpoints"))|$IPCC_GENERATOR_LOG_REGEX"
log_info "kernel log scope: $log_re"
scan_dmesg_errors "$RESULT_DIR/kernel_before" "$log_re" >/dev/null 2>&1 || true

# Idle reference with the generator stopped, so that the loaded glink-smem rate
# can be compared with the traffic other GLINK clients cause on their own.
sleep 1
ipcc_irq_snapshot "$PROC_INTERRUPTS" "$a" || test_result_finish FAIL "$TESTNAME FAIL: cannot read $PROC_INTERRUPTS"
t0=$(awk '{ print $1 }' /proc/uptime)
sleep "$WINDOW"
ipcc_irq_snapshot "$PROC_INTERRUPTS" "$b" || test_result_finish FAIL "$TESTNAME FAIL: cannot read $PROC_INTERRUPTS"
t1=$(awk '{ print $1 }' /proc/uptime)
idle_gd=$(ipcc_snapshot_delta "$a" "$b" "$IPCC_GLINK_IRQ_NAME")
idle_grate=$(counter_rate_per_second "$idle_gd" "$t0" "$t1")
idle_rate=$(counter_rate_per_second "$(ipcc_snapshot_delta "$a" "$b")" "$t0" "$t1")
log_info "idle window: ipcc=$idle_rate irq/s ${IPCC_GLINK_IRQ_NAME}_delta=$idle_gd rate=$idle_grate irq/s"

# One ledger line per generator run: "<status> <completed lookups>". One
# progress line, the uptime, per completed lookup, for the per-window lookup
# count and the longest interval between completed lookups.
ledger="$RESULT_DIR/generator.ledger"
deltas="$RESULT_DIR/glink_deltas.log"
irq_ledger="$RESULT_DIR/glink_deltas_by_window.log"
: >"$ledger"
: >"$progress"
: >"$irq_ledger"
(
    while [ ! -e "$GEN_STOP" ]; do
        ipcc_qrtr_drive "$BURST" "$gen_dir" "$LOOKUP_TIMEOUT" "$progress" "$GEN_STOP"
        gen_rc=$?
        echo "$gen_rc $IPCC_DRIVE_OK" >>"$ledger"
        [ "$gen_rc" -eq 0 ] || break
    done
) &
GEN_PID=$!

rates="$RESULT_DIR/rates.txt"
glink_rates="$RESULT_DIR/glink_rates.txt"
op_rates="$RESULT_DIR/op_rates.txt"
: >"$rates"
: >"$glink_rates"
: >"$op_rates"
zero_windows=""
blocked_windows=""
silent_windows=""
noop_windows=""
edge_silent=""
sample_ops=0
n=0
total_runs=$((SAMPLES + WARMUP))
while [ "$n" -lt "$total_runs" ]; do
    ipcc_irq_snapshot "$PROC_INTERRUPTS" "$a" || test_result_finish FAIL "$TESTNAME FAIL: cannot read $PROC_INTERRUPTS"
    l0=$(wc -l <"$ledger" | tr -d ' ')
    p0=$(wc -l <"$progress" | tr -d ' ')
    t0=$(awk '{ print $1 }' /proc/uptime)
    sleep "$WINDOW"
    ipcc_irq_snapshot "$PROC_INTERRUPTS" "$b" || test_result_finish FAIL "$TESTNAME FAIL: cannot read $PROC_INTERRUPTS"
    t1=$(awk '{ print $1 }' /proc/uptime)
    l1=$(wc -l <"$ledger" | tr -d ' ')
    p1=$(wc -l <"$progress" | tr -d ' ')
    n=$((n + 1))
    c0=$(ipcc_total_count "$a")
    c1=$(ipcc_total_count "$b")
    if [ ! -s "$b" ] || [ "$c1" -lt "$c0" ]; then
        test_result_finish FAIL "$TESTNAME FAIL: invalid measurement, ipcc counters $c0 -> $c1 with $(wc -l <"$b" | tr -d ' ') interrupts"
    fi
    ops=$((p1 - p0))
    bad=0
    if [ "$l1" -gt "$l0" ]; then
        bad=$(sed -n "$((l0 + 1)),${l1}p" "$ledger" | awk '$1 != 0 { n++ } END { printf "%d\n", n }')
    fi
    if [ "$bad" -gt 0 ]; then
        cleanup
        test_result_finish FAIL "$TESTNAME FAIL: QRTR generator run failed in window $n (ledger \"$(sed -n "${l1}p" "$ledger")\": status, completed lookups), $(ipcc_glink_stall_evidence "$endpoints" "$LOG_MARK" "$progress" "$gen_dir/lookup.log")"
    fi
    gd=$(ipcc_snapshot_delta "$a" "$b" "$IPCC_GLINK_IRQ_NAME")
    rate=$(counter_rate_per_second "$((c1 - c0))" "$t0" "$t1")
    grate=$(counter_rate_per_second "$gd" "$t0" "$t1")
    orate=$(counter_rate_per_second "$ops" "$t0" "$t1")
    ipcc_snapshot_irq_deltas "$a" "$b" "$IPCC_GLINK_IRQ_NAME" >"$deltas"
    if [ "$n" -le "$WARMUP" ]; then
        per_irq=$(ipcc_irq_deltas_record "$deltas" "w$n" "$irq_ledger")
        log_info "warm-up $n: lookups=$ops ipcc=$rate irq/s $IPCC_GLINK_IRQ_NAME=$grate irq/s hwirq:delta=$per_irq (discarded)"
        continue
    fi
    per_irq=$(ipcc_irq_deltas_record "$deltas" "s$((n - WARMUP))" "$irq_ledger")
    log_info "sample $((n - WARMUP)): lookups=$ops ipcc_delta=$((c1 - c0)) rate=$rate irq/s ${IPCC_GLINK_IRQ_NAME}_delta=$gd rate=$grate irq/s hwirq:delta=$per_irq"
    echo "$rate" >>"$rates"
    echo "$grate" >>"$glink_rates"
    echo "$orate" >>"$op_rates"
    sample_ops=$((sample_ops + ops))
    [ "$ops" -gt 0 ] || noop_windows="$noop_windows $((n - WARMUP)):$IPCC_GLINK_IRQ_NAME=$gd"
    # Every completed lookup sends DEL_CLIENT over each IPCRTR edge, so the
    # edge interrupt counts in a window in which lookups completed.
    if [ "$ops" -ge 2 ] && [ -s "$edge_map" ] && es=$(ipcc_qrtr_edges_silent "$deltas" "$edge_map"); then
        edge_silent="$edge_silent $((n - WARMUP)):lookups=$ops,$es"
    fi
    if [ "$gd" -eq 0 ]; then
        zero_windows="$zero_windows $((n - WARMUP)):lookups=$ops,$IPCC_GLINK_IRQ_NAME=$gd"
        if [ "$ops" -eq 0 ]; then
            blocked_windows="$blocked_windows $((n - WARMUP))"
        else
            silent_windows="$silent_windows $((n - WARMUP))"
        fi
    fi
done
t_end=$t1
cleanup

# A generator run that fails at the last window reports into the ledger only after
# the generator stopped, so the whole ledger is checked again.
late_bad=$(awk '$1 != 0 { print; exit }' "$ledger")
if [ -n "$late_bad" ]; then
    test_result_finish FAIL "$TESTNAME FAIL: QRTR generator run failed (ledger \"$late_bad\": status, completed lookups), $(ipcc_glink_stall_evidence "$endpoints" "$LOG_MARK" "$progress" "$gen_dir/lookup.log")"
fi
if ! stats=$(values_summary_stats <"$rates"); then
    test_result_finish FAIL "$TESTNAME FAIL: no KPI sample collected ($SAMPLES sample windows requested)"
fi
read -r _ min median max <<STATS
$stats
STATS
read -r _ gmin gmedian gmax <<STATS
$(values_summary_stats <"$glink_rates")
STATS
read -r _ omin omedian omax <<STATS
$(values_summary_stats <"$op_rates")
STATS
gen_label="${QRTR_LOOKUP_PROVIDER:-unknown}:burst=$BURST"
attributed=$(awk -v l="$gmedian" -v i="$idle_grate" 'BEGIN { printf "%.2f", l - i }')
{
    printf 'metric\tunit\tsamples\tmedian\tmin\tmax\tgenerator\n'
    printf 'ipcc_irq_rate\tirq/s\t%s\t%s\t%s\t%s\t%s\n' "$SAMPLES" "$median" "$min" "$max" "$gen_label"
    printf 'ipcc_glink_irq_rate\tirq/s\t%s\t%s\t%s\t%s\t%s\n' "$SAMPLES" "$gmedian" "$gmin" "$gmax" "$gen_label"
    printf 'ipcc_glink_idle_rate\tirq/s\t1\t%s\t%s\t%s\tnone\n' "$idle_grate" "$idle_grate" "$idle_grate"
    printf 'ipcc_glink_generator_rate\tirq/s\t%s\t%s\t-\t-\t%s\n' "$SAMPLES" "$attributed" "$gen_label"
    printf 'qrtr_lookup_rate\tops/s\t%s\t%s\t%s\t%s\t%s\n' "$SAMPLES" "$omedian" "$omin" "$omax" "$gen_label"
} >"$RESULT_DIR/kpi.tsv"
cat "$RESULT_DIR/kpi.tsv"
log_info "$IPCC_GLINK_IRQ_NAME rate attributed to the generator: $attributed irq/s (loaded median $gmedian - idle $idle_grate); the rate depends on the lookup provider speed"
edge_deltas=$(ipcc_irq_deltas_by_edge "$irq_ledger" "$edge_map")
log_info "per-edge $IPCC_GLINK_IRQ_NAME deltas over the warm-up (w) and sample (s) windows: $edge_deltas"
# Only a whole generator run is bounded, so a lookup whose client close waits
# for a GLINK intent leaves an interval longer than --lookup-timeout without
# failing the run.
longest=$(values_longest_gap "$t_end" <"$progress" || true)
long_gap=0
gap_note=""
if [ -n "$longest" ]; then
    log_info "longest interval between completed lookups: ${longest}s (--lookup-timeout ${LOOKUP_TIMEOUT}s)"
    if awk -v l="$longest" -v t="$LOOKUP_TIMEOUT" 'BEGIN { exit !(l > t) }'; then
        long_gap=1
        gap_note=", the longest interval between completed lookups was ${longest}s, over --lookup-timeout ${LOOKUP_TIMEOUT}s"
    fi
fi
# The generator runs through every window (a failed run ends the test), so a
# window without a glink-smem interrupt means it produced no IPCC traffic, which
# must not be reported as a rate. Lookups are counted one by one as they
# complete, so a slow provider still shows progress inside a long run.
# A window without a completed lookup, or a long interval between completed
# lookups, means the generator was blocked: a QRTR socket close sends
# DEL_CLIENT, and qcom_glink_request_intent() waits 10 s for an intent from
# the remote before it logs "intent request timed out". Other GLINK clients can
# keep glink-smem counting meanwhile, so the window need not be zero.
# Every run completed, so once the generator stopped no client close is
# waiting and the evidence is read at once, unless it had to be killed.
stall=""
intent_timeouts=0
if [ "$sample_ops" -eq 0 ] || [ -n "$zero_windows$noop_windows$edge_silent" ] || [ "$long_gap" -eq 1 ]; then
    stall_wait=""
    [ "$GEN_STOPPED" -eq 1 ] || stall_wait=$progress
    stall=$(ipcc_glink_stall_evidence "$endpoints" "$LOG_MARK" "$stall_wait")
    case "$stall" in
        *"intent_request_timeouts=0 "*|*" since boot"*) ;;
        *) intent_timeouts=1 ;;
    esac
fi
if [ "$sample_ops" -eq 0 ]; then
    test_result_record FAIL "QRTR generator completed no lookup in the $SAMPLES sample windows of ${WINDOW}s (a lookup slower than the measurement, raise --window or --samples, or a QRTR socket close waiting for a GLINK intent)$gap_note, per-edge $IPCC_GLINK_IRQ_NAME deltas: $edge_deltas, $stall"
elif [ -n "$zero_windows" ]; then
    why=""
    if [ -n "$blocked_windows" ]; then
        if [ "$intent_timeouts" -eq 0 ]; then
            why=", the generator was blocked in window(s)$blocked_windows (no lookup completed: a lookup slower than the window, or a QRTR socket close waiting for a GLINK intent)"
        else
            why=", the generator was blocked in window(s)$blocked_windows (a QRTR socket close waited for a GLINK intent the remote never granted)"
        fi
    fi
    if [ -n "$silent_windows" ]; then
        why="$why, the remote did not return GLINK RX_DONE or intents in window(s)$silent_windows"
    fi
    test_result_record FAIL "QRTR generator ran but no $IPCC_GLINK_IRQ_NAME IPCC interrupt arrived in sample window(s):$zero_windows$why$gap_note, per-edge $IPCC_GLINK_IRQ_NAME deltas: $edge_deltas, $stall"
elif { [ -n "$noop_windows" ] || [ "$long_gap" -eq 1 ]; } && [ "$intent_timeouts" -eq 1 ]; then
    test_result_record FAIL "QRTR generator was blocked by a QRTR socket close that waited for a GLINK intent the remote never granted${noop_windows:+, no lookup completed in sample window(s):$noop_windows}$gap_note, per-edge $IPCC_GLINK_IRQ_NAME deltas: $edge_deltas, $stall"
elif [ -n "$edge_silent" ]; then
    test_result_record FAIL "IPCRTR edge interrupt(s) did not count in sample window(s) in which QRTR lookups completed, the remote did not return GLINK RX_DONE or intents:$edge_silent, per-edge $IPCC_GLINK_IRQ_NAME deltas: $edge_deltas, $stall"
else
    if [ -n "$noop_windows" ] || [ "$long_gap" -eq 1 ]; then
        log_warn "QRTR generator made no progress for a while${noop_windows:+, no lookup completed in sample window(s):$noop_windows}$gap_note, with no intent request timeout logged during the test: a slow lookup provider, not judged ($stall)"
    fi
    test_result_record PASS "ipcc irq rate under QRTR load: median=$median min=$min max=$max irq/s, $IPCC_GLINK_IRQ_NAME median=$gmedian irq/s (idle $idle_grate) at $omedian lookups/s over $SAMPLES samples, longest interval between completed lookups ${longest:-n/a}s"
fi
if [ -n "$MIN_RATE" ]; then
    if awk -v m="$median" -v g="$MIN_RATE" 'BEGIN { exit !(m < g) }'; then
        test_result_record FAIL "median ipcc irq rate $median irq/s below goal $MIN_RATE irq/s"
    else
        test_result_record PASS "median ipcc irq rate meets goal $MIN_RATE irq/s"
    fi
fi
kernel_log_new_errors "$RESULT_DIR/kernel_before" "$RESULT_DIR/kernel" "$log_re" "$RESULT_DIR/kernel_new_errors.log"
case "$?" in
    0)
        log_file_with_label KERNEL-NEW "$RESULT_DIR/kernel_new_errors.log" 20
        test_result_record FAIL "new IPCC/GLINK/QRTR kernel errors during the run ($(wc -l <"$RESULT_DIR/kernel_new_errors.log" | tr -d ' ') lines), first: $(head -n 1 "$RESULT_DIR/kernel_new_errors.log"), see $RESULT_DIR/kernel_new_errors.log" ;;
    1) test_result_record PASS "no new IPCC/GLINK/QRTR kernel errors" ;;
    *) test_result_record SKIP "kernel log unavailable status=${DMESG_ACCESS_STATUS:-unknown} artifact=$RESULT_DIR/kernel/dmesg_access.log" ;;
esac
test_result_finish
