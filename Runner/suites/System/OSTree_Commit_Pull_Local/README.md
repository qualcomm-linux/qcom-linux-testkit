# OSTree_Commit_Pull_Local

Functional, non-destructive. Needs a catchall (OSTree) image.

Pull the OSTree commit that the same build published into a scratch
repository below the test directory and check it:

1. Unpack the bundle (`zstd -d`, then `tar -x`, each bounded) and read its
   ref from `refs/heads` on disk.
2. `ostree refs`, `ostree rev-parse` and `ostree show` on the unpacked
   bundle agree with that ref and checksum, and the commit carries `version`
   metadata.
3. `ostree init --mode=archive` a scratch repository, then
   `ostree pull-local --untrusted <bundle> <ref>`. `--untrusted` sets
   `OSTREE_REPO_PULL_FLAGS_UNTRUSTED`, so every imported object is checksummed
   ([ot-builtin-pull-local.c](https://github.com/ostreedev/ostree/blob/0f8a717e591a26e03c2240026a7e06c68beee196/src/ostree/ot-builtin-pull-local.c#L124-L125)).
4. `ostree fsck` of the scratch repository exits 0.
5. The scratch repository lists the ref, which resolves to the bundle's
   checksum, and the commit's `version` equals the bundle's.

Nothing outside a private scratch directory below `--work-dir` (default
`work/` beside `run.sh`) is written, and only that private directory is
removed at exit. Every command, its exit status and output
are printed to stdout.

## The bundle

`<image>-<machine>.rootfs.ostreecommit.tar.zst` is the zstd tar of the
archive-mode build repository
([image_types_ostree.bbclass](https://github.com/uptane/meta-updater/blob/f47c08b1c167994557db2217d95dd6ba596483a3/classes/image_types_ostree.bbclass#L28)
`TAR_IMAGE_ROOTFS:task-image-ostreecommit`, `IMAGE_CMD:ostreecommit` at
[L241-L261](https://github.com/uptane/meta-updater/blob/f47c08b1c167994557db2217d95dd6ba596483a3/classes/image_types_ostree.bbclass#L241-L261):
`ostree init --mode=archive-z2`, `ostree commit --branch=${OSTREE_BRANCHNAME}
--add-metadata-string=version=...`). `OSTREE_BRANCHNAME` defaults to the
machine name
([sota.bbclass L34](https://github.com/uptane/meta-updater/blob/f47c08b1c167994557db2217d95dd6ba596483a3/classes/sota.bbclass#L34)).
It is published when `BUILD_OSTREE_REPO_TARBALL = "1"`
([sota.bbclass L23](https://github.com/uptane/meta-updater/blob/f47c08b1c167994557db2217d95dd6ba596483a3/classes/sota.bbclass#L23)),
which qcom-distro-catchall sets through
[qcom-distro-sota.inc L11](https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/conf/distro/include/qcom-distro-sota.inc#L11).

In LAVA the controller pins the bundle of the flashed image's producer run,
distro and machine (`testkit.ostree_commit.variants: [proprietary]` in the
YAML), stages it under `/home/testkit-media/ostree/` and passes the path as
`OSTREE_COMMIT_PROPRIETARY`. On any distro other than qcom-distro-catchall the
controller excludes the suite ("OSTree suites need an OSTree
(qcom-distro-catchall) image").

## Standalone usage

```sh
cd Runner/suites/System/OSTree_Commit_Pull_Local
./run.sh --bundle /path/to/qcom-multimedia-proprietary-image-<machine>.rootfs.ostreecommit.tar.zst
cat OSTree_Commit_Pull_Local.res
```

## Parameters

| Option | YAML param | Default | Meaning |
|---|---|---|---|
| `--bundle FILE` | `OSTREE_COMMIT_PROPRIETARY` | staged by the controller | commit bundle of the same build |
| `--ref NAME` | `REF` | the bundle's only ref | ref to pull when the bundle holds several |
| `--timeout S` | `TIMEOUT_S` | `900` | deadline of each unpack, pull and fsck step |
| `--work-dir DIR` | | `work/` | where the private scratch directory (`ostree-pull.XXXXXX`) is created; only that directory is removed at exit |
| `--keep-work 0\|1` | | `0` | keep the scratch directory |

The scratch filesystem needs about twice the bundle's decompressed size
(`zstd -lv`), plus 64 MiB; the suite FAILs with `df` output when it has less.
On OSTree images `/var` is on the sysroot, which `systemd-growfs /sysroot`
grows to the partition on first boot
([20-sota-growfs-root.conf](https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/recipes-bsp/resize-rootfs/files/20-sota-growfs-root.conf)).

## Image applicability

| Image | ostree, zstd | Bundle | Result |
|---|---|---|---|
| qcom-distro-catchall base (`qcom-multimedia-image`) | shipped: `IMAGE_INSTALL:append:sota` adds `ostree` and, with `BUILD_OSTREE_REPO_TARBALL`, `zstd` ([sota.bbclass L14-L18](https://github.com/uptane/meta-updater/blob/f47c08b1c167994557db2217d95dd6ba596483a3/classes/sota.bbclass#L14-L18)) | proprietary bundle of the same run | runs |
| qcom-distro-catchall overlay (`qcom-multimedia-proprietary-image`) | same | same | runs |
| qcom-distro (meta-qcom-main), performance, debug | not shipped (no `sota` distro feature) | not published | excluded by the controller; standalone: SKIP when `ostree` is absent |
| Debian, Ubuntu, CentOS | not OSTree images | not published | not applicable, excluded by the controller |

## Results

- FAIL: no `--bundle`, an unreadable bundle, missing `zstd`/`tar` on an
  OSTree-booted image (sota ships zstd with the bundle), too little space, an
  unpack, pull or fsck failure or deadline, a ref, checksum or version mismatch.
- SKIP: `ostree` is not installed (the image is not a sota image, see the
  packaging line above), or `zstd`/`tar` are missing on a non-OSTree image.
