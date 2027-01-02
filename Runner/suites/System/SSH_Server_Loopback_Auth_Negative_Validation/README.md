# SSH_Server_Loopback_Auth_Negative_Validation

## Purpose

Base build. Negative and boundary paths of the device sshd over loopback: a key that is not authorized, an unknown user and a closed port are rejected with the expected errors, and removing the authorized_keys line revokes a previously working key (restored and working again afterwards). SKIP when sshd is not installed (REQUIRE_SSHD=true makes that a FAIL) or no key login is possible.

Level: functional. Requirement PR78572. Shared code is in `Runner/utils/lib_ssh_loopback.sh`.
Everything is created on the target and removed on exit: an ephemeral ed25519 key, its
`authorized_keys` line (matched by a unique comment), a temporary user when root login is
refused, and the work files.

## Image applicability

| Component | Image | Packaging |
| --- | --- | --- |
| sshd, ssh, scp, ssh-keygen (OpenSSH) | base; overlay not separately proven | meta-qcom-distro `qcom-minimal-image.bb` sets `allow-root-login` and a root password, so a key login as root is expected; the OpenSSH server packages come from the console image feature set and are not proven here, so the suite detects them at runtime |
| sftp-server | not guaranteed | separate openssh-sftp-server package; scp then falls back to the legacy protocol (`scp -O`) and sftp is not exercised |

sshd absent: SKIP (FAIL with `REQUIRE_SSHD=true`). Nothing listening on the port, a rejected login with the authorized key, a negative case that is not rejected as expected, or a login that does not work again after the key is restored: FAIL.

## Parameters

| YAML param | Option | Default | Meaning |
| --- | --- | --- | --- |
| `REQUIRE_SSHD` | `--require-sshd` | `false` | FAIL instead of SKIP when sshd is not installed |
| `SSH_PORT` | `--port` | `(empty)` | sshd TCP port, empty = from sshd -T else 22 |
| `SSHLB_TIMEOUT` | `--timeout` | `30` | bound in seconds of every ssh/scp command |

## SKIP conditions

- sshd not installed
- ssh client or ssh-keygen not installed
- not root
- root login refused and useradd unavailable

## Standalone usage

Copy the `Runner` directory to the target and run as root:

```sh
cd Runner/suites/System/SSH_Server_Loopback_Auth_Negative_Validation
./run.sh            # same defaults as the LAVA YAML
./run.sh --help
cat SSH_Server_Loopback_Auth_Negative_Validation.res
```

The console log carries every step with its command, return code, stderr lines, measured values and the final verdict line. Time is measured with monotonic clocks only.
