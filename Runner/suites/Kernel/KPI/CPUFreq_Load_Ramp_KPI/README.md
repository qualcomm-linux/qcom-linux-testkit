# CPUFreq_Load_Ramp_KPI

KPI suite for the CPU frequency driver. It measures how fast the governor
follows a real load. For every CPUFreq policy, with its current governor
(normally schedutil), it starts a busy loop pinned to the least busy CPU of
the policy and measures how long the frequency takes to reach the policy
cap. It then stops the loop and measures how long the frequency takes to
fall back to the idle level. This repeats for several cycles.

```sh
cd Runner/suites/Kernel/KPI/CPUFreq_Load_Ramp_KPI
./run.sh [--policies "policy0 policy4"] [--governor G] [--iterations N]
         [--up-ceiling-ms N] [--down-ceiling-ms N] [--up-timeout-ms N]
         [--down-timeout-ms N] [--load-ms N] [--idle-ms N] [--poll-us N]
         [--heartbeat-ms N] [--floor-ms N] [--min-busy-pct N] [--max-runtime S]
cat CPUFreq_Load_Ramp_KPI.res
```

## What is measured

The bundled `Runner/utils/cpufreq_kpi_client.py` runs each cycle in one
process on `CLOCK_MONOTONIC`:

1. **Cap.** It reads `scaling_max_freq` and takes the highest table
   frequency within it as this cycle's cap, so a thermal limit that changes
   between cycles moves the target with it. It reads the cap again at the
   end of the load window.
2. **Idle.** It starts the heartbeat (below), drops the policy to its floor
   (below), waits 100 ms, then samples
   `scaling_cur_freq` every `--poll-us` for `--idle-ms`. The p90 of these
   samples is the idle level for this cycle. A cycle whose idle level is
   already at the cap cannot show a ramp up or down and is reported as
   at-top, not measured. The heartbeat stops before the load starts.
3. **Ramp-up.** It forks a busy loop pinned to the load CPU. The loop reads
   its affinity back and refuses to start, which fails the policy, unless
   it is confined to that CPU alone. The client
   then times until `scaling_cur_freq` is within 1 MHz of the cap, at most
   `--up-timeout-ms`. The load continues for at least `--load-ms`, and any
   drop of the request under the continuing load is recorded.
4. **Load evidence.** Over the load window, the loop's own CPU time
   (`utime + stime` in `/proc/<pid>/stat`) as a share of the window, and the
   busy share of the load CPU from `/proc/stat`. Both must reach
   `--min-busy-pct`, so a load CPU kept busy by something else, with the
   loop starved, does not pass.
5. **Ramp-down.** It kills the loop, restarts the heartbeat and times until
   `scaling_cur_freq` is at or below that cycle's idle level, at most
   `--down-timeout-ms`.
   Each `RAMP i=` line also carries the down window's evidence:
   `down_idle_calls_d` and `down_idle_sleeps_d` (idle entries of the load
   CPU that asked to stop its tick, and those that stopped it, from
   `/proc/timer_list`, root only, read before the loop stops), `down_tick_stopped`,
   `down_busy` (the load CPU's busy share), `hb_switches` (the heartbeat's
   context switches) and `down_hw_khz` (`cpuinfo_cur_freq` at the end). When
   a cycle does not fall back, the FAIL names these, and the suite prints
   the sched/debug run-queue dump and the root cfs_rq `h_nr_runnable` check
   of the policy's CPUs. A `down_idle_calls_d` of 0 means the load CPU
   never went idle with a tick stop requested; on a single-CPU policy
   schedutil's `sugov_hold_freq()` then keeps its request.

**Heartbeat.** schedutil re-evaluates a policy only on scheduler events of
its CPUs (`cpufreq_update_util()` from enqueue, dequeue and the tick). When
every CPU of the policy is fully idle under nohz, there are none, and
`policy->cur` keeps whatever was last chosen, often the cap left by an
earlier user of the policy. With `--heartbeat-ms N` a task pinned to the
load CPU sleeps N ms between wakeups during the idle sampling and the
ramp-down. The default is 2.5 scheduler ticks rounded up, from `CONFIG_HZ`
(10 ms at HZ=250, 25 ms at HZ=100; HZ=100 is assumed when the kernel
configuration is unreadable). The period must be longer than one tick:
with the next wakeup within a tick, the idle governor keeps the load CPU's
tick running, so the kernel never counts an idle entry that stopped it,
and on a single-CPU policy schedutil's busy-CPU hold (`sugov_hold_freq()`)
keeps the last request. The ramp-down would then time the hold, not the
governor. An explicit period of one tick or less is accepted with a
warning. Its utilization is a few
percent, so the governor's own choice for a lightly loaded policy is what
is read as the idle level and as the end of the ramp-down. A policy still
at its cap with the heartbeat running is held there by other load or by
the governor, and is reported as at-top.

**Floor drop.** With `--floor-ms N` (default 300) each cycle, with the
heartbeat already running, first lowers `scaling_max_freq` to the lowest
table frequency, waits up to N ms for `scaling_cur_freq` to follow, keeps
the floor for three heartbeat periods (at least 20 ms) and restores
`scaling_max_freq` before the idle sampling. The governor then chooses the
idle level again from the floor, with the same light load, instead of
keeping a frequency left by an earlier user. The floor needs the heartbeat
and is not used with `--heartbeat-ms 0`:

- With fast switching (`scmi-cpufreq` with fast channels, `qcom-cpufreq-hw`
  without an OPP table), schedutil applies a new limit only at the next
  scheduler event on a policy CPU.
- Without it (`qcom-cpufreq-hw` on a devicetree with a CPU OPP table, as
  on the kodiak, lemans, monaco and shikra boards), the limits callback
  moves `policy->cur` to the floor at once
  (`cpufreq_policy_apply_limits()`), but schedutil's own last choice
  changes only at its next update. Restored before that update, schedutil
  still holds its choice from before the floor. When it chooses that
  frequency again, `sugov_update_next_freq()` skips the request as
  unchanged, and the policy stays at the floor while the governor's choice
  resolves to the one it held before the floor, under a full load the cap.
  The hold gives it scheduler events while the floor is in place.

A policy that the governor raises back to its cap while idle is still
reported as at-top, with the number of cycles whose floor drop reached the
lowest frequency and the busy share of the policy's CPUs over the idle
sampling (`idle_busy=`, the poll CPU left out).

The value restored is the suite's snapshot of `scaling_max_freq`, taken
once before the run, not a value read during it. `scaling_max_freq` reads
`policy->max`, which includes every freq QoS cap, a cpufreq cooling
device's among them, and writing such a value back would keep the cap as the
user limit. So there is no floor drop for a policy whose `cpufreq-cpuN`
cooling device is active at the snapshot (the log names it), and a cycle in
which one is active skips its drop (`floor_skipped=`). The restore writes
only while `scaling_max_freq` still reads the floor: a value set by another
writer is left in place, the run stops and the policy is a SKIP. Each write
is read back for up to 1 s, as `policy->max` follows it in a queued policy
update. A restored value held lower by a cooling device that became active
is reported with the device (`floor_restore=held_...`), not as a failure;
one that reads lower with no active cooling device is a FAIL with the caps
and the driver (`scmi-cpufreq` applies firmware performance limits as a
freq QoS cap that sysfs does not show). The suite writes only
`scaling_max_freq`, never `scaling_min_freq`, and its restore after each
policy and on signals follows the same rules.

`scaling_max_freq` already includes thermal cooling-device limits (freq
QoS). When the cap is below `cpuinfo_max_freq`, the log names the limits:
scaling_max, the `cpufreq-cpuN` cooling devices with their states, the LMh
interrupt and boost. A cycle whose cap fell during the load, and which
reached the lowered cap, is reported as capped and not judged. The sampler
runs on a CPU outside the policy when one is online. Otherwise it runs on
another member and the log warns that it adds a little load.

`scaling_cur_freq` is the governor's applied request (`policy->cur`), and it
can be read without side effects. Repeated `cpuinfo_cur_freq` reads would
make the core resynchronize `policy->cur` whenever the hardware value
differs, which disturbs the governor being measured. So `cpuinfo_cur_freq`
is read only once per cycle, at the end of the load window, when it is
readable, together with the request at that moment. A hardware value below
that request (LMh throttling on `qcom-cpufreq-hw`) is reported, not judged.

KPIs: median, p90 (nearest rank) and max ramp-up and ramp-down in ms per
policy over the judged cycles, the caps seen, the governor's
`rate_limit_us`, and the lowest CPU busy share and loop CPU share.

## Defaults

| Option | YAML | Default | Notes |
| --- | --- | --- | --- |
| `--policies` | `CPUFREQ_POLICIES` | every policy | must exist when given |
| `--governor` | `RAMP_GOVERNOR` | current | selected for the run, restored after |
| `--iterations` | `RAMP_ITERATIONS` | 5 | 1 to 20 |
| `--up-ceiling-ms` | `RAMP_UP_CEILING_MS` | 500 | judged on the slowest cycle |
| `--down-ceiling-ms` | `RAMP_DOWN_CEILING_MS` | 2000 | judged on the slowest cycle |
| `--up-timeout-ms` | `RAMP_UP_TIMEOUT_MS` | 2000 | at least the up ceiling |
| `--down-timeout-ms` | `RAMP_DOWN_TIMEOUT_MS` | 4000 | at least the down ceiling |
| `--load-ms` | `RAMP_LOAD_MS` | 2000 | load window per cycle |
| `--idle-ms` | `RAMP_IDLE_MS` | 500 | idle sampling per cycle, 100 to 5000 |
| `--poll-us` | `RAMP_POLL_US` | 1000 | sampling period, 200 to 10000 |
| `--heartbeat-ms` | `RAMP_HEARTBEAT_MS` | 2.5 ticks from `CONFIG_HZ` (10 at HZ=250) | idle and ramp-down heartbeat, 0 disables, up to 100 |
| `--floor-ms` | `RAMP_FLOOR_MS` | 300 | floor drop before each cycle, 0 disables, up to 2000 |
| `--min-busy-pct` | `RAMP_MIN_BUSY_PCT` | 90 | floor for both load shares |
| `--max-runtime` | `RAMP_MAX_RUNTIME_S` | 300 | whole run |

Calibration from the first LAVA run (meta-qcom-main base, schedutil),
where a cycle could be judged: ramp-up median 1.2 to 2.7 ms and max 3.0 to
3.6 ms (iq-8275-evk policy3, qcs8300-ride-sx policy2, sm8750-mtp policy6),
ramp-down 501 to 541 ms. Those three policies were measured before the
heartbeat existed, so the other boards have no ramp-up data yet. The up
ceiling stays at 500 ms until the heartbeat run measures every board. 500 ms
is above the slowest healthy ramp the PELT estimate below allows, 75 to
150 ms from idle, and catches a governor that stops tracking the load.
schedutil requests `1.25 * util / capacity` of the maximum
frequency, so it reaches the cap once PELT utilization passes about 80% of
capacity. With the default 32 ms PELT half-life, a load starting from idle
gets there after about 75 ms. Frequency invariance makes it longer when the
load starts at a low frequency. A new task starts with half the CPU's spare
capacity as utilization (`post_init_entity_util_avg()`), which is why the
measured ramps take a few ms. After the
load stops, blocked utilization decays with the same half-life. On an idle
nohz CPU it is updated only by the periodic blocked-load update or by a
wakeup, so the return takes hundreds of ms; 2000 ms bounds it. A default
cycle takes at most 6.5 s (idle, load window, ramp-down timeout), so 5 cycles
stay within about 35 s per policy and `--max-runtime` bounds the whole run.

## Results

- **PASS**: at least half of the cycles (rounded up) were judged, every
  judged cycle reached the cap and returned to the idle level, with the load
  CPU at least `--min-busy-pct` busy and the loop using at least
  `--min-busy-pct` of it, and the slowest ramp-up and ramp-down are within
  their ceilings. The PASS line and the KPI table give the idle p90 the
  ramps started from, and the at-top and capped cycle counts. A PASS with
  some policies skipped names them in the final result line, and the log
  lists the result of every policy.
- **FAIL**:
  - the frequency never rose above the idle p90 under the load, or rose but
    did not reach the cycle's cap within `--up-timeout-ms` (the caps are
    shown);
  - it did not return to the idle level within `--down-timeout-ms`;
  - a ceiling was exceeded;
  - the load evidence is below `--min-busy-pct` (CPU busy share or loop CPU
    share), so a run without the load cannot pass;
  - the client failed (the loop's affinity did not read back as the load
    CPU, an unreadable source), the runtime budget
    ended the run early, or the governor could not be selected or restored;
  - cpufreq kernel errors were logged during the run;
  - cycles started at the cap while idle and the root `cfs_rq` of a policy
    CPU counts more runnable than queued tasks (`h_nr_runnable` above
    `h_nr_queued` in `/sys/kernel/debug/sched/debug`, in two dumps 1 s
    apart). That is the runnable leak fixed upstream by 029fd68a2633
    ("sched/fair: Fix h_nr_runnable leak in dequeue_hierarchy()"), which
    makes schedutil read idle CPUs as busy. The log prints the run-queue
    counts of the policy CPUs whenever a cycle started at the cap;
  - invalid options, `--policies` naming an absent policy, or `--governor`
    naming an unavailable or non-load-tracking governor (performance,
    powersave, userspace);
  - no policy while the devicetree declares DVFS.
- **SKIP**:
  - the policy's current governor does not follow the load (select one with
    `--governor schedutil`, YAML `RAMP_GOVERNOR`);
  - no cycle to judge: every cycle started at the cap while idle with the
    heartbeat running, or saw the cap fall during the load (thermal). The
    line names the busiest policy CPU over the idle sampling, the sampler
    left out. Above 80% busy that is background load. Below it, a steady CFS
    load does not explain the cap: schedutil requests
    `1.25 * util / capacity` of the top frequency and ondemand jumps to it
    above `up_threshold` (80). A burst of load can still hold it, since
    at-top needs only 10% of the samples at the cap, as can a boost (iowait,
    `uclamp.min`, a runnable RT task), a cap lowered to the idle level, or a
    kernel utilization accounting defect other than the runnable leak,
    which is a FAIL (above);
  - fewer judged cycles than half of `--iterations`, with the at-top and
    capped counts and the judged values for reference;
  - another writer changed `scaling_max_freq` during the run (left in
    place);
  - a single frequency within the limits, no online CPU, only one online
    CPU, or the online CPUs went offline during the 1 s busy window;
  - python3 or basic utilities missing, or no policy and no devicetree DVFS.

At-top and capped cycles are excluded from the KPIs, and the log warns. The
suite writes `scaling_max_freq` only for the floor drop, and changes the
governor only for `--governor`; it restores both after each policy and on
signals, and retries at the end of the run a restore that failed because the
policy had no online CPU. Root is needed unless `--floor-ms 0` is given and
the governor is kept.
Evidence: `results/CPUFreq_Load_Ramp_KPI/run-*/` under the invocation
directory: the client log with every sampled frequency change
(`RAMP-SERIES`), `cycles.tsv`, the capped and judged cycles and the KPI
table.

## Image applicability

Traced at meta-qcom 86333f14 and meta-qcom-distro 330e65e. The default
build runs the linux-qcom-next kernel (`PREFERRED_PROVIDER_virtual/kernel ?=
"linux-qcom-next"` in `conf/machine/include/qcom-base.inc`,
`recipes-kernel/linux/linux-qcom-next_git.bb`); the 6.18 and RT builds use
`linux-qcom_6.18.bb` and `linux-qcom-rt_6.18.bb`. Each is configured from
`defconfig`, `kernel/configs/hardening.config`, `arch/arm64/configs/prune.config`
and `arch/arm64/configs/qcom.config`. Two builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | `CONFIG_ARM_QCOM_CPUFREQ_HW=y`, `CONFIG_CPU_FREQ_STAT=y` (`defconfig`); `python3` (pulled in by `gstreamer1.0-python` and `python3-dbus`, `packagegroup-qcom-test-pkgs`) for the load generator |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
