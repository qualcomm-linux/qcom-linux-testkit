Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR-SMMU-Capture-KPI

Debug build only. For each TMC-ETR with `iommus`, in each offered `flat` and
`tmc-sg` mode, runs `WARMUP` unmeasured then `SAMPLES` measured captures of a
bounded traced CPU workload. Reports capture wall time (ms, `/proc/uptime`,
10 ms resolution) and trace bytes read, as median/min/max, in the log and in
`results/ETR-SMMU-Capture-KPI-kpi.tsv`.

```sh
./run.sh [--samples N] [--warmup N] [--buffer-size BYTES] [--max-capture-ms MS] [--min-bytes N] \
         [--decode-bytes BYTES] [--time-budget S]
```

Goals are optional; there is no default threshold. A sample without decodable
source trace invalidates the measurement (FAIL): the oldest and the newest
`--decode-bytes` (default 0x40000, 0 decodes the whole capture) of each read
must carry the source trace ID with an alignment synchronization packet. The
remaining samples still run, the FAIL names how many of them were invalid, and
each invalid sample prints its capture log, size, duration, trace ID table and
kernel log window. A
whole 4 MiB capture takes minutes to decode in shell tools on some targets, so
only these two windows are decoded; the decode is not part of the measured
capture time. The run stops starting captures once `--time-budget` seconds
(default 840) could be exceeded and records a FAIL for each ETR and mode not
measured, so a verdict is always published inside the LAVA test timeout. SKIP: no CoreSight bus, not
root, no ETR with `iommus`, tracing already active.

The kernel log of each capture is saved and scanned for SMMU context faults of
the ETR stream IDs and CoreSight faults; one fails the suite. A capture whose
kernel log window lost its start (the printk ring buffer wrapped) is named as
incomplete evidence.
