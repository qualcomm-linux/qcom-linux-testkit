# TUN_TAP_Pcap_Replay_Validation

Replays pcap frame sets out of a kernel TAP interface and requires every frame
back on the TAP file descriptor. This checks the TUN/TAP transmit path
(`dev_queue_xmit` -> `tun_net_xmit` -> the TAP queue -> `read()`).

## What it does

1. Checks `CONFIG_TUN` and `/dev/net/tun`. With `CONFIG_TUN=m` it loads `tun`.
2. Builds the frame sets at runtime with `Runner/utils/tun_tap_replay.py
   generate`. The helper writes classic pcap files, Ethernet link type. No
   binary pcap is committed.
3. Opens a TAP (`TUNSETIFF`, `IFF_TAP | IFF_NO_PI`, kernel-chosen
   `tktap<n>`). It disables IPv6 autoconfiguration on that TAP and brings it
   up. It assigns no IPv4 address: the frames are injected and read without
   one, and an address would add a connected route that could shadow a LAN
   prefix while the TAP exists.
4. Replays each set with `tcpreplay --intf1=<tap>`, or with the PF_PACKET
   engine (see below). At the same time it reads the TAP descriptor.
5. Before each set, and once more after the last set (after a grace
   period), it reads whatever is still queued on the descriptor and judges it.
6. Closes the descriptor and requires the TAP to be gone.

Scratch files (pcaps, helper logs, kernel-log snapshots) go to a
`tuntap-replay.XXXXXX` directory in the directory `run.sh` is started from.
They are removed after a run with a PASS and no FAIL, and kept otherwise, so the printed
`tun_tap_replay.py replay` command can be rerun.

| Set | Frames |
|---|---|
| `tcp_basic` | SYN, SYN+ACK, ACK |
| `tcp_data` | PSH+ACK with an HTTP GET |
| `udp_packet` | one UDP datagram |
| `icmp_ping` | echo request and reply |
| `fragmented` | 3000-byte UDP datagram in seven IPv4 fragments of 496 bytes |
| `tcp_rst` | RST |
| `tcp_full_cycle` | handshake, request, response, FIN both ways, last ACK |
| `dns_query_response` | DNS A query and answer for example.com |
| `bad_tcp_flags` | FIN+PSH+URG with a wrong TCP checksum (carried unchanged) |
| `tcp_multistream` | three TCP streams interleaved |
| `false_positive_noise` | ten UDP datagrams from ten sources |
| `false_positive_overlap` | three TCP segments from neighbouring sources |
| `false_positive_icmp_flood` | 20 back-to-back echo requests |
| `min_frame` | ARP request padded to the 60-byte Ethernet minimum |
| `max_frame` | IPv4 UDP datagram of exactly the TAP MTU (1514-byte frame) |
| `vlan_tagged` | 802.1Q VID 100 frame |
| `ipv6_udp` | IPv6 UDP datagram |

## Pass criteria (per set)

- tcpreplay exits 0 and reports `Successful packets` equal to the set size,
  with `Failed` and `Truncated` both 0. With the PF_PACKET engine, every
  `send()` writes the whole frame.
- Every frame is read back from the TAP descriptor byte-exact, in order and
  exactly once. A missing, duplicated, reordered or truncated frame fails.
  So does a frame that arrives after its set was judged: it is read before
  the next set or in the final drain and reported as a late or duplicate
  frame of the set it belongs to.
- `tx_dropped` and `tx_errors` do not move. `tx_packets` and `tx_bytes` grow
  by exactly what was read. The tun driver counts these when userspace reads a
  frame (`tun_put_user()`), so this checks the read-side accounting. A frame
  lost before the read shows up as a missing frame, not in these counters.
- Frames the kernel sends on the TAP by itself are printed as `foreign`.
  They are counted in the counter check, but they never satisfy a set.
- The TAP interface is removed when its descriptor closes.
- No new tun/tap error or fault is logged in the kernel log. The console
  shows the scan parameters, each benign or collected line with its rule,
  each counted line with its rule and a `[KLOG-SCAN] summary` line.

The upstream Linaro test passed once tcpreplay exited 0 and never read the
TAP. Three of its sets were expected to fail, and they still reported PASS.
This suite reads every frame back and has no expected-failure sets.

## Engines

`ENGINE=auto` (the default) uses `tcpreplay` when the image has it. On Debian,
Ubuntu and CentOS it may first be installed through the package provider
(`Runner/config/pkg_command_map.conf`). Otherwise the helper writes each pcap
record to an `AF_PACKET` socket bound to the TAP. That is the injection path
tcpreplay itself uses on Linux, so the kernel data path under test is the same.
`ENGINE=tcpreplay` requires tcpreplay. `ENGINE=packet` forces the helper's
engine. The console shows which engine ran.

## Image applicability

| Component | Yocto base / overlay (meta-qcom-distro) | Debian / Ubuntu / CentOS |
|---|---|---|
| TUN/TAP driver | `CONFIG_TUN=y`, kernel `arch/arm64/configs/defconfig`, used by `linux-qcom-next_git.bb` (`KBUILD_DEFCONFIG ?= "defconfig"`) | the same qcom-next kernel |
| python3 | `packagegroup-qcom-test-pkgs` (`python3-dbus`) in `qcom-multimedia-image.bb`, inherited by the proprietary image | distro `python3` |
| iproute2 `ip` | `packagegroup-qcom-test-pkgs` (`iproute2`) | distro `iproute2` |
| tcpreplay | not in any meta-qcom-distro image or packagegroup, so the PF_PACKET engine runs | `tcpreplay` package from the provider when the configured repositories carry it, else the PF_PACKET engine |

## Expected SKIPs

- The kernel is built without TUN (`CONFIG_TUN` not set). Class: feature
  absent per kernel config. QLI kernels set `CONFIG_TUN=y`.
- `ENGINE=tcpreplay` was requested and neither the image nor the provider has
  tcpreplay. Class: the image does not ship the component. The default `auto`
  never skips for this.

Shipped but unusable is a FAIL: `CONFIG_TUN=y|m` with no `/dev/net/tun`, a
failed `TUNSETIFF`, or a failed `ip link` command.

## Parameters

| Param | Default | Meaning |
|---|---|---|
| `ENGINE` | `auto` | `auto`, `tcpreplay` or `packet` |
| `TAPS` | `1` | TAP interfaces replaying at the same time (1..16) |
| `LOOPS` | `1` | replays of every set per TAP (1..1000) |
| `SETS` | empty | comma list of sets, empty for all |
| `TIMEOUT_S` | `30` | bound for one set replay |

## Run

```sh
cd Runner/suites/Kernel/Baseport/TUN_TAP_Pcap_Replay_Validation
./run.sh --engine auto
cat TUN_TAP_Pcap_Replay_Validation.res
```

Partner: `Kernel/Concurrency/TUN_TAP_Pcap_Replay_Concurrency` (four TAPs at once, ten loops,
cross-delivery check).
