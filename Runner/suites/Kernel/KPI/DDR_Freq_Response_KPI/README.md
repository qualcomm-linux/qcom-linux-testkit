# DDR_Freq_Response_KPI

Measures how quickly DDR follows a memory bandwidth load. The CPU bandwidth
monitor and cpufreq vote DDR bandwidth through the interconnect framework,
the aggregated `ebi` vote in `<debugfs>/interconnect/interconnect_summary`
sets the DDR clock plan, and `qcom_stats` `ddr_stats` reports the residency
per DDR frequency. `DDR_Freq_Residency_KPI` reports where DDR spends its time
under load; this suite reports how long the change takes.

## What is measured

Each cycle polls every `--poll-ms` milliseconds on the `/proc/uptime` clock
(10 ms resolution):

1. An idle window of `--idle-seconds` sets the idle level: the highest
   `ebi` average and peak vote seen, and the DDR frequency with the most
   residency.
2. `--workers` memory bandwidth workers run for `--load-seconds`.
   - `vote_rise_ms`: time until the `ebi` vote exceeds the idle level.
   - `ddr_rise_ms`: time until DDR runs above its idle frequency.
     - With `qcom,qmp` on the stats node, each read returns current durations.
       The rise is the first read with residency above the frequency that
       dominated the idle window.
     - Without it, the always-on processor publishes residency only when DDR
       changes frequency. The rise is then the first publication after the
       load starts. It counts only if the next publication, after the load
       stops, adds residency above the frequency DDR left.
3. `vote_fall_ms`: time from the load stop until the vote is back at the idle
   level, waiting at most `--settle-seconds`.

`--warmup` cycles are discarded, then `--samples` cycles give the median,
minimum and maximum of each metric in `kpi.tsv` and the log. Per-cycle values
are in `cycles.tsv` and the kernel, image, governor, DDR rise mode, baseline
and workload in `provenance.tsv`, under `results/DDR_Freq_Response_KPI/`.

## CPUFreq floor baseline

On SoCs whose CPU OPPs carry DDR bandwidth votes, a CPUFreq policy left at a
high OPP keeps voting the top DDR level while the system is idle, so the load
cannot raise the vote. When no metric responded on the governor baseline and a
CPU holds the highest `ebi` peak vote, the suite logs the CPUFreq policies and
repeats the cycles with every policy capped at `cpuinfo_min_freq` during each
idle window. The cap is lifted just before each load starts, so the rise is
still driven by the load through the governor. Cycles record the baseline in
`cycles.tsv` (the governor cycles are kept in `cycles-governor.tsv`), and the
PASS or SKIP names it. The original `scaling_max_freq` values are restored
after every idle window and at exit. `--cpufreq-floor 0` disables this.

A cycle in which the vote or the frequency does not rise counts as no response
and is excluded from the statistics. When nothing rose in any cycle, for
example because DDR is pinned or already at the voted level, the suite reports
SKIP, or FAIL with `--require-response 1`. The SKIP names the last cycle's
vote levels and frequencies, and the client holding the highest DDR peak
vote. When the `ebi` peak is above every consumer vote, the SKIP says the
interconnect provider still holds its boot-time bandwidth because sync_state
has not run, and names the providers whose `state_synced` reads 0. The goals `--max-vote-rise-ms`,
`--max-ddr-rise-ms` and `--max-vote-fall-ms` apply to the medians and are not
enforced by default. The kernel must log no `qcom_stats` or AOSS QMP errors.

## Usage

```sh
./run.sh [--samples N] [--warmup N] [--idle-seconds S] [--load-seconds S] [--settle-seconds S]
         [--poll-ms N] [--workers N|auto] [--max-vote-rise-ms N] [--max-ddr-rise-ms N]
         [--max-vote-fall-ms N] [--require-response 0|1] [--cpufreq-floor auto|0]
         [--required 0|1]
```

The LAVA definition exposes `DDR_KPI_SAMPLES`, `DDR_KPI_WARMUP`,
`IDLE_SECONDS`, `LOAD_SECONDS`, `SETTLE_SECONDS`, `POLL_MS`, `WORKERS`, the
three optional goals, `REQUIRE_RESPONSE`, `DDR_CPUFREQ_FLOOR` and `REQUIRED`.

Yocto, Debian, Ubuntu and CentOS use image-provided tools and no packages are
installed. The test mounts debugfs on `/sys/kernel/debug` when needed and
unmounts it afterwards.
