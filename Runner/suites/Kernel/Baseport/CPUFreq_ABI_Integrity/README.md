# CPUFreq_ABI_Integrity

Functional suite. For each `/sys/devices/system/cpu/cpufreq/policy*` it checks:
related/affected CPU membership and the `cpuN/cpufreq` links, positive
`cpuinfo_*`/`scaling_*` limits in order, `scaling_cur_freq` within the cpuinfo
range, the governor listed in `scaling_available_governors`, a sorted unique
in-range frequency table and, unless `--no-negative`, rejection of an invalid
governor name and a non numeric limit, and sane clamping of out-of-range
limits. Original governor and limits are restored on exit.

Usage: `./run.sh [--no-negative]` (YAML param `NEGATIVE`, default 1).

SKIP: no policy and no devicetree DVFS declaration, or a policy without a
readable `scaling_governor`. FAIL: any violated expectation, or a DVFS CPU
without a policy. Build: base.
