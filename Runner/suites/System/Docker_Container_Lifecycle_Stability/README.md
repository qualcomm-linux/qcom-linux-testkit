# Docker_Container_Lifecycle_Stability

Docker container lifecycle repetition on images that ship docker (qcom-multimedia-image and the overlay image built on it): every step verified on each iteration, no veth or mount leak, daemon identity unchanged. Level: stability. PRD: PR78561.

## Cases

Repeats the full lifecycle (run -d, ps Up, logs, exec, diff, stop, start, kill 137, rm) for ITERATIONS iterations or DURATION seconds, bounded by BUDGET seconds (FAIL when exceeded). Iteration 1 is the warm-up baseline.
After the run it compares veth interfaces and mounts under the Docker root with that baseline (only gated when the number of containers is unchanged, so other docker clients do not cause a false FAIL), checks that the dockerd pid did not change and reports dockerd open fds and MemAvailable (an fd goal only through FD_GROWTH_MAX). Per-iteration data is printed and written to `iterations.csv`.

## Image applicability

| Image | Docker present | Result |
|---|---|---|
| base multimedia image (qcom-multimedia-image) and the overlay image built on it (qcom-multimedia-proprietary-image, which requires qcom-multimedia-image.bb) | `packagegroup-container` (meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` adds it, with `docker-compose`, when `DISTRO_FEATURES` has `virtualization`, which `conf/distro/include/qcom-base.inc` sets) | runs |
| qcom-console-image and qcom-minimal-image | no docker: qcom-console-image.bb adds only `packagegroup-qcom-virtualization` (libvirt, qemu, swtpm), not `packagegroup-container` | SKIP "docker CLI not found", or FAIL with `REQUIRE_DOCKER=true` |
| image without `virtualization` | no docker CLI | SKIP, or FAIL with `REQUIRE_DOCKER=true` |
| Debian trixie (qcom-debian-images) | `docker.io` in the rootfs | runs |
| Ubuntu resolute server (qcom-distro-images) | not in the rootfs; `docker.io` is installed at runtime from the configured `universe` source through `Runner/config/pkg_command_map.conf` (`ubuntu:docker=docker.io`), after the clock is checked and time sync is awaited | runs on a target with a network uplink; SKIP with "the target has no network uplink" otherwise, or FAIL with `REQUIRE_DOCKER=true` |
| CentOS | not mapped, not installed | SKIP, or FAIL with `REQUIRE_DOCKER=true` |

Docker is a container-runtime feature of the images; the suite needs no overlay-only package. Yocto images stay image-only: a missing docker CLI is never installed there. On Debian and Ubuntu a missing CLI is installed through the package provider (disabled with `TESTKIT_IMAGE_ONLY=1`), then `docker.socket` and `docker.service` are started with bounded `systemctl` calls. When the image ships the docker daemon (a `dockerd` executable or a `docker.service` unit) but `docker info` fails or does not answer, the suite FAILs and prints the unit state and the last daemon journal lines: the runtime is shipped but unusable. A daemon that does not answer after a runtime install is a FAIL too. A docker CLI without any shipped daemon, or a daemon socket the running user may not open (permission denied), is a SKIP naming that reason (FAIL with `REQUIRE_DOCKER=true`).

## Image source

`IMAGE` is used when present locally, else pulled within `PULL_TIMEOUT` seconds. When it is empty or cannot be pulled (CI boards have no uplink), a local image is built with `docker import` from a rootfs holding the DUT `busybox` and its applet links, or, on images without busybox (Debian, Ubuntu, CentOS), the DUT's own `sh sleep true false cat touch ls pwd` binaries; either way with the shared libraries and loader they need. Without a registry and without either source the suite SKIPs ("no image source"). An image that cannot run `sh -c` is a FAIL.

## Parameters

| Option / env | Default | Meaning |
|---|---|---|
| `--image` / IMAGE | empty | image reference |
| `--require-docker` / REQUIRE_DOCKER | false | FAIL instead of SKIP when docker or an image source is missing |
| `--pull-timeout` / PULL_TIMEOUT | 60 | seconds for pulling IMAGE |
| `--stop-timeout` / STOP_TIMEOUT | 5 | `docker stop -t` value |
| `--out-dir` / OUT_DIR | `results/Docker_Container_Lifecycle_Stability` | evidence directory |
| `--iterations` / ITERATIONS | 10 | iterations (at least 2) |
| `--duration` / DURATION | 0 | seconds, replaces the count when > 0 |
| `--budget` / BUDGET | 600 | FAIL when the run needs longer |
| `--fd-growth-max` / FD_GROWTH_MAX | none | optional dockerd fd growth goal |

## Result semantics

PASS when every check matches. FAIL on a state mismatch, a failed or timed-out docker call (each call is bounded) or a kernel fault block attributed to overlayfs, veth, netfilter, cgroup or the docker tasks. SKIP when the docker CLI, a shipped daemon or an image source is missing, or the socket is not open to the user. A refusal the test expects (a missing or removed container, a stopped container, an invalid name, a missing image) must fail within its limit with the documented message; a timeout or another error is a FAIL. Every docker command is printed, shell-quoted, before it runs, with its return code and first output lines after it; the repeated loops of the concurrency, stability and KPI suites print their command sequence once and then only the failing calls.

## Standalone usage

```sh
cd Runner/suites/System/Docker_Container_Lifecycle_Stability
./run.sh                       # same defaults as the LAVA YAML
./run.sh --require-docker true # FAIL when docker is absent
cat Docker_Container_Lifecycle_Stability.res
```

The container names carry a run id and the label `testkit-docker=<id>`; the containers and the locally built image are removed on exit and on HUP, INT or TERM.
