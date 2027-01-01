# Kubernetes_Control_Plane_Validation

Sanity validation of a single-node Kubernetes control plane (PRD PR78566).

Bring-up through `kubeadm init` on the DUT, the four control plane pods, node readiness, a workload pod and a clean `kubeadm reset`.

## Standalone usage

Run as root on the container orchestration image, without LAVA. The control
plane images come from the runtime, `--image-tar`, `--image-repository` or the
default registry (network needed); the test image is built from the DUT busybox:

```sh
cd Runner/suites/System/Kubernetes_Control_Plane_Validation
./run.sh
cat Kubernetes_Control_Plane_Validation.res
```

The verdict, the steps and the evidence print on stdout; `results/` keeps the
`kubeadm` logs.

## Sequence

1. Clock seeded (ensure_reasonable_clock, then wait_for_time_sync), preflight (SKIP conditions below), kernel log baseline.
2. `kubeadm init --kubernetes-version=<upstream release> --pod-network-cidr=<CIDR> --cri-socket=unix://<socket>` (plus `--image-repository` when given), untaint the node.
3. Wait, bounded by `--wait-timeout`, for the `component=` pods of kube-apiserver, etcd, kube-scheduler and kube-controller-manager to be Running and ready and to stay so for one probe period, then the node Ready and the `default` ServiceAccount.
4. `/readyz`, node count, `kubectl run` a pod from the local image with `imagePullPolicy=Never`, require Running on the node and its logs.
5. `kubeadm reset -f`, host restore, verify nothing is left and the API is gone. Kernel fault scan limited to veth, bridge, netfilter, overlay and cgroup.

## Cases

Cluster up, four components, node Ready, default ServiceAccount, `/readyz`, single node, pod Running, scheduling, logs, clean reset, no API afterwards, kernel faults (15 PASS records).

Result file: `Kubernetes_Control_Plane_Validation.res`. Build: container orchestration image
(`kubeadm`, `kubernetes`, `kubernetes-misc`, containerd) on the base or overlay
configuration it extends.

## Image matrix

| Image | kubeadm, kubelet, kubectl | containerd | Expectation |
| --- | --- | --- | --- |
| `qcom-container-orchestration-image` (`meta-qcom-distro` `recipes-products/images/qcom-container-orchestration-image.bb`: `require qcom-multimedia-proprietary-image.bb`, adds `kubeadm kubernetes kubernetes-misc packagegroup-containerd packagegroup-oci`) | shipped | shipped (`packagegroup-containerd`) | runs, a missing component is a FAIL of the packaging |
| base and overlay images without the container orchestration additions | absent by design | absent | SKIP naming the missing command |

The suite is meaningful only on the container orchestration image
(`build_requirement` container-orchestration). LAVA dispatches it there.

## Control plane images

Before any pull the suite settles the wall clock (`ensure_reasonable_clock`, then `wait_for_time_sync`), because the registry's TLS certificates are checked against it and the board clock can read 1970 this early in a boot. Durations stay on the monotonic clock. After the node is Ready, the suite also waits for the controller-manager to create the `default` ServiceAccount, since the API server admits no pod before it exists. A ServiceAccount still missing after `--wait-timeout` is a FAIL.

The image ships the Kubernetes binaries but no control plane container images.
`meta-virtualization` `recipes-containers/kubernetes/kubernetes_git.bb` builds
`make cross` (release-1.38 branch, `PV = "1.37.0+git"`) and packages `kubeadm`,
`kubelet`, `kubectl` and, in `kubernetes-misc` (`FILES:${PN}-misc = "${bindir}"`),
the remaining server binaries; it installs no image tarball, and no etcd recipe
exists in the layer. `kubeadm init` therefore pulls `kube-apiserver`,
`kube-controller-manager`, `kube-scheduler`, `kube-proxy`, `coredns`, `pause`
and `etcd` from `registry.k8s.io` into containerd (`packagegroup-containerd`,
the CRI on this image).

A Yocto build from git reports `kubeadm version` `v1.37.0-15+<sha>-dirty`, which
kubeadm turns into image tags such as `v1.37.0-15.0` that the registry does not
have. The suite passes `--kubernetes-version` with the upstream release
(`v1.37.0`, the `-N+sha`/`-N.N` suffix stripped; `--kubernetes-version`
overrides it) to `kubeadm config images list/pull` and `kubeadm init`. The
suffix counts commits after the `v1.37.0` tag, so the kubelet and the control
plane share the 1.37 minor. A build past an unpublished `-rc.0`/`-beta.0`/
`-alpha.0` tag maps to the previous patch release; a preload tagged with
kubeadm's own default version is used as it is.

Images present in the runtime (or imported from `--image-tar`) are used as
they are. Missing images are pulled from `--image-repository` when given, else
from the default registry when `check_network_status` finds an uplink. The test
pod image is built on the DUT from its busybox (docker-archive imported with
`ctr -n k8s.io images import`, removed on exit) when the runtime does not have
it, so no registry is needed for it.

## SKIP conditions

Every SKIP prints its exact reason: not root, `kubeadm`, `kubelet` or `kubectl`
missing, no containerd or CRI-O socket, a control plane already present on the
DUT (never torn down), no CNI config and no `bridge` and `host-local` plugins,
or control plane images missing with no network and no preload: no uplink with
an IPv4 address (or an uplink where neither the reachability probe nor the
registry answers), no `--image-tar` and no `--image-repository`. That SKIP
prints the network probe, the missing images and the binaries the image ships.

FAIL instead: a pull that fails with the network up (the pull log tail is
printed), an unparsable `kubeadm version` without `--kubernetes-version`, or a
test image that cannot be built and imported.

## Host changes and restore

The run turns swap off, sets `net.ipv4.ip_forward` and
`net.bridge.bridge-nf-call-iptables` to 1 (loading `br_netfilter` when it is not
loaded), writes `/etc/cni/net.d/99-testkit-k8s.conflist` with bridge `tkcni0`
when no CNI config exists, and runs `kubeadm init`. It also saves the tunables
kubelet and kube-proxy rewrite on their own: `vm.overcommit_memory`,
`vm.panic_on_oom`, `kernel.panic`, `kernel.panic_on_oops`,
`kernel.keys.root_maxkeys`, `kernel.keys.root_maxbytes`,
`net.ipv4.conf.all.route_localnet` and, when present before the run,
`net.netfilter.nf_conntrack_max`, `nf_conntrack_tcp_timeout_established` and
`nf_conntrack_tcp_timeout_close_wait` (when `nf_conntrack` is loaded only during
the run, their values are printed at teardown and left as kube-proxy set them). On exit, including a signal, it runs
`kubeadm reset -f`, removes the CNI config and bridge, drops the KUBE-* and CNI-*
iptables lines, writes back and reads back every saved sysctl, turns swap back
on, unloads `br_netfilter` with `rmmod` when the run loaded it (the `bridge`,
`stp` and `llc` modules it pulled in stay loaded and are printed), and stops
kubelet when it was stopped before. A value that does not read back, a swap device missing from
`/proc/swaps`, a bridge left behind or KUBE-/CNI- iptables lines left beyond the
saved ruleset make the teardown record FAIL and name what was left. The DUT
keeps no control plane afterwards.

## Common options

`--pod-cidr`, `--cri-socket`, `--image-repository` (env `KUBE_IMAGE_REPOSITORY`),
`--image-tar`, `--test-image`, `--test-image-tar`, `--wait-timeout`,
`--init-timeout`, `--ignore-preflight`, `--kubernetes-version`
(`K8S_KUBERNETES_VERSION`, used as given), `--pull-timeout`
(`K8S_PULL_TIMEOUT`, default 900). A bad option publishes FAIL in the `.res`.
