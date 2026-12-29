#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Kubernetes_Control_Plane_Validation"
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

usage() {
    cat <<USAGE
Usage: $0 [options]
  (no suite options)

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
        --no-suite-options-placeholder)
            bad_option "unreachable"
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

mkdir -p "$K8S_OUT_DIR" || bad_option "cannot create $K8S_OUT_DIR"

log_info "Starting Kubernetes_Control_Plane_Validation on $(uname -n) kernel $(uname -r)"
log_info "kubeadm: $(kubeadm version -o short 2>/dev/null || echo unavailable), kubectl: $(kubectl version --client 2>/dev/null | head -n 1 || echo unavailable)"
log_info "selection: pod_cidr=$K8S_POD_CIDR cri_socket=${K8S_CRI_SOCKET:-auto} image_repository=${K8S_IMAGE_REPOSITORY:-none} image_tar=${K8S_IMAGE_TAR:-none} test_image=$K8S_TEST_IMAGE wait_timeout=${K8S_WAIT_TIMEOUT}s init_timeout=${K8S_INIT_TIMEOUT}s pull_timeout=${K8S_PULL_TIMEOUT}s kubernetes_version=${K8S_KUBERNETES_VERSION:-from kubeadm}"


k8s_preflight_finish
k8s_clock_prepare
k8s_fault_begin

if k8s_bringup_verified; then
    :
else
    k8s_teardown || true
    test_result_finish
fi

if [ "$(k8s_kc get --raw /readyz 2>/dev/null)" = ok ]; then
    test_result_record PASS "kube-apiserver /readyz returned ok"
else
    test_result_record FAIL "kube-apiserver /readyz did not return ok: $(k8s_kc get --raw '/readyz?verbose' 2>&1 | grep -v 'ok$' | head -n 10)"
fi

nodes=$(k8s_kc get nodes -o 'jsonpath={.items[*].metadata.name}' 2>/dev/null)
log_info "nodes registered: $nodes"
if [ "$nodes" = "$K8S_NODE" ]; then
    test_result_record PASS "exactly one node registered: $K8S_NODE"
else
    test_result_record FAIL "expected only node $K8S_NODE, kubectl get nodes lists: $nodes"
fi

marker="testkit-pod-$$"
if k8s_run_pod tk-sanity "$marker" &&
   k8s_wait_for "$K8S_WAIT_TIMEOUT" "pod tk-sanity Running" k8s_pod_is_running tk-sanity; then
    test_result_record PASS "pod tk-sanity Running from local image $K8S_TEST_IMAGE"
    pod_node=$(k8s_kc get pod tk-sanity -o 'jsonpath={.spec.nodeName}' 2>/dev/null)
    pod_ip=$(k8s_kc get pod tk-sanity -o 'jsonpath={.status.podIP}' 2>/dev/null)
    log_info "pod tk-sanity node=$pod_node podIP=$pod_ip"
    if [ "$pod_node" = "$K8S_NODE" ]; then
        test_result_record PASS "scheduler placed tk-sanity on $K8S_NODE"
    else
        test_result_record FAIL "tk-sanity scheduled on '$pod_node', expected $K8S_NODE"
    fi
    if k8s_pod_logs_have tk-sanity "$marker"; then
        test_result_record PASS "kubectl logs tk-sanity returned the marker $marker"
    else
        test_result_record FAIL "kubectl logs tk-sanity lacks marker $marker: $(k8s_kc logs tk-sanity 2>&1 | head -n 5)"
    fi
else
    test_result_record FAIL "pod tk-sanity not Running within ${K8S_WAIT_TIMEOUT}s, phase '$(k8s_pod_phase tk-sanity)'"
    k8s_kc describe pod tk-sanity 2>&1 | tail -n 25
    k8s_diag
fi

k8s_teardown_record || true
# kubeadm reset removes admin.conf, so kubectl failing proves nothing: check
# the process and the listening socket instead.
api_left=$(k8s_pids_of kube-apiserver)
if k8s_port_listening 6443; then
    api_port=yes
else
    api_port=no
fi
if [ -n "$api_left" ] || [ "$api_port" = yes ]; then
    test_result_record FAIL "kube-apiserver still present after kubeadm reset (pids '$api_left', port 6443 listening: $api_port)"
else
    test_result_record PASS "no kube-apiserver process and port 6443 closed after kubeadm reset"
fi

if ! k8s_fault_end "$K8S_OUT_DIR"; then
    test_result_record FAIL "kernel fault attributed to the networking or container path during the run, see $K8S_OUT_DIR/kernel-faults.log"
    head -n 40 "$K8S_OUT_DIR/kernel-faults.log" 2>/dev/null
else
    test_result_record PASS "no kernel fault attributed to veth, bridge, netfilter, overlay or cgroup during the run"
fi
test_result_finish
