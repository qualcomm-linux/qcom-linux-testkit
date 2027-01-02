# SSH_Server_Loopback_Stability

## Purpose

Base build. Bounded repetition (ITERATIONS, default 20, or DURATION seconds) of a key login plus a 64 KiB scp round trip over loopback; every iteration checks token and sha256, and the run checks that sshd session processes drain to the baseline, the listener stays up, the suite file descriptors do not grow and no kernel fault is attributed to sshd. SKIP when sshd is not installed (REQUIRE_SSHD=true makes that a FAIL).

Level: stability. Requirement PR78572. Shared code is in `Runner/utils/lib_ssh_loopback.sh`.
Everything is created on the target and removed on exit: an ephemeral ed25519 key, its
`authorized_keys` line (matched by a unique comment), a temporary user when root login is
refused, and the work files.

## Image applicability

| Component | Image | Packaging |
| --- | --- | --- |
| sshd, ssh, scp, ssh-keygen (OpenSSH) | base; overlay not separately proven | meta-qcom-distro `qcom-minimal-image.bb` sets `allow-root-login` and a root password, so a key login as root is expected; the OpenSSH server packages come from the console image feature set and are not proven here, so the suite detects them at runtime |
| sftp-server | not guaranteed | separate openssh-sftp-server package; scp then falls back to the legacy protocol (`scp -O`) and sftp is not exercised |

The sshd drain check counts only the sshd session processes of the suite login user, so ssh logins of other users during the run do not change it. When the key login as root is accepted, that user is root, and another root ssh login that stays open past the run makes the drain FAIL with the leftover sessions printed (pid, ppid, title). When `ps` gives no process list the drain is a WARN, not a verdict.

sshd absent: SKIP (FAIL with `REQUIRE_SSHD=true`). Nothing listening on the port, a rejected key login, a wrong token or sha256 in any iteration, sshd sessions that did not drain, growing suite file descriptors or a lost listener: FAIL.

## Parameters

| YAML param | Option | Default | Meaning |
| --- | --- | --- | --- |
| `REQUIRE_SSHD` | `--require-sshd` | `false` | FAIL instead of SKIP when sshd is not installed |
| `SSH_PORT` | `--port` | `(empty)` | sshd TCP port, empty = from sshd -T else 22 |
| `SSHLB_TIMEOUT` | `--timeout` | `30` | bound in seconds of every ssh/scp command |
| `ITERATIONS` | `--iterations` | `20` | login and transfer cycles (ignored when --duration is set) |
| `DURATION` | `--duration` | `0` | seconds of sustained operation, 0 uses --iterations |

## SKIP conditions

- sshd not installed
- ssh client or ssh-keygen not installed
- not root
- root login refused and useradd unavailable

## Standalone usage

Copy the `Runner` directory to the target and run as root:

```sh
cd Runner/suites/System/SSH_Server_Loopback_Stability
./run.sh            # same defaults as the LAVA YAML
./run.sh --help
cat SSH_Server_Loopback_Stability.res
```

The console log carries every step with its command, return code, stderr lines, measured values and the final verdict line. Time is measured with monotonic clocks only.
