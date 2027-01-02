# FastRPC_Memory_Map_Exhaustion_Validation

FastRPC mapping exhaustion and recovery: CHUNK_KB buffers are mapped with fastrpc_mmap() until a mapping is refused, at most MAX_MB or MEM_PERCENT percent of MemAvailable. The refusal must be a clean AEE_ENOMEMORY or AEE_EFAILED, the first mappings must still read back on the DSP once the two newest chunks are released, every mapping must unmap, and two new map and DSP read cycles must work, with no kernel fault or DSP crash. The DSP read at the limit, with no headroom for the call's own mapping, is reported as the `read_at_limit` KPI. Reaching the cap without a refusal is reported as the `limit_reached` KPI and the step is judged on the mappings, the release and the recovery; running out of DMA heap before a refusal is a SKIP.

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
under `results/FastRPC_Memory_Map_Exhaustion_Validation/`.

## Usage

```sh
cd Runner/suites/Multimedia/FastRPC_Memory_Map_Exhaustion_Validation
./run.sh
./run.sh --domain-names cdsp --pd signed
```

| Option | YAML param | Meaning |
|---|---|---|
| `--domain-names` | `DOMAIN_NAMES` | DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),             empty to test every runnable domain |
| `--pd` | `PD_MODE` | signed, unsigned or both protection domains |
| `--chunk-kb` | `CHUNK_KB` | size of each mapped buffer in KiB, at least 4 |
| `--max-mb` | `MAX_MB` | upper bound of the mapped memory in MiB |
| `--mem-percent` | `MEM_PERCENT` | upper bound in percent of MemAvailable, 1 to 90 |
| `--timeout` | `TIMEOUT` | bound of each domain and PD step in seconds |
