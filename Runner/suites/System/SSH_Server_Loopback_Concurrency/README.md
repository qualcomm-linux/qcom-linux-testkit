# SSH_Server_Loopback_Concurrency

## Purpose

Base build. N truly overlapping ssh/scp clients (default auto: the session capacity of the serving sshd minus 2 free slots, at most 32: systemd MaxConnections for a socket with Accept=yes, which runs sshd -i per connection, otherwise the sshd MaxStartups start value; fewer than 2 is a SKIP) hold sessions open together on 127.0.0.1 and the global IPv4 address; each must get its own token back, a distinct remote shell pid and a matching sha256 round trip, and the remote-command span (first start to last end, scp excluded) must prove overlap. If the interface holding the global address disappears during a round (for example a USB Ethernet adapter that drops), the lost address is reported as a WARN with the address, link and kernel evidence; the global-address clients that failed with a network-loss error, the overlap of that round and the final drain check are not judged, while token, checksum and pid failures still FAIL. Repeated under CPU background load. SKIP when sshd is not installed (REQUIRE_SSHD=true makes that a FAIL).

Level: concurrency. Requirement PR78572. Shared code is in `Runner/utils/lib_ssh_loopback.sh`.
Everything is created on the target and removed on exit: an ephemeral ed25519 key, its
`authorized_keys` line (matched by a unique comment), a temporary user when root login is
refused, and the work files.

## Image applicability

| Component | Image | Packaging |
| --- | --- | --- |
| sshd, ssh, scp, ssh-keygen (OpenSSH) | base; overlay not separately proven | meta-qcom-distro `qcom-minimal-image.bb` sets `allow-root-login` and a root password, so a key login as root is expected; the OpenSSH server packages come from the console image feature set and are not proven here, so the suite detects them at runtime |
| sftp-server | not guaranteed | separate openssh-sftp-server package; scp then falls back to the legacy protocol (`scp -O`) and sftp is not exercised |

The sshd drain check counts only the sshd session processes of the suite login user, so ssh logins of other users during the run do not change it. When the key login as root is accepted, that user is root, and another root ssh login that stays open past the run makes the drain FAIL with the leftover sessions printed (pid, ppid, title). When `ps` gives no process list the drain is a WARN, not a verdict.

sshd absent: SKIP (FAIL with `REQUIRE_SSHD=true`). Nothing listening on the port, a rejected key login, a wrong token, scp sha256 or reused remote pid, sessions that did not overlap, or sshd sessions that did not drain: FAIL.

## Parameters

| YAML param | Option | Default | Meaning |
| --- | --- | --- | --- |
| `REQUIRE_SSHD` | `--require-sshd` | `false` | FAIL instead of SKIP when sshd is not installed |
| `SSH_PORT` | `--port` | `(empty)` | sshd TCP port, empty = from sshd -T else 22 |
| `SSHLB_TIMEOUT` | `--timeout` | `30` | bound in seconds of every ssh/scp command |
| `CLIENTS` | `--clients` | `auto` | overlapping clients, at least 2; auto = the detected session capacity minus 2: `systemctl show` MaxConnections (and MaxConnectionsPerSource) when the ssh socket has Accept=yes, else `sshd -T` MaxStartups start (OpenSSH default 10), at most the generic bound 32; a number is capped the same way; the capacity, its source and the chosen value are printed |
| `HOLD_SECONDS` | `--hold` | `3` | seconds every session stays open |
| `MIXED_LOAD` | `--load` | `true` | repeat the run under CPU background load |

## SKIP conditions

- sshd not installed
- ssh client or ssh-keygen not installed
- not root
- the sshd connection policy leaves room for fewer than 2 overlapping sessions
- root login refused and useradd unavailable

## Standalone usage

Copy the `Runner` directory to the target and run as root:

```sh
cd Runner/suites/System/SSH_Server_Loopback_Concurrency
./run.sh            # same defaults as the LAVA YAML
./run.sh --help
cat SSH_Server_Loopback_Concurrency.res
```

The console log carries every step with its command, return code, stderr lines, measured values and the final verdict line. Time is measured with monotonic clocks only.
