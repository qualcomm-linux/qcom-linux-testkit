Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# STM Trace Marker ETR Sinks

Debug build validation. Routes ftrace into the CoreSight STM through the
`ftrace` STM source and checks every TMC sink the STM reaches: the ETF and each
ETR (an ETR sits behind the ETF, or directly behind the funnel, depending on the board).

For each sink, with all CoreSight sources and sinks idle, the test links
`/sys/class/stm_source/ftrace/stm_source_link` to the STM, enables the sink and
the STM, writes `--markers` lines to `trace_marker`, waits `--settle`
seconds, stops, and reads the sink character device. The STM ftrace export
also carries every enabled event, and a busy event such as `sched_switch`
fills the circular sink within seconds and overwrites the markers. The debug
build enables many events at boot (`trace_event=` on the kernel command
line), so the events listed in `set_event` are saved, cleared for the capture
and written back afterwards; a restore that does not read back is a FAIL.
It asserts:

- the read holds at least `--min-bytes` bytes (default 16 bytes per marker,
  the marker text alone);
- decoded CoreSight formatter frames carry the STM's own trace ID (read from
  its `traceid` attribute while enabled); without an exported ID the trace ID
  holding the most markers is judged and the log says so;
- the markers themselves are in that trace ID's STP stream. The STM class
  sends the ftrace record in 4 or 8 byte data packets, nibble by nibble, so
  the stream is searched nibble-wise for the 4-byte words `STM_` and
  `_W<ww>` of the `STM_TEST_W<ww>_<n>` lines, in both nibble and byte orders.
  The marker count is lowered to one per 80 bytes of a small sink (an 8 KiB
  ETF takes 102; a marker uses 48 to 57 bytes of trace) so the sink does
  not wrap. When the read is below the sink capacity (no wrap) every written
  line must be found, otherwise at least one; the counts and the matching
  encoding are printed. A shortfall also prints the missing marker numbers
  of each writer and the stream gaps with a hex excerpt: a number missing
  without a gap never reached the sink, a gap holds bytes that do not decode
  as a marker;
- the sink and the STM read `0` afterwards;
- no CoreSight kernel fault appears in the kernel log window of the capture.

When the device tree has a TMC control unit (CTCU) that is not registered,
`coresight_ctcu` is loaded for the run, as the ETR capture suites do, and
unloaded afterwards. ETR capture without it carries no trace.

Every changed control (`tracing_on`, the enabled trace events, STM
`port_enable`, source and sink enables, the ftrace link, the STP policy) is
restored on exit.

## Standalone usage

    cd Runner/suites/Kernel/DEBUG/STM-Trace-Marker-ETR-Sinks
    ./run.sh [--markers N] [--settle S] [--min-bytes B] [--sink NAME]

The result is in `STM-Trace-Marker-ETR-Sinks.res`; evidence, including the raw
sink reads, trace-ID tables and kernel logs, is under `results/`. The LAVA YAML
passes the same parameters with the same defaults. Needs root and a debug build
(debug.config and qcom_debug.config).

## Verdicts

- PASS: every reachable sink, at least one ETR among them, carried the
  markers.
- FAIL: a sink read is short, has no STM trace ID frames or misses markers,
  an enable did not read back, a CoreSight fault was logged, the device tree
  has CoreSight or an STM that the kernel did not register, or an option is
  invalid.
- SKIP: no CoreSight or no STM in the live device tree, no STP policy
  support, no tracefs, no ftrace STM source, a trace component already active
  or ftrace used by another owner (a tracer other than nop, a trace
  instance with its own tracer or events, or an event in trigger soft
  mode, whose export would overwrite the markers; existing tracing is not
  touched), or no ETR reachable from the STM
  (only the ETF is then checked and reported).

The byte minimum is lowered to half of the sink capacity (ETR buffer_size,
else TMC RAM mgmt/rsz) when that is smaller; the capacity, effective minimum
and measured size are printed.
