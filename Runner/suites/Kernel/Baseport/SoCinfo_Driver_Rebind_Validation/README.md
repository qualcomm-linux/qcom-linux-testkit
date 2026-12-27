# SoCinfo_Driver_Rebind_Validation

Rebind test for the Qualcomm socinfo driver (`drivers/soc/qcom/socinfo.c`,
`drivers/base/soc.c`).

Without a rebind, the soc device attributes and the numeric debugfs
`qcom_socinfo` entries are copies `qcom_socinfo_probe()` took at boot, so
read tests such as
[SoCinfo_Attribute_Stability_Validation](../../Stress/SoCinfo_Attribute_Stability_Validation)
only check the read path. This test makes the driver read SMEM again.

## What is checked

- `qcom-socinfo` is bound and every soc device attribute and debugfs
  `qcom_socinfo` entry is readable. The first snapshot is the reference.
- `--cycles` times, `qcom-socinfo` is unbound through
  `/sys/bus/platform/drivers/qcom-socinfo/unbind`. The Snapdragon soc device
  and, when debugfs is mounted, `qcom_socinfo` must disappear
  (`qcom_socinfo_remove()`). It is then bound again, and a new soc device and
  `qcom_socinfo` must be registered (`qcom_socinfo_probe()`).
- After every probe, the same set of readable entries must be registered,
  and every attribute must equal the reference. Image version entries are
  written by the remote images and are logged, not judged.
- The soc device index must be reused. `soc_release()` frees it when the last
  reference to the unregistered device goes, and the next probe takes the
  lowest free one. More than two `socN` names over the run means a reference
  leaks. The names are logged.
- When kmemleak is active (`CONFIG_DEBUG_KMEMLEAK`, debugfs mounted), its
  reports are cleared before the first cycle. After the last cycle no
  unreferenced object whose record names socinfo or the soc device code may
  be reported. Objects younger than 5 s are not reported yet.
- File handles, tasks, unreclaimable slab (SUnreclaim) and kernel-held
  memory must not grow by more than 128, 32, 16384 kB and 65536 kB from the
  start to the end of the run. SUnreclaim is also sampled after every probe
  and must not grow steadily by more than 4096 kB over the run: the run
  fails when both the median and the trimmed mean of the per-cycle
  increments, scaled over the cycles, exceed it, so a one-time step while
  slab caches fill after boot does not fail it. This only catches gross
  growth. A soc device or debugfs tree leaked per cycle is caught by the
  checks above, not by these limits. Total Slab, which includes the
  reclaimable dentry and inode caches that other kernel users move over a
  run, is logged only.
- The driver is bound afterwards, and no new socinfo or smem error and no
  kernel fault whose header or stack names socinfo, smem or the soc device
  code is logged.

## Results

- PASS: every cycle removed and registered the soc device with the
  reference values, with no resource growth or new kernel errors.
- FAIL: a failed unbind or bind, a soc device or debugfs directory that
  stays after the unbind or is missing after the bind, a changed entry set,
  changed or missing values, a soc device index that is not reused, kmemleak
  reports from socinfo, resource growth, an unbound driver or new kernel
  errors.
- SKIP: no enabled `qcom,smem` node, missing image tools, or the driver bind
  and unbind attributes are absent or not writable (run as root).

The soc device is absent for a moment in every cycle. A test running in
parallel that reads `/sys/devices/soc0` can miss it, so run this test on its
own. If a cycle fails, the test binds the driver again before it exits.

Evidence is written to `./results/SoCinfo_Driver_Rebind_Validation/run-*`.

## Usage

```sh
./run.sh
./run.sh --cycles 500
```

Yocto, Debian, Ubuntu and CentOS use the image-provided tools, and no
packages are installed.
