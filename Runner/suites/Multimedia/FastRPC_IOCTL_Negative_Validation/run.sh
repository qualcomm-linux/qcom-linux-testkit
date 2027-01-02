#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# FastRPC ioctl negative validation (image overlay build).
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
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc_negative.sh"

TESTNAME="FastRPC_IOCTL_Negative_Validation"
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
NODE_FILTER=""
BIN_DIR=""
CLIENT="${FASTRPC_IOCTL_CLIENT:-$TOOLS/fastrpc_ioctl_client.py}"

usage() {
    cat <<EOT
Usage: $0 [--node /dev/fastrpc-<dom>[-secure]] [--probe-timeout SEC] [--bin-dir DIR]
  --node           test only this endpoint (default: every accessible /dev/fastrpc-*)
  --probe-timeout  per-probe timeout in seconds (default: 10)
  --bin-dir        directory holding fastrpc_test for the positive control (default: PATH)
Env: FASTRPC_IOCTL_CLIENT overrides the python client path.
EOT
}

while [ $# -gt 0 ]; do
    case "$1" in
        --node) NODE_FILTER="${2:-}"; shift 2 || break ;;
        --probe-timeout) PROBE_TIMEOUT="${2:-}"; shift 2 || break ;;
        --bin-dir) BIN_DIR="${2:-}"; shift 2 || break ;;
        -h|--help) usage; test_result_finish SKIP "$TESTNAME help requested" ;;
        *) usage; test_result_finish FAIL "$TESTNAME unknown or incomplete option: $1" ;;
    esac
done
case "$PROBE_TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME invalid --probe-timeout: $PROBE_TIMEOUT" ;;
esac
if [ "$(id -u)" -ne 0 ]; then
    test_result_finish SKIP "$TESTNAME requires root to open FastRPC endpoints"
fi
if ! command -v python3 >/dev/null 2>&1; then
    test_result_finish SKIP "$TESTNAME python3 is absent, the ioctl client needs it"
fi
if [ ! -r "$CLIENT" ]; then
    test_result_finish FAIL "$TESTNAME ioctl client missing: $CLIENT"
fi
RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"

ACCESSIBLE=$(fpn_select_nodes "$NODE_FILTER")
NODES="${NODE_FILTER:-/dev/fastrpc-*}"
if [ -z "$ACCESSIBLE" ]; then
    test_result_finish SKIP "$TESTNAME no accessible FastRPC endpoint (checked: $NODES), needs an image with the FastRPC driver and DSP firmware"
fi
log_info "Endpoints under test: $(printf "%s" "$ACCESSIBLE" | tr "\n" " ") probe-timeout=${PROBE_TIMEOUT}s client=$CLIENT"

DMESG_OK=1
dmesg >/dev/null 2>&1 || DMESG_OK=0
# The board clock steps from 1970/build date to real time during boot; settle it once
# before the first timed request (the client also times with a monotonic clock).
ensure_reasonable_clock || log_warn "System clock still invalid, timing uses the monotonic clock"
wait_for_time_sync || log_info "Clock sync not confirmed, timing uses the monotonic clock"
[ "$DMESG_OK" -eq 1 ] || log_warn "dmesg is not readable, kernel-log gates are reported as unchecked"

for node in $ACCESSIBLE; do
    tag=$(printf '%s' "${node##*/}" | tr -c 'A-Za-z0-9_' '_')
    ndir="$RESULT_DIR/$tag"
    mkdir -p "$ndir"
    dom=$(fpn_node_domain_id "$node")
    state_before=$(fpn_rproc_state "$dom")
    log_info "[$tag] domain=${dom:-unknown} remoteproc_before=${state_before:-unknown}"
    if [ "$DMESG_OK" -eq 1 ]; then
        KLMARK=$(kernel_log_mark) || DMESG_OK=0
    fi

    run_client probe "$node" --timeout "$PROBE_TIMEOUT" >"$ndir/probes.log" 2>&1
    probe_rc=$?
    log_file_with_label "PROBES-$tag" "$ndir/probes.log"
    probes_total=$(grep -c '^PROBE node=' "$ndir/probes.log")
    probes_failed=$(grep -c '^PROBE node=.* verdict=FAIL' "$ndir/probes.log")
    if [ "$probes_total" -eq 0 ]; then
        test_result_record FAIL "[$tag] the ioctl client produced no probe result, rc=$probe_rc, see $ndir/probes.log"
    elif [ "$probe_rc" -eq 0 ] && [ "$probes_failed" -eq 0 ]; then
        test_result_record PASS "[$tag] all $probes_total invalid requests were rejected with an errno, none hung"
    else
        failed_names=$(grep '^PROBE node=.* verdict=FAIL' "$ndir/probes.log" | sed 's/.* name=\([^ ]*\) expected=\([^ ]*\) got=\([^ ]*\).*/\1(exp \2 got \3)/' | tr '\n' ' ')
        test_result_record FAIL "[$tag] $probes_failed of $probes_total probes failed: $failed_names"
    fi

    # Kernel-log delta: faults and remoteproc crashes. Driver dev_err lines
    # for the rejected requests are expected and are not faults.
    if [ "$DMESG_OK" -eq 1 ] && kernel_log_since "$KLMARK" "$ndir/dmesg_delta.log"; then
        fpn_fault_gate "$tag" "$ndir/dmesg_delta.log" "$ndir"
    else
        test_result_record SKIP "[$tag] kernel-log fault gate not evaluated: dmesg unreadable or kernel_log_since failed, no fault evidence"
    fi

    state_after=$(fpn_rproc_state "$dom")
    log_info "[$tag] remoteproc_after=${state_after:-unknown}"
    if [ -n "$state_before" ] && [ "$state_before" = "running" ] && [ "$state_after" != "running" ]; then
        test_result_record FAIL "[$tag] remoteproc left running state: before=$state_before after=${state_after:-unknown}"
    elif [ -n "$state_before" ]; then
        test_result_record PASS "[$tag] remoteproc state unchanged: before=$state_before after=$state_after"
    fi

    # Positive control: signed-PD fastrpc_test when present, valid GET_DSP_INFO otherwise.
    ctl_done=0
    ft_dir="$BIN_DIR"
    if [ -z "$ft_dir" ] && command -v fastrpc_test >/dev/null 2>&1; then
        ft_dir=$(dirname "$(command -v fastrpc_test)")
    fi
    if [ -n "$dom" ] && [ -n "$ft_dir" ] && [ -x "$ft_dir/fastrpc_test" ]; then
        fastrpc_setup_runtime_layout >"$ndir/runtime_layout.log" 2>&1
        if fastrpc_run_transaction "$ft_dir" 120 "$ndir/fastrpc_test.log" -d "$dom" -U 0 -t linux; then
            test_result_record PASS "[$tag] positive control: fastrpc_test signed PD on domain $dom succeeded"
            ctl_done=1
        elif fastrpc_invocation_domain_unsupported_reason "$ndir/fastrpc_test.log" "$dom" >/dev/null 2>&1; then
            log_info "[$tag] fastrpc_test does not support domain $dom, using GET_DSP_INFO as control"
        else
            tail -n 20 "$ndir/fastrpc_test.log" 2>/dev/null
            test_result_record FAIL "[$tag] positive control failed: fastrpc_test rc=${FASTRPC_TRANSACTION_RC:-?} after the negative probes, see $ndir/fastrpc_test.log"
            ctl_done=1
        fi
    fi
    if [ "$ctl_done" -eq 0 ]; then
        if run_client control "$node" --timeout "$PROBE_TIMEOUT" >"$ndir/control.log" 2>&1; then
            test_result_record PASS "[$tag] positive control: valid GET_DSP_INFO succeeded after the probes"
        else
            log_file_with_label "CONTROL-$tag" "$ndir/control.log"
            test_result_record FAIL "[$tag] positive control failed: valid GET_DSP_INFO rejected after the negative probes"
        fi
    fi
done

test_result_finish
