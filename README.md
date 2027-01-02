# qcom-linux-testkit

<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

qcom-linux-testkit provides on-device Linux validation suites for Qualcomm
platforms. It covers kernel interfaces and userspace features, with standalone
shell entry points and LAVA test definitions for automated execution.

Suites support workflows using Yocto, including meta-qcom, and distributions
such as Debian, Ubuntu, and CentOS. Applicability depends on the individual
suite, running kernel, device tree, firmware, installed tools, and connected
hardware. An inventory entry does not mean that a test has passed on every
board or distribution.

## Repository layout

```text
Runner/
  init_env          Environment setup and stdout capture
  run-test.sh       Launcher for named suites
  config/           Shared configuration
  plans/            LAVA test definitions grouping multiple suites
  suites/
    AI_ML/
    Connectivity/
    Kernel/         Grouped by test level, see suites/Kernel/README.md
    Multimedia/
    Performance/
    System/
    Virtualization/
  utils/            Shared shell libraries and result publication
scripts/            Repository maintenance and inventory generation
.github/workflows/  Contribution checks and publishing workflows
```

Existing suites include CPU frequency, buses, Bluetooth, WiFi, Ethernet,
audio playback and recording, camera, graphics, video, and sensors.
Browse [Runner/suites](Runner/suites) or the
[live test inventory](https://qualcomm-linux.github.io/qcom-linux-testkit/)
for the available tests. The inventory is generated from the repository's
`main` branch. It opens with **Test definitions (YAML)**, showing each configuration,
its parameter defaults and launch steps. Switch to **Suites (run.sh)** to see the runners.
These counts describe available suites and definitions, not executed testcases.

## Prepare the target

Read the selected suite's README, when present, and its `run.sh` options before
running it. Provision the required tools, firmware, configuration, media, and
fixtures in the image or through the lab setup. Some suites require root access,
network peers, attached peripherals, or a display.

A kernel, device tree, firmware, and ramdisk that boots to a shell are sufficient
only for suites whose dependencies are available there. Tests using services,
desktop sessions, multimedia clients, or other rootfs components need those
components or separate driver-level coverage. Python is not a universal DUT
requirement, but individual suites may require it.

Use a dedicated test device. Depending on the suite and options, existing tests
can change services, device state, boot configuration, or packages. Review those
prerequisites and effects before running a suite.

## Run a test

Keep the complete `Runner` directory together so scripts can find `init_env`
and the shared libraries. The installation path is flexible, but the test
directory must be writable for results and logs.

For a DUT with Git and network access, run these commands on the DUT with the
permissions required by the selected suite:

```sh
git clone https://github.com/qualcomm-linux/qcom-linux-testkit.git
cd qcom-linux-testkit/Runner
./run-test.sh CPUFreq_Validation
cat suites/Kernel/Baseport/CPUFreq_Validation/CPUFreq_Validation.res
```

The CPU frequency example changes CPU frequency settings. Select a suite
appropriate to your hardware and validation needs.

If Git is unavailable on the DUT, clone on the host and copy `Runner`.
For example, on the host, replace the example address with your DUT address:

```sh
git clone https://github.com/qualcomm-linux/qcom-linux-testkit.git
cd qcom-linux-testkit
DUT=root@192.0.2.10
ssh "$DUT" 'mkdir -p /var/qcom-linux-testkit'
scp -r Runner "$DUT":/var/qcom-linux-testkit/
```

Then, from a shell on the DUT:

```sh
cd /var/qcom-linux-testkit/Runner
./run-test.sh CPUFreq_Validation
```

You can also invoke a suite directly from its directory:

```sh
cd /var/qcom-linux-testkit/Runner/suites/Kernel/Baseport/CPUFreq_Validation
./run.sh
cat CPUFreq_Validation.res
```

The launcher accepts `./run-test.sh <testcase_name> [arguments...]` and forwards
arguments to a single suite. Options vary by suite. Its summary expects the
default `<testcase_name>.res` filename, so use direct invocation and collect the
matching result file when a suite supports an alternative result name.

Prefer named suites or a device-specific LAVA plan. The launcher's `all` mode
uses a limited directory search and is not a complete inventory runner.

## Results and logs

A result file contains the testcase ID followed by its verdict, for example:

```text
CPUFreq_Validation PASS
```

Use the `.res` verdict and diagnostic logs to assess the run. A zero shell exit
status alone does not establish PASS. The shared result finalizer exits zero
after writing PASS, FAIL, or SKIP so LAVA can publish the result.

The environment bootstrap normally captures stdout and stderr in a
timestamped log in the invocation directory. Suites may also keep detailed
artifacts under `results/`. Collect the current run's `.res` file and logs.
Treat missing results as incomplete execution, not success.

The capture child drains buffered output after the suite closes its pipe.
Cleanup allows five seconds for normal draining, then uses bounded termination
if a descendant holds the pipe open. A drain warning means console evidence may
be incomplete. Capture-disabled and file-only paths retain their existing
behavior, and cleanup preserves the suite exit status.

Shared firmware discovery follows an image's custom firmware search root,
kernel update directories and standard firmware directories. It accepts
uncompressed, `.xz` and `.zst` assets and does not install or copy firmware.

## LAVA integration

Per-suite YAML files launch the test and publish its result using
[send-to-lava.sh](Runner/utils/send-to-lava.sh).
For noisy Linux serial consoles, set `lava-signal: kmsg` on each job's test
definition entry, alongside `repository` and `path`. This routes testcase and
run-boundary signals through `/dev/kmsg`, which must be writable. The default
stdout transport is unchanged. Retain the `.res` file if publication fails.
The [plans directory](Runner/plans) contains grouped test definitions, including:

- [meta-qcom nightly config1](Runner/plans/meta-qcom-nightly_config1.yaml)
- [meta-qcom nightly config2](Runner/plans/meta-qcom-nightly_config2.yaml)

These definitions require a LAVA job with appropriate device, boot image,
dependencies, and assets. They are not arguments to `run-test.sh`.
See the public [lava-test-plans](https://github.com/qualcomm-linux/lava-test-plans)
repository for job orchestration.

In **Actions → LAVA PR validation → Run workflow**, use `test_names` to select
comma-separated suite or YAML names, for example
`Ethernet_Inventory_Validation,AudioPlayback_Config01`. A suite name selects
its default YAML, or its sole YAML when no default exists. Ambiguous names
require a full YAML path. Leave the field empty to select changed PR suites
automatically. Uncheck `include_meta_qcom` to omit baseline tests. Advanced
`selections` JSON remains available for parameters, tags or fresh-boot tests,
but a suite must not appear in both inputs.

A suite whose test resets, reboots or crashes the board declares it in its YAML
with `testkit: {reboot: {mode: warm|power-cycle|crashdump, minutes: N}}` and
the `PHASE` and `STATE_DIR` params. The controller always runs it in its own
job. The arm phase (`PHASE=arm`) records its state in `STATE_DIR` and triggers
the event, in a test action whose timeout is skipped if the reset interrupts it.
For `warm`, LAVA then waits for the board to reboot itself and log in again;
for `power-cycle`, LAVA resets the board power first. The verify phase
(`PHASE=verify`, timeout `minutes`) then checks the evidence and gives the
suite's result. For `crashdump`, the arm phase is the last action, LAVA's QDL
boot captures the crash dump during teardown, and the suite PASSes only when the
arm phase passed and LAVA recorded a successful `ramdump`. The report also
lists the arm phase as `<test>_Arm`. `STATE_DIR` is a persistent directory
beside the LAVA test workspace, and selections cannot override `PHASE`,
`STATE_DIR` or the isolated job.

Some device tree nodes exist only in a FIT DTB configuration that the board
boots when its UEFI `VendorDtbOverlays` variable carries a token, for example
`staging` for the `qcom,qcs9075-iot-staging` configuration. A `fresh_boot`
selection can ask for one with `"dtb_overlays": "<token>"`, for example
`{"Runner/suites/Kernel/DEBUG/TGU_Interface_Validation": {"path":
"Runner/suites/Kernel/DEBUG/TGU_Interface_Validation/TGU_Interface_Validation.yaml",
"group": "pre-merge-basic", "fresh_boot": true, "dtb_overlays": "staging"}}`.
The token is one word of `a-z`, `0-9`, `_` or `-`. The controller accepts it
only with `fresh_boot: true`, for suites without a `testkit.reboot`
declaration, and for a target and token pair listed in `dtb_overlay_targets`
in `.github/ci/lava-pr-validation.json`, for example
`{"iq-9075-evk": {"staging": "qcom,tgu"}}`. It refuses the run otherwise. Each
pair names a compatible that the token's configuration adds. Add a pair only
after a supervised run shows that configuration booting on that target: a
configuration that does not reach the login leaves the shared unit on it. In
the suite's own job the controller adds four inline phases around the
selected YAML:

1. `select` records the variable and the booted device tree's node set, then
   writes `<token>,<original>`. If the original already carries the token, it
   is left unchanged. The board then reboots and LAVA logs in again.
2. `active` checks that the board rebooted with the requested value, that its
   device tree node set differs from the one booted before `select` (the model
   and root compatible are the same in both configurations), and that nodes
   with the pair's compatible appeared. UEFI reads the variable only at boot,
   so `active` then writes the original value back: the test keeps the
   selected device tree, and every later boot is the original configuration.
3. The selected YAML runs under its usual `pr-<stem>-<digest>` name.
4. After a power-cycle login, `restore` confirms the original value, writing
   it again if needed. The board reboots again, and `check` confirms the new
   boot, the value and the original count of nodes with the pair's
   compatible.

The phases compare the value byte for byte, so a trailing NUL is kept. The
reboot after `select` and `restore` logs its commands and exit status on the
console, and falls back to the sysrq reboot trigger when the reboot command
fails. `check` decides by the nodes with the pair's compatible, and prints any
other node-set difference as a warning. The phases report
`DTB_Overlays_Select`, `_Active`, `_Restore` and `_Check` as setup results.
When `select` or `active` does not pass, the selected YAML's own result is
flagged as not taken on the requested DTB. Every test action before `check`
may skip its timeout. A test that fails, hangs or times out therefore still
reaches the power-cycle login and the restore. A job that ends between
`select` and `active` (the selected device tree not reaching the login, a boot
timeout, a lab error or a cancellation) leaves the value changed; the result
then names the LAVA device, and the original value is in the `select` output.

A suite that installs a published OSTree commit declares
`testkit: {ostree_commit: {variants: [base, proprietary]}}` (one or both) and
passes one `OSTREE_COMMIT_BASE` / `OSTREE_COMMIT_PROPRIETARY` param per variant
in `run.steps`. For each job that runs it, the controller pins the
`<image>-<machine>.rootfs.ostreecommit.tar.zst` bundle that the flashed image's
producer run published for the same distro and machine
(`qcom-multimedia-image` for `base`, `qcom-multimedia-proprietary-image` for
`proprietary`), checks that it is an archive-mode OSTree repository whose one ref
names a commit it contains, and stages it unchanged as a rootfs file overlay
below `/home/testkit-media/ostree`, which the OSTree boot binds from
`/sysroot`. LAVA fetches it with the same artifact token header as the image,
and the param receives the staged path. Only `qcom-distro-catchall` profiles
boot OSTree: on any other distro the suite is excluded with "OSTree suites
need an OSTree (qcom-distro-catchall) image" in the manifest, and a board
whose producer job published no bundle is not submitted, with the producer job
named in the PR comment.

A suite that upgrades the flashed build declares
`testkit: {upgrade: {ostree: [base, proprietary], capsule: true}}` (either key
or both) with the `UPGRADE_OSTREE_<VARIANT>`, `UPGRADE_CAPSULE`, `UPGRADE_FROM`
and `UPGRADE_TO` params. `ostree` lists the images the suite can update; the
controller stages the TO bundle of the image the job flashed and excludes the
suite, with the reason, on an image it does not list. The flashed image is the FROM build. `nightly_run`
also selects the TO build: `FROM` upgrades to the newest later run, `FROM..TO`
pins both runs (any branch of the producer repository, for example release
builds), and `..TO` flashes the newest nightly created before `TO`. The
controller stages the TO run's commit bundle and UEFI capsule
(`capsule_artifact`, default `{distro}/{target}/firmware-qcom-capsule.cap`)
below `/home/testkit-media/upgrade` with the artifact token header. A suite
that needs a TO bundle is excluded with the reason when no newer run exists,
and a board whose TO job published none is not submitted. An unpublished
capsule leaves `UPGRADE_CAPSULE=image`, the capsule the flashed image ships.

The `distro` selector also accepts performance, debug, catchall, RT,
next-kernel, 7.3 ES and U-Boot/FIT Yocto profiles. The debug profiles build
the kernel with `debug.config` and `qcom_debug.config` (for example DCC). meta-qcom
publishes them only from its Extended Build, so an empty `nightly_run` selects
the newest completed Extended Build for them. These use the exact selected profile's
multimedia image directory, with matching main, LTS 6.18 or 7.3 ES targets and
plans from meta-qcom. The `meta-qcom` target selection uses `devices_premerge`
when declared, otherwise the matching test profile's `devices`. Boards that
meta-qcom tests only in its nightly `devices` list, such as newly enabled
machines, can be named explicitly in `targets`. New machines use their pinned
device templates without requiring a local board mapping, and still undergo
Foundries device and tag checks before submission. A board whose device
template is missing from the pinned lava-test-plans, or whose device type has
no usable board in the lab, is skipped with the reason in the PR comment, and
the other boards still run. The validation fails only when no board can run. Leave `nightly_run` empty for the
newest completed producer. When that run did not build or publish a board, for
example because the producer failed before its board jobs or one board build
failed, that board uses the newest earlier completed run from the last 14 days
that published it (`artifact_fallback_days`), and the PR comment names that
run. An explicit run/attempt is never substituted, and another profile's
images are never used. The default remains
`meta-qcom-main`, and Debian, Ubuntu and CentOS remain separate native images.

The `image_type` selector picks the Yocto image: `base` (multimedia), `overlay`
(proprietary multimedia), `both`, or `container-orchestration`, which deploys
`qcom-container-orchestration-image` from the same producer run for suites that
need its container stack.

Approval by a repository writer or maintainer automatically requests one
PR-only validation per new approval, using the latest `meta-qcom-main`
base and overlay multimedia images and enabled targets. `meta-qcom-main` does
not boot OSTree, so when a changed suite needs it (its path names OSTree, or
its `run.sh` at the PR head reads `/ostree` or `/run/ostree-booted` or calls
`ostree`) the approval uses the latest `qcom-distro-catchall` images instead,
which boot OSTree on the same pre-merge boards. The dispatch log and check
summary name the chosen image and the suite that selected it. A second approval of
the same commit requests another run, while rerunning an already dispatched
approval notification does not. An approval does not dispatch when the same
commit already has a pending or passing LAVA PR validation, for example from a
manual or review-agent run. A failed, cancelled or timed-out validation still
re-runs on approval. Stale approvals and changes with no suite or
configured association do not submit jobs. The repository Actions variable
`LAVA_APPROVAL_IMAGE_TYPE` can select `base`, `overlay` or `both` (default).
Shared-only changes and tests needing explicit parameters use the manual workflow.
Up to six validation jobs run concurrently on GitHub-hosted `ubuntu-latest`
runners, one per queue (`VALIDATION_SLOTS` in `lava_pr_validation.py`). A new
request takes the queue with the fewest active and pending validations, the
lowest number on a tie, and a rerun keeps its queue. Each queue holds up to 100
pending jobs. A request waits for its assigned queue, even if another queue
becomes idle meanwhile. Runs for the same PR remain serialized. Short request,
reporting and recovery jobs run separately, and LAVA schedules the selected
board jobs.

New current-head requests test the exact GitHub merge candidate, combining the
PR's runners, YAML and shared libraries with its captured base branch. GitHub
rebuilds merge candidates lazily after `main` moves. When the candidate stays on
an older `main` commit, that candidate is tested and the report shows its real
base with a base-changed warning. Conflicts must be resolved before submitting
hardware jobs. The controller itself runs
from trusted `main`, PR controller changes are checked separately by the
secret-free **LAVA controller checks** workflow without reserving hardware.
This offline check does not replace device validation.

Reports record the PR, base, tested-code and controller revisions and warn when
the PR or base changes. Reruns keep the original revisions, start a new request
to validate updated code. Explicit historical PR revisions run without a merge
and are marked as historical evidence. Existing saved runs keep their original
source method. Test selection is unchanged, use `test_names`, `selections` or
`include_meta_qcom` to add relevant regression coverage for shared changes.

Other CI systems can invoke the same suites and collect their result files
and artifacts.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for suite layout, shared helper usage,
result and YAML conventions, portability checks, and signed commits.
Report bugs and propose coverage through
[GitHub issues](https://github.com/qualcomm-linux/qcom-linux-testkit/issues),
including the testkit revision, platform, image, command, result, and relevant
logs.

## License

This project uses the BSD-3-Clause license. See [LICENSE](LICENSE).
