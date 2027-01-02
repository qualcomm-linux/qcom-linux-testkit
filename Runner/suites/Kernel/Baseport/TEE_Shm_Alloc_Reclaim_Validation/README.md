# TEE_Shm_Alloc_Reclaim_Validation

Validate repeated allocation, mapping and release of TEE driver shared memory
through the generic TEE uAPI (`TEE_IOC_SHM_ALLOC`, `mmap` of the returned shm
fd, then `munmap` and `close`). The memory comes from the TEE driver's
shared-memory pool, so this needs no `TEE_GEN_CAP_REG_MEM` and no trusted
application, and runs on QTEE and OP-TEE alike.

On QTEE (`qcomtee`) every allocation creates a TZ SHM bridge for the buffer
(`qcom_tzmem_shm_bridge_create()` from the pool `alloc` in
`drivers/tee/qcomtee/shm.c`) and the release deletes it. The delete result is
not checked by the driver, so a bridge that is not deleted only shows later,
when bridge creation fails. OP-TEE allocates from its dynamic or reserved
pool.

For every public `/dev/teeN` (or the `--device` you select), the bundled
`Runner/utils/tee_shm_client.py alloc` checks, for each `--pages` size and
`--rounds` times:

- the allocation returns a shm fd, an id and at least the requested size;
- a new buffer reads back as zeros through its mapping (every pool zeroes
  memory before handing it out);
- a pattern written through one mapping reads back through a second mapping
  of the same fd;
- after `munmap` and `close` no fd is left, and some round gets the shm id of
  the round before it: the TEE core frees an id only when the last reference
  drops and the pool has freed the buffer, so a leaked buffer gets a new id
  every round.

Then, per size, a buffer whose fd is closed while it is still mapped must stay
readable, and a new allocation must not get its id until it is unmapped.
Finally `--churn` one-page allocate and release cycles run with one buffer live
at a time: every allocation must succeed, so a per-buffer leak of a bridge or
pool buffer runs out. The kernel log window of the run must not contain
`SHM Bridge failed`, `qcom_tzmem`, `qcomtee` or unregister errors, or TEE,
`qcom_scm` or FF-A fault blocks.

The console shows the TEE inventory, the boot log SHM bridge state, the client
command, the shm ids, per-round timing medians and maxima, and on failure the
failing round, size and errno with the kernel log lines, `MemAvailable` and
`/proc/buddyinfo`.

## Applicability

| Image | TEE | Result |
| --- | --- | --- |
| Yocto base and overlay (`qcom-multimedia-image`, `qcom-multimedia-proprietary-image`) | QTEE, `CONFIG_QCOMTEE=m` (`arch/arm64/configs/defconfig`) | runs |
| Yocto open-fw machines (`iq-9075-evk-open-fw`, `nord-rrd-open-fw`, `rb3gen2-core-kit-open-fw`, `shikra-evk-open-fw`: `MACHINE_FEATURES += "optee"`) | OP-TEE | runs |
| Debian, Ubuntu, CentOS on qcom-next | QTEE | runs, `python3` is installed through the package provider when missing |
| A board whose firmware exposes no TEE | none | SKIP |

`qcom_scm` registers the `qcomtee` platform device only when QTEE answers its
smcinvoke probe (`qcom_scm_qtee_init()` in
`drivers/firmware/qcom/qcom_scm.c`). Without it and without an OP-TEE
`firmware/optee` DT node there is no `/dev/teeN`, and the suite SKIPs naming
both and the kernel config.

## Standalone usage

Run as root on the target, from a copy of `Runner/`:

```sh
cd Runner/suites/Kernel/Baseport/TEE_Shm_Alloc_Reclaim_Validation
./run.sh
./run.sh --device /dev/tee0 --rounds 50 --pages "1 64" --churn 5000
```

| Option | Default | Purpose |
| --- | --- | --- |
| `--device` | `unset` | TEE device to test, otherwise every public `/dev/teeN` |
| `--rounds` | `20` | Allocation rounds per buffer size, at least 2 |
| `--pages` | `1 16 256` | Unique positive decimal buffer sizes in pages |
| `--churn` | `2000` | Extra one-page allocate and release cycles, `0` disables them |
| `--timeout` | `300` | Maximum client runtime per device in seconds |

The pool allocates physically contiguous pages (`alloc_pages_exact()`), so
keep sizes within the kernel's largest page order (1024 pages with 4 KiB
pages). PASS: every device passed every check. FAIL: a check failed, the
client failed or timed out, or the kernel logged TEE errors. SKIP: no TEE
device, no `python3` or no kernel log access. Logs are retained under
`results/TEE_Shm_Alloc_Reclaim_Validation/run-*` and the result is
`TEE_Shm_Alloc_Reclaim_Validation.res` in the working directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
