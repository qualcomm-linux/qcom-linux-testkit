# Kernel suites

<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

Kernel suites are grouped by the level of the one objective each suite
tests, so the tests for a purpose can be found and planned together:

| Folder | Holds |
|---|---|
| [Baseport](Baseport) | Functional, ABI and negative tests, and presence checks |
| [Concurrency](Concurrency) | Concurrent clients, overlapping operations and contention |
| [Stress](Stress) | Stability iterations, endurance runs, leak and stress loops |
| [KPI](KPI) | Latency, throughput, cost and timing measurements, optionally against limits |

The domain folders below keep every level, including KPI and stability
suites, but only for the topic each row names. Other suites in the same
general area follow the level folders above:

| Folder | Holds |
|---|---|
| [DEBUG](DEBUG) | Debug-build CoreSight, QDSS and DCC suites |
| [DCVS](DCVS) | Bus and memory DCVS: Freq_Scaling, bandwidth-monitor (BWMON) and memory-latency voting, and CPU-to-bus votes. CPUFreq policy, governor and DDR statistics suites follow the level folders |
| [Scheduler](Scheduler) | Scheduler placement and fairness, such as CPU affinity. CPU hotplug suites follow the level folders |
| [RT-tests](RT-tests) | PREEMPT_RT latency and real-time clients |

The folder follows the objective, not the suite name. A functional suite that
also prints KPI lines stays in `Baseport`, and a suite named `_Validation`
whose objective is a stress loop belongs in `Stress`.

New suites sit directly under one of these folders, at
`Runner/suites/Kernel/<Folder>/<Suite>`. `run-test.sh all` discovers suites
only to that depth (`find -maxdepth 3`), so do not add another directory
level. The existing `Baseport/Storage` and `Baseport/USB` groups sit one level
deeper and run by name or through their YAML.

A suite keeps its name and testcase result ID when it moves between folders.
Its YAML `cd` step, README commands, `Runner/plans` entries and any CI lists
that name its path must change with it, as must external LAVA definitions
that use the path.
