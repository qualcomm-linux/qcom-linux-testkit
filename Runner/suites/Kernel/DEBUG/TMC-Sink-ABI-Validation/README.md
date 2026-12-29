# TMC-Sink-ABI-Validation

Functional validation of the CoreSight Trace Memory Controller (TMC) sysfs ABI
for every registered TMC (ETF, ETR, ETB). Debug build validation: run on the
debug image.

## Checks per TMC
1. All `mgmt/*` registers (rsz, sts, rrp, rwp, trg, ctl, ffsr, ffcr, mode, pscr,
   devid, dba, axictl, authstatus) read as `0x` hex numbers.
2. DEVID CONFIGTYPE (bits 7:6) agrees with the device name (etr/etf).
3. ETF/ETB `buffer_size` equals `mgmt/rsz` x 4; ETR `rsz` is positive.
4. Writes to read-only `mgmt/rsz` are rejected.
5. `trigger_cntr` and `stop_on_flush` accept valid values with correct readback
   and reject invalid ones (non-numeric, negative, u8 overflow) leaving the value.
6. ETR `buffer_size`: page-aligned change reads back, unaligned or non-numeric
   is rejected; a non-ETR rejects any write (the driver returns -EPERM).
7. ETR `buf_mode_preferred`: every offered mode except `resrv` (which would
   invalidate reserved crash data) is selectable, `bogus` and modes not offered
   are rejected.
8. `enable_sink`: a non-numeric write is rejected, `--cycles` enable/disable cycles read back.
9. No CoreSight fault in the kernel log and all TMCs still registered.

Every attribute changed is restored on exit, including on HUP/INT/TERM.

## Usage
`./run.sh [--cycles N]`; YAML parameter `CYCLES` (default 5).

## Results
`TMC-Sink-ABI-Validation.res`, evidence under `results/TMC-Sink-ABI-Validation/run-*`.

## SKIP
No CoreSight bus, no TMC with `mgmt/devid`, or not root.
A present attribute that misbehaves FAILs.
