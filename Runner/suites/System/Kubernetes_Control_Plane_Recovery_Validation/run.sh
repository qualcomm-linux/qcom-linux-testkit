#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Kubernetes_Control_Plane_Recovery_Validation"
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
: "${RC_COMPONENTS:=kube-scheduler kube-controller-manager kube-apiserver etcd}"

usage() {
    cat <<USAGE
Usage: $0 [options]
  --components "LIST"      control plane components to kill (default "kube-scheduler kube-controller-manager kube-apiserver etcd")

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
        --components)
            [ $# -ge 2 ] || bad_option "missing value for $1"
            RC_COMPONENTS="$2"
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


mkdir -p "$K8S_OUT_DIR" || bad_option "cannot create $K8S_OUT_DIR"
# Seed the wall clock before the first log line and step (FF24): LAVA
# boards boot at 1970 or the build date; durations stay monotonic.
k8s_clock_prepare

log_info "Starting Kubernetes_Control_Plane_Recovery_Validation on $(uname -n) kernel $(uname -r)"
log_info "kubeadm: $(kubeadm version -o short 2>/dev/null || echo unavailable), kubectl: $(kubectl version --client 2>/dev/null | head -n 1 || echo unavailable)"
log_info "selection: pod_cidr=$K8S_POD_CIDR cri_socket=${K8S_CRI_SOCKET:-auto} image_repository=${K8S_IMAGE_REPOSITORY:-none} image_tar=${K8S_IMAGE_TAR:-none} test_image=$K8S_TEST_IMAGE wait_timeout=${K8S_WAIT_TIMEOUT}s init_timeout=${K8S_INIT_TIMEOUT}s pull_timeout=${K8S_PULL_TIMEOUT}s kubernetes_version=${K8S_KUBERNETES_VERSION:-from kubeadm}"


k8s_preflight_finish
k8s_fault_begin

if ! k8s_bringup_verified; then
    k8s_abort_finish
fi

restarts_of() {
    k8s_kc -n kube-system get pods -l "component=$1" -o 'jsonpath={.items[0].status.containerStatuses[0].restartCount}' 2>/dev/null
}

restarted() {
    rs_now=$(restarts_of "$RC_COMP") || return 1
    [ -n "$rs_now" ] || return 1
    [ "$rs_now" -gt "$RC_BEFORE" ] || return 1
    k8s_component_running "$RC_COMP"
}

rc_broken=""
rc_done=""
for RC_COMP in $RC_COMPONENTS; do
    RC_BEFORE=$(restarts_of "$RC_COMP")
    pids=$(k8s_pids_of "$RC_COMP")
    log_info "$RC_COMP: restartCount=$RC_BEFORE pids='$pids'"
    if [ -z "$RC_BEFORE" ] || [ -z "$pids" ]; then
        test_result_record FAIL "$RC_COMP Running but restartCount '$RC_BEFORE' or process (pids '$pids') not found on the host"
        continue
    fi
    log_info "cmd: kill -9 $pids ($RC_COMP)"
    # shellcheck disable=SC2086
    kill -9 $pids 2>/dev/null
    if k8s_wait_for "$K8S_WAIT_TIMEOUT" "$RC_COMP restarted by kubelet" restarted; then
        new_pids=$(k8s_pids_of "$RC_COMP")
        log_info "$RC_COMP: restartCount=$(restarts_of "$RC_COMP") new pids='$new_pids' recovery ${K8S_WAIT_MS}ms"
        test_result_record PASS "$RC_COMP killed, restarted by kubelet and Running again in ${K8S_WAIT_MS}ms"
    else
        test_result_record FAIL "$RC_COMP did not restart within ${K8S_WAIT_TIMEOUT}s after kill -9 (restartCount before $RC_BEFORE, now '$(restarts_of "$RC_COMP")')"
        k8s_diag
        # Every later step waits on a control plane that no longer recovers;
        # stop here so the definition ends inside the test-shell timeout.
        rc_broken="$RC_COMP did not restart after kill -9"
        break
    fi
    if k8s_wait_for "$K8S_WAIT_TIMEOUT" "node Ready after $RC_COMP restart" k8s_node_ready; then
        test_result_record PASS "node Ready after $RC_COMP restart"
    else
        test_result_record FAIL "node not Ready ${K8S_WAIT_TIMEOUT}s after $RC_COMP restart"
    fi
    rc_done="$rc_done $RC_COMP"
done

if [ -n "$rc_broken" ]; then
    rc_rest=""
    for rc_c in $RC_COMPONENTS; do
        case " $rc_done $RC_COMP " in
            *" $rc_c "*) ;;
            *) rc_rest="$rc_rest $rc_c" ;;
        esac
    done
    test_result_record FAIL "recovery stopped: $rc_broken; not run: kill of${rc_rest:- none}, the new pod after recovery and the kubelet restart"
else
    marker="testkit-after-recovery-$$"
    if k8s_run_pod tk-recovered "$marker" &&
       k8s_wait_for "$K8S_WAIT_TIMEOUT" "pod tk-recovered Running" k8s_pod_is_running tk-recovered &&
       k8s_pod_logs_have tk-recovered "$marker"; then
        test_result_record PASS "after every component restart a new pod is scheduled, Running and logs its marker"
    else
        test_result_record FAIL "new pod after the component restarts not Running with its log, phase '$(k8s_pod_phase tk-recovered)'"
        k8s_kc describe pod tk-recovered 2>&1 | tail -n 20
    fi

    if command -v systemctl >/dev/null 2>&1; then
        # The component kills above cause an API outage that can cost the
        # scheduler or controller-manager its lease, so the plane must settle
        # before the baseline; a restart it causes later must not be blamed on
        # the kubelet restart.
        kr_restarts_before=""
        if ! k8s_wait_for "$K8S_WAIT_TIMEOUT" "control plane settled before kubelet restart" k8s_all_components_running; then
            test_result_record FAIL "control plane not Running and ready within ${K8S_WAIT_TIMEOUT}s after the component restarts: $(k8s_components_state)"
            k8s_diag
        elif k8s_wait_for "$K8S_WAIT_TIMEOUT" "restart-count baseline before kubelet restart" k8s_restarts_snapshot; then
            kr_restarts_before=$K8S_RESTARTS
        else
            test_result_record FAIL "control plane restart counts unreadable before the kubelet restart: $K8S_RESTARTS"
        fi
        # Until the new kubelet posts status the API still shows the old one's, so
        # the node Ready check waits for a heartbeat other than this one. The new
        # kubelet then re-probes the running static pods, so readiness must hold
        # for one probe period. No static pod may restart: every component's PIDs
        # and restart count are compared.
        hb_before=$(k8s_node_heartbeat)
        api_before=$(k8s_components_pids)
        log_info "cmd: systemctl restart kubelet (node heartbeat '$hb_before', pids before: $api_before, restart counts: $kr_restarts_before)"
        if [ -z "$hb_before" ]; then
            test_result_record FAIL "node Ready heartbeat unreadable before the kubelet restart, so the new kubelet's status cannot be told from the old one; kubelet restart case not run"
            k8s_diag
        elif systemctl restart kubelet; then
            if k8s_wait_for "$K8S_WAIT_TIMEOUT" "node Ready with a heartbeat from the restarted kubelet" k8s_node_reported_since "$hb_before"; then
                hold_s=$(k8s_settle_hold_s)
                components_ok=0
                k8s_wait_components_stable "$K8S_WAIT_TIMEOUT" "control plane after kubelet restart" "$hold_s" || components_ok=1
                components_state=$(k8s_components_state)
                kr_changed=""
                kr_known=0
                kr_restarts_after=""
                if [ -z "$kr_restarts_before" ]; then
                    kr_changed="restart counts unknown (baseline not taken: control plane not settled or counts unreadable before the kubelet restart)"
                elif k8s_wait_for "$K8S_WAIT_TIMEOUT" "restart counts after kubelet restart" k8s_restarts_snapshot; then
                    kr_known=1
                    kr_restarts_after=$K8S_RESTARTS
                    kr_changed=$(k8s_restarts_changed "$kr_restarts_before" "$kr_restarts_after")
                else
                    kr_changed="restart counts unknown (before '$kr_restarts_before', after unreadable: '$K8S_RESTARTS')"
                fi
                api_after=$(k8s_components_pids)
                if [ "$api_before" = "$api_after" ] && [ "$kr_known" -eq 1 ] && [ -z "$kr_changed" ] && [ "$components_ok" -eq 0 ] && k8s_pod_is_running tk-recovered; then
                    test_result_record PASS "kubelet restart: node Ready with a new heartbeat, components stable for ${hold_s}s, static pods and the workload pod untouched (pids $api_after, restart counts $kr_restarts_after)"
                else
                    test_result_record FAIL "after kubelet restart component pids '$api_before' -> '$api_after', restarted components '${kr_changed:-none}', components '$components_state' (stable for ${hold_s}s within ${K8S_WAIT_TIMEOUT}s: $([ "$components_ok" -eq 0 ] && echo yes || echo no)), tk-recovered phase '$(k8s_pod_phase tk-recovered)'"
                    k8s_diag
                fi
            else
                test_result_record FAIL "node not Ready with a heartbeat other than '$hb_before' ${K8S_WAIT_TIMEOUT}s after systemctl restart kubelet"
                k8s_diag
            fi
        else
            test_result_record FAIL "systemctl restart kubelet failed"
        fi
    else
        test_result_record SKIP "systemctl not found, kubelet restart case not run"
    fi
fi

k8s_teardown_record || true

k8s_fault_record "$K8S_OUT_DIR"
test_result_finish
