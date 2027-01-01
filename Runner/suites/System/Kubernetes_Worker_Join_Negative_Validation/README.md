# Kubernetes_Worker_Join_Negative_Validation

Container orchestration image (kubeadm and kubelet installed). Checks that
kubeadm join rejects an unreachable endpoint, an unknown token, a malformed CA
hash and a wrong CA hash with its own rejection message inside a bound and
leaves no kubelet.conf or active kubelet behind. Only the unreachable endpoint
case runs without a control plane.

Level: functional. Requirement: PR78566. Build: container orchestration image
(`meta-qcom-distro` `recipes-products/images/qcom-container-orchestration-image.bb`:
`require qcom-multimedia-proprietary-image.bb`, adds `kubeadm kubernetes
kubernetes-misc packagegroup-containerd packagegroup-oci`); the base and overlay
multimedia images do not ship kubeadm or kubelet by design and SKIP naming the
missing binary. LAVA dispatches it with `image_type=container-orchestration`.

## Parameters (environment or option)

| Variable | Option | Default | Meaning |
| --- | --- | --- | --- |
| KUBE_JOIN_ENDPOINT | --endpoint | unset | control-plane host:port for the cluster cases |
| KUBE_JOIN_TOKEN | --token | unset | valid bootstrap token for malformed_hash and wrong_ca_hash (masked on the suite console) |
| KUBE_NODE_NAME | --node-name | lowercase hostname | node name used for the join |
| KUBEADM_EXTRA_ARGS | --kubeadm-args | empty | extra join arguments (see Discovery timeout) |
| NEG_TIMEOUT | --neg-timeout | 120 | bound per rejected join, seconds |
| NEG_KUBEADM_TIMEOUT | --neg-kubeadm-timeout | 30 | kubeadm discovery timeout, below NEG_TIMEOUT |

The YAML passes each parameter as its option. The control plane for the cluster
cases comes from a lab cluster. LAVA runs the YAML steps with `set -x`, so the
launch line shows the token: use a short-lived bootstrap token
(`kubeadm token create --ttl 1h` on the control plane).

## Standalone usage

```
cd Runner/suites/System/Kubernetes_Worker_Join_Negative_Validation
./run.sh
# with a control plane, to add the wrong_token, malformed_hash and wrong_ca_hash cases:
./run.sh --endpoint 10.0.0.5:6443 --token abcdef.0123456789abcdef
cat Kubernetes_Worker_Join_Negative_Validation.res
```

## Cases

kubeadm requests the `cluster-info` ConfigMap first, then looks for the token's
JWS signature in it, and only then checks the CA hash format and the pinned
keys (kubeadm release-1.37 `cmd/kubeadm/app/discovery/token/token.go`:
`getClusterInfo` before `pubKeyPins.Allow`; `cmd/kubeadm/app/util/pubkeypin/pubkeypin.go`).
Each case PASSes only on its own rejection message:

| Case | Input | Needs | Expected kubeadm message |
| --- | --- | --- | --- |
| unreachable_endpoint | 192.0.2.1:6443 (RFC 5737) | kubeadm only | `failed to request the cluster-info ConfigMap` |
| wrong_token | unknown token `zzzzzz.*` | KUBE_JOIN_ENDPOINT | `could not find a JWS signature in the cluster-info ConfigMap for token ID "zzzzzz"` |
| malformed_hash | `sha256:zz` | KUBE_JOIN_ENDPOINT, KUBE_JOIN_TOKEN | `invalid discovery token CA certificate hash` |
| wrong_ca_hash | all-zero hash | KUBE_JOIN_ENDPOINT, KUBE_JOIN_TOKEN | `none of the public keys` / `cluster CA found in cluster-info ConfigMap is invalid` |

A case whose parameters are not set is one SKIP record inside the suite result.
The suite SKIPs only when every case is skipped. A KUBE_JOIN_ENDPOINT that does
not accept a TCP connection is a FAIL; without python3 or an nc that supports
`-z` to probe it, the cases run and kubeadm's message decides.

## Discovery timeout

kubeadm join has no `--timeout` flag and refuses `--config` mixed with
`--token` or `--discovery-token-ca-cert-hash` (validation.go
`ValidateMixedArguments`). The suite therefore writes
a JoinConfiguration (`timeouts.discovery` in v1beta4, `discovery.timeout` in
v1beta2 and v1beta3; mode 600, removed after the run) with NEG_KUBEADM_TIMEOUT
and joins with `--config`. KUBEADM_EXTRA_ARGS may then hold only the flags
kubeadm accepts next to `--config` (`--ignore-preflight-errors`, `--v`,
`--skip-*`, ...); `--cri-socket` becomes `nodeRegistration.criSocket`. Any other
flag, or another config API, is a FAIL naming it, because the discovery bound
cannot be set. The console prints how the timeout was set.

Before the first join the wall clock is settled (`ensure_reasonable_clock`,
then `wait_for_time_sync`), because kubeadm checks the API server certificate
against it; the bounds use the monotonic clock.

## Verdicts

A case PASSes only when kubeadm reached preflight, preflight raised no fatal
error, the join failed inside NEG_TIMEOUT with the case's own rejection message,
and no kubelet.conf or active kubelet is left behind. FAIL: the join succeeded,
was killed on the bound, was refused before preflight (the bad input was never
tested), hit a fatal preflight error, was rejected for another reason, left
membership behind, the discovery timeout could not be set, `kubeadm reset -f`
failed, or the kernel fault scan counted a fault of the networking or container
path (it prints its parameters, the counted and not-counted blocks and a
summary). SKIP: not root, kubeadm or kubelet absent, or this device is already
a Kubernetes node (kubeadm reset would destroy it). Every case ends with
`kubeadm reset -f`; an interrupt stops a running join before the reset.
