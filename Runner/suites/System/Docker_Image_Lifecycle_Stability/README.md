# Docker_Image_Lifecycle_Stability

Repeated docker save, rmi, load and container run cycles on one scratch image with per-cycle checks of the image ID, listing and exit status, and run-wide checks of dockerd open files, dockerd and containerd VmRSS growth, size of the docker and containerd image store and daemon responsiveness.

Level: stability. Image: base build, also on overlay and container-orchestration images (see Image matrix).

## What this suite checks

- Every cycle: save, rmi, load and run succeed, the tag is absent after rmi, the ID after load equals the original and one labelled tag is listed.
- A per-cycle table (timings, dockerd fds, MemAvailable (informational), VmRSS, used kB, labelled images) is printed and kept in results/.
- Open-file, memory and space growth stay under the limits; the daemon answers afterwards. The limits are parameters; defaults leave room for transient connections and caches.

## Image source and scratch images

The suite never saves or removes an image the board needs. It commits a scratch image `dil-test/img:<run>-<name>` (label `dil.run=<run>`) from a container of a local source image, so the scratch image has its own image ID and one tag. The source is `--image`, the images of `--image-tar` (loaded when absent and removed at the end) or the first local image that runs `true`. The images ship no container image and boards have no network uplink by default, so nothing is pulled: when the store holds no runnable image the suite builds the source offline. It copies the board's own `sh`, `true`, `cat` and `sleep` (busybox or coreutils, whatever `/bin` and `/usr/bin` hold) and their shared libraries (`ldd`, or the dynamic loader's `--list`) into a root tree, imports it with `docker import` as `dil-src/rootfs:<run>` (`CMD ["/bin/true"]`) and removes it at the end. The console lists the tree, the library path and the archive size. A failed `docker import`, or an imported image whose container does not exit 0, is a FAIL. Everything labelled with the run id is removed on exit, including after an interrupt.

## Image matrix

| Image | docker | Expectation |
|---|---|---|
| base (qcom-multimedia-image) | packagegroup-container when DISTRO_FEATURES has virtualization | runs; docker CLI absent SKIPs, docker present but daemon unreachable SKIPs (documented spec), a failed step FAILs |
| overlay / Config 2 (qcom-multimedia-proprietary-image, requires qcom-multimedia-image) | same as base | same as base |
| container orchestration (qcom-container-orchestration-image, adds packagegroup-containerd, packagegroup-oci, cfs-snapshotter and ocicfs; docker uses cfs only when cfs-snapshotter is built with PACKAGECONFIG docker-default, whose docker-cfs-snapshotter.conf sets DOCKER_DRIVER=cfs, else its default containerd overlayfs store) | shipped | same as overlay |

Packaging evidence: meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (docker-compose and packagegroup-container under the virtualization distro feature), `qcom-container-orchestration-image.bb` (adds packagegroup-containerd, packagegroup-oci, cfs-snapshotter and ocicfs) and `recipes-containers/cfs-snapshotter/cfs-snapshotter_0.6.0.bb` (installs the docker-cfs-snapshotter.conf drop-in only with PACKAGECONFIG docker-default, empty by default).

## Parameters

| LAVA param | Option | Default | Meaning |
|---|---|---|---|
| IMAGE | `--image` | unset | local source image, default the first runnable local image, else one built offline from the board's binaries |
| IMAGE_TAR | `--image-tar` | unset | docker save archive providing the source image (loaded when absent, removed at the end) |
| WORK_DIR | `--work-dir` | unset | directory for the archives and command output, default a new `dil-work.*` directory under the current directory |
| CMD_TIMEOUT | `--cmd-timeout` | 120 | deadline of every docker command in seconds |
| ITERATIONS | `--iterations` | 10 | cycles |
| DURATION | `--duration` | 0 | seconds to keep cycling, 0 uses ITERATIONS only |
| FD_GROWTH_MAX | `--fd-growth-max` | 32 | allowed growth of dockerd open files after the first cycle |
| SPACE_GROWTH_KB | `--space-growth-kb` | 65536 | allowed growth of the image store size (du, kB) after cycle 1: the docker root, plus the containerd root with the containerd image store, plus the cfs snapshotter and ocicfs roots with the cfs driver |
| MEM_GROWTH_KB | `--mem-growth-kb` | 65536 | allowed dockerd+containerd VmRSS growth after cycle 1, kB |

## SKIP conditions

- `docker` CLI not found, or the daemon does not answer `docker version`.
- `--image` or the images of `--image-tar` are not present, or no container command (default, `true`, `/bin/true`, `sh -c true`) of the given image exits 0.
- No runnable local image, no source given and no `sh` binary on the board to build one offline (not seen on any supported image).
- Free space in the work directory (`--work-dir`, default a new `dil-work.*` directory under the current directory) is below three archives of the source image.

Case-level SKIPs are printed with their reason (no `sh`/`cat`, no `sleep`, archive too small to truncate).

## Standalone usage

Copy the Runner tree to the board and run:

```sh
cd Runner/suites/System/Docker_Image_Lifecycle_Stability
./run.sh --help
./run.sh
```

No LAVA, network or controller is needed. The verdict is written to `Docker_Image_Lifecycle_Stability.res` and the same lines go to stdout. Evidence is kept under `results/`. Every docker command, its exit status, duration and output tail are printed on the console.

## Result semantics

- PASS: every step matched; the kernel log shows no fault attributed to overlay, ext4, f2fs, erofs, squashfs, dockerd, containerd or runc.
- FAIL: a command failed or an ID, listing or archive did not match, the output of the failing step is printed.
- SKIP: see above.
