# FastRPC_Memory_Map_Coherency_Validation

Data coherency of a persistent FastRPC mapping: one rpcmem buffer stays mapped with fastrpc_mmap() while the CPU rewrites it ROUNDS times, alternating a full rewrite and a rewrite of the last page only, and the DSP must read every new pattern (calculator sum equal to the CPU sum). It runs once with plain CPU writes, which rely on the FastRPC driver maintaining the caches when the buffer is passed in a call, and once with DMA_BUF_IOCTL_SYNC around the writes as the dma-buf contract asks.

Level: functional. Config 2/overlay only: run it on an `image_type=overlay`
image, the base image has no FastRPC test package.

## Prerequisites

- root, a running DSP remoteproc with its `/dev/fastrpc-*` node;
- the FastRPC test package of the overlay image: `libcalculator.so` and the
  DSP skeleton `libcalculator_skel.so` (`libhap_example*` adds the DSP-side
  HAP_mmap_get check where the suite uses it);
- `libcdsprpc.so` and python3 with ctypes; the client is
  `Runner/utils/fastrpc_mmap_client.py`.

Missing prerequisites give SKIP naming the missing item. Domains and PDs
come from the `lib_fastrpc.sh` discovery; a domain that is not runnable is
listed with its reason.

## Verdict

Every case of every domain and PD step is printed as one PASS, FAIL or SKIP
line. A step also FAILs on a client hang (no report within `--timeout`), a
kernel fault block attributed to the FastRPC, SMMU or remoteproc paths in
the step's kernel log window, a DSP crash or recovery line, a FastRPC
`map not in list` line (the driver lost a mapping the client still held),
or a remoteproc state change. Each counted kernel line is printed with the
rule that matched it. Evidence (client logs, TSV reports, kernel windows) is kept
under `results/FastRPC_Memory_Map_Coherency_Validation/`.

## Usage

```sh
cd Runner/suites/Multimedia/FastRPC_Memory_Map_Coherency_Validation
./run.sh
./run.sh --domain-names cdsp --pd signed
```

| Option | YAML param | Meaning |
|---|---|---|
| `--domain-names` | `DOMAIN_NAMES` | DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),             empty to test every runnable domain |
| `--pd` | `PD_MODE` | signed, unsigned or both protection domains |
| `--size-kb` | `SIZE_KB` | size of the mapped buffer in KiB |
| `--rounds` | `ROUNDS` | CPU rewrites read back by the DSP |
| `--timeout` | `TIMEOUT` | bound of each domain and PD step in seconds |
