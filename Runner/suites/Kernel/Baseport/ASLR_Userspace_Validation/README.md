# ASLR_Userspace_Validation

Validates userspace address space layout randomization. Kernel image
randomization (KASLR) is covered separately by [kaslr](../kaslr).

## What is checked

- `kernel.randomize_va_space` equals `--expected-level` (default 2). Level 1
  randomizes the stack, mmap base, vDSO and PIE load address, and level 2 also
  randomizes the heap (brk) start, as implemented in `fs/binfmt_elf.c` and
  `mm/util.c`.
- `--samples` fresh executions of the image `cat` each read their own
  `/proc/self/stat` and `/proc/self/maps`. Each sample must come from a
  separate executed process.
- For every region that the level randomizes, the values must not repeat
  (one collision is tolerated) and at least `--min-entropy-bits` address bits
  must vary across the samples:
  - stack: `startstack`
  - vDSO: `[vdso]` mapping
  - shared library: the first `ld`/`lib*.so` mapping, when `cat` is dynamic
  - PIE code: `startcode`, when `cat` is a PIE (ET_DYN) executable
  - heap: `start_brk` less `end_data`, at level 2. The absolute `start_brk`
    of a PIE also moves with the PIE load address, so only the offset shows
    the `arch_randomize_brk()` randomization.
- With at least 16 samples and a known page size, each region must also vary
  in its kernel randomization width less one bit of sampling margin:
  - stack: 26 bits for 64-bit and 19 for 32-bit `cat` on arm64, the
    `randomize_stack_top()` pages plus the `arch_align_stack()` sub-page
    offset. Losing the page-level part leaves only 8 varying bits.
  - heap: the `arch_randomize_brk()` range, 1 GiB (32 MiB for 32-bit `cat`)
    in pages, 18 bits with 4K pages on arm64.
  - shared library, PIE code and, on arm64, vDSO: offsets from the mmap base,
    which the kernel randomizes by `vm.mmap_rnd_bits` page bits
    (`vm.mmap_rnd_compat_bits` for a 32-bit `cat`), less the low bits that
    segment alignment above the page size keeps fixed.

  Other architectures use the mmap rule and `--min-entropy-bits` only.
  `--min-entropy-bits` remains the floor for every region.
- With `--expected-level 0`, every region must be identical across samples.
- Negative control: when `setarch` can run `cat` with `-R`
  (ADDR_NO_RANDOMIZE), three executions must each report every sampled
  region and share one layout.

## Results

- PASS: the policy matches and every applicable region is randomized, and the
  control gives a fixed layout when it can run.
- FAIL: policy mismatch, repeated or low-entropy bases, samples not taken from
  separate processes, or layouts varying or regions missing under
  `setarch -R`.
- SKIP: required image tools are missing.

The test changes no system settings. Evidence, including every sampled
`/proc/self` view and the per-region values, is stored under
`./results/ASLR_Userspace_Validation/run-*`.

## Usage

```sh
./run.sh
./run.sh --samples 32 --min-entropy-bits 12
./run.sh --expected-level 1
```

Yocto, Debian, Ubuntu and CentOS use image-provided tools, including
BusyBox. A static BusyBox `cat` has no PIE or library mapping, so those
regions are reported as not sampled.
