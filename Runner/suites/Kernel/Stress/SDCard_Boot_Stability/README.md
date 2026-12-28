# SDCard_Boot_Stability

Base build. Read-only stability of the SD card: repeated read-back of the boot area against a baseline checksum, card still listed, no fd or memory growth, no new mmc kernel fault.

## Standalone usage

```sh
./run.sh
```

Options mirror the YAML params with the same defaults (see `./run.sh --help`). Read-only, base build (util-linux/coreutils tools).
SKIP: no SD card, only the boot disk is an SD card, tool missing, card too small.
Related: SDCard_Boot_Validation (destructive boot flow), SDCard_Boot_Detect_Validation.
