#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Kubernetes_Control_Plane_KPI"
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
: "${KPI_SAMPLES:=3}"
: "${KPI_WARMUP:=1}"
: "${KPI_GOAL_INIT_MS:=0}"
: "${KPI_GOAL_COMPONENTS_MS:=0}"
: "${KPI_GOAL_NODE_READY_MS:=0}"
: "${KPI_GOAL_POD_MS:=0}"
: "${KPI_GOAL_RESET_MS:=0}"

usage() {
    cat <<USAGE
Usage: $0 [options]
  --samples N              measured cycles (default 3)
  --warmup N               unmeasured cycles first (default 1)
  --goal-init-ms N, --goal-components-ms N, --goal-node-ready-ms N, --goal-pod-ms N, --goal-reset-ms N
                           optional goals on the median (default 0, none)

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
        --samples)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            KPI_SAMPLES="$2"
            shift 2
            ;;
        --warmup)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            KPI_WARMUP="$2"
            shift 2
            ;;
        --goal-init-ms)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            KPI_GOAL_INIT_MS="$2"
            shift 2
            ;;
        --goal-components-ms)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            KPI_GOAL_COMPONENTS_MS="$2"
            shift 2
            ;;
        --goal-node-ready-ms)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            KPI_GOAL_NODE_READY_MS="$2"
            shift 2
            ;;
        --goal-pod-ms)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            KPI_GOAL_POD_MS="$2"
            shift 2
            ;;
        --goal-reset-ms)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            KPI_GOAL_RESET_MS="$2"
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
case "$KPI_SAMPLES" in
    ''|*[!0-9]*|0) bad_option "--samples must be a positive integer, got '$KPI_SAMPLES'" ;;
esac
case "$KPI_WARMUP" in
    ''|*[!0-9]*) bad_option "--warmup must be a non-negative integer, got '$KPI_WARMUP'" ;;
esac
case "$KPI_GOAL_INIT_MS" in
    ''|*[!0-9]*) bad_option "--goal-init-ms must be a non-negative integer, got '$KPI_GOAL_INIT_MS'" ;;
esac
case "$KPI_GOAL_COMPONENTS_MS" in
    ''|*[!0-9]*) bad_option "--goal-components-ms must be a non-negative integer, got '$KPI_GOAL_COMPONENTS_MS'" ;;
esac
case "$KPI_GOAL_NODE_READY_MS" in
    ''|*[!0-9]*) bad_option "--goal-node-ready-ms must be a non-negative integer, got '$KPI_GOAL_NODE_READY_MS'" ;;
esac
case "$KPI_GOAL_POD_MS" in
    ''|*[!0-9]*) bad_option "--goal-pod-ms must be a non-negative integer, got '$KPI_GOAL_POD_MS'" ;;
esac
case "$KPI_GOAL_RESET_MS" in
    ''|*[!0-9]*) bad_option "--goal-reset-ms must be a non-negative integer, got '$KPI_GOAL_RESET_MS'" ;;
esac

mkdir -p "$K8S_OUT_DIR" || bad_option "cannot create $K8S_OUT_DIR"

log_info "Starting Kubernetes_Control_Plane_KPI on $(uname -n) kernel $(uname -r)"
log_info "kubeadm: $(kubeadm version -o short 2>/dev/null || echo unavailable), kubectl: $(kubectl version --client 2>/dev/null | head -n 1 || echo unavailable)"
log_info "selection: pod_cidr=$K8S_POD_CIDR cri_socket=${K8S_CRI_SOCKET:-auto} image_repository=${K8S_IMAGE_REPOSITORY:-none} image_tar=${K8S_IMAGE_TAR:-none} test_image=$K8S_TEST_IMAGE wait_timeout=${K8S_WAIT_TIMEOUT}s init_timeout=${K8S_INIT_TIMEOUT}s pull_timeout=${K8S_PULL_TIMEOUT}s kubernetes_version=${K8S_KUBERNETES_VERSION:-from kubeadm}"
log_info "kpi: samples=$KPI_SAMPLES warmup=$KPI_WARMUP goals init=$KPI_GOAL_INIT_MS components=$KPI_GOAL_COMPONENTS_MS node_ready=$KPI_GOAL_NODE_READY_MS pod=$KPI_GOAL_POD_MS reset=$KPI_GOAL_RESET_MS (0 = none)"

k8s_preflight_finish
k8s_clock_prepare
k8s_fault_begin

init_s=""
comp_s=""
node_s=""
pod_s=""
reset_s=""
api_s=""
K8S_POLL_S=1
export K8S_POLL_S
cycle=0
total=$((KPI_WARMUP + KPI_SAMPLES))
while [ "$cycle" -lt "$total" ]; do
    cycle=$((cycle + 1))
    label="sample"
    if [ "$cycle" -le "$KPI_WARMUP" ]; then
        label="warm-up"
    fi
    log_info "cycle $cycle of $total ($label)"
    if ! k8s_bringup_verified; then
        test_result_record FAIL "cycle $cycle: bring-up failed, measurement invalid"
        k8s_teardown || true
        test_result_finish
    fi
    marker="testkit-kpi-$cycle-$$"
    t0=$(get_monotonic_ms)
    if k8s_run_pod tk-kpi "$marker" &&
       k8s_wait_for "$K8S_WAIT_TIMEOUT" "pod tk-kpi Running" k8s_pod_is_running tk-kpi &&
       k8s_pod_logs_have tk-kpi "$marker"; then
        pod_ms=$(($(get_monotonic_ms) - t0))
    else
        test_result_record FAIL "cycle $cycle: pod not Running with its log, measurement invalid"
        k8s_diag
        k8s_teardown || true
        test_result_finish
    fi
    api_total=0
    n=0
    while [ "$n" -lt 10 ]; do
        a0=$(get_monotonic_ms)
        k8s_kc get nodes >/dev/null 2>&1 || { test_result_record FAIL "cycle $cycle: kubectl get nodes failed during latency sampling"; k8s_teardown || true; test_result_finish; }
        api_total=$((api_total + $(get_monotonic_ms) - a0))
        n=$((n + 1))
    done
    api_ms=$((api_total / 10))
    if ! k8s_teardown_record; then
        test_result_finish
    fi
    log_info "cycle $cycle ($label): init=${K8S_INIT_MS}ms components=${K8S_COMPONENTS_MS}ms node_ready=${K8S_NODE_READY_MS}ms pod_start=${pod_ms}ms api_get_nodes=${api_ms}ms reset=${K8S_RESET_MS}ms"
    if [ "$label" = sample ]; then
        init_s="$init_s $K8S_INIT_MS"
        comp_s="$comp_s $K8S_COMPONENTS_MS"
        node_s="$node_s $K8S_NODE_READY_MS"
        pod_s="$pod_s $pod_ms"
        api_s="$api_s $api_ms"
        reset_s="$reset_s $K8S_RESET_MS"
    fi
done

csv="$K8S_OUT_DIR/Kubernetes_Control_Plane_KPI.csv"
echo "metric,unit,samples,median,min,max,goal" >"$csv"
miss=0
report_metric() {
    rm_name=$1
    rm_goal=$2
    shift 2
    k8s_stats "$rm_name" ms "$@"
    echo "$rm_name,ms,$#,$K8S_MEDIAN,$K8S_MIN,$K8S_MAX,$rm_goal" >>"$csv"
    if [ "$K8S_MIN" -lt 0 ]; then
        test_result_record FAIL "$rm_name has a negative sample, clock invalid"
        miss=1
    elif [ "$rm_goal" -gt 0 ] && [ "$K8S_MEDIAN" -gt "$rm_goal" ]; then
        test_result_record FAIL "$rm_name median ${K8S_MEDIAN}ms exceeds goal ${rm_goal}ms"
        miss=1
    else
        test_result_record PASS "$rm_name median ${K8S_MEDIAN}ms (goal ${rm_goal}ms, 0 = none)"
    fi
}
log_info "KPI workload: single-node kubeadm control plane, containerd, busybox pod; build container orchestration image; $KPI_SAMPLES sample(s) after $KPI_WARMUP warm-up cycle(s); pod start polled at 1 s resolution"
# shellcheck disable=SC2086
report_metric kubeadm_init "$KPI_GOAL_INIT_MS" $init_s
# shellcheck disable=SC2086
report_metric components_running "$KPI_GOAL_COMPONENTS_MS" $comp_s
# shellcheck disable=SC2086
report_metric node_ready "$KPI_GOAL_NODE_READY_MS" $node_s
# shellcheck disable=SC2086
report_metric pod_start "$KPI_GOAL_POD_MS" $pod_s
# shellcheck disable=SC2086
report_metric api_get_nodes_latency 0 $api_s
# shellcheck disable=SC2086
report_metric kubeadm_reset "$KPI_GOAL_RESET_MS" $reset_s
log_info "results table $csv:"
cat "$csv"
if [ "$miss" -eq 0 ]; then
    test_result_record PASS "all KPI measurements completed with verified data"
fi

if ! k8s_fault_end "$K8S_OUT_DIR"; then
    test_result_record FAIL "kernel fault attributed to the networking or container path during the run, see $K8S_OUT_DIR/kernel-faults.log"
    head -n 40 "$K8S_OUT_DIR/kernel-faults.log" 2>/dev/null
else
    test_result_record PASS "no kernel fault attributed to veth, bridge, netfilter, overlay or cgroup during the run"
fi
test_result_finish
