# OpenCL_Compute_Stability

Overlay image (Adreno OpenCL ICD) stability of repeated OpenCL use. Each of
`--iterations` iterations starts fresh client processes for matmul fp32, FFT and
buffer copy (1 MiB) and requires a PASS from each. The first iteration is the
warm-up: KGSL `/sys/class/kgsl/kgsl/page_alloc` after it is the baseline, and the
value after the last iteration may exceed it by at most `--growth-kb` (the
processes have exited, so their GPU memory must be released; the limit absorbs
other GPU clients such as a compositor). When the sysfs file is unreadable the
growth check is logged and not judged. `/dev/kgsl-3d0` must remain and the kernel
log window must be clean. The first failing iteration stops the run.

`--time-budget` (default 840 s) keeps the run inside the 20 minute LAVA
definition timeout. An iteration starts only when twice the longest iteration
so far still fits, and a case gets at most the time left in the budget, so a
hung client still ends with a published FAIL. Stopping before `--iterations`
completed is a FAIL naming the iterations run and the time used. The console
names each case as it starts, so a SoC reset shows the case that was running.

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/OpenCL_Compute_Stability
./run.sh [--iterations 10] [--size 128] [--timeout 300] [--growth-kb 4096] [--time-budget 840] [--icd PATH]
```

Result `OpenCL_Compute_Stability.res`. YAML params `ITERATIONS SIZE TIMEOUT GROWTH_KB TIME_BUDGET ICD`.
SKIP: python3, `/dev/kgsl-3d0`, loader or Adreno ICD absent, or no GPU device.
Needs the overlay build.

## Memory judgement

`page_alloc` is sampled after every iteration and the table is printed. The
verdict uses the lowest of the last three samples against the post warm-up
baseline, so one transient allocation by another GPU client does not fail the
run but a lasting rise does. The 4096 KiB default is not yet derived from
measured data and must be tuned from LAVA runs on several boards. A failing
iteration prints its client logs to the console.
