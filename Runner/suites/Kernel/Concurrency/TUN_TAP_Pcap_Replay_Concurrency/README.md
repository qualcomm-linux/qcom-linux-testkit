# TUN_TAP_Pcap_Replay_Concurrency

This is the concurrency partner of `TUN_TAP_Pcap_Replay_Validation`, built on
the same helpers (`Runner/utils/lib_tun_tap.sh`, `tun_tap_replay.py`). By
default four TAP interfaces each replay their own frame sets ten times, all at
the same time. That is 17 sets and 72 frames per TAP per loop. Each TAP's
frames carry that TAP's index in the source and destination MAC.

## Pass criteria

These are the functional suite's per-set criteria, checked on every TAP and in
every loop: byte-exact, in order, once; tcpreplay or PF_PACKET counters;
`tx_packets` and `tx_bytes` equal to what was read; no `tx_dropped` and no
`tx_errors`. In addition:

- A frame of TAP *i* read from the descriptor of TAP *j* fails
  (cross-delivery). This covers frames read during a set, between sets and in
  the final drain after the last set.
- Every TAP is removed when its descriptor closes.
- No new tun/tap kernel error or fault is logged.

Passing sets are printed for the first and the last loop, and failures in
every loop. The final `SUMMARY` line gives the total, and one `DRAIN` line
per TAP reports the frames read after the last set.

## Image applicability and Expected SKIPs

These are the same as for `TUN_TAP_Pcap_Replay_Validation`: `CONFIG_TUN=y` in
the arm64 defconfig, and python3 and iproute2 from `packagegroup-qcom-test-pkgs`
on the Yocto images, or from the distro packages. tcpreplay comes from the
provider where it is packaged, else the PF_PACKET engine runs.

## Parameters

| Param | Default | Meaning |
|---|---|---|
| `ENGINE` | `auto` | `auto`, `tcpreplay` or `packet` |
| `TAPS` | `4` | concurrent TAP interfaces (1..16) |
| `LOOPS` | `10` | replays of every set per TAP (1..1000) |
| `SETS` | empty | comma list of sets, empty for all |
| `TIMEOUT_S` | `30` | bound for one set replay |
