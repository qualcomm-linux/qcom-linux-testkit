#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Extract the kernel (.linux section) of a unified kernel image (UKI).

usage: kvm_uki_extract.py <uki.efi> <output>
Exit 0 and write the arm64 Image (gzip payloads are decompressed) to <output>;
exit 1 with a reason on stderr when the file is not a UKI or has no kernel.
"""
import gzip
import struct
import sys


def extract(path):
    with open(path, "rb") as fh:
        data = fh.read()
    if data[:2] != b"MZ" or len(data) < 0x40:
        raise ValueError("not a PE/EFI image")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        raise ValueError("missing PE signature")
    nsec = struct.unpack_from("<H", data, pe + 6)[0]
    optsz = struct.unpack_from("<H", data, pe + 20)[0]
    off = pe + 24 + optsz
    for i in range(nsec):
        ent = off + 40 * i
        name = data[ent:ent + 8].rstrip(b"\0")
        vsize, _vaddr, rsize, rptr = struct.unpack_from("<IIII", data, ent + 8)
        if name == b".linux":
            size = min(vsize, rsize) if vsize else rsize
            return data[rptr:rptr + size]
    raise ValueError("no .linux section (not a UKI)")


def main(argv):
    if len(argv) != 3:
        sys.stderr.write(__doc__)
        return 2
    try:
        blob = extract(argv[1])
        if blob[:2] == b"\x1f\x8b":
            blob = gzip.decompress(blob)
        if len(blob) < 64:
            raise ValueError("kernel section is empty")
    except (OSError, ValueError, EOFError, struct.error) as exc:
        sys.stderr.write("kvm_uki_extract: %s: %s\n" % (argv[1], exc))
        return 1
    with open(argv[2], "wb") as out:
        out.write(blob)
    print("kvm_uki_extract: %s -> %s (%d bytes, arm64 magic %s)" % (
        argv[1], argv[2], len(blob), "yes" if blob[56:60] == b"ARMd" else "no"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
