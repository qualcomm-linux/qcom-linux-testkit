Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# STM Trace Marker ETR Sinks

Debug build validation. Routes ftrace into the CoreSight STM through the
`ftrace` STM source and checks every TMC sink the STM reaches: the ETF and each
ETR (an ETR sits behind the ETF, or directly behind the funnel, depending on the board).

For each sink, with all CoreSight sources and sinks idle, the test links
`/sys/class/stm_source/ftrace/stm_source_link` to the STM, enables the sink and
the STM, turns on `sched_switch`, writes `--markers` lines to `trace_marker`,
waits `--settle` seconds, stops, and reads the sink character device. It
asserts:

- the read holds at least `--min-bytes` bytes;
- decoded CoreSight formatter frames carry the STM's own trace ID (read from
  its `traceid` attribute while enabled); without an exported ID any non-null
  trace ID is accepted and the log says so;
- the sink and the STM read `0` afterwards;
- no CoreSight kernel fault appears in the kernel log window of the capture.

When the device tree has a TMC control unit (CTCU) that is not registered,
`coresight_ctcu` is loaded for the run, as the ETR capture suites do, and
unloaded afterwards. ETR capture without it carries no trace.

Every changed control (`tracing_on`, `sched_switch`, STM `port_enable`, source
and sink enables, the ftrace link, the STP policy) is restored on exit.

## Standalone usage

    cd Runner/suites/Kernel/DEBUG/STM-Trace-Marker-ETR-Sinks
    ./run.sh [--markers N] [--settle S] [--min-bytes B] [--sink NAME]

The result is in `STM-Trace-Marker-ETR-Sinks.res`; evidence, including the raw
sink reads, trace-ID tables and kernel logs, is under `results/`. The LAVA YAML
passes the same parameters with the same defaults. Needs root and a debug build
(debug.config and qcom_debug.config).

## Verdicts

- PASS: every reachable sink, at least one ETR among them, read STM data.
- FAIL: a sink read is short or has no STM trace ID frames, an enable did not
  read back, a CoreSight fault was logged, or an option is invalid.
- SKIP: no STM class device, no STP policy support, no tracefs, no ftrace STM
  source, a trace component already active (existing tracing is not touched),
  or no ETR reachable from the STM (only the ETF is then checked and reported).

The 65536 byte default matches the earlier single-sink STM-Trace-Marker suite,
which passed on Eliza with the ETF. The minimum is lowered to half of the sink
capacity (ETR buffer_size, else TMC RAM mgmt/rsz) when that is smaller, so a
small ETF is not failed for a size it cannot hold; the capacity, effective
minimum and measured size are printed.
