# ETM-Mode-Readback

Debug build validation of the etm4x `mode` attribute
(`mode_store` in `drivers/hwtracing/coresight/coresight-etm4x-sysfs.c`,
qcom-next) for every CPU trace source `etm<cpu>`/`ete<cpu>`.

The driver stores `val & ETMv4_MODE_ALL` (bits 0-27, 30, 31) in `mode`; the
IDR capabilities (`mgmt/trcidr*`, printed in the log) gate only the
TRCCONFIGR bits derived from it. So the expected readback is the written value
masked with `0xCFFFFFFF`. Cases per source: `0xFFFFFFF`, `0xBFFFFFFF` (`0xFFFFFFFF` with `--exclude-both 1`, which makes `etm4_config_trace_mode` raise `WARN_ON_ONCE` and is off by default), 0,
bits 28-29, each of branch broadcast, cycle-accurate, context ID, VMID,
timestamp, return stack, exclude-kernel and exclude-user alone, and `reset 1`
leaving only the start/stop bit (when `nr_addr_cmp` > 0). `mode`, `event`, `cyc_threshold` and `addr_idx` are saved first and restored afterwards (a value that is unchanged is not rewritten, because `cyc_threshold_store` rejects 0) (reset 1 also clears comparator values, which are not restored); a rejected restore is a FAIL.
A clean CoreSight kernel log is required.

Usage: `./run.sh [--source etmN] [--root DIR] [--exclude-both 0|1]`

Standalone usage: copy the suite and `Runner/utils` to the target and run
`./run.sh` as root; YAML `SOURCE` maps to `--source`.

SKIP: no CoreSight bus described by the DT, no CPU trace source, or a source
already enabled by another user. Missing attributes or a readback mismatch FAIL.
Concurrency, stability and KPI levels are not part of this suite.
