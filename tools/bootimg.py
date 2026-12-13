#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Android boot/recovery image tool (bootimg header v0/v1/v2), pure Python.

Parses, unpacks and repacks Android boot images (the classic `ANDROID!`
format used by mkbootimg <= Android 9).  No dependence on
unpackbootimg/magiskboot/mkbootimg: only the Python standard library is
used (the external `lz4`/`zstd` CLI is only needed for those codecs).

Verified semantics (against AOSP system/tools/mkbootimg):
  * header v0 = 1632 B, v1 = 1648 B, v2 = 1660 B; header occupies one page.
  * sections are laid out page-aligned, in order:
        header, kernel, ramdisk, second, [recovery_dtbo], [dtb]
  * image id = sha1( for s in kernel,ramdisk,second [,recovery_dtbo][,dtb]:
                        s + LE32(len(s)) )
  * v1 adds recovery_dtbo_size@1632 (u32), recovery_dtbo_offset@1636 (u64),
    header_size@1644 (u32); v2 adds dtb_size@1648 (u32), dtb_addr@1652 (u64).
  * os_version@44 is (version << 11) | patch_level, kept as a raw u32.
  * Qualcomm kernels are usually `Image.gz + appended DTB` stored as one
    opaque "kernel" blob; this tool never decompresses/recompresses the
    kernel on repack unless you explicitly ask for it.

CLI examples
------------
    # inspect
    python3 bootimg.py info /path/recovery.img
    python3 bootimg.py info --json /path/recovery.img

    # unpack: writes kernel / ramdisk / second / recovery_dtbo / dtb
    #         (compressed section blobs, byte-identical) + header.json
    python3 bootimg.py unpack recovery.img -o /tmp/unpack
    # ... optionally also kernel.decompressed, ramdisk.cpio and the
    # unpacked ramdisk tree (ramdisk_root/):
    python3 bootimg.py unpack recovery.img -o /tmp/unpack --decompress --extract-ramdisk

    # repack exactly (round-trip): reuse header.json + unpacked blobs
    python3 bootimg.py repack --header-json /tmp/unpack/header.json \
        --kernel /tmp/unpack/kernel --ramdisk /tmp/unpack/ramdisk -o /tmp/roundtrip.img

    # repack over an existing image (keeps every header field, id recomputed)
    python3 bootimg.py repack --base recovery.img \
        --ramdisk /tmp/new-ramdisk.gz -o /tmp/new.img

    # build a fresh image mkbootimg-style (sagit defaults shown)
    python3 bootimg.py repack --kernel Image.gz --ramdisk ramdisk.gz \
        --pagesize 4096 --base 0x0 --kernel-offset 0x8000 \
        --ramdisk-offset 0x1000000 --tags-offset 0x100 \
        --cmdline 'console=ttyMSM0,115200,n8' -o boot.img
"""

from __future__ import annotations

import argparse
import base64
import bz2
import hashlib
import json
import lzma
import os
import re
import struct
import subprocess
import sys
import tempfile
import zlib
from dataclasses import dataclass, field, replace
from typing import Any, Dict, List, Optional, Tuple

BOOT_MAGIC = b"ANDROID!"
BOOT_NAME_SIZE = 16
BOOT_ARGS_SIZE = 512
BOOT_EXTRA_ARGS_SIZE = 1024
HEADER_V0_SIZE = 1632
HEADER_V1_SIZE = 1648
HEADER_V2_SIZE = 1660
HEADER_V3_SIZE = 1580
HEADER_V4_SIZE = 1584
SUPPORTED_PAGE_SIZES = (2048, 4096, 8192, 16384)

# layout order of sections for header v0/v1/v2
SECTION_ORDER = ("kernel", "ramdisk", "second", "recovery_dtbo", "dtb")


class BootImageError(Exception):
    """Any malformed or unsupported boot image / argument."""


# --------------------------------------------------------------------------
# small helpers
# --------------------------------------------------------------------------

def align(n: int, a: int) -> int:
    if a <= 0:
        raise BootImageError(f"invalid alignment {a}")
    return (n + a - 1) // a * a


def md5hex(data: bytes) -> str:
    return hashlib.md5(data).hexdigest()


def sha1hex(data: bytes) -> str:
    return hashlib.sha1(data).hexdigest()


def sha256hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def human(n: int) -> str:
    return f"{n} ({n/1024/1024:.2f} MiB)"


def parse_int(text: str) -> int:
    """Accept 4096, 0x1000, '0o755' etc."""
    text = str(text).strip()
    try:
        return int(text, 0)
    except ValueError:
        raise BootImageError(f"cannot parse integer: {text!r}")


def _run_cli(argv: List[str], input_data: Optional[bytes] = None) -> bytes:
    try:
        proc = subprocess.run(
            argv,
            input=input_data,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
    except FileNotFoundError:
        raise BootImageError(
            f"required external tool not found: {argv[0]!r} "
            f"(needed for this compression format)"
        )
    if proc.returncode != 0:
        raise BootImageError(
            f"{argv[0]} failed (rc={proc.returncode}): "
            f"{proc.stderr.decode('utf-8', 'replace').strip()[:400]}"
        )
    return proc.stdout


# --------------------------------------------------------------------------
# compression support (auto-detected; the same codec is kept on repack)
# --------------------------------------------------------------------------
# canonical codec names: gzip, lz4-legacy, lz4-frame, xz, bzip2, zstd
GZIP_MAGIC = b"\x1f\x8b"
LZ4_LEGACY_MAGIC = b"\x02\x21\x4c\x18"
LZ4_FRAME_MAGIC = b"\x04\x22\x4d\x18"
XZ_MAGIC = b"\xfd7zXZ\x00"
BZIP2_MAGIC = b"BZh"
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
CPIO_MAGICS = (b"070701", b"070702")


def detect_compression(data: bytes) -> Optional[str]:
    """Return canonical codec name, 'cpio' for raw newc cpio, or None."""
    if len(data) >= 2 and data[:2] == GZIP_MAGIC:
        return "gzip"
    if len(data) >= 4 and data[:4] == LZ4_LEGACY_MAGIC:
        return "lz4-legacy"
    if len(data) >= 4 and data[:4] == LZ4_FRAME_MAGIC:
        return "lz4-frame"
    if len(data) >= 6 and data[:6] == XZ_MAGIC:
        return "xz"
    if len(data) >= 3 and data[:3] == BZIP2_MAGIC:
        return "bzip2"
    if len(data) >= 4 and data[:4] == ZSTD_MAGIC:
        return "zstd"
    if len(data) >= 6 and data[:6] in CPIO_MAGICS:
        return "cpio"
    # bare lzma (rare, seen in some recovery ramdisks) - 13-byte header:
    # props(1) dict(4) uncompressed(8), props byte usually 0x5d
    if len(data) >= 13 and data[0] == 0x5D and data[5:13] != b"\x00" * 8:
        try:
            if data[1:5] in (b"\x00\x00\x80\x00", b"\x00\x00\x10\x00"):
                return "lzma"
        except Exception:
            pass
    return None


def gzip_decompress(data: bytes) -> Tuple[bytes, int, bytes]:
    """Decompress a gzip stream, return (payload, consumed_bytes, trailing)."""
    obj = zlib.decompressobj(16 + zlib.MAX_WBITS)
    try:
        out = obj.decompress(data)
        out += obj.flush()
    except zlib.error as exc:
        raise BootImageError(f"gzip decompression failed: {exc}")
    if not obj.eof:
        raise BootImageError("gzip decompression failed: truncated stream")
    trailing = obj.unused_data
    return out, len(data) - len(trailing), trailing


def gzip_compress(data: bytes, level: int = 9) -> bytes:
    """Deterministic gzip (mtime=0, no filename, OS=Unix)."""
    co = zlib.compressobj(level, zlib.DEFLATED, -zlib.MAX_WBITS)
    body = co.compress(data) + co.flush()
    xfl = 2 if level == 9 else (4 if level == 1 else 0)
    header = GZIP_MAGIC + bytes([8, 0]) + struct.pack("<I", 0) + bytes([xfl, 3])
    crc = zlib.crc32(data) & 0xFFFFFFFF
    return header + body + struct.pack("<II", crc, len(data) & 0xFFFFFFFF)


def decompress(data: bytes, codec: Optional[str] = None, expect: Optional[str] = None) -> bytes:
    """Decompress one blob.  `codec` None => autodetect."""
    codec = codec or detect_compression(data)
    if codec is None:
        return data
    if expect is not None and codec != expect and codec not in ("cpio",):
        pass  # caller asked for a specific codec; still decompress what we got
    if codec == "gzip":
        return gzip_decompress(data)[0]
    if codec == "xz":
        return lzma.decompress(data)
    if codec == "lzma":
        return lzma.decompress(data, format=lzma.FORMAT_ALONE)
    if codec == "bzip2":
        return bz2.decompress(data)
    if codec == "zstd":
        try:  # Python >= 3.14 ships compression.zstd
            from compression import zstd as _zstd  # type: ignore

            return _zstd.decompress(data)
        except ImportError:
            return _run_cli(["zstd", "-d", "-c"], input_data=data)
    if codec in ("lz4-legacy", "lz4-frame"):
        return _run_cli(["lz4", "-d", "-c"], input_data=data)
    if codec == "cpio":
        return data
    raise BootImageError(f"unknown compression codec {codec!r}")


def compress(data: bytes, codec: str, level: int = 9) -> bytes:
    """Compress one blob with the given canonical codec."""
    if codec in (None, "none", "raw"):
        return data
    if codec == "gzip":
        return gzip_compress(data, level)
    if codec == "xz":
        return lzma.compress(data, format=lzma.FORMAT_XZ,
                             preset=min(9, max(0, level)) | lzma.PRESET_EXTREME)
    if codec == "lzma":
        return lzma.compress(data, format=lzma.FORMAT_ALONE, preset=level)
    if codec == "bzip2":
        return bz2.compress(data, compresslevel=min(9, max(1, level)))
    if codec == "zstd":
        try:
            from compression import zstd as _zstd  # type: ignore

            return _zstd.compress(data, level=min(22, max(1, level)))
        except ImportError:
            return _run_cli(["zstd", "-q", f"-{min(19, max(1, level))}", "-c"],
                            input_data=data)
    if codec == "lz4-legacy":
        return _run_cli(["lz4", "-l", "-q", "-c", "-9"], input_data=data)
    if codec == "lz4-frame":
        return _run_cli(["lz4", "-q", "-c", "-9"], input_data=data)
    raise BootImageError(f"unknown compression codec {codec!r}")


def probe_compression(data: bytes) -> Dict[str, Any]:
    """Describe a section blob: codec, sizes, trailing bytes (appended DTB...)."""
    info: Dict[str, Any] = {
        "size": len(data),
        "codec": detect_compression(data),
        "decompressed_size": None,
        "trailing_bytes": 0,
        "error": None,
    }
    codec = info["codec"]
    if codec is None:
        info["decompressed_size"] = len(data)
        return info
    if codec == "cpio":
        info["decompressed_size"] = len(data)
        return info
    try:
        if codec == "gzip":
            payload, consumed, trailing = gzip_decompress(data)
            info["decompressed_size"] = len(payload)
            info["trailing_bytes"] = len(trailing)
            info["gzip_consumed"] = consumed
        else:
            payload = decompress(data, codec)
            info["decompressed_size"] = len(payload)
    except BootImageError as exc:
        info["error"] = str(exc)
    return info


# --------------------------------------------------------------------------
# header
# --------------------------------------------------------------------------

@dataclass
class BootHeader:
    page_size: int = 4096
    header_version: int = 0
    os_version: int = 0
    kernel_size: int = 0
    kernel_addr: int = 0
    ramdisk_size: int = 0
    ramdisk_addr: int = 0
    second_size: int = 0
    second_addr: int = 0
    tags_addr: int = 0
    name: bytes = b""
    cmdline: bytes = b""
    extra_cmdline: bytes = b""
    id: bytes = b"\x00" * 32
    recovery_dtbo_size: int = 0
    recovery_dtbo_offset: int = 0
    header_size: int = 0
    dtb_size: int = 0
    dtb_addr: int = 0
    raw: bytes = b""          # original header page (page_size bytes)
    warnings: List[str] = field(default_factory=list)

    # -- construction ---------------------------------------------------
    @classmethod
    def parse(cls, data: bytes) -> "BootHeader":
        if len(data) < HEADER_V0_SIZE:
            raise BootImageError(f"file too small for boot header: {len(data)} B")
        if data[:8] != BOOT_MAGIC:
            raise BootImageError(
                f"bad boot magic {data[:8]!r} (expected {BOOT_MAGIC!r})"
            )
        (kernel_size, kernel_addr, ramdisk_size, ramdisk_addr, second_size,
         second_addr, tags_addr, page_size, header_version, os_version) = \
            struct.unpack_from("<10I", data, 8)
        hv = header_version
        warns: List[str] = []
        # offset 40 is header_version in Android >= 8 headers; very old
        # headers used it for dt_size.  Heuristic: v1/v2 carry a known
        # header_size value at 1644; v0 is the only version with hv == 0.
        if hv not in (0, 1, 2, 3, 4):
            warns.append(
                f"header_version field @40 = {hv} looks bogus; "
                f"assuming 0 (legacy header)"
            )
            hv = 0
        hdr = cls(
            page_size=page_size,
            header_version=hv,
            os_version=os_version,
            kernel_size=kernel_size,
            kernel_addr=kernel_addr,
            ramdisk_size=ramdisk_size,
            ramdisk_addr=ramdisk_addr,
            second_size=second_size,
            second_addr=second_addr,
            tags_addr=tags_addr,
            name=bytes(data[48:48 + BOOT_NAME_SIZE]),
            cmdline=bytes(data[64:64 + BOOT_ARGS_SIZE]),
            id=bytes(data[576:576 + 32]),
            extra_cmdline=bytes(data[608:608 + BOOT_EXTRA_ARGS_SIZE]),
            raw=bytes(data[:page_size]) if page_size > 0 else b"",
            warnings=warns,
        )
        if page_size not in SUPPORTED_PAGE_SIZES:
            hdr.warnings.append(
                f"page_size {page_size} not in {SUPPORTED_PAGE_SIZES} "
                f"(continuing with the value stored in the header)"
            )
        if hv in (1, 2):
            if len(data) < 1648:
                raise BootImageError("v1/v2 header truncated")
            hdr.recovery_dtbo_size = struct.unpack_from("<I", data, 1632)[0]
            hdr.recovery_dtbo_offset = struct.unpack_from("<Q", data, 1636)[0]
            hdr.header_size = struct.unpack_from("<I", data, 1644)[0]
            if hdr.header_size not in (HEADER_V1_SIZE, HEADER_V2_SIZE):
                hdr.warnings.append(
                    f"unusual header_size field {hdr.header_size} "
                    f"(v1={HEADER_V1_SIZE}, v2={HEADER_V2_SIZE})"
                )
            if hv == 2:
                if len(data) < 1660:
                    raise BootImageError("v2 header truncated")
                hdr.dtb_size = struct.unpack_from("<I", data, 1648)[0]
                hdr.dtb_addr = struct.unpack_from("<Q", data, 1652)[0]
        elif hv in (3, 4):
            raise BootImageError(
                "boot image header v3/v4 (GKI) is not supported by this tool; "
                "sagit/TWRP images use v0.  Use mkbootimg/unpack_bootimg for v3+."
            )
        return hdr

    def to_page(self, page_size: Optional[int] = None) -> bytes:
        """Serialise the header into a page-padded buffer.

        If ``raw`` is set and the page size is unchanged, unknown bytes of the
        original header page are preserved (important for vendor tweaks).
        """
        ps = int(page_size or self.page_size)
        if ps <= 0:
            raise BootImageError(f"invalid page_size {ps}")
        if self.raw and len(self.raw) >= ps and ps == self.page_size:
            buf = bytearray(self.raw[:ps])
        elif self.raw and ps == self.page_size:
            buf = bytearray(self.raw[:ps]) + bytearray(ps - len(self.raw[:ps]))
        else:
            buf = bytearray(ps)
        known = HEADER_V0_SIZE
        if self.header_version in (1, 2):
            known = HEADER_V1_SIZE if self.header_version == 1 else HEADER_V2_SIZE
        if len(buf) > known:
            buf[known:] = b"\x00" * (len(buf) - known)

        def put(fmt: str, off: int, *vals: Any) -> None:
            struct.pack_into(fmt, buf, off, *vals)

        def put_bytes(off: int, value: bytes, size: int) -> None:
            value = bytes(value)[:size]
            buf[off:off + size] = value + b"\x00" * (size - len(value))

        put("<8s", 0, BOOT_MAGIC)
        put("<10I", 8,
            self.kernel_size, self.kernel_addr,
            self.ramdisk_size, self.ramdisk_addr,
            self.second_size, self.second_addr,
            self.tags_addr, ps,
            self.header_version, self.os_version)
        put_bytes(48, self.name, BOOT_NAME_SIZE)
        put_bytes(64, self.cmdline, BOOT_ARGS_SIZE)
        put_bytes(576, self.id, 32)
        put_bytes(608, self.extra_cmdline, BOOT_EXTRA_ARGS_SIZE)
        if self.header_version in (1, 2):
            put("<I", 1632, self.recovery_dtbo_size)
            put("<Q", 1636, self.recovery_dtbo_offset)
            put("<I", 1644, self.header_size or HEADER_V1_SIZE)
        if self.header_version == 2:
            put("<I", 1648, self.dtb_size)
            put("<Q", 1652, self.dtb_addr)
        return bytes(buf)

    # -- json (unpack header.json / repack --header-json) ---------------
    def to_dict(self) -> Dict[str, Any]:
        def hx(n: int) -> str:
            return f"0x{n:x}"

        known = HEADER_V0_SIZE if self.header_version == 0 else (
            HEADER_V1_SIZE if self.header_version == 1 else HEADER_V2_SIZE)
        page_tail = b""
        if self.raw and len(self.raw) > known:
            tail = self.raw[known:]
            if any(tail):
                page_tail = tail
        d: Dict[str, Any] = {
            "page_size": self.page_size,
            "header_version": self.header_version,
            "header_size": self.header_size,
            "os_version": self.os_version,
            "os_version_hex": hx(self.os_version),
            "kernel_size": self.kernel_size,
            "kernel_addr": hx(self.kernel_addr),
            "ramdisk_size": self.ramdisk_size,
            "ramdisk_addr": hx(self.ramdisk_addr),
            "second_size": self.second_size,
            "second_addr": hx(self.second_addr),
            "tags_addr": hx(self.tags_addr),
            "name_hex": self.name.hex(),
            "cmdline": self.cmdline.rstrip(b"\x00").decode("utf-8", "replace"),
            "cmdline_hex": self.cmdline.hex(),
            "extra_cmdline_hex": self.extra_cmdline.hex(),
            "id_hex": self.id.hex(),
            "recovery_dtbo_size": self.recovery_dtbo_size,
            "recovery_dtbo_offset": hx(self.recovery_dtbo_offset),
            "dtb_size": self.dtb_size,
            "dtb_addr": hx(self.dtb_addr),
            "header_page_sha1": sha1hex(self.raw) if self.raw else None,
            "warnings": list(self.warnings),
        }
        if page_tail:
            d["header_page_tail_b64"] = base64.b64encode(page_tail).decode("ascii")
        return d

    @classmethod
    def from_dict(cls, d: Dict[str, Any]) -> "BootHeader":
        def b(v: Any, n: int = 0) -> bytes:
            out = bytes.fromhex(v) if v else b""
            return out + b"\x00" * max(0, n - len(out))

        hdr = cls(
            page_size=int(d.get("page_size", 4096)),
            header_version=int(d.get("header_version", 0)),
            header_size=int(d.get("header_size", 0)),
            os_version=int(d.get("os_version", 0)),
            kernel_size=int(d.get("kernel_size", 0)),
            kernel_addr=parse_int(d.get("kernel_addr", "0x0")),
            ramdisk_size=int(d.get("ramdisk_size", 0)),
            ramdisk_addr=parse_int(d.get("ramdisk_addr", "0x0")),
            second_size=int(d.get("second_size", 0)),
            second_addr=parse_int(d.get("second_addr", "0x0")),
            tags_addr=parse_int(d.get("tags_addr", "0x0")),
            name=b(d.get("name_hex"), BOOT_NAME_SIZE),
            cmdline=b(d.get("cmdline_hex"), BOOT_ARGS_SIZE),
            extra_cmdline=b(d.get("extra_cmdline_hex"), BOOT_EXTRA_ARGS_SIZE),
            id=b(d.get("id_hex"), 32),
            recovery_dtbo_size=int(d.get("recovery_dtbo_size", 0)),
            recovery_dtbo_offset=parse_int(
                d.get("recovery_dtbo_offset", "0x0")),
            dtb_size=int(d.get("dtb_size", 0)),
            dtb_addr=parse_int(d.get("dtb_addr", "0x0")),
        )
        tail_b64 = d.get("header_page_tail_b64")
        if tail_b64:
            known = HEADER_V0_SIZE if hdr.header_version == 0 else (
                HEADER_V1_SIZE if hdr.header_version == 1 else HEADER_V2_SIZE)
            tail = base64.b64decode(tail_b64)
            hdr.raw = (
                hdr.to_page_without_raw().ljust(known, b"\x00")[:known] + tail
            )
        return hdr

    def to_page_without_raw(self) -> bytes:
        saved = self.raw
        self.raw = b""
        try:
            return self.to_page()
        finally:
            self.raw = saved


def compute_boot_id(kernel: bytes, ramdisk: bytes, second: bytes,
                    recovery_dtbo: bytes = b"", dtb: bytes = b"",
                    header_version: int = 0) -> bytes:
    """AOSP mkbootimg id: sha1 over sections, each followed by LE32(size)."""
    h = hashlib.sha1()
    h.update(kernel)
    h.update(struct.pack("<I", len(kernel)))
    h.update(ramdisk)
    h.update(struct.pack("<I", len(ramdisk)))
    h.update(second)
    h.update(struct.pack("<I", len(second)))
    if header_version > 0:
        h.update(recovery_dtbo)
        h.update(struct.pack("<I", len(recovery_dtbo)))
    if header_version > 1:
        h.update(dtb)
        h.update(struct.pack("<I", len(dtb)))
    # mkbootimg writes pack('32s', digest) -> sha1 (20 B) + 12 zero bytes
    return h.digest() + b"\x00" * 12


# --------------------------------------------------------------------------
# full image
# --------------------------------------------------------------------------

@dataclass
class BootImage:
    data: bytes
    header: BootHeader
    path: str = ""

    # -- construction ---------------------------------------------------
    @classmethod
    def parse(cls, data: bytes, path: str = "") -> "BootImage":
        if len(data) < HEADER_V0_SIZE:
            raise BootImageError(f"file too small: {len(data)} B")
        header = BootHeader.parse(data)
        image = cls(data=data, header=header, path=path)
        image.validate_layout()
        return image

    @classmethod
    def from_file(cls, path: str) -> "BootImage":
        with open(path, "rb") as f:
            return cls.parse(f.read(), path=path)

    def validate_layout(self) -> None:
        ps = self.header.page_size
        if ps <= 0:
            raise BootImageError("header page_size is 0")
        end = ps
        for name in self.present_sections():
            size = self.section_size(name)
            end += align(size, ps)
        if end > len(self.data):
            raise BootImageError(
                f"image truncated: sections need {end} B but file has "
                f"{len(self.data)} B"
            )
        self.sections_end = end

    # -- accessors ------------------------------------------------------
    def present_sections(self) -> List[str]:
        out = ["kernel", "ramdisk", "second"]
        if self.header.header_version >= 1:
            out.append("recovery_dtbo")
        if self.header.header_version >= 2:
            out.append("dtb")
        return out

    def section_size(self, name: str) -> int:
        return int(getattr(self.header, f"{name}_size"))

    def offsets(self) -> Dict[str, int]:
        ps = self.header.page_size
        out: Dict[str, int] = {}
        off = ps
        for name in self.present_sections():
            out[name] = off
            off += align(self.section_size(name), ps)
        out["_end"] = off
        out["header"] = 0
        return out

    def section(self, name: str) -> bytes:
        if name not in self.present_sections():
            return b""
        off = self.offsets()[name]
        return self.data[off:off + self.section_size(name)]

    @property
    def kernel(self) -> bytes:
        return self.section("kernel")

    @property
    def ramdisk(self) -> bytes:
        return self.section("ramdisk")

    @property
    def second(self) -> bytes:
        return self.section("second")

    @property
    def recovery_dtbo(self) -> bytes:
        return self.section("recovery_dtbo")

    @property
    def dtb(self) -> bytes:
        return self.section("dtb")

    # -- introspection --------------------------------------------------
    def id_expected(self) -> bytes:
        return compute_boot_id(
            self.kernel, self.ramdisk, self.second,
            self.recovery_dtbo, self.dtb, self.header.header_version)

    def id_valid(self) -> bool:
        return self.id_expected() == self.header.id

    def trailing_bytes(self) -> bytes:
        return self.data[self.sections_end:]

    def info(self, deep: bool = True) -> Dict[str, Any]:
        h = self.header
        offs = self.offsets()
        d: Dict[str, Any] = {
            "path": self.path,
            "file_size": len(self.data),
            "file_md5": md5hex(self.data),
            "magic": self.data[:8].decode("latin-1"),
            "header_version": h.header_version,
            "header_version_name": f"v{h.header_version}",
            "page_size": h.page_size,
            "os_version": h.os_version,
            "os_version_hex": f"0x{h.os_version:08x}",
            "cmdline": h.cmdline.rstrip(b"\x00").decode("utf-8", "replace"),
            "kernel_addr": f"0x{h.kernel_addr:x}",
            "ramdisk_addr": f"0x{h.ramdisk_addr:x}",
            "second_addr": f"0x{h.second_addr:x}",
            "tags_addr": f"0x{h.tags_addr:x}",
            "id": h.id.hex(),
            "id_valid": self.id_valid(),
            "sections_end": self.sections_end,
            "trailing_bytes": len(self.data) - self.sections_end,
            "trailing_nonzero_bytes": sum(
                1 for b in self.data[self.sections_end:] if b),
            "sections": {},
            "warnings": list(h.warnings),
        }
        if h.header_version >= 1:
            d["recovery_dtbo_size"] = h.recovery_dtbo_size
            d["recovery_dtbo_offset"] = f"0x{h.recovery_dtbo_offset:x}"
            d["header_size"] = h.header_size
        if h.header_version == 2:
            d["dtb_size"] = h.dtb_size
            d["dtb_addr"] = f"0x{h.dtb_addr:x}"
        for name in self.present_sections():
            blob = self.section(name)
            sec: Dict[str, Any] = {
                "offset": offs[name],
                "size": len(blob),
                "md5": md5hex(blob),
            }
            if deep:
                probe = probe_compression(blob)
                sec["codec"] = probe["codec"]
                sec["decompressed_size"] = probe["decompressed_size"]
                sec["trailing_bytes"] = probe["trailing_bytes"]
                if probe["error"]:
                    sec["probe_error"] = probe["error"]
            d["sections"][name] = sec
        return d

    # -- unpack ---------------------------------------------------------
    def unpack(self, outdir: str, decompress_sections: bool = False,
               extract_ramdisk: bool = False) -> Dict[str, Any]:
        os.makedirs(outdir, exist_ok=True)
        written: Dict[str, str] = {}
        for name in self.present_sections():
            if self.section_size(name) == 0 and name != "kernel":
                continue
            path = os.path.join(outdir, name)
            with open(path, "wb") as f:
                f.write(self.section(name))
            written[name] = path
        if decompress_sections:
            for name in ("kernel", "ramdisk"):
                if not self.section_size(name):
                    continue
                blob = self.section(name)
                codec = detect_compression(blob)
                if codec in (None, "cpio"):
                    continue
                try:
                    payload = decompress(blob, codec)
                except BootImageError as exc:
                    print(f"warning: cannot decompress {name}: {exc}",
                          file=sys.stderr)
                    continue
                suffix = ".cpio" if name == "ramdisk" else ".decompressed"
                path = os.path.join(outdir, name + suffix)
                with open(path, "wb") as f:
                    f.write(payload)
                written[name + suffix] = path
        if extract_ramdisk:
            if not self.section_size("ramdisk"):
                raise BootImageError("no ramdisk to extract")
            sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
            try:
                from cpio_newc import CpioArchive  # local module
            except ImportError as exc:
                raise BootImageError(
                    f"--extract-ramdisk needs cpio_newc.py next to bootimg.py ({exc})")
            payload = decompress(self.ramdisk)
            archive = CpioArchive.parse(payload)
            root = os.path.join(outdir, "ramdisk_root")
            archive.extract_to(root)
            written["ramdisk_root"] = root
        info = self.info()
        info["unpacked_to"] = outdir
        info["written"] = written
        with open(os.path.join(outdir, "header.json"), "w", encoding="utf-8") as f:
            json.dump(info, f, indent=2, ensure_ascii=False)
            f.write("\n")
        written["header.json"] = os.path.join(outdir, "header.json")
        # also a header-only json (used by repack --header-json)
        with open(os.path.join(outdir, "header-fields.json"), "w",
                  encoding="utf-8") as f:
            json.dump(self.header.to_dict(), f, indent=2, ensure_ascii=False)
            f.write("\n")
        written["header-fields.json"] = os.path.join(outdir, "header-fields.json")
        return {"info": info, "written": written}


# --------------------------------------------------------------------------
# building / repacking
# --------------------------------------------------------------------------

def _check_section(name: str, blob: bytes, header_version: int) -> None:
    if name in ("recovery_dtbo",) and header_version < 1:
        raise BootImageError("recovery_dtbo requires header version >= 1")
    if name == "dtb" and header_version < 2:
        raise BootImageError("dtb requires header version >= 2")


def build_image(header: BootHeader,
                kernel: bytes,
                ramdisk: bytes,
                second: bytes = b"",
                recovery_dtbo: bytes = b"",
                dtb: bytes = b"",
                keep_id: bool = False,
                partition_size: Optional[int] = None,
                pad_to_partition: bool = False) -> Tuple[bytes, Dict[str, Any]]:
    """Assemble a boot image from a header and (already compressed) blobs."""
    hv = header.header_version
    if hv not in (0, 1, 2):
        raise BootImageError(f"cannot build header version {hv}")
    for name, blob in (("recovery_dtbo", recovery_dtbo), ("dtb", dtb)):
        if blob:
            _check_section(name, blob, hv)
    h = replace(header)
    h.kernel_size = len(kernel)
    h.ramdisk_size = len(ramdisk)
    h.second_size = len(second)
    h.recovery_dtbo_size = len(recovery_dtbo) if hv >= 1 else 0
    h.dtb_size = len(dtb) if hv >= 2 else 0
    if hv >= 1:
        h.header_size = HEADER_V1_SIZE if hv == 1 else HEADER_V2_SIZE
        if h.recovery_dtbo_size:
            h.recovery_dtbo_offset = align(len(kernel), h.page_size) + h.page_size
            # offset counts header page + kernel pages + ramdisk pages + second pages
            ps = h.page_size
            h.recovery_dtbo_offset = ps + align(len(kernel), ps) + \
                align(len(ramdisk), ps) + align(len(second), ps)
        else:
            h.recovery_dtbo_offset = 0
    if hv >= 2 and h.dtb_size == 0:
        h.dtb_addr = 0
    if not keep_id:
        h.id = compute_boot_id(kernel, ramdisk, second, recovery_dtbo, dtb, hv)
    page = h.to_page()
    out = bytearray()
    out += page
    for name, blob in (("kernel", kernel), ("ramdisk", ramdisk),
                       ("second", second)):
        out += blob
        out += b"\x00" * (align(len(blob), h.page_size) - len(blob))
    if hv >= 1:
        out += recovery_dtbo
        if h.page_size and len(recovery_dtbo):
            out += b"\x00" * (align(len(recovery_dtbo), h.page_size) -
                              len(recovery_dtbo))
    if hv >= 2:
        out += dtb
        if len(dtb):
            out += b"\x00" * (align(len(dtb), h.page_size) - len(dtb))
    if pad_to_partition:
        if not partition_size:
            raise BootImageError("--pad requires --partition-size")
        if len(out) > partition_size:
            raise BootImageError(
                f"image {len(out)} B exceeds partition size {partition_size} B")
        out += b"\x00" * (partition_size - len(out))
    report = {
        "image_size": len(out),
        "header_version": hv,
        "page_size": h.page_size,
        "id": h.id.hex(),
        "sections": {
            "kernel": {"size": len(kernel), "md5": md5hex(kernel)},
            "ramdisk": {"size": len(ramdisk), "md5": md5hex(ramdisk)},
            "second": {"size": len(second), "md5": md5hex(second)},
        },
        "sections_end": len(out) - (partition_size - len(out)
                                    if pad_to_partition and partition_size
                                    else 0),
        "partition_size": partition_size,
        "padded": bool(pad_to_partition),
    }
    if hv >= 1:
        report["sections"]["recovery_dtbo"] = {
            "size": len(recovery_dtbo), "md5": md5hex(recovery_dtbo)}
    if hv >= 2:
        report["sections"]["dtb"] = {
            "size": len(dtb), "md5": md5hex(dtb)}
    return bytes(out), report


def verify_image_bytes(data: bytes, header: BootHeader,
                       kernel: bytes, ramdisk: bytes,
                       report: Optional[Dict[str, Any]] = None,
                       keep_id: bool = False) -> Dict[str, Any]:
    """Re-parse a freshly built image and compare it against the inputs."""
    img = BootImage.parse(data)
    checks: Dict[str, Any] = {"ok": True, "problems": []}

    def check(cond: bool, msg: str, detail: str = "") -> None:
        if not cond:
            checks["ok"] = False
            checks["problems"].append(msg + (f" ({detail})" if detail else ""))

    check(img.header.header_version == header.header_version,
          f"header_version {img.header.header_version} != {header.header_version}")
    check(img.header.page_size == header.page_size,
          f"page_size {img.header.page_size} != {header.page_size}")
    check(img.kernel == kernel, "kernel bytes changed during repack")
    check(img.ramdisk == ramdisk, "ramdisk bytes changed during repack")
    check(img.offsets()["kernel"] == img.header.page_size,
          "kernel not at first page boundary")
    expected_id = report.get("id") if report else None
    expected_id = expected_id or header.id.hex()
    check(img.header.id.hex() == expected_id,
          "image id differs from the built header id",
          f"{img.header.id.hex()} != {expected_id}")
    if not keep_id:
        check(img.id_valid(), "image id is not self-consistent")
    for name in img.present_sections():
        check(img.offsets()[name] % img.header.page_size == 0,
              f"{name} offset is not page aligned")
    checks["image_size"] = len(data)
    checks["sections_end"] = img.sections_end
    checks["trailing_bytes"] = len(data) - img.sections_end
    checks["md5"] = md5hex(data)
    checks["section_md5"] = {
        name: md5hex(img.section(name)) for name in img.present_sections()}
    if report:
        checks["report"] = report
    return checks


def prepare_blob(path: str, default_codec: Optional[str],
                 force_codec: Optional[str] = None,
                 what: str = "section") -> Tuple[bytes, Dict[str, Any]]:
    """Read a section input file and normalise it to the final stored blob.

    * If the file already carries a known compressed/raw-cpio signature it is
      used byte-for-byte (unless ``force_codec`` asks to transcode).
    * If the file is raw (e.g. a kernel ``Image`` or an uncompressed cpio),
      it is compressed with ``force_codec`` or ``default_codec``.
    """
    with open(path, "rb") as f:
        data = f.read()
    detected = detect_compression(data)
    info: Dict[str, Any] = {
        "path": path, "size": len(data), "detected": detected,
        "stored_size": len(data), "codec": detected, "transcoded": False,
    }
    raw_cpio = detected == "cpio" and what in ("ramdisk",)
    if detected is not None and not raw_cpio:
        if force_codec and force_codec not in ("auto", None) and \
                force_codec != detected and detected != "cpio":
            payload = decompress(data, detected)
            data = compress(payload, force_codec)
            info.update(stored_size=len(data), codec=force_codec,
                        transcoded=True)
        else:
            info["codec"] = detected
        return data, info
    if detected == "cpio":
        # raw cpio ramdisk: fall through to the compression path
        info["detected_raw_cpio"] = True
    codec = force_codec if force_codec not in (None, "auto") else default_codec
    if codec in (None, "none", "raw"):
        info.update(stored_size=len(data), codec=None,
                    note=f"{what} stored uncompressed")
        return data, info
    data = compress(data, codec)
    info.update(stored_size=len(data), codec=codec)
    return data, info


def default_ramdisk_codec(base: Optional[BootImage]) -> Optional[str]:
    if base is None:
        return "gzip"
    codec = detect_compression(base.ramdisk)
    if codec in (None, "cpio"):
        return "gzip"
    return codec


def resolve_header(args: argparse.Namespace) -> Tuple[BootHeader, Optional[BootImage]]:
    base: Optional[BootImage] = None
    if getattr(args, "base", None):
        base = BootImage.from_file(args.base)
        header = replace(base.header)
        header.raw = base.header.raw
    elif getattr(args, "header_json", None):
        with open(args.header_json, "r", encoding="utf-8") as f:
            fields = json.load(f)
        # accept either header-fields.json or header.json (same fields are
        # present in header.json at the top level)
        header = BootHeader.from_dict(fields)
    else:
        header = BootHeader(page_size=getattr(args, "pagesize", None) or 4096)

    # explicit field overrides -------------------------------------------------
    a = args
    if getattr(a, "pagesize", None):
        header.page_size = int(a.pagesize)
    if getattr(a, "header_version", None) is not None:
        header.header_version = int(a.header_version)
    base_addr = parse_int(a.base_addr) if getattr(a, "base_addr", None) else None
    off_defaults = {
        "kernel_offset": 0x8000,
        "ramdisk_offset": 0x1000000,
        "second_offset": 0xF00000,
        "tags_offset": 0x100,
    }
    addr_fields = {
        "kernel_addr": "kernel_offset",
        "ramdisk_addr": "ramdisk_offset",
        "second_addr": "second_offset",
        "tags_addr": "tags_offset",
    }
    for addr_name, off_name in addr_fields.items():
        abs_val = getattr(a, addr_name, None)
        off_val = getattr(a, off_name, None)
        if abs_val:
            setattr(header, addr_name, parse_int(abs_val))
        elif off_val:
            base_for_off = base_addr if base_addr is not None else 0
            setattr(header, addr_name, base_for_off + parse_int(off_val))
    if getattr(a, "dtb_addr", None):
        header.dtb_addr = parse_int(a.dtb_addr)
    if getattr(a, "cmdline", None) is not None:
        header.cmdline = a.cmdline.encode("utf-8")[:BOOT_ARGS_SIZE]
    if getattr(a, "extra_cmdline", None) is not None:
        header.extra_cmdline = a.extra_cmdline.encode("utf-8")[:BOOT_EXTRA_ARGS_SIZE]
    if getattr(a, "name", None) is not None:
        header.name = a.name.encode("utf-8")[:BOOT_NAME_SIZE]
    if getattr(a, "os_version", None) is not None:
        header.os_version = parse_os_version(a.os_version)
    return header, base


def parse_os_version(text: str) -> int:
    text = str(text).strip()
    m = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)", text)
    if m:
        major, minor, patch = (int(x) for x in m.groups())
        if minor > 127 or patch > 127:
            raise BootImageError(
                "os version parts must fit in 7 bits (version<<11|patch_level)")
        return (major << 25) | (minor << 18) | (patch << 11)
    m = re.fullmatch(r"(\d+)/(\d+)", text)
    if m:
        return (int(m.group(1)) << 11) | int(m.group(2))
    return parse_int(text)


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def _write_file_atomic(path: str, data: bytes) -> None:
    tmp = path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, path)


def cmd_info(args: argparse.Namespace) -> int:
    img = BootImage.from_file(args.image)
    info = img.info(deep=True)
    if args.json:
        print(json.dumps(info, indent=2, ensure_ascii=False))
        return 0
    print(f"file            : {info['path']}")
    print(f"size            : {human(info['file_size'])}  md5 {info['file_md5']}")
    print(f"magic           : {info['magic']!r}")
    print(f"header          : {info['header_version_name']} "
          f"(page_size {info['page_size']}, os_version "
          f"{info['os_version_hex']})")
    print(f"id              : {info['id']} "
          f"({'VALID' if info['id_valid'] else 'MISMATCH'})")
    print(f"cmdline         : {info['cmdline']}")
    print(f"load addresses  : kernel={info['kernel_addr']} "
          f"ramdisk={info['ramdisk_addr']} tags={info['tags_addr']} "
          f"second={info['second_addr']}")
    print("sections:")
    for name, sec in info["sections"].items():
        extra = ""
        if sec.get("codec"):
            extra = (f" codec={sec['codec']} "
                     f"decompressed={sec['decompressed_size']} "
                     f"trailing={sec['trailing_bytes']}")
        print(f"  {name:13s} off={sec['offset']:>10d} size={sec['size']:>10d} "
              f"md5={sec['md5']}{extra}")
    print(f"sections end    : {info['sections_end']} "
          f"(padded to page); file trailing bytes "
          f"{info['trailing_bytes']} (nonzero {info['trailing_nonzero_bytes']})")
    for w in info["warnings"]:
        print(f"warning         : {w}")
    return 0


def cmd_unpack(args: argparse.Namespace) -> int:
    img = BootImage.from_file(args.image)
    result = img.unpack(args.output,
                        decompress_sections=args.decompress,
                        extract_ramdisk=args.extract_ramdisk)
    print(f"unpacked {args.image} -> {args.output}")
    for name, path in result["written"].items():
        print(f"  {name:18s} {path}")
    return 0


def cmd_repack(args: argparse.Namespace) -> int:
    header, base = resolve_header(args)

    # --- kernel ---------------------------------------------------------
    if getattr(args, "kernel_from", None):
        kimg = BootImage.from_file(args.kernel_from)
        kernel = kimg.kernel
        kernel_info = {"source": f"kernel blob of {args.kernel_from}",
                       "size": len(kernel),
                       "codec": detect_compression(kernel),
                       "md5": md5hex(kernel)}
    elif args.kernel:
        kernel, kernel_info = prepare_blob(
            args.kernel, default_codec="gzip",
            force_codec=args.compress_kernel, what="kernel")
    elif base is not None:
        kernel = base.kernel
        kernel_info = {"source": "base image", "size": len(kernel),
                       "codec": detect_compression(kernel)}
    else:
        raise BootImageError("--kernel is required when no --base is given")

    # --- ramdisk --------------------------------------------------------
    ramdisk_default = default_ramdisk_codec(base)
    if getattr(args, "ramdisk_from", None):
        rimg = BootImage.from_file(args.ramdisk_from)
        ramdisk = rimg.ramdisk
        ramdisk_info = {"source": f"ramdisk blob of {args.ramdisk_from}",
                        "size": len(ramdisk),
                        "codec": detect_compression(ramdisk),
                        "md5": md5hex(ramdisk)}
    elif args.ramdisk:
        ramdisk, ramdisk_info = prepare_blob(
            args.ramdisk, default_codec=ramdisk_default,
            force_codec=args.compress_ramdisk, what="ramdisk")
    elif base is not None:
        ramdisk = base.ramdisk
        ramdisk_info = {"source": "base image", "size": len(ramdisk),
                        "codec": detect_compression(ramdisk)}
    else:
        raise BootImageError("--ramdisk is required when no --base is given")

    # --- misc sections --------------------------------------------------
    def pick(name: str, arg_val: Optional[str]) -> bytes:
        if arg_val:
            return prepare_blob(arg_val, None, None, what=name)[0]
        if base is not None and name in base.present_sections():
            return base.section(name)
        return b""

    second = pick("second", args.second)
    recovery_dtbo = pick("recovery_dtbo", args.recovery_dtbo)
    dtb = pick("dtb", args.dtb)

    if header.header_version == 0 and (recovery_dtbo or dtb):
        raise BootImageError("header v0 cannot carry recovery_dtbo/dtb")

    # warn when a manually compressed blob does not keep the base format
    if base is not None and ramdisk_info.get("codec") and \
            detect_compression(base.ramdisk) and \
            ramdisk_info["codec"] != detect_compression(base.ramdisk) and \
            not args.compress_ramdisk:
        print(f"warning: ramdisk codec {ramdisk_info['codec']} differs from "
              f"base image ({detect_compression(base.ramdisk)})",
              file=sys.stderr)

    image, report = build_image(
        header, kernel, ramdisk, second, recovery_dtbo, dtb,
        keep_id=args.keep_id,
        partition_size=args.partition_size,
        pad_to_partition=args.pad)
    if args.partition_size and len(image) > args.partition_size:
        raise BootImageError(
            f"built image {len(image)} B exceeds --partition-size "
            f"{args.partition_size} B")
    checks = verify_image_bytes(image, header, kernel, ramdisk, report,
                                keep_id=args.keep_id)
    if args.output:
        _write_file_atomic(args.output, image)
        print(f"wrote {args.output} ({human(len(image))})")
    else:
        sys.stdout.buffer.write(image)
        print(f"\nwrote image to stdout ({human(len(image))})", file=sys.stderr)
    print(f"  kernel  {len(kernel):>10d} B  codec={kernel_info.get('codec')}  "
          f"md5={md5hex(kernel)}")
    print(f"  ramdisk {len(ramdisk):>10d} B  codec={ramdisk_info.get('codec')}  "
          f"md5={md5hex(ramdisk)}")
    print(f"  header  v{header.header_version} page={header.page_size} "
          f"id={report['id']}")
    print(f"  verify  {'OK' if checks['ok'] else 'FAILED'}"
          + ("" if checks["ok"] else f"  {checks['problems']}"))
    if args.partition_size:
        print(f"  size    {len(image)} / {args.partition_size} B "
              f"({len(image)*100.0/args.partition_size:.1f}% of partition)")
    if not checks["ok"]:
        raise BootImageError("repack self-verification failed: "
                             + "; ".join(checks["problems"]))
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="bootimg.py",
        description="Pure-Python Android boot/recovery image (bootimg v0/v1/v2) "
                    "unpacker/repacker with gzip/lz4/xz/bzip2/zstd auto-detect.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__.split("CLI examples")[-1])
    sub = p.add_subparsers(dest="cmd", required=True)

    pi = sub.add_parser("info", help="print header/layout/compression info")
    pi.add_argument("image")
    pi.add_argument("--json", action="store_true", help="machine-readable output")
    pi.set_defaults(func=cmd_info)

    pu = sub.add_parser("unpack", help="extract section blobs + header json")
    pu.add_argument("image")
    pu.add_argument("-o", "--output", required=True, help="output directory")
    pu.add_argument("--decompress", action="store_true",
                    help="also write kernel.decompressed / ramdisk.cpio")
    pu.add_argument("--extract-ramdisk", action="store_true",
                    help="also extract the cpio ramdisk tree to ramdisk_root/")
    pu.set_defaults(func=cmd_unpack)

    pr = sub.add_parser("repack", help="build/rebuild an image")
    pr.add_argument("-o", "--output", help="output image (default: stdout)")
    pr.add_argument("--base", help="base image: inherit header fields and "
                                   "unspecified sections")
    pr.add_argument("--header-json", help="header.json / header-fields.json "
                                          "produced by unpack")
    pr.add_argument("--kernel", help="kernel blob (compressed Image.gz[.dtb] "
                                     "or raw Image)")
    pr.add_argument("--kernel-from", dest="kernel_from", metavar="IMAGE",
                    help="take the kernel blob from another boot image "
                         "(e.g. hybrid: --base twrp.img --kernel-from recovery.img)")
    pr.add_argument("--ramdisk", help="ramdisk blob (compressed cpio or raw cpio)")
    pr.add_argument("--ramdisk-from", dest="ramdisk_from", metavar="IMAGE",
                    help="take the ramdisk blob from another boot image "
                         "(e.g. hybrid: --base recovery.img --ramdisk-from twrp.img)")
    pr.add_argument("--second", help="second stage blob")
    pr.add_argument("--recovery-dtbo", dest="recovery_dtbo",
                    help="recovery dtbo blob (header v1+)")
    pr.add_argument("--dtb", help="dtb blob (header v2)")
    pr.add_argument("--cmdline", help="kernel cmdline (<=511 chars)")
    pr.add_argument("--extra-cmdline", dest="extra_cmdline",
                    help="extra cmdline (<=1023 chars)")
    pr.add_argument("--name", help="product name (<=15 chars)")
    pr.add_argument("--os-version",
                    help="raw os_version u32, or '8.0.0', or 'version/patch'")
    pr.add_argument("--header-version", dest="header_version", type=int,
                    choices=(0, 1, 2), help="boot header version (default: keep)")
    pr.add_argument("--pagesize", type=int, help="flash page size")
    pr.add_argument("--base-addr", dest="base_addr",
                    help="load base address used with the *_offset options")
    pr.add_argument("--kernel-addr", dest="kernel_addr", help="absolute kernel addr")
    pr.add_argument("--ramdisk-addr", dest="ramdisk_addr", help="absolute ramdisk addr")
    pr.add_argument("--second-addr", dest="second_addr", help="absolute second addr")
    pr.add_argument("--tags-addr", dest="tags_addr", help="absolute tags addr")
    pr.add_argument("--dtb-addr", dest="dtb_addr", help="absolute dtb addr (v2)")
    pr.add_argument("--kernel-offset", dest="kernel_offset")
    pr.add_argument("--ramdisk-offset", dest="ramdisk_offset")
    pr.add_argument("--second-offset", dest="second_offset")
    pr.add_argument("--tags-offset", dest="tags_offset")
    pr.add_argument("--compress-kernel", dest="compress_kernel",
                    choices=("auto", "none", "gzip", "lz4-legacy", "lz4-frame",
                             "xz", "bzip2", "zstd"),
                    default="auto", help="codec for a raw kernel input")
    pr.add_argument("--compress-ramdisk", dest="compress_ramdisk",
                    choices=("auto", "none", "gzip", "lz4-legacy", "lz4-frame",
                             "xz", "bzip2", "zstd"),
                    default="auto", help="codec for a raw ramdisk input "
                                         "(default: keep base image codec)")
    pr.add_argument("--keep-id", action="store_true",
                    help="keep the base image id (default: recompute)")
    pr.add_argument("--partition-size", type=int,
                    help="check output against a partition size (e.g. 67108864)")
    pr.add_argument("--pad", action="store_true",
                    help="zero-pad output to --partition-size")
    pr.set_defaults(func=cmd_repack)
    return p


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except BootImageError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except FileNotFoundError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
