# Docker_Image_Lifecycle_Validation

Sanity of the docker image lifecycle on a scratch image committed from a local source image: docker images lists repo:tag with its image ID, docker save writes a tar with manifest.json, config and layers, docker rmi makes the image absent, docker load prints Loaded image and restores the same image ID, a container of the loaded image runs and exits 0, rmi of an image used by a container is refused without -f and the final rmi cleans up.

Level: functional. Image: base build, also on overlay and container-orchestration images (see Image matrix).

## What this suite checks

- `docker images` (table and `--format`) lists the scratch `repo:tag` with the first 12 digits of its image ID.
- `docker save -o` writes a tar with `manifest.json`, a config file, the tag in RepoTags and every named layer.
- `docker rmi` untags and deletes the image; it is absent from the listing and `docker image inspect`.
- `docker load -i` prints `Loaded image`, the tag is back and the image ID equals the saved one.
- `docker run` of the loaded image exits 0 and `docker inspect` of the container records exit code 0 and the same image ID.
- `docker rmi` of the tag while the container exists is refused (names the container) and leaves the image intact.
- After removing the container the final `docker rmi` removes the image and ID.

## Image source and scratch images

The suite never saves or removes an image the board needs. It commits a scratch image `dil-test/img:<run>-<name>` (label `dil.run=<run>`) from a container of a local source image, so the scratch image has its own image ID and one tag. The source is `--image`, the images of `--image-tar` (loaded when absent and removed at the end) or the first local image that runs `true`. Boards have no network uplink by default, so nothing is pulled. Everything labelled with the run id is removed on exit, including after an interrupt.

## Image matrix

| Image | docker | Expectation |
|---|---|---|
| base (qcom-multimedia-image) | packagegroup-container when DISTRO_FEATURES has virtualization | runs; docker CLI absent SKIPs, docker present but daemon unreachable SKIPs (documented spec), a failed step FAILs |
| overlay / Config 2 (qcom-multimedia-proprietary-image, requires qcom-multimedia-image) | same as base | same as base |
| container orchestration (qcom-container-orchestration-image, adds packagegroup-containerd, packagegroup-oci, cfs-snapshotter; docker-cfs-snapshotter.conf sets DOCKER_DRIVER=cfs) | shipped | same; the cfs storage driver is validated on hardware, see the PR body |

Packaging evidence: meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (docker-compose and packagegroup-container under the virtualization distro feature), `qcom-container-orchestration-image.bb` (adds packagegroup-containerd and packagegroup-oci) and `recipes-containers/cfs-snapshotter/files/docker-cfs-snapshotter.conf`.

## Parameters

| LAVA param | Option | Default | Meaning |
|---|---|---|---|
| IMAGE | `--image` | unset | local source image, default the first runnable local image |
| IMAGE_TAR | `--image-tar` | unset | docker save archive providing the source image (loaded when absent, removed at the end) |
| CMD_TIMEOUT | `--cmd-timeout` | 120 | deadline of every docker command in seconds |

## SKIP conditions

- `docker` CLI not found, or the daemon does not answer `docker version`.
- `--image` or the images of `--image-tar` are not present or no container command (default, `true`, `/bin/true`, `sh -c true`) exits 0, or no runnable local image exists and no source was given.
- Free space in the work directory (`DIMG_TMPDIR`, default `/var/tmp`) is below three archives of the source image.

Case-level SKIPs are printed with their reason (no `sh`/`cat`, no `sleep`, archive too small to truncate).

## Standalone usage

Copy the Runner tree to the board and run:

```sh
cd Runner/suites/System/Docker_Image_Lifecycle_Validation
./run.sh --help
./run.sh
```

No LAVA, network or controller is needed. The verdict is written to `Docker_Image_Lifecycle_Validation.res` and the same lines go to stdout. Evidence is kept under `results/`. Every docker command, its exit status, duration and output tail are printed on the console.

## Result semantics

- PASS: every step matched; the kernel log shows no fault attributed to overlay, ext4, f2fs, erofs, squashfs, dockerd, containerd or runc.
- FAIL: a command failed or an ID, listing or archive did not match, the output of the failing step is printed.
- SKIP: see above.
