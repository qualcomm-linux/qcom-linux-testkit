<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# DMABUF_Validation

Presence and configuration check for DMA-BUF and DMA-BUF heaps. It checks that
the kernel is built with the mandatory DMA-BUF symbols and that at least one
DMA heap character device exists under `/dev/dma_heap`.

## Coverage

This is a presence check. It does not allocate, map or share a buffer. For
functional heap coverage run the `DMABUF_Heap_Kselftest` suite, which runs the
upstream `dmabuf-heap` kselftest, or `DMA_BUF_Heap_Validation`, which performs an
allocation and mapping transaction.

## Prerequisites

- A readable kernel configuration (`/proc/config.gz`, `/boot/config-<release>` or
  the kernel build tree). Without one the configuration check is logged as a
  warning and does not decide the verdict.
- Base utilities: `grep`, `awk`, `basename`. The test never installs packages and
  skips when a utility is missing.
- Root is only needed for the optional debugfs statistics.

The test only reads files. The one exception is a best-effort
`mount -t debugfs debugfs /sys/kernel/debug` when debugfs is not mounted, and the
test unmounts it again at the end only if it mounted it.

## Checks

| Check | Kind | Effect |
|---|---|---|
| `CONFIG_DMA_SHARED_BUFFER`, `CONFIG_DMABUF_HEAPS`, `CONFIG_DMABUF_HEAPS_SYSTEM` set to `y` or `m` | Mandatory | FAIL for each one missing |
| `CONFIG_DMA_HEAP`, `CONFIG_DMA_CMA`, `CONFIG_DRM_VGEM`, `CONFIG_TEE_DMABUF_HEAPS`, `CONFIG_HAS_DMA` | Optional, recommended | `WARN` log only, never changes the verdict |
| At least one character device in `/dev/dma_heap` | Mandatory | FAIL when none exists |
| Enabled `reserved-memory` regions in the device tree | Informational | Names and compatible strings are logged, nothing is verified |
| `/sys/kernel/debug/dma_buf/bufinfo` buffer count and total size | Informational | Logged when debugfs is mounted (or could be mounted), otherwise a `WARN` states that this part is skipped |

Generic device-tree DMA controller nodes are not DMA-BUF evidence, so no
device-tree node is required. The functional requirement is the heap device.
Optional configuration symbols differ between kernel trees, for example
`CONFIG_DMA_HEAP` does not exist on every kernel, so they are only reported.

Example of the console output for a missing optional symbol:

```text
[INFO] ... - Checking optional DMA-BUF configurations (warning only)
[WARN] ... - Optional kernel config CONFIG_DRM_VGEM is missing or not enabled
[INFO] ... - Optional DMA-BUF config check completed
```

## Usage

The suite has no command-line options and no environment overrides.

```sh
cd Runner
./run-test.sh DMABUF_Validation
```

It can also be run directly:

```sh
cd Runner/suites/Kernel/Baseport/DMABUF_Validation
./run.sh
```

## Results and logs

All files are written to the directory the test is started from.

| File | Content |
|---|---|
| `DMABUF_Validation.res` | Final verdict: `PASS`, `FAIL` or `SKIP` |

`run.sh` always exits zero. Read the verdict from the `.res` file. If `init_env`
cannot be found, `run.sh` still writes `DMABUF_Validation FAIL` to the `.res` file.
Result files are runtime output and must not be committed.

## PASS, FAIL and SKIP

| Verdict | Condition |
|---|---|
| PASS | All mandatory configuration symbols are enabled (or no kernel config is readable) and at least one DMA heap device exists. |
| FAIL | A mandatory configuration symbol is missing or disabled. |
| FAIL | `/dev/dma_heap` has no character device. |
| SKIP | A required base utility is missing. |

## LAVA publication

The LAVA definition publishes the result with
`send-to-lava.sh DMABUF_Validation.res --strict --expected-testcase-id DMABUF_Validation`.
