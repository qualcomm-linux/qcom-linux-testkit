# Storage_File_Readback_Integrity_Validation

User scenario for the file paths that the storage load suites stress
(Performance/Tiotest, Performance/Sysbench_Performance fileio, Kernel/Stress
Stress-ng hdd/io and Stressapptest file mode): files written by an
application must read back unchanged from the storage device. UFS_Validation
and eMMC_Validation write zeros and read to /dev/null, so they never compare
data.

On the file system that holds the working directory (or `--mount DIR`), the
test:

1. logs the file system, the backing block device (`path_block_device`),
   the devices below it (`block_device_stack`: the disk of a partition and
   the slaves of a device-mapper or md volume such as a dm-verity root; a
   loop device is not resolved to the disk of its backing file), the kind
   of the physical disk (UFS, MMC, USB, NVMe) and sysfs path, and SKIPs on
   tmpfs, overlay or any directory without a block device;
2. writes 4 KiB, 1 MiB and 64 MiB files of a seeded pattern (every 4 KiB
   block distinct) and fsyncs each file and its directory;
3. drops the page cache with `echo 3 > /proc/sys/vm/drop_caches` (root),
   else drops the files' pages with `POSIX_FADV_DONTNEED`, and says so.
   When neither is possible (not root and no python3), every buffered check
   that matches is a SKIP, because the data may have come from memory;
4. reads each file back and compares its SHA-256 with the digest of the
   data written, and checks from the sectors-read counter of the partition
   (`/sys/class/block/<partition>/stat`) that the 1 MiB and larger reads
   were fetched from the device. With `queue/iostats` 0 the kernel does not
   maintain that counter, so this check is logged as not made;
5. reads each file with O_DIRECT and compares again (SKIP when the file
   system rejects O_DIRECT);
6. writes a file under a temporary name, renames it, appends 1 MiB + 512 B,
   drops the cache and checks size and both segments; truncates it 1000
   bytes into a block (1 MiB + 1000 B) and extends it again, and checks
   that the data before the cut is intact and everything past it reads as
   zeros. A size inside a block makes ext4 zero the rest of the last block
   (`ext4_block_zero_eof` from `ext4_truncate` and `ext4_truncate_up`), so
   data cut off by the truncate must not come back;
7. deletes the files and checks that the free space grows by the space they
   held (8 MiB allowance for other writers, up to 10 s);
8. FAILs on fault blocks in the file system or block code (whole kernel
   symbols, so a display or GPU fault that only contains "wb_" is not
   counted), and on I/O or file system errors naming the partition, its disk
   or a device below it, logged during the run. Storage host messages about
   other devices are printed as a warning.

The result is a SKIP, not a PASS, when no file could be read back from the
device: no cache drop and no O_DIRECT.

A mismatch prints the digests, sizes and, with python3, the first
mismatching offset and the number of bad 4 KiB blocks.

## Prerequisites

- A writable file system on a storage device at the working directory, or a
  directory given with `--mount`. Nothing is written outside the working
  directory unless `--mount` is given; the files there go into a private
  directory that is removed afterwards.
- `sha256sum` or `python3`. With python3 the bundled
  `Runner/utils/storage_integrity_client.py` writes the seeded pattern, reads
  with O_DIRECT and locates mismatches. Without python3 the data comes from
  `/dev/urandom` through `tee` and `sha256sum`, and O_DIRECT uses
  `dd iflag=direct`.
- Root to drop the whole page cache (otherwise per-file eviction).
- Free space: the largest file is reduced so that 64 MiB and a tenth of the
  free space stay free; below that the test SKIPs.

## Launch

```sh
cd Runner/suites/Kernel/Baseport/Storage/Storage_File_Readback_Integrity_Validation
./run.sh
./run.sh --mount /mnt/sdcard --device mmcblk1p1
```

## Parameters

| Option | YAML param | Default | Meaning |
|---|---|---|---|
| `--mount DIR` | `SFR_MOUNT` | working directory | directory on the file system to test |
| `--device NAME` | `SFR_DEVICE` | none | expected backing device (partition, disk or a device below a dm volume); FAIL when the directory is elsewhere |
| `--max-mib N` | `SFR_MAX_MIB` | 64 | largest file, 1 to 4096 MiB |
| `--seed N` | `SFR_SEED` | 1226 | pattern seed |
| `--timeout S` | `SFR_TIMEOUT` | 120 | bound for each write or read step |

The result is `Storage_File_Readback_Integrity_Validation.res` beside
`run.sh`; logs are under `results/Storage_File_Readback_Integrity_Validation/`
in the working directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
