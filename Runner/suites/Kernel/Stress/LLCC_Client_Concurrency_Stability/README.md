# LLCC_Client_Concurrency_Stability

Stability validation: the CPU memory client (memtester, python3 fallback) and the Weston display
client run together for ITERATIONS runs of DURATION seconds after an idle baseline of the same
length. The observable is the interconnect, as in LLCC_Client_Concurrency_Validation: requests on
the LLCC nodes (`qns_llcc`, `llcc_mc`) of `/sys/kernel/debug/interconnect/interconnect_summary`,
sampled about every 500 ms, since upstream `llcc-qcom` exposes no slice counter file.

Every iteration must:

- raise a CPU-side LLCC vote (CPU OPP vote or CPU bandwidth monitor) above the idle p90;
- hold a non-zero display-side vote (MDSS, DPU or GPU) on the LLCC nodes;
- show no LLCC node below its requests in two consecutive snapshots.

MemAvailable must not fall by more than MEM_DRIFT_MB after iteration 1, no client may be left
running, the test shell's open descriptors must not grow, the process count must stay within 5 of
iteration 1, and the kernel log must show no LLCC, display or memory fault. The first failing
iteration is reported.

Images: Yocto qcom-multimedia-image (base) and the overlay image, on SoCs with an LLCC node; see
the LLCC_Client_Concurrency_Validation README for the packaging.

## Standalone usage

    ./run.sh [--iterations 5] [--duration 10] [--mem-mb auto] [--interface auto] [--mem-drift-mb auto] [--required 0]

## SKIP and FAIL conditions

Same as LLCC_Client_Concurrency_Validation. `--required 1` makes the interconnect summary and
display SKIPs FAIL.

## Baselines and limits

The idle phase is the baseline of the CPU rise. The memory baseline is taken after iteration 1.
`--mem-drift-mb auto` is half the CPU client size (min 32 MB), so a leaked client buffer is
caught. Clients are waited for (bounded) before the leftover check.
