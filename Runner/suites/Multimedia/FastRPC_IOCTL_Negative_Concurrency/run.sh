#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# FastRPC concurrent negative ioctl clients (image overlay build).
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

TESTNAME="FastRPC_IOCTL_Negative_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
BG_PIDS=""
MON_PID=""
on_interrupt() {
    for bp in $BG_PIDS $MON_PID; do
        kill "$bp" 2>/dev/null
    done
    test_result_finish FAIL "$TESTNAME interrupted"
}
trap on_interrupt HUP INT TERM

PROBE_TIMEOUT=30
CLIENTS=""
NODE_FILTER=""
CLIENT="${FASTRPC_IOCTL_CLIENT:-$TOOLS/fastrpc_ioctl_client.py}"

usage() {
    cat <<EOT
Usage: $0 [--node DEV] [--clients N] [--probe-timeout SEC]
  --clients  parallel probe clients per endpoint (default: min(nproc, 8))
EOT
}
while [ $# -gt 0 ]; do
    case "$1" in
        --node) NODE_FILTER="${2:-}"; shift 2 || break ;;
        --clients) CLIENTS="${2:-}"; shift 2 || break ;;
        --probe-timeout) PROBE_TIMEOUT="${2:-}"; shift 2 || break ;;
        *) usage; test_result_finish FAIL "$TESTNAME unknown or incomplete option: $1" ;;
    esac
done
if [ -z "$CLIENTS" ]; then
    CLIENTS=$(nproc 2>/dev/null || echo 2)
    [ "$CLIENTS" -le 8 ] 2>/dev/null || CLIENTS=8
fi
case "$CLIENTS$PROBE_TIMEOUT" in
    ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME invalid --clients/--probe-timeout: $CLIENTS/$PROBE_TIMEOUT" ;;
esac
if [ "$CLIENTS" -lt 2 ] || [ "$PROBE_TIMEOUT" -lt 1 ]; then
    test_result_finish FAIL "$TESTNAME --clients must be >= 2 and --probe-timeout >= 1"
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
    log_info "[$tag] starting $CLIENTS overlapping probe clients plus 2 valid-request clients, domain=${dom:-unknown}"
    pids=""
    i=1
    while [ "$i" -le "$CLIENTS" ]; do
        python3 "$CLIENT" probe "$node" --timeout "$PROBE_TIMEOUT" >"$ndir/probe_$i.log" 2>&1 &
        pids="$pids $!"
        i=$((i + 1))
    done
    python3 "$CLIENT" control "$node" --timeout "$PROBE_TIMEOUT" >"$ndir/control_a.log" 2>&1 &
    cpid_a=$!
    python3 "$CLIENT" control "$node" --timeout "$PROBE_TIMEOUT" >"$ndir/control_b.log" 2>&1 &
    cpid_b=$!
    BG_PIDS="$pids $cpid_a $cpid_b"
    # Console progress: a board reset loses the evidence files, so echo the probe
    # each client started last. The board may die inside one of them.
    fpn_progress_monitor "$tag" "$ndir" "$CLIENTS" &
    MON_PID=$!
    i=1
    bad=0
    for pid in $pids; do
        wait "$pid"
        rc=$?
        total=$(grep -c '^PROBE node=' "$ndir/probe_$i.log")
        failed=$(grep -c '^PROBE node=.* verdict=FAIL' "$ndir/probe_$i.log")
        log_info "[$tag] client=$i pid=$pid rc=$rc probes=$total failed=$failed"
        if [ "$rc" -ne 0 ] || [ "$total" -eq 0 ] || [ "$failed" -ne 0 ]; then
            grep '^PROBE node=.* verdict=FAIL' "$ndir/probe_$i.log" | head -5
            bad=$((bad + 1))
        fi
        i=$((i + 1))
    done
    cbad=0
    for pid in $cpid_a $cpid_b; do
        wait "$pid" || cbad=$((cbad + 1))
    done
    kill "$MON_PID" 2>/dev/null
    wait "$MON_PID" 2>/dev/null
    MON_PID=""
    cat "$ndir/control_a.log" "$ndir/control_b.log"
    if [ "$bad" -eq 0 ]; then
        test_result_record PASS "[$tag] $CLIENTS overlapping clients each rejected every invalid request, none hung"
    else
        test_result_record FAIL "[$tag] $bad of $CLIENTS overlapping clients saw a wrong probe verdict, hang or crash, see $ndir/probe_*.log"
    fi
    if [ "$cbad" -eq 0 ]; then
        test_result_record PASS "[$tag] valid GET_DSP_INFO clients overlapping the probes succeeded"
    else
        test_result_record FAIL "[$tag] $cbad of 2 valid GET_DSP_INFO clients failed while probes ran, see $ndir/control_*.log"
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
    if python3 "$CLIENT" control "$node" --timeout "$PROBE_TIMEOUT" >"$ndir/control_final.log" 2>&1; then
        test_result_record PASS "[$tag] endpoint still answers a valid request after the overlap"
    else
        cat "$ndir/control_final.log"
        test_result_record FAIL "[$tag] endpoint rejects a valid request after the overlap"
    fi
done
test_result_finish
