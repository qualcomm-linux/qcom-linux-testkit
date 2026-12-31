# FastRPC_Full_Suite_Stability

Level: stability. Build: Config 1/base and Config 2/overlay (FastRPC, fastrpc-tests, DSP firmware). Validates the
FastRPC test client (`fastrpc_test`, qualcomm/fastrpc `test/fastrpc_test.c`) across
DSP domains and protection domains. Requirements: PR54674.

Config 1/base and Config 2/overlay builds (both multimedia images ship fastrpc, fastrpc-tests and the DSP firmware). Repeats the full fastrpc_test list ITERATIONS times (or for DURATION seconds) per domain and PD; every iteration must pass with the same per-test outcomes, no leftover client process, no runner descriptor growth and a clean kernel log. Slab series is reported, MAX_SUNRECLAIM_GROWTH_KB is an optional goal.

## What it asserts

The client loads every regular `*.so*` file of its test library directory,
runs `run_test(domain, unsigned_pd)` and prints `[PASS]`, `[SKIP]` or `[FAIL]` per
test plus a summary. A group (one domain and PD) passes when the client exits 0,
the per-test lines agree with the summary, at least one test passed and no
test failed; the kernel log window of the group holds no FastRPC, remoteproc or
SMMU fault block or DSP crash/recovery line (`kernel_fault_report`), and the
domain remoteproc is still `running`.

## Standalone usage

```sh
cd Runner/suites/Multimedia/FastRPC_Full_Suite_Stability
./run.sh [--pd both|signed|unsigned] [--timeout 120] [--deadline 600] \
         [--domains adsp,cdsp] [--arch v68|v75] [--bin-dir /usr/bin] \
         [--bin /path/fastrpc_test] [--skel-dir DIR] [--url URL] [--iterations 3] \
         [--duration 0] [--max-sunreclaim-growth-kb 0]
```

The YAML parameters map one to one to these options; the values shown are the YAML
defaults (an empty YAML value keeps the runner default or discovery).
A DURATION must be shorter than DEADLINE (otherwise the command line is rejected as
FAIL), and a run that the deadline stops before DURATION is reached is a FAIL.
Run as root. The result is `FastRPC_Full_Suite_Stability.res`; evidence is under `results/FastRPC_Full_Suite_Stability/`
and every verdict, per-test line, measured value and failing output tail is
printed to the console.

Parameters: PD, TIMEOUT, DEADLINE, DOMAINS, ARCH, BIN_DIR, BIN, SKEL_DIR, URL, ITERATIONS, DURATION, MAX_SUNRECLAIM_GROWTH_KB.

## SKIP conditions

Each names the exact item: not root; `FASTRPC_TEST_BIN <path> not found`; test
skeletons or libraries missing (`FASTRPC_TEST_SKEL_DIR`); no domain discovered or
a domain whose remoteproc, endpoint, runtime library or PD is not available; all
tests of a group report not applicable; the kernel log window cannot be read.
A present domain that hangs (timeout), fails a test, crashes or logs a fault is FAIL.
Domains are discovered with the shared `lib_fastrpc.sh` helpers (healthcheck or
remoteproc plus endpoint), so boards without CDSP1 or GDSP0 simply run fewer groups.
A domain the healthcheck reports online but unsupported only because it cannot
read the firmware or shell build ID (no `CRMBuild` string in the firmware file)
stays eligible with a `WARN` line, and the call tests decide; a build mismatch,
an offline DSP or missing modules or libraries still exclude it.

Existing `CDSP/fastrpc_test` keeps its aggregate pass/fail contract; this family
adds per-test parsing, kernel and remoteproc evidence per group.

## Payload requirement

`fastrpc_test`, its test libraries and the DSP test skeletons come from the
`fastrpc-tests` package (meta-qcom `recipes-support/fastrpc/fastrpc_1.0.10.bb`).
meta-qcom-distro `packagegroup-qcom-test-pkgs` installs it in `qcom-multimedia-image`,
and so in `qcom-multimedia-proprietary-image` built on it. The DSP firmware comes from
the machine's `hexagon-dsp-binaries` packagegroup (`MACHINE_ESSENTIAL_EXTRA_RRECOMMENDS`).
Both Yocto multimedia images therefore run the suites on every board that has a runnable
domain. Without the binary (`FASTRPC_TEST_BIN` not found) the suite SKIPs with that
reason. The payload can also be supplied with `FASTRPC_TEST_URL` or the BIN_DIR/SKEL_DIR options.
On Debian and Ubuntu, a missing `/usr/bin/fastrpc_test` is installed as root through
the shared package provider (`fastrpc` set: `fastrpc-support fastrpc-tests`, Runner/config/pkg_command_map.conf);
a failed install is FAIL, and an OS without that mapping (image-managed Yocto, CentOS) SKIPs with the reason.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
