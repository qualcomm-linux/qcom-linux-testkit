# FastRPC_Full_Suite_Concurrency

Level: concurrency. Build: Config 1/base and Config 2/overlay (FastRPC, fastrpc-tests, DSP firmware). Validates the
FastRPC test client (`fastrpc_test`, qualcomm/fastrpc `test/fastrpc_test.c`) across
DSP domains and protection domains. Requirements: PR54674.

Config 1/base and Config 2/overlay builds (both multimedia images ship fastrpc, fastrpc-tests and the DSP firmware). Starts simultaneous fastrpc_test full-list clients per discovered domain and PD, sized from the free FastRPC sessions of each domain (CLIENTS=auto) or CLIENTS per group (domains in parallel, signed and unsigned PD of one domain in parallel), waits for each, and checks per-client verdicts, equal per-test outcomes within a group, the kernel log and remoteproc state.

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
cd Runner/suites/Multimedia/FastRPC_Full_Suite_Concurrency
./run.sh [--pd both|signed|unsigned] [--timeout 120] [--deadline 600] \
         [--domains adsp,cdsp] [--arch v68|v75] [--bin-dir /usr/bin] \
         [--bin /path/fastrpc_test] [--skel-dir DIR] [--url URL] [--clients auto|N]
```

The YAML parameters map one to one to these options; the values shown are the YAML
defaults (an empty YAML value keeps the runner default or discovery).
Run as root. The result is `FastRPC_Full_Suite_Concurrency.res`; evidence is under `results/FastRPC_Full_Suite_Concurrency/`
and every verdict, per-test line, measured value and failing output tail is
printed to the console.

Parameters: PD, TIMEOUT, DEADLINE, DOMAINS, ARCH, BIN_DIR, BIN, SKEL_DIR, URL, CLIENTS.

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

## Client count (`--clients`, YAML `CLIENTS`)

The default `auto` sizes each domain from the DUT. The kernel fastrpc driver
gives a channel one session per probed `qcom,fastrpc-compute-cb` node
(`fastrpc_cb_init`), adds 4 copies of the last ADSP session
(`FASTRPC_DUP_SESSIONS`), keeps at most 14 (`FASTRPC_MAX_SESSIONS`), and every
open of `/dev/fastrpc-<label>[-secure]` takes one (`fastrpc_device_open`). The
suite counts the compute-cb platform devices whose DT parent label is the
domain label and that are bound to the driver, adds the 4 ADSP duplicates,
applies the limit of 14, subtracts the descriptors other processes hold (for
example the DSP daemons; a negative result counts as 0 free) and sizes each
domain:

- more free sessions than PD groups: one session stays in reserve (a generic
  bound, logged) and the rest is split evenly over the groups;
- free sessions equal to or fewer than the groups: every free session is used,
  one client per group, with no reserve (logged); groups beyond the free count
  are logged as not overlapped;
- no free session: the domain is not overlapped.

Every client, whatever its domain, also opens a short-lived session on the
default domain CDSP: libadsprpc queries the capabilities of `DEFAULT_DOMAIN_ID`
(3) and `fastrpc_get_cap` opens a device session for that query when the domain
is not open yet (qualcomm/fastrpc `src/fastrpc_cap.c`). When the DUT has a CDSP,
all overlapping clients therefore share its free sessions, minus one in reserve:
the largest group is lowered (to at least 1), then groups are left out of the
overlap, other domains first, until the total fits. Each left-out group is
logged as not overlapped and runs alone in FastRPC_Full_Suite_Validation.

The `[FFS] capacity`, `[FFS] clients` and `[FFS] default domain budget` lines
print the sessions (compute-cb devices, bound devices, duplicates), the held and
free counts, the per-group value and how it was chosen. A number
(`--clients 2`) is used as given for every group, with a warning when it
exceeds the free sessions; exhausting the sessions on purpose is the job of the
session-limit suites.

## Contention outcome

`fastrpc_device_open` takes a compute-cb session of the channel
(`fastrpc_session_alloc`); when none is free it logs
`<rproc>...: No session available` and returns -EBUSY, and the client prints
`ERROR 0x72: Unable to create FastRPC session` (`AEE_ECONNREFUSED`). A client is
treated as refused only with that code and a refusal line of its own channel; a
DSP-side code such as `0x80000416` is a test failure of the client.

- Within the measured capacity (`CLIENTS=auto` with a readable capacity, or a
  number that fits the free sessions, counting every client against the CDSP)
  a refused session is a FAIL. The result
  line names the domain, its planned clients and its free sessions.
- When the plan exceeds the free sessions (`--clients` above them) or the
  capacity was not readable, a client whose only failures are session-creation
  errors while the kernel window shows `No session available` is rejected by
  contention. It is re-run alone and must PASS then; a different failure, or a
  failure alone, is a FAIL. This is excused only when its domain ran more than
  one overlapping client, and rejected clients are excluded from the
  equal-outcome comparison.

At most 16 clients overlap (a generic bound): the largest group is lowered to
fit and logged. FastRPC driver error lines of the window (for example the
compute-cb `unmmap pt ... ERROR`, which is logged in nearly every job, passing or
failing, see meta-qcom#3312) are printed as `[FFS-KERR]` lines and are not judged.

The suite prints the effective overlap per domain before starting and SKIPs
when fewer than 2 clients would run in total (for example `--clients 1` on a
single domain and PD), since nothing overlaps. On qrb2210-rb1 two overlapping
signed ADSP clients are known to reset the board; select other domains with
`--domains` there.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
