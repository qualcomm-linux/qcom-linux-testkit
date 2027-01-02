# FastRPC_Memory_Map_Validation

Functional test of the FastRPC memory-map API on every runnable DSP domain and protection domain: rpcmem DMA buffers of several sizes are mapped into the DSP user process with fastrpc_mmap(FASTRPC_MAP_FD), the DSP sums each mapped buffer through the calculator skeleton and the sum must equal the CPU sum, then fastrpc_munmap() must release it. The same fd is remapped with new data, a second map returns AEE_EALREADY, a second or unmapped unmap AEE_ENOSUCHMAP, fd -1, a nonzero offset and reserved flags AEE_EBADPARM, and a pipe fd is refused by the kernel MEM_MAP ioctl; the session must still map afterwards. With the hap_example skeleton the DSP also looks the mapping up with HAP_mmap_get().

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
the step's kernel log window, a DSP crash or recovery line, or a remoteproc
state change. Evidence (client logs, TSV reports, kernel windows) is kept
under `results/FastRPC_Memory_Map_Validation/`.

## Usage

```sh
cd Runner/suites/Multimedia/FastRPC_Memory_Map_Validation
./run.sh
./run.sh --domain-names cdsp --pd signed
```

| Option | YAML param | Meaning |
|---|---|---|
| `--domain-names` | `DOMAIN_NAMES` | DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),             empty to test every runnable domain |
| `--pd` | `PD_MODE` | signed, unsigned or both protection domains |
| `--sizes-kb` | `SIZES_KB` | buffer sizes in KiB, space or comma separated |
| `--timeout` | `TIMEOUT` | bound of each domain and PD step in seconds |
