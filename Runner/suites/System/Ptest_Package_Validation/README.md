# Ptest_Package_Validation

Functional sanity of a package's ptest through `ptest-runner`: `ptest-runner -l` must
list the package, `ptest-runner -t TIMEOUT PACKAGE` is run, the `PASS:`, `FAIL:`
and `SKIP:` lines are counted and the `BEGIN:`/`END:` markers are required.
FAIL names listed in `EXPECTED_FAIL` (comma separated, full name or first
word) are logged as known. Two YAMLs select `openssl` and `strace`.

## Standalone usage

```sh
cd Runner/suites/System/Ptest_Package_Validation
./run.sh [--package openssl] [--timeout 1800] [--expected-fail NAMES]
cat Ptest_Package_Validation.res
```

Every YAML parameter maps to the option of the same name and default. The
verdict is the same under LAVA and standalone. Evidence is kept in
`results/` and the decisive lines are printed to the console.

Options: `--package`, `--timeout` (s), `--expected-fail`, `--ptest-root` (default /usr/lib), `--out-dir`.

## Verdicts

- PASS: END marker reached, at least one PASS line, no unexpected FAIL line, runner status 0 (or non-zero only because of expected FAIL lines).
- FAIL: unexpected FAIL line, missing BEGIN/END (timeout or crash), non-zero status without a FAIL line, END with no PASS line, `-l` not listing the package.
- SKIP: `ptest-runner` or `<root>/<package>/ptest` absent.

## Image matrix

| Image | ptest-runner / package ptest | Expectation |
|---|---|---|
| Image that installs `ptest-runner` and `<package>-ptest` (`ptest` distro feature plus the `ptest-pkgs` image feature or the packages listed) | present | run and judge |
| Base and overlay multimedia images (no qcom image installs ptest packages), OSTree/SOTA builds (`ptest` opted out in meta-qcom-distro `conf/distro/include/qcom-distro-sota.inc`) | absent | SKIP naming the missing `ptest-runner` or `/usr/lib/<package>/ptest` |

Packaging: a search of qualcomm-linux/meta-qcom-distro through the source
broker found no recipe or image file that selects `ptest-pkgs` or
`ptest-runner`, so the ptest-enabled image variant is not confirmed. This is an
open gap: dispatch the YAMLs on an image built with the `ptest` distro feature
and `ptest-pkgs`. On an image without them every YAML SKIPs naming the missing
`ptest-runner` or `/usr/lib/<package>/ptest`; the runtime check decides.
The suite never changes the SELinux mode or remounts `/`; the mode and the
root mount options are printed so a failure caused by an enforcing or
read-only root can be read from the log.
