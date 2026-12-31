# SSH_Server_Loopback_Validation

## Purpose

Base build. Sanity: log in to the device sshd with an ephemeral ed25519 key over 127.0.0.1 and a global IPv4 address of the device (an interface not on USB preferred); the remote command must echo a unique token and the same uname -r as the local kernel, report the logged-in user and the server address in SSH_CONNECTION, propagate its exit status, and stream 512 KiB of random data back over the channel with size and sha256 checked on the client side. Key and temporary user are removed afterwards. SKIP when sshd is not installed (REQUIRE_SSHD=true makes that a FAIL) or neither root login nor a temporary user is possible.

Level: functional. Requirement PR78572. Shared code is in `Runner/utils/lib_ssh_loopback.sh`.
Everything is created on the target and removed on exit: an ephemeral ed25519 key, its
`authorized_keys` line (matched by a unique comment), a temporary user when root login is
refused, and the work files.

## Image applicability

| Component | Image | Packaging |
| --- | --- | --- |
| sshd, ssh, scp, ssh-keygen (OpenSSH) | base; overlay not separately proven | meta-qcom-distro `qcom-minimal-image.bb` sets `allow-root-login` and a root password, so a key login as root is expected; the OpenSSH server packages come from the console image feature set and are not proven here, so the suite detects them at runtime |
| sftp-server | not guaranteed | separate openssh-sftp-server package; scp then falls back to the legacy protocol (`scp -O`) and sftp is not exercised |

sshd absent: SKIP (FAIL with `REQUIRE_SSHD=true`). Nothing listening on the port, a rejected key login, or a wrong token, kernel release, user, SSH_CONNECTION, exit status or streamed size/sha256: FAIL.

## Parameters

| YAML param | Option | Default | Meaning |
| --- | --- | --- | --- |
| `REQUIRE_SSHD` | `--require-sshd` | `false` | FAIL instead of SKIP when sshd is not installed |
| `SSH_PORT` | `--port` | `(empty)` | sshd TCP port, empty = from sshd -T else 22 |
| `SSHLB_TIMEOUT` | `--timeout` | `30` | bound in seconds of every ssh/scp command |
| `REQUIRE_GLOBAL_IP` | `--require-global-ip` | `false` | FAIL when the device has no global IPv4 address served by sshd |

## SKIP conditions

- sshd not installed
- ssh client or ssh-keygen not installed
- not root
- PubkeyAuthentication disabled
- root login refused and useradd unavailable

## Standalone usage

Copy the `Runner` directory to the target and run as root:

```sh
cd Runner/suites/System/SSH_Server_Loopback_Validation
./run.sh            # same defaults as the LAVA YAML
./run.sh --help
cat SSH_Server_Loopback_Validation.res
```

The console log carries every step with its command, return code, stderr lines, measured values and the final verdict line. Time is measured with monotonic clocks only.
