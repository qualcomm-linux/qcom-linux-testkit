# SoCinfo_Attribute_Stability_Validation

Stability test for the Qualcomm socinfo interface (`drivers/soc/qcom/socinfo.c`).

## What is checked

- `qcom-socinfo` is bound and every soc device attribute and debugfs
  `qcom_socinfo` entry is readable. The first snapshot is the reference.
- `--iterations` times (stopping early after `--duration` seconds), every
  attribute is read again and must equal the reference. The first failing
  iteration and every failing snapshot are kept. Image version entries are
  written by the remote images and are logged, not judged.
- When `--duration` stops the run early, the result line says so, and at
  least `--min-iterations` (default 100, at most `--iterations`) must have
  completed.
- Without `--rebind`, this checks read-path consistency. The soc device
  attributes and the numeric debugfs entries are copies that
  `qcom_socinfo_probe()` took at boot. Only `build_id`, `chip_id`,
  `pmic_model`, `pmic_die_rev` and `pmic_model_array` read SMEM on every
  read, and the log lists them.
- With `--rebind 1`, each iteration first unbinds `qcom-socinfo`, requires
  the soc device and `qcom_socinfo` debugfs directory to disappear, binds it
  again and requires the soc device back. `qcom_socinfo_probe()` re-reads SMEM
  on every bind, so the values must be identical. This is disabled by default
  because it removes the soc device briefly.
  [SoCinfo_Driver_Rebind_Validation](../../Baseport/SoCinfo_Driver_Rebind_Validation)
  runs this path as its own test.
- File handles and tasks (`/proc/loadavg`) must not grow by more than 128
  and 32 over the run.
- Unreclaimable slab (SUnreclaim) is sampled every 10 iterations and judged
  over the second half of the run, so that one-time allocations of the
  first iterations do not count:
  - the median of its increments between consecutive samples and their
    mean without the largest increment must both stay within 128 bytes per
    attribute read, about 16 kB per iteration: for example 120 bytes leaked
    on every read of every entry. A page leaked on every read of a single
    entry stays below it. One step of another kernel user changes one
    increment and neither figure, a leak that shows in only some intervals
    raises the trimmed mean. Three runs on x7181 and kaanapali, sampled
    every 50 iterations, had a median of 4 to 7 bytes per read over the
    second half. Slow boards grew by 23 to 38 bytes per read over whole
    runs, start-up included, and are not measured yet at the 10-iteration
    sampling. The rate needs 70 iterations and 5 intervals in the second
    half, otherwise it is reported as SKIP: raise `--duration` on slow
    boards;
  - SUnreclaim and kernel-held memory must not grow by more than 4096 kB and
    16384 kB from the middle to the end of the run, a gross bound.
    Kernel-held memory is MemTotal less MemFree, Buffers, Cached, AnonPages,
    KReclaimable and the free pages on the per-CPU page lists: it covers
    unreclaimable slab, kernel stacks, page tables, vmalloc and pages
    drivers allocate directly.
  The second-half SUnreclaim samples are logged on every run.
- Total Slab, which includes the reclaimable dentry and inode caches that
  other kernel users move over a run, and MemAvailable are logged only.
- The driver is still bound afterwards, and no new socinfo or smem error and
  no kernel fault whose header or stack names socinfo, smem or the soc device
  code is logged. Faults from unrelated subsystems are not judged.

## Results

- PASS: every iteration read the reference values with no resource growth.
- FAIL: a changed or missing value (with the first failing iteration), fewer
  than `--min-iterations` iterations before the duration limit, a failed
  rebind, resource growth, an unbound driver or new kernel errors.
- SKIP: no enabled `qcom,smem` node or missing image tools. A run too short
  for the SUnreclaim rate reports that check as SKIP and keeps the other
  verdicts.

Evidence is written to `./results/SoCinfo_Attribute_Stability_Validation/run-*`.

## Usage

```sh
./run.sh
./run.sh --iterations 2000 --duration 0
./run.sh --iterations 500 --min-iterations 300 --duration 600
./run.sh --iterations 50 --rebind 1
```
