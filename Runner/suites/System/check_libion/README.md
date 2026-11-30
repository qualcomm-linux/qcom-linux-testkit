# check_libion

Checks the runtime dependency metadata of installed `libdmabufheap*` packages.
The test fails when one of those packages declares a dependency whose name
starts with `libion`. Unrelated or leftover `libion*` files elsewhere on the
DUT do not affect the result.

The suite reads the installed package database using `dpkg-query`, `rpm`, or
`opkg`. It does not scan the filesystem and does not install or remove packages.

## Requirements

- The DUT must provide one supported package database: `dpkg-query`, `rpm`, or
  `opkg`.
- The suite directory must be writable for result and diagnostic files.
- Keep `Runner/init_env` and `Runner/utils` with the suite in a testkit checkout.

## Run

From the repository root:

```sh
cd Runner/suites/System/check_libion
./run.sh
```

The LAVA definition is `check_libion.yaml` in this directory. Set the
`LIBDMABUFHEAP_REQUIRED` test parameter to `yes` when the image policy requires
this package. The default is `no`, so an image without the package reports
**SKIP** because this dependency contract does not apply. The same variable can
be set in the environment when running `run.sh` directly.

## Results and diagnostics

- **PASS** means an installed `libdmabufheap*` package was found and its direct
  runtime dependency metadata contains no `libion` dependency.
- **FAIL** means a dependency on `libion` was found, a required package is
  missing, or package metadata could not be queried reliably.
- **SKIP** means no matching package is installed and the package was not
  marked as required.

The result file is `check_libion.res`. Installed matching package names and
dependency metadata are retained in `check_libion.packages.log` and
`check_libion.dependencies.log`; package-query errors are written to
`check_libion.query-errors.log`. The shared test library also captures console
output in a timestamped `*_stdout_*.log` file in the suite directory by default.
