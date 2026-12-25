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

Default changes: the clients now start with each policy's user
`scaling_max_freq` at `cpuinfo_max_freq`, so the `scaling_max_freq` writer
cycles the table up to the top even where a lower user limit was set; that
limit is restored afterwards. A saved maximum that a firmware cap held
(`cpufreq_policy_saved_max_check`) is restored as `cpuinfo_max_freq`, and a
policy with an active cpufreq cooling device gets no `scaling_max_freq`
writer and only its governor restored.
