# checkGPDSPfirmware

Checks that every GPDSP remoteproc instance identified on the DUT uses GPDSP firmware and is running.

## Test procedure

The test searches /sys/class/remoteproc and falls back to /sys/remoteproc when the class path is unavailable. An entry is identified as GPDSP when its remoteproc name or configured firmware contains gpdsp, without regard to letter case.

For each identified entry, the test requires a readable, nonempty firmware attribute containing gpdsp, and a readable state of running. It fails when no GPDSP entry is found, a required attribute is unavailable or invalid, or any identified entry is not running.

## Requirements

The DUT must expose remoteproc information through sysfs. The test requires the testkit Runner directory, including init_env and shared utilities, to remain together.

## Run

From the repository root:

    cd Runner/suites/System/checkGPDSPfirmware
    ./run.sh

The result is written to checkGPDSPfirmware.res in the invocation directory.
