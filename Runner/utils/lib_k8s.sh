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
K8S_RESTORE_FAILED=""
K8S_IPT_BASE_DIR=""
K8S_BRNF_LOADED=0
K8S_BRNF_DEPS_BEFORE=""
K8S_SYSCTL_ABSENT=""
# Tunables kubelet (setupKernelTunables) and kube-proxy (conntrack, route_localnet)
# rewrite on their own; saved before kubeadm init and restored by k8s_node_restore.
K8S_SYSCTL_KEEP="vm.overcommit_memory vm.panic_on_oom kernel.panic kernel.panic_on_oops kernel.keys.root_maxkeys kernel.keys.root_maxbytes net.ipv4.conf.all.route_localnet net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_tcp_timeout_established net.netfilter.nf_conntrack_tcp_timeout_close_wait"
K8S_KUBELET_WAS_ACTIVE=0
K8S_CLOCK_READY=0
K8S_SA_MS=0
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
K8S_VERSION=""
K8S_NET_RC=""
K8S_LOCAL_IMAGES=""
K8S_BUILD_SKIP=0
# Pull errors that mean the registry could not be reached at all.
# Lines about the local runtime socket (dial unix) never count.
K8S_UNREACHABLE_RE='dial tcp|no such host|i/o timeout|network is unreachable|TLS handshake timeout|server misbehaving|Temporary failure in name resolution|no route to host'
# Last snapshot taken by k8s_restarts_snapshot.
K8S_RESTARTS=""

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
    : "${K8S_KUBERNETES_VERSION:=}"
    : "${K8S_PULL_TIMEOUT:=900}"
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
  --kubernetes-version V   control plane release, used as given (default: the
                           upstream release of kubeadm version, a distro suffix
                           such as -15+abc or -15.0 stripped)
  --pull-timeout S         bound for pulling the control plane images (default 900)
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
        --kubernetes-version) K8S_KUBERNETES_VERSION="$2" ;;
        --pull-timeout) K8S_PULL_TIMEOUT="$2" ;;
        *) return 1 ;;
    esac
    return 0
}

# k8s_validate_common
# Print the first invalid common value and return 1.
k8s_validate_common() {
    for kvc_pair in "wait-timeout:$K8S_WAIT_TIMEOUT" "init-timeout:$K8S_INIT_TIMEOUT" "pull-timeout:$K8S_PULL_TIMEOUT"; do
        kvc_name=${kvc_pair%%:*}
        kvc_val=${kvc_pair#*:}
        case "$kvc_val" in
            ''|*[!0-9]*|0*|??????????*)
                echo "--$kvc_name must be a positive integer below 10^9 without leading zeros, got '$kvc_val'"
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
    if [ -n "$K8S_KUBERNETES_VERSION" ] &&
       ! printf '%s\n' "$K8S_KUBERNETES_VERSION" | grep -Eqx 'v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?(\+[0-9A-Za-z.-]+)?'; then
        echo "--kubernetes-version must look like v1.N.M[-suffix], got '$K8S_KUBERNETES_VERSION'"
        return 1
    fi
    return 0
}

# k8s_upstream_version <version>
# Print the upstream release a kubeadm version string maps to: vMAJOR.MINOR.PATCH
# with an upstream pre-release (-alpha.N, -beta.N, -rc.N) kept and any distro
# or git suffix (-15+9fe0cc3bae7f7b-dirty, -15.0, .123+sha after a
# pre-release) dropped. A Yocto build from a
# git checkout reports such a suffix, which has no tag on the registry.
k8s_upstream_version() {
    printf '%s\n' "$1" | sed -n -E 's/^v?([0-9]+\.[0-9]+\.[0-9]+)(-(alpha|beta|rc)\.[0-9]+)?([.+-].*)?$/v\1\2/p' | sed -n '1p' | grep .
}

# k8s_resolve_version
# Set K8S_VERSION: --kubernetes-version as given, else the upstream release of
# the installed kubeadm. Returns 1 with K8S_FAIL_REASON when neither gives a
# version the registry can have.
k8s_resolve_version() {
    if [ -n "$K8S_KUBERNETES_VERSION" ]; then
        K8S_VERSION=$K8S_KUBERNETES_VERSION
        log_info "control plane version: $K8S_VERSION (--kubernetes-version, used as given)"
        return 0
    fi
    krv_raw=$(run_with_timeout 30 kubeadm version -o short 2>/dev/null) || krv_raw=""
    if ! K8S_VERSION=$(k8s_upstream_version "$krv_raw"); then
        K8S_VERSION=""
        K8S_FAIL_REASON="cannot derive the control plane version: kubeadm version -o short gave '$krv_raw', no vMAJOR.MINOR.PATCH, and no --kubernetes-version was given"
        return 1
    fi
    # An -alpha.0/-beta.0/-rc.0 tag marks a branch point, never a published
    # release: a build past vX.Y.Z-rc.0 with Z > 0 is ahead of vX.Y.(Z-1).
    case "$K8S_VERSION" in
        *-alpha.0|*-beta.0|*-rc.0)
            krv_base=${K8S_VERSION%%-*}
            krv_patch=${krv_base##*.}
            if [ "$krv_patch" -gt 0 ]; then
                K8S_VERSION="${krv_base%.*}.$((krv_patch - 1))"
                log_info "kubeadm '$krv_raw' is past an unpublished ${krv_base}-*.0 tag, using the previous release $K8S_VERSION"
            else
                K8S_FAIL_REASON="kubeadm reports a development version '$krv_raw' ($K8S_VERSION): the registry publishes no images for it and no earlier release can be derived, pass --kubernetes-version"
                K8S_VERSION=""
                return 1
            fi
            ;;
    esac
    log_info "control plane version: $K8S_VERSION (kubeadm version -o short '$krv_raw', distro suffix stripped)"
    return 0
}

# k8s_kc <kubectl args>
k8s_kc() {
    KUBECONFIG="$K8S_KUBECONFIG" kubectl --request-timeout=15s "$@"
}

# k8s_kc_log <kubectl args...>
# Print the rerunnable command line k8s_kc runs for these arguments. Call it
# on its own line before a captured $(k8s_kc ...), so the line reaches the
# console and not the capture.
k8s_kc_log() {
    log_info "cmd: KUBECONFIG=$K8S_KUBECONFIG kubectl --request-timeout=15s $*"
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
    K8S_FAIL_REASON=""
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
    if ! k8s_cni_available; then
        return 1
    fi
    k8s_images_ready
    kpf_rc=$?
    if [ "$kpf_rc" -ne 0 ]; then
        return "$kpf_rc"
    fi
    if ! k8s_image_present "$K8S_TEST_IMAGE"; then
        log_info "test image $K8S_TEST_IMAGE is not in the runtime, building one from the DUT busybox"
        if ! k8s_build_test_image; then
            if [ "$K8S_BUILD_SKIP" = 1 ]; then
                K8S_SKIP_REASON="test image $K8S_TEST_IMAGE is not in the runtime, no --test-image-tar provided it, and it cannot be built locally: $K8S_BUILD_WHY"
                return 1
            fi
            K8S_FAIL_REASON="test image $K8S_TEST_IMAGE is not in the runtime and the local busybox image build failed: $K8S_BUILD_WHY"
            return 2
        fi
    fi
    return 0
}

# k8s_preflight_finish
# k8s_preflight, finishing the suite with SKIP (K8S_SKIP_REASON) or FAIL
# (K8S_FAIL_REASON) when it cannot run.
k8s_preflight_finish() {
    k8s_preflight
    kpff_rc=$?
    case "$kpff_rc" in
        0) return 0 ;;
        2) test_result_finish FAIL "$K8S_FAIL_REASON" ;;
        *) test_result_finish SKIP "$K8S_SKIP_REASON" ;;
    esac
}

# k8s_stage_file <root> <path>
# Copy one DUT file to the same path under <root>; a symlink path becomes a
# symlink to its real file, which is copied once.
k8s_stage_file() {
    ksf_real=$(readlink -f "$2" 2>/dev/null) || ksf_real=$2
    if [ ! -e "$1$ksf_real" ]; then
        mkdir -p "$1$(dirname "$ksf_real")" && cp -L "$ksf_real" "$1$ksf_real" || return 1
    fi
    if [ "$ksf_real" != "$2" ] && [ ! -e "$1$2" ] && [ ! -L "$1$2" ]; then
        mkdir -p "$1$(dirname "$2")" && ln -s "$ksf_real" "$1$2" || return 1
    fi
    return 0
}

# k8s_busybox_rootfs <dir>
# Stage the DUT busybox with the shared objects the loader resolves for it,
# under the names it looks up (ldd, else the dynamic loader's --list, else
# the files a running busybox maps), plus its applet links. The rootfs is
# checked by running its /bin/sh under chroot. Returns 1 with K8S_BUILD_WHY.
k8s_busybox_rootfs() {
    kbr_bb=""
    for kbr_c in busybox busybox.nosuid; do
        kbr_bb=$(command -v "$kbr_c" 2>/dev/null) && break
        kbr_bb=""
    done
    if [ -z "$kbr_bb" ]; then
        K8S_BUILD_WHY="no busybox on the DUT"
        K8S_BUILD_SKIP=1
        return 1
    fi
    kbr_bb=$(readlink -f "$kbr_bb" 2>/dev/null || printf '%s\n' "$kbr_bb")
    if ! mkdir -p "$1/bin" "$1/tmp" "$1/etc" || ! cp -L "$kbr_bb" "$1/bin/busybox"; then
        K8S_BUILD_WHY="cannot stage $kbr_bb in $1"
        return 1
    fi
    chmod 1777 "$1/tmp"
    # The files a running busybox maps: real paths, and the loader to ask.
    # A busybox shell that stops itself stays mapped until it is killed.
    "$kbr_bb" sh -c 'kill -STOP $$' </dev/null >/dev/null 2>&1 &
    kbr_pid=$!
    kbr_maps=""
    kbr_try=0
    while [ -z "$kbr_maps" ] && [ "$kbr_try" -lt 20 ]; do
        # Before the exec the child still maps the calling shell.
        kbr_raw=$(awk 'substr($6, 1, 1) == "/" { print $6 }' "/proc/$kbr_pid/maps" 2>/dev/null | sort -u)
        if printf '%s\n' "$kbr_raw" | grep -q -x -F "$kbr_bb"; then
            kbr_maps=$(printf '%s\n' "$kbr_raw" | grep -v -x -F "$kbr_bb")
            [ -n "$kbr_maps" ] || kbr_maps=" "
        fi
        kbr_try=$((kbr_try + 1))
        [ -n "$kbr_maps" ] || sleep 0.1
    done
    kill -KILL "$kbr_pid" 2>/dev/null
    wait "$kbr_pid" 2>/dev/null
    kbr_how="mapped files"
    kbr_list=""
    if command -v ldd >/dev/null 2>&1; then
        kbr_list=$(ldd "$kbr_bb" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if (substr($i, 1, 1) == "/") print $i }')
        [ -n "$kbr_list" ] && kbr_how="ldd"
    fi
    if [ -z "$kbr_list" ]; then
        for kbr_l in $kbr_maps; do
            case "${kbr_l##*/}" in
                ld-*.so*)
                    kbr_list=$("$kbr_l" --list "$kbr_bb" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if (substr($i, 1, 1) == "/") print $i }')
                    [ -n "$kbr_list" ] && kbr_how="$kbr_l --list"
                    ;;
            esac
        done
    fi
    kbr_staged=""
    for kbr_l in $(printf '%s\n%s\n' "$kbr_list" "$kbr_maps" | sort -u); do
        [ -f "$kbr_l" ] || continue
        case "$kbr_l" in
            */locale/locale-archive) continue ;;
        esac
        if ! k8s_stage_file "$1" "$kbr_l"; then
            K8S_BUILD_WHY="cannot copy $kbr_l into the image rootfs"
            return 1
        fi
        kbr_staged="$kbr_staged $kbr_l"
    done
    for kbr_a in $("$kbr_bb" --list 2>/dev/null); do
        [ "$kbr_a" = busybox ] || ln -sf busybox "$1/bin/$kbr_a"
    done
    [ -e "$1/bin/sh" ] || ln -sf busybox "$1/bin/sh"
    log_info "local image rootfs: $kbr_bb, libraries from $kbr_how:${kbr_staged:- none (static busybox)}"
    if command -v chroot >/dev/null 2>&1; then
        kbr_out=$(run_with_timeout 20 chroot "$1" /bin/sh -c 'echo rootfs-ok' 2>&1 </dev/null)
        if [ "$kbr_out" != rootfs-ok ]; then
            K8S_BUILD_WHY="the staged busybox does not run in its rootfs (chroot $1 /bin/sh: $(printf '%s' "$kbr_out" | sed -n '1p'))"
            return 1
        fi
        log_info "local image rootfs verified: chroot /bin/sh runs"
    fi
    return 0
}

# k8s_build_test_image
# Import a docker-archive image holding the DUT busybox into the k8s.io
# namespace under K8S_TEST_IMAGE (pods use imagePullPolicy Never), no registry
# needed. The image is removed again by k8s_local_images_remove; the staged
# files are removed on every return, import.log stays. Returns 1 with
# K8S_BUILD_WHY, and K8S_BUILD_SKIP=1 when a capability is missing (no
# containerd socket, busybox, ctr, tar or sha256sum, a digest reference)
# rather than a step failing.
k8s_build_test_image() {
    K8S_BUILD_WHY=""
    K8S_BUILD_SKIP=0
    kbt_dir="$K8S_OUT_DIR/test-image"
    k8s_build_test_image_steps
    kbt_rc=$?
    rm -rf "${kbt_dir:?}/rootfs" "${kbt_dir:?}/archive" "${kbt_dir:?}/image.tar"
    return "$kbt_rc"
}

k8s_build_test_image_steps() {
    case "$K8S_SOCK" in
        *containerd*) ;;
        *)
            K8S_BUILD_WHY="the runtime socket $K8S_SOCK is not containerd, a local image cannot be imported with ctr"
            K8S_BUILD_SKIP=1
            return 1
            ;;
    esac
    case "$K8S_TEST_IMAGE" in
        *@*)
            K8S_BUILD_WHY="$K8S_TEST_IMAGE is a digest reference, a local build cannot produce it (preload it with --test-image-tar)"
            K8S_BUILD_SKIP=1
            return 1
            ;;
    esac
    if ! command -v ctr >/dev/null 2>&1; then
        K8S_BUILD_WHY="ctr (containerd client) not found"
        K8S_BUILD_SKIP=1
        return 1
    fi
    for kbt_t in tar sha256sum; do
        if ! command -v "$kbt_t" >/dev/null 2>&1; then
            K8S_BUILD_WHY="$kbt_t not found"
            K8S_BUILD_SKIP=1
            return 1
        fi
    done
    rm -rf "$kbt_dir"
    mkdir -p "$kbt_dir/archive" || { K8S_BUILD_WHY="cannot create $kbt_dir"; return 1; }
    k8s_busybox_rootfs "$kbt_dir/rootfs" || return 1
    tar -C "$kbt_dir/rootfs" -cf "$kbt_dir/archive/layer.tar" . || { K8S_BUILD_WHY="tar of the rootfs failed"; return 1; }
    kbt_ld=$(sha256sum "$kbt_dir/archive/layer.tar" | awk '{print $1}')
    case "$(uname -m)" in
        aarch64|arm64) kbt_arch=arm64 ;;
        x86_64) kbt_arch=amd64 ;;
        armv7*|armv6*|arm) kbt_arch=arm ;;
        *) kbt_arch=$(uname -m) ;;
    esac
    printf '{"architecture":"%s","os":"linux","config":{"Env":["PATH=/bin:/usr/bin:/sbin:/usr/sbin"],"Cmd":["/bin/sh"]},"rootfs":{"type":"layers","diff_ids":["sha256:%s"]}}' \
        "$kbt_arch" "$kbt_ld" >"$kbt_dir/archive/config.json"
    kbt_cd=$(sha256sum "$kbt_dir/archive/config.json" | awk '{print $1}')
    mv "$kbt_dir/archive/config.json" "$kbt_dir/archive/$kbt_cd.json"
    # Normalise like the CRI does: a first component with a dot, a port or
    # localhost is a registry, else docker.io (library/ for one component).
    kbt_ref=$K8S_TEST_IMAGE
    case "$kbt_ref" in
        */*)
            case "${kbt_ref%%/*}" in
                *.*|*:*|localhost) ;;
                *) kbt_ref="docker.io/$kbt_ref" ;;
            esac
            ;;
        *) kbt_ref="docker.io/library/$kbt_ref" ;;
    esac
    case "${kbt_ref##*/}" in
        *:*) ;;
        *) kbt_ref="$kbt_ref:latest" ;;
    esac
    printf '[{"Config":"%s.json","RepoTags":["%s"],"Layers":["layer.tar"]}]' "$kbt_cd" "$kbt_ref" >"$kbt_dir/archive/manifest.json"
    tar -C "$kbt_dir/archive" -cf "$kbt_dir/image.tar" manifest.json "$kbt_cd.json" layer.tar || { K8S_BUILD_WHY="tar of the image archive failed"; return 1; }
    log_info "cmd: ctr --address $K8S_SOCK -n k8s.io images import $kbt_dir/image.tar ($kbt_ref, layer sha256:$kbt_ld)"
    K8S_IMG_CACHE_OK=0
    # Recorded first, so an interrupted import is removed on exit too.
    K8S_LOCAL_IMAGES="$K8S_LOCAL_IMAGES $kbt_ref"
    if ! run_with_timeout 300 ctr --address "$K8S_SOCK" -n k8s.io images import "$kbt_dir/image.tar" >"$kbt_dir/import.log" 2>&1; then
        sed -n '1,10p' "$kbt_dir/import.log"
        K8S_BUILD_WHY="ctr images import failed: $(sed -n '1p' "$kbt_dir/import.log")"
        return 1
    fi
    if ! k8s_image_present "$K8S_TEST_IMAGE"; then
        K8S_BUILD_WHY="ctr import returned 0 but $K8S_TEST_IMAGE is still not listed by the runtime"
        return 1
    fi
    log_info "test image $kbt_ref built from the DUT busybox and imported"
    return 0
}

# k8s_local_images_remove
# Remove the images k8s_build_test_image imported. Call once on exit.
k8s_local_images_remove() {
    if [ -n "${K8S_OUT_DIR:-}" ]; then
        rm -rf "$K8S_OUT_DIR/test-image/rootfs" "$K8S_OUT_DIR/test-image/archive" "$K8S_OUT_DIR/test-image/image.tar"
    fi
    for klr_r in $K8S_LOCAL_IMAGES; do
        if run_with_timeout 60 ctr --address "$K8S_SOCK" -n k8s.io images rm "$klr_r" >/dev/null 2>&1; then
            log_info "removed local image $klr_r"
        else
            log_warn "could not remove local image $klr_r"
        fi
    done
    K8S_LOCAL_IMAGES=""
}

# k8s_network_probe
# Print the uplink and reachability (functestlib check_network_status) once
# and keep its status in K8S_NET_RC: 0 reachable, 2 IPv4 uplink but the probe
# host did not answer, 1 no usable uplink.
k8s_network_probe() {
    if [ -n "$K8S_NET_RC" ]; then
        return "$K8S_NET_RC"
    fi
    check_network_status
    K8S_NET_RC=$?
    return "$K8S_NET_RC"
}

# k8s_shipped_binaries
# One line naming which control plane binaries the image ships (kubernetes-misc
# installs the kubernetes build output; etcd is not part of it).
k8s_shipped_binaries() {
    ksb_have=""
    ksb_miss=""
    for ksb_b in kube-apiserver kube-controller-manager kube-scheduler kube-proxy etcd; do
        if command -v "$ksb_b" >/dev/null 2>&1; then
            ksb_have="$ksb_have $ksb_b"
        else
            ksb_miss="$ksb_miss $ksb_b"
        fi
    done
    printf 'binaries on the image:%s; absent:%s\n' "${ksb_have:- none}" "${ksb_miss:- none}"
}

# k8s_default_preload_present
# A preload tagged with the version kubeadm lists by default (its own build
# version) is used as it is: returns 0 with K8S_VERSION cleared (no
# --kubernetes-version) when every image of the unpinned list is present.
k8s_default_preload_present() {
    kdp_list=$(run_with_timeout 60 kubeadm config images list ${K8S_IMAGE_REPOSITORY:+--image-repository "$K8S_IMAGE_REPOSITORY"} 2>/dev/null) || kdp_list=""
    [ -n "$kdp_list" ] || return 1
    for kdp_i in $kdp_list; do
        k8s_image_present "$kdp_i" || return 1
    done
    log_info "every image of the unpinned kubeadm list is present ($(printf '%s' "$kdp_list" | tr '\n' ' ')), using kubeadm's default version"
    K8S_VERSION=""
    return 0
}

# k8s_images_ready
# Every image of kubeadm config images list (for K8S_VERSION) is present in
# the runtime, else pulled: from --image-repository when given, else from the
# default registry when the network probe finds an uplink. Returns 0 ready;
# 1 with K8S_SKIP_REASON only when there is no network and no preload; 2 with
# K8S_FAIL_REASON when a pull or the image list fails.
k8s_images_ready() {
    if ! k8s_resolve_version; then
        if [ -z "$K8S_KUBERNETES_VERSION" ] && k8s_default_preload_present; then
            return 0
        fi
        return 2
    fi
    kir_args="--kubernetes-version $K8S_VERSION"
    if [ -n "$K8S_IMAGE_REPOSITORY" ]; then
        kir_args="$kir_args --image-repository $K8S_IMAGE_REPOSITORY"
    fi
    mkdir -p "$K8S_OUT_DIR"
    log_info "cmd: kubeadm config images list $kir_args"
    # shellcheck disable=SC2086
    kir_list=$(run_with_timeout 60 kubeadm config images list $kir_args 2>"$K8S_OUT_DIR/images-list.err") || kir_list=""
    if [ -z "$kir_list" ]; then
        sed -n '1,10p' "$K8S_OUT_DIR/images-list.err"
        K8S_FAIL_REASON="kubeadm config images list $kir_args printed nothing: $(sed -n '1p' "$K8S_OUT_DIR/images-list.err")"
        return 2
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
    if [ -z "$K8S_KUBERNETES_VERSION" ] && k8s_default_preload_present; then
        return 0
    fi
    log_info "control plane images missing from the runtime:$kir_missing"
    if [ -n "$K8S_IMAGE_TAR" ]; then
        kir_pre="the preload $K8S_IMAGE_TAR does not hold them"
    else
        kir_pre="no preload (--image-tar)"
    fi
    k8s_network_probe
    kir_net=$?
    if [ -z "$K8S_IMAGE_REPOSITORY" ] && [ "$kir_net" -eq 1 ]; then
        kir_ifs=""
        for kir_if in /sys/class/net/*; do
            [ -e "$kir_if" ] || continue
            kir_if=${kir_if##*/}
            [ "$kir_if" = lo ] && continue
            net_log_iface_snapshot "$kir_if"
            kir_ifs="$kir_ifs $kir_if"
        done
        K8S_SKIP_REASON="no network uplink (check_network_status: no connected interface with a usable IPv4 address; examined:${kir_ifs:- none}), $kir_pre and no --image-repository: the image ships no control plane container images ($(k8s_shipped_binaries)), kubeadm must pull$kir_missing"
        return 1
    fi
    kir_src=${K8S_IMAGE_REPOSITORY:-the default registry}
    K8S_IMG_CACHE_OK=0
    # The pull verifies the registry's TLS certificates against the wall
    # clock, so settle the clock first (it can still read 1970 this early).
    k8s_clock_prepare
    log_info "cmd: kubeadm config images pull $kir_args --cri-socket unix://$K8S_SOCK (from $kir_src, timeout ${K8S_PULL_TIMEOUT}s, network probe status $kir_net)"
    kir_t0=$(get_monotonic_ms)
    # shellcheck disable=SC2086
    run_with_timeout "$K8S_PULL_TIMEOUT" kubeadm config images pull $kir_args --cri-socket "unix://$K8S_SOCK" >"$K8S_OUT_DIR/images-pull.log" 2>&1
    kir_rc=$?
    kir_ms=$(($(get_monotonic_ms) - kir_t0))
    if [ "$kir_rc" -eq 0 ]; then
        log_info "control plane images pulled from $kir_src in ${kir_ms}ms:"
        sed -n '1,20p' "$K8S_OUT_DIR/images-pull.log"
        return 0
    fi
    log_info "kubeadm config images pull exited $kir_rc after ${kir_ms}ms, log tail:"
    tail -n 20 "$K8S_OUT_DIR/images-pull.log"
    if [ "$kir_net" -ne 0 ] && grep -v 'dial unix' "$K8S_OUT_DIR/images-pull.log" | grep -Eq "$K8S_UNREACHABLE_RE"; then
        K8S_SKIP_REASON="no network: the reachability probe failed (status $kir_net) and $kir_src did not answer either ($(grep -v 'dial unix' "$K8S_OUT_DIR/images-pull.log" | grep -Eo "$K8S_UNREACHABLE_RE" | sed -n '1p')), and $kir_pre: the image ships no control plane container images ($(k8s_shipped_binaries))"
        return 1
    fi
    K8S_FAIL_REASON="kubeadm config images pull from $kir_src failed (exit $kir_rc after ${kir_ms}ms, network probe status $kir_net): $(grep -v '^[[:space:]]*$' "$K8S_OUT_DIR/images-pull.log" | tail -n 1 | cut -c1-240)"
    return 2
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
    if [ ! -d /sys/module/br_netfilter ] && command -v modprobe >/dev/null 2>&1; then
        K8S_BRNF_DEPS_BEFORE=""
        for knp_m in bridge stp llc; do
            ! is_module_loaded "$knp_m" || K8S_BRNF_DEPS_BEFORE="$K8S_BRNF_DEPS_BEFORE $knp_m"
        done
        log_info "cmd: modprobe br_netfilter (dependencies loaded before:${K8S_BRNF_DEPS_BEFORE:- none})"
        if modprobe br_netfilter 2>/dev/null && [ -d /sys/module/br_netfilter ]; then
            K8S_BRNF_LOADED=1
        fi
    fi
    for knp_k in net.ipv4.ip_forward net.bridge.bridge-nf-call-iptables; do
        knp_p=/proc/sys/$(printf '%s' "$knp_k" | tr . /)
        [ -w "$knp_p" ] || continue
        knp_old=$(cat "$knp_p")
        K8S_SYSCTL_SAVED="$K8S_SYSCTL_SAVED $knp_p=$knp_old"
        printf '1\n' >"$knp_p" || log_warn "could not set $knp_k"
        log_info "sysctl $knp_k: $knp_old -> $(cat "$knp_p")"
    done
    knp_absent=""
    for knp_k in $K8S_SYSCTL_KEEP; do
        knp_p=/proc/sys/$(printf '%s' "$knp_k" | tr . /)
        if [ ! -w "$knp_p" ]; then
            knp_absent="$knp_absent $knp_k"
            continue
        fi
        knp_old=$(cat "$knp_p")
        K8S_SYSCTL_SAVED="$K8S_SYSCTL_SAVED $knp_p=$knp_old"
        log_info "sysctl $knp_k=$knp_old saved (kubelet or kube-proxy may change it)"
    done
    K8S_SYSCTL_ABSENT=$knp_absent
    [ -z "$knp_absent" ] || log_info "sysctls absent before the run, not restored:$knp_absent"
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
# Undo k8s_node_prepare: CNI config and bridge, sysctls, swap, br_netfilter.
k8s_node_restore() {
    if [ "$K8S_CNI_CREATED" = 1 ]; then
        rm -f "${K8S_CNI_CONF_DIR:?}/${K8S_CNI_CONF_NAME:?}"
        K8S_CNI_CREATED=0
        log_info "removed CNI config $K8S_CNI_CONF_NAME"
    fi
    if command -v ip >/dev/null 2>&1; then
        ip link delete "$K8S_CNI_BRIDGE" 2>/dev/null || true
        if ip link show "$K8S_CNI_BRIDGE" >/dev/null 2>&1; then
            log_warn "bridge $K8S_CNI_BRIDGE still present after ip link delete"
            K8S_RESTORE_FAILED="$K8S_RESTORE_FAILED bridge:$K8S_CNI_BRIDGE"
        fi
    fi
    for knr_e in $K8S_SYSCTL_SAVED; do
        knr_p=${knr_e%%=*}
        knr_v=${knr_e#*=}
        { printf '%s\n' "$knr_v" >"$knr_p"; } 2>/dev/null
        knr_now=$(tr -s ' \t' '  ' <"$knr_p" 2>/dev/null)
        if [ "$knr_now" = "$(printf '%s' "$knr_v" | tr -s ' \t' '  ')" ]; then
            log_info "sysctl restore $knr_p=$knr_v (read back $knr_now)"
        else
            log_warn "could not restore $knr_p: wanted '$knr_v', reads '$knr_now'"
            K8S_RESTORE_FAILED="$K8S_RESTORE_FAILED sysctl:$knr_p=$knr_now(wanted $knr_v)"
        fi
    done
    K8S_SYSCTL_SAVED=""
    for knr_s in $K8S_SWAP_LIST; do
        log_info "cmd: swapon $knr_s"
        swapon "$knr_s" 2>/dev/null
        knr_r=$(readlink -f "$knr_s" 2>/dev/null) || knr_r=$knr_s
        if awk -v d="$knr_s" -v r="$knr_r" 'NR > 1 && ($1 == d || $1 == r) { f = 1 } END { exit !f }' /proc/swaps 2>/dev/null; then
            log_info "swap restored: $knr_s (listed in /proc/swaps)"
        else
            log_warn "swap $knr_s not active after swapon (not in /proc/swaps)"
            K8S_RESTORE_FAILED="$K8S_RESTORE_FAILED swap:$knr_s"
        fi
    done
    K8S_SWAP_LIST=""
    knr_left=""
    for knr_k in $K8S_SYSCTL_ABSENT; do
        knr_p=/proc/sys/$(printf '%s' "$knr_k" | tr . /)
        [ ! -r "$knr_p" ] || knr_left="$knr_left $knr_k=$(cat "$knr_p" 2>/dev/null)"
    done
    K8S_SYSCTL_ABSENT=""
    [ -z "$knr_left" ] || log_info "sysctls absent before the run and present now (their module was loaded during the run), left as set:$knr_left"
    if [ "$K8S_BRNF_LOADED" = 1 ]; then
        # rmmod, not modprobe -r: modprobe -r also removes unused dependencies,
        # and unloading bridge deletes every bridge device on the host.
        log_info "cmd: rmmod br_netfilter (loaded by this run)"
        if knr_err=$(rmmod br_netfilter 2>&1); then
            K8S_BRNF_LOADED=0
        else
            log_warn "br_netfilter stays loaded: rmmod br_netfilter: ${knr_err:-refused}"
        fi
        knr_dep=""
        for knr_m in bridge stp llc; do
            case " $K8S_BRNF_DEPS_BEFORE " in
                *" $knr_m "*) ;;
                *) ! is_module_loaded "$knr_m" || knr_dep="$knr_dep $knr_m" ;;
            esac
        done
        [ -z "$knr_dep" ] || log_info "modules loaded with br_netfilter by this run, left loaded (unloading bridge removes every bridge device):$knr_dep"
    fi
}

# k8s_cleanup_iptables
# Drop the KUBE-*, CNI-* and tkcni0 lines that were not in the ruleset saved
# by k8s_iptables_baseline, so rules of other workloads stay.
k8s_iptables_norm() {
    sed -e 's/\[[0-9]*:[0-9]*\]//' -e '/^#/d'
}

# k8s_iptables_baseline
# Save the KUBE-/CNI- free baseline under the suite's evidence directory.
k8s_iptables_baseline() {
    K8S_IPT_BASE_DIR="$K8S_OUT_DIR/iptables"
    if ! mkdir -p "$K8S_IPT_BASE_DIR" 2>/dev/null; then
        log_warn "cannot create $K8S_IPT_BASE_DIR, the iptables cleanup will be skipped"
        K8S_IPT_BASE_DIR=""
        return 0
    fi
    for kib_t in iptables ip6tables; do
        command -v "${kib_t}-save" >/dev/null 2>&1 || continue
        "${kib_t}-save" 2>/dev/null | k8s_iptables_norm >"$K8S_IPT_BASE_DIR/$kib_t.base" ||
            log_warn "could not save the $kib_t baseline to $K8S_IPT_BASE_DIR"
    done
}

# k8s_iptables_new_count <table> <baseline>
# Print the number of KUBE-/CNI-/tkcni0 lines of <table>-save not in the baseline.
k8s_iptables_new_count() {
    "${1}-save" 2>/dev/null | k8s_iptables_norm | grep -v -x -F -f "$2" | grep -c -E 'KUBE-|CNI-|tkcni0'
}

k8s_cleanup_iptables() {
    for kci_t in iptables ip6tables; do
        command -v "${kci_t}-save" >/dev/null 2>&1 || continue
        command -v "${kci_t}-restore" >/dev/null 2>&1 || continue
        kci_base="${K8S_IPT_BASE_DIR:-/nonexistent}/$kci_t.base"
        if [ ! -f "$kci_base" ]; then
            log_warn "$kci_t: no baseline saved before the run ($kci_base), its KUBE-/CNI- rules are left untouched"
            K8S_RESTORE_FAILED="$K8S_RESTORE_FAILED $kci_t:no-baseline"
            continue
        fi
        kci_cur="$K8S_IPT_BASE_DIR/$kci_t.current"
        "${kci_t}-save" >"$kci_cur" 2>/dev/null
        kci_n=$(k8s_iptables_new_count "$kci_t" "$kci_base")
        if [ "${kci_n:-0}" -eq 0 ]; then
            log_info "$kci_t: no KUBE-/CNI- line beyond the baseline"
            continue
        fi
        log_info "cmd: ${kci_t}-save | drop the $kci_n KUBE-/CNI-/tkcni0 line(s) not in $kci_base | ${kci_t}-restore"
        awk -v base="$kci_base" 'BEGIN {while ((getline l < base) > 0) b[l]=1} {n=$0; gsub(/\[[0-9]+:[0-9]+\]/, "", n); if (n ~ /KUBE-|CNI-|tkcni0/ && !(n in b)) next; print}' "$kci_cur" | "${kci_t}-restore" ||
            log_warn "$kci_t-restore returned an error"
        kci_left=$(k8s_iptables_new_count "$kci_t" "$kci_base")
        if [ "${kci_left:-0}" -eq 0 ]; then
            log_info "$kci_t: removed $kci_n KUBE-/CNI- line(s), none left beyond the baseline"
        else
            log_warn "$kci_t: $kci_left KUBE-/CNI- line(s) beyond the baseline are still present after the cleanup"
            K8S_RESTORE_FAILED="$K8S_RESTORE_FAILED $kci_t:${kci_left}-rules-left"
        fi
    done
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
    if [ -n "$K8S_VERSION" ]; then
        kbu_args="$kbu_args --kubernetes-version=$K8S_VERSION"
    fi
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

# k8s_components_restarts
# One "<component>=<restartCount ...>" token per control plane component
# ("none" when the pod is absent, "unreadable" when kubectl fails). Compare a
# snapshot taken before a disturbance with one taken after it: any change means
# a component container was restarted, even if it is ready again.
k8s_components_restarts() {
    kcrs_out=""
    for kcrs_c in $K8S_COMPONENTS; do
        if kcrs_v=$(k8s_kc -n kube-system get pods -l "component=$kcrs_c" -o 'jsonpath={.items[*].status.containerStatuses[*].restartCount}' 2>/dev/null); then
            kcrs_v=$(printf '%s\n' "$kcrs_v" | tr -s ' ' ',')
            kcrs_out="$kcrs_out $kcrs_c=${kcrs_v:-none}"
        else
            kcrs_out="$kcrs_out $kcrs_c=unreadable"
        fi
    done
    printf '%s\n' "${kcrs_out# }"
}

# k8s_restarts_snapshot
# Set K8S_RESTARTS to k8s_components_restarts. Returns 1 while a component's
# count is unreadable or its pod has no container status yet, so a caller
# polls it with k8s_wait_for and never compares against an unknown baseline.
k8s_restarts_snapshot() {
    K8S_RESTARTS=$(k8s_components_restarts)
    case " $K8S_RESTARTS" in
        *=unreadable*|*=none*) return 1 ;;
    esac
    return 0
}

# k8s_restarts_changed <before> <after>
# Print the tokens of <after> that differ from <before> (empty when unchanged).
k8s_restarts_changed() {
    krc_out=""
    for krc_t in $2; do
        case " $1 " in
            *" $krc_t "*) ;;
            *) krc_out="$krc_out $krc_t" ;;
        esac
    done
    printf '%s\n' "${krc_out# }"
}

# k8s_components_state
# One "<component>=<phase>/ready=<bool>/started=<bool>/restarts=<n>/
# startedAt=<t>/readySince=<t>" token per control plane component pod, for FAIL
# reasons and logs ("absent" when no pod carries the label, "unreadable" when
# kubectl fails). startedAt is the container start, readySince the pod Ready
# condition's last transition, both kubelet-reported DUT wall-clock times.
k8s_components_state() {
    kcs_out=""
    for kcs_c in $K8S_COMPONENTS; do
        if kcs_v=$(k8s_kc -n kube-system get pods -l "component=$kcs_c" -o 'jsonpath={range .items[*]}{.status.phase}/ready={.status.containerStatuses[0].ready}/started={.status.containerStatuses[0].started}/restarts={.status.containerStatuses[0].restartCount}/startedAt={.status.containerStatuses[0].state.running.startedAt}/readySince={.status.conditions[?(@.type=="Ready")].lastTransitionTime}{" "}{end}' 2>/dev/null); then
            kcs_v=$(printf '%s\n' "$kcs_v" | tr -s ' ' ',' | sed 's/,$//')
            kcs_out="$kcs_out $kcs_c=${kcs_v:-absent}"
        else
            kcs_out="$kcs_out $kcs_c=unreadable"
        fi
    done
    printf '%s\n' "${kcs_out# }"
}

# k8s_settle_hold_s
# Seconds the components must stay Running and ready to count as stable: the
# longest startup or readiness probe period of the control plane pods, 10 when
# none is set. A kubelet that has just (re)started reports an already running
# container started and ready until its probe workers exist. The startup
# worker's first run, after a random delay of up to one period, marks it not
# started, and it stays so until the probe one period later. A dip therefore
# begins within one period of the kubelet's first pod sync; any not-ready
# sample restarts the hold, so a hold of one period catches it.
k8s_settle_hold_s() {
    ksh_p=$(k8s_kc -n kube-system get pods -l tier=control-plane -o 'jsonpath={range .items[*]}{.spec.containers[0].startupProbe.periodSeconds} {.spec.containers[0].readinessProbe.periodSeconds} {end}' 2>/dev/null)
    ksh_max=0
    for ksh_v in $ksh_p; do
        case $ksh_v in
            ''|*[!0-9]*) continue ;;
        esac
        [ "$ksh_v" -le "$ksh_max" ] || ksh_max=$ksh_v
    done
    [ "$ksh_max" -gt 0 ] || ksh_max=10
    printf '%s\n' "$ksh_max"
}

# k8s_wait_components_stable <timeout-s> <label> <hold-s>
# Wait until every component is Running and ready on every sample across
# <hold-s> seconds (monotonic clock); a sample that is not restarts the hold.
# Sets K8S_WAIT_MS to the first sample of the stable run (the stable point),
# or to the time waited on timeout.
k8s_wait_components_stable() {
    kws_to=$1
    kws_label=$2
    kws_hold=$3
    kws_t0=$(get_monotonic_ms)
    kws_since=""
    while :; do
        if k8s_all_components_running; then
            kws_now=$(get_monotonic_ms)
            [ -n "$kws_since" ] || kws_since=$kws_now
            if [ $((kws_now - kws_since)) -ge $((kws_hold * 1000)) ]; then
                K8S_WAIT_MS=$((kws_since - kws_t0))
                log_info "$kws_label: stable after ${K8S_WAIT_MS}ms, held $((kws_now - kws_since))ms (hold ${kws_hold}s)"
                return 0
            fi
        else
            kws_now=$(get_monotonic_ms)
            [ -z "$kws_since" ] || log_info "$kws_label: readiness lost after $((kws_now - kws_since))ms: $(k8s_components_state)"
            kws_since=""
        fi
        if [ $((kws_now - kws_t0)) -ge $((kws_to * 1000)) ]; then
            K8S_WAIT_MS=$((kws_now - kws_t0))
            log_info "$kws_label: not stable for ${kws_hold}s within ${kws_to}s"
            return 1
        fi
        sleep "${K8S_POLL_S:-2}"
    done
}

# k8s_components_pids
# One "<component>=<pid,pid>" token per component from the host process table.
k8s_components_pids() {
    kcp_out=""
    for kcp_c in $K8S_COMPONENTS; do
        kcp_v=$(k8s_pids_of "$kcp_c" | tr '\n' ',')
        kcp_out="$kcp_out $kcp_c=${kcp_v%,}"
    done
    printf '%s\n' "${kcp_out# }"
}

# k8s_node_heartbeat
# The node Ready condition's lastHeartbeatTime, as posted by the kubelet.
k8s_node_heartbeat() {
    k8s_kc get nodes -o 'jsonpath={.items[0].status.conditions[?(@.type=="Ready")].lastHeartbeatTime}' 2>/dev/null
}

# k8s_node_reported_since <heartbeat>
# The node is Ready with a heartbeat other than <heartbeat>: a kubelet posted
# node status after it was read. Compared for change, not order, so a wall
# clock step on the DUT cannot hold it back.
k8s_node_reported_since() {
    k8s_node_ready || return 1
    knrs_hb=$(k8s_node_heartbeat) || return 1
    [ -n "$knrs_hb" ] && [ "$knrs_hb" != "$1" ]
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
    krp_try=0
    while :; do
        krp_try=$((krp_try + 1))
        if [ "$krp_try" -eq 1 ]; then
            log_info "cmd: KUBECONFIG=$K8S_KUBECONFIG kubectl --request-timeout=15s run $krp_name --image=$K8S_TEST_IMAGE --image-pull-policy=Never --restart=Never --command -- sh -c '$krp_script'"
        fi
        krp_out=$(k8s_kc run "$krp_name" --image="$K8S_TEST_IMAGE" --image-pull-policy=Never --restart=Never --command -- sh -c "$krp_script" 2>&1)
        krp_rc=$?
        if [ "$krp_rc" -eq 0 ]; then
            log_info "kubectl run $krp_name image=$K8S_TEST_IMAGE marker=$krp_marker (attempt $krp_try): $krp_out"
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
    K8S_RESTORE_FAILED=""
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
    if [ -n "$K8S_RESTORE_FAILED" ]; then
        log_info "host state not restored:$K8S_RESTORE_FAILED"
        K8S_FAIL_REASON="${K8S_FAIL_REASON:+$K8S_FAIL_REASON; }host state not restored:$K8S_RESTORE_FAILED"
    fi
    if [ -n "$kt_left" ]; then
        log_info "leftovers after reset:$kt_left"
        K8S_FAIL_REASON="${K8S_FAIL_REASON:+$K8S_FAIL_REASON; }reset left control plane state behind:$kt_left"
        return 1
    fi
    log_info "kubeadm reset verified: no control plane process, static pod manifest or etcd data left"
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
# baseline taken at the start). Prints the scan parameters, every counted and
# not-counted block and a collected/not-counted/counted summary. Returns 0
# when clean, 1 on an attributed fault (K8S_FAULT_REASON names the first
# counted line), 2 when the kernel log cannot be read.
K8S_FAULT_MODULES='veth|bridge|br_netfilter|overlayfs|overlay|nf_conntrack|nf_tables|ip_tables|cgroup|runc|containerd'
k8s_fault_end() {
    kfe_dir=$1
    K8S_FAULT_REASON=""
    mkdir -p "$kfe_dir"
    if ! dmesg >"$kfe_dir/dmesg-full.log" 2>/dev/null; then
        log_warn "kernel fault scan: dmesg unreadable, no fault verdict possible"
        return 2
    fi
    # Start after the last line seen at k8s_fault_begin (robust to ring
    # buffer wrap); the whole buffer when that line has been overwritten.
    awk -v base="${K8S_DMESG_BASE:-}" '{l[NR]=$0} END {s=1; if (base != "") for (i=NR; i>=1; i--) if (l[i]==base) {s=i+1; break} for (i=s; i<=NR; i++) print l[i]}' "$kfe_dir/dmesg-full.log" >"$kfe_dir/dmesg-run.log"
    kfe_lines=$(wc -l <"$kfe_dir/dmesg-run.log" 2>/dev/null | tr -d ' ')
    if [ -n "${K8S_DMESG_BASE:-}" ] && grep -qxF -- "$K8S_DMESG_BASE" "$kfe_dir/dmesg-full.log" 2>/dev/null; then
        kfe_window="after the baseline line taken at the start: ${K8S_DMESG_BASE}"
    else
        kfe_window="whole buffer (baseline line overwritten or absent)"
    fi
    log_info "kernel fault scan: source=dmesg window=$kfe_window lines=${kfe_lines:-0} headers='$KERNEL_FAULT_HEADER_ERE' counted_modules='$K8S_FAULT_MODULES'"
    kernel_fault_report "$kfe_dir/dmesg-run.log" "$K8S_FAULT_MODULES" "$kfe_dir" "the Kubernetes control plane run"
    kfe_rc=$?
    kfe_all=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$kfe_dir/dmesg-run.log" 2>/dev/null) || kfe_all=0
    kfe_other=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$kfe_dir/kernel-other-faults.log" 2>/dev/null) || kfe_other=0
    kfe_counted=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$kfe_dir/kernel-faults.log" 2>/dev/null) || kfe_counted=0
    log_info "kernel fault scan summary: collected=$kfe_all fault header line(s), not counted (outside the counted modules)=$kfe_other, counted=$kfe_counted"
    case "$kfe_rc" in
        0)
            kfe_first=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$kfe_dir/kernel-faults.log" 2>/dev/null | cut -c1-200)
            [ -n "$kfe_first" ] || kfe_first=$(head -n 1 "$kfe_dir/kernel-faults.log" 2>/dev/null | cut -c1-200)
            K8S_FAULT_REASON="$kfe_counted kernel fault header line(s) attributed to the networking or container path (modules $K8S_FAULT_MODULES), first: $kfe_first"
            return 1
            ;;
        2) return 2 ;;
    esac
    return 0
}

# k8s_fault_record <out-dir>
# k8s_fault_end with its outcome recorded: PASS when clean, FAIL naming the
# first counted line, and no verdict (a warning) when dmesg is unreadable.
k8s_fault_record() {
    k8s_fault_end "$1"
    case $? in
        0) test_result_record PASS "no kernel fault attributed to veth, bridge, netfilter, overlay or cgroup during the run" ;;
        1) test_result_record FAIL "$K8S_FAULT_REASON" ;;
        *) log_warn "kernel fault check not evaluated: dmesg unreadable" ;;
    esac
}

# k8s_abort_finish
# End a suite on an early FAIL: tear the control plane down (its outcome is
# logged, not recorded), run the kernel fault scan so the console shows the
# fault blocks that can explain the failure, then publish the result.
k8s_abort_finish() {
    k8s_teardown || log_warn "teardown after the failure: ${K8S_FAIL_REASON:-failed}"
    k8s_fault_record "$K8S_OUT_DIR"
    test_result_finish
}

# k8s_clock_prepare
# kubeadm issues certificates from the wall clock and the image pull checks
# the registry's: make sure it is sane and synchronised once, before the first
# pull or init (FF19). Durations use the monotonic clock.
k8s_clock_prepare() {
    [ "$K8S_CLOCK_READY" = 1 ] && return 0
    ensure_reasonable_clock || log_warn "system clock still looks invalid"
    wait_for_time_sync || log_warn "time sync not confirmed, certificates use the current clock"
    K8S_CLOCK_READY=1
    log_info "wall clock for certificates: $(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)"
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
    # kubeadm init restarts the kubelet at its end (kubelet-finalize), so the
    # first ready sample of a static pod can be the new kubelet's default
    # before its first probe. Each component is waited for, then all of them
    # must stay Running and ready for one probe period; K8S_COMPONENTS_MS runs
    # to the start of that stable period.
    kbv_t0=$(get_monotonic_ms)
    for kbv_c in $K8S_COMPONENTS; do
        if ! k8s_wait_for "$K8S_WAIT_TIMEOUT" "$kbv_c pod" k8s_component_running "$kbv_c"; then
            test_result_record FAIL "$kbv_c pod not Running and ready within ${K8S_WAIT_TIMEOUT}s"
            k8s_diag
            return 1
        fi
    done
    kbv_hold=$(k8s_settle_hold_s)
    kbv_t1=$(get_monotonic_ms)
    if ! k8s_wait_components_stable "$K8S_WAIT_TIMEOUT" "control plane after init" "$kbv_hold"; then
        test_result_record FAIL "control plane components not Running and ready on every sample for ${kbv_hold}s within ${K8S_WAIT_TIMEOUT}s after init: $(k8s_components_state)"
        k8s_diag
        return 1
    fi
    K8S_COMPONENTS_MS=$((kbv_t1 - kbv_t0 + K8S_WAIT_MS))
    for kbv_c in $K8S_COMPONENTS; do
        test_result_record PASS "$kbv_c pod Running and ready, stable for ${kbv_hold}s ($(K8S_COMPONENTS=$kbv_c k8s_components_state))"
    done
    if k8s_wait_for "$K8S_WAIT_TIMEOUT" "node $K8S_NODE Ready" k8s_node_ready; then
        K8S_NODE_READY_MS=$K8S_WAIT_MS
        test_result_record PASS "node $K8S_NODE Ready (CNI config $K8S_CNI_CONF_DIR)"
    else
        test_result_record FAIL "node $K8S_NODE not Ready within ${K8S_WAIT_TIMEOUT}s (CNI plugins, kubelet or runtime)"
        k8s_diag
        return 1
    fi
    # The API server admits a pod only once the controller-manager has created
    # the namespace's default ServiceAccount, a few seconds after init.
    if k8s_wait_for "$K8S_WAIT_TIMEOUT" "default ServiceAccount" k8s_default_sa_ready; then
        K8S_SA_MS=$K8S_WAIT_MS
        test_result_record PASS "default ServiceAccount present in namespace default (${K8S_SA_MS}ms after node Ready)"
    else
        test_result_record FAIL "default ServiceAccount not created within ${K8S_WAIT_TIMEOUT}s (kube-controller-manager serviceaccount controller), pods cannot be admitted"
        k8s_diag
        return 1
    fi
    return 0
}

# k8s_default_sa_ready: the default ServiceAccount exists in namespace default.
k8s_default_sa_ready() {
    k8s_kc -n default get serviceaccount default >/dev/null 2>&1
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
