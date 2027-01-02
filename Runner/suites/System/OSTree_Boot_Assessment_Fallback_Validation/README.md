# OSTree_Boot_Assessment_Fallback_Validation

This suite checks that the boot loader abandons an OSTree deployment that
fails its boot health check, without any operator action. This is the
automatic rollback of an unhealthy update.

On QLI the mechanism is systemd boot assessment. Torizon and other images use
greenboot and the U-Boot `bootcount` environment for the same job.

- ostree writes the entry of a new deployment as `ostree-<n>+<tries>.conf`
  (`sysroot.boot-counting-tries`).
- Every boot of that entry makes systemd-boot rename it to
  `+<left>-<done>` and set `LoaderBootCountPath`.
- `systemd-bless-boot` drops the counter (marks the boot good) only after
  `boot-complete.target` is reached.
- An entry with no tries left is bad, and systemd-boot boots the next
  deployment instead.

Reset suite, destructive. Run it on catchall (OSTree) images only.

## Phases

The job runs `arm`, then `verify` after each of `REBOOT_CYCLES` resets
(`testkit.reboot.cycles`).

| Step | Checks |
|---|---|
| `arm` | OSTree-booted; one booted deployment, none pending or staged; LoaderInfo is systemd-boot; `boot-complete.target` exists; `sysroot.boot-counting-tries` > 0; `REBOOT_CYCLES` >= tries + 1; the original entry is blessed. `ostree admin deploy --retain <booted checksum>`: a new default deployment, the original kept, and a new entry with the fresh `+<tries>` counter. `testkit-boot-assessment-fail.service` (`RequiredBy=boot-complete.target`, exits 1) goes into the new deployment's `/etc` only. Then reboot. |
| `verify` on the new deployment (boots 1..tries) | The boot was counted (`LoaderBootCountPath` names the entry). The entry counter is `+<tries-k>-<k>`. The check failed. `boot-complete.target` was not reached, and the entry is not blessed. Then reboot. |
| `verify` on the original deployment (first time) | It came after exactly `<tries>` unhealthy boots. The new entry is bad (`+0-<tries>`). The original entry is blessed and its version is the original one. The new deployment is undeployed, and the deployment list is the original one. |
| later `verify` | The original deployment stays booted. The last phase repeats any earlier failure. |

After `systemctl is-system-running --wait` (bounded by `SETTLE_S`), every
verify prints this evidence: the loader EFI variables (`LoaderInfo`,
`LoaderEntrySelected`, `LoaderEntryDefault`, `LoaderBootCountPath`), the entry
names, `loader.conf`, `bootctl list` and the failed units.

## Restoration

- `arm`: when the run cannot continue after the deploy, the new deployment is
  undeployed.
- On the new deployment, any failure removes the check from the running
  `/etc` and runs `ostree admin set-default` on the original deployment, then
  reboots. The next phase removes the new deployment.
- On the original deployment, the new deployment is undeployed, together with
  the failing check in its `/etc`.

## Image applicability

| Component | Source |
|---|---|
| OSTree boot, catchall only | meta-qcom-distro `conf/distro/qcom-distro-catchall.conf` requires `qcom-distro-sota.inc` |
| systemd-boot as the OSTree loader | meta-updater `classes/sota_qcom.bbclass` (`OSTREE_BOOTLOADER ?= "systemd-boot"`, `EFI_PROVIDER:sota`) |
| `sysroot.boot-counting-tries:3` | meta-updater `classes/sota_qcom.bbclass` (`OSTREE_REPO_CONFIG`, `OSTREE_OTA_REPO_CONFIG`) |
| greenboot, U-Boot `bootcount` | not packaged. `aktualizr-uboot-env-rollback` comes only with `SOTA_CLIENT_FEATURES` `ubootenv`, which no QLI layer sets |

Debian, Ubuntu, CentOS and the non-catchall Yocto profiles do not boot OSTree.
There the suite skips with `/run/ostree-booted is absent`.

## Expected SKIPs

- An image that does not boot OSTree (`/run/ostree-booted` absent). Class:
  the image does not ship the component per its packaging.
- An OSTree image whose loader is not systemd-boot (`LoaderInfo`). Class:
  capability absent (boot counting is a systemd-boot feature).
- A pending or staged deployment of another component. Class: another
  component owns the state.

Shipped but unusable is a FAIL. That covers a missing `boot-complete.target`,
`sysroot.boot-counting-tries` unset on an OSTree image, an uncounted boot, a
counter that does not drop, a blessed unhealthy entry, and no fallback within
the tries.

## Parameters

| Param | Default | Meaning |
|---|---|---|
| `REBOOT_CYCLES` | `4` | resets after arm. Use tries + 1 (3 + 1 on QLI); extra cycles confirm the original deployment stays booted |
| `DELAY` | `15` | seconds between a phase result and its reboot |
| `FALLBACK_REBOOT` | `1` | reboot after a failed phase too, so the job reaches its last phase |
| `TIMEOUT_S` | `900` | deadline for deploy, set-default and undeploy |
| `SETTLE_S` | `180` | wait for systemd to finish the boot transaction |
