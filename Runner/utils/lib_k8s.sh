#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for the Kubernetes_Control_Plane_* suites: a single-node kubeadm
# control plane on the DUT, its readiness checks, a test pod, and a teardown
# that restores every host setting the bring-up changed. Source after
# functestlib.sh. Every external call is bounded.

K8S_KUBECONFIG="${K8S_KUBECONFIG:-/etc/kubernetes/admin.conf}"
K8S_CNI_CONF_DIR="${K8S_CNI_CONF_DIR:-/etc/cni/net.d}"
K8S_MANIFEST_DIR="${K8S_MANIFEST_DIR:-/etc/kubernetes/manifests}"
K8S_CNI_CONF_NAME="99-testkit-k8s.conflist"
K8S_CNI_BRIDGE="tkcni0"
K8S_COMPONENTS="kube-apiserver etcd kube-scheduler kube-controller-manager"

K8S_TOUCHED=0
K8S_CNI_CREATED=0
K8S_SWAP_LIST=""
K8S_SYSCTL_SAVED=""
K8S_KUBELET_WAS_ACTIVE=0
K8S_SKIP_REASON=""
export K8S_SKIP_REASON
K8S_FAIL_REASON=""
K8S_WAIT_MS=0
K8S_NODE=""
K8S_SOCK=""
K8S_INIT_MS=0
K8S_RESET_MS=0
K8S_CNI_PRESENT=0
K8S_CNI_BIN=""
K8S_NODE_READY_MS=0
K8S_COMPONENTS_MS=0
export K8S_NODE_READY_MS K8S_COMPONENTS_MS

# k8s_defaults
# Set the shared option defaults. YAML params map to the same options.
k8s_defaults() {
    : "${K8S_POD_CIDR:=10.244.0.0/16}"
    : "${K8S_CRI_SOCKET:=}"
    : "${K8S_IMAGE_REPOSITORY:=${KUBE_IMAGE_REPOSITORY:-}}"
    : "${K8S_IMAGE_TAR:=}"
    : "${K8S_TEST_IMAGE:=busybox:latest}"
    : "${K8S_TEST_IMAGE_TAR:=}"
    : "${K8S_WAIT_TIMEOUT:=300}"
    : "${K8S_INIT_TIMEOUT:=900}"
    : "${K8S_IGNORE_PREFLIGHT:=}"
    : "${K8S_OUT_DIR:=${PWD}/results}"
}

# k8s_usage_common
# Print the options every Kubernetes_Control_Plane_* runner accepts.
k8s_usage_common() {
    cat <<'USAGE'
Common options:
  --pod-cidr CIDR          pod network CIDR for kubeadm init (default 10.244.0.0/16)
  --cri-socket PATH        container runtime socket (default: first of containerd, crio found)
  --image-repository REPO  control plane image repository (env KUBE_IMAGE_REPOSITORY)
  --image-tar FILE         preloaded control plane image tar, imported before init
  --test-image IMAGE       local image for test pods (default busybox:latest, must have sh)
  --test-image-tar FILE    tar providing the test image
  --wait-timeout S         bound for each readiness wait (default 300)
  --init-timeout S         bound for kubeadm init (default 900)
  --ignore-preflight LIST  value for kubeadm --ignore-preflight-errors (default none)
USAGE
}

# k8s_common_opt <option> <value>
# Consume one common option. Returns 1 for an unknown option.
k8s_common_opt() {
    case "$1" in
        --pod-cidr) K8S_POD_CIDR="$2" ;;
        --cri-socket) K8S_CRI_SOCKET="$2" ;;
        --image-repository) K8S_IMAGE_REPOSITORY="$2" ;;
        --image-tar) K8S_IMAGE_TAR="$2" ;;
        --test-image) K8S_TEST_IMAGE="$2" ;;
        --test-image-tar) K8S_TEST_IMAGE_TAR="$2" ;;
        --wait-timeout) K8S_WAIT_TIMEOUT="$2" ;;
        --init-timeout) K8S_INIT_TIMEOUT="$2" ;;
        --ignore-preflight) K8S_IGNORE_PREFLIGHT="$2" ;;
        *) return 1 ;;
    esac
    return 0
}

# k8s_validate_common
# Print the first invalid common value and return 1.
k8s_validate_common() {
    for kvc_pair in "wait-timeout:$K8S_WAIT_TIMEOUT" "init-timeout:$K8S_INIT_TIMEOUT"; do
        kvc_name=${kvc_pair%%:*}
        kvc_val=${kvc_pair#*:}
        case "$kvc_val" in
            ''|*[!0-9]*|0)
                echo "--$kvc_name must be a positive integer, got '$kvc_val'"
                return 1
                ;;
        esac
    done
    case "$K8S_POD_CIDR" in
        */*) ;;
        *)
            echo "--pod-cidr must look like a.b.c.d/N, got '$K8S_POD_CIDR'"
            return 1
            ;;
    esac
    return 0
}

# k8s_kc <kubectl args>
k8s_kc() {
    KUBECONFIG="$K8S_KUBECONFIG" kubectl --request-timeout=15s "$@"
}

# k8s_find_socket
# Print the container runtime socket: the requested one, else the first
# existing containerd or CRI-O socket.
k8s_find_socket() {
    if [ -n "$K8S_CRI_SOCKET" ]; then
        kfs_s=${K8S_CRI_SOCKET#unix://}
        [ -S "$kfs_s" ] || return 1
        printf '%s\n' "$kfs_s"
        return 0
    fi
    for kfs_s in /run/containerd/containerd.sock /var/run/containerd/containerd.sock /run/crio/crio.sock; do
        if [ -S "$kfs_s" ]; then
            printf '%s\n' "$kfs_s"
            return 0
        fi
    done
    return 1
}

# k8s_pids_of <name>
# Print the PIDs whose argv[0] basename is <name> (comm truncates
# kube-controller-manager to 15 characters).
k8s_pids_of() {
    for kpo_d in /proc/[0-9]*; do
        [ -r "$kpo_d/cmdline" ] || continue
        kpo_a=$(tr '\0' ' ' <"$kpo_d/cmdline" 2>/dev/null) || continue
        kpo_a=${kpo_a%% *}
        if [ "${kpo_a##*/}" = "$1" ]; then
            printf '%s\n' "${kpo_d#/proc/}"
        fi
    done
}

# k8s_runtime_images
# Print the image references known to the runtime in the CRI namespace.
# Each client is bounded so an unresponsive runtime cannot stall the suite.
k8s_runtime_images() {
    if command -v crictl >/dev/null 2>&1; then
        run_with_timeout 30 crictl --runtime-endpoint "unix://$K8S_SOCK" images 2>/dev/null |
            awk 'NR>1 {print $1 ":" $2}'
    fi
    if command -v ctr >/dev/null 2>&1; then
        run_with_timeout 30 ctr --address "$K8S_SOCK" -n k8s.io images ls -q 2>/dev/null
    fi
}

# k8s_image_cache_refresh
# Query the runtime once and keep the list for k8s_image_present.
k8s_image_cache_refresh() {
    K8S_IMG_CACHE=$(k8s_runtime_images)
    K8S_IMG_CACHE_OK=1
    kicr_n=$(printf '%s\n' "$K8S_IMG_CACHE" | awk 'NF {n++} END {print n+0}')
    log_info "runtime image cache: $kicr_n references"
}

# k8s_image_present <ref>
# Match the reference with or without a registry prefix, tag included.
k8s_image_present() {
    kip_ref=$1
    case "${kip_ref##*/}" in
        *:*) ;;
        *) kip_ref="$kip_ref:latest" ;;
    esac
    if [ "${K8S_IMG_CACHE_OK:-0}" != 1 ]; then
        k8s_image_cache_refresh
    fi
    printf '%s\n' "$K8S_IMG_CACHE" | awk -v r="$kip_ref" '$0 == r || (length($0) > length(r) && substr($0, length($0) - length(r)) == "/" r) {f=1} END {exit !f}'
}

# k8s_import_tar <file>
k8s_import_tar() {
    [ -f "$1" ] || return 1
    command -v ctr >/dev/null 2>&1 || return 1
    log_info "cmd: ctr --address $K8S_SOCK -n k8s.io images import $1"
    K8S_IMG_CACHE_OK=0
    run_with_timeout 300 ctr --address "$K8S_SOCK" -n k8s.io images import "$1"
}

# k8s_preflight
# Decide whether the suite can run. Returns 0 to run, 1 with K8S_SKIP_REASON.
k8s_preflight() {
    K8S_SKIP_REASON=""
    if [ "$(id -u 2>/dev/null)" != 0 ]; then
        K8S_SKIP_REASON="not root (uid $(id -u 2>/dev/null)), kubeadm needs root"
        return 1
    fi
    for kpf_c in kubeadm kubelet kubectl; do
        if ! command -v "$kpf_c" >/dev/null 2>&1; then
            K8S_SKIP_REASON="$kpf_c not found in PATH, image lacks the kubernetes packages"
            return 1
        fi
    done
    if ! K8S_SOCK=$(k8s_find_socket); then
        K8S_SKIP_REASON="no container runtime socket (requested '${K8S_CRI_SOCKET:-auto}', looked for containerd and crio sockets)"
        return 1
    fi
    log_info "container runtime socket: $K8S_SOCK"
    if [ -e "$K8S_MANIFEST_DIR/kube-apiserver.yaml" ] || [ -n "$(k8s_pids_of kube-apiserver)" ]; then
        K8S_SKIP_REASON="a control plane already runs on the DUT ($K8S_MANIFEST_DIR/kube-apiserver.yaml or a kube-apiserver process), not tearing it down"
        return 1
    fi
    for kpf_f in /etc/kubernetes/kubelet.conf /var/lib/kubelet/config.yaml; do
        if [ -e "$kpf_f" ]; then
            K8S_SKIP_REASON="$kpf_f exists, the DUT is already a kubelet node (possibly joined to another cluster), not resetting it"
            return 1
        fi
    done
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet kubelet 2>/dev/null; then
        K8S_KUBELET_WAS_ACTIVE=1
    fi
    if [ -n "$K8S_IMAGE_TAR" ]; then
        if ! k8s_import_tar "$K8S_IMAGE_TAR"; then
            K8S_SKIP_REASON="control plane image tar '$K8S_IMAGE_TAR' missing or ctr import failed"
            return 1
        fi
    fi
    if [ -n "$K8S_TEST_IMAGE_TAR" ]; then
        if ! k8s_import_tar "$K8S_TEST_IMAGE_TAR"; then
            K8S_SKIP_REASON="test image tar '$K8S_TEST_IMAGE_TAR' missing or ctr import failed"
            return 1
        fi
    fi
    if ! k8s_images_ready; then
        return 1
    fi
    if ! k8s_image_present "$K8S_TEST_IMAGE"; then
        K8S_SKIP_REASON="test image $K8S_TEST_IMAGE is not in the runtime and no --test-image-tar provided it"
        return 1
    fi
    if ! k8s_cni_available; then
        return 1
    fi
    return 0
}

# k8s_images_ready
# Every image of kubeadm config images list is present, pulled from
# --image-repository when given, else K8S_SKIP_REASON names what is missing.
k8s_images_ready() {
    kir_args=""
    if [ -n "$K8S_IMAGE_REPOSITORY" ]; then
        kir_args="--image-repository $K8S_IMAGE_REPOSITORY"
    fi
    # shellcheck disable=SC2086
    kir_list=$(run_with_timeout 60 kubeadm config images list $kir_args 2>/dev/null) || kir_list=""
    if [ -z "$kir_list" ]; then
        K8S_SKIP_REASON="kubeadm config images list printed nothing, control plane images unknown"
        return 1
    fi
    kir_missing=""
    for kir_i in $kir_list; do
        if k8s_image_present "$kir_i"; then
            log_info "image present: $kir_i"
        else
            kir_missing="$kir_missing $kir_i"
        fi
    done
    if [ -z "$kir_missing" ]; then
        return 0
    fi
    if [ -z "$K8S_IMAGE_REPOSITORY" ]; then
        K8S_SKIP_REASON="control plane images missing and no preload tar or repository given:$kir_missing"
        return 1
    fi
    mkdir -p "$K8S_OUT_DIR"
    K8S_IMG_CACHE_OK=0
    log_info "cmd: kubeadm config images pull $kir_args --cri-socket unix://$K8S_SOCK"
    # shellcheck disable=SC2086
    if ! run_with_timeout 600 kubeadm config images pull $kir_args --cri-socket "unix://$K8S_SOCK" >"$K8S_OUT_DIR/images-pull.log" 2>&1; then
        tail -n 20 "$K8S_OUT_DIR/images-pull.log"
        K8S_SKIP_REASON="control plane images unreachable at $K8S_IMAGE_REPOSITORY and no preload tar, missing:$kir_missing"
        return 1
    fi
    return 0
}

# k8s_cni_available
# A CNI config already exists, or bridge and host-local plugins are present
# so that a test conflist can be written.
k8s_cni_available() {
    K8S_CNI_BIN=""
    for kca_d in /opt/cni/bin /usr/libexec/cni /usr/lib/cni /usr/libexec/cni/bin; do
        if [ -x "$kca_d/bridge" ] && [ -x "$kca_d/host-local" ]; then
            K8S_CNI_BIN=$kca_d
            break
        fi
    done
    if [ -n "$(ls "$K8S_CNI_CONF_DIR"/*.conf "$K8S_CNI_CONF_DIR"/*.conflist 2>/dev/null)" ]; then
        log_info "CNI config already in $K8S_CNI_CONF_DIR, using it"
        K8S_CNI_PRESENT=1
        return 0
    fi
    K8S_CNI_PRESENT=0
    if [ -z "$K8S_CNI_BIN" ]; then
        K8S_SKIP_REASON="no CNI config in $K8S_CNI_CONF_DIR and no bridge/host-local plugins under /opt/cni/bin, /usr/libexec/cni or /usr/lib/cni"
        return 1
    fi
    log_info "CNI plugins in $K8S_CNI_BIN"
    return 0
}

# k8s_node_prepare
# Save then change swap and sysctls the kubelet needs, write the CNI config.
k8s_node_prepare() {
    k8s_iptables_baseline
    K8S_SWAP_LIST=$(awk 'NR>1 {print $1}' /proc/swaps 2>/dev/null)
    if [ -n "$K8S_SWAP_LIST" ]; then
        log_info "swap on ($K8S_SWAP_LIST), running swapoff -a"
        swapoff -a || log_warn "swapoff -a failed"
    fi
    if command -v modprobe >/dev/null 2>&1; then
        modprobe br_netfilter 2>/dev/null || true
    fi
    for knp_k in net.ipv4.ip_forward net.bridge.bridge-nf-call-iptables; do
        knp_p=/proc/sys/$(printf '%s' "$knp_k" | tr . /)
        [ -w "$knp_p" ] || continue
        knp_old=$(cat "$knp_p")
        K8S_SYSCTL_SAVED="$K8S_SYSCTL_SAVED $knp_p=$knp_old"
        printf '1\n' >"$knp_p" || log_warn "could not set $knp_k"
        log_info "sysctl $knp_k: $knp_old -> $(cat "$knp_p")"
    done
    if [ "$K8S_CNI_PRESENT" = 0 ]; then
        mkdir -p "$K8S_CNI_CONF_DIR" || return 1
        cat >"$K8S_CNI_CONF_DIR/$K8S_CNI_CONF_NAME" <<CNI
{
  "cniVersion": "1.0.0",
  "name": "testkit-k8s",
  "plugins": [
    {
      "type": "bridge",
      "bridge": "$K8S_CNI_BRIDGE",
      "isGateway": true,
      "ipMasq": true,
      "ipam": { "type": "host-local", "subnet": "$K8S_POD_CIDR" }
    }
  ]
}
CNI
        K8S_CNI_CREATED=1
        log_info "wrote CNI config $K8S_CNI_CONF_DIR/$K8S_CNI_CONF_NAME (subnet $K8S_POD_CIDR, plugins in $K8S_CNI_BIN)"
    fi
    return 0
}

# k8s_node_restore
# Undo k8s_node_prepare: CNI config and bridge, sysctls, swap.
k8s_node_restore() {
    if [ "$K8S_CNI_CREATED" = 1 ]; then
        rm -f "${K8S_CNI_CONF_DIR:?}/${K8S_CNI_CONF_NAME:?}"
        K8S_CNI_CREATED=0
        log_info "removed CNI config $K8S_CNI_CONF_NAME"
    fi
    if command -v ip >/dev/null 2>&1; then
        ip link delete "$K8S_CNI_BRIDGE" 2>/dev/null || true
    fi
    for knr_e in $K8S_SYSCTL_SAVED; do
        knr_p=${knr_e%%=*}
        knr_v=${knr_e#*=}
        if printf '%s\n' "$knr_v" >"$knr_p" 2>/dev/null; then
            log_info "sysctl restore $knr_p=$knr_v"
        else
            log_warn "could not restore $knr_p"
        fi
    done
    K8S_SYSCTL_SAVED=""
    for knr_s in $K8S_SWAP_LIST; do
        if swapon "$knr_s" 2>/dev/null; then
            log_info "swap restored: $knr_s"
        else
            log_warn "swapon $knr_s failed"
        fi
    done
    K8S_SWAP_LIST=""
}

# k8s_cleanup_iptables
# Drop the KUBE-*, CNI-* and tkcni0 lines that were not in the ruleset saved
# by k8s_iptables_baseline, so rules of other workloads stay.
k8s_iptables_norm() {
    sed -e 's/\[[0-9]*:[0-9]*\]//' -e '/^#/d'
}

# k8s_iptables_baseline
k8s_iptables_baseline() {
    K8S_IPT_BASE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/k8s-ipt.XXXXXX" 2>/dev/null) || K8S_IPT_BASE_DIR=""
    [ -n "$K8S_IPT_BASE_DIR" ] || return 0
    for kib_t in iptables ip6tables; do
        command -v "${kib_t}-save" >/dev/null 2>&1 || continue
        "${kib_t}-save" 2>/dev/null | k8s_iptables_norm >"$K8S_IPT_BASE_DIR/$kib_t.base"
    done
}

k8s_cleanup_iptables() {
    for kci_t in iptables ip6tables; do
        command -v "${kci_t}-save" >/dev/null 2>&1 || continue
        command -v "${kci_t}-restore" >/dev/null 2>&1 || continue
        kci_base="${K8S_IPT_BASE_DIR:-/nonexistent}/$kci_t.base"
        if [ ! -f "$kci_base" ]; then
            : >"${TMPDIR:-/tmp}/k8s-empty.$$"
            kci_base="${TMPDIR:-/tmp}/k8s-empty.$$"
        fi
        "${kci_t}-save" >"${TMPDIR:-/tmp}/k8s-cur.$$" 2>/dev/null
        kci_n=$(k8s_iptables_norm <"${TMPDIR:-/tmp}/k8s-cur.$$" | grep -v -x -F -f "$kci_base" | grep -c -E 'KUBE-|CNI-|tkcni0')
        if [ "${kci_n:-0}" -eq 0 ]; then
            rm -f "${TMPDIR:-/tmp}/k8s-cur.$$" "${TMPDIR:-/tmp}/k8s-empty.$$"
            continue
        fi
        if awk -v base="$kci_base" 'BEGIN {while ((getline l < base) > 0) b[l]=1} {n=$0; gsub(/\[[0-9]+:[0-9]+\]/, "", n); if (n ~ /KUBE-|CNI-|tkcni0/ && !(n in b)) next; print}' "${TMPDIR:-/tmp}/k8s-cur.$$" | "${kci_t}-restore"; then
            log_info "$kci_t: removed $kci_n KUBE-/CNI- line(s)"
        else
            log_warn "$kci_t cleanup failed"
        fi
        rm -f "${TMPDIR:-/tmp}/k8s-cur.$$" "${TMPDIR:-/tmp}/k8s-empty.$$"
    done
    [ -z "${K8S_IPT_BASE_DIR:-}" ] || rm -rf "$K8S_IPT_BASE_DIR"
    K8S_IPT_BASE_DIR=""
}

# k8s_wait_for <timeout-s> <label> <command...>
# Poll the command every 2 s on the monotonic clock. Sets K8S_WAIT_MS.
k8s_wait_for() {
    kwf_to=$1
    kwf_label=$2
    shift 2
    kwf_t0=$(get_monotonic_ms)
    while :; do
        if "$@" >/dev/null 2>&1; then
            K8S_WAIT_MS=$(($(get_monotonic_ms) - kwf_t0))
            log_info "$kwf_label: ready after ${K8S_WAIT_MS}ms"
            return 0
        fi
        K8S_WAIT_MS=$(($(get_monotonic_ms) - kwf_t0))
        if [ "$K8S_WAIT_MS" -ge $((kwf_to * 1000)) ]; then
            log_info "$kwf_label: not ready after ${K8S_WAIT_MS}ms (timeout ${kwf_to}s)"
            return 1
        fi
        sleep "${K8S_POLL_S:-2}"
    done
}

k8s_node_name_probe() {
    knn=$(k8s_kc get nodes -o 'jsonpath={.items[0].metadata.name}' 2>/dev/null) || return 1
    [ -n "$knn" ]
}

# k8s_wait_node_name
# Wait for the node to register and set K8S_NODE.
k8s_wait_node_name() {
    k8s_wait_for "$K8S_WAIT_TIMEOUT" "node registration" k8s_node_name_probe || return 1
    K8S_NODE=$(k8s_kc get nodes -o 'jsonpath={.items[0].metadata.name}' 2>/dev/null)
    [ -n "$K8S_NODE" ]
}

# k8s_bringup
# kubeadm init, kubeconfig, untaint. Returns 0 or 1 with K8S_FAIL_REASON.
# K8S_INIT_MS holds the kubeadm init duration.
k8s_bringup() {
    K8S_FAIL_REASON=""
    mkdir -p "$K8S_OUT_DIR"
    K8S_TOUCHED=1
    if ! k8s_node_prepare; then
        K8S_FAIL_REASON="could not prepare the node (CNI config dir $K8S_CNI_CONF_DIR)"
        return 1
    fi
    kbu_args="--pod-network-cidr=$K8S_POD_CIDR --cri-socket=unix://$K8S_SOCK"
    if [ -n "$K8S_IMAGE_REPOSITORY" ]; then
        kbu_args="$kbu_args --image-repository=$K8S_IMAGE_REPOSITORY"
    fi
    if [ -n "$K8S_IGNORE_PREFLIGHT" ]; then
        kbu_args="$kbu_args --ignore-preflight-errors=$K8S_IGNORE_PREFLIGHT"
    fi
    log_info "cmd: kubeadm init $kbu_args (timeout ${K8S_INIT_TIMEOUT}s)"
    kbu_t0=$(get_monotonic_ms)
    # shellcheck disable=SC2086
    run_with_timeout "$K8S_INIT_TIMEOUT" kubeadm init $kbu_args >"$K8S_OUT_DIR/kubeadm-init.log" 2>&1
    kbu_rc=$?
    K8S_INIT_MS=$(($(get_monotonic_ms) - kbu_t0))
    if [ "$kbu_rc" -ne 0 ]; then
        log_info "kubeadm init output tail (full log $K8S_OUT_DIR/kubeadm-init.log):"
        tail -n 60 "$K8S_OUT_DIR/kubeadm-init.log"
        K8S_FAIL_REASON="kubeadm init exited $kbu_rc after ${K8S_INIT_MS}ms (timeout ${K8S_INIT_TIMEOUT}s)"
        return 1
    fi
    log_info "kubeadm init OK in ${K8S_INIT_MS}ms, output tail:"
    tail -n 8 "$K8S_OUT_DIR/kubeadm-init.log"
    if ! k8s_wait_node_name; then
        K8S_FAIL_REASON="no node registered within ${K8S_WAIT_TIMEOUT}s"
        return 1
    fi
    log_info "cmd: kubectl taint nodes $K8S_NODE node-role.kubernetes.io/control-plane-"
    k8s_kc taint nodes "$K8S_NODE" node-role.kubernetes.io/control-plane- 2>&1 | sed 's/^/  /'
    if k8s_kc get node "$K8S_NODE" -o 'jsonpath={.spec.taints[*].key}' 2>/dev/null | grep -q 'node-role.kubernetes.io/control-plane'; then
        K8S_FAIL_REASON="control-plane taint still on node $K8S_NODE after untaint"
        return 1
    fi
    return 0
}

# k8s_component_running <component>
# Pods labelled component=<c> exist, all Running with every container ready.
k8s_component_running() {
    kcr_ph=$(k8s_kc -n kube-system get pods -l "component=$1" -o 'jsonpath={.items[*].status.phase}' 2>/dev/null) || return 1
    [ -n "$kcr_ph" ] || return 1
    for kcr_w in $kcr_ph; do
        [ "$kcr_w" = Running ] || return 1
    done
    kcr_rd=$(k8s_kc -n kube-system get pods -l "component=$1" -o 'jsonpath={.items[*].status.containerStatuses[*].ready}' 2>/dev/null) || return 1
    [ -n "$kcr_rd" ] || return 1
    for kcr_w in $kcr_rd; do
        [ "$kcr_w" = true ] || return 1
    done
    return 0
}

# k8s_all_components_running
k8s_all_components_running() {
    for kac_c in $K8S_COMPONENTS; do
        k8s_component_running "$kac_c" || return 1
    done
    return 0
}

# k8s_node_ready
k8s_node_ready() {
    knr_st=$(k8s_kc get nodes -o 'jsonpath={.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null) || return 1
    [ "$knr_st" = True ]
}

# k8s_pod_phase <name>
k8s_pod_phase() {
    k8s_kc get pod "$1" -o 'jsonpath={.status.phase}' 2>/dev/null
}

k8s_pod_is_running() {
    [ "$(k8s_pod_phase "$1")" = Running ]
}

# k8s_run_pod <name> <marker> [exit-code]
# Create a pod from the local test image that logs <marker> then sleeps, or
# exits with [exit-code] after logging. Retries while the default service
# account is not yet created.
k8s_run_pod() {
    krp_name=$1
    krp_marker=$2
    krp_script="echo $krp_marker; sleep 3600"
    if [ -n "${3:-}" ]; then
        krp_script="echo $krp_marker; exit $3"
    fi
    krp_t0=$(get_monotonic_seconds)
    while :; do
        krp_out=$(k8s_kc run "$krp_name" --image="$K8S_TEST_IMAGE" --image-pull-policy=Never --restart=Never --command -- sh -c "$krp_script" 2>&1)
        krp_rc=$?
        if [ "$krp_rc" -eq 0 ]; then
            log_info "kubectl run $krp_name image=$K8S_TEST_IMAGE marker=$krp_marker: $krp_out"
            return 0
        fi
        case "$krp_out" in
            *serviceaccount*|*"service account"*) ;;
            *)
                log_info "kubectl run $krp_name failed ($krp_rc): $krp_out"
                return 1
                ;;
        esac
        if [ $(($(get_monotonic_seconds) - krp_t0)) -ge 90 ]; then
            log_info "kubectl run $krp_name: default service account never appeared: $krp_out"
            return 1
        fi
        sleep 2
    done
}

# k8s_pod_logs_have <name> <marker>
k8s_pod_logs_have() {
    k8s_kc logs "$1" 2>/dev/null | grep -q -x -e "$2"
}

# k8s_diag
# Print the evidence of a failed step to the console, bounded.
k8s_diag() {
    log_info "---- kubernetes diagnostics ----"
    k8s_kc get nodes -o wide 2>&1 | head -n 10
    k8s_kc get pods -A -o wide 2>&1 | head -n 30
    k8s_kc describe node 2>&1 | grep -E -A12 'Conditions:|Taints:' | head -n 30
    if command -v journalctl >/dev/null 2>&1; then
        log_info "kubelet journal tail:"
        journalctl -u kubelet --no-pager -n 40 2>&1 | cut -c1-240
    fi
    if command -v crictl >/dev/null 2>&1; then
        crictl --runtime-endpoint "unix://$K8S_SOCK" ps -a 2>&1 | head -n 20
    fi
    log_info "---- end diagnostics ----"
}

# k8s_port_listening <port>
# Return 0 when a TCP socket listens on the port (IPv4 or IPv6, /proc/net).
k8s_port_listening() {
    kpl_hex=$(printf '%04X' "$1")
    awk -v p=":$kpl_hex" '$4 == "0A" && substr($2, length($2) - 4) == p {f=1} END {exit !f}' \
        /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

# k8s_teardown
# kubeadm reset -f, CNI config, iptables, sysctl and swap restore, then verify
# nothing of the control plane is left. Idempotent. Returns 1 with
# K8S_FAIL_REASON when leftovers remain.
k8s_teardown() {
    K8S_FAIL_REASON=""
    if [ "$K8S_TOUCHED" != 1 ]; then
        return 0
    fi
    mkdir -p "$K8S_OUT_DIR"
    kt_t0=$(get_monotonic_ms)
    log_info "cmd: kubeadm reset -f --cri-socket unix://$K8S_SOCK"
    if run_with_timeout 300 kubeadm reset -f --cri-socket "unix://$K8S_SOCK" >"$K8S_OUT_DIR/kubeadm-reset.log" 2>&1; then
        K8S_RESET_MS=$(($(get_monotonic_ms) - kt_t0))
        log_info "kubeadm reset OK in ${K8S_RESET_MS}ms"
    else
        log_info "kubeadm reset failed, output tail:"
        tail -n 30 "$K8S_OUT_DIR/kubeadm-reset.log"
        K8S_FAIL_REASON="kubeadm reset -f failed"
    fi
    k8s_cleanup_iptables
    k8s_node_restore
    if command -v systemctl >/dev/null 2>&1; then
        if [ "$K8S_KUBELET_WAS_ACTIVE" = 0 ]; then
            systemctl stop kubelet 2>/dev/null || true
        else
            log_info "kubelet was active before the run, restarting it"
            systemctl start kubelet 2>/dev/null || log_warn "kubelet restart failed"
        fi
    fi
    K8S_TOUCHED=0
    kt_left=""
    for kt_c in $K8S_COMPONENTS; do
        if [ -n "$(k8s_pids_of "$kt_c")" ]; then
            kt_left="$kt_left process:$kt_c"
        fi
    done
    for kt_f in "$K8S_MANIFEST_DIR"/*.yaml /var/lib/etcd/member; do
        if [ -e "$kt_f" ]; then
            kt_left="$kt_left $kt_f"
        fi
    done
    if [ -n "$kt_left" ]; then
        log_info "leftovers after reset:$kt_left"
        K8S_FAIL_REASON="reset left control plane state behind:$kt_left"
        return 1
    fi
    log_info "reset verified: no control plane process, static pod manifest or etcd data left"
    [ -z "$K8S_FAIL_REASON" ]
}

# k8s_stats <label> <unit> <values...>
# Print median/min/max of integer samples and set K8S_MEDIAN, K8S_MIN, K8S_MAX.
k8s_stats() {
    ks_label=$1
    ks_unit=$2
    shift 2
    ks_sorted=$(printf '%s\n' "$@" | sort -n)
    K8S_MIN=$(printf '%s\n' "$ks_sorted" | head -n 1)
    K8S_MAX=$(printf '%s\n' "$ks_sorted" | tail -n 1)
    K8S_MEDIAN=$(printf '%s\n' "$ks_sorted" | awk '{a[NR]=$1} END {if (NR%2) print a[(NR+1)/2]; else print int((a[NR/2]+a[NR/2+1])/2)}')
    log_info "$ks_label: n=$# median=$K8S_MEDIAN$ks_unit min=$K8S_MIN$ks_unit max=$K8S_MAX$ks_unit samples=$*"
}

# k8s_fault_begin
# Take the kernel log line count that the run's faults are counted from.
k8s_fault_begin() {
    K8S_DMESG_BASE=$(dmesg 2>/dev/null | tail -n 1)
}

# k8s_fault_end <out-dir>
# Report kernel fault blocks raised since k8s_fault_begin by the networking
# and container paths the control plane drives (FF01: module filtered,
# baseline taken at the start). Returns 1 on an attributed fault.
k8s_fault_end() {
    kfe_dir=$1
    mkdir -p "$kfe_dir"
    if ! dmesg >"$kfe_dir/dmesg-full.log" 2>/dev/null; then
        log_warn "dmesg unreadable, kernel fault scan not possible"
        return 0
    fi
    # Start after the last line seen at k8s_fault_begin (robust to ring
    # buffer wrap); the whole buffer when that line has been overwritten.
    awk -v base="${K8S_DMESG_BASE:-}" '{l[NR]=$0} END {s=1; if (base != "") for (i=NR; i>=1; i--) if (l[i]==base) {s=i+1; break} for (i=s; i<=NR; i++) print l[i]}' "$kfe_dir/dmesg-full.log" >"$kfe_dir/dmesg-run.log"
    if kernel_fault_report "$kfe_dir/dmesg-run.log" 'veth|bridge|br_netfilter|overlayfs|overlay|nf_conntrack|nf_tables|ip_tables|cgroup|runc|containerd' "$kfe_dir" "the Kubernetes control plane run"; then
        return 1
    fi
    return 0
}

# k8s_clock_prepare
# kubeadm issues certificates from the wall clock: make sure it is sane and
# synchronised once before the first init (FF19). Durations use the monotonic
# clock.
k8s_clock_prepare() {
    ensure_reasonable_clock || log_warn "system clock still looks invalid"
    wait_for_time_sync || log_warn "time sync not confirmed, certificates use the current clock"
}

# k8s_bringup_verified
# k8s_bringup, then every control plane component Running and the node Ready,
# recording one PASS or FAIL per step. Returns 1 after the first FAIL with the
# diagnostics printed. K8S_COMPONENTS_MS and K8S_NODE_READY_MS hold the waits.
k8s_bringup_verified() {
    K8S_COMPONENTS_MS=0
    if ! k8s_bringup; then
        test_result_record FAIL "$K8S_FAIL_REASON"
        k8s_diag
        return 1
    fi
    test_result_record PASS "kubeadm init OK in ${K8S_INIT_MS}ms (pod CIDR $K8S_POD_CIDR, runtime $K8S_SOCK), node $K8S_NODE untainted"
    for kbv_c in $K8S_COMPONENTS; do
        if k8s_wait_for "$K8S_WAIT_TIMEOUT" "$kbv_c pod" k8s_component_running "$kbv_c"; then
            K8S_COMPONENTS_MS=$((K8S_COMPONENTS_MS + K8S_WAIT_MS))
            test_result_record PASS "$kbv_c pod Running and ready"
        else
            test_result_record FAIL "$kbv_c pod not Running and ready within ${K8S_WAIT_TIMEOUT}s"
            k8s_diag
            return 1
        fi
    done
    if k8s_wait_for "$K8S_WAIT_TIMEOUT" "node $K8S_NODE Ready" k8s_node_ready; then
        K8S_NODE_READY_MS=$K8S_WAIT_MS
        test_result_record PASS "node $K8S_NODE Ready (CNI config $K8S_CNI_CONF_DIR)"
    else
        test_result_record FAIL "node $K8S_NODE not Ready within ${K8S_WAIT_TIMEOUT}s (CNI plugins, kubelet or runtime)"
        k8s_diag
        return 1
    fi
    return 0
}

# k8s_teardown_record
# k8s_teardown with its outcome recorded as one PASS or FAIL.
k8s_teardown_record() {
    if k8s_teardown; then
        test_result_record PASS "kubeadm reset -f clean, CNI config, iptables rules, sysctls and swap restored (${K8S_RESET_MS}ms)"
        return 0
    fi
    test_result_record FAIL "$K8S_FAIL_REASON"
    return 1
}
