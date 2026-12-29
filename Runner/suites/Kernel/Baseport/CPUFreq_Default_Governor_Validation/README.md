# CPUFreq_Default_Governor_Validation

Functional suite (base build). After uptime reaches `SETTLE` seconds it reads
`scaling_governor` and `scaling_available_governors` of every
`/sys/devices/system/cpu/cpufreq/policy*` and requires that:

- the governor equals `EXPECTED`, by default the one selected by
  `CONFIG_CPU_FREQ_DEFAULT_GOV_*` in `/proc/config.gz` (schedutil on QLI);
- `EXPECTED` is listed in `scaling_available_governors` and built in
  (`CONFIG_CPU_FREQ_GOV_<NAME>=y`);
- every CPU in `related_cpus` reports the same governor.

When the governor differs from the kernel default the log names the userspace
services (power-profiles-daemon, tuned, cpupower ...) that are running, and
prints boot log governor lines.

## Standalone usage

    ./run.sh [--expected GOVERNOR] [--settle SECONDS]

YAML params `EXPECTED` (default empty) and `SETTLE` (default 120) map to the
options. Result: `CPUFreq_Default_Governor_Validation.res`, evidence in `results/`.

SKIP: no cpufreq policy, or no `--expected` and no readable kernel config.
FAIL: policy on another governor, expected governor unavailable or not built
in, group disagreement, unreadable governor files.

Note: a downstream test may expect the `walt` governor. It does not exist in
upstream kernels; pass `--expected walt` only on a kernel that carries it.
