# Docker_Container_Error_Validation

Docker container error and boundary paths on images that ship docker (qcom-multimedia-image and the overlay image built on it): missing containers, duplicate names, rm without -f, stopped-container operations, exit status mapping 7 and 127, stop timeout for a SIGTERM-ignoring process. Level: functional. PRD: PR78561.

## Cases

A. inspect, stop, start, kill, rm, logs, diff, restart, pause, unpause and exec of a missing container fail with `No such`. B. A duplicate name is rejected with a conflict and the original keeps its id and state.
C. `rm` of a running container without `-f` is refused. D. `start` of a running container is rc 0 and does not restart it. E. `exec` and `kill` on a stopped container fail.
F. A missing image (`--pull=never`) and an invalid name create no container. G. `docker run` returns the command status (7) and 127 for a missing command (docker run reference exit codes).
H. `docker stop -t 3` of a SIGTERM-ignoring PID 1 waits the timeout and ends with ExitCode 137.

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
| `--out-dir` / OUT_DIR | `results/Docker_Container_Error_Validation` | evidence directory |

## Result semantics

PASS when every check matches. FAIL on a state mismatch, a failed or timed-out docker call (each call is bounded) or a kernel fault block attributed to overlayfs, veth, netfilter, cgroup or the docker tasks. SKIP when the docker CLI, a shipped daemon or an image source is missing, or the socket is not open to the user. A refusal the test expects (a missing or removed container, a stopped container, an invalid name, a missing image) must fail within its limit with the documented message; a timeout or another error is a FAIL. Every docker command is printed, shell-quoted, before it runs, with its return code and first output lines after it; the repeated loops of the concurrency, stability and KPI suites print their command sequence once and then only the failing calls.

## Standalone usage

```sh
cd Runner/suites/System/Docker_Container_Error_Validation
./run.sh                       # same defaults as the LAVA YAML
./run.sh --require-docker true # FAIL when docker is absent
cat Docker_Container_Error_Validation.res
```

The container names carry a run id and the label `testkit-docker=<id>`; the containers and the locally built image are removed on exit and on HUP, INT or TERM.
