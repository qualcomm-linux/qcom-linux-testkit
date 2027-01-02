# FastRPC_Memory_Map_Fragmented_Validation

Many concurrent FastRPC mappings from fragmented memory: BUFFERS rpcmem buffers of mixed page counts are allocated, every third is freed and replaced by a buffer of another size, all of them are mapped with fastrpc_mmap() at once and the DSP must read each one back. They are unmapped in a seeded random order while the DSP rereads their neighbours, and a large mapping must work after the set is released.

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
under `results/FastRPC_Memory_Map_Fragmented_Validation/`.

## Usage

```sh
cd Runner/suites/Multimedia/FastRPC_Memory_Map_Fragmented_Validation
./run.sh
./run.sh --domain-names cdsp --pd signed
```

| Option | YAML param | Meaning |
|---|---|---|
| `--domain-names` | `DOMAIN_NAMES` | DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),             empty to test every runnable domain |
| `--pd` | `PD_MODE` | signed, unsigned or both protection domains |
| `--buffers` | `BUFFERS` | buffers mapped at the same time, at least 2 |
| `--seed` | `SEED` | seed of the size choice and unmap order |
| `--final-size-kb` | `FINAL_SIZE_KB` | size of the mapping after the release in KiB |
| `--timeout` | `TIMEOUT` | bound of each domain and PD step in seconds |
