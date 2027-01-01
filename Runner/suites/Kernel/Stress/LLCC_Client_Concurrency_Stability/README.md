# LLCC_Client_Concurrency_Stability

Stability validation: the CPU memory client (memtester, python3 fallback) and the Weston display
client run together for ITERATIONS runs of DURATION seconds. The slice counters that grew in the
first run must grow in every run, MemAvailable must not fall by more than MEM_DRIFT_MB, no client
may be left running and the kernel log must show no LLCC, display or memory fault. The first failing
iteration is reported. Build: Yocto base image; the slice interface is downstream or posted only.

## Standalone usage

    ./run.sh [--iterations 5] [--duration 10] [--mem-mb auto] [--interface auto] [--mem-drift-mb auto] [--required 0]

## SKIP conditions

Same as LLCC_Client_Concurrency_Validation: no LLCC node, no slice counter file (the missing node is
named), no connected display, no Weston or client, no memory client. `--required 1` makes the interface
and display SKIPs FAIL.

## Baselines and limits

An idle phase runs first and a counter counts only when it grows more than twice its idle growth.
The memory baseline is taken after iteration 1. `--mem-drift-mb auto` is half the CPU client size
(min 32 MB), so a leaked client buffer is caught. Open descriptors of the test shell must not grow
and the process count must stay within 5 of iteration 1. Clients are waited for (bounded) before
the leftover check.
