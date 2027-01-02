# Valgrind_Memcheck_Detection_Validation

Functional sanity suite: memcheck must report each defect class of the PRD with its kind and the size of the block that caused it, and stay silent on a control run.

Build requirement: base image (runs unchanged on the overlay image).

## Standalone usage

```sh
cd Runner/suites/System/Valgrind_Memcheck_Detection_Validation
./run.sh [--timeout N]
cat Valgrind_Memcheck_Detection_Validation.res
```

The script needs no LAVA, network or compiler: the workloads are python3 ctypes programs (`Runner/utils/valgrind_workload.py`) run as `valgrind --tool=memcheck --leak-check=full --errors-for-leak-kinds=definite` with `PYTHONMALLOC=malloc`. Every option has a YAML parameter of the same name and default.

## Parameters

| Option | Env / YAML param | Default | Meaning |
|---|---|---|---|
| --timeout | VG_TIMEOUT | 300 | seconds allowed for one valgrind run |

## Cases

| Case | Workload | Expected memcheck report |
|---|---|---|
| control | all test sizes used in bounds and freed | no report mentions a test size |
| leak | malloc(4093), pointer dropped | `4,093 bytes in 1 blocks are definitely lost` |
| invalid_read | read at offset 4091 of a 4091-byte block | `Invalid read` + `0 bytes after a block of size 4091` |
| invalid_write | write at offset 4091 | `Invalid write` + same block |
| double_free | free twice, 4089 bytes | `Invalid free()` + `free'd` block of 4089 |
| mismatched | malloc(4087) then libstdc++ `operator delete` | `Mismatched free() / delete / delete []` |
| struct_overflow | field written past a 4083-byte struct block | `Invalid write of size 4`, 0 bytes after 4083 |
| array_overflow / array_underflow | index N and -1 of a 1021-int array | 0 bytes after / 4 bytes before 4084 |

Each pattern set must match inside a single memcheck error block, so a size mentioned by an unrelated report does not count.

## SKIP conditions

- valgrind not in PATH, or no `lib*/valgrind/memcheck-*` tool file.
- python3 missing.
- libstdc++.so.6 missing (mismatched case only).

## Image applicability

| Image | valgrind | python3 | libstdc++ | Verdict |
|---|---|---|---|---|
| base (qcom-multimedia-image) | shipped (the suite requirement) | shipped | shipped with the C++ runtime | runs |
| overlay (Config 2) | inherits base | inherits base | inherits base | runs |
| debug / RT | inherits base | inherits base | inherits base | not required |

Absent valgrind, memcheck tool or python3 is a SKIP naming the missing file. A
missing libstdc++.so.6 SKIPs only the mismatched-delete case. A shipped
valgrind that does not report a defect is a FAIL. No valgrind recipe or
packagegroup entry was found in meta-qcom or meta-qcom-distro by file-name
search, so the "shipped" cells come from the PRD note only. Until the image
includes valgrind, every suite of this series SKIPs naming the missing binary.

The console log carries the valgrind version, each command line, the workload output, the matched pattern per case and, for a FAIL, the last 60 lines of the memcheck report.

## Distributions

| Distribution | valgrind and python3 |
|---|---|
| Yocto (meta-qcom) | image-managed; nothing is installed at run time |
| Debian, Ubuntu | installed through the shared package provider when missing (`apt:valgrind=valgrind`, `apt:python3=python3` in `Runner/config/pkg_command_map.conf`) |
| CentOS Stream | installed through the shared package provider when missing (`rpm:valgrind=valgrind`, `rpm:python3=python3`) |

Set `CHECK_DEPS_RECOVER=0` to stop the run from installing packages. A tool that is still missing after recovery is a SKIP naming it.
