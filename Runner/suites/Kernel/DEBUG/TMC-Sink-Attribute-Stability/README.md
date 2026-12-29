# TMC-Sink-Attribute-Stability

Debug build validation. Repeats, for every CoreSight TMC, a sink enable/disable
cycle, mgmt register reads, a `stop_on_flush` toggle and (ETR) switching of
`buf_mode_preferred` through the offered modes except `resrv`.

Every iteration checks the readbacks and the first failing iteration is reported.
The run checks that open fds and process count do not grow, SUnreclaim median (last vs first min(10, N/2) disjoint samples; final minus baseline when fewer than 4 samples) does not grow beyond the limit, MemAvailable is logged and warned about only (system-wide value), no CoreSight fault was
logged and all TMCs are still registered. A per-iteration table is printed
(truncated in the log, full in `results/TMC-Sink-Attribute-Stability/run-*/samples.tsv`).

Usage: `./run.sh [--iterations N] [--duration S] [--max-mem-drop-kb KB] [--max-slab-growth-kb KB]`
(YAML params ITERATIONS, DURATION, MAX_MEM_DROP_KB (warning only), MAX_SLAB_GROWTH_KB). Limits
are parameters, the CI defaults are generous guard rails, not measured goals.

SKIP: no CoreSight bus, no TMC, not root, no numeric meminfo.
All changed attributes are restored on exit and on HUP/INT/TERM.
