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

TESTNAME="IPCC_Controller_Validation"
cd "$SCRIPT_DIR" || exit 1
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
RESULT_DIR="$SCRIPT_DIR/results"
PROC_INTERRUPTS=/proc/interrupts
SYS_IRQ=/sys/kernel/irq
REQUIRED=0

usage() {
    cat <<USAGE
Usage: $0 [--required 0|1] [--help]
  --required 1  FAIL instead of SKIP when no IPCC node exists
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --required) [ $# -ge 2 ] || { usage >&2; exit 2; }; REQUIRED="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done
case "$REQUIRED" in 0|1) ;; *) echo "--required must be 0 or 1" >&2; exit 2 ;; esac

rm -rf "$RESULT_DIR"
mkdir -p "$RESULT_DIR" || exit 1
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted"' HUP INT TERM
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

log_info "Starting $TESTNAME"

nodes="$RESULT_DIR/ipcc_nodes.log"
ipcc_dt_nodes >"$nodes" 2>/dev/null || true
if [ ! -s "$nodes" ]; then
    test_result_finish_unavailable "$REQUIRED" "$TESTNAME: no enabled qcom IPCC node in the device tree (required=$REQUIRED)"
fi
test_result_record PASS "DT: $(wc -l <"$nodes" | tr -d ' ') IPCC node(s) present"

# Driver binding per controller instance. Every enabled IPCC node must be
# bound, including a controller whose clients are idle: this suite owns the
# probe and binding contract, the traffic suites only log an unbound one.
bindings="$RESULT_DIR/ipcc_bindings.log"
ipcc_bound_devices "$nodes" "$bindings"
[ "$?" -ne 3 ] || test_result_finish FAIL "$TESTNAME FAIL: cannot read $nodes or write $bindings"
while IFS='|' read -r node dev_name dev drv; do
    if [ -z "$dev" ]; then
        test_result_record FAIL "$node has no platform device"
    elif [ "$drv" = "qcom-ipcc" ]; then
        test_result_record PASS "$dev_name bound to qcom-ipcc"
    else
        test_result_record FAIL "$dev_name driver is '$drv', expected qcom-ipcc"
    fi
done <"$bindings"

# Child interrupts.
snap="$RESULT_DIR/ipcc_irqs.log"
if ! ipcc_irq_snapshot "$PROC_INTERRUPTS" "$snap"; then
    test_result_finish FAIL "$TESTNAME FAIL: cannot read $PROC_INTERRUPTS"
fi
nirq=$(wc -l <"$snap" | tr -d ' ')
if [ "$nirq" -eq 0 ]; then
    test_result_record FAIL "no interrupt with chip ipcc in $PROC_INTERRUPTS although the controller is bound"
else
    test_result_record PASS "$nirq ipcc child interrupts registered"
fi

dups=$(cut -d'|' -f2 "$snap" | sort | uniq -d | tr '\n' ' ')
if [ -n "$dups" ]; then
    test_result_record FAIL "duplicate ipcc hwirq mapped more than once: $dups"
else
    test_result_record PASS "ipcc hwirq values unique"
fi

# Independent cross-check through /sys/kernel/irq and hwirq decoding.
bad=0
while IFS='|' read -r irq hw total name; do
    [ -n "$irq" ] || continue
    client=$((hw / 65536))
    signal=$((hw % 65536))
    log_info "irq=$irq hwirq=$hw client=$client signal=$signal count=$total name=$name"
    if [ "$hw" -ge 4294967295 ]; then
        test_result_record FAIL "irq $irq hwirq $hw is the no-pending marker"
        bad=1
    fi
    if [ -r "$SYS_IRQ/$irq/hwirq" ]; then
        sh_hw=$(cat "$SYS_IRQ/$irq/hwirq" 2>/dev/null)
        sh_chip=$(cat "$SYS_IRQ/$irq/chip_name" 2>/dev/null)
        if [ "$sh_hw" != "$hw" ] || [ "$sh_chip" != "ipcc" ]; then
            test_result_record FAIL "irq $irq sysfs says chip=$sh_chip hwirq=$sh_hw, /proc says ipcc $hw"
            bad=1
        fi
    fi
    # Kernels before 6.12 keep a freed interrupt with a non-zero count and no
    # action in /proc/interrupts, for example the glink-smem of a stopped
    # remoteproc. Newer kernels drop it.
    [ -n "$name" ] || log_info "irq $irq hwirq $hw has no action: freed and kept in $PROC_INTERRUPTS by kernels before 6.12"
done <"$snap"
[ "$bad" -eq 0 ] && test_result_record PASS "ipcc interrupts consistent between /proc/interrupts and $SYS_IRQ"

# Summary interrupt and delivery. Child interrupts of all controllers are listed
# together and cannot be attributed to one controller, and controllers whose
# clients are idle legitimately report 0. Per controller counts are logged and
# the delivery assertion is made on the sum over all bound controllers.
child_total=$(ipcc_total_count "$snap")
sum_total=0
# shellcheck disable=SC2086 # device name list
ipcc_summary_counts $IPCC_BOUND_DEVICES >"$RESULT_DIR/ipcc_summary.log"
while IFS='|' read -r d sc; do
    if [ -z "$sc" ]; then
        test_result_record FAIL "summary interrupt of $d not found in $PROC_INTERRUPTS"
    else
        log_info "summary irq of $d count=$sc"
        sum_total=$((sum_total + sc))
    fi
done <"$RESULT_DIR/ipcc_summary.log"
if [ -n "$IPCC_BOUND_DEVICES" ]; then
    if [ "$child_total" -gt 0 ] && [ "$sum_total" -eq 0 ]; then
        test_result_record FAIL "ipcc delivered $child_total child interrupts but all summary irq counts are 0"
    else
        test_result_record PASS "summary irq total=$sum_total across controllers, child total=$child_total"
    fi
fi

rp_list="$RESULT_DIR/remoteproc.log"
: >"$rp_list"
list_remoteproc_instances "$rp_list" || true
running=$(remoteproc_running_count "$rp_list")
if [ "$running" -gt 0 ] && [ "$child_total" -eq 0 ]; then
    test_result_record FAIL "$running remoteproc running but no ipcc child interrupt ever fired"
elif [ "$running" -eq 0 ]; then
    test_result_record SKIP "no running remoteproc, ipcc delivery not provable"
else
    test_result_record PASS "ipcc delivered $child_total interrupts with $running remoteproc running"
fi

# Counters are monotonic and no interrupt is removed across a window. A
# remoteproc that finishes booting in the window registers its glink-smem
# interrupt, which is logged and not judged.
snap2="$RESULT_DIR/ipcc_irqs_after.log"
sleep 2
ipcc_irq_snapshot "$PROC_INTERRUPTS" "$snap2" || true
changes="$RESULT_DIR/ipcc_set_changes.log"
ipcc_snapshot_set_changes "$snap" "$snap2" >"$changes"
crc=$?
ipcc_irq_change_describe "$changes" "$snap" "$snap2" >"$changes.txt"
log_file_with_label SET-CHANGE "$changes.txt" 40
added=$(grep -c '^added' "$changes" || true)
regress=$(ipcc_snapshot_regressions "$snap" "$snap2")
if [ -n "$regress" ]; then
    test_result_record FAIL "ipcc interrupt counters went backwards: $regress"
elif [ "$crc" -eq 2 ]; then
    test_result_record FAIL "ipcc interrupt removed during a 2 s idle window: $(grep '^removed' "$changes.txt" | head -n 1) (remoteproc: $(remoteproc_state_summary))"
elif [ "$crc" -eq 1 ]; then
    rp2="$RESULT_DIR/remoteproc_after.log"
    : >"$rp2"
    list_remoteproc_instances "$rp2" || true
    test_result_record PASS "ipcc counters monotonic, no interrupt removed, $added registered during the window (remoteproc changes: $(remoteproc_state_changes "$rp_list" "$rp2"))"
else
    test_result_record PASS "ipcc counters monotonic, interrupt set stable"
fi

# Kernel log, scoped to every IPCC device, bound or not.
# shellcheck disable=SC2046 # device name list
log_re=$(ipcc_kernel_log_regex $(cut -d'|' -f2 "$bindings"))
log_info "kernel log scope: $log_re"
scan_dmesg_errors "$RESULT_DIR/kernel" "$log_re" || true
if [ "${DMESG_ACCESS_STATUS:-unavailable}" != available ]; then
    test_result_record SKIP "kernel log unavailable status=${DMESG_ACCESS_STATUS:-unknown} artifact=$RESULT_DIR/kernel/dmesg_access.log"
elif [ -s "$DMESG_ERRORS" ]; then
    test_result_record FAIL "kernel log has IPCC controller errors, see $DMESG_ERRORS"
else
    test_result_record PASS "no IPCC controller errors in kernel log"
fi

test_result_finish
