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

TESTNAME="IPCC_Interrupt_Stability"
cd "$SCRIPT_DIR" || exit 1
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
RESULT_DIR="$SCRIPT_DIR/results"
PROC_INTERRUPTS=/proc/interrupts
ITERATIONS=30
INTERVAL=1
BURST=8
CLIENTS=2
LOOKUP_TIMEOUT=5
MAX_SLAB_GROWTH_KB=8192
MAX_SOCKET_GROWTH=32
REQUIRED=0
# Before the reference is taken, wait up to SETTLE_TIMEOUT seconds for the
# ipcc interrupt set to stay unchanged over SETTLE_WINDOW seconds with no
# remote processor crashed, so the reference is not taken while a remote
# processor is still registering or freeing its interrupts. Interrupts
# registered later are adopted.
SETTLE_TIMEOUT=60
SETTLE_WINDOW=3

usage() {
    echo "Usage: $0 [--iterations N] [--interval S] [--burst N] [--clients N] [--lookup-timeout S] [--max-slab-growth-kb K] [--max-socket-growth N] [--required 0|1]"
    echo "The reference is taken once the ipcc interrupt set is unchanged over ${SETTLE_WINDOW}s with no"
    echo "remoteproc crashed, waiting at most ${SETTLE_TIMEOUT}s. Interrupts registered later, such as the"
    echo "glink-smem of a remoteproc that finishes booting, are logged and adopted. A removed interrupt,"
    echo "or a glink-smem interrupt that counted under load and stops, is a FAIL."
}
while [ $# -gt 0 ]; do
    case "$1" in
        --iterations) [ $# -ge 2 ] || { usage >&2; exit 2; }; ITERATIONS="$2"; shift 2 ;;
        --interval) [ $# -ge 2 ] || { usage >&2; exit 2; }; INTERVAL="$2"; shift 2 ;;
        --burst) [ $# -ge 2 ] || { usage >&2; exit 2; }; BURST="$2"; shift 2 ;;
        --clients) [ $# -ge 2 ] || { usage >&2; exit 2; }; CLIENTS="$2"; shift 2 ;;
        --lookup-timeout) [ $# -ge 2 ] || { usage >&2; exit 2; }; LOOKUP_TIMEOUT="$2"; shift 2 ;;
        --max-slab-growth-kb) [ $# -ge 2 ] || { usage >&2; exit 2; }; MAX_SLAB_GROWTH_KB="$2"; shift 2 ;;
        --max-socket-growth) [ $# -ge 2 ] || { usage >&2; exit 2; }; MAX_SOCKET_GROWTH="$2"; shift 2 ;;
        --required) [ $# -ge 2 ] || { usage >&2; exit 2; }; REQUIRED="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done
for v in "$ITERATIONS" "$INTERVAL" "$BURST" "$CLIENTS" "$LOOKUP_TIMEOUT" "$MAX_SLAB_GROWTH_KB" "$MAX_SOCKET_GROWTH"; do
    case "$v" in ''|*[!0-9]*) echo "numeric option expected, got '$v'" >&2; exit 2 ;; esac
done
if [ "$ITERATIONS" -lt 1 ] || [ "$BURST" -lt 1 ] || [ "$CLIENTS" -lt 1 ] || [ "$LOOKUP_TIMEOUT" -lt 1 ]; then
    echo "--iterations, --burst, --clients and --lookup-timeout must be >= 1" >&2
    exit 2
fi
case "$REQUIRED" in 0|1) ;; *) echo "--required must be 0 or 1" >&2; exit 2 ;; esac

GEN_PIDS=""
cleanup() {
    if [ -n "$GEN_PIDS" ]; then
        # shellcheck disable=SC2086 # pid list
        wait_pids_bounded 5 "$RESULT_DIR/generator.cleanup" $GEN_PIDS || true
        GEN_PIDS=""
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
# Every IPCC controller is checked, because SoCs such as lemans and monaco
# have several and only one of them carries the remoteproc interrupts. An
# unbound controller that carries none is logged, not judged: this test drives
# the controller(s) with GLINK traffic and IPCC_Controller_Validation FAILs an
# unbound controller.
bindings="$RESULT_DIR/ipcc_bindings.log"
ipcc_bound_devices "$nodes" "$bindings"
[ "$?" -ne 3 ] || test_result_finish FAIL "$TESTNAME FAIL: cannot read $nodes or write $bindings"
while IFS='|' read -r b_node b_name b_path b_drv; do
    log_info "IPCC node $b_node: device=${b_name:-none} driver=$b_drv${b_path:+ ($b_path)}"
done <"$bindings"
if [ -z "$IPCC_BOUND_DEVICES" ]; then
    test_result_finish FAIL "$TESTNAME FAIL: no IPCC device is bound to qcom-ipcc before the run (unbound: $IPCC_UNBOUND_NODES)"
fi
if [ -n "$IPCC_UNBOUND_NODES" ]; then
    log_warn "IPCC controller(s) not bound to qcom-ipcc: $IPCC_UNBOUND_NODES. Not judged here unless the GLINK interrupts are missing, IPCC_Controller_Validation FAILs it"
fi

base="$RESULT_DIR/base.log"
cur="$RESULT_DIR/cur.log"
log_info "Waiting up to ${SETTLE_TIMEOUT}s for the ipcc interrupt set to be unchanged over ${SETTLE_WINDOW}s with no remoteproc crashed (remoteproc: $(remoteproc_state_summary))"
ipcc_irq_settle "$PROC_INTERRUPTS" "$base" "$SETTLE_TIMEOUT" "$SETTLE_WINDOW"
settle_rc=$?
log_file_with_label SETTLE "$base.log" 40
case "$settle_rc" in
    0) log_info "ipcc interrupt set settled after ${IPCC_SETTLE_WAITED_S}s, $IPCC_SETTLE_CHANGES polls saw it change (remoteproc: $(remoteproc_state_summary))" ;;
    1)
        if ipcc_snapshot_set_changes "$base.prev" "$base" >"$RESULT_DIR/settle_changes.log"; [ "$?" -eq 2 ]; then
            ipcc_irq_change_describe "$RESULT_DIR/settle_changes.log" "$base.prev" "$base" >"$RESULT_DIR/settle_changes.txt"
            log_file_with_label SETTLE-CHANGE "$RESULT_DIR/settle_changes.txt" 40
            test_result_finish FAIL "$TESTNAME FAIL: ipcc interrupts were still being removed after the ${SETTLE_TIMEOUT}s settle wait, first: $(grep '^removed' "$RESULT_DIR/settle_changes.txt" | head -n 1) (remoteproc: $(remoteproc_state_summary))"
        fi
        log_warn "ipcc interrupt set did not settle within ${SETTLE_TIMEOUT}s ($IPCC_SETTLE_CHANGES polls changed, remoteproc transitional: ${IPCC_SETTLE_RPROC:-none}), the latest snapshot is the reference and interrupts added later are adopted"
        ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: cannot read $PROC_INTERRUPTS or write $base" ;;
esac
rp_ref="$RESULT_DIR/remoteproc_ref.log"
rp_now="$RESULT_DIR/remoteproc_now.log"
: >"$rp_ref"
list_remoteproc_instances "$rp_ref" || true
if [ ! -s "$base" ]; then
    test_result_finish FAIL "$TESTNAME FAIL: no ipcc child interrupt registered although $IPCC_BOUND_DEVICES bound to qcom-ipcc"
fi
glink_irqs=$(ipcc_snapshot_count "$base" "$IPCC_GLINK_IRQ_NAME")
log_info "ipcc child interrupts: $(wc -l <"$base" | tr -d ' '), named $IPCC_GLINK_IRQ_NAME: $glink_irqs"
if [ "$glink_irqs" -eq 0 ]; then
    if [ -n "$IPCC_UNBOUND_NODES" ]; then
        test_result_finish FAIL "$TESTNAME FAIL: no $IPCC_GLINK_IRQ_NAME interrupt on the ipcc irqchip and IPCC controller(s) $IPCC_UNBOUND_NODES are not bound to qcom-ipcc, the GLINK edges may belong to an unbound controller"
    fi
    test_result_finish_unavailable "$REQUIRED" "$TESTNAME: no $IPCC_GLINK_IRQ_NAME interrupt on the ipcc irqchip, no GLINK edge to drive IPCC traffic through (required=$REQUIRED)"
fi
endpoints="$RESULT_DIR/qrtr_endpoints.log"
ipcc_qrtr_endpoints "$endpoints"
rc=$?
while IFS='|' read -r ep_dev ep_path ep_drv; do
    log_info "QRTR endpoint: $ep_dev driver=$ep_drv owner=$(device_remoteproc_owner "$ep_path" || echo unknown) ($ep_path)"
done <"$endpoints"
case "$rc" in
    0) ;;
    1) test_result_finish_unavailable "$REQUIRED" "$TESTNAME: no rpmsg IPCRTR channel under /sys/bus/rpmsg/devices, no remote opened QRTR to drive IPCC traffic (start the remoteprocs) (required=$REQUIRED)" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: a remote opened the GLINK IPCRTR channel but it is not bound to qcom_smd_qrtr (load qrtr-smd): $(awk -F '|' '$3 != "qcom_smd_qrtr" { printf "%s%s driver=%s", sep, $2, $3; sep = ", " }' "$endpoints")" ;;
esac

gen_dir="$RESULT_DIR/generator"
# The uptime of every completed lookup of all clients: the stall evidence of a
# failed client is read after the GLINK intent wait that follows the last one.
progress="$RESULT_DIR/generator.progress"
ipcc_qrtr_drive 1 "$gen_dir/probe" "$LOOKUP_TIMEOUT"
rc=$?
case "$rc" in
    0) ;;
    2) test_result_finish_unavailable "$REQUIRED" "$TESTNAME: no QRTR lookup provider (need qrtr-lookup in PATH, or python3 with $TOOLS/qrtr_lookup.py) or no QRTR kernel support (required=$REQUIRED)" ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: QRTR lookup through ${QRTR_LOOKUP_PROVIDER:-none} failed rc=$rc within ${LOOKUP_TIMEOUT}s although an IPCRTR endpoint is bound, $(ipcc_glink_stall_evidence "$endpoints" "$LOG_MARK" "$progress" "$gen_dir/probe/lookup.log")" ;;
esac
log_info "Generator per iteration: $CLIENTS concurrent clients x $BURST QRTR lookups through ${QRTR_LOOKUP_PROVIDER:-unknown} (${QRTR_LOOKUP_COMMAND:-}), each client close sends DEL_CLIENT to the remote QRTR nodes over GLINK; nodes listed: $(ipcc_qrtr_lookup_nodes "$gen_dir/probe/lookup.log")"
log_info "Limits: unreclaimable slab growth <= $MAX_SLAB_GROWTH_KB kB, sockets in use growth <= $MAX_SOCKET_GROWTH (median of 3); allocated file handles and Slab info only; base build"

# shellcheck disable=SC2046 # device name list
log_re="$(ipcc_kernel_log_regex $(cut -d'|' -f2 "$bindings") $(ipcc_qrtr_edges "$endpoints"))|$IPCC_GENERATOR_LOG_REGEX"
summary_ref="$RESULT_DIR/ipcc_summary_ref.log"
summary_end="$RESULT_DIR/ipcc_summary_end.log"
# shellcheck disable=SC2086 # device name list
ipcc_summary_counts $IPCC_BOUND_DEVICES >"$summary_ref"
log_info "summary interrupt counts at the reference: $(tr '|\n' '= ' <"$summary_ref" | sed 's/ $//')"
log_info "kernel log scope: $log_re"
scan_dmesg_errors "$RESULT_DIR/kernel_before" "$log_re" || true
: >"$progress"

table="$RESULT_DIR/iterations.tsv"
printf 'iter\tipcc_irqs\ttotal\tglink_delta\tlookups\tsunreclaim_kb\tfile_handles\tsockets_used\n' >"$table"
WARMUP=$((ITERATIONS / 5))
[ "$WARMUP" -ge 1 ] || WARMUP=1
[ "$WARMUP" -le 5 ] || WARMUP=5
wait_limit=$((BURST * (LOOKUP_TIMEOUT + 5) + 5))
lookups=$((CLIENTS * BURST))
res0=""
sk0=""
i=1
failed=0
adopted=0
glink_sum=0
active="$RESULT_DIR/glink_active.log"
changes="$RESULT_DIR/set_changes.log"
deltas="$RESULT_DIR/glink_deltas.log"
stopped="$RESULT_DIR/glink_stopped.log"
: >"$active"
# The glink-smem interrupts of the edges with a bound IPCRTR channel are the
# ones the generator drives: their IPCC client and signal come from the
# glink-edge DT node. Without that map an interrupt is judged after it
# counted in 2 consecutive iterations.
edge_map="$RESULT_DIR/qrtr_edge_hwirqs.log"
judged="$RESULT_DIR/glink_judged.log"
endpoints_now="$RESULT_DIR/qrtr_endpoints_now.log"
ipcc_qrtr_edge_hwirqs "$endpoints" "$nodes" >"$edge_map" || true
cut -d'|' -f1 "$edge_map" >"$judged"
if [ -s "$judged" ]; then
    log_info "$IPCC_GLINK_IRQ_NAME interrupts driven by the generator (IPCRTR edges, from the glink-edge DT interrupts): $(tr '|\n' '= ' <"$edge_map" | sed 's/ $//')"
else
    log_info "the glink-edge DT interrupts of the IPCRTR edges cannot be read, a $IPCC_GLINK_IRQ_NAME interrupt is judged after counting in 2 consecutive iterations"
fi
while [ "$i" -le "$ITERATIONS" ]; do
    GEN_PIDS=""
    k=1
    while [ "$k" -le "$CLIENTS" ]; do
        ipcc_qrtr_drive "$BURST" "$gen_dir/client$k" "$LOOKUP_TIMEOUT" "$progress" &
        GEN_PIDS="$GEN_PIDS $!"
        k=$((k + 1))
    done
    # shellcheck disable=SC2086 # pid list
    wait_pids_bounded "$wait_limit" "$RESULT_DIR/generator.status" $GEN_PIDS || true
    GEN_PIDS=""
    gen_bad=$(awk '$2 != 0 { printf "%s%s", sep, $2; sep = "," }' "$RESULT_DIR/generator.status")
    if [ -n "$gen_bad" ]; then
        # Clients are listed in start order, the first failed one names the log.
        bad_k=$(awk '$2 != 0 { print NR; exit }' "$RESULT_DIR/generator.status")
        test_result_record FAIL "iteration $i: QRTR generator client exit status $gen_bad (124 = stopped after ${wait_limit}s, a client close blocks up to 10 s per edge when the remote does not answer GLINK intent requests), $(ipcc_glink_stall_evidence "$endpoints" "$LOG_MARK" "$progress" "$gen_dir/client$bad_k/lookup.log")"
        failed=1
        break
    fi
    # Let the remote return its RX intents before sampling.
    sleep "$INTERVAL"
    ipcc_irq_snapshot "$PROC_INTERRUPTS" "$cur" || { test_result_record FAIL "iteration $i: cannot read $PROC_INTERRUPTS"; failed=1; break; }
    # A remoteproc that finishes booting registers its interrupts after the
    # reference. They are logged once and adopted, a removed one FAILs.
    ipcc_snapshot_set_changes "$base" "$cur" >"$changes"
    crc=$?
    if [ "$crc" -ne 0 ]; then
        ipcc_irq_change_describe "$changes" "$base" "$cur" >"$changes.txt"
        : >"$rp_now"
        list_remoteproc_instances "$rp_now" || true
        rp_changes=$(remoteproc_state_changes "$rp_ref" "$rp_now")
    fi
    if [ "$crc" -eq 2 ]; then
        log_file_with_label SET-CHANGE "$changes.txt" 40
        test_result_record FAIL "iteration $i: ipcc interrupt removed after the reference: $(grep '^removed' "$changes.txt" | head -n 1) (remoteproc changes since the reference: $rp_changes, now: $(remoteproc_state_summary))"
        failed=1
        break
    elif [ "$crc" -eq 1 ]; then
        while IFS= read -r line; do
            log_info "iteration $i: new ipcc interrupt ${line#added }, registered after the reference (remoteproc changes since the reference: $rp_changes), adopted into the reference"
            printf '%s\t%s\t%s\n' "$i" "$line" "$rp_changes" >>"$RESULT_DIR/adopted.tsv"
            adopted=$((adopted + 1))
        done <"$changes.txt"
    fi
    reg=$(ipcc_snapshot_regressions "$base" "$cur")
    if [ -n "$reg" ]; then
        test_result_record FAIL "iteration $i: counters decreased for irq $reg"
        failed=1
        break
    fi
    if ! lost=$(ipcc_bindings_lost "$bindings"); then
        test_result_record FAIL "iteration $i: IPCC controller(s) $lost lost the qcom-ipcc binding"
        failed=1
        break
    fi
    gd=$(ipcc_snapshot_delta "$base" "$cur" "$IPCC_GLINK_IRQ_NAME")
    snap=$(system_resource_snapshot)
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$(wc -l <"$cur" | tr -d ' ')" "$(ipcc_total_count "$cur")" "$gd" "$lookups" \
        "$(system_resource_field "$snap" sunreclaim_kb)" "$(system_resource_field "$snap" file_handles)" \
        "$(sockets_in_use_median 1 || echo -1)" >>"$table"
    if [ "$gd" -le 0 ]; then
        test_result_record FAIL "iteration $i: $lookups QRTR lookups completed but no $IPCC_GLINK_IRQ_NAME IPCC interrupt arrived, the remote did not return GLINK RX_DONE or intents (ipcc total $(ipcc_total_count "$base") -> $(ipcc_total_count "$cur"), $(ipcc_glink_stall_evidence "$endpoints" "$LOG_MARK"))"
        failed=1
        break
    fi
    # Every lookup sends DEL_CLIENT to every remote QRTR node, so the
    # glink-smem interrupt of an IPCRTR edge that counted under load must keep
    # counting. A remoteproc that boots later adds its edge to the map once
    # its IPCRTR channel is bound.
    if [ -s "$judged" ] && [ "$(wc -l <"$judged" | tr -d ' ')" -lt "$(ipcc_snapshot_count "$cur" "$IPCC_GLINK_IRQ_NAME")" ]; then
        ipcc_qrtr_endpoints "$endpoints_now" >/dev/null 2>&1 || true
        if ipcc_qrtr_edge_hwirqs "$endpoints_now" "$nodes" >"$edge_map.new" && [ "$(cat "$edge_map.new")" != "$(cat "$edge_map")" ]; then
            mv -f "$edge_map.new" "$edge_map"
            cut -d'|' -f1 "$edge_map" >"$judged"
            log_info "iteration $i: IPCRTR edges now $(tr '|\n' '= ' <"$edge_map" | sed 's/ $//')"
        fi
        rm -f "$edge_map.new"
    fi
    ipcc_snapshot_irq_deltas "$base" "$cur" "$IPCC_GLINK_IRQ_NAME" >"$deltas"
    ipcc_irq_activity_update "$active" "$deltas" "$i" "$judged" >"$stopped"
    case "$?" in
        0) ;;
        1)
            test_result_record FAIL "iteration $i: $lookups QRTR lookups completed but $IPCC_GLINK_IRQ_NAME interrupt(s) that counted under load stopped: $(tr '\n' ' ' <"$stopped")(deltas irq|hwirq|delta: $(cut -d'|' -f1-3 "$deltas" | tr '\n' ' ')${IPCC_GLINK_IRQ_NAME}_delta=$gd, $(ipcc_glink_stall_evidence "$endpoints" "$LOG_MARK"))"
            failed=1
            break
            ;;
        *) test_result_record FAIL "iteration $i: cannot write $active"; failed=1; break ;;
    esac
    glink_sum=$((glink_sum + gd))
    log_info "iteration $i/$ITERATIONS ok: lookups=$lookups ${IPCC_GLINK_IRQ_NAME}_delta=$gd counting=$(ipcc_irq_active_count "$active")/$(ipcc_snapshot_count "$cur" "$IPCC_GLINK_IRQ_NAME") total=$(ipcc_total_count "$cur")"
    cp "$cur" "$base"
    # The resource baseline is taken after a warm-up, with the generator
    # stopped, so start-up allocations are not counted as a leak.
    if [ "$i" -eq "$WARMUP" ]; then
        res0=$snap
        sk0=$(sockets_in_use_median 3 1 || echo -1)
        log_info "resource baseline after warm-up iteration $i: $res0 sockets_used_median=$sk0"
    fi
    i=$((i + 1))
done
# The controller(s) whose summary interrupt rose delivered the counted
# interrupts.
# shellcheck disable=SC2086 # device name list
ipcc_summary_counts $IPCC_BOUND_DEVICES >"$summary_end"
active_ctl=$(ipcc_summary_active "$summary_ref" "$summary_end")
active_rc=$?
log_info "summary interrupt counts at the end: $(tr '|\n' '= ' <"$summary_end" | sed 's/ $//')"
log_info "$IPCC_GLINK_IRQ_NAME interrupts judged as counting under load: $(ipcc_irq_active_count "$active") of $(ipcc_snapshot_count "$base" "$IPCC_GLINK_IRQ_NAME"), IPCRTR edges: $(wc -l <"$endpoints" | tr -d ' '), interrupts adopted after the reference: $adopted"
if [ "$failed" -eq 0 ]; then
    case "$active_rc" in
        0)
            log_info "active IPCC controller(s): $active_ctl"
            test_result_record PASS "$ITERATIONS iterations of $CLIENTS x $BURST QRTR lookups: every iteration raised $IPCC_GLINK_IRQ_NAME IPCC interrupts ($glink_sum in total) delivered by $active_ctl, all bound IPCC controllers ($IPCC_BOUND_DEVICES) stayed bound, no interrupt removed or stopped, counters monotonic, $adopted interrupt(s) adopted after the reference"
            ;;
        1)
            test_result_record FAIL "$IPCC_GLINK_IRQ_NAME IPCC interrupts rose by $glink_sum but no bound IPCC controller's summary interrupt did, although qcom_ipcc_irq_fn() delivers every child interrupt (summary counts $(tr '|\n' '= ' <"$summary_ref" | sed 's/ $//') -> $(tr '|\n' '= ' <"$summary_end" | sed 's/ $//'))"
            ;;
        *)
            log_warn "the summary interrupt of a bound IPCC controller is not in $PROC_INTERRUPTS under its device name, the controller carrying the interrupts cannot be named"
            test_result_record PASS "$ITERATIONS iterations of $CLIENTS x $BURST QRTR lookups: every iteration raised $IPCC_GLINK_IRQ_NAME IPCC interrupts ($glink_sum in total), all bound IPCC controllers ($IPCC_BOUND_DEVICES) stayed bound, no interrupt removed or stopped, counters monotonic, $adopted interrupt(s) adopted after the reference"
            ;;
    esac
fi

log_info "iteration table:"
cat "$table" 2>/dev/null

# Leak check on unreclaimable slab and live sockets after the generator
# stopped and its scratch files were removed. Lookup output is kept as
# evidence when an iteration failed.
[ "$failed" -ne 0 ] || rm -rf "$gen_dir"
sleep 1
res1=$(system_resource_snapshot)
sk1=$(sockets_in_use_median 3 1 || echo -1)
log_info "resources at end: $res1 sockets_used_median=$sk1"
cycles=$(((ITERATIONS - WARMUP) * lookups))
if [ "$failed" -ne 0 ] || [ -z "$res0" ]; then
    log_info "resource growth not assessed, the run stopped before completing the warm-up and the loop"
elif [ "$cycles" -le 0 ]; then
    test_result_record SKIP "resource growth not assessed, no iteration after the warm-up of $WARMUP (use --iterations 2 or more)"
else
    su0=$(system_resource_field "$res0" sunreclaim_kb)
    su1=$(system_resource_field "$res1" sunreclaim_kb)
    fh0=$(system_resource_field "$res0" file_handles)
    fh1=$(system_resource_field "$res1" file_handles)
    # Allocated file handles are system wide and every lookup process frees its
    # files at exit, so they are logged only. A socket kept after close stays in
    # "sockets: used".
    log_info "info only: allocated file handles $fh0 -> $fh1 (system wide), Slab $(system_resource_field "$res0" slab_kb) -> $(system_resource_field "$res1" slab_kb) kB, MemAvailable $(system_resource_field "$res0" mem_available_kb) -> $(system_resource_field "$res1" mem_available_kb) kB"
    if ! is_unsigned_number "$su0" || ! is_unsigned_number "$su1"; then
        test_result_record FAIL "SUnreclaim unreadable in /proc/meminfo ($su0 -> $su1)"
    elif [ $((su1 - su0)) -gt "$MAX_SLAB_GROWTH_KB" ]; then
        test_result_record FAIL "unreclaimable slab grew $((su1 - su0)) kB over $cycles QRTR client cycles ($su0 -> $su1 kB, limit +$MAX_SLAB_GROWTH_KB kB)"
    else
        test_result_record PASS "unreclaimable slab change $((su1 - su0)) kB within +$MAX_SLAB_GROWTH_KB kB over $cycles QRTR client cycles ($su0 -> $su1 kB)"
    fi
    if ! is_unsigned_number "$sk0" || ! is_unsigned_number "$sk1"; then
        test_result_record FAIL "sockets in use unreadable in /proc/net/sockstat ($sk0 -> $sk1)"
    elif [ $((sk1 - sk0)) -gt "$MAX_SOCKET_GROWTH" ]; then
        test_result_record FAIL "sockets in use grew $((sk1 - sk0)) over $cycles QRTR client cycles (median $sk0 -> $sk1, limit +$MAX_SOCKET_GROWTH), closed QRTR sockets were not freed"
    else
        test_result_record PASS "sockets in use change $((sk1 - sk0)) within +$MAX_SOCKET_GROWTH over $cycles QRTR client cycles (median $sk0 -> $sk1)"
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
