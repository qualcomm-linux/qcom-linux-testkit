# CoreSight-Dual-ETR-Sink-Validation

Debug build validation (distro debug). Functional checks of each TMC-ETR on a
system with two or more ETRs, one ETR at a time:

- `enable_sink` 1/0 toggled `--iterations` times with a readback after each write;
- `buffer_size` written (`--buffer-size`) and read back, restored afterwards;
- one CPU ETM/ETE source captured into that ETR with the `--buffer-size`
  buffer: the read must not exceed `buffer_size` (whether the whole buffer
  was read is printed), and the source's trace ID must carry data with an
  alignment synchronization packet in both the oldest and the newest
  `--decode-bytes` of the read. A full 16 MiB buffer takes many minutes to
  decode in shell tools on the target, so only those two bounded windows are
  decoded.

The run stops starting ETRs once `--time-budget` seconds could be exceeded and
records a FAIL for each ETR not validated, so a verdict is always published
inside the LAVA test timeout.

Concurrent use of both ETRs is in CoreSight-Dual-ETR-Concurrency.

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--iterations` | `ITERATIONS` | 20 |
| `--buffer-size` | `BUFFER_SIZE` | 0x1000000 |
| `--decode-bytes` | `DECODE_BYTES` | 0x100000 (0 decodes the whole capture) |
| `--time-budget` | `TIME_BUDGET` | 840 s |

## SKIP reasons

No CoreSight bus, not root, fewer than two ETRs with a character device, or a
capture that did not run because a component was already enabled or no CPU
source reaches the ETR (reason printed).

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/CoreSight-Dual-ETR-Sink-Validation
./run.sh --iterations 20
cat CoreSight-Dual-ETR-Sink-Validation.res
```
