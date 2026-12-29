# Cfs_Snapshotter

Validates ocicfs and the cfs-snapshotter on the DUT: the daemon is healthy,
`ocicfs` can pull and mount an image, and containerd can run a container on
the `cfs` snapshotter with fs-verity enforced.

## Applicability

The test decides SKIP before running any check:

| DUT state | Result |
|---|---|
| `containerd-cfs-grpc` is not installed | SKIP: the image does not ship cfs-snapshotter |
| PID 1 is not systemd | SKIP |
| `systemctl is-enabled cfs-snapshotter` does not report `enabled` | SKIP: the service is disabled on this image, as on SELinux builds |
| enabled, but `ocicfs`, `mkcomposefs` or `ctr` is missing | FAIL: broken install |
| enabled, but no network interface has an IPv4 address within 60 seconds | SKIP: the image registry is an external fixture; the log shows the state of each interface |

## What this test checks

The checks run in order and the test stops at the first failure:

1. `systemctl is-active cfs-snapshotter` succeeds.
2. `containerd-cfs-grpc -check`, given the flags the running daemon was
   started with, passes: mkcomposefs, fs-verity on the ocicfs store,
   containerd reachable and 2.1 or newer, and the containerd proxy plugin
   wiring. The same flags select the ocicfs store (`-ocicfs-root`) and the
   containerd socket (`-containerd-address`) for every later `ocicfs` and
   `ctr` command.
3. `ctr plugins ls` lists the `cfs` snapshotter as `ok`.
4. `ocicfs pull` fetches the image.
5. `ocicfs mount` mounts it, `/bin/sh` from the mount runs under `chroot`,
   and `ocicfs unmount` tears the mount down.
6. `ctr image pull --snapshotter cfs` pulls the image into a containerd
   namespace that this run creates, `cfs-test-<suffix>`, and a detached
   container running `sleep` starts.
7. The container's own root mount, read from `/proc/<task pid>/mountinfo`,
   is an overlay mounted with `verity=require`. This check is skipped when
   `ocicfs version` reports a verity state other than `enabled`.
8. The container writes a file in its root and reads it back.

Because check 4 already stored the image, the `ctr` pull in check 6 takes the
snapshotter's fast path. Layer conversion through the cfs differ is not
covered.

## Requirements

- Run as root: the test mounts filesystems and drives containerd.
- `containerd-cfs-grpc`, `ocicfs`, `mkcomposefs`, `ctr`, `chroot`, `awk`,
  `sed`, `grep` and `tail` on the DUT, with systemd as init.
- Network access to the image registry, with a correct system clock for TLS.
  The suite waits up to 60 seconds for an IPv4 uplink, then up to 60 seconds
  for time synchronization, and continues with a warning if the clock is
  still unsynchronized.
- The testkit `Runner` directory, including `init_env` and shared utilities,
  must be kept together.
- The working directory must be writable for the result file, logs and the
  mount directory.

## Options

| Option | LAVA parameter | Default |
|---|---|---|
| `--image REF` | `IMAGE` | `public.ecr.aws/docker/library/busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4` (busybox 1.38.0) |

An override must be a fully qualified reference, pinned by a sha256 digest,
to a multi-arch or native image that provides `/bin/sh` and `sleep`, for
example the same image on a lab mirror. An empty value keeps the default.
Any other value, and an unknown option, fails the test without being
logged.

## Running

From the repository root:

```sh
cd Runner/suites/System/Cfs_Snapshotter
./run.sh
./run.sh --image registry.example.com/library/busybox@sha256:<digest>
```

## Result semantics

- **PASS** when all checks pass, with check 7 passed or skipped for a store
  that runs without fs-verity.
- **SKIP** for the applicability cases above.
- **FAIL** when an applicable check fails, the install is incomplete, a
  command exceeds its deadline (300 seconds for each image pull, 30 or 60
  seconds for the others), or cleanup fails.

## Output

The test writes its result to `Cfs_Snapshotter.res` in the working directory;
the LAVA result ID is `Cfs_Snapshotter`. Each command's output is kept in a
`<step>.log` file in the same directory, for example `ocicfs-pull.log` and
`ctr-run.log`, and its last 60 lines are replayed in the test log with `<`
and `>` replaced by `(` and `)`, so that command output cannot form a LAVA
signal; the `.log` files are kept unchanged. The reasons for a verdict are
in the test log; the result file holds only the verdict. The script writes
a FAIL result before it loads the testkit, so a failure there does not
publish an earlier result. The temporary mount directory,
`cfs-test.<suffix>`, is also created there.

## Cleanup and DUT state

On every exit, including signals and expired deadlines, the test removes
what it created: the container and its task, the image, the leases of a
cut-off pull, and its own containerd namespace, any mount on its mount directory and the directory,
and the image's ocicfs reference when it was not in the store before the
pull. Other references added meanwhile are left alone: they belong to
whoever else pulls into the store. It does not run `ocicfs gc`, so the
image's objects stay in the store until the next gc. It does not restart
services, change the network configuration, or touch the Docker
configuration.
