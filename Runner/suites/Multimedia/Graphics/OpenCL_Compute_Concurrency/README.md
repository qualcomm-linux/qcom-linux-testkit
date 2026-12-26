# OpenCL_Compute_Concurrency

Overlay image (Adreno OpenCL ICD) validation of overlapping OpenCL clients.
`--procs` client processes start together, each with `--queues` command queues
driven by one thread each (barrier start, `--reps` launches per queue, own
buffers, own input matrices), plus one process copying buffers up to 16 MiB. All
PIDs are waited for. Every queue result must equal the python reference and the
GPU kernel log window must be clean (`gpu_kernel_log_faults`).

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/OpenCL_Compute_Concurrency
./run.sh [--procs 2] [--queues 4] [--reps 16] [--size 128] [--timeout 300] [--icd PATH]
```

Result `OpenCL_Compute_Concurrency.res`, logs in `results/OpenCL_Compute_Concurrency/run-*`.
YAML params `PROCS QUEUES REPS SIZE TIMEOUT ICD` map to the options of the same name.

SKIP: python3, `/dev/kgsl-3d0`, loader or Adreno ICD absent, or no GPU device.
Needs the overlay build.

## Overlap proof

Each client builds its program and fills its buffers, announces readiness and
waits for a go file; run.sh releases all clients together. Every client prints
its timed launch window (CLOCK_MONOTONIC seconds). The suite prints the windows
and FAILs when the common intersection of the windows is not positive or a
client reports no window.
