# ASLR_Exec_Stability_Validation

Stability test for userspace address space layout randomization.

## What is checked

- `--iterations` batches (stopping early after `--duration` seconds) of
  `--launches` fresh executions of the image `cat`.
- In every batch each randomized region (stack, vDSO, PIE base, mmap base and,
  at level 2, the brk offset) must keep the kernel randomization width in
  varying bits, without more repeats than a uniform source allows. The widths
  are those documented in [ASLR_Entropy_KPI](../ASLR_Entropy_KPI). The first
  failing iteration and its samples are kept.
- Over all executions, no region and no full layout (stack, PIE, mmap and brk
  together) may repeat more often than a uniform source allows.
- File handles, tasks, Slab and kernel-held memory (MemTotal less MemFree,
  Buffers, Cached, AnonPages, KReclaimable and the free pages on the per-CPU
  page lists) must not grow beyond a small allowance. MemAvailable is only
  recorded, because page cache, per-CPU lists and unrelated processes move
  it.
- No new kernel fault whose header or stack names the ELF loader or the
  address randomization code is logged. Faults from unrelated subsystems are
  not judged.

## Results

- PASS: randomization held in every iteration and over the whole run, with no
  resource growth.
- FAIL: a batch lost randomization width or repeated, excess repeats over the
  run, resource growth or new kernel errors.
- SKIP: missing image tools or no `cat` executable in PATH.

Evidence is written to `./results/ASLR_Exec_Stability_Validation/run-*`.

## Usage

```sh
./run.sh
./run.sh --iterations 1000 --duration 0
```
