# FastRPC_Memory_Map_Concurrency

Concurrent FastRPC mappings: WORKERS processes, each with its own DSP user session, run THREADS threads that share that session. Every thread maps, DSP-reads and unmaps distinct buffers ROUNDS times. All cycles must succeed, the workers must overlap in time, and the kernel log and remoteproc state must stay clean. WORKERS defaults to `auto`: outside ADSP it is the free kernel sessions of the domain, one per enabled `qcom,fastrpc-compute-cb` device-tree node, less the open `/dev/fastrpc-*` descriptors such as the DSP daemon's; an explicit WORKERS is capped there. Where the device tree does not give the capacity (the ADSP duplicate sessions, no compute-cb node), auto starts from the online CPUs within the generic bound 2..4, and the DSP capacity is probed first: the client's `capacity` mode opens and holds sessions one at a time, each in its own process, up to that count, until the DSP refuses an open. Two rounds must agree, and an open after each release must succeed, otherwise the step FAILs. The workers are then capped at the probed capacity. The ADSP of some SoCs accepts fewer concurrent signed user PDs next to the boot daemons (adsprpcd, audiopd, sscrpcd) than the kernel has sessions, and no API attribute or DT property states the limit. The refused open at the limit is the measurement, not a FAIL; it is logged as `[CAPACITY]`. THREADS is a chosen test value. The arithmetic is logged as `[FASTRPC-MMAP-SESSIONS]`. A domain with fewer than two free kernel sessions, or a probed DSP capacity below two, is a SKIP.

Each step prints its kernel log scan as `[FASTRPC-MMAP-SCAN]`: the source, the lines read, the attribution and crash EREs, and the counted and uncounted matches. A failed step also prints the FastRPC library and daemon journal lines of the step as `[FASTRPC-JOURNAL]`, where the library logs the reason for a refused open.

Level: concurrency. Config 2/overlay only: run it on an `image_type=overlay`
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
under `results/FastRPC_Memory_Map_Concurrency/`.

## Usage

```sh
cd Runner/suites/Multimedia/FastRPC_Memory_Map_Concurrency
./run.sh
./run.sh --domain-names cdsp --pd signed
```

| Option | YAML param | Meaning |
|---|---|---|
| `--domain-names` | `DOMAIN_NAMES` | DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),             empty to test every runnable domain |
| `--pd` | `PD_MODE` | signed, unsigned or both protection domains |
| `--workers` | `WORKERS` | processes with their own DSP session: `auto` (default, detected as above) or at least 2 |
| `--threads` | `THREADS` | threads sharing each session |
| `--rounds` | `ROUNDS` | map, DSP read and unmap cycles per thread |
| `--timeout` | `TIMEOUT` | bound of each domain and PD step in seconds |
