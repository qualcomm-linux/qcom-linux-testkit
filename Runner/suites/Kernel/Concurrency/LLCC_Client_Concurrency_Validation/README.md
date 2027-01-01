# LLCC_Client_Concurrency_Validation

Concurrency validation of the Last Level Cache Controller slices with a CPU memory client
and a display client running together.

Objective: run `memtester` (1024 MB, capped at half of MemAvailable; a python3 memory eater
is the fallback) and a Weston client (`weston-simple-egl`, else `weston-simple-shm`) in three
phases (CPU only, display only, both). The LLCC slice status, usage or perfmon counters must
grow under each client alone, every slice active under one client must keep growing with both
(no starvation), and the kernel log must show no LLCC, display or memory fault.

Build: Yocto base image. The slice interface is downstream or posted (FROMLIST) only.
Upstream `llcc-qcom` exposes no slice status or perfmon node.

## Standalone usage

    ./run.sh [--duration 20] [--mem-mb auto] [--interface auto] [--required 0]

Results are in `LLCC_Client_Concurrency_Validation.res` and `results/`. Counters, commands and
verdict reasons are printed to stdout.

## SKIP conditions

- no enabled `qcom,*-llcc` node;
- no file with numeric counters under a `*llcc*` path with slice, usage, status, counter or
  perfmon in its name (the missing node is named in the reason);
- no connected display connector, no Weston client or compositor;
- neither memtester nor python3 installed, or less than 16 MB usable.

`--required 1` turns the interface and display SKIPs into FAIL.

## Not covered here

Functional, stability and KPI levels of the same interface are separate suites and are open gaps.

## Idle baseline

An idle phase (no client, Weston running, same duration) runs first. A slice counter counts as
client-driven only when its growth under the client exceeds twice its idle growth. The log prints an
`LLCC-DELTA` line per file with the idle and phase deltas. A CPU client that exits with a status other
than 0 or 124, or logs a `FAILURE`, is a FAIL. A missing LLCC device tree node is always a plain SKIP.
