# check_openmp_lib

Checks for the GNU OpenMP runtime library on the DUT. The test runs locally on the DUT.

## What this test checks

The test resolves `libgomp.so.1` through the loader cache first, then searches
standard, multiarch, and image-specific library directories. The fallback
search preserves the Yocto `/usr/lib` layout and includes `/opt/qcom/lib`:

```text
/usr/lib/libgomp.so.1
/opt/qcom/lib/libgomp.so.1
```

The unversioned `libgomp.so` linker symlink is commonly supplied by development
packages and is not required when the versioned runtime library is present.

## Result semantics

- **PASS** when `libgomp.so.1` resolves to a readable regular file.
- **FAIL** when the runtime remains unavailable after configured package recovery.

## Output

The test writes `check_openmp_lib.res` in its invocation directory. Diagnostic
artifacts are stored under a unique directory in `results/check_openmp_lib/`.
