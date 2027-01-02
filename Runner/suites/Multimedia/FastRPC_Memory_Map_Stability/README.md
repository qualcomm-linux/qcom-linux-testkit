# FastRPC_Memory_Map_Stability

FastRPC mapping stability: ITERATIONS map, DSP read and unmap cycles of 4 KiB to 4 MiB buffers, or as many as fit in DURATION seconds, with the DSP session closed and reopened every REOPEN_EVERY cycles. Every cycle must succeed, the open fds of the client must not grow by more than MAX_FD_GROWTH after the warm-up, and VmRSS growth is reported (gated by MAX_RSS_GROWTH_KB when it is set).

Level: stability. Config 2/overlay only: run it on an `image_type=overlay`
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
under `results/FastRPC_Memory_Map_Stability/`.

## Usage

```sh
cd Runner/suites/Multimedia/FastRPC_Memory_Map_Stability
./run.sh
./run.sh --domain-names cdsp --pd signed
```

| Option | YAML param | Meaning |
|---|---|---|
| `--domain-names` | `DOMAIN_NAMES` | DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),             empty to test every runnable domain |
| `--pd` | `PD_MODE` | signed, unsigned or both protection domains |
| `--iterations` | `ITERATIONS` | map cycles |
| `--duration` | `DURATION` | stop starting cycles after this many seconds, 0 for none |
| `--reopen-every` | `REOPEN_EVERY` | cycles between session reopens, 0 for never |
| `--max-fd-growth` | `MAX_FD_GROWTH` | allowed growth of open fds after the warm-up |
| `--max-rss-growth-kb` | `MAX_RSS_GROWTH_KB` | allowed VmRSS growth in kB, 0 to report only |
| `--timeout` | `TIMEOUT` | bound of each domain and PD step in seconds |
