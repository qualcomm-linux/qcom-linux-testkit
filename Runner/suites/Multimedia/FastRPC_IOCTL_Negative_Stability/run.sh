#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# FastRPC repeated negative ioctl rounds (image overlay build).
SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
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
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc_negative.sh"

TESTNAME="FastRPC_IOCTL_Negative_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
FG_PID=""
on_interrupt() {
    if [ -n "$FG_PID" ]; then
        kill "$FG_PID" 2>/dev/null
    fi
    test_result_finish FAIL "$TESTNAME interrupted"
}
trap on_interrupt HUP INT TERM

# Run the python client in the background so the trap can stop it.
run_client() {
    python3 "$CLIENT" "$@" &
    FG_PID=$!
    wait "$FG_PID"
    client_rc=$?
    FG_PID=""
    return "$client_rc"
}

PROBE_TIMEOUT=10
ITERATIONS=20
NODE_FILTER=""
MAX_MEM_DROP_KB=""
MEM_GUARD_PCT=10
MEM_GUARD_KB=""
CLIENT="${FASTRPC_IOCTL_CLIENT:-$TOOLS/fastrpc_ioctl_client.py}"

usage() {
    cat <<EOT
Usage: $0 [--node DEV] [--iterations N] [--probe-timeout SEC] [--max-mem-drop-kb KB] [--mem-guard-pct P] [--mem-guard-kb KB]
  --max-mem-drop-kb  optional goal for MemAvailable loss over the run (default: report only)
  --mem-guard-pct    stop the run and FAIL when MemAvailable fell by more than P percent of the baseline (default 10), so a leak cannot exhaust RAM and reset the board. It is a safety cap, not a leak goal, and trips only when MemAvailable is below the baseline by more than the cap and strictly fell across 3 consecutive iterations (i-2, i-1, i)
  --mem-guard-kb     optional absolute cap in kB; the lower of the percentage and this cap applies
EOT
}
while [ $# -gt 0 ]; do
    case "$1" in
        --node) NODE_FILTER="${2:-}"; shift 2 || break ;;
        --iterations) ITERATIONS="${2:-}"; shift 2 || break ;;
        --probe-timeout) PROBE_TIMEOUT="${2:-}"; shift 2 || break ;;
        --max-mem-drop-kb) MAX_MEM_DROP_KB="${2:-}"; shift 2 || break ;;
        --mem-guard-pct) MEM_GUARD_PCT="${2:-}"; shift 2 || break ;;
        --mem-guard-kb) MEM_GUARD_KB="${2:-}"; shift 2 || break ;;
        *) usage; test_result_finish FAIL "$TESTNAME unknown or incomplete option: $1" ;;
    esac
done
case "$ITERATIONS$PROBE_TIMEOUT${MAX_MEM_DROP_KB:-0}${MEM_GUARD_KB:-0}$MEM_GUARD_PCT" in
    ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME numeric options required: $ITERATIONS/$PROBE_TIMEOUT/$MAX_MEM_DROP_KB" ;;
esac
if [ "$ITERATIONS" -lt 1 ] || [ "$PROBE_TIMEOUT" -lt 1 ]; then
    test_result_finish FAIL "$TESTNAME --iterations and --probe-timeout must be >= 1"
fi
if [ "$(id -u)" -ne 0 ]; then
    test_result_finish SKIP "$TESTNAME requires root to open FastRPC endpoints"
fi
if ! command -v python3 >/dev/null 2>&1; then
    test_result_finish SKIP "$TESTNAME python3 is absent, the ioctl client needs it"
fi
[ -r "$CLIENT" ] || test_result_finish FAIL "$TESTNAME ioctl client missing: $CLIENT"
RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
ACCESSIBLE=$(fpn_select_nodes "$NODE_FILTER")
if [ -z "$ACCESSIBLE" ]; then
    test_result_finish SKIP "$TESTNAME no accessible FastRPC endpoint (checked: ${NODE_FILTER:-/dev/fastrpc-*})"
fi
DMESG_OK=1
dmesg >/dev/null 2>&1 || DMESG_OK=0
# The board clock steps from 1970/build date to real time during boot; settle it once
# before the first timed request (the client also times with a monotonic clock).
ensure_reasonable_clock || log_warn "System clock still invalid, timing uses the monotonic clock"
wait_for_time_sync || log_info "Clock sync not confirmed, timing uses the monotonic clock"

meminfo_kb() { awk -v k="$1:" '$1 == k { print $2 }' /proc/meminfo; }

for node in $ACCESSIBLE; do
    tag=$(printf '%s' "${node##*/}" | tr -c 'A-Za-z0-9_' '_')
    ndir="$RESULT_DIR/$tag"
    mkdir -p "$ndir"
    dom=$(fpn_node_domain_id "$node")
    state_before=$(fpn_rproc_state "$dom")
    KLMARK=""
    if [ "$DMESG_OK" -eq 1 ]; then
        KLMARK=$(kernel_log_mark) || DMESG_OK=0
    fi
    mem0=$(meminfo_kb MemAvailable)
    slab0=$(meminfo_kb Slab)
    log_info "[$tag] iterations=$ITERATIONS domain=${dom:-unknown} MemAvailable=${mem0}kB Slab=${slab0}kB"
    first_bad=""
    leak_stop=""
    mprev1=""
    mprev2=""
    i=1
    while [ "$i" -le "$ITERATIONS" ]; do
        mem_a=$(meminfo_kb MemAvailable)
        run_client probe "$node" --timeout "$PROBE_TIMEOUT" >"$ndir/probe_$i.log" 2>&1
        prc=$?
        mem_b=$(meminfo_kb MemAvailable)
        run_client control "$node" --timeout "$PROBE_TIMEOUT" >"$ndir/control_$i.log" 2>&1
        crc=$?
        mem_c=$(meminfo_kb MemAvailable)
        log_info "[$tag] iter=$i MemAvailable before=${mem_a}kB after_probes=${mem_b}kB after_control=${mem_c}kB (probe phase delta $((mem_a - mem_b))kB, control phase delta $((mem_b - mem_c))kB)"
        left=0
        for cmdl in /proc/[0-9]*/cmdline; do
            if tr '\0' ' ' <"$cmdl" 2>/dev/null | grep -q 'fastrpc_ioctl_clien[t]'; then
                left=$((left + 1))
            fi
        done
        log_info "[$tag] iter=$i probe_rc=$prc control_rc=$crc leftover_clients=$left MemAvailable=$(meminfo_kb MemAvailable)kB"
        if [ "$prc" -ne 0 ] || [ "$crc" -ne 0 ] || [ "$left" -ne 0 ]; then
            first_bad="$i"
            grep '^PROBE node=.* verdict=FAIL' "$ndir/probe_$i.log" | head -5
            cat "$ndir/control_$i.log"
            break
        fi
        memnow=$(meminfo_kb MemAvailable)
        if [ -n "$mem0" ] && [ -n "$memnow" ]; then
            capkb=""
            if [ "$MEM_GUARD_PCT" -gt 0 ]; then
                capkb=$((mem0 * MEM_GUARD_PCT / 100))
            fi
            if [ -n "$MEM_GUARD_KB" ] && [ "$MEM_GUARD_KB" -gt 0 ] && { [ -z "$capkb" ] || [ "$MEM_GUARD_KB" -lt "$capkb" ]; }; then
                capkb="$MEM_GUARD_KB"
            fi
            # trip only when below baseline by more than the cap and strictly falling across 3 consecutive iteration samples (i-2, i-1, i); the initial sample is not part of the chain
            if [ -n "$capkb" ] && [ "$((mem0 - memnow))" -gt "$capkb" ] && \
               [ -n "$mprev2" ] && [ "$memnow" -lt "$mprev1" ] && [ "$mprev1" -lt "$mprev2" ]; then
                leak_stop="$i"
                slabnow=$(meminfo_kb Slab)
                log_info "[$tag] memory guard: MemAvailable ${mem0} -> ${memnow} kB (cap ${capkb} kB, strictly falling over 3 consecutive iterations (i-2, i-1, i): $mprev2 $mprev1 $memnow), Slab ${slab0} -> ${slabnow} kB after iter=$i, stopping before RAM is exhausted"
                break
            fi
            mprev2="$mprev1"
            mprev1="$memnow"
        fi
        i=$((i + 1))
    done
    if [ -n "$leak_stop" ]; then
        test_result_record FAIL "[$tag] MemAvailable fell by more than the safety cap (${MEM_GUARD_PCT}% of ${mem0}kB${MEM_GUARD_KB:+, or ${MEM_GUARD_KB}kB}) and kept falling over 3 consecutive samples, observed by iteration $leak_stop of invalid ioctls (Slab ${slab0} -> ${slabnow:-?} kB, see log); run stopped early to protect the board"
    elif [ -z "$first_bad" ]; then
        test_result_record PASS "[$tag] $ITERATIONS rounds of probes plus valid request all behaved, no leftover client"
    else
        test_result_record FAIL "[$tag] first failing iteration $first_bad: probe_rc=$prc control_rc=$crc leftover=$left, see $ndir/probe_$first_bad.log"
    fi
    mem1=$(meminfo_kb MemAvailable)
    slab1=$(meminfo_kb Slab)
    drop=$((mem0 - mem1))
    log_info "[$tag] MemAvailable ${mem0} -> ${mem1} kB (drop ${drop}), Slab ${slab0} -> ${slab1} kB"
    if [ -n "$MAX_MEM_DROP_KB" ] && [ "$drop" -gt "$MAX_MEM_DROP_KB" ]; then
        test_result_record FAIL "[$tag] MemAvailable dropped ${drop}kB, goal ${MAX_MEM_DROP_KB}kB"
    fi
    if [ "$DMESG_OK" -eq 1 ] && kernel_log_since "$KLMARK" "$ndir/dmesg_delta.log"; then
        fpn_fault_gate "$tag" "$ndir/dmesg_delta.log" "$ndir"
    else
        test_result_record SKIP "[$tag] kernel-log fault gate not evaluated: dmesg unreadable or kernel_log_since failed, no fault evidence"
    fi
    state_after=$(fpn_rproc_state "$dom")
    if [ "$state_before" = "running" ] && [ "$state_after" != "running" ]; then
        test_result_record FAIL "[$tag] remoteproc left running: after=${state_after:-unknown}"
    fi
done
test_result_finish
