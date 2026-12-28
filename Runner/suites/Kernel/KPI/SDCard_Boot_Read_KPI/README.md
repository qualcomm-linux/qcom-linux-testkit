# SDCard_Boot_Read_KPI

Base build. Read-only KPI of the SD card sequential read throughput (dd bs=1M, cache flushed): warm-up, SAMPLES timed reads, min/median/max MiB/s in a table; optional MIN_MBPS goal.

## Standalone usage

```sh
./run.sh
```

Options mirror the YAML params with the same defaults (see `./run.sh --help`). Read-only, base build (util-linux/coreutils tools).
SKIP: no SD card, only the boot disk is an SD card, tool missing, card too small.
Related: SDCard_Boot_Validation (destructive boot flow), SDCard_Boot_Detect_Validation.
