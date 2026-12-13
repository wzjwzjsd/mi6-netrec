#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check-rootfs.py — static ELF dependency/architecture audit for the netrec
initramfs rootfs (host side, pure stdlib; no qemu/root needed).

Checks every ELF file in the staged rootfs:
  * class/machine is AArch64 (EM_AARCH64 = 0xB7) — catches accidental x86 blobs
  * PT_INTERP (if any) exists inside the rootfs
  * every DT_NEEDED shared object is present inside the rootfs
    (root/lib, root/usr/lib, recursively; symlink chains must resolve inside)

Exit code 0 = clean, 1 = problems found.  Used by tools/out/build-nura-recovery.sh
as a hard gate before the cpio is created.

Usage: check-rootfs.py <rootfs-dir> [--json]
"""
from __future__ import annotations

import json
import os
import struct
import sys

ET_EXEC = 2
ET_DYN = 3
EM_AARCH64 = 0xB7
PT_LOAD = 1
PT_DYNAMIC = 2
PT_INTERP = 3
DT_NEEDED = 1
DT_STRTAB = 5
DT_STRSZ = 10


class ElfError(Exception):
    pass


def _u16(b: bytes, off: int) -> int:
    return struct.unpack_from("<H", b, off)[0]


def _u32(b: bytes, off: int) -> int:
    return struct.unpack_from("<I", b, off)[0]


def _u64(b: bytes, off: int) -> int:
    return struct.unpack_from("<Q", b, off)[0]


def parse_elf(data: bytes) -> dict:
    if data[:4] != b"\x7fELF":
        raise ElfError("not ELF")
    ei_class = data[4]
    ei_data = data[5]
    if ei_data != 1:
        raise ElfError("not little-endian")
    if ei_class == 2:  # 64-bit
        e_type = _u16(data, 16)
        e_machine = _u16(data, 18)
        e_phoff = _u64(data, 32)
        e_phentsize = _u16(data, 54)
        e_phnum = _u16(data, 56)
    elif ei_class == 1:  # 32-bit
        e_type = _u16(data, 16)
        e_machine = _u16(data, 18)
        e_phoff = _u32(data, 28)
        e_phentsize = _u16(data, 42)
        e_phnum = _u16(data, 44)
    else:
        raise ElfError("bad EI_CLASS %d" % ei_class)

    phdrs = []
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        if ei_class == 2:
            p_type = _u32(data, off)
            p_offset = _u64(data, off + 8)
            p_vaddr = _u64(data, off + 16)
            p_filesz = _u64(data, off + 32)
            p_memsz = _u64(data, off + 40)
        else:
            p_type = _u32(data, off)
            p_offset = _u32(data, off + 4)
            p_vaddr = _u32(data, off + 8)
            p_filesz = _u32(data, off + 16)
            p_memsz = _u32(data, off + 20)
        phdrs.append(dict(type=p_type, offset=p_offset, vaddr=p_vaddr,
                          filesz=p_filesz, memsz=p_memsz))

    interp = None
    needed = []
    strtab_vaddr = None
    strtab_size = 0
    dynamic = None
    for ph in phdrs:
        if ph["type"] == PT_INTERP and ph["filesz"]:
            interp = data[ph["offset"]:ph["offset"] + ph["filesz"]].split(b"\0")[0].decode(
                "utf-8", "replace")
        if ph["type"] == PT_DYNAMIC and ph["filesz"]:
            dynamic = ph

    if dynamic is not None:
        entsize = 16 if ei_class == 2 else 8
        fmt = "<qQ" if ei_class == 2 else "<iI"
        off = dynamic["offset"]
        end = off + dynamic["filesz"]
        tagvals = []
        while off + entsize <= end:
            tag, val = struct.unpack_from(fmt, data, off)
            if tag == 0:
                break
            tagvals.append((tag, val))
            off += entsize

        for tag, val in tagvals:
            if tag == DT_STRTAB:
                strtab_vaddr = val
            elif tag == DT_STRSZ:
                strtab_size = val

        def vaddr_to_off(vaddr: int) -> int | None:
            for ph in phdrs:
                if ph["type"] != PT_LOAD:
                    continue
                if ph["vaddr"] <= vaddr < ph["vaddr"] + ph["filesz"]:
                    return ph["offset"] + (vaddr - ph["vaddr"])
            return None

        if strtab_vaddr is not None:
            stroff = vaddr_to_off(strtab_vaddr)
            if stroff is None:
                raise ElfError("DT_STRTAB not mapped by any PT_LOAD")
            strtab = data[stroff:stroff + strtab_size]
            for tag, val in tagvals:
                if tag == DT_NEEDED:
                    name = strtab[val:].split(b"\0")[0].decode("utf-8", "replace")
                    needed.append(name)

    return dict(ei_class=ei_class, e_type=e_type, e_machine=e_machine,
                phnum=e_phnum, interp=interp, needed=needed,
                has_dynamic=dynamic is not None)


def find_in_rootfs(root: str, link_path: str) -> bool:
    """Resolve an absolute runtime path (e.g. /lib/x.so.1) inside the rootfs."""
    rel = link_path.lstrip("/")
    cur = os.path.join(root, rel)
    seen = set()
    for _ in range(16):
        if os.path.islink(cur):
            if cur in seen:
                return False
            seen.add(cur)
            tgt = os.readlink(cur)
            if tgt.startswith("/"):
                cur = os.path.join(root, tgt.lstrip("/"))
            else:
                cur = os.path.normpath(os.path.join(os.path.dirname(cur), tgt))
            continue
        return os.path.exists(cur)
    return False


def lib_search_dirs(root: str) -> list[str]:
    out = [os.path.join(root, "lib"), os.path.join(root, "usr/lib")]
    return out


def find_lib(root: str, soname: str) -> str | None:
    for d in lib_search_dirs(root):
        cand = os.path.join(d, soname)
        if find_in_rootfs(root, "/" + os.path.relpath(cand, root)):
            return os.path.relpath(cand, root)
    # recursive search (some libs live in /usr/lib/<pkg>/..., e.g. ssl engines)
    for d in lib_search_dirs(root):
        for dirpath, _dirnames, filenames in os.walk(d):
            if soname in filenames:
                p = os.path.join(dirpath, soname)
                if find_in_rootfs(root, "/" + os.path.relpath(p, root)):
                    return os.path.relpath(p, root)
    return None


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__.strip().splitlines()[0])
        print("usage: check-rootfs.py <rootfs-dir> [--json]")
        return 2
    root = argv[1]
    as_json = "--json" in argv[2:]
    if not os.path.isdir(root):
        print("error: %s is not a directory" % root)
        return 2

    # Only audit executable/library trees.  /lib/firmware contains Qualcomm
    # firmware "ELF" files (e_machine 0xA4 = Hexagon) which are data, not
    # host binaries; /lib/modules holds .ko.xz (xz, not ELF).
    scan_prefixes = ("/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/",
                     "/lib/", "/usr/lib/")
    skip_prefixes = ("/lib/firmware/", "/lib/modules/")

    problems: list[str] = []
    elfs = 0
    static_bins = 0
    dyn = 0
    per_file: list[dict] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for fn in sorted(filenames):
            path = os.path.join(dirpath, fn)
            rel = "/" + os.path.relpath(path, root)
            if not rel.startswith(scan_prefixes) or rel.startswith(skip_prefixes):
                continue
            try:
                with open(path, "rb") as f:
                    head = f.read(64)
                    if head[:4] != b"\x7fELF":
                        continue
                    f.seek(0)
                    data = f.read()
            except OSError:
                continue
            elfs += 1
            try:
                info = parse_elf(data)
            except ElfError as exc:
                problems.append("%s: ELF parse error: %s" % (rel, exc))
                continue
            per_file.append({"path": rel, **{k: v for k, v in info.items()}})
            if info["e_machine"] != EM_AARCH64:
                problems.append("%s: e_machine=0x%x (expected 0xB7 AArch64)"
                                % (rel, info["e_machine"]))
            if info["e_type"] not in (ET_EXEC, ET_DYN):
                problems.append("%s: e_type=%d (expected ET_EXEC/ET_DYN)"
                                % (rel, info["e_type"]))
            if info["interp"]:
                dyn += 1
                if not find_in_rootfs(root, info["interp"]):
                    problems.append("%s: interpreter %s missing"
                                    % (rel, info["interp"]))
            else:
                static_bins += 1
            for so in info["needed"]:
                if find_lib(root, so) is None:
                    problems.append("%s: DT_NEEDED %s missing" % (rel, so))

    result = dict(root=root, elf_count=elfs, dynamic=dyn, static=static_bins,
                  problems=problems)
    if as_json:
        print(json.dumps(result, indent=2))
    else:
        print("check-rootfs: %d ELF files (%d dynamic, %d static), %d problem(s)"
              % (elfs, dyn, static_bins, len(problems)))
        for p in problems:
            print("  PROBLEM: %s" % p)
        if not problems:
            print("check-rootfs: OK")
    return 0 if not problems else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
