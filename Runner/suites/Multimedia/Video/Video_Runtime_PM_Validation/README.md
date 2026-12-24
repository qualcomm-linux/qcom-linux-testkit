# Video_Runtime_PM_Validation

Verify hardware decode correctness after an observed runtime suspend and resume.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Custom assets still need provisioning.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/Video_Runtime_PM_Validation/run-*` and the result is `Video_Runtime_PM_Validation.res` in the working directory.

Run `./run.sh --help` for options.

| Option | Default | Purpose |
| --- | --- | --- |
| `--streams` | `unset` | Reference clip directory or tar archive, such as the published IRIS bundle |
| `--codec` | `h264` | Decode case to run, h264, hevc or vp9 |
| `--app` | installed | `iris_v4l2_test` binary |
| `--app-dir` | `unset` | Directory with a staged `iris_v4l2_test`, used when none is installed |
| `--config` | `base_<codec>Decoder.json` | `iris_v4l2_test` decoder JSON |
| `--timeout` | `60` | Per-operation and readiness deadline in seconds |

The LAVA YAML uses `/home/testkit-media/video_clips_iris.tar.gz` and the staged
`iris_v4l2_test` in `/home/testkit-media/tools/Lava_binaries`, which the PR
controller injects for Video_V4L2_Runner in the same job. Override `STREAMS`,
`APP` or `APP_FALLBACK_DIR`, or direct-run `--streams`, `--app` or `--app-dir`.
An installed `iris_v4l2_test` takes precedence over the staged copy. The clip
archive is extracted under `results/<suite>/run-*/clips` in the working directory.
Missing clips or a missing `iris_v4l2_test` produce SKIP.

The decode case is the Video_V4L2_Runner `base_<codec>Decoder.json` for
`--codec`, or `--config`. It is run before and after the lifecycle operation
with its output written to the run directory, and both decodes must pass and
produce bit-identical frames. The codec device is the one driver-bound iris or
venus device that owns the registered V4L2 codec nodes, never a camera node.
No driver, firmware or PM policy is selected from a board-name map.
Codec driver faults (BUG, WARNING, Oops attributed to the codec or V4L2 stack)
fail the test, in the baseline window as well as during the resumed decode.
The baseline window covers the baseline decode and the wait for runtime suspend. Codec driver error
messages logged there are printed as the driver's baseline, and a codec driver
error message that is absent from the baseline but logged during the resumed decode fails the test.

Runtime PM must already be enabled. The upstream iris and venus drivers
runtime-suspend the codec device itself. A driver that keeps runtime PM
disabled on it (`power/runtime_status` reads `unsupported`), such as the
downstream msm_vidc, gates its power domains through the genpd virtual devices
that it attached, `/sys/bus/genpd/devices/genpd:<index>:<codec device>`. The
test then requires every one of them to runtime-suspend after the idle
decoder and to account active time during the resumed decode. Before kernel
6.13 msm_vidc links its rail consumers to the codec device itself, which
keeps them active while the codec's runtime PM is disabled. A consumer that
supplies the codec device and no sibling consumer is therefore logged as
pinned and not asserted. The log names the evidence used (`Evidence=codec` or
`Evidence=genpd`) and the DT power-domain name of each consumer. When debugfs
is mounted, the domain states from `pm_genpd_summary` are logged as
corroboration, and a GDSC left on is a warning that lists the domain's devices
and child domains, because another consumer may hold it. A codec without
runtime PM and without genpd consumers skips. A
device failing to suspend, resume or to account its active time fails. Power
policy is not changed.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
