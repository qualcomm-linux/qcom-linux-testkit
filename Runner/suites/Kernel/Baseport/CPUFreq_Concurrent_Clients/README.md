# CPUFreq_Concurrent_Clients

Concurrency suite. For every policy with at least two non-userspace governors, five clients
overlap for `DURATION` seconds (default 10): two governor writers, one
`scaling_max_freq` writer cycling the table, two readers range checking
`scaling_cur_freq`, `scaling_max_freq` and `scaling_governor`; `LOADERS`
busy loops (default min(nproc,4)) run alongside. Every PID is waited for.
FAIL when any write is rejected, any read is malformed or out of range, or a
policy ends with an invalid governor. Original governor and limits are restored.

Usage: `./run.sh [--duration S] [--loaders N]`.
SKIP: no policy with two switchable governors and no DT DVFS declaration.
Kernel log lines are printed as a warning only (no baseline). Build: base.
Test-only override: `CPUFREQ_CONC_ROLES` (default `gov gov lim rd rd`) selects the clients per policy.
