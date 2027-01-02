# OSTree_Upgrade_Validation

Reset suite, destructive. Needs a catchall (OSTree) image.

The real OTA use case: the board runs the FROM build, the suite applies the
OSTree commit of a newer TO build, reboots into it and proves the device runs
the TO software with the user's configuration and data kept. Any pair works:
N-1 to N, or one release to a later one (1.0 to 2.0, 2.0 to 2.2). Run it on
iq-9075-evk (lemans-evk) units, each from a fresh boot; the LAVA controller
always gives a reset suite its own job.

## Scenario

`--phase arm`, then `--phase verify` after each reboot. The state in
`--state-dir` (LAVA: `STATE_DIR`) selects the step and must be below `/var`,
which every deployment shares.

| Step | Checks and actions |
|---|---|
| `arm` (FROM) | one booted deployment, none pending or staged; record the FROM checksum, version, os-release, kernel, boot entry and failed units; optional `--expect-from-version`; open the TO bundle, read its commit, version, `/usr/lib/os-release` and kernels; FAIL when TO is the booted commit, or older than it without `--allow-downgrade 1`; write `/etc/testkit-upgrade/marker` (directory mode 0700) and `/var/lib/testkit-upgrade/marker`; `ostree pull-local --untrusted` by checksum; `ostree admin deploy --os=<stateroot> --retain` (`--stage 1`: `--stage`); the TO deployment is the default and FROM is kept; with boot counting the new entry is `ostree-<n>+<tries>.conf`; with `--stage 1` it is staged and `ostree-finalize-staged.service` is active; reboot |
| `upgraded` (first `verify`) | the board rebooted; the TO deployment is booted with the TO checksum and version; `/etc/os-release` VERSION_ID, VERSION and BUILD_ID are the TO commit's; the running kernel is one the TO commit ships; the `/etc` marker and its mode survived the merge, the `/var` marker is kept; `systemd-update-done.service` ran (`/etc/.updated`, `/var/.updated`); the TO boot entry is blessed by `systemd-bless-boot`; no unit failed that did not fail on FROM; with `--rollback 1` `ostree admin set-default <FROM>` and reboot |
| `rolledback` (second `verify`, `--rollback 1`) | FROM is booted again with its version and kernel and still has both markers; the TO deployment is undeployed and the deployment list is the FROM one; the markers are removed |

With `--rollback 0` (and `--cycles 1`) the `upgraded` step is the last one
and the board stays on TO.

Sources of the checks: ostree's own tests for the `/etc` merge
(`tests/test-admin-deploy-etcmerge-cornercases.sh`), the shared `/var`
(`test-admin-deploy-var.sh`), the update stamps
(`test-admin-upgrade-systemd-update.sh`, `ostree-sysroot-deploy.c` removes
`/etc/.updated` and `/var/.updated` in a new deployment), no silent downgrade
(`test-admin-upgrade-not-backwards.sh`) and staged deployments
(`tests/kolainst/destructive/staged-deploy.sh`); boot counting is enabled for
Qualcomm machines by meta-updater `sota_qcom.bbclass`
(`sysroot.boot-counting-tries:3`, systemd-boot).

## Restoration

On every exit path (`TEST_RESULT_CLEANUP`, also on signals), before a phase
schedules its reboot: a TO deployment that was created but not verified is
undeployed, also when the step was interrupted before it recorded the id;
the markers are removed when the run cannot continue; the unpacked bundle is
always removed. When the reboot came back on FROM, the TO deployment is
undeployed at once. With `--fallback-reboot 1` (the LAVA value) the arm and
`upgraded` steps reboot even when they did not pass, so the job reaches the
final step, which reports the earlier failure and cleans up. The suite never
reboots when another component owns a pending or staged deployment.

## Standalone usage

```sh
cd Runner/suites/System/OSTree_Upgrade_Validation
./run.sh --phase arm --state-dir /var/lib/testkit-state \
    --bundle /var/home/qcom-multimedia-proprietary-image-<machine>.rootfs.ostreecommit.tar.zst \
    --from-build 2.0 --to-build 2.2
# the board reboots after --delay seconds; log in again
./run.sh --phase verify --state-dir /var/lib/testkit-state
# the board reboots again (rollback); log in again
./run.sh --phase verify --state-dir /var/lib/testkit-state
cat OSTree_Upgrade_Validation.res
```

## LAVA

`testkit.upgrade.ostree: [base, proprietary]` asks the controller for the TO
build's `<image>-<machine>.rootfs.ostreecommit.tar.zst` of the image the job
flashed, so the run updates that image rather than switching to another one:
`image_type=base` stages the `qcom-multimedia-image` bundle into
`UPGRADE_OSTREE_BASE`, `overlay` the `qcom-multimedia-proprietary-image` one
into `UPGRADE_OSTREE_PROPRIETARY` (`both` runs each). It also sets
`UPGRADE_FROM` and `UPGRADE_TO` to the two producer runs. The flashed image is the FROM
build. `nightly_run` selects the pair: `FROM` flashes that run and upgrades to
the newest later run, `FROM..TO` pins both (for example a release build to a
later release), and `..TO` flashes the newest nightly created before `TO`.
Without a newer run, for example an empty `nightly_run`, the suite is excluded
with the reason in the manifest. `ROLLBACK` and `REBOOT_CYCLES` go together (1 and 2,
or 0 and 1).
