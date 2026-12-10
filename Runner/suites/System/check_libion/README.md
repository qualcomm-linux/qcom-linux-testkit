# check_libion

Checks the runtime dependency metadata of installed `libdmabufheap*` packages.
The test fails when one of those packages declares a dependency whose name
starts with `libion`. Unrelated or leftover `libion*` files elsewhere on the
DUT do not affect the result.

The suite reads the installed package database using `dpkg-query`, `rpm`, or
`opkg` when one is available. If package-management tools are absent, the
optional default reports **SKIP**; setting `LIBDMABUFHEAP_REQUIRED=yes` makes
that condition **FAIL**. The suite does not scan the filesystem and does not
install or remove packages.

## Requirements

- When package-management tools are available, one supported database tool is
  used: `dpkg-query`, `rpm`, or `opkg`.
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

The opkg dependency parser has a regression fixture for version epochs. Run
`sh ./tests/test_opkg_dependency_parser.sh` from this suite directory to verify
that a dependency such as `2:2.40` does not hide a following `libion` entry.

## Results and diagnostics

- **PASS** means an installed `libdmabufheap*` package was found and its direct
  runtime dependency metadata contains no `libion` dependency.
- **FAIL** means a dependency on `libion` was found, a required package or
  package database is missing, or an available package query failed.
- **SKIP** means the package is optional and either no matching package is
  installed or package-management tools are unavailable.

The result file is `check_libion.res`. Installed matching package names and
dependency metadata are retained in `check_libion.packages.log` and
`check_libion.dependencies.log`; package-query errors are written to
`check_libion.query-errors.log`. The shared test library also captures console
output in a timestamped `*_stdout_*.log` file in the suite directory by default.
