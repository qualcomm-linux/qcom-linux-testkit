#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Build an uncompressed newc initramfs from a directory.

usage: kvm_initramfs.py <root> <output> [--elf <path-inside-root>]...

Each --elf names a dynamically linked executable already copied into <root>
(for example /bin/busybox). Its program interpreter (PT_INTERP) and the
DT_NEEDED libraries, recursively, are copied from the host into <root> at the
same paths, with /etc/ld.so.cache when the host has one. Host directory
symlinks on the way (/lib -> usr/lib on a usrmerge host) are recreated, so the
loader finds each library at the path its search list and cache name. When
<root>/dev exists, a /dev/console node (5:1) is added so init's output and
loader errors reach the guest console. No ldd, cpio or gzip
is needed: images built from a BusyBox without the cpio -o applet option, or
without ldd, still get a bootable archive. The archive is left uncompressed,
which every kernel with initramfs support can unpack whatever its
CONFIG_RD_* decompressors are.

Exit 0 and print one summary line (members, bytes, libraries added); exit 1
with a reason on stderr when an ELF dependency cannot be found or the archive
cannot be written.
"""
import glob
import os
import shutil
import stat
import struct
import sys

PT_INTERP = 3
PT_DYNAMIC = 2
DT_NEEDED = 1
DT_STRTAB = 5
LIB_DIRS = ["/lib", "/usr/lib", "/lib64", "/usr/lib64",
            "/lib/aarch64-linux-gnu", "/usr/lib/aarch64-linux-gnu"]


def ld_conf_dirs(path="/etc/ld.so.conf", seen=None):
    """Library directories listed in ld.so.conf and its include files."""
    seen = set() if seen is None else seen
    if path in seen or not os.path.isfile(path):
        return []
    seen.add(path)
    found = []
    with open(path, "r", errors="replace") as fh:
        for line in fh:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            if line.startswith("include "):
                pattern = line.split(None, 1)[1]
                base = os.path.dirname(path)
                if not os.path.isabs(pattern):
                    pattern = os.path.join(base, pattern)
                for inc in sorted(glob.glob(pattern)):
                    found += ld_conf_dirs(inc, seen)
            elif line.startswith("/"):
                found.append(line)
    return found


def elf_deps(path):
    """(interpreter or None, [DT_NEEDED names]) of an ELF file, (None, []) for a non-ELF file."""
    with open(path, "rb") as fh:
        data = fh.read()
    if data[:4] != b"\x7fELF":
        return None, []
    is64 = data[4] == 2
    end = "<" if data[5] == 1 else ">"
    if is64:
        phoff, = struct.unpack_from(end + "Q", data, 0x20)
        phentsize, phnum = struct.unpack_from(end + "HH", data, 0x36)
    else:
        phoff, = struct.unpack_from(end + "I", data, 0x1C)
        phentsize, phnum = struct.unpack_from(end + "HH", data, 0x2A)
    loads, interp, dynamic = [], None, None
    for i in range(phnum):
        ent = phoff + i * phentsize
        if is64:
            p_type, _flags, p_offset, p_vaddr, _paddr, p_filesz = struct.unpack_from(end + "IIQQQQ", data, ent)
        else:
            p_type, p_offset, p_vaddr, _paddr, p_filesz = struct.unpack_from(end + "IIIII", data, ent)
        if p_type == PT_INTERP:
            interp = data[p_offset:p_offset + p_filesz].rstrip(b"\0").decode()
        elif p_type == PT_DYNAMIC:
            dynamic = (p_offset, p_filesz)
        elif p_type == 1:  # PT_LOAD: maps DT_STRTAB's address to a file offset
            loads.append((p_vaddr, p_offset, p_filesz))
    if not dynamic:
        return interp, []
    entsize = 16 if is64 else 8
    fmt = end + ("qQ" if is64 else "iI")
    needed, strtab = [], None
    for off in range(dynamic[0], dynamic[0] + dynamic[1], entsize):
        tag, val = struct.unpack_from(fmt, data, off)
        if tag == 0:
            break
        if tag == DT_NEEDED:
            needed.append(val)
        elif tag == DT_STRTAB:
            strtab = val
    if strtab is None:
        return interp, []
    base = next((o + strtab - v for v, o, s in loads if v <= strtab < v + s), None)
    if base is None:
        raise ValueError("%s: DT_STRTAB outside the loaded segments" % path)
    names = []
    for val in needed:
        stop = data.index(b"\0", base + val)
        names.append(data[base + val:stop].decode())
    return interp, names


def elf_arch(path):
    """(class, byte order, e_machine) of an ELF file, None for anything else."""
    try:
        with open(path, "rb") as fh:
            head = fh.read(20)
    except OSError:
        return None
    if len(head) < 20 or head[:4] != b"\x7fELF":
        return None
    machine, = struct.unpack_from("<H" if head[5] == 1 else ">H", head, 18)
    return head[4], head[5], machine


def mirror_dir(root, host_dir, depth=0):
    """Create host_dir inside root, recreating each host directory symlink on the way.

    A usrmerge host has /lib -> usr/lib: its loader (PT_INTERP /usr/lib/ld-linux-*.so.1),
    ld.so.cache and default search path all name /usr/lib, so a library found as /lib/libc.so.6
    must be reachable there in the guest as well. Links are made relative so that they resolve
    inside root, never on the host.
    """
    if depth > 8:
        raise ValueError("%s: too many directory symlinks" % host_dir)
    parts = [p for p in host_dir.split("/") if p]
    cur = ""
    for i, part in enumerate(parts):
        cur += "/" + part
        dest = os.path.join(root, cur.lstrip("/"))
        if os.path.islink(cur):
            real = os.path.realpath(cur)
            if not os.path.lexists(dest):
                os.symlink(os.path.relpath(real, os.path.dirname(cur)), dest)
            rest = "/".join(parts[i + 1:])
            mirror_dir(root, os.path.join(real, rest) if rest else real, depth + 1)
            return
        if not os.path.lexists(dest):
            os.mkdir(dest)


def copy_in(root, host_path):
    """Copy host_path (symlinks followed) into root at its host path and at its resolved path."""
    host_dir = os.path.dirname(host_path)
    mirror_dir(root, host_dir)
    added = False
    real_path = os.path.join(os.path.realpath(host_dir), os.path.basename(host_path))
    for path in dict.fromkeys((host_path, real_path)):
        dest = os.path.join(root, path.lstrip("/"))
        if os.path.exists(dest):
            continue
        mirror_dir(root, os.path.dirname(path))
        shutil.copy2(os.path.realpath(host_path), dest)
        added = True
    return added


def add_elf_deps(root, elf, dirs):
    """Copy the interpreter and the DT_NEEDED closure of root/elf. Returns the host paths added."""
    added, queue, done = [], [os.path.join(root, elf.lstrip("/"))], set()
    while queue:
        item = queue.pop()
        if item in done:
            continue
        done.add(item)
        interp, needed = elf_deps(item)
        arch = elf_arch(item)
        wanted = [interp] if interp else []
        for name in needed:
            if "/" in name:
                wanted.append(name)
                continue
            # Multilib hosts list other-architecture directories in ld.so.conf: take the first
            # library of the same ELF class, byte order and machine, as the dynamic loader does.
            hit = next((os.path.join(d, name) for d in dirs if os.path.isfile(os.path.join(d, name)) and
                        elf_arch(os.path.join(d, name)) == arch), None)
            if hit is None:
                raise ValueError("%s needs %s, not found for its architecture in %s" % (item, name, " ".join(dirs)))
            wanted.append(hit)
        for host in wanted:
            if not os.path.isfile(host):
                raise ValueError("%s needs %s, which the host does not have" % (item, host))
            if copy_in(root, host):
                added.append(host)
            queue.append(os.path.join(root, host.lstrip("/")))
    return added


def newc_entry(name, mode, size, ino, nlink=1, rdev=(0, 0)):
    fields = (ino, mode, 0, 0, nlink, 0, size, 0, 0, rdev[0], rdev[1], len(name) + 1, 0)
    head = b"070701" + b"".join(b"%08X" % f for f in fields)
    blob = head + name.encode() + b"\0"
    return blob + b"\0" * (-len(blob) % 4)


def write_archive(root, output):
    """Write root as a newc archive. Returns (members, bytes)."""
    members, ino = 0, 1
    with open(output, "wb") as out:
        for top, dirs, files in os.walk(root):
            dirs.sort()
            for name in sorted(dirs) + sorted(files):
                full = os.path.join(top, name)
                rel = os.path.relpath(full, root)
                st = os.lstat(full)
                if stat.S_ISLNK(st.st_mode):
                    body = os.readlink(full).encode()
                elif stat.S_ISREG(st.st_mode):
                    with open(full, "rb") as fh:
                        body = fh.read()
                elif stat.S_ISDIR(st.st_mode):
                    body = b""
                else:
                    continue
                out.write(newc_entry(rel, st.st_mode, len(body), ino))
                out.write(body + b"\0" * (-len(body) % 4))
                members += 1
                ino += 1
        # The kernel opens /dev/console for init's stdin, stdout and stderr before init runs:
        # without the node, init and the dynamic loader run with no console and their errors
        # (an applet or a library not found) never reach the guest log.
        if os.path.isdir(os.path.join(root, "dev")) and not os.path.lexists(os.path.join(root, "dev", "console")):
            out.write(newc_entry("dev/console", stat.S_IFCHR | 0o600, 0, ino, rdev=(5, 1)))
            members += 1
            ino += 1
        out.write(newc_entry("TRAILER!!!", 0, 0, 0, nlink=1))
        size = out.tell()
    return members, size


def main(argv):
    args = argv[1:]
    if len(args) < 2 or (len(args) - 2) % 2:
        sys.stderr.write(__doc__)
        return 2
    root, output, rest = args[0], args[1], args[2:]
    elfs = [rest[i + 1] for i in range(0, len(rest), 2) if rest[i] == "--elf"]
    if len(elfs) * 2 != len(rest):
        sys.stderr.write(__doc__)
        return 2
    dirs = []
    for d in LIB_DIRS + ld_conf_dirs():
        if d not in dirs and os.path.isdir(d):
            dirs.append(d)
    try:
        added = []
        for elf in elfs:
            added += add_elf_deps(root, elf, dirs)
        if added and os.path.isfile("/etc/ld.so.cache"):
            copy_in(root, "/etc/ld.so.cache")
        members, size = write_archive(root, output)
    except (OSError, ValueError, struct.error) as exc:
        sys.stderr.write("kvm_initramfs: %s\n" % exc)
        return 1
    print("kvm_initramfs: %s members=%d bytes=%d libraries=%s" % (
        output, members, size, ",".join(added) if added else "none (static)"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
