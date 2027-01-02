#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Kubernetes_Control_Plane_Concurrency"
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
: "${CC_PODS:=}"
: "${CC_READERS:=4}"

usage() {
    cat <<USAGE
Usage: $0 [options]
  --pods N                 concurrent pods (default min(2*nproc, 8), at least 2)
  --readers N              concurrent API readers (default 4)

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
        --pods)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            CC_PODS="$2"
            shift 2
            ;;
        --readers)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            CC_READERS="$2"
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
case "$CC_PODS" in
    *[!0-9]*|0) bad_option "--pods must be a positive integer, got '$CC_PODS'" ;;
esac
case "$CC_READERS" in
    ''|*[!0-9]*|0) bad_option "--readers must be a positive integer, got '$CC_READERS'" ;;
esac

mkdir -p "$K8S_OUT_DIR" || bad_option "cannot create $K8S_OUT_DIR"
# Seed the wall clock before the first log line and step (FF24): LAVA
# boards boot at 1970 or the build date; durations stay monotonic.
k8s_clock_prepare

log_info "Starting Kubernetes_Control_Plane_Concurrency on $(uname -n) kernel $(uname -r)"
log_info "kubeadm: $(kubeadm version -o short 2>/dev/null || echo unavailable), kubectl: $(kubectl version --client 2>/dev/null | head -n 1 || echo unavailable)"
log_info "selection: pod_cidr=$K8S_POD_CIDR cri_socket=${K8S_CRI_SOCKET:-auto} image_repository=${K8S_IMAGE_REPOSITORY:-none} image_tar=${K8S_IMAGE_TAR:-none} test_image=$K8S_TEST_IMAGE wait_timeout=${K8S_WAIT_TIMEOUT}s init_timeout=${K8S_INIT_TIMEOUT}s pull_timeout=${K8S_PULL_TIMEOUT}s kubernetes_version=${K8S_KUBERNETES_VERSION:-from kubeadm}"


k8s_preflight_finish
k8s_fault_begin

if ! k8s_bringup_verified; then
    k8s_abort_finish
fi

cpus=$(nproc 2>/dev/null || echo 2)
if [ -z "$CC_PODS" ]; then
    CC_PODS=$((cpus * 2))
    [ "$CC_PODS" -ge 2 ] || CC_PODS=2
    [ "$CC_PODS" -le 8 ] || CC_PODS=8
fi
log_info "concurrency: $CC_PODS pods and $CC_READERS API readers at once (nproc=$cpus)"
restarts_before=""
if k8s_wait_for "$K8S_WAIT_TIMEOUT" "restart-count baseline before the load" k8s_restarts_snapshot; then
    restarts_before=$K8S_RESTARTS
    log_info "control plane restart counts before the load: $restarts_before"
else
    test_result_record FAIL "control plane restart counts unreadable before the load, so restarts cannot be detected: $K8S_RESTARTS"
fi

reader() {
    r=0
    while [ "$r" -lt 5 ]; do
        k8s_kc get pods -A >/dev/null 2>&1 || exit 1
        r=$((r + 1))
    done
    exit 0
}

log_info "cmd: $CC_PODS concurrent KUBECONFIG=$K8S_KUBECONFIG kubectl --request-timeout=15s run tk-cc-<1..$CC_PODS> --image=$K8S_TEST_IMAGE --image-pull-policy=Never --restart=Never --command -- sh -c 'echo testkit-cc-<i>-$$; sleep 3600'"
pids=""
i=1
while [ "$i" -le "$CC_PODS" ]; do
    ( k8s_run_pod "tk-cc-$i" "testkit-cc-$i-$$" >"$K8S_OUT_DIR/create-$i.log" 2>&1 ) &
    pids="$pids $!"
    i=$((i + 1))
done
rpids=""
i=1
while [ "$i" -le "$CC_READERS" ]; do
    ( reader ) &
    rpids="$rpids $!"
    i=$((i + 1))
done
failed=0
i=1
for p in $pids; do
    if wait "$p"; then
        :
    else
        failed=$((failed + 1))
        log_info "creator $i failed:"
        cat "$K8S_OUT_DIR/create-$i.log"
    fi
    i=$((i + 1))
done
if [ "$failed" -eq 0 ]; then
    test_result_record PASS "$CC_PODS overlapping kubectl run clients all created their pod"
else
    test_result_record FAIL "$failed of $CC_PODS concurrent kubectl run clients failed, outputs above"
fi
rfailed=0
for p in $rpids; do
    wait "$p" || rfailed=$((rfailed + 1))
done
if [ "$rfailed" -eq 0 ]; then
    test_result_record PASS "$CC_READERS API readers overlapping the creations all succeeded"
else
    test_result_record FAIL "$rfailed of $CC_READERS concurrent kubectl get readers failed against the API server"
fi

all_running() {
    n=1
    while [ "$n" -le "$CC_PODS" ]; do
        k8s_pod_is_running "tk-cc-$n" || return 1
        n=$((n + 1))
    done
}
if k8s_wait_for "$K8S_WAIT_TIMEOUT" "$CC_PODS pods Running" all_running; then
    test_result_record PASS "all $CC_PODS pods Running ${K8S_WAIT_MS}ms after creation"
else
    n=1
    while [ "$n" -le "$CC_PODS" ]; do
        log_info "tk-cc-$n phase=$(k8s_pod_phase "tk-cc-$n")"
        n=$((n + 1))
    done
    test_result_record FAIL "not every pod was Running within ${K8S_WAIT_TIMEOUT}s, phases above"
    k8s_diag
fi

bad=0
ips=""
n=1
while [ "$n" -le "$CC_PODS" ]; do
    mine="testkit-cc-$n-$$"
    ip=$(k8s_kc get pod "tk-cc-$n" -o 'jsonpath={.status.podIP}' 2>/dev/null)
    logs=$(k8s_kc logs "tk-cc-$n" 2>/dev/null)
    log_info "tk-cc-$n podIP=$ip log='$logs'"
    if [ "$logs" != "$mine" ]; then
        bad=$((bad + 1))
        log_info "tk-cc-$n log '$logs' differs from its own marker '$mine'"
    fi
    ips="$ips $ip"
    n=$((n + 1))
done
if [ "$bad" -eq 0 ]; then
    test_result_record PASS "every pod logged exactly its own marker, no cross-talk"
else
    test_result_record FAIL "$bad pod(s) logged something other than their own marker"
fi
# shellcheck disable=SC2086
uniq_ips=$(printf '%s\n' $ips | sort -u | grep -c .)
if [ "$uniq_ips" -eq "$CC_PODS" ]; then
    test_result_record PASS "$CC_PODS distinct pod IPs:$ips"
else
    test_result_record FAIL "pod IPs not unique or missing ($uniq_ips distinct for $CC_PODS pods):$ips"
fi

dpids=""
n=1
log_info "cmd: $CC_PODS concurrent KUBECONFIG=$K8S_KUBECONFIG kubectl --request-timeout=15s delete pod tk-cc-<1..$CC_PODS> --wait=true --grace-period=1 --timeout=120s"
while [ "$n" -le "$CC_PODS" ]; do
    ( k8s_kc delete pod "tk-cc-$n" --wait=true --grace-period=1 --timeout=120s >/dev/null 2>&1 ) &
    dpids="$dpids $!"
    n=$((n + 1))
done
dfailed=0
for p in $dpids; do
    wait "$p" || dfailed=$((dfailed + 1))
done
left=$(k8s_kc get pods -o 'jsonpath={.items[*].metadata.name}' 2>/dev/null)
if [ "$dfailed" -eq 0 ] && [ -z "$left" ]; then
    test_result_record PASS "$CC_PODS concurrent pod deletions completed, no pod left"
else
    test_result_record FAIL "$dfailed concurrent deletions failed, pods left: '$left'"
fi

# A single sample can fall in a readiness dip with no restart, so the
# components must stay Running and ready for one probe period, bounded; a
# restart of any component fails the check even when it is ready again by the
# end of the wait.
log_info "control plane after the load: $(k8s_components_state)"
hold_s=$(k8s_settle_hold_s)
components_ok=0
k8s_wait_components_stable "$K8S_WAIT_TIMEOUT" "control plane after the load" "$hold_s" || components_ok=1
ready_ms=$K8S_WAIT_MS
components_state=$(k8s_components_state)
restarts_changed=""
restarts_known=0
restarts_after="not taken (no baseline)"
if [ -n "$restarts_before" ]; then
    if k8s_wait_for "$K8S_WAIT_TIMEOUT" "restart counts after the load" k8s_restarts_snapshot; then
        restarts_known=1
        restarts_after=$K8S_RESTARTS
        restarts_changed=$(k8s_restarts_changed "$restarts_before" "$restarts_after")
    else
        restarts_after="unreadable: $K8S_RESTARTS"
    fi
fi
if [ -n "$restarts_changed" ]; then
    test_result_record FAIL "component restarted during the load: $restarts_changed (before: $restarts_before); state: $components_state"
    k8s_diag
elif [ "$restarts_known" -eq 0 ]; then
    test_result_record FAIL "restart counts not readable before and after the load (before: '${restarts_before:-unreadable}', after: '$restarts_after'), so restarts cannot be ruled out; state: $components_state"
    k8s_diag
elif [ "$components_ok" -eq 0 ]; then
    test_result_record PASS "control plane components Running and ready ${ready_ms}ms after the load and stable for ${hold_s}s, no component restarted ($restarts_after)"
else
    test_result_record FAIL "components not Running and ready on every sample for ${hold_s}s within ${K8S_WAIT_TIMEOUT}s after the load, no restart: $components_state"
    k8s_diag
fi

k8s_teardown_record || true

k8s_fault_record "$K8S_OUT_DIR"
test_result_finish
