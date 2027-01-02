# Docker_Compose_Stability

Repeated Docker Compose project cycles on one project name: up, fetch, restart, fetch, down -v on every iteration, with resource health (containers, networks, volumes, veth, dockerd descriptors and threads, MemAvailable) per iteration.

Level: stability. Image: base (qcom-multimedia-image with the virtualization
feature, which ships `docker-compose`). Needs root, a running Docker daemon and
either the `docker compose` plugin or `docker-compose`.

## What this test checks

- ITERATIONS cycles on one project name: up, fetch, restart, fetch, down -v
- a leaked volume would serve the previous iteration token and fail the fetch
- veth back to baseline after every iteration
- dockerd fds, threads and MemAvailable printed per iteration (fds and threads gated after a warm-up cycle: FAIL when they rise on at least 75% of the later iterations (2 or more samples) and the net growth is more than 2; MemAvailable reported only); FAIL when dockerd restarted during the run; when no dockerd process is found or fewer than 2 samples exist the console says the gate was not evaluated

## Image applicability

| Image | Packaging | Expectation |
|---|---|---|
| base (qcom-multimedia-image) | `qcom-multimedia-image.bb`: `${@bb.utils.contains('DISTRO_FEATURES', 'virtualization', 'docker-compose', '', d)}` and `packagegroup-container` | runs; docker CLI or compose missing: FAIL naming the packaging, because the image ships both (os-release ID `qcom-distro`, `poky`, `openembedded` or `oe`); a daemon that does not answer `docker info` within the readiness wait: FAIL with its service state and journal |
| overlay (Config 2) | same base package set plus the proprietary packages | runs as on base |
| debug, RT, catchall | ships docker-compose and packagegroup-container (qcom-base.inc sets the `virtualization` DISTRO_FEATURE for every qcom distro) | runs as on base; not dispatched separately |
| Debian (qcom-deb-images) | image ships `docker.io`; `docker-compose` (trixie, v2 with the CLI plugin) is installed through the shared package provider (`debian:package-set:docker-compose` in `Runner/config/pkg_command_map.conf`) | runs; no network uplink to install a missing package: SKIP with the reason; the install fails with an uplink: FAIL |
| Ubuntu (qcom-distro-images) | `docker.io` and `docker-compose-v2` (resolute universe) installed through the shared package provider (`ubuntu:package-set:docker-engine`, `docker-compose`) | as Debian |
| CentOS Stream 10 (kiwi) | not shipped: CentOS Stream 10 AppStream carries `podman` and `podman-docker`, no Docker Engine, and `kiwi/config.xml` installs none | SKIP: docker CLI not found, no `centos` package-set mapping |

## Parameters

| Option | YAML parameter | Meaning |
|---|---|---|
| `--image` | `IMAGE` | image whose busybox has wget plus httpd or nc -l; default: a local image built from the DUT busybox, plus the DUT python3 and the modules of the `srv.py` responder when that busybox has neither (no registry needed) |
| `--require-compose` | `REQUIRE_COMPOSE` | `true` turns a missing docker CLI or compose into FAIL on every OS; on the Yocto images it is a FAIL anyway (an unanswering daemon is always FAIL) |
| `--pull-timeout` | `PULL_TIMEOUT` | bound for pulling `--image` (60) |
| `--up-timeout` | `UP_TIMEOUT` | bound for one compose up/restart call (120) |
| `--out-dir` | - | evidence directory |
| `--iterations` | `ITERATIONS` | project cycles (1..200) |

## SKIP conditions

- docker CLI absent, or neither `docker compose` nor `docker-compose` answering `version`. On Debian and Ubuntu the suite first installs the missing package set (`docker-engine`, `docker-compose`, and `docker-compose-busybox` for the local image when the DUT has no busybox) through `lib_pkg_provider.sh`; it SKIPs only when the DUT has no network uplink for that, or on an image-managed OS (Yocto) or `TESTKIT_IMAGE_ONLY=1`.
- no image source: no `--image` and no busybox binary or tar on the DUT (ldd is optional, libraries come from /proc maps), or the image busybox lacks wget, or no web workload exists: a `--image` busybox without httpd and nc -l, or a locally built image whose DUT busybox has neither and the DUT has no python3. A staged python3 that does not start in the image is a FAIL.

A broken compose behaviour on a present installation is a FAIL. The docker CLI ships with its daemon (`packagegroup-container`), so the suite waits for `docker info` to answer (`DCP_DAEMON_WAIT`, 120 s in total, `DCP_DAEMON_TRY` 20 s per try, monotonic clock); a daemon still silent after that is a FAIL that prints `systemctl is-active docker docker.socket`, the unit status and the tail of its journal for this boot.

## Standalone usage

Copy the `Runner` tree to the target and run as root without LAVA:

```sh
cd Runner/suites/System/Docker_Compose_Stability
./run.sh
cat Docker_Compose_Stability.res
```

Every step, command, return code, output head, measured value and, on FAIL,
the compose ps/logs evidence and kernel fault blocks go to stdout. The YAML
parameters map to the options of the same name with the same defaults.

Web workload: a DUT busybox with `httpd`, or `nc -l` with `mkfifo`, `cat`
and `wc`, serves directly. When it has neither, as the Yocto image busybox
(openembedded-core `busybox/defconfig`: `# CONFIG_HTTPD is not set`,
`# CONFIG_NC_SERVER is not set`, no `tcpsvd` or `inetd`), the local image
also carries the DUT `python3` (pulled into the base image by
`packagegroup-qcom-test-pkgs` `python3-dbus` and `gstreamer1.0-python`) with
only the files its `srv.py` responder loads (interpreter, ELF interpreter,
mapped libraries, imported `os`/`socket`/`sys` modules). The client side stays
`busybox wget`.

Name resolution inside the containers needs the glibc NSS modules; the local
image copies them next to libc. Containers are started without publishing host
ports, so the suite cannot collide with host services. Every project it
creates is removed on exit, also after INT/TERM.
