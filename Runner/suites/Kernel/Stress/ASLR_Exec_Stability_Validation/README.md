# ASLR_Exec_Stability_Validation

Stability test for userspace address space layout randomization.

## What is checked

- `--iterations` batches (stopping early after `--duration` seconds) of
  `--launches` fresh executions of the image `cat`.
- In every batch each randomized region (stack, vDSO, PIE base, mmap base and,
  at level 2, the brk offset) must keep the kernel randomization width in
  varying bits, without more repeats than a uniform source allows. The widths
  are those documented in [ASLR_Entropy_KPI](../../Baseport/ASLR_Entropy_KPI). The first
  failing iteration and its samples are kept.
- Over all executions, no region and no full layout (stack, PIE, mmap and brk
  together) may repeat more often than a uniform source allows.
- File handles and tasks must not grow by more than 128 and 32 over the run.
- Unreclaimable slab (SUnreclaim) is sampled every 5 iterations and judged
  over the second half of the run, so that one-time allocations of the
  first batches do not count:
  - the median of its increments between consecutive samples and their
    mean without the largest increment must both stay within 1024 bytes per
    execution. Healthy boards grew 50 to 224 bytes per execution over whole
    runs, start-up included, and are not measured yet at the 5-iteration
    sampling. More than about 1 kB kept by every execution, such as a
    leaked task_struct of several kB or a sighand structure, exceeds it.
    One step of another kernel user changes one increment and neither
    figure, a leak that shows in only some intervals raises the trimmed
    mean. The rate needs 1600 executions and 5 intervals in the second
    half, otherwise it is reported as SKIP;
  - SUnreclaim and kernel-held memory (MemTotal less MemFree, Buffers,
    Cached, AnonPages, KReclaimable and the free pages on the per-CPU page
    lists) must not grow by more than 4096 kB and 16384 kB from the middle
    to the end of the run, a gross bound.
  The second-half SUnreclaim samples are logged on every run.
- Total Slab, which includes the reclaimable dentry and inode caches that
  other kernel users move over a run, and MemAvailable are logged only.
- No new kernel fault whose header or stack names the ELF loader or the
  address randomization code is logged. Faults from unrelated subsystems are
  not judged.

## Results

- PASS: randomization held in every iteration and over the whole run, with no
  resource growth.
- FAIL: a batch lost randomization width or repeated, excess repeats over the
  run, resource growth or new kernel errors.
- SKIP: missing image tools or no `cat` executable in PATH. A run too short
  for the SUnreclaim rate reports that check as SKIP and keeps the other
  verdicts.

Evidence is written to `./results/ASLR_Exec_Stability_Validation/run-*`.

## Usage

```sh
./run.sh
./run.sh --iterations 1000 --duration 0
```
