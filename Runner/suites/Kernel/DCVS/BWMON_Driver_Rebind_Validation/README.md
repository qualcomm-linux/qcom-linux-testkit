# BWMON_Driver_Rebind_Validation

Exercises the `qcom-bwmon` unbind and bind lifecycle of every Qualcomm
bandwidth monitor, repeated for `--cycles`.

**Disruptive:** while a monitor is unbound its bandwidth path is left to the
other voters. Run it on a fresh boot, as the last or only suite of a job.

## Checks

1. Binding an unknown device name is rejected.
2. Per cycle and monitor: after unbind the device is unbound, its interconnect
   request rows are gone, its interrupt action is gone from
   `/proc/interrupts`, a second unbind is rejected and the other monitors'
   requests are still present.
3. After bind the device is bound to `qcom-bwmon` and, within
   `--settle-seconds`, votes a value above 0 that is an OPP of its table
   (the driver casts no vote at start, the first interrupt does).
4. The rebound monitor raises its median vote under memory load above the
   higher of its idle median and its settled idle vote unless that is at its
   top OPP, and returns to its
   settled idle vote, the highest idle median of its cycles, within
   `--settle-seconds` after the load. A vote that stays above it FAILs; the
   FAIL names the zero-traffic hold of kernel#1732 only when the vote stopped
   changing for at least the last 10 samples and 1 s of the window (500 ms
   for `--settle-seconds 1`), also
   after a partial fall. An LLCC monitor
   (`qcom,*-llcc-bwmon`) may return to the ambient level of the other DDR
   masters instead, logged, when its median after the load is below its
   loaded median.
5. All monitors are rebound in cleanup and the kernel log stays clean.
6. Resources: file handles (+256), tasks (+64) and unreclaimable slab
   (SUnreclaim, +8192 kB) do not grow from the start to the end. Total slab
   is logged only. Kernel-held memory (`kernel_kb`) and SUnreclaim are
   sampled after every cycle (`resources.log`, and `resources-<device>.log`
   per monitor from before its first cycle) and judged on their trend, over
   all cycles and over the cycles of every monitor: they FAIL when both the
   median and the trimmed mean of the per-cycle increments, scaled over
   those cycles, exceed +16384 kB for `kernel_kb` or +4096 kB for
   SUnreclaim. A single low or high snapshot changes at most two
   increments, one up and one down, and raises neither statistic, while a
   leak in one monitor's bind path shows in that monitor's cycles. With
   fewer than 2 increments over all cycles that check SKIPs.

## Console output

The console log carries what is needed to debug a failure: per cycle the
bw_mem load result and, for the idle, load and post-load windows, the
rebound monitor's sample count, min/median/max vote and vote changes, plus
the `/proc/interrupts` lines at the start and end. The idle and post-load
windows are traced as fast as the shell allows, so a held vote is told from
a fall; the load window is sampled about every 500 ms.

## Requirements

- Enabled `qcom,*-cpu-bwmon`, `qcom,*-llcc-bwmon`, `qcom,msm8998-bwmon` or
  `qcom,sdm845-bwmon` nodes bound to the upstream `qcom-bwmon` driver
  (`CONFIG_QCOM_ICC_BWMON`).
- debugfs mounted on `/sys/kernel/debug` (`CONFIG_DEBUG_FS`,
  `CONFIG_INTERCONNECT`) for `interconnect/interconnect_summary`.
- A memory load tool from the image: lmbench `bw_mem`, else `dd`. One worker
  is pinned to every online CPU with `taskset` when it is present.
- Root.
- Writable `/sys/bus/platform/drivers/qcom-bwmon/{bind,unbind}`, else SKIP.

## Usage

```sh
./run.sh [--cycles 3] [--settle-seconds 3] [--load-seconds 4]
```

LAVA parameters: `CYCLES`, `SETTLE_SECONDS`, `LOAD_SECONDS`.

## Results

Evidence (vote traces, snapshots, kernel log window) is kept under
`results/<suite>/run-*` next to `run.sh`. An image without BWMON nodes, without
debugfs or without a load tool SKIPs with the missing piece named; a BWMON node
that is not bound, or any failed assertion, FAILs with the device and values.
