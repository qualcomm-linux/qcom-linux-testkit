# OSTree_Commit_Deploy_Rollback

Reset suite, destructive. Needs a catchall (OSTree) image.

It changes which deployment the board boots. Run it on iq-9075-evk
(lemans-evk) units, each from a fresh boot; the LAVA controller always gives a
reset suite its own job. Validate with `image_type=overlay`: the staged commit
is the base multimedia image's, so the deployed commit differs from the flashed
one (on the base image it is the same commit, and the new deployment differs
only by its serial). The base image's bundle is staged because the proprietary
one does not fit the base rootfs image.

## Scenario

An OTA update installs a new commit, the device boots it, the update is
rolled back and the device boots the previous deployment again. The suite
runs `--phase arm`, then `--phase verify` after each of the two reboots; the
state in `--state-dir` (LAVA: `STATE_DIR`, persistent across the resets)
selects the step:

| Step | Checks and actions |
|---|---|
| `arm` | one booted deployment and no pending, staged or finalization-locked one; unpack the bundle; `ostree pull-local --untrusted` its commit **by checksum** into the system repository (no ref is written); `ostree admin deploy --os=<booted stateroot> --retain <checksum>`; the new deployment is index 0 (default), the booted one is unchanged and every earlier deployment is retained; reboot |
| `rearm` (first `verify`) | the board rebooted (new `boot_id`); the new deployment is booted, with the commit's checksum and `version`; `ostree admin set-default <original index>`; the original deployment is index 0 again; reboot |
| `verify` (second `verify`) | the board rebooted; the original deployment is booted with its original `version`; `ostree admin undeploy <new index>`; the deployment list equals the one the arm phase recorded |

The final verify gives the suite's verdict and FAILs when an earlier step did
not pass. LAVA lists the arm phase as `OSTree_Commit_Deploy_Rollback_Arm` and
the first verify as its own row.

Source of the semantics (ostree
[0f8a717e](https://github.com/ostreedev/ostree/tree/0f8a717e591a26e03c2240026a7e06c68beee196/src/ostree)):
`admin deploy --retain` keeps every previous deployment
([ot-admin-builtin-deploy.c L303-L304](https://github.com/ostreedev/ostree/blob/0f8a717e591a26e03c2240026a7e06c68beee196/src/ostree/ot-admin-builtin-deploy.c#L303-L304))
and prepends the new one unless `--not-as-default`; `admin set-default` moves
a deployment to index 0
([ot-admin-builtin-set-default.c L68](https://github.com/ostreedev/ostree/blob/0f8a717e591a26e03c2240026a7e06c68beee196/src/ostree/ot-admin-builtin-set-default.c#L68));
`admin undeploy` refuses the booted deployment
([ot-admin-builtin-undeploy.c L72](https://github.com/ostreedev/ostree/blob/0f8a717e591a26e03c2240026a7e06c68beee196/src/ostree/ot-admin-builtin-undeploy.c#L72))
and its final cleanup prunes, from the refs and the deployments' internal
refs, every object they do not reach
([ostree-sysroot-cleanup.c L584-L595](https://github.com/ostreedev/ostree/blob/0f8a717e591a26e03c2240026a7e06c68beee196/src/libostree/ostree-sysroot-cleanup.c#L584-L595)),
so the commit pulled by checksum leaves the system repository again unless a
ref reaches it (the verify step logs which). All admin
verbs take the sysroot lock
([ot-main.c L569](https://github.com/ostreedev/ostree/blob/0f8a717e591a26e03c2240026a7e06c68beee196/src/ostree/ot-main.c#L569)),
so another OSTree client is serialized, never interleaved. ostree has no
`admin rollback` verb; `set-default` is the rollback.

## Restoration

Restoration runs on every exit path (`TEST_RESULT_CLEANUP`, also on signals),
before a phase schedules its reboot, so the reboot never interrupts it:

- arm: a deployment that was created but failed its checks is undeployed at
  once, also when the step is interrupted before it recorded the new
  deployment's id (the deployment of the staged commit that the step did not
  list before); the unpacked bundle is always removed.
- rearm: when the reboot came back on the original deployment, the new one is
  undeployed at once.
- verify: the new deployment is undeployed whenever it is not booted. When the
  rollback did not take effect (the new deployment is still booted), the
  original is set as the default again so the next boot returns to it, and
  the state is kept for inspection.

With `--fallback-reboot 1` (the LAVA YAML's value) the arm and rearm steps
reboot even when they did not pass, so the LAVA job continues to the final
verify, which then reports the earlier failure and cleans up. The suite never
reboots when a pending, staged or finalization-locked deployment of another
component exists, because the reboot would boot or finalize it.

## Standalone usage

```sh
cd Runner/suites/System/OSTree_Commit_Deploy_Rollback
./run.sh --phase arm --bundle /path/to/qcom-multimedia-image-<machine>.rootfs.ostreecommit.tar.zst
# the board reboots after --delay seconds; log in again
./run.sh --phase verify
# the board reboots again; log in again
./run.sh --phase verify
cat OSTree_Commit_Deploy_Rollback.res
```

The default `--state-dir` is `state/` beside `run.sh`, which must be on a
persistent filesystem (`/var` or `/home` on OSTree images). A standalone run
reboots only after an arm or rearm step that passed; pass
`--fallback-reboot 1` to reboot after one that did not, as LAVA does.

## Parameters

| Option | YAML param | Default | Meaning |
|---|---|---|---|
| `--phase` | `PHASE` | `arm` | set by the controller per phase |
| `--state-dir DIR` | `STATE_DIR` | `state/` | set by the controller |
| `--bundle FILE` | `OSTREE_COMMIT_BASE` | staged by the controller | commit bundle of the same build (arm) |
| `--ref NAME` | `REF` | the bundle's only ref | ref to deploy when the bundle holds several |
| `--delay S` | `DELAY` | `15` | seconds between the phase result and its reboot |
| `--fallback-reboot 0\|1` | `FALLBACK_REBOOT` | `0` (YAML `1`) | reboot after an arm or rearm step that did not pass |
| `--timeout S` | `TIMEOUT_S` | `900` | deadline of each unpack, pull, deploy, set-default and undeploy |
| `--cycles N` | `REBOOT_CYCLES` | `2` | resets after arm; anything but 2 FAILs |

The YAML declares `testkit: {reboot: {mode: warm, minutes: 15, cycles:
REBOOT_CYCLES}, ostree_commit: {variants: [base]}}` with
`REBOOT_CYCLES: "2"`: the controller inserts the arm, reboot, verify, reboot
and verify actions and stages the bundle.

## Image applicability

| Image | ostree / OSTree boot | Bundle | Result |
|---|---|---|---|
| qcom-distro-catchall base (`qcom-multimedia-image`) | boots OSTree (`DISTRO_FEATURES` sota, [qcom-distro-catchall.conf](https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/conf/distro/qcom-distro-catchall.conf)), `ostree` and `zstd` from [sota.bbclass L14-L18](https://github.com/uptane/meta-updater/blob/f47c08b1c167994557db2217d95dd6ba596483a3/classes/sota.bbclass#L14-L18) | base (`qcom-multimedia-image`) bundle of the same run | runs, the deployed commit equals the flashed one |
| qcom-distro-catchall overlay (`qcom-multimedia-proprietary-image`) | same | same | runs, the recommended configuration |
| qcom-distro (meta-qcom-main), performance, debug | no OSTree boot | not published | excluded by the controller; standalone: SKIP (`/run/ostree-booted` absent) |
| Debian, Ubuntu, CentOS | not OSTree images | not published | not applicable, excluded by the controller |

## Results

- FAIL: not root; no or unreadable bundle (arm); too little space; unpack,
  pull, deploy, set-default or undeploy failure or deadline; the new deployment
  not the default after deploy; no reboot between phases; the wrong deployment
  booted; a checksum or version mismatch; the deployment list not restored; an
  earlier step that did not pass; `--cycles` other than 2.
- SKIP: `/run/ostree-booted` is absent or `ostree` is missing (not an OSTree
  image); a pending, staged or finalization-locked deployment exists before
  the arm phase, named in the SKIP reason (another component owns the
  deployment state; no reboot is scheduled, because it
  would boot or finalize that deployment). A standalone run then SKIPs both
  verify phases with the arm reason. Under LAVA the job instead ends
  Incomplete at the login wait after arm, and the arm SKIP reason is in its
  log. A freshly flashed image has no such deployment.
