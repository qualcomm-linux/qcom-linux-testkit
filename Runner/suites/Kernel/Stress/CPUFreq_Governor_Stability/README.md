# CPUFreq_Governor_Stability

Stability suite. Each policy runs `ITERATIONS` (default 20) cycles of: select
every non-userspace governor, pin min=max to one table frequency, require
`scaling_cur_freq` within 5% (up to 5 s), restore the limits. Per iteration
the log shows governor, pin, observed kHz and open fd count. The run fails on
the first failing iteration, fd growth above 4, MemAvailable loss above
`CPUFREQ_STRESS_MEM_KB` (default 20480 kB), membership change, or new cpufreq
kernel log errors versus a baseline. Governor and limits are restored on exit.

Usage: `./run.sh [--iterations N]` (YAML param `ITERATIONS`).

SKIP: no policy and no DVFS in the devicetree, or nothing to cycle. Build: base.
