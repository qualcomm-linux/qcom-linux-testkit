# DDR_Stats_Stability_Validation

Validates the Qualcomm DDR statistics exported by the `qcom_stats` driver
(`drivers/soc/qcom/qcom_stats.c`) over a bounded run of alternating
memory-load and idle phases, so the DDR vote goes up and down repeatedly while
the statistics are sampled.

## What is checked

- The `qcom,rpmh-stats` node is bound to `qcom_stats` and `ddr_stats` exists
  (the same discovery as `DDR_Stats_Validation`).
- Phases of `--phase-seconds` alternate between `--load-workers` memory
  bandwidth workers and idle for `--duration` seconds. Every
  `--sample-seconds` the test reads `ddr_stats` and the SoC sleep stats
  (`ddr`, `aosd`, `cxsd`, when present). Every read must be well-formed and no
  count, duration or accumulated sleep time may be lower than in the previous
  read. The first failing phase and sample are reported and the run stops.
- With `qcom,qmp` freqsync, frequency residency must advance in every phase by
  no more than the time between the phase's first and last read.
- Over the whole run, the frequency residency added must not exceed the
  elapsed time. Without freqsync the run first waits for a residency
  publication triggered by a short load, so the run starts from fresh data;
  if residency is never published the check is a FAIL naming the missing
  `qcom,qmp` property when the SoC has an AOSS QMP node, and a SKIP otherwise.
- `qcom_stats` stays bound after every phase.
- Allocated file handles, the task count, slab memory and kernel stack plus
  page table memory do not grow beyond the limits, and the kernel logs no `qcom_stats` or AOSS QMP errors.

## Usage

```sh
./run.sh [--duration S] [--phase-seconds S] [--sample-seconds S] [--load-workers N|auto]
         [--max-file-growth N] [--max-slab-growth-kb N] [--max-task-growth N]
         [--max-kernel-mem-growth-kb N] [--required 0|1]
```

| Option | Default | YAML parameter |
| --- | --- | --- |
| `--duration` | 180 | `DURATION` |
| `--phase-seconds` | 15 | `DDR_PHASE_SECONDS` |
| `--sample-seconds` | 3 | `DDR_SAMPLE_SECONDS` |
| `--load-workers` | auto (online CPUs) | `DDR_LOAD_WORKERS` |
| `--max-file-growth` | 256 | `MAX_FILE_GROWTH` |
| `--max-slab-growth-kb` | 16384 | `MAX_SLAB_GROWTH_KB` |
| `--max-task-growth` | 32 | `MAX_TASK_GROWTH` |
| `--max-kernel-mem-growth-kb` | 65536 | `MAX_KERNEL_MEM_GROWTH_KB` |
| `--required` | 0 | `REQUIRED` |

Per-phase residency, average frequency and resource counters are in
`results/DDR_Stats_Stability_Validation/run-*/phases.tsv`.

Yocto, Debian, Ubuntu and CentOS use image-provided tools and no packages are
installed. The test mounts debugfs on `/sys/kernel/debug` when needed and
unmounts it afterwards.
