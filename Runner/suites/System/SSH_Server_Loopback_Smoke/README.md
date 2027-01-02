# SSH_Server_Loopback_Smoke

## Purpose

Base build. L0 check of the on-device sshd: binary present, sshd -t accepts the configuration, the ssh unit or socket is active, the TCP port listens and every host key has mode 600. SKIP when sshd is not installed (REQUIRE_SSHD=true makes that a FAIL); FAIL when it is installed but not listening.

Level: smoke. Requirement PR78572. Shared code is in `Runner/utils/lib_ssh_loopback.sh`.
Everything is created on the target and removed on exit: an ephemeral ed25519 key, its
`authorized_keys` line (matched by a unique comment), a temporary user when root login is
refused, and the work files.

## Image applicability

| Component | Image | Packaging |
| --- | --- | --- |
| sshd, ssh, scp, ssh-keygen (OpenSSH) | base; overlay not separately proven | meta-qcom-distro `qcom-minimal-image.bb` sets `allow-root-login` and a root password, so a key login as root is expected; the OpenSSH server packages come from the console image feature set and are not proven here, so the suite detects them at runtime |
| sftp-server | not guaranteed | separate openssh-sftp-server package; scp then falls back to the legacy protocol (`scp -O`) and sftp is not exercised |

sshd absent: SKIP (FAIL with `REQUIRE_SSHD=true`). sshd -t rejecting the configuration, no active ssh unit or socket (when systemctl exists), nothing listening on the port or a host key mode other than 600: FAIL.

## Parameters

| YAML param | Option | Default | Meaning |
| --- | --- | --- | --- |
| `REQUIRE_SSHD` | `--require-sshd` | `false` | FAIL instead of SKIP when sshd is not installed |
| `SSH_PORT` | `--port` | `(empty)` | sshd TCP port, empty = from sshd -T else 22 |
| `SSHLB_TIMEOUT` | `--timeout` | `30` | bound in seconds of every ssh/scp command |

## SKIP conditions

- sshd is not installed (FAIL with REQUIRE_SSHD=true)

## Standalone usage

Copy the `Runner` directory to the target and run as root:

```sh
cd Runner/suites/System/SSH_Server_Loopback_Smoke
./run.sh            # same defaults as the LAVA YAML
./run.sh --help
cat SSH_Server_Loopback_Smoke.res
```

The console log carries every step with its command, return code, stderr lines, measured values and the final verdict line. Time is measured with monotonic clocks only.
