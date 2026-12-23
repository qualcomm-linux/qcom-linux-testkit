# SoCinfo_Concurrent_Read_Validation

Concurrency test for the Qualcomm socinfo interface (`drivers/soc/qcom/socinfo.c`).
The functional checks are in [SoCinfo_ABI_Validation](../../Baseport/SoCinfo_ABI_Validation)
and [SoCinfo_Serial_ChipID_Validation](../../Baseport/SoCinfo_Serial_ChipID_Validation).

## What is checked

- `qcom-socinfo` is bound (the module is loaded when needed) and the
  Snapdragon soc device exists.
- Every readable file of the soc device (`family`, `machine`, `soc_id`,
  `revision`, `serial_number`, `uevent`) and of debugfs `qcom_socinfo`,
  including the image version directories, is read twice sequentially. Both
  reference snapshots must be readable and equal.
- `--readers` readers (default two per online CPU, at least 4) wait on one
  start barrier and are released together. Each reads every attribute
  `--loops` times, each read with its own open, while one busy loop runs on
  every online CPU (`--cpu-load 1`).
- Every snapshot of every reader must be complete and equal to the reference.
  The image version entries come from `SMEM_IMAGE_VERSION_TABLE`, which the
  remote images write themselves, so a change there is logged but not judged.
- The reader start and end times must overlap.
- After the run the driver is still bound and the values are unchanged.
- No new socinfo or smem error and no kernel fault (oops, BUG, WARNING)
  whose header or stack names socinfo, smem or the soc device code is logged
  during the run. Faults from unrelated subsystems are not judged.

## Results

- PASS: all readers saw the reference values while running together.
- FAIL: a missing, unreadable or changed value, readers that did not overlap,
  an unbound driver or new kernel errors.
- SKIP: no enabled `qcom,smem` node (not a Qualcomm SMEM platform) or missing
  image tools. Without debugfs only the soc device is read.

Evidence is written to `./results/SoCinfo_Concurrent_Read_Validation/run-*`.

## Usage

```sh
./run.sh
./run.sh --readers 16 --loops 50 --cpu-load 0
```

Yocto, Debian, Ubuntu and CentOS use image-provided tools. Run as root so
debugfs is readable.
