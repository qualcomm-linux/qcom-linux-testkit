# BTI_KPI

Measures the cost of BTI on the first online CPU of each cpufreq policy (each
cluster): a native loop of indirect calls (`BLR`) to a `BTI c` leaf, with
the loop and the leaf both in a guarded (`PROT_BTI`) mapping, and both in an
unguarded mapping of the same code. After `--warmup` unmeasured samples, `--samples` samples give
the median, minimum and maximum nanoseconds per call, and the overhead is
the difference of the medians, which is expected to be close to zero.

The table is printed and saved as `kpi.tsv`, with the kernel, machine,
image, python version and cpufreq governors in `provenance.tsv`. The optional
goal fails the test when the overhead exceeds it. Without the `bti` hwcap the
test is skipped.
The skip reason names the cause: a kernel command line override (such as
`arm64.nobti`), a disabled kernel option, which is a platform
configuration gap, or no system-wide support, with the CPU MIDRs (a
capability is system-wide only when every core type has it).

The loops are run by the bundled `Runner/utils/arm64_hardening_client.py`,
see [BTI_Concurrency_Validation](../../Concurrency/BTI_Concurrency_Validation/README.md#prerequisites)
for its prerequisites.

## Usage

```sh
./run.sh
./run.sh --samples 31 --max-guarded-call-ns 1
```

| Option | Default | Meaning |
|---|---|---|
| `--samples` | 15 | Measured samples per cluster |
| `--warmup` | 3 | Unmeasured warm-up samples |
| `--kpi-iterations` | 1000000 | Calls per sample |
| `--max-guarded-call-ns` | none | Goal for the guarded call overhead |

Evidence is under `./results/BTI_KPI/run-*`, and the result in `BTI_KPI.res`.
