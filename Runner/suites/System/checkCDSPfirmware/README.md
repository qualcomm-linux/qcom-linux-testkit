# checkCDSPfirmware

Checks that every CDSP remoteproc instance identified on the DUT uses CDSP firmware and is running.

## Test procedure

The test searches /sys/class/remoteproc and falls back to /sys/remoteproc when the class path is unavailable. An entry is identified as CDSP when its remoteproc name or configured firmware contains cdsp, without regard to letter case.

For each identified entry, the test requires a readable, nonempty firmware attribute containing cdsp, and a readable state of running. It fails when no CDSP entry is found, a required attribute is unavailable or invalid, or any identified entry is not running.

## Requirements

The DUT must expose remoteproc information through sysfs. The test requires the testkit Runner directory, including init_env and shared utilities, to remain together.

## Run

From the repository root:

    cd Runner/suites/System/checkCDSPfirmware
    ./run.sh

The result is written to checkCDSPfirmware.res in the invocation directory.
