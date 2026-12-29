#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Kubernetes_Control_Plane_Stability"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"

write_early_fail() {
    echo "$TESTNAME FAIL" > "$RES_FILE"
    echo "[FAIL] $1" >&2
    exit 0
}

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
    write_early_fail "Could not find init_env, starting at $SCRIPT_DIR"
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_k8s.sh"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
k8s_defaults
K8S_OUT_DIR="$SCRIPT_DIR/results"
: "${ST_ITERATIONS:=2}"
: "${ST_DURATION:=0}"

usage() {
    cat <<USAGE
Usage: $0 [options]
  --iterations N           init, verify and reset cycles (default 2)
  --duration S             keep cycling until S seconds elapsed (default 0, iterations only)

USAGE
    k8s_usage_common
}

bad_option() {
    echo "[FAIL] $1" >&2
    usage >&2
    test_result_finish FAIL "$1"
}

on_exit() {
    on_exit_status=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [ "$K8S_TOUCHED" = 1 ]; then
        k8s_teardown || log_warn "exit teardown: $K8S_FAIL_REASON"
    fi
    k8s_local_images_remove
    if [ "${TEST_RESULT_FINALIZED:-0}" != 1 ]; then
        test_result_finalize FAIL "run ended before a verdict (exit status $on_exit_status, interrupted or aborted)" || true
    fi
    if ! bounded_timeout_cancel; then
        on_exit_status=1
    fi
    if [ "${__RUN_STDOUT_ACTIVE:-0}" -eq 1 ]; then
        _runner_stdout_cleanup "$on_exit_status"
    fi
    exit "$on_exit_status"
}

trap 'on_exit' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --iterations)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            ST_ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            ST_DURATION="$2"
            shift 2
            ;;
        *)
            if [ $# -ge 2 ] && k8s_common_opt "$1" "$2"; then
                shift 2
            else
                bad_option "unknown option or missing value: $1"
            fi
            ;;
    esac
done

if ! bad_value=$(k8s_validate_common); then
    bad_option "$bad_value"
fi
case "$ST_ITERATIONS" in
    ''|*[!0-9]*|0) bad_option "--iterations must be a positive integer, got '$ST_ITERATIONS'" ;;
esac
case "$ST_DURATION" in
    ''|*[!0-9]*) bad_option "--duration must be a non-negative integer, got '$ST_DURATION'" ;;
esac

mkdir -p "$K8S_OUT_DIR" || bad_option "cannot create $K8S_OUT_DIR"

log_info "Starting Kubernetes_Control_Plane_Stability on $(uname -n) kernel $(uname -r)"
log_info "kubeadm: $(kubeadm version -o short 2>/dev/null || echo unavailable), kubectl: $(kubectl version --client 2>/dev/null | head -n 1 || echo unavailable)"
log_info "selection: pod_cidr=$K8S_POD_CIDR cri_socket=${K8S_CRI_SOCKET:-auto} image_repository=${K8S_IMAGE_REPOSITORY:-none} image_tar=${K8S_IMAGE_TAR:-none} test_image=$K8S_TEST_IMAGE wait_timeout=${K8S_WAIT_TIMEOUT}s init_timeout=${K8S_INIT_TIMEOUT}s pull_timeout=${K8S_PULL_TIMEOUT}s kubernetes_version=${K8S_KUBERNETES_VERSION:-from kubeadm}"
log_info "stability: iterations=$ST_ITERATIONS duration=${ST_DURATION}s"

k8s_preflight_finish
k8s_clock_prepare
k8s_fault_begin

shim_count() {
    grep -l '^containerd-shim' /proc/[0-9]*/comm 2>/dev/null | wc -l
}
proc_count() {
    pc=0
    for pc_d in /proc/[0-9]*; do
        [ -d "$pc_d" ] && pc=$((pc + 1))
    done
    echo "$pc"
}
mem_avail_kb() {
    awk '/^MemAvailable:/ {print $2}' /proc/meminfo
}
runtime_fds() {
    rf_pid=$(k8s_pids_of containerd | head -n 1)
    if [ -n "$rf_pid" ]; then
        find "/proc/$rf_pid/fd" -type l 2>/dev/null | wc -l
    else
        echo 0
    fi
}
bridge_left() {
    command -v ip >/dev/null 2>&1 && ip link show "$K8S_CNI_BRIDGE" >/dev/null 2>&1
}

shims0=$(shim_count)
procs0=$(proc_count)
mem0=$(mem_avail_kb)
fds0=$(runtime_fds)
log_info "baseline: containerd shims=$shims0 processes=$procs0 MemAvailable=${mem0}kB containerd fds=$fds0"
start=$(get_monotonic_seconds)
iter=1
log_info "iter | init_ms | components_ms | node_ready_ms | pod_ms | reset_ms | shims | procs | MemAvailable_kB | containerd_fds"
while :; do
    if ! k8s_bringup_verified; then
        test_result_record FAIL "iteration $iter: bring-up failed (first failing iteration)"
        k8s_teardown || true
        test_result_finish
    fi
    marker="testkit-stab-$iter-$$"
    pod_t0=$(get_monotonic_ms)
    if k8s_run_pod tk-stab "$marker" &&
       k8s_wait_for "$K8S_WAIT_TIMEOUT" "pod tk-stab Running" k8s_pod_is_running tk-stab &&
       k8s_pod_logs_have tk-stab "$marker"; then
        pod_ms=$(($(get_monotonic_ms) - pod_t0))
        test_result_record PASS "iteration $iter: pod Running with its log in ${pod_ms}ms"
    else
        test_result_record FAIL "iteration $iter: pod tk-stab not Running with its log (phase '$(k8s_pod_phase tk-stab)'), first failing iteration"
        k8s_diag
        k8s_teardown || true
        test_result_finish
    fi
    if ! k8s_teardown_record; then
        test_result_record FAIL "iteration $iter: reset left state behind (first failing iteration)"
        test_result_finish
    fi
    if bridge_left; then
        test_result_record FAIL "iteration $iter: bridge $K8S_CNI_BRIDGE still present after reset"
        test_result_finish
    fi
    if [ "$iter" -eq 1 ]; then
        procs_first=$(proc_count)
        fds_first=$(runtime_fds)
    fi
    log_info "$iter | $K8S_INIT_MS | $K8S_COMPONENTS_MS | $K8S_NODE_READY_MS | $pod_ms | $K8S_RESET_MS | $(shim_count) | $(proc_count) | $(mem_avail_kb) | $(runtime_fds)"
    now=$(get_monotonic_seconds)
    if [ "$iter" -ge "$ST_ITERATIONS" ] && [ $((now - start)) -ge "$ST_DURATION" ]; then
        break
    fi
    if [ "$iter" -ge "$ST_ITERATIONS" ] && [ "$ST_DURATION" -eq 0 ]; then
        break
    fi
    iter=$((iter + 1))
done

settle=0
while [ "$(shim_count)" -gt "$shims0" ] && [ "$settle" -lt 30 ]; do
    sleep 1
    settle=$((settle + 1))
done
shims1=$(shim_count)
procs1=$(proc_count)
log_info "after $iter iteration(s) in $(($(get_monotonic_seconds) - start))s: shims $shims0 -> $shims1, processes $procs0 -> $procs1, MemAvailable ${mem0}kB -> $(mem_avail_kb)kB, containerd fds $fds0 -> $(runtime_fds) (MemAvailable is evidence only, processes and fds are gated)"
# Baseline is the state after the first full cycle (containerd, shims and
# caches already warm); later cycles must not grow beyond max(25%, 32).
procs_now=$(proc_count)
fds_now=$(runtime_fds)
procs_margin=$((procs_first / 4))
fds_margin=$((fds_first / 4))
if [ "$procs_margin" -lt 32 ]; then
    procs_margin=32
fi
if [ "$fds_margin" -lt 32 ]; then
    fds_margin=32
fi
log_info "leak gate: processes first=$procs_first now=$procs_now margin=$procs_margin; containerd fds first=$fds_first now=$fds_now margin=$fds_margin"
if [ "$procs_now" -le $((procs_first + procs_margin)) ]; then
    test_result_record PASS "process count stable across cycles ($procs_first -> $procs_now, margin $procs_margin)"
else
    test_result_record FAIL "process count grew $procs_first -> $procs_now (margin $procs_margin) after $iter cycles, processes leaked"
fi
if [ "$fds_now" -le $((fds_first + fds_margin)) ]; then
    test_result_record PASS "containerd fd count stable across cycles ($fds_first -> $fds_now, margin $fds_margin)"
else
    test_result_record FAIL "containerd fds grew $fds_first -> $fds_now (margin $fds_margin) after $iter cycles, descriptors leaked"
fi
if [ "$shims1" -le "$shims0" ]; then
    test_result_record PASS "no containerd shim leaked across $iter control plane cycle(s) ($shims0 -> $shims1)"
else
    test_result_record FAIL "containerd shims grew $shims0 -> $shims1 after $iter cycles, pods or sandboxes were not cleaned up"
fi
if [ -S "$K8S_SOCK" ] && { ! command -v ctr >/dev/null 2>&1 || run_with_timeout 20 ctr --address "$K8S_SOCK" version >/dev/null 2>&1; }; then
    test_result_record PASS "container runtime still answers on $K8S_SOCK"
else
    test_result_record FAIL "container runtime no longer answers on $K8S_SOCK after $iter cycles"
fi

if ! k8s_fault_end "$K8S_OUT_DIR"; then
    test_result_record FAIL "kernel fault attributed to the networking or container path during the run, see $K8S_OUT_DIR/kernel-faults.log"
    head -n 40 "$K8S_OUT_DIR/kernel-faults.log" 2>/dev/null
else
    test_result_record PASS "no kernel fault attributed to veth, bridge, netfilter, overlay or cgroup during the run"
fi
test_result_finish
