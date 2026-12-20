# ASLR_Concurrent_Exec_Validation

Concurrency test for userspace address space layout randomization.

## What is checked

- `--workers-per-cpu` workers per online CPU, each pinned with `taskset`,
  wait on one start barrier and are released together. Each executes the
  image `cat` `--launches` times. With `--rng-load 1` a background reader
  drains `/dev/urandom` at the same time, sharing the kernel CRNG that exec
  randomization draws from.
- Per worker: all samples exist, come from distinct processes and ran on the
  worker's CPU.
- The worker start and end times overlap, and samples ran on every online CPU.
- Across all samples, every region keeps the kernel randomization width (see
  [ASLR_Entropy_KPI](../ASLR_Entropy_KPI)) and repeats no more often than a
  uniform source of that width allows. Full layouts (stack, PIE, mmap and brk
  together) must not repeat beyond that expectation either.
- No new kernel fault whose header or stack names the ELF loader or the
  address randomization code is logged. Faults from unrelated subsystems are
  not judged.

## Results

- PASS: concurrent executions got independent layouts.
- FAIL: incomplete or misplaced samples, workers that did not overlap,
  excess repeats or new kernel errors.
- SKIP: missing image tools or no `cat` executable in PATH. Without `taskset`
  the workers run unpinned and CPU coverage is not checked.

Evidence is written to `./results/ASLR_Concurrent_Exec_Validation/run-*`.

## Usage

```sh
./run.sh
./run.sh --workers-per-cpu 4 --launches 64 --rng-load 0
```
