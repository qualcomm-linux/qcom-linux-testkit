# check_ostree_version

Checks the installed OSTree version on the DUT by running ostree --version.

The test passes when the reported version is 2024.x or later. For example,
2024.5 and 2026.7 pass; 2023.8 fails.

## Requirements

- The ostree command must be installed on the DUT.
- The test runs from the TestKit repository so it can source Runner/init_env
  and Runner/utils/functestlib.sh.
- The suite directory must be writable for its result and version log.

## Run

From the suite directory, run:

    ./run.sh