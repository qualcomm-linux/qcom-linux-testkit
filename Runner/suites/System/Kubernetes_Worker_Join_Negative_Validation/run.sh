#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Container orchestration image (kubeadm and kubelet installed). Checks that kubeadm join rejects an unreachable endpoint, an unknown token, a malformed CA hash and a wrong CA hash with its own rejection message inside a bound and leaves no kubelet.conf or active kubelet behind. Only the unreachable endpoint case runs without a control plane.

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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kubernetes.sh"

TESTNAME="Kubernetes_Worker_Join_Negative_Validation"
cd "$SCRIPT_DIR" || exit 1
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
kube_init_defaults
NEG_TIMEOUT=${NEG_TIMEOUT:-120}
NEG_KUBEADM_TIMEOUT=${NEG_KUBEADM_TIMEOUT:-30}

usage() {
    printf 'Usage: %s [options]\n' "$0"
    kube_common_usage
    printf '  --neg-timeout SEC        bound per rejected join (default 120)\n'
    printf '  --neg-kubeadm-timeout SEC  kubeadm discovery timeout, below --neg-timeout (default 30)\n'
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        --neg-timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
            NEG_TIMEOUT=$2
            shift 2
            ;;
        --neg-kubeadm-timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
            NEG_KUBEADM_TIMEOUT=$2
            shift 2
            ;;
        *)
            if [ "$#" -ge 2 ] && kube_common_opt "$1" "$2"; then
                shift 2
                continue
            fi
            test_result_finish FAIL "Unsupported option or missing value: $1"
            ;;
    esac
done

if ! kube_positive_int "$NEG_TIMEOUT" || ! kube_positive_int "$NEG_KUBEADM_TIMEOUT" ||
   [ "$NEG_KUBEADM_TIMEOUT" -ge "$NEG_TIMEOUT" ]; then
    test_result_finish FAIL "NEG_KUBEADM_TIMEOUT ($NEG_KUBEADM_TIMEOUT) and NEG_TIMEOUT ($NEG_TIMEOUT) must be positive integers with the kubeadm discovery timeout below the bound"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "------------------- Starting $TESTNAME -------------------"
log_info "Evidence: $OUT_DIR"
log_info "Target: $(uname -srm) node=$KUBE_NODE_NAME endpoint=${KUBE_JOIN_ENDPOINT:-unset} token=$([ -n "$KUBE_JOIN_TOKEN" ] && echo set || echo unset) kubeadm_args=${KUBEADM_EXTRA_ARGS:-none}"
kube_prereq
# kubeadm checks the API server certificate against the wall clock, and the
# bounds below use the monotonic clock because NTP can still step it.
k8s_clock_prepare
log_info "kubeadm: $("$KUBEADM" version -o short 2>/dev/null || echo unknown)"
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=kube_cleanup
trap kube_cleanup 0
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM
k8s_fault_begin

NEG_TOKEN_FAKE="abcdef.0123456789abcdef"
NEG_HASH_ZERO="sha256:0000000000000000000000000000000000000000000000000000000000000000"
NEG_BLACKHOLE="192.0.2.1:6443"
KUBE_JOIN_API=$(kube_join_api)
log_info "kubeadm config API: ${KUBE_JOIN_API:-unknown} (neg bound ${NEG_TIMEOUT}s, kubeadm discovery timeout ${NEG_KUBEADM_TIMEOUT}s)"

# neg_case <name> <endpoint> <token> <hash> <rejection-ere>
# A join with bad input must fail inside the bound with kubeadm's own
# rejection message for that input (<rejection-ere>, from the kubeadm
# release-1.37 sources cmd/kubeadm/app/discovery/token/token.go and
# cmd/kubeadm/app/util/pubkeypin/pubkeypin.go) and leave no membership.
neg_case() {
    nc_name=$1
    nc_want=$5
    nc_dir="$OUT_DIR/$nc_name"
    mkdir -p "$nc_dir"
    log_info "negative case $nc_name: endpoint=$2 token=<masked> hash=$4 expected rejection /$nc_want/"
    kube_join_disc "$2" "$3" "$4" "$NEG_TIMEOUT" "$nc_dir/join.log" "$NEG_KUBEADM_TIMEOUT"
    nc_rc=$?
    if [ "$nc_rc" -eq 125 ]; then
        test_result_record FAIL "$nc_name: the kubeadm discovery timeout cannot be bounded, kubeadm join was not run: $KUBE_JOIN_DISC_HOW"
        return 0
    fi
    kube_replay "$nc_name" "$nc_dir/join.log" 20
    nc_err=$(grep -E -m 1 '^error|[Ee]rror|[Ff]ailed' "$nc_dir/join.log" 2>/dev/null | kube_mask_token | cut -c1-300)
    log_info "negative case $nc_name: kubeadm rc=$nc_rc discovery_timeout=[$KUBE_JOIN_DISC_HOW] kubelet_active=$(kube_kubelet_active && echo 1 || echo 0) kubelet_conf=$([ -e "$KUBELET_CONF" ] && echo present || echo absent) expected_rejection=$(grep -qE -- "$nc_want" "$nc_dir/join.log" && echo found || echo absent)"
    if [ "$nc_rc" -eq 0 ]; then
        test_result_record FAIL "$nc_name: kubeadm join succeeded although its input is invalid"
    elif [ "$nc_rc" -eq 124 ]; then
        test_result_record FAIL "$nc_name: kubeadm did not reject the input within ${NEG_TIMEOUT}s and was killed (kubeadm discovery timeout: $KUBE_JOIN_DISC_HOW)"
    elif ! grep -q 'Running pre-flight checks' "$nc_dir/join.log"; then
        # The join configuration or arguments were refused before the input
        # reached preflight and discovery, so nothing was judged.
        test_result_record FAIL "$nc_name: kubeadm refused the join (rc=$nc_rc) before preflight, the bad input was never tested: $(kube_mask_token <"$nc_dir/join.log" | sed -n '1p')"
    elif grep -q 'Some fatal errors occurred' "$nc_dir/join.log"; then
        test_result_record FAIL "$nc_name: kubeadm preflight failed (rc=$nc_rc) for a reason other than the bad input, see the replayed log"
    elif ! grep -qE -- "$nc_want" "$nc_dir/join.log"; then
        test_result_record FAIL "$nc_name: join rejected (rc=$nc_rc) for another reason than the bad input, expected /$nc_want/, first error: ${nc_err:-none}"
    elif ! kube_membership_absent; then
        test_result_record FAIL "$nc_name: join failed (rc=$nc_rc) but left a kubelet.conf or an active kubelet behind"
    else
        test_result_record PASS "$nc_name: join rejected with rc=$nc_rc by kubeadm's own check (/$nc_want/) and no membership left"
    fi
    kube_reset "$nc_dir/reset.log" || test_result_record FAIL "$nc_name: kubeadm reset -f failed after the rejected join"
}

# kubeadm fetches the cluster-info ConfigMap first, then checks the token's
# JWS signature, then the CA hash format and pins, so only the unreachable
# endpoint case can be judged without a control plane.
neg_case unreachable_endpoint "$NEG_BLACKHOLE" "$NEG_TOKEN_FAKE" "$NEG_HASH_ZERO" \
    'failed to request the cluster-info ConfigMap'

if [ -z "$KUBE_JOIN_ENDPOINT" ]; then
    test_result_record SKIP "wrong_token, malformed_hash and wrong_ca_hash need a control plane: KUBE_JOIN_ENDPOINT is not set (and KUBE_JOIN_TOKEN for malformed_hash and wrong_ca_hash)"
else
    kube_endpoint_reachable "$KUBE_JOIN_ENDPOINT" 10
    case $? in
        0) neg_reach=yes ;;
        2) neg_reach=unprobed; log_info "No python3 or nc -z to probe $KUBE_JOIN_ENDPOINT, the cases run and kubeadm's own message decides" ;;
        *) neg_reach=no ;;
    esac
    if [ "$neg_reach" = no ]; then
        test_result_record FAIL "KUBE_JOIN_ENDPOINT $KUBE_JOIN_ENDPOINT does not accept a TCP connection within 10s, so the control-plane cases cannot run"
    else
        neg_case wrong_token "$KUBE_JOIN_ENDPOINT" "zzzzzz.zzzzzzzzzzzzzzzz" "$NEG_HASH_ZERO" \
            'could not find a JWS signature in the cluster-info ConfigMap for token ID "zzzzzz"'
        if [ -z "$KUBE_JOIN_TOKEN" ]; then
            test_result_record SKIP "malformed_hash and wrong_ca_hash need the control plane's valid bootstrap token: KUBE_JOIN_TOKEN is not set"
        else
            neg_case malformed_hash "$KUBE_JOIN_ENDPOINT" "$KUBE_JOIN_TOKEN" "sha256:zz" \
                'invalid discovery token CA certificate hash'
            neg_case wrong_ca_hash "$KUBE_JOIN_ENDPOINT" "$KUBE_JOIN_TOKEN" "$NEG_HASH_ZERO" \
                'none of the public keys|cluster CA found in cluster-info ConfigMap is invalid'
        fi
    fi
fi
k8s_fault_record "$OUT_DIR"
test_result_finish
