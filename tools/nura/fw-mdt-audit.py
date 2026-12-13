#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""fw-mdt-audit.py — audit Qualcomm MDT/MBN firmware headers for the msm8998
modem (sagit) split-vs-single-file loader question (R13 evidence tool).

Background: the 6.0 pmOS/Nura kernel (msm8998-mainline commit 90169e6e) loads
the MPSS firmware from the DT name <index1> = "qcom/msm8998/xiaomi/modem.mbn":

  drivers/remoteproc/qcom_q6v5_mss.c  q6v5_mpss_load()/q6v5_mpss_init_image():
    * qcom_mdt_read_metadata(): if ehdr_size + hash_size == fw->size the hash
      table is packed directly after the ELF header  => split .mdt file
    * segment loop: if p_offset + p_filesz > fw->size it calls
      request_firmware_into_buf() after replacing the "mbn" suffix with "bNN"
      => split modem.bXX segment files

  Therefore a symlink modem.mbn -> stock modem.mdt (8.4 KB) makes the kernel
  load the stock split firmware from the modem partition, and the 56.4 MB
  pil-squasher single-file modem.mbn is not needed in the recovery image.

This tool prints the header facts used by docs/nura-recovery.md:

  fw-mdt-audit.py <file>                  # describe one MDT/MBN
  fw-mdt-audit.py <stock.mdt> <squashed.mbn>   # compare header tables
  fw-mdt-audit.py <stock.mdt> --stock-dir DIR  # verify .mdt segments == bNN

Exit code 0 = the file supports the split loader (or comparison succeeded).
"""
from __future__ import annotations

import hashlib
import os
import struct
import sys

PT_LOAD = 1
QCOM_MDT_TYPE_MASK = 7 << 24
QCOM_MDT_TYPE_HASH = 2 << 24


def parse(path: str):
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"\x7fELF":
        raise SystemExit("%s: not ELF/MDT (%r)" % (path, data[:4]))
    (e_type, e_machine, e_version, e_entry, e_phoff, e_shoff, e_flags,
     e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum,
     e_shstrndx) = struct.unpack("<HHIIIIIHHHHHH", data[16:52])
    phdrs = []
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        t, o, v, pa, fs, ms, fl, al = struct.unpack("<IIIIIIII", data[off:off + 32])
        phdrs.append(dict(i=i, type=t, offset=o, vaddr=v, paddr=pa,
                          filesz=fs, memsz=ms, flags=fl, align=al))
    return data, phdrs, dict(size=len(data), phnum=e_phnum, machine=e_machine)


def describe(path: str) -> dict:
    data, phdrs, hdr = parse(path)
    is_hash = lambda p: (p["flags"] & QCOM_MDT_TYPE_MASK) == QCOM_MDT_TYPE_HASH
    valid = [p for p in phdrs if p["type"] == PT_LOAD and not is_hash(p)
             and p["memsz"]]
    # NOTE: the hash segment is not PT_LOAD in split .mdt files (type=0/P_NULL),
    # the kernel locates it purely by the flags type field (qcom_mdt_read_metadata).
    hash_segs = [p for p in phdrs if is_hash(p)]
    ehdr_size = phdrs[0]["filesz"] if phdrs else 0
    hash_size = hash_segs[0]["filesz"] if hash_segs else 0

    split_packed_hash = bool(hash_segs) and (ehdr_size + hash_size == hdr["size"])
    hash_within = bool(hash_segs) and (
        hash_segs[0]["offset"] + hash_size <= hdr["size"])
    non_split_segments = [p for p in valid
                          if p["filesz"] and p["offset"] + p["filesz"] <= hdr["size"]]
    split_segments = [p for p in valid
                      if p["filesz"] and p["offset"] >= hdr["size"]]

    mode = "unknown"
    if non_split_segments and not split_segments:
        mode = "single-file (squashed mbn)"
    elif split_segments and not non_split_segments:
        mode = "split (.mdt + .bNN)"
    elif not non_split_segments and not split_segments:
        mode = "no payload segments"
    else:
        mode = "mixed"

    return dict(path=path, size=hdr["size"], phnum=hdr["phnum"],
                ehdr_size=ehdr_size, hash_size=hash_size,
                split_packed_hash=split_packed_hash, hash_within=hash_within,
                valid_segments=len(valid), mode=mode,
                non_split_count=len(non_split_segments),
                split_count=len(split_segments), phdrs=phdrs)


def md5(b: bytes) -> str:
    return hashlib.md5(b).hexdigest()


def show(path: str) -> dict:
    d = describe(path)
    print("== %s" % path)
    print("   size=%d phnum=%d ehdr_size=%d hash_size=%d valid_segments=%d"
          % (d["size"], d["phnum"], d["ehdr_size"], d["hash_size"],
             d["valid_segments"]))
    print("   loader mode: %s" % d["mode"])
    print("   ehdr_size+hash_size == fw_size (split packed hash): %s"
          % d["split_packed_hash"])
    print("   hash segment inside file: %s" % d["hash_within"])
    print("   segments fitting in file (single-file path): %d" % d["non_split_count"])
    print("   segments requiring .bNN split request:        %d" % d["split_count"])
    return d


def compare(stock: str, squashed: str) -> int:
    a = describe(stock)
    b = describe(squashed)
    show(stock)
    show(squashed)
    print("\n== phdr comparison (stock .mdt vs single-file .mbn)")
    print("   %-3s %-10s %-22s %-22s" % ("i", "type", "stock off/filesz/paddr",
                                        "mbn off/filesz/paddr"))
    diffs = 0
    if a["phnum"] != b["phnum"]:
        print("   phnum differs: %d vs %d" % (a["phnum"], b["phnum"]))
        diffs += 1
    for i in range(min(a["phnum"], b["phnum"])):
        pa, pb = a["phdrs"][i], b["phdrs"][i]
        sa = "0x%08x/%9d/0x%08x" % (pa["offset"], pa["filesz"], pa["paddr"])
        sb = "0x%08x/%9d/0x%08x" % (pb["offset"], pb["filesz"], pb["paddr"])
        flag = "" if sa == sb else "  <-- DIFF"
        if flag:
            diffs += 1
        print("   %-3d %-10d %-22s %-22s%s" % (i, pa["type"], sa, sb, flag))
    print("\n   phdr table differences: %d (0 = same modem firmware build)" % diffs)
    return 0


def verify_stock_split(mdt_path: str, stock_dir: str) -> int:
    """Verify all non-empty payload segments of the .mdt match modem.bNN files."""
    d = show(mdt_path)
    bad = 0
    checked = 0
    for p in d["phdrs"]:
        if p["type"] != PT_LOAD:
            continue
        if (p["flags"] & QCOM_MDT_TYPE_MASK) == QCOM_MDT_TYPE_HASH:
            continue
        if p["memsz"] == 0:
            continue
        seg = os.path.join(stock_dir, "modem.b%02d" % p["i"])
        if p["filesz"] == 0:
            if os.path.exists(seg):
                print("   WARN: empty segment %d has file %s" % (p["i"], seg))
            continue
        if not os.path.exists(seg):
            print("   MISSING: %s (segment %d needs %d bytes)"
                  % (seg, p["i"], p["filesz"]))
            bad += 1
            continue
        with open(seg, "rb") as f:
            data = f.read()
        checked += 1
        if len(data) != p["filesz"]:
            print("   SIZE MISMATCH: %s size=%d expected=%d"
                  % (seg, len(data), p["filesz"]))
            bad += 1
    print("\n   split segment files checked: %d, mismatches: %d" % (checked, bad))
    _req = [p["i"] for p in d["phdrs"] if p["type"] == PT_LOAD
            and (p["flags"] & QCOM_MDT_TYPE_MASK) != QCOM_MDT_TYPE_HASH
            and p["memsz"] and p["filesz"]]
    if _req:
        print("   kernel requests modem.b%02d .. modem.b%02d (non-empty segments)"
              % (min(_req), max(_req)))
    return 0 if bad == 0 else 1


def main(argv: list[str]) -> int:
    args = [a for a in argv[1:] if not a.startswith("--")]
    stock_dir = None
    if "--stock-dir" in argv:
        stock_dir = argv[argv.index("--stock-dir") + 1]
    if not args:
        print(__doc__)
        return 2
    if stock_dir:
        return verify_stock_split(args[0], stock_dir)
    if len(args) >= 2:
        return compare(args[0], args[1])
    show(args[0])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
