# Ptest_Package_Negative_Validation

Functional error paths of `ptest-runner` with synthetic packages in a temporary
directory (`-d`): a clean ptest (markers, 1 PASS, 1 SKIP, status 0), a failing
ptest (FAIL line, non-zero status, expected-fail matching), a hanging ptest
that the runner timeout must end within a bound, and an unknown package that
must run nothing. It validates the contract the package suites rely on and
needs no ptest package. The hang case only warns if the child is still alive.

## Standalone usage

```sh
cd Runner/suites/System/Ptest_Package_Negative_Validation
./run.sh [--fixture-timeout 3]
cat Ptest_Package_Negative_Validation.res
```

Every YAML parameter maps to the option of the same name and default. The
verdict is the same under LAVA and standalone. Evidence is kept in
`results/` and the decisive lines are printed to the console.

Options: `--fixture-timeout` (s), `--out-dir`.

SKIP: `ptest-runner` absent, or no executable directory for the fixtures.

## Image matrix

| Image | ptest-runner / package ptest | Expectation |
|---|---|---|
| Image that installs `ptest-runner` and `<package>-ptest` (`ptest` distro feature plus the `ptest-pkgs` image feature or the packages listed) | present | run and judge |
| Base and overlay multimedia images (no qcom image installs ptest packages), OSTree/SOTA builds (`ptest` opted out in meta-qcom-distro `conf/distro/include/qcom-distro-sota.inc`) | absent | SKIP naming the missing `ptest-runner` or `/usr/lib/<package>/ptest` |

Packaging of the ptest subpackages beyond the meta-qcom recipes that ship a
`run-ptest` (for example fastrpc, protobuf) was not traced in the
meta-qcom-distro image recipes; the runtime check decides, and the suite
SKIPs only when `ptest-runner` or the package `ptest` directory is absent.
The suite never changes the SELinux mode or remounts `/`; the mode and the
root mount options are printed so a failure caused by an enforcing or
read-only root can be read from the log.
