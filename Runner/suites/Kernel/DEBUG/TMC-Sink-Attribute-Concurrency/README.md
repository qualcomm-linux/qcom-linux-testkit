# TMC-Sink-Attribute-Concurrency

Debug build validation. Every writable attribute of every CoreSight TMC
(trigger_cntr, stop_on_flush, enable_sink, ETR buf_mode_preferred) gets its own
worker that writes a worker-specific value and requires the exact readback on each
iteration. `--readers` workers poll the mgmt registers of all TMCs: rsz and devid
must stay at their baseline, sts/rrp/rwp must stay hex. With `--load 1` one CPU
busy loop per CPU runs alongside. All workers are started together and every PID
is waited for; a failing worker reports its iteration and observed value.
A second phase starts two writers on the same attribute (trigger_cntr with
0x111/0x222, and buf_mode_preferred with two non-resrv modes where available);
every readback must be one of the two written values. This catches lost or
torn updates but not a lost update that stays within the written set.
The run also checks the kernel log and that all TMCs remain registered.

Usage: `./run.sh [--iterations N] [--readers 1-8] [--load 0|1]`.
SKIP: no CoreSight bus, no TMC, not root. `resrv` mode is never selected.
If buf_mode_preferred was originally resrv it is not restored (writing resrv
invalidates reserved crash data) and a warning is logged.
All attributes are restored on exit and on HUP/INT/TERM.
