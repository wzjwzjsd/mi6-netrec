#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""cpio "newc" (070701) / "crc" (070702) archive reader/writer, pure Python.

Android ramdisks are cpio newc archives (usually gzip/lz4/xz compressed as a
whole).  This module reads such an archive into memory, allows in-place
modification while preserving every attribute the format carries (mode,
uid/gid, nlink/inode hardlinks, mtime, device numbers, symlink targets,
entry order, padding and the exact trailer bytes), and serialises it again.

Byte-for-byte round-trip:
    data = open('ramdisk.cpio','rb').read()
    arc  = CpioArchive.parse(data)
    assert arc.to_bytes() == data

CLI:
    python3 cpio_newc.py list ramdisk.cpio [--long]
    python3 cpio_newc.py extract ramdisk.cpio -C OUTDIR
    python3 cpio_newc.py create -C SRCDIR -o ramdisk.cpio
    # .gz/.xz/.lz4 input is transparently decompressed (and only listed)
"""

from __future__ import annotations

import argparse
import fnmatch
import os
import stat as statmod
import sys
from dataclasses import dataclass, field, replace
from typing import Dict, Iterable, List, Optional, Tuple

NEWC_MAGIC = b"070701"
CRC_MAGIC = b"070702"
MAGICS = (NEWC_MAGIC, CRC_MAGIC)
HEADER_LEN = 110
FIELDS = ("ino", "mode", "uid", "gid", "nlink", "mtime", "filesize",
          "devmajor", "devminor", "rdevmajor", "rdevminor", "namesize", "check")

S_IFMT = 0o170000
S_IFREG = 0o100000
S_IFDIR = 0o040000
S_IFLNK = 0o120000


class CpioError(Exception):
    """Malformed cpio archive or invalid operation."""


def align4(n: int) -> int:
    return (n + 3) & ~3


def normalize_path(path: str) -> str:
    """Normalise to an archive relative path: 'sbin/adbd', no leading '/'."""
    p = str(path).replace("\\", "/")
    while p.startswith("/"):
        p = p[1:]
    while "//" in p:
        p = p.replace("//", "/")
    p = p.rstrip("/")
    if not p:
        raise CpioError("empty path")
    parts = p.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise CpioError(f"invalid archive path: {path!r}")
    return p


@dataclass
class CpioEntry:
    name: str
    mode: int = S_IFREG | 0o644
    data: bytes = b""
    uid: int = 0
    gid: int = 0
    nlink: int = 1
    mtime: int = 0
    devmajor: int = 0
    devminor: int = 0
    rdevmajor: int = 0
    rdevminor: int = 0
    ino: int = 0
    check: int = 0

    # -- type helpers ---------------------------------------------------
    @property
    def type_bits(self) -> int:
        return self.mode & S_IFMT

    @property
    def is_dir(self) -> bool:
        return self.type_bits == S_IFDIR

    @property
    def is_symlink(self) -> bool:
        return self.type_bits == S_IFLNK

    @property
    def is_regular(self) -> bool:
        return self.type_bits == S_IFREG

    @property
    def perm(self) -> int:
        return self.mode & 0o7777

    @property
    def type_name(self) -> str:
        tb = self.type_bits
        if tb == S_IFDIR:
            return "dir"
        if tb == S_IFLNK:
            return "symlink"
        if tb == S_IFREG:
            return "file"
        if tb == 0o020000:
            return "char"
        if tb == 0o060000:
            return "block"
        if tb == 0o010000:
            return "fifo"
        if tb == 0o140000:
            return "socket"
        return f"mode{tb:o}"

    @property
    def link_target(self) -> Optional[str]:
        if not self.is_symlink:
            return None
        return self.data.decode("utf-8", "surrogateescape")

    def mode_string(self) -> str:
        """ls-like mode string, e.g. '-rwxr-xr-x'."""
        ch = {"dir": "d", "symlink": "l", "char": "c", "block": "b",
              "fifo": "p", "socket": "s"}
        first = ch.get(self.type_name, "-")
        p = self.perm
        chars = []
        for bit, letter in ((0o400, "r"), (0o200, "w"), (0o100, "x"),
                            (0o040, "r"), (0o020, "w"), (0o010, "x"),
                            (0o004, "r"), (0o002, "w"), (0o001, "x")):
            chars.append(letter if p & bit else "-")
        return first + "".join(chars)

    def clone(self, **kwargs) -> "CpioEntry":
        return replace(self, **kwargs)


class CpioArchive:
    """In-memory cpio newc archive that preserves entry order and metadata."""

    def __init__(self, entries: Optional[List[CpioEntry]] = None,
                 magic: bytes = NEWC_MAGIC,
                 trailer_raw: Optional[bytes] = None,
                 tail: bytes = b"") -> None:
        self.entries: List[CpioEntry] = list(entries or [])
        self.magic = magic if magic in MAGICS else NEWC_MAGIC
        self.trailer_raw: Optional[bytes] = trailer_raw
        self.tail = tail
        self.warnings: List[str] = []

    # -- parsing --------------------------------------------------------
    @classmethod
    def parse(cls, data: bytes, strict: bool = False) -> "CpioArchive":
        if len(data) < HEADER_LEN:
            raise CpioError(f"archive too small: {len(data)} B")
        pos = 0
        entries: List[CpioEntry] = []
        magic = NEWC_MAGIC
        trailer_raw: Optional[bytes] = None
        tail = b""
        while True:
            if pos + HEADER_LEN > len(data):
                raise CpioError(
                    f"truncated cpio archive: header at offset {pos} exceeds "
                    f"file size {len(data)}")
            entry_magic = data[pos:pos + 6]
            if entry_magic not in MAGICS:
                raise CpioError(
                    f"bad cpio magic {entry_magic!r} at offset {pos} "
                    f"(expected {NEWC_MAGIC!r} or {CRC_MAGIC!r})")
            magic = entry_magic
            raw_fields = data[pos + 6:pos + 6 + 13 * 8]
            try:
                values = [int(raw_fields[i * 8:(i + 1) * 8], 16)
                          for i in range(13)]
            except ValueError:
                raise CpioError(f"non-hex cpio field at offset {pos}")
            f = dict(zip(FIELDS, values))
            namesize = f["namesize"]
            if namesize < 1 or pos + HEADER_LEN + namesize > len(data):
                raise CpioError(
                    f"bad namesize {namesize} at offset {pos}")
            name_start = pos + HEADER_LEN
            name_bytes = data[name_start:name_start + namesize]
            if not name_bytes.endswith(b"\x00"):
                raise CpioError(f"cpio name not NUL terminated at offset {pos}")
            name = name_bytes[:-1].decode("utf-8", "surrogateescape")
            data_start = align4(pos + HEADER_LEN + namesize)
            data_end = data_start + f["filesize"]
            if data_end > len(data):
                raise CpioError(
                    f"cpio entry {name!r} data exceeds archive size at "
                    f"offset {pos}")
            entry_end = align4(data_end)
            if entry_end > len(data):
                entry_end = len(data)
            if name == "TRAILER!!!":
                trailer_raw = data[pos:entry_end]
                tail = data[entry_end:]
                break
            entries.append(CpioEntry(
                name=name,
                mode=f["mode"],
                data=data[data_start:data_end],
                uid=f["uid"],
                gid=f["gid"],
                nlink=f["nlink"],
                mtime=f["mtime"],
                devmajor=f["devmajor"],
                devminor=f["devminor"],
                rdevmajor=f["rdevmajor"],
                rdevminor=f["rdevminor"],
                ino=f["ino"],
                check=f["check"],
            ))
            pos = entry_end
        archive = cls(entries, magic, trailer_raw, tail)
        if strict and tail and any(tail):
            archive.warnings.append(
                f"{sum(1 for b in tail if b)} nonzero trailing bytes after "
                f"TRAILER (kept verbatim)")
        return archive

    # -- serialisation ---------------------------------------------------
    def _serialise_entry(self, e: CpioEntry) -> bytes:
        name_bytes = e.name.encode("utf-8", "surrogateescape")
        payload = e.data
        check = e.check
        if self.magic == CRC_MAGIC:
            check = sum(payload) & 0xFFFFFFFF
        elif not e.is_regular and not e.is_symlink:
            payload = b"" if (e.is_dir or e.type_bits not in (0,)) else payload
        if e.is_dir:
            payload = b""
        fields = (
            e.ino & 0xFFFFFFFF,
            e.mode & 0xFFFFFFFF,
            e.uid & 0xFFFFFFFF,
            e.gid & 0xFFFFFFFF,
            e.nlink & 0xFFFFFFFF,
            e.mtime & 0xFFFFFFFF,
            len(payload) & 0xFFFFFFFF,
            e.devmajor & 0xFFFFFFFF,
            e.devminor & 0xFFFFFFFF,
            e.rdevmajor & 0xFFFFFFFF,
            e.rdevminor & 0xFFFFFFFF,
            len(name_bytes) + 1,
            check & 0xFFFFFFFF,
        )
        out = bytearray(self.magic)
        out += "".join(f"{v:08x}" for v in fields).encode("ascii")
        out += name_bytes + b"\x00"
        out += b"\x00" * (align4(len(out)) - len(out))
        out += payload
        out += b"\x00" * (align4(len(payload)) - len(payload))
        return bytes(out)

    def _canonical_trailer(self) -> bytes:
        e = CpioEntry(name="TRAILER!!!", mode=0, data=b"", uid=0, gid=0,
                      nlink=1, mtime=0, ino=0, check=0)
        return self._serialise_entry(e)

    def to_bytes(self) -> bytes:
        out = bytearray()
        for e in self.entries:
            out += self._serialise_entry(e)
        out += self.trailer_raw if self.trailer_raw is not None \
            else self._canonical_trailer()
        out += self.tail
        return bytes(out)

    # -- lookup / mutation ----------------------------------------------
    def __len__(self) -> int:
        return len(self.entries)

    def paths(self) -> List[str]:
        return [e.name for e in self.entries]

    def index_of(self, path: str) -> Optional[int]:
        p = normalize_path(path)
        for i, e in enumerate(self.entries):
            if e.name == p:
                return i
        return None

    def get(self, path: str) -> Optional[CpioEntry]:
        i = self.index_of(path)
        return None if i is None else self.entries[i]

    def _next_ino(self) -> int:
        used = {e.ino for e in self.entries}
        ino = max(used) + 1 if used else 1
        while ino in used:
            ino += 1
        return ino

    def add(self, entry: CpioEntry) -> None:
        entry.name = normalize_path(entry.name)
        entry.ino = entry.ino or self._next_ino()
        self.entries.append(entry)

    def ensure_dir(self, path: str, mode: int = S_IFDIR | 0o755,
                   uid: int = 0, gid: int = 0, mtime: int = 0) -> CpioEntry:
        p = normalize_path(path)
        parts = p.split("/")
        current = ""
        result: Optional[CpioEntry] = None
        for k, part in enumerate(parts):
            current = part if not current else current + "/" + part
            existing = self.get(current)
            if existing is not None:
                if not existing.is_dir:
                    raise CpioError(
                        f"cannot create directory {current!r}: a non-directory "
                        f"entry with that name exists")
                result = existing
                continue
            new = CpioEntry(name=current, mode=mode, uid=uid, gid=gid,
                            mtime=mtime, nlink=2, ino=self._next_ino())
            self.entries.append(new)
            result = new
        assert result is not None
        return result

    def upsert_file(self, path: str, data: bytes,
                    mode: Optional[int] = None, uid: int = 0, gid: int = 0,
                    mtime: int = 0) -> CpioEntry:
        p = normalize_path(path)
        i = self.index_of(p)
        if i is not None:
            e = self.entries[i]
            e.data = data
            if mode is not None:
                e.mode = mode
            e.uid, e.gid, e.mtime = uid, gid, mtime
            e.check = 0
            return e
        parent = p.rsplit("/", 1)[0] if "/" in p else ""
        if parent:
            self.ensure_dir(parent)
        entry = CpioEntry(name=p, mode=mode if mode is not None
                          else S_IFREG | 0o644, data=data, uid=uid, gid=gid,
                          mtime=mtime, ino=self._next_ino())
        self.entries.append(entry)
        return entry

    def upsert_symlink(self, path: str, target: str, uid: int = 0, gid: int = 0,
                       mtime: int = 0) -> CpioEntry:
        p = normalize_path(path)
        i = self.index_of(p)
        data = target.encode("utf-8", "surrogateescape")
        if i is not None:
            e = self.entries[i]
            e.mode = S_IFLNK | 0o777
            e.data = data
            e.uid, e.gid, e.mtime = uid, gid, mtime
            e.check = 0
            return e
        parent = p.rsplit("/", 1)[0] if "/" in p else ""
        if parent:
            self.ensure_dir(parent)
        entry = CpioEntry(name=p, mode=S_IFLNK | 0o777, data=data, uid=uid,
                          gid=gid, mtime=mtime, ino=self._next_ino())
        self.entries.append(entry)
        return entry

    def upsert_dir(self, path: str, mode: int = 0o755, uid: int = 0,
                   gid: int = 0, mtime: int = 0) -> CpioEntry:
        return self.ensure_dir(path, S_IFDIR | (mode & 0o7777), uid, gid, mtime)

    def set_attrs(self, path: str, mode: Optional[int] = None,
                  uid: Optional[int] = None, gid: Optional[int] = None,
                  mtime: Optional[int] = None) -> CpioEntry:
        e = self.get(path)
        if e is None:
            raise CpioError(f"no such archive entry: {path!r}")
        if mode is not None:
            e.mode = (e.mode & S_IFMT) | (mode & 0o7777)
        if uid is not None:
            e.uid = uid
        if gid is not None:
            e.gid = gid
        if mtime is not None:
            e.mtime = mtime
        return e

    def remove(self, path: str, recursive: bool = True) -> int:
        p = normalize_path(path)
        removed = 0
        keep: List[CpioEntry] = []
        for e in self.entries:
            match = e.name == p
            if not match and recursive:
                match = e.name.startswith(p + "/")
            if match:
                removed += 1
            else:
                keep.append(e)
        self.entries = keep
        return removed

    def remove_patterns(self, patterns: Iterable[str]) -> List[str]:
        pats = list(patterns)
        removed: List[str] = []
        keep: List[CpioEntry] = []
        for e in self.entries:
            hit = any(fnmatch.fnmatchcase("/" + e.name, pat) or
                      fnmatch.fnmatchcase(e.name, pat) for pat in pats)
            if hit:
                removed.append(e.name)
            else:
                keep.append(e)
        self.entries = keep
        return removed

    def append_data(self, path: str, extra: bytes,
                    ensure_newline: bool = True) -> CpioEntry:
        e = self.get(path)
        if e is None or not e.is_regular:
            raise CpioError(f"cannot append: {path!r} is not a regular file")
        data = e.data
        if ensure_newline and data and not data.endswith(b"\n") and extra:
            data += b"\n"
        e.data = data + extra
        return e

    def replace_data(self, path: str, data: bytes) -> CpioEntry:
        e = self.get(path)
        if e is None:
            raise CpioError(f"no such archive entry: {path!r}")
        e.data = data
        return e

    # -- listing / extraction -------------------------------------------
    def summary(self) -> Dict[str, object]:
        types: Dict[str, int] = {}
        total = 0
        for e in self.entries:
            types[e.type_name] = types.get(e.type_name, 0) + 1
            total += len(e.data)
        return {"entries": len(self.entries), "types": types,
                "payload_bytes": total,
                "tail_bytes": len(self.tail),
                "magic": self.magic.decode("ascii"),
                "warnings": list(self.warnings)}

    def extract_to(self, root: str, set_mtime: bool = False,
                   chown: bool = False) -> int:
        os.makedirs(root, exist_ok=True)

        def target(path: str) -> str:
            full = os.path.join(root, path)
            real_root = os.path.realpath(root)
            parent = os.path.realpath(os.path.dirname(full))
            if parent != real_root and not parent.startswith(real_root + os.sep):
                raise CpioError(f"refusing to extract outside {root}: {path!r}")
            return full

        count = 0
        # directories first, deepest last is fine as makedirs is recursive
        for e in self.entries:
            if not e.is_dir:
                continue
            full = target(e.name)
            os.makedirs(full, exist_ok=True)
            os.chmod(full, e.perm)
            if chown and os.geteuid() == 0:
                os.chown(full, e.uid, e.gid, follow_symlinks=False)
            if set_mtime:
                os.utime(full, (e.mtime, e.mtime), follow_symlinks=False)
            count += 1
        for e in self.entries:
            if e.is_dir:
                continue
            full = target(e.name)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            if e.is_symlink:
                if os.path.lexists(full):
                    os.remove(full)
                os.symlink(e.link_target or "", full)
                if chown and os.geteuid() == 0:
                    os.chown(full, e.uid, e.gid, follow_symlinks=False)
            elif e.is_regular:
                with open(full, "wb") as f:
                    f.write(e.data)
                os.chmod(full, e.perm)
                if chown and os.geteuid() == 0:
                    os.chown(full, e.uid, e.gid, follow_symlinks=False)
                if set_mtime:
                    os.utime(full, (e.mtime, e.mtime), follow_symlinks=False)
            else:
                self.warnings.append(
                    f"skipped special file {e.name!r} ({e.type_name})")
                continue
            count += 1
        return count

    # -- creation from a host directory ---------------------------------
    @classmethod
    def from_directory(cls, root: str, uid: int = 0, gid: int = 0,
                       mtime: int = 0, keep_mode: bool = True) -> "CpioArchive":
        root = os.path.abspath(root)
        if not os.path.isdir(root):
            raise CpioError(f"not a directory: {root}")

        def rel(full: str) -> str:
            return os.path.relpath(full, root).replace(os.sep, "/")

        archive = cls()
        dir_rels: List[str] = []
        file_rels: List[str] = []
        link_rels: List[str] = []
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            for d in list(dirnames):
                full = os.path.join(dirpath, d)
                if os.path.islink(full):
                    link_rels.append(rel(full))
                    dirnames.remove(d)      # do not descend into it
                else:
                    dir_rels.append(rel(full))
            for fn in filenames:
                full = os.path.join(dirpath, fn)
                if os.path.islink(full):
                    link_rels.append(rel(full))
                else:
                    file_rels.append(rel(full))

        for d in sorted(dir_rels):
            st = os.lstat(os.path.join(root, d))
            archive.add(CpioEntry(
                name=d,
                mode=S_IFDIR | ((st.st_mode & 0o7777) if keep_mode else 0o755),
                uid=uid, gid=gid, mtime=mtime, nlink=2,
                ino=archive._next_ino()))
        for l in sorted(link_rels):
            target = os.readlink(os.path.join(root, l))
            archive.add(CpioEntry(
                name=l, mode=S_IFLNK | 0o777,
                data=target.encode("utf-8", "surrogateescape"),
                uid=uid, gid=gid, mtime=mtime, ino=archive._next_ino()))
        hardlinks: Dict[Tuple[int, int], CpioEntry] = {}
        for f in sorted(file_rels):
            full = os.path.join(root, f)
            st = os.lstat(full)
            if not statmod.S_ISREG(st.st_mode):
                archive.warnings.append(f"skipped non-regular file {f!r}")
                continue
            mode = (st.st_mode & 0o7777) if keep_mode else 0o644
            key = (st.st_dev, st.st_ino)
            if st.st_nlink > 1 and key in hardlinks:
                first = hardlinks[key]
                archive.add(CpioEntry(
                    name=f, mode=S_IFREG | mode, data=b"", uid=uid, gid=gid,
                    mtime=mtime, nlink=st.st_nlink, ino=first.ino))
                continue
            with open(full, "rb") as fh:
                payload = fh.read()
            entry = CpioEntry(name=f, mode=S_IFREG | mode, data=payload,
                              uid=uid, gid=gid, mtime=mtime,
                              nlink=max(1, st.st_nlink),
                              ino=archive._next_ino())
            archive.add(entry)
            if st.st_nlink > 1:
                hardlinks[key] = entry
        return archive

    # -- verification helpers -------------------------------------------
    def entry_digest(self, path: str) -> Optional[Dict[str, object]]:
        e = self.get(path)
        if e is None:
            return None
        import hashlib
        return {
            "type": e.type_name,
            "mode": f"0o{e.perm:04o}",
            "uid": e.uid,
            "gid": e.gid,
            "size": len(e.data),
            "md5": hashlib.md5(e.data).hexdigest(),
        }


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def _read_maybe_compressed(path: str) -> Tuple[bytes, Optional[str]]:
    with open(path, "rb") as f:
        data = f.read()
    codec = None
    try:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import bootimg  # local module
        codec = bootimg.detect_compression(data)
        if codec not in (None, "cpio"):
            data = bootimg.decompress(data, codec)
    except ImportError:
        pass
    return data, codec


def cmd_list(args: argparse.Namespace) -> int:
    data, codec = _read_maybe_compressed(args.archive)
    arc = CpioArchive.parse(data, strict=True)
    print(f"# {args.archive}  ({len(data)} B"
          + (f", {codec}" if codec else "") + ")")
    print(f"# magic={arc.magic.decode()} entries={len(arc.entries)} "
          f"trailer={'kept' if arc.trailer_raw else 'none'} "
          f"tail={len(arc.tail)}B")
    for e in arc.entries:
        if args.long:
            extra = ""
            if e.is_symlink:
                extra = f" -> {e.link_target}"
            print(f"{e.mode_string()} {e.uid:5d} {e.gid:5d} "
                  f"{len(e.data):9d} {e.name}{extra}")
        else:
            print(e.name)
    return 0


def cmd_extract(args: argparse.Namespace) -> int:
    data, _ = _read_maybe_compressed(args.archive)
    arc = CpioArchive.parse(data, strict=True)
    n = arc.extract_to(args.directory, set_mtime=args.mtime,
                       chown=args.chown)
    print(f"extracted {n} entries to {args.directory}")
    return 0


def cmd_create(args: argparse.Namespace) -> int:
    arc = CpioArchive.from_directory(args.directory, uid=args.uid,
                                     gid=args.gid, mtime=args.mtime,
                                     keep_mode=not args.force_mode)
    payload = arc.to_bytes()
    if args.output:
        with open(args.output, "wb") as f:
            f.write(payload)
        print(f"wrote {args.output} ({len(payload)} B, {len(arc.entries)} entries)")
    else:
        sys.stdout.buffer.write(payload)
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="cpio_newc.py",
        description="cpio newc/crc archive reader/writer (Android ramdisks)")
    sub = p.add_subparsers(dest="cmd", required=True)

    pl = sub.add_parser("list", help="list archive entries")
    pl.add_argument("archive")
    pl.add_argument("-l", "--long", action="store_true")
    pl.set_defaults(func=cmd_list)

    pe = sub.add_parser("extract", help="extract archive to a directory")
    pe.add_argument("archive")
    pe.add_argument("-C", "--directory", required=True)
    pe.add_argument("--mtime", action="store_true", help="restore mtimes")
    pe.add_argument("--chown", action="store_true",
                    help="restore ownership (only when running as root)")
    pe.set_defaults(func=cmd_extract)

    pc = sub.add_parser("create", help="create archive from a directory")
    pc.add_argument("-C", "--directory", required=True)
    pc.add_argument("-o", "--output")
    pc.add_argument("--uid", type=lambda s: int(s, 0), default=0)
    pc.add_argument("--gid", type=lambda s: int(s, 0), default=0)
    pc.add_argument("--mtime", type=int, default=0)
    pc.add_argument("--force-mode", action="store_true",
                    help="use 0755 dirs / 0644 files instead of source modes")
    pc.set_defaults(func=cmd_create)
    return p


def main(argv: Optional[List[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return int(args.func(args))
    except CpioError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
