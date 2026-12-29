# ETM-Mode-Trace-Capture

Debug build validation of trace capture under etm4x mode features. One CPU
source with a reachable character-device sink is used (`coresight_capture`).
After an unrestricted baseline capture, each of branch broadcast,
cycle-accurate, context ID, VMID, timestamp and return stack is OR-ed into the
saved mode and captured with a pinned CPU workload: the formatter stream must
contain data for the source trace ID. With `--exclude-both 1` (YAML `EXCLUDE_BOTH`, default 0), exclude-kernel and exclude-user
both set (`etm4_config_trace_mode` excludes every exception level) the stream
must be smaller than the baseline, compared as the median of three captures each (empty or sync-only); raw sizes are printed. `mode` is restored.

The exclude-both case is off by default: `etm4_config_trace_mode`
(`coresight-etm4x-core.c`) calls `WARN_ON_ONCE` when both exclusion bits are
set ("excluding kernel AND user space doesn't make sense"), which the
CoreSight kernel-fault gate reports as a FAIL on every board (seen on lemans-evk
and glymur-crd). It is a tentative kernel issue: a sysfs write can raise a WARN.

Usage: `./run.sh [--source etmN] [--root DIR] [--dev-root DIR] [--exclude-both 0|1]`

Standalone usage: copy the suite and `Runner/utils` to the target and run
`./run.sh` as root; YAML `SOURCE` maps to `--source`.

SKIP: no CoreSight bus, no CPU trace source, a trace component already active,
or no source routed to a sink. An empty capture with a mode on, a rejected
mode write or a CoreSight kernel fault FAIL.
Concurrency, stability and KPI levels are covered by other suites (see PR body).
