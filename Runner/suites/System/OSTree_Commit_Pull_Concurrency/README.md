# OSTree_Commit_Pull_Concurrency

Concurrency, non-destructive. Needs a catchall (OSTree) image.

An OTA client, a provisioning script and an operator can import the same
commit at the same time. This suite starts `--workers` concurrent
`ostree pull-local --untrusted <bundle> <ref>` clients into one shared scratch
repository while an `dd ... conv=fsync` writer keeps the same filesystem busy,
then requires:

- every client to exit 0 before the `--timeout` deadline (a client still
  running is reported as a hang or lock contention, with the `ps` listing),
- `ostree fsck` of the shared repository to exit 0,
- the ref to resolve to the bundle's checksum and `version`,
- no `ostree` process to remain after the clients returned.

Each of `--rounds` rounds uses a fresh repository, so every round imports
every object again. The bundle is unpacked once (see
[OSTree_Commit_Pull_Local](../OSTree_Commit_Pull_Local/README.md) for its
format and provenance). Nothing outside a private scratch directory below
`--work-dir` is written; only that directory is removed at exit, and the
clients, their ostree processes and the writer are stopped on every exit path.

## Why concurrent pulls must all succeed

Every pull runs in a repository transaction, which takes the repository lock
shared ([ostree-repo-commit.c L1823](https://github.com/ostreedev/ostree/blob/0f8a717e591a26e03c2240026a7e06c68beee196/src/libostree/ostree-repo-commit.c#L1823));
only prune takes it exclusive
([ostree-repo-prune.c L216](https://github.com/ostreedev/ostree/blob/0f8a717e591a26e03c2240026a7e06c68beee196/src/libostree/ostree-repo-prune.c#L216)).
Locking is on by default with a 300 s `lock-timeout-secs`
([ostree-repo.c L3148-L3159](https://github.com/ostreedev/ostree/blob/0f8a717e591a26e03c2240026a7e06c68beee196/src/libostree/ostree-repo.c#L3148-L3159)).
Concurrent importers of the same objects are therefore a supported pattern,
and a failure, corruption or hang is a FAIL.

## Standalone usage

```sh
cd Runner/suites/System/OSTree_Commit_Pull_Concurrency
./run.sh --bundle /path/to/qcom-multimedia-image-<machine>.rootfs.ostreecommit.tar.zst
cat OSTree_Commit_Pull_Concurrency.res
```

## Parameters

| Option | YAML param | Default | Meaning |
|---|---|---|---|
| `--bundle FILE` | `OSTREE_COMMIT_BASE` | staged by the controller | commit bundle of the same build |
| `--ref NAME` | `REF` | the bundle's only ref | ref to pull when the bundle holds several |
| `--workers N` | `WORKERS` | `auto` (or `0`) = online CPUs (`nproc`) capped to 2..4 | concurrent clients |
| `--rounds N` | `ROUNDS` | `3` | rounds, each in a fresh repository |
| `--timeout S` | `TIMEOUT_S` | `900` | deadline of the unpack, of each round's pulls and of each fsck |
| `--io-load 0\|1` | `IO_LOAD` | `1` | fsync'd 64 MiB `dd` passes on the same filesystem during the pulls |
| `--work-dir DIR` | | `work/` | where the private scratch directory (`ostree-pull.XXXXXX`) is created; only that directory is removed at exit |

The bound: 2 to 4 clients, chosen to overlap transactions without turning the
suite into a storage benchmark, and 3 rounds. Every client stages the whole
commit in its own transaction before it commits, so the filesystem needs about
(clients + 1) times the bundle's decompressed size plus 128 MiB; the console
prints the computed need.

## Image applicability

Same as [OSTree_Commit_Pull_Local](../OSTree_Commit_Pull_Local/README.md#image-applicability):
runs on qcom-distro-catchall base and overlay images; the controller excludes
it on qcom-distro, performance, debug and the native Debian, Ubuntu and CentOS
images, which do not boot OSTree.

## Results

- FAIL: no or unreadable bundle, missing `zstd`/`tar` on an OSTree-booted
  image, too little space, a client exiting non-zero or still running at the
  deadline, fsck failure, ref/checksum/version mismatch, a leaked `ostree`
  process.
- SKIP: `ostree` is not installed (not a sota image), or `zstd`/`tar` are
  missing on a non-OSTree image.
