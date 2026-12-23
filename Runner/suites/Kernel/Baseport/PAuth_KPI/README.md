# PAuth_KPI

Measures the cost of pointer authentication on the first online CPU of each
cpufreq policy (each cluster), in native code:

| Metric | Loop body |
|---|---|
| `pacia_autia_pair` | dependent `PACIA` and `AUTIA` of one register |
| `nop_pair` | two `NOP`s, the loop baseline |
| `pacret_call` | `BL` to a leaf with `PACIASP`/`AUTIASP`, as built with `-mbranch-protection=pac-ret` |
| `plain_call` | `BL` to a leaf with two `NOP`s |

After `--warmup` unmeasured samples, `--samples` samples give the median,
minimum and maximum nanoseconds per pair or call. The overheads are
`pacia_autia_pair - nop_pair` and `pacret_call - plain_call` of the medians.
The table is printed and saved as `kpi.tsv`, with the kernel, machine,
image, python version, pointer authentication level (the highest of
`ID_AA64ISAR1_EL1` APA/API and `ID_AA64ISAR2_EL1` APA3, with the field it came
from) and cpufreq governors in
`provenance.tsv`. The optional goals fail the test when an overhead exceeds
them. Without the `paca` hwcap the test is skipped.
The skip reason names the cause: a kernel command line override (such as
`arm64.nopauth`), a disabled kernel option, which is a platform
configuration gap, or no system-wide support, with the CPU MIDRs (a
capability is system-wide only when every core type has it).

The loops are run by the bundled `Runner/utils/arm64_hardening_client.py`,
see [PAuth_Concurrency_Validation](../../Concurrency/PAuth_Concurrency_Validation/README.md#prerequisites)
for its prerequisites.

## Usage

```sh
./run.sh
./run.sh --samples 31 --max-sign-auth-ns 5 --max-pacret-call-ns 5
```

| Option | Default | Meaning |
|---|---|---|
| `--samples` | 15 | Measured samples per metric and cluster |
| `--warmup` | 3 | Unmeasured warm-up samples |
| `--kpi-iterations` | 1000000 | Pairs or calls per sample |
| `--max-sign-auth-ns` | none | Goal for the PACIA+AUTIA overhead |
| `--max-pacret-call-ns` | none | Goal for the pac-ret call overhead |

Evidence is under `./results/PAuth_KPI/run-*`, and the result in
`PAuth_KPI.res`.
