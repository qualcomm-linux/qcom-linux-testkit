#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for the Kubernetes worker-join negative suite. Source functestlib.sh
# first. The suite runs kubeadm join on this device, so every step is bounded
# and every join attempt is followed by "kubeadm reset -f". Only the wall
# clock settle (k8s_clock_prepare) and the kernel fault scan
# (k8s_fault_begin, k8s_fault_record) are shared with the control plane
# suites through lib_k8s.sh.

# shellcheck disable=SC1091
. "${TOOLS:?TOOLS is set by init_env}/lib_k8s.sh"

# kube_init_defaults
# Set the join parameters from the environment, with the suite defaults.
# Output: none. Returns: 0. Side effects: sets the KUBE_* shell variables.
kube_init_defaults() {
    KUBE_JOIN_ENDPOINT=${KUBE_JOIN_ENDPOINT:-}
    KUBE_JOIN_TOKEN=${KUBE_JOIN_TOKEN:-}
    KUBE_NODE_NAME=${KUBE_NODE_NAME:-}
    KUBEADM_EXTRA_ARGS=${KUBEADM_EXTRA_ARGS:-}
    KUBE_JOIN_DISC_HOW=""
    KUBEADM=${KUBEADM:-kubeadm}
    KUBELET_CONF=${KUBELET_CONF:-/etc/kubernetes/kubelet.conf}
    KUBE_JOINED=0
    KUBE_BOUNDED_PID=""
    if [ -z "$KUBE_NODE_NAME" ]; then
        KUBE_NODE_NAME=$(hostname 2>/dev/null | tr '[:upper:]' '[:lower:]')
    fi
    return 0
}

# kube_common_usage
# Print the worker-join options.
kube_common_usage() {
    cat <<'USAGE'
  --endpoint HOST:PORT     control-plane API endpoint (KUBE_JOIN_ENDPOINT)
  --token TOKEN            bootstrap token abcdef.0123456789abcdef (KUBE_JOIN_TOKEN)
  --node-name NAME         node name used for the join (default: lowercase hostname)
  --kubeadm-args "ARGS"    extra kubeadm join arguments, e.g. --ignore-preflight-errors=...
USAGE
}

# kube_common_opt <option> <value>
# Consume one shared option. Returns 0 when it was one (the caller shifts two
# arguments), 1 otherwise. Side effects: sets the matching KUBE_* variable.
kube_common_opt() {
    case "$1" in
        --endpoint) KUBE_JOIN_ENDPOINT=$2 ;;
        --token) KUBE_JOIN_TOKEN=$2 ;;
        --node-name) KUBE_NODE_NAME=$2 ;;
        --kubeadm-args) KUBEADM_EXTRA_ARGS=$2 ;;
        *) return 1 ;;
    esac
    return 0
}

# kube_positive_int <value>
# Returns 0 when the value is a decimal integer greater than zero.
kube_positive_int() {
    case "$1" in
        ""|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -gt 0 ]
}

# kube_mask_token
# Filter stdin and replace the bootstrap token with <token> on the console.
kube_mask_token() {
    if [ -n "${KUBE_JOIN_TOKEN:-}" ]; then
        kmt_re=$(printf '%s' "$KUBE_JOIN_TOKEN" | sed 's/[^A-Za-z0-9]/\\&/g')
        sed "s/$kmt_re/<token>/g"
    else
        cat
    fi
}

# kube_replay <label> <file> [lines]
# Print the tail of a captured command output to the console, token masked.
kube_replay() {
    [ -r "$2" ] || return 0
    tail -n "${3:-40}" "$2" 2>/dev/null | kube_mask_token | while IFS= read -r kr_line || [ -n "$kr_line" ]; do
        log_info "[$1] $kr_line"
    done
    return 0
}

# kube_run_bounded <seconds> <logfile> <command> [args...]
# Run a command with output captured to <logfile>, killing it after <seconds>.
# Returns the command status, or 124 when it was killed on the deadline.
# KUBE_BOUNDED_PID holds the running pid, so kube_cleanup can stop it first.
kube_run_bounded() {
    krb_to=$1
    krb_log=$2
    shift 2
    "$@" >"$krb_log" 2>&1 &
    KUBE_BOUNDED_PID=$!
    krb_start=$(get_monotonic_seconds)
    while kill -0 "$KUBE_BOUNDED_PID" 2>/dev/null; do
        if [ $(($(get_monotonic_seconds) - krb_start)) -ge "$krb_to" ]; then
            kube_stop_bounded
            return 124
        fi
        sleep 1
    done
    wait "$KUBE_BOUNDED_PID"
    krb_rc=$?
    KUBE_BOUNDED_PID=""
    return "$krb_rc"
}

# kube_stop_bounded
# Stop the command kube_run_bounded is running (TERM, then KILL) and reap it.
kube_stop_bounded() {
    [ -n "${KUBE_BOUNDED_PID:-}" ] || return 0
    kill -TERM "$KUBE_BOUNDED_PID" 2>/dev/null
    ksb_n=0
    while kill -0 "$KUBE_BOUNDED_PID" 2>/dev/null && [ "$ksb_n" -lt 5 ]; do
        sleep 1
        ksb_n=$((ksb_n + 1))
    done
    kill -KILL "$KUBE_BOUNDED_PID" 2>/dev/null
    wait "$KUBE_BOUNDED_PID" 2>/dev/null
    KUBE_BOUNDED_PID=""
}

# kube_endpoint_reachable <host:port> <seconds>
# TCP connect probe through python3 or an nc that supports -z. Returns 0 when
# the port accepts. Returns 2 when neither exists, so the caller does not
# claim "unreachable".
kube_endpoint_reachable() {
    ker_port=${1##*:}
    ker_host=${1%:*}
    ker_host=${ker_host#[}
    ker_host=${ker_host%]}
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import socket,sys
s=socket.create_connection((sys.argv[1],int(sys.argv[2])),float(sys.argv[3]))
s.close()' "$ker_host" "$ker_port" "$2" >/dev/null 2>&1
        return $?
    fi
    # BusyBox nc built without NC_EXTRA has no -z: a refused option is not
    # an unreachable endpoint, so only an nc that lists -z is used.
    if command -v nc >/dev/null 2>&1 && nc -h 2>&1 | grep -q -- "-z"; then
        nc -z -w "$2" "$ker_host" "$ker_port" >/dev/null 2>&1
        return $?
    fi
    return 2
}

# kube_kubelet_active
# Returns 0 when the kubelet service (or process) is running.
kube_kubelet_active() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet kubelet 2>/dev/null
        return $?
    fi
    pidof kubelet >/dev/null 2>&1
}

# kube_prereq
# Finish with SKIP naming the first missing item, so a missing prerequisite is
# never a FAIL: root, kubeadm and kubelet, and a device that is not already a
# Kubernetes node (kubeadm reset would destroy it). Returns 0 when the suite
# can run. Requires test_result_init.
kube_prereq() {
    if [ "$(id -u 2>/dev/null)" != 0 ]; then
        test_result_finish SKIP "Not root: kubeadm join and reset need uid 0"
    fi
    if ! command -v "$KUBEADM" >/dev/null 2>&1; then
        test_result_finish SKIP "kubeadm ($KUBEADM) is not installed on this image"
    fi
    if ! command -v kubelet >/dev/null 2>&1; then
        test_result_finish SKIP "kubelet is not installed on this image"
    fi
    if [ -e "$KUBELET_CONF" ] || kube_kubelet_active; then
        test_result_finish SKIP "This device is already a Kubernetes node ($KUBELET_CONF or an active kubelet exists), kubeadm reset would destroy it"
    fi
    return 0
}

# kube_join_api: print the kubeadm config API version this kubeadm writes
# (apiVersion of "kubeadm config print join-defaults"), empty when unknown.
kube_join_api() {
    run_with_timeout 30 "$KUBEADM" config print join-defaults 2>/dev/null |
        sed -n 's/^apiVersion:[[:space:]]*\(kubeadm\.k8s\.io\/v1beta[0-9][0-9]*\)[[:space:]]*$/\1/p' |
        sed -n '1p'
}

# kube_join_cfg <file> <api> <endpoint> <token> <hash> <discovery-timeout-s> [cri-socket]
# Write a JoinConfiguration (mode 600, it holds the token) carrying the
# discovery timeout: timeouts.discovery in v1beta4, discovery.timeout in
# v1beta2 and v1beta3. Returns 1 for any other API version, or when a value
# cannot be written as a quoted YAML scalar.
kube_join_cfg() {
    case "$2" in
        kubeadm.k8s.io/v1beta2|kubeadm.k8s.io/v1beta3) kjc_old=1 ;;
        kubeadm.k8s.io/v1beta4) kjc_old=0 ;;
        *) return 1 ;;
    esac
    for kjc_v in "$3" "$4" "$5" "$KUBE_NODE_NAME" "${7:-}"; do
        case "$kjc_v" in
            *\"*|*\\*) return 1 ;;
        esac
        [ "$(printf '%s' "$kjc_v" | wc -l)" -eq 0 ] || return 1
    done
    (
        umask 077
        {
            printf 'apiVersion: %s\nkind: JoinConfiguration\n' "$2"
            printf 'discovery:\n  bootstrapToken:\n    apiServerEndpoint: "%s"\n' "$3"
            printf '    token: "%s"\n    caCertHashes:\n    - "%s"\n' "$4" "$5"
            if [ "$kjc_old" = 1 ]; then
                printf '  timeout: %ss\n' "$6"
            fi
            printf 'nodeRegistration:\n  name: "%s"\n' "$KUBE_NODE_NAME"
            if [ -n "${7:-}" ]; then
                printf '  criSocket: "%s"\n' "$7"
            fi
            if [ "$kjc_old" = 0 ]; then
                printf 'timeouts:\n  discovery: %ss\n' "$6"
            fi
        } >"$1"
    )
}

# kube_join_cfg_args: split KUBEADM_EXTRA_ARGS for a "join --config" run.
# --cri-socket goes to KJA_CRI (written as nodeRegistration.criSocket), the
# flags kubeadm accepts next to --config (validation.go isAllowedFlag) go to
# KJA_ARGS. Returns 1 naming the first other flag in KJA_BAD.
kube_join_cfg_args() {
    KJA_CRI=""
    KJA_ARGS=""
    KJA_BAD=""
    kja_next=""
    for kja_a in $KUBEADM_EXTRA_ARGS; do
        if [ "$kja_next" = cri ]; then
            KJA_CRI=$kja_a
            kja_next=""
            continue
        fi
        case "$kja_a" in
            --cri-socket) kja_next=cri; continue ;;
            --cri-socket=*) KJA_CRI=${kja_a#--cri-socket=}; continue ;;
            -*) ;;
            *) KJA_ARGS="$KJA_ARGS $kja_a"; continue ;;
        esac
        kja_n=${kja_a#-}
        kja_n=${kja_n#-}
        kja_n=${kja_n%%=*}
        case "$kja_n" in
            ignore-preflight-errors|dry-run|kubeconfig|node-name|v|log-file|rootfs|skip-*)
                KJA_ARGS="$KJA_ARGS $kja_a" ;;
            *)
                KJA_BAD=$kja_a
                return 1
                ;;
        esac
    done
    [ "$kja_next" != cri ] || { KJA_BAD="--cri-socket without a value"; return 1; }
    return 0
}

# kube_join_disc <endpoint> <token> <hash> <bound> <logfile> <discovery-timeout-s>
# kubeadm join with kubeadm's own discovery timeout, so a join that cannot
# reach the endpoint ends inside the bound. kubeadm join has no --timeout
# flag and refuses --config mixed with --token or
# --discovery-token-ca-cert-hash (validation.go ValidateMixedArguments), so
# the timeout goes into a JoinConfiguration (discovery.timeout in v1beta2 and v1beta3,
# timeouts.discovery in v1beta4; mode 600, removed after the run).
# KUBE_JOIN_DISC_HOW says how the timeout was set, or why it could not be.
# Returns kubeadm's status, 124 on the bound, 125 when the discovery timeout
# cannot be set (another config API, or a KUBEADM_EXTRA_ARGS flag kubeadm
# refuses next to --config) and kubeadm was not run.
kube_join_disc() {
    kjd_ep=$1
    kjd_tok=$2
    kjd_hash=$3
    kjd_to=$4
    kjd_log=$5
    kjd_dto=$6
    kjd_api=${KUBE_JOIN_API:-$(kube_join_api)}
    kjd_cfg="${kjd_log%.log}.join-config.yaml"
    if ! kube_join_cfg_args; then
        KUBE_JOIN_DISC_HOW="not set: KUBEADM_EXTRA_ARGS has $KJA_BAD, which kubeadm refuses next to --config"
        return 125
    fi
    if [ -z "$kjd_api" ] || ! kube_join_cfg "$kjd_cfg" "$kjd_api" "$kjd_ep" "$kjd_tok" "$kjd_hash" "$kjd_dto" "$KJA_CRI"; then
        rm -f "$kjd_cfg"
        KUBE_JOIN_DISC_HOW="not set: kubeadm config API '${kjd_api:-unknown}' is not v1beta2-v1beta4, or a value cannot be written to a JoinConfiguration"
        return 125
    fi
    if [ "$kjd_api" != kubeadm.k8s.io/v1beta4 ]; then
        KUBE_JOIN_DISC_HOW="config $kjd_api discovery.timeout=${kjd_dto}s"
    else
        KUBE_JOIN_DISC_HOW="config $kjd_api timeouts.discovery=${kjd_dto}s"
    fi
    set -- join --config "$kjd_cfg"
    for kjd_a in $KJA_ARGS; do
        set -- "$@" "$kjd_a"
    done
    KUBE_JOINED=1
    log_info "Running: $KUBEADM join --config <JoinConfiguration endpoint=$kjd_ep token=<token> hash=$kjd_hash node=$KUBE_NODE_NAME cri=${KJA_CRI:-auto} $KUBE_JOIN_DISC_HOW>$KJA_ARGS (bound ${kjd_to}s)"
    kube_run_bounded "$kjd_to" "$kjd_log" "$KUBEADM" "$@"
    kjd_rc=$?
    rm -f "$kjd_cfg"
    return "$kjd_rc"
}

# kube_reset <logfile>
# Run "kubeadm reset -f". Returns its status; a missing state is clean. A
# successful reset clears KUBE_JOINED, so cleanup does not reset again.
kube_reset() {
    log_info "Running: $KUBEADM reset -f (bound 180s)"
    kube_run_bounded 180 "$1" "$KUBEADM" reset -f
    kr_rc=$?
    kube_replay "kubeadm-reset" "$1" 15
    [ "$kr_rc" -ne 0 ] || KUBE_JOINED=0
    return "$kr_rc"
}

# kube_membership_absent
# Returns 0 when the device is not a member: no kubelet.conf and kubelet stopped.
kube_membership_absent() {
    [ ! -e "$KUBELET_CONF" ] || return 1
    ! kube_kubelet_active
}

# kube_cleanup
# Restore the device: stop a join still running (an interrupt can arrive
# during one), then reset a worker that a join touched. Returns 1 when
# kubeadm reset failed.
kube_cleanup() {
    kc_rc=0
    kube_stop_bounded
    if [ "$KUBE_JOINED" = 1 ]; then
        kc_log=$(mktemp "${OUT_DIR:-$PWD}/kube-reset.XXXXXX") || kc_log=/dev/null
        if ! kube_reset "$kc_log"; then
            log_fail "kubeadm reset -f failed, the worker may still be joined"
            kc_rc=1
        fi
        if [ "$kc_log" != /dev/null ]; then rm -f "$kc_log"; fi
        KUBE_JOINED=0
    fi
    return "$kc_rc"
}
