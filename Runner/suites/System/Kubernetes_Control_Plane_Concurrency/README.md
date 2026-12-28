# Kubernetes_Control_Plane_Concurrency

Concurrent clients of one Kubernetes control plane (PRD PR78566).

A shared API server, scheduler and kubelet serve several clients at once in real use. N pod creations and M readers start together; each PID is waited.

## Standalone usage

Run as root on the container orchestration image, without LAVA or a network
(the control plane images and the test image must be preloaded or supplied as tars):

```sh
cd Runner/suites/System/Kubernetes_Control_Plane_Concurrency
./run.sh --pods 4 --readers 4
cat Kubernetes_Control_Plane_Concurrency.res
```

The verdict, the steps and the evidence print on stdout; `results/` keeps the
`kubeadm` logs.

## Sequence

1. Bring the control plane up, verified.
2. Start `--pods` `kubectl run` clients and `--readers` `kubectl get pods -A` loops together, `wait` each PID.
3. Require all pods Running, each log equal to its own marker, distinct pod IPs.
4. Delete all pods concurrently (`--wait`), none left.
5. kube-apiserver `restartCount` unchanged and all components Running.

## Cases

Creation overlap, reader overlap, Running, log isolation, IP uniqueness, concurrent delete, control plane health.

Result file: `Kubernetes_Control_Plane_Concurrency.res`. Build: container orchestration image
(`kubeadm`, `kubernetes`, `kubernetes-misc`, containerd) on the base or overlay
configuration it extends.

## Image matrix

| Image | kubeadm, kubelet, kubectl | containerd | Expectation |
| --- | --- | --- | --- |
| `qcom-container-orchestration-image` (`meta-qcom-distro` `recipes-products/images/qcom-container-orchestration-image.bb`: `require qcom-multimedia-proprietary-image.bb`, adds `kubeadm kubernetes kubernetes-misc packagegroup-containerd packagegroup-oci`) | shipped | shipped (`packagegroup-containerd`) | runs, a missing component is a FAIL of the packaging |
| base and overlay images without the container orchestration additions | absent by design | absent | SKIP naming the missing command |

The suite is meaningful only on the container orchestration image
(`build_requirement` container-orchestration). LAVA dispatches it there.

## SKIP conditions

Every SKIP prints its exact reason: not root, `kubeadm`, `kubelet` or `kubectl`
missing, no containerd or CRI-O socket, a control plane already present on the
DUT (never torn down), control plane images neither preloaded (`--image-tar`,
runtime cache) nor reachable at `--image-repository` / `KUBE_IMAGE_REPOSITORY`,
the test image absent (`--test-image-tar`), no CNI config and no `bridge` and
`host-local` plugins.

## Host changes and restore

The run turns swap off, sets `net.ipv4.ip_forward` and
`net.bridge.bridge-nf-call-iptables` to 1 (loading `br_netfilter`), writes
`/etc/cni/net.d/99-testkit-k8s.conflist` with bridge `tkcni0` when no CNI config
exists, and runs `kubeadm init`. On exit, including a signal, it runs
`kubeadm reset -f`, removes the CNI config and bridge, drops the KUBE-* and CNI-*
iptables lines, restores the saved sysctl values and swap, and stops kubelet when
it was stopped before. The DUT keeps no control plane afterwards.

## Common options

`--pod-cidr`, `--cri-socket`, `--image-repository` (env `KUBE_IMAGE_REPOSITORY`),
`--image-tar`, `--test-image`, `--test-image-tar`, `--wait-timeout`,
`--init-timeout`, `--ignore-preflight`. A bad option publishes FAIL in the `.res`.
