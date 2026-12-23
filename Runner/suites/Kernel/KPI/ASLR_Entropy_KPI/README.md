# ASLR_Entropy_KPI

KPI for userspace address space layout randomization. The policy and basic
randomization checks are in [ASLR_Userspace_Validation](../../Baseport/ASLR_Userspace_Validation).

## What is measured

`--launches` fresh executions of the image `cat` read their own
`/proc/self/stat` and `/proc/self/maps`. For each region:

| Region | Value | Kernel width on arm64 |
| --- | --- | --- |
| stack | `startstack` | 26 bits (19 compat): `STACK_RND_MASK` pages plus `arch_align_stack()` |
| mmap | lowest shared object mapping | `vm.mmap_rnd_bits`, less the object's `p_align` bits above the page size |
| vdso | `[vdso]` mapping | `vm.mmap_rnd_bits` |
| pie | `start_code` of a PIE `cat` | `vm.mmap_rnd_bits`, less the `PT_LOAD` `p_align` bits |
| brk | `start_brk - end_data`, level 2 only | 30 bits less the page shift (25 compat): `randomize_page(brk, SZ_1G)` |

The widths follow `mm/util.c`, `fs/binfmt_elf.c` and
`arch/arm64/include/asm/elf.h`. With 4K pages and 48 or 52-bit VA, the arm64
default `CONFIG_ARCH_MMAP_RND_BITS` is 28. The running `vm.mmap_rnd_bits` is
used.

Per region the test reports distinct values, varying bits, the bit entropy
(sum of the binary entropy of each bit position), repeated pairs and the
collision entropy. It requires:

- at least the kernel width in varying bits,
- a bit entropy no lower than a uniform source of that width gives for this
  sample count (catches biased bits),
- no more repeated pairs than such a source allows with probability 1e-6,
- each optional `--goal-<region>-bits` goal.

Other architectures have no width model and need 8 varying bits. A
`randomize_va_space` of 0 fails.

The KPI table is printed and saved as `kpi.tsv` under
`./results/ASLR_Entropy_KPI/run-*`, with every sample.

## Usage

```sh
./run.sh
./run.sh --launches 2048 --goal-stack-bits 24 --goal-mmap-bits 22
```

A static BusyBox `cat` has no PIE or shared object mapping, so those regions
are not measured.
