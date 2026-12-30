# TEE_Memory_Reclaim_Validation

Validate repeated TEE user-memory registration, release and re-registration
through the generic TEE uAPI (`TEE_IOC_SHM_REGISTER`, then closing the
returned shm fd). Each buffer size is registered `--rounds` times. With the
bundled client, some round must get the shm id of the round before it, and at
most a quarter of the rounds may get an id above every earlier one: the TEE
core removes an id only when the last reference drops, right before it
unregisters and unpins the pages, so a leaked registration keeps its id.
Unregister and FF-A reclaim failures are detected from the kernel log only.
The buffer content must survive each cycle, and the kernel log window
of the run must not contain OP-TEE/FF-A reclaim errors (`mem_reclaim:`,
unregister failures) or TEE fault blocks.

Registration engine:

- an external `tee-shm-reclaim` compatible with the public OpenBootStack
  helper, when `--binary` is supplied, it is installed in PATH, or a copy is
  in the directory given with `--binary-dir` (a standalone run option; the
  YAML does not pass it, so LAVA runs use an installed helper or the bundled
  client).
  That helper only operates on `/dev/tee0`. An explicit `--binary` must be a readable,
  nonempty regular file, its owner execute bit is added if needed, and an
  invalid override fails;
- otherwise the bundled `Runner/utils/tee_shm_client.py`, which needs only
  `python3`. It selects the first public `/dev/teeN` whose `TEE_IOC_VERSION`
  advertises `TEE_GEN_CAP_REG_MEM`, or the `--device` you select.

Applicability: a TEE without `TEE_GEN_CAP_REG_MEM` skips with the queried
implementation and capabilities. Only OP-TEE advertises it. meta-qcom ships
OP-TEE on the open-fw machines only (`MACHINE_FEATURES += "optee"` in
`iq-9075-evk-open-fw`, `nord-rrd-open-fw`, `rb3gen2-core-kit-open-fw` and
`shikra-evk-open-fw`, which pull `packagegroup-optee`). The Qualcomm TEE
driver (QTEE, `qcomtee`) sets `gen_caps = TEE_GEN_CAP_OBJREF` only
(`drivers/tee/qcomtee/call.c`) and shares driver-allocated memory, whose
allocation and release lifecycle (TZ SHM bridge per buffer) is validated by
TEE_Shm_Alloc_Reclaim_Validation. An explicitly selected `--device` without
the capability fails.

The test uses image-provided tools only and never installs, builds or
downloads anything. Logs are retained under
`results/TEE_Memory_Reclaim_Validation/run-*` and the result is
`TEE_Memory_Reclaim_Validation.res` in the working directory.

| Option | Default | Purpose |
| --- | --- | --- |
| `--binary` | `unset` | External tee-shm-reclaim executable (tests `/dev/tee0`), otherwise PATH, then `--binary-dir`, then the bundled client |
| `--binary-dir` | `unset` | Directory holding a staged `tee-shm-reclaim`, used when none is installed |
| `--device` | `unset` | TEE device for the bundled client, otherwise the first advertising `TEE_GEN_CAP_REG_MEM` |
| `--rounds` | `20` | Registration rounds per buffer, at least 2 |
| `--pages` | `1 64 1024` | Unique positive decimal buffer sizes in pages |
| `--min-ranges` | `300` | Minimum physical ranges for the final size, 0 disables |
| `--transport` | `any` | any, ffa or optee-smc, verified against the tested TEE device |
| `--timeout` | `120` | Maximum helper runtime in seconds |

The bundled client faults the pages of each buffer even first, then odd, so
neighbouring pages are not physically contiguous. By default the final size
(1024 pages) must span at least 300 physical ranges, read from
`/proc/self/pagemap` (root): about 4.9 KiB of FF-A descriptor, more than one
4 KiB buffer, so over FF-A both `FFA_MEM_SHARE` and the retrieve response are
fragmented. A buffer that spans fewer ranges fails. Without pagemap access the
test skips; `--min-ranges 0` drops the requirement.

`--transport ffa` or `--transport optee-smc` requires the tested device to
report OP-TEE and the OP-TEE driver to be bound on the `arm_ffa` bus
(`optee_ffa_abi.c`) or on the platform bus (`optee_smc_abi.c`, compatible
`linaro,optee-tz`). OP-TEE bound over the other transport fails; a device that
is not OP-TEE (QTEE) skips. Size memory and
timeout options for the target before increasing them.

```sh
./run.sh
./run.sh --device /dev/tee0 --rounds 50 --pages "1 256 4096"
```

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
