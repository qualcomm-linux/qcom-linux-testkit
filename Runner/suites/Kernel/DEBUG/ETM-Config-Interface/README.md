# ETM-Config-Interface

Debug build validation of the etm4x sysfs configuration ABI
(`drivers/hwtracing/coresight/coresight-etm4x-sysfs.c`, qcom-next) for every
CPU trace source `etm<cpu>`/`ete<cpu>`.

Checks per source: `addr_idx` accepts `2*nr_addr_cmp-1` and rejects
`2*nr_addr_cmp`; non-hexadecimal input to `addr_idx`, `mode`, `cyc_threshold`,
`s_exlevel_vinst`, `event` and `reset` is rejected without changing the value;
exception-level writes are masked to the 4-bit field; `reset 1` returns
`addr_idx`, exception levels and `event` to 0. Saved attributes are restored.
A clean kernel log is required.

Usage: `./run.sh [--source etmN] [--root DIR]`

SKIP: no CoreSight bus described by the DT, or no CPU trace source on a
schedulable CPU. Missing attributes or accepted invalid input FAIL.
Not covered here: concurrency, stability and KPI levels (see PR body).
