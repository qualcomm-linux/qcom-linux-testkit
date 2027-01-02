Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR-STM-Packet-Sequence-Integrity

Debug build validation (requires the debug image: CoreSight STM, ETR, configfs
STP policy). Checks that numbered STM messages reach the ETR system-memory
buffer exactly once and in order.

## What it does

1. Picks the STM with an STM class device and creates an STP policy when it
   has none (`coresight_stm_prepare`, removed on exit).
2. Picks an ETR the STM reaches (`tmc_etr0` first, or `--sink`), sets its
   `buffer_size` (restored on exit) and holds the CPUs out of power-down idle.
3. For each number in `--counts` (default `1000 100`): enables the ETR and the
   STM, writes that many `testkit-stm-message-<11 digit number>` lines through
   one open `/dev/stm0`, disables the STM and reads `/dev/<etr>`.
4. If the capture filled the buffer (wrap), it is reported and repeated with
   twice the buffer, up to `--max-buffer-size`. Only when the largest buffer
   still wraps and only the oldest numbers are lost is the case SKIP.
   Before tracing it also sets the STM attributes `port_select=0`,
   `port_enable=0xffffffff` and `hwevent_enable=0` so every stimulus port
   carries data; the original values are restored on exit and a rejected
   write is logged as a warning, not fatal.
5. The STM trace ID is de-formatted with `coresight_frame_decode` and
   `stp_sequence.py` decodes the MIPI STPv2 stream (ASYNC, M8, C8/C16, D4-D64
   with marker and timestamp variants, as in OpenCSD `trc_pkt_proc_stm.cpp`),
   rebuilds the payload per master/channel (both byte orders tried) and
   reports lost, duplicated, out-of-order and corrupt messages.

PASS: every number 1..N appears once, in increasing order. FAIL: any loss,
duplicate, reorder, corruption, an undecodable STP stream, a capture failure
or CoreSight kernel fault in the window. Not covered here (see other suites):
STM trace marker capture, ETR wrap behaviour, USB out_mode (absent upstream).

## SKIP conditions

No CoreSight bus (no `arm,coresight-*` DT node), no STM class device, no
configfs STP policy support, no ETR with a character device, no ETR reachable
from the STM, not root, missing `python3`/`od`/`awk`.

## Standalone usage

    ./run.sh [--counts "1000 100"] [--sink tmc_etr0] \
             [--buffer-size 0x400000] [--max-buffer-size 0x4000000]

The result is `ETR-STM-Packet-Sequence-Integrity.res` in this directory;
evidence (captures, decoded streams, decoder output) is under `results/`.
Decoder alone: `python3 stp_sequence.py STREAM --count N` where STREAM has one
decimal byte per line; exit 0 ok, 1 violation, 2 not decodable, 3 only the
oldest numbers lost.

Standalone runs change the STM `port_select`, `port_enable` and
`hwevent_enable` attributes (plus the ETR `buffer_size` and CPU idle state)
and restore them on exit; do not run it while another session relies on those
STM settings.

## Image matrix

| Image | STM/ETR present | Expected |
|---|---|---|
| debug (debug.config, qcom_debug.config) | yes | PASS |
| base / overlay | CoreSight not in the default config | SKIP or not dispatched |
| debian/ubuntu/centos | not validated: native runs paused | - |
