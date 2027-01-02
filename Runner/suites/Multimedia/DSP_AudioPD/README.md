# DSP_AudioPD

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

The suite validates registered ADSP readiness, its character-device FastRPC
endpoint and an enabled allocator owned by that ADSP. It supports endpoint DT
ancestry and registered ADSP DT descendants. An allocator is a node whose
compatible list holds `qcom,fastrpc` or a SoC-specific `qcom,*-fastrpc` entry,
with `qcom,vmids`, a `memory-region` that resolves to an enabled reserved-memory
pool (static `reg` or dynamic `size`), and a binding to the `qcom,fastrpc`
rpmsg driver. Legacy stacks exposing only a valid ADSP RPC remote heap (`reg` or
`size`) retain that fallback. An exposed malformed or unbound allocator fails,
unrelated compute DSP allocators do not establish ADSP readiness. Missing
optional daemon/endpoint evidence skips.

`tests/fastrpc_allocator_discovery.sh` checks the allocator discovery against
fake device trees on the host: `dash tests/fastrpc_allocator_discovery.sh`.

It reuses an existing `adsprpcd`, or starts and stops only its exact owned child.
The daemon must remain alive. Process wait state is diagnostic readiness evidence,
not proof of an AudioPD transaction. Captured FastRPC/ADSP faults fail.
No packages are installed, no systemd session is required, and logs stay in CWD.

```sh
cd Runner/suites/Multimedia/DSP_AudioPD
./run.sh
cat DSP_AudioPD.res
```
