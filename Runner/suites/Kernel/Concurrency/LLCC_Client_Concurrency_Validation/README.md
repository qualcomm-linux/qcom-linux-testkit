# LLCC_Client_Concurrency_Validation

Concurrency validation of the Last Level Cache Controller path with a CPU memory client and a
display client running together.

Objective: run `memtester` (1024 MB, capped at half of MemAvailable; a python3 memory eater is
the fallback) and a Weston client (`weston-simple-egl`, else `weston-simple-shm`) in four phases
of DURATION seconds: idle (Weston only), CPU only, display only, both. Upstream `llcc-qcom`
(`drivers/soc/qcom/llcc-qcom.c`) exposes no slice status, usage or perfmon file, so the suite reads
the interconnect instead: every client that reaches DDR through the LLCC votes on the LLCC nodes of
the icc-rpmh providers (`qns_llcc` in the gem_noc, `llcc_mc` in the mc_virt), and
`/sys/kernel/debug/interconnect/interconnect_summary` lists each request with its consumer device.
The summary is sampled about every 500 ms in every phase; only requests on the LLCC nodes count
(a CPU also votes its L3 path, `qhs_llcc` is the configuration port).

Consumers:

- CPU-side: the CPU OPP votes (`cpuN`) and the CPU bandwidth monitors bound to `qcom-bwmon`
  (`qcom,*-cpu-bwmon`, path APPSS_PROC to LLCC). LLCC bandwidth monitors count every master and
  are logged only.
- Display-side: MDSS and DPU (`mdp0-mem`, `mdp1-mem`) and the GPU (`gfx-mem`).

## Checks

1. CPU client: a CPU-side LLCC vote rises above idle (`keyed_samples_rise`: load median above
   the idle p90, or at the monitor's top OPP while idle is below it). Every CPU-side vote already
   at its top at idle is logged, not judged.
2. Display client: a display-side consumer holds a non-zero median vote on the LLCC nodes. Its
   rise against idle is logged only: display votes follow the planes, not the client load.
3. Both clients: the CPU-side rise holds (the display client does not starve it) and a
   display-side vote is held in the same window.
4. Every phase: no LLCC node shows a peak below its highest request peak or an average below the
   sum of its request averages (`interconnect_summary_aggregate_violations`) in two consecutive
   snapshots. A mismatch seen in one snapshot only is an `icc_set_bw()` update in flight and is
   counted, not failed.
5. The kernel log shows no LLCC, display or memory fault (`kernel_fault_report`). A CPU client
   that exits with a status other than 0 or 124, logs `FAILURE`, or a display client that exits
   before the phase ends, is a FAIL.

The console shows every consumer's votes per phase (`[VOTES]`: samples, min/median/max, changes),
one `LLCC-RISE` line per CPU-side consumer and phase, the aggregation counts and the first
confirmed `LLCC-AGGREGATE` mismatches.

## Images

| Image | Ships | Expected |
|---|---|---|
| Yocto qcom-multimedia-image (base) | `CONFIG_QCOM_LLCC`, `CONFIG_QCOM_ICC_BWMON`, debugfs, Weston and `weston-examples` (image recipe), `memtester` (packagegroup-qcom-benchmark) | PASS on SoCs with an LLCC node |
| Yocto overlay (qcom-multimedia-proprietary-image) | requires qcom-multimedia-image | PASS on SoCs with an LLCC node |
| SoC without an LLCC node (qcm2290/agatti) | no `qcom,*-llcc` DT node | SKIP |

## Standalone usage

    ./run.sh [--duration 20] [--mem-mb auto] [--interface auto] [--required 0]

`--interface` names an interconnect_summary file, auto is the debugfs one. Results are in
`LLCC_Client_Concurrency_Validation.res` and `results/`.

## SKIP and FAIL conditions

- SKIP: no enabled `qcom,*-llcc` node; interconnect_summary not readable (debugfs); no connected
  display connector, no Weston client or compositor; neither memtester nor python3 installed, or
  less than 16 MB usable; no CPU-side voter and no bandwidth monitor node in the device tree.
- FAIL: an LLCC node not bound to `qcom-llcc`; no `qns_llcc` or `llcc_mc` node in the summary; no
  CPU-side request on the LLCC nodes although the device tree has bandwidth monitors.

`--required 1` turns the interconnect summary and display SKIPs into FAIL.

## Not covered here

Per-slice activation (`llcc_slice_activate` is an in-kernel API only), functional and KPI levels
are separate suites and open gaps.
