# CPU identification consistency validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Checks that the kernel's two CPU identification interfaces agree, with image
tools only:

- `/proc/cpuinfo` lists exactly the CPUs of `/sys/devices/system/cpu/online`;
- the `CPU implementer`, `CPU variant`, `CPU part` and `CPU revision` of each
  entry are the Implementer (31:24), Variant (23:20), PartNum (15:4) and
  Revision (3:0) fields of that CPU's
  `/sys/devices/system/cpu/cpuN/regs/identification/midr_el1`;
- every entry reports the same Features line (arm64 hwcaps are system-wide).

```sh
cd Runner/suites/Kernel/Baseport/CPU_Identification_Consistency_Validation
./run.sh
cat CPU_Identification_Consistency_Validation.res
```

Every value is printed to the console; evidence is kept under
`results/CPU_Identification_Consistency_Validation/run-*`. It runs on every
arm64 image (Yocto, Debian, Ubuntu, CentOS) and SKIPs on other architectures.
The ID registers themselves, read by MRS, are checked by
`CPU_ID_Register_Views_Validation`.
