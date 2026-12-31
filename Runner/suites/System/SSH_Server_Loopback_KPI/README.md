# SSH_Server_Loopback_KPI

## Purpose

Base build. Measures ssh login-plus-command latency (ms) and scp upload/download throughput (decimal MB/s, 10^6 bytes per second, of a SIZE_MB MiB payload) of the device sshd over 127.0.0.1 with an ephemeral key: WARMUP discarded runs, SAMPLES measured runs, every transfer verified by sha256, median/min/max in a table. MAX_LOGIN_MS and MIN_MBPS are optional goals (0 = report only). Samples are timed on the monotonic clock with a 10 ms bounded-timeout poll (1 s when `sleep` rejects fractions, reported as the resolution), and the table header and the result line print the resolution and whether a goal was judged. SKIP when sshd is not installed (REQUIRE_SSHD=true makes that a FAIL).

Level: kpi. Requirement PR78572. Shared code is in `Runner/utils/lib_ssh_loopback.sh`.
Everything is created on the target and removed on exit: an ephemeral ed25519 key, its
`authorized_keys` line (matched by a unique comment), a temporary user when root login is
refused, and the work files.

## Image applicability

| Component | Image | Packaging |
| --- | --- | --- |
| sshd, ssh, scp, ssh-keygen (OpenSSH) | base; overlay not separately proven | meta-qcom-distro `qcom-minimal-image.bb` sets `allow-root-login` and a root password, so a key login as root is expected; the OpenSSH server packages come from the console image feature set and are not proven here, so the suite detects them at runtime |
| sftp-server | not guaranteed | separate openssh-sftp-server package; scp then falls back to the legacy protocol (`scp -O`) and sftp is not exercised |

sshd absent: SKIP (FAIL with `REQUIRE_SSHD=true`). Nothing listening on the port, a rejected key login, a failed timed ssh/scp or sha256 mismatch, or a set goal (MAX_LOGIN_MS, MIN_MBPS) that is missed: FAIL.

## Parameters

| YAML param | Option | Default | Meaning |
| --- | --- | --- | --- |
| `REQUIRE_SSHD` | `--require-sshd` | `false` | FAIL instead of SKIP when sshd is not installed |
| `SSH_PORT` | `--port` | `(empty)` | sshd TCP port, empty = from sshd -T else 22 |
| `SSHLB_TIMEOUT` | `--timeout` | `30` | bound in seconds of every ssh/scp command |
| `SAMPLES` | `--samples` | `10` | measured samples |
| `WARMUP` | `--warmup` | `2` | discarded warm-up runs |
| `SIZE_MB` | `--size-mb` | `8` | MiB per scp transfer |
| `MAX_LOGIN_MS` | `--max-login-ms` | `0` | optional goal: median login latency ceiling in ms, 0 disables |
| `MIN_MBPS` | `--min-mbps` | `0` | optional goal: median scp MB/s floor, 0 disables |

## SKIP conditions

- sshd or scp not installed
- ssh client or ssh-keygen not installed
- not root
- root login refused and useradd unavailable

## Standalone usage

Copy the `Runner` directory to the target and run as root:

```sh
cd Runner/suites/System/SSH_Server_Loopback_KPI
./run.sh            # same defaults as the LAVA YAML
./run.sh --help
cat SSH_Server_Loopback_KPI.res
```

The console log carries every step with its command, return code, stderr lines, measured values and the final verdict line. Time is measured with monotonic clocks only.
