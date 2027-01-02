# Valgrind_Memcheck_Leak_Kind_Validation

Functional suite for how memcheck classifies leaks and which kinds turn into errors and an exit code. Error counts are compared with the control run of the same python3 and valgrind, so errors that the interpreter itself triggers do not matter.

Build requirement: base image (runs unchanged on the overlay image).

## Standalone usage

```sh
cd Runner/suites/System/Valgrind_Memcheck_Leak_Kind_Validation
./run.sh [--timeout N]
cat Valgrind_Memcheck_Leak_Kind_Validation.res
```

The script needs no LAVA, network or compiler: the workloads are python3 ctypes programs (`Runner/utils/valgrind_workload.py`) run as `valgrind --tool=memcheck --leak-check=full --errors-for-leak-kinds=definite` with `PYTHONMALLOC=malloc`. Every option has a YAML parameter of the same name and default.

## Parameters

| Option | Env / YAML param | Default | Meaning |
|---|---|---|---|
| --timeout | VG_TIMEOUT | 300 | seconds allowed for one valgrind run |

## Cases

| Case | Workload | Assertion |
|---|---|---|
| leak_definite | 4093-byte block dropped | definitely lost record, more errors than control, exit 99 |
| leak_kinds_none | same, `--errors-for-leak-kinds=none` | record listed, error count equals control |
| leak_reachable | 4079-byte block whose start pointer is kept in an anonymous mmap page (a leak-check root that does not depend on the python object layout), `--show-leak-kinds=all` | `still reachable`, not lost, no extra error |
| leak_indirect | 4073-byte block holding the pointer of a 4057-byte block | definitely lost + indirectly lost |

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
valgrind that does not report a defect is a FAIL. The packaging lines were not
re-verified against meta-qcom-distro here: confirm before relying on the
matrix (open item in the PR).

The console log carries the valgrind version, each command line, the workload output, the matched pattern per case and, for a FAIL, the last 60 lines of the memcheck report.

## Distributions

| Distribution | valgrind and python3 |
|---|---|
| Yocto (meta-qcom) | image-managed; nothing is installed at run time |
| Debian, Ubuntu | installed through the shared package provider when missing (`apt:valgrind=valgrind`, `apt:python3=python3` in `Runner/config/pkg_command_map.conf`) |
| CentOS Stream | installed through the shared package provider when missing (`rpm:valgrind=valgrind`, `rpm:python3=python3`) |

Set `CHECK_DEPS_RECOVER=0` to stop the run from installing packages. A tool that is still missing after recovery is a SKIP naming it.
