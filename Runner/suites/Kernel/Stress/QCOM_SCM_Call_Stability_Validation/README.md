# QCOM_SCM_Call_Stability_Validation

Issues SCM calls into TrustZone through `qcom_scm` repeatedly for a bounded
run, and checks the call trace of every iteration.

```sh
cd Runner/suites/Kernel/Stress/QCOM_SCM_Call_Stability_Validation
./run.sh
./run.sh --duration 0 --iterations 500
```

Each iteration writes the current `qcom_scm` `download_mode` back unchanged
once from every online CPU, pinned with `taskset` when the image has it. Each
write makes the calls of `qcom_scm_set_download_mode()`: an IO read and write
of the TCSR download mode register, or the boot service availability query.
Where `qcom_qseecom_uefisecapp` serves efivarfs, the iteration also reads one
EFI variable, which makes QSEECOM calls. The download mode is never altered.

An iteration passes when all of the following hold in its private trace
instance:

- Every operation succeeded.
- Each expected SCM call completed at least once per CPU, with kernel and
  firmware result 0, and was issued on every CPU.
- The EFI variable read made QSEECOM calls with result 0.
- No call is left pending and no waitqueue sleep is left unresumed.
- The trace dropped no events.

`download_mode` must be unchanged and `qcom,scm` still bound to `qcom_scm`.
The run stops at the first failing iteration and keeps its trace. File
handles, tasks, slab and kernel stack plus page table memory must not grow
beyond the limits, and the
kernel must log no SCM error, and no fault or hung task whose stack is in the
SCM call path (faults elsewhere are logged as a warning).

| Option | Default | Meaning |
| --- | --- | --- |
| `--iterations` | 0 | Iterations, 0 for no limit |
| `--duration` | 180 | Seconds, 0 for no limit |
| `--health-every` | 10 | Resource counter interval in iterations |
| `--max-file-growth` | 256 | Allowed growth of allocated file handles |
| `--max-slab-growth-kb` | 16384 | Allowed growth of slab memory |
| `--max-task-growth` | 32 | Allowed growth of the task count |
| `--max-kernel-mem-growth-kb` | 65536 | Allowed growth of kernel stack and page table memory |

Needs root, tracefs and the `qcom_scm` tracepoints; without them the test
reports SKIP. Evidence is under `./results/QCOM_SCM_Call_Stability_Validation/run-*`
(`iterations.tsv`, `resources.log`, the first and any failing iteration's
calls), and the result in `QCOM_SCM_Call_Stability_Validation.res`.
