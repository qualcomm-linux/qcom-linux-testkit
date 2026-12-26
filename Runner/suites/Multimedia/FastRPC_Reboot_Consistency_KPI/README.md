# FastRPC_Reboot_Consistency_KPI

Config 2/overlay build required. **Destructive: reboots the target.**

kpi level of the phased FastRPC reboot suite. It runs the arm, trigger and
verify phases of [FastRPC_Reboot_Consistency](../FastRPC_Reboot_Consistency/README.md)
(same checks: new boot_id, same domains, same all-passing matrix and subtest
counts, same DSP firmware identity, no FastRPC/DSP kernel fault) under its own
result name and state directory, with 5 cycles by default.

KPI: the uptime at the first successful fastrpc_test run of each boot is logged as
`[FASTRPC-KPI]` lines and a table (`results/FastRPC_Reboot_Consistency_KPI/kpi.tsv`), with min, median
and max after the last cycle. `MAX_FIRST_SUCCESS` (s, default 0 = report only)
FAILs a cycle that is later. The value includes login and test start, so it is
an upper bound of boot-to-FastRPC time.

## Standalone usage

    ./run.sh --phase arm
    ./run.sh --phase trigger     # reboots
    ./run.sh --phase verify      # after each boot, or --phase auto every time

Options and verdicts are those of FastRPC_Reboot_Consistency (`./run.sh --help`).
Needs root, fastrpc_test and the DSP skeleton libraries, otherwise SKIP.
LAVA: dispatch with fresh_boot, login boot action after the trigger step,
repeat the definition CYCLES + 1 times.
