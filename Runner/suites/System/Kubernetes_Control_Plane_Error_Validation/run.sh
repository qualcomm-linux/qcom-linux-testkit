#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Kubernetes_Control_Plane_Error_Validation"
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
# Seed the wall clock before the first log line and step (FF24): LAVA
# boards boot at 1970 or the build date; durations stay monotonic.
k8s_clock_prepare

log_info "Starting Kubernetes_Control_Plane_Error_Validation on $(uname -n) kernel $(uname -r)"
log_info "kubeadm: $(kubeadm version -o short 2>/dev/null || echo unavailable), kubectl: $(kubectl version --client 2>/dev/null | head -n 1 || echo unavailable)"
log_info "selection: pod_cidr=$K8S_POD_CIDR cri_socket=${K8S_CRI_SOCKET:-auto} image_repository=${K8S_IMAGE_REPOSITORY:-none} image_tar=${K8S_IMAGE_TAR:-none} test_image=$K8S_TEST_IMAGE wait_timeout=${K8S_WAIT_TIMEOUT}s init_timeout=${K8S_INIT_TIMEOUT}s pull_timeout=${K8S_PULL_TIMEOUT}s kubernetes_version=${K8S_KUBERNETES_VERSION:-from kubeadm}"


k8s_preflight_finish
k8s_fault_begin

bad_out="$K8S_OUT_DIR/dryrun-badcidr.log"
log_info "cmd: kubeadm init --dry-run ${K8S_VERSION:+--kubernetes-version=$K8S_VERSION} --pod-network-cidr=not-a-cidr --cri-socket=unix://$K8S_SOCK"
run_with_timeout 120 kubeadm init --dry-run ${K8S_VERSION:+--kubernetes-version="$K8S_VERSION"} --pod-network-cidr=not-a-cidr --cri-socket="unix://$K8S_SOCK" >"$bad_out" 2>&1
rc=$?
tail -n 6 "$bad_out"
if [ "$rc" -ne 0 ] && grep -q -i -E 'podSubnet|pod-network|CIDR|invalid' "$bad_out"; then
    test_result_record PASS "kubeadm init rejects an invalid pod CIDR (exit $rc) and names it"
else
    test_result_record FAIL "kubeadm init --dry-run with pod CIDR 'not-a-cidr' exit $rc, expected non-zero naming the CIDR, see output above"
fi
if [ ! -e "$K8S_MANIFEST_DIR/kube-apiserver.yaml" ]; then
    test_result_record PASS "dry run with a bad CIDR wrote no static pod manifest"
else
    test_result_record FAIL "$K8S_MANIFEST_DIR/kube-apiserver.yaml exists after a rejected dry run"
fi

bad_out="$K8S_OUT_DIR/dryrun-badsocket.log"
log_info "cmd: kubeadm init --dry-run ${K8S_VERSION:+--kubernetes-version=$K8S_VERSION} --cri-socket=unix:///run/testkit-none.sock"
run_with_timeout 120 kubeadm init --dry-run ${K8S_VERSION:+--kubernetes-version="$K8S_VERSION"} --cri-socket=unix:///run/testkit-none.sock >"$bad_out" 2>&1
rc=$?
tail -n 6 "$bad_out"
bad_err=$(grep -m 1 -F '[ERROR' "$bad_out" | cut -c1-240)
if [ "$rc" -ne 0 ] && grep -q -F 'testkit-none.sock' "$bad_out"; then
    test_result_record PASS "kubeadm init rejects a missing runtime socket (exit $rc, names testkit-none.sock: ${bad_err:-no [ERROR line})"
elif [ "$rc" -ne 0 ]; then
    test_result_record FAIL "kubeadm init --dry-run exited $rc for another reason than the missing runtime socket, first error: ${bad_err:-none, see the tail above}"
else
    test_result_record FAIL "kubeadm init --dry-run with a nonexistent runtime socket exited 0"
fi

log_info "cmd: kubeadm reset -f --cri-socket unix://$K8S_SOCK on a node without a control plane"
run_with_timeout 300 kubeadm reset -f --cri-socket "unix://$K8S_SOCK" >"$K8S_OUT_DIR/reset-clean.log" 2>&1
rc=$?
tail -n 6 "$K8S_OUT_DIR/reset-clean.log"
if [ "$K8S_KUBELET_WAS_ACTIVE" = 1 ] && command -v systemctl >/dev/null 2>&1; then
    systemctl start kubelet 2>/dev/null || log_warn "could not restart kubelet that was active before"
fi
if [ "$rc" -eq 0 ]; then
    test_result_record PASS "kubeadm reset -f on a clean node exits 0"
else
    test_result_record FAIL "kubeadm reset -f on a clean node exited $rc, see output above"
fi

if ! k8s_bringup_verified; then
    k8s_abort_finish
fi

pod_failed() {
    [ "$(k8s_pod_phase tk-exit3)" = Failed ]
}

k8s_kc_log run tk-missing --image=registry.invalid/testkit/none:0 --image-pull-policy=Never --restart=Never --command -- sh -c true
k8s_kc run tk-missing --image=registry.invalid/testkit/none:0 --image-pull-policy=Never --restart=Never --command -- sh -c true 2>&1 | sed 's/^/  /'
# The kubelet first reports the transient ContainerCreating, then the
# verdict for the image; wait for a reason past the transient one.
missing_reason=""
t0=$(get_monotonic_seconds)
while [ $(($(get_monotonic_seconds) - t0)) -lt 90 ]; do
    missing_reason=$(k8s_kc get pod tk-missing -o 'jsonpath={.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null)
    case "$missing_reason" in
        ""|ContainerCreating|PodInitializing) ;;
        *) break ;;
    esac
    sleep 2
done
missing_phase=$(k8s_pod_phase tk-missing)
log_info "tk-missing phase=$missing_phase waiting reason=$missing_reason"
if [ "$missing_phase" = Pending ] && [ "$missing_reason" = ErrImageNeverPull ]; then
    test_result_record PASS "pod with an absent image and imagePullPolicy=Never stays Pending with ErrImageNeverPull"
else
    test_result_record FAIL "pod tk-missing phase '$missing_phase' reason '$missing_reason', expected Pending and ErrImageNeverPull"
fi

marker="testkit-exit3-$$"
if k8s_run_pod tk-exit3 "$marker" 3 &&
   k8s_wait_for "$K8S_WAIT_TIMEOUT" "pod tk-exit3 Failed" pod_failed; then
    code=$(k8s_kc get pod tk-exit3 -o 'jsonpath={.status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null)
    log_info "tk-exit3 terminated exitCode=$code"
    if [ "$code" = 3 ] && k8s_pod_logs_have tk-exit3 "$marker"; then
        test_result_record PASS "failing pod ends Failed with exit code 3 and its log kept"
    else
        test_result_record FAIL "tk-exit3 exit code '$code' (expected 3) or marker $marker missing from its logs"
    fi
else
    test_result_record FAIL "pod tk-exit3 did not reach Failed within ${K8S_WAIT_TIMEOUT}s, phase '$(k8s_pod_phase tk-exit3)'"
fi

k8s_kc_log run tk-exit3 --image="$K8S_TEST_IMAGE" --image-pull-policy=Never --restart=Never
dup=$(k8s_kc run tk-exit3 --image="$K8S_TEST_IMAGE" --image-pull-policy=Never --restart=Never 2>&1)
rc=$?
log_info "duplicate kubectl run tk-exit3: exit $rc: $dup"
if [ "$rc" -ne 0 ] && printf '%s' "$dup" | grep -q -i -E 'AlreadyExists|already exists'; then
    test_result_record PASS "duplicate pod name rejected with AlreadyExists"
else
    test_result_record FAIL "duplicate pod create exit $rc output '$dup', expected AlreadyExists"
fi

k8s_kc_log delete pod tk-does-not-exist
gone=$(k8s_kc delete pod tk-does-not-exist 2>&1)
rc=$?
log_info "delete absent pod: exit $rc: $gone"
if [ "$rc" -ne 0 ] && printf '%s' "$gone" | grep -q -i -E 'not found|NotFound'; then
    test_result_record PASS "deleting an absent pod fails with NotFound"
else
    test_result_record FAIL "delete of an absent pod exit $rc output '$gone', expected NotFound"
fi

log_info "cmd: printf 'apiVersion: v1 / kind: Pod / metadata.name: tk-invalid / spec: {}' | KUBECONFIG=$K8S_KUBECONFIG kubectl --request-timeout=15s create -f -"
inv=$(printf 'apiVersion: v1\nkind: Pod\nmetadata:\n  name: tk-invalid\nspec: {}\n' | k8s_kc create -f - 2>&1)
rc=$?
log_info "create pod without containers: exit $rc: $inv"
if [ "$rc" -ne 0 ] && printf '%s' "$inv" | grep -q -i 'containers'; then
    test_result_record PASS "API server validation rejects a pod without containers"
else
    test_result_record FAIL "pod without containers exit $rc output '$inv', expected a spec.containers validation error"
fi

k8s_teardown_record || true

k8s_fault_record "$K8S_OUT_DIR"
test_result_finish
