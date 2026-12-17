#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Inject a payload directory into an Android recovery image (sagit/mi6).

Pipeline (all in memory, no root, no external unpack tools):

    base recovery.img
      -> bootimg header + kernel blob + compressed ramdisk blob
      -> decompress ramdisk (gzip/lz4/xz/... auto-detected)
      -> cpio newc archive in memory
      -> apply: injection directory overlay, delete patterns, in-place appends,
                spec attribute overrides (/mode/uid/gid/mtime)
      -> reserialise cpio, recompress with the *same* codec as the base image
      -> rebuild the boot image with the original header (all load addresses,
         cmdline, os_version, page size preserved; only ramdisk_size/id change)
      -> hard size check against the recovery partition size (default 64 MiB)
      -> re-parse the produced image and verify byte-level content of ALL
         ramdisk entries against the expected archive, kernel identical, etc.

The injection directory is overlaid as follows (paths inside the image):
    files    -> replaced/added, mode/uid/gid from source file or spec
    dirs     -> created as needed (0755 root:root), existing dirs kept
    symlinks -> recreated as symlinks (target read with readlink)
New entries are deterministic: mtime=0, uid/gid=0 unless the spec says
otherwise, so repeated builds produce identical images.

Spec file (JSON, all keys optional)::

    {
      "defaults": {"file": {"mode": "0644", "uid": 0, "gid": 0, "mtime": 0},
                    "dir":  {"mode": "0755"},
                    "symlink": {"uid": 0, "gid": 0}},
      "files": {
        "/sbin/qca_cld3_wlan.ko": {"mode": "0644"},
        "/sbin/wpa_supplicant":   {"mode": "0755"},
        "/sbin/iw":               {"mode": "0755"},
        "/sbin/wifi-load-recovery.sh": {"mode": "0755"},
        "/etc/wifi/WCNSS_qcom_cfg.ini": {"mode": "0644"}
      },
      "attrs": {"/sbin": {"mode": "0750"}},
      "delete": ["/sbin/charger", "/sbin/*.debug"],
      "append": {"/init.recovery.qcom.rc": "/tmp/netrec-init-fragment.rc"}
    }

Usage examples::

    python3 inject-netrec.py --base twrp.img --inject /tmp/netrec-inject \
        -o /tmp/netrec.img --partition-size 67108864

    python3 inject-netrec.py --base twrp.img --inject /tmp/netrec-inject \
        --delete '/sbin/charger' \
        --append /tmp/netrec-init-fragment.rc:/init.recovery.qcom.rc \
        --spec spec.json -o /tmp/netrec.img

Notes:
    * default output is a compact image (sections end at a page boundary);
      ``--pad`` zero-fills the image up to ``--partition-size``.  Both build
      verification and standalone ``--verify`` accept an all-zero tail, and a
      padded build additionally verifies that the image fills the partition.
    * ``--no-verify`` really skips the post-build verification; the JSON
      report then records ``"verify": {"ok": null, "skipped": true, ...}``.
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
import shutil
import stat as statmod
import sys
import tempfile
from typing import Any, Dict, List, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import bootimg                                   # noqa: E402  (local module)
import cpio_newc                                 # noqa: E402  (local module)

DEFAULT_PARTITION_SIZE = 67108864                # sagit recovery/boot partition
S_IFMT = 0o170000
S_IFREG = 0o100000
S_IFDIR = 0o040000
S_IFLNK = 0o120000


class InjectError(Exception):
    """Bad arguments or a failed post-build verification."""


# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------

def md5hex(data: bytes) -> str:
    return hashlib.md5(data).hexdigest()


def human(n: int) -> str:
    return f"{n} ({n / 1024 / 1024:.2f} MiB)"


def parse_mode(value: Any, default: int) -> int:
    if value is None:
        return default
    if isinstance(value, int):
        return value & 0o7777
    text = str(value).strip()
    try:
        if text.startswith("0o"):
            return int(text, 8) & 0o7777
        if text.startswith("0") and all(c in "01234567" for c in text):
            return int(text, 8) & 0o7777
        return int(text, 0) & 0o7777
    except ValueError:
        raise InjectError(f"cannot parse mode {value!r}")


def entry_digest(entry: cpio_newc.CpioEntry) -> Dict[str, Any]:
    return {
        "type": entry.type_name,
        "mode": entry.perm,
        "uid": entry.uid,
        "gid": entry.gid,
        "size": len(entry.data),
        "md5": md5hex(entry.data),
        "link": entry.link_target,
    }


def load_spec(path: Optional[str]) -> Dict[str, Any]:
    spec: Dict[str, Any] = {"defaults": {}, "files": {}, "attrs": {},
                            "delete": [], "append": {}}
    if not path:
        return spec
    with open(path, "r", encoding="utf-8") as f:
        raw = json.load(f)
    for key in spec:
        if key in raw:
            if key in ("delete",):
                spec[key].extend(raw[key])
            elif key == "defaults":
                spec[key].update(raw[key])
            else:
                spec[key].update(raw[key])
    # normalise file/attrs keys to archive-relative paths
    for key in ("files", "attrs"):
        spec[key] = {cpio_newc.normalize_path(k): v
                     for k, v in spec[key].items()}
    return spec


def spec_attrs(spec: Dict[str, Any], path: str, kind: str) -> Dict[str, Any]:
    """Resolve attributes for one archive path: explicit > kind default > {}."""
    attrs: Dict[str, Any] = {}
    defaults = spec.get("defaults", {})
    if kind in defaults:
        attrs.update(defaults[kind])
    merged = dict(spec.get("files", {}).get(path, {}))
    merged.update(spec.get("attrs", {}).get(path, {}))
    attrs.update(merged)
    return attrs


def apply_attrs(entry: cpio_newc.CpioEntry, attrs: Dict[str, Any]) -> None:
    if "mode" in attrs:
        perm = parse_mode(attrs["mode"], entry.perm)
        entry.mode = (entry.mode & S_IFMT) | perm
    if "uid" in attrs:
        entry.uid = int(attrs["uid"])
    if "gid" in attrs:
        entry.gid = int(attrs["gid"])
    if "mtime" in attrs:
        entry.mtime = int(attrs["mtime"])


# --------------------------------------------------------------------------
# injection
# --------------------------------------------------------------------------

def overlay_directory(archive: cpio_newc.CpioArchive, inject_dir: str,
                      spec: Dict[str, Any]) -> Dict[str, Any]:
    """Overlay a host directory tree onto the cpio archive."""
    inject_dir = os.path.abspath(inject_dir)
    if not os.path.isdir(inject_dir):
        raise InjectError(f"--inject directory does not exist: {inject_dir}")

    stats = {"files": 0, "dirs": 0, "symlinks": 0, "replaced": 0,
             "attrs_applied": 0, "paths": []}

    def rel(full: str) -> str:
        return os.path.relpath(full, inject_dir).replace(os.sep, "/")

    dir_rels: List[str] = []
    file_rels: List[str] = []
    link_rels: List[str] = []
    for dirpath, dirnames, filenames in os.walk(inject_dir, followlinks=False):
        for d in list(dirnames):
            full = os.path.join(dirpath, d)
            if os.path.islink(full):
                link_rels.append(rel(full))
                dirnames.remove(d)
            else:
                dir_rels.append(rel(full))
        for fn in filenames:
            full = os.path.join(dirpath, fn)
            if os.path.islink(full):
                link_rels.append(rel(full))
            else:
                file_rels.append(rel(full))

    # 1) directories (sorted: parents before children)
    for d in sorted(dir_rels):
        full = os.path.join(inject_dir, d)
        attrs = spec_attrs(spec, d, "dir")
        mode = parse_mode(attrs.get("mode"), os.lstat(full).st_mode & 0o7777)
        archive.upsert_dir(d, mode=mode,
                           uid=int(attrs.get("uid", 0)),
                           gid=int(attrs.get("gid", 0)),
                           mtime=int(attrs.get("mtime", 0)))
        if attrs:
            stats["attrs_applied"] += 1
        stats["dirs"] += 1
        stats["paths"].append(("/" + d, "dir"))

    # 2) symlinks
    for l in sorted(link_rels):
        full = os.path.join(inject_dir, l)
        attrs = spec_attrs(spec, l, "symlink")
        target = os.readlink(full)
        archive.upsert_symlink(
            l, target, uid=int(attrs.get("uid", 0)),
            gid=int(attrs.get("gid", 0)), mtime=int(attrs.get("mtime", 0)))
        stats["symlinks"] += 1
        stats["paths"].append(("/" + l, "symlink"))

    # 3) regular files
    for f in sorted(file_rels):
        full = os.path.join(inject_dir, f)
        st = os.lstat(full)
        if not statmod.S_ISREG(st.st_mode):
            raise InjectError(f"unsupported file type in inject dir: {f}")
        attrs = spec_attrs(spec, f, "file")
        mode = parse_mode(attrs.get("mode"), st.st_mode & 0o7777)
        if not mode:
            mode = 0o644
        existed = archive.get(f) is not None
        with open(full, "rb") as fh:
            payload = fh.read()
        entry = archive.upsert_file(
            f, payload, mode=S_IFREG | mode,
            uid=int(attrs.get("uid", 0)), gid=int(attrs.get("gid", 0)),
            mtime=int(attrs.get("mtime", 0)))
        apply_attrs(entry, attrs)
        if existed:
            stats["replaced"] += 1
        stats["files"] += 1
        stats["paths"].append(("/" + f, "file"))
    return stats


def apply_attrs_map(archive: cpio_newc.CpioArchive,
                    spec: Dict[str, Any]) -> List[Dict[str, Any]]:
    applied = []
    for path, attrs in spec.get("attrs", {}).items():
        entry = archive.get(path)
        if entry is None:
            raise InjectError(
                f"spec attrs given for {path!r} but it does not exist in the "
                f"base ramdisk (use the injection directory to add it)")
        before = entry_digest(entry)
        apply_attrs(entry, attrs)
        applied.append({"path": "/" + path, "before": before["mode"],
                        "after": entry.perm})
    return applied


def do_appends(archive: cpio_newc.CpioArchive,
               pairs: List[Tuple[str, str]],
               ensure_newline: bool = True) -> List[Dict[str, Any]]:
    out = []
    for src, target in pairs:
        if not os.path.isfile(src):
            raise InjectError(f"append source not found: {src}")
        tpath = cpio_newc.normalize_path(target)
        entry = archive.get(tpath)
        if entry is None:
            raise InjectError(
                f"append target {tpath!r} not found in base ramdisk "
                f"(create an empty file first or use the injection dir)")
        with open(src, "rb") as f:
            extra = f.read()
        before = len(entry.data)
        archive.append_data(tpath, extra, ensure_newline=ensure_newline)
        out.append({"target": "/" + tpath, "source": os.path.abspath(src),
                    "before": before, "after": len(entry.data),
                    "appended": len(entry.data) - before})
    return out


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

def run(args: argparse.Namespace) -> int:
    partition_size = int(args.partition_size)
    if partition_size <= 0:
        raise InjectError("--partition-size must be positive")

    # ---- base image ----------------------------------------------------
    base = bootimg.BootImage.from_file(args.base)
    if base.header.header_version not in (0, 1, 2):
        raise InjectError(
            f"unsupported boot header version {base.header.header_version}")
    base_ramdisk_codec = bootimg.detect_compression(base.ramdisk)
    if base_ramdisk_codec in (None,):
        raise InjectError(
            "base ramdisk is not compressed (raw cpio); refusing to guess")
    if base_ramdisk_codec == "cpio":
        base_ramdisk_codec = None
    out_codec = args.compress if args.compress != "auto" else base_ramdisk_codec

    print(f"base image      : {args.base}")
    print(f"                   size {human(len(base.data))}, header "
          f"v{base.header.header_version}, page {base.header.page_size}, "
          f"kernel {human(len(base.kernel))} "
          f"({bootimg.detect_compression(base.kernel)}), "
          f"ramdisk {human(len(base.ramdisk))} ({base_ramdisk_codec})")

    # hybrid mode: keep the base header/cmdline (e.g. TWRP) but take the
    # kernel blob from another image (e.g. stock recovery => matching vermagic
    # for the stock wlan.ko module)
    if args.kernel_from:
        kimg = bootimg.BootImage.from_file(args.kernel_from)
        kernel = kimg.kernel
        kernel_source = {
            "path": os.path.abspath(args.kernel_from),
            "md5": md5hex(kernel),
            "size": len(kernel),
            "codec": bootimg.detect_compression(kernel),
            "from_image_md5": md5hex(kimg.data),
        }
        print(f"kernel source   : {args.kernel_from} (hybrid)")
        print(f"                   size {human(len(kernel))}, md5 "
              f"{kernel_source['md5']}, codec {kernel_source['codec']}")
    else:
        kernel = base.kernel
        kernel_source = {"path": None, "md5": md5hex(kernel),
                         "size": len(kernel),
                         "codec": bootimg.detect_compression(kernel)}
        print(f"kernel source   : base image ({kernel_source['md5']})")

    # ---- unsquash the ramdisk -----------------------------------------
    cpio_data = bootimg.decompress(base.ramdisk, base_ramdisk_codec)
    archive = cpio_newc.CpioArchive.parse(cpio_data, strict=True)
    if archive.warnings:
        for w in archive.warnings:
            print(f"warning         : {w}")
    originals = {e.name: entry_digest(e) for e in archive.entries}
    summary_before = archive.summary()
    print(f"ramdisk payload : {human(len(cpio_data))} cpio, "
          f"{summary_before['entries']} entries {summary_before['types']}, "
          f"codec {base_ramdisk_codec}")

    # ---- operations ----------------------------------------------------
    spec = load_spec(args.spec)
    delete_patterns = list(spec.get("delete", [])) + list(args.delete or [])
    appends: List[Tuple[str, str]] = []
    for pair in args.append or []:
        if ":" not in pair:
            raise InjectError(
                f"--append expects SRC:TARGET, got {pair!r}")
        src, target = pair.rsplit(":", 1)
        appends.append((src, target))
    for target, src in spec.get("append", {}).items():
        appends.append((src, target))

    removed: List[str] = []
    if delete_patterns:
        removed = archive.remove_patterns(delete_patterns)
        print(f"deleted         : {len(removed)} entries "
              f"{removed[:8]}{'...' if len(removed) > 8 else ''}")

    overlay = {"files": 0, "dirs": 0, "symlinks": 0}
    if args.inject:
        overlay = overlay_directory(archive, args.inject, spec)
        print(f"injected        : {overlay['files']} files, "
              f"{overlay['dirs']} dirs, {overlay['symlinks']} symlinks "
              f"({overlay['replaced']} replaced existing entries)")

    attrs_applied = apply_attrs_map(archive, spec)
    for item in attrs_applied:
        print(f"chmod/chown     : {item['path']} mode "
              f"0o{item['before']:04o} -> 0o{item['after']:04o}")

    append_info = do_appends(archive, appends,
                             ensure_newline=not args.no_ensure_newline)
    for item in append_info:
        print(f"appended        : {item['target']} += {item['appended']} B "
              f"(from {item['source']})")

    # ---- reserialise ---------------------------------------------------
    new_cpio = archive.to_bytes()
    new_ramdisk = bootimg.compress(new_cpio, out_codec) if out_codec \
        else new_cpio
    summary_after = archive.summary()
    print(f"new ramdisk     : {human(len(new_cpio))} cpio, "
          f"{summary_after['entries']} entries, -> "
          f"{human(len(new_ramdisk))} blob ({out_codec})")

    # ---- rebuild image -------------------------------------------------
    image, build_report = bootimg.build_image(
        base.header, kernel, new_ramdisk, base.second,
        base.recovery_dtbo, base.dtb,
        keep_id=False,
        partition_size=partition_size,
        pad_to_partition=args.pad)
    print(f"new image       : {human(len(image))} / "
          f"{human(partition_size)} partition "
          f"({len(image) * 100.0 / partition_size:.1f}%)")
    if len(image) > partition_size:
        raise InjectError(
            f"FATAL: new image ({len(image)} B) exceeds the recovery "
            f"partition size ({partition_size} B) by {len(image)-partition_size} B")
    if not args.pad:
        # remaining slack in the partition for dd-style writes
        print(f"partition slack : {human(partition_size - len(image))} "
              f"(image is not zero-padded; writing {len(image)} B is enough)")

    # ---- verification --------------------------------------------------
    if args.no_verify:
        verify: Dict[str, Any] = {"ok": None, "skipped": True,
                                  "reason": "--no-verify"}
    else:
        verify = verify_output(image, base, archive, originals,
                               removed, out_codec, partition_size,
                               expected_kernel=kernel, padded=args.pad)
    report = {
        "base_image": os.path.abspath(args.base),
        "base_image_md5": md5hex(base.data),
        "base_image_size": len(base.data),
        "base_header_version": base.header.header_version,
        "base_page_size": base.header.page_size,
        "base_kernel_md5": md5hex(base.kernel),
        "kernel_source": kernel_source,
        "base_ramdisk_codec": base_ramdisk_codec,
        "output_codec": out_codec,
        "output": os.path.abspath(args.output) if args.output else None,
        "output_size": len(image),
        "output_md5": md5hex(image),
        "partition_size": partition_size,
        "partition_usage": len(image) / partition_size,
        "ramdisk_cpio_before": len(cpio_data),
        "ramdisk_cpio_after": len(new_cpio),
        "ramdisk_blob_before": len(base.ramdisk),
        "ramdisk_blob_after": len(new_ramdisk),
        "entries_before": summary_before["entries"],
        "entries_after": summary_after["entries"],
        "deleted": removed,
        "injected": overlay,
        "attrs_applied": attrs_applied,
        "appended": append_info,
        "header": build_report,
        "verify": verify,
    }
    if args.report:
        with open(args.report, "w", encoding="utf-8") as f:
            json.dump(report, f, indent=2, ensure_ascii=False)
            f.write("\n")
        print(f"report          : {args.report}")

    if not verify.get("skipped") and not verify["ok"]:
        raise InjectError("post-build verification FAILED: " +
                          "; ".join(verify["problems"][:10]))

    if args.dry_run:
        print("dry-run         : image NOT written (--dry-run)")
    elif args.output:
        bootimg._write_file_atomic(args.output, image)
        print(f"wrote           : {args.output} ({human(len(image))})")
    if verify.get("skipped"):
        print("verify          : SKIPPED (--no-verify) — post-build "
              "verification was NOT run")
    else:
        print("verify          : OK — "
              f"kernel identical, {verify['unchanged_entries']} unchanged "
              f"entries byte-identical, {verify['expected_entries']} expected "
              f"entries match, header fields preserved"
              + (", zero padding verified" if verify.get("padded") else ""))
    return 0


def verify_output(image: bytes,
                  base: bootimg.BootImage,
                  expected_archive: cpio_newc.CpioArchive,
                  originals: Dict[str, Dict[str, Any]],
                  removed: List[str],
                  codec: Optional[str],
                  partition_size: int,
                  expected_kernel: Optional[bytes] = None,
                  padded: bool = False) -> Dict[str, Any]:
    """Re-parse the produced image and compare everything against expectation."""
    result: Dict[str, Any] = {"ok": True, "problems": [], "checks": []}

    def check(cond: bool, what: str, detail: str = "") -> None:
        result["checks"].append({"what": what, "ok": bool(cond),
                                 "detail": detail})
        if not cond:
            result["ok"] = False
            result["problems"].append(what + (f": {detail}" if detail else ""))

    try:
        out = bootimg.BootImage.parse(image)
    except bootimg.BootImageError as exc:
        check(False, "output image parses", str(exc))
        result["unchanged_entries"] = 0
        result["expected_entries"] = 0
        return result

    check(out.header.header_version == base.header.header_version,
          "header_version preserved",
          f"{out.header.header_version} != {base.header.header_version}")
    check(out.header.page_size == base.header.page_size,
          "page_size preserved")
    check(out.header.kernel_addr == base.header.kernel_addr, "kernel_addr preserved")
    check(out.header.ramdisk_addr == base.header.ramdisk_addr, "ramdisk_addr preserved")
    check(out.header.second_addr == base.header.second_addr, "second_addr preserved")
    check(out.header.tags_addr == base.header.tags_addr, "tags_addr preserved")
    check(out.header.os_version == base.header.os_version, "os_version preserved")
    check(out.header.cmdline == base.header.cmdline, "cmdline preserved")
    check(out.header.extra_cmdline == base.header.extra_cmdline,
          "extra_cmdline preserved")
    kernel_ref = expected_kernel if expected_kernel is not None else base.kernel
    check(out.kernel == kernel_ref,
          "kernel blob byte-identical to expected source",
          f"md5 {md5hex(out.kernel)} != {md5hex(kernel_ref)}")
    check(out.id_valid(), "image id self-consistent")
    check(len(image) <= partition_size, "image fits recovery partition",
          f"{len(image)} > {partition_size}")
    trailing = image[out.sections_end:]
    if padded:
        check(len(image) == partition_size,
              "padded image fills the recovery partition",
              f"{len(image)} != {partition_size}")
        check(out.sections_end <= len(image),
              "boot sections fit inside the padded image",
              f"sections_end={out.sections_end} file={len(image)}")
        check(not any(trailing),
              "trailing bytes are all-zero padding (--pad)",
              f"{sum(1 for b in trailing if b)} non-zero byte(s) in "
              f"{len(trailing)} B tail")
        result["padded"] = True
        result["padding_bytes"] = len(trailing)
    else:
        check(out.sections_end == len(image), "no unexpected trailing bytes",
              f"sections_end={out.sections_end} file={len(image)}")
        result["padded"] = False

    # ramdisk: decompress, parse, compare every entry
    try:
        cpio_out = bootimg.decompress(out.ramdisk, bootimg.detect_compression(out.ramdisk))
        archive_out = cpio_newc.CpioArchive.parse(cpio_out, strict=True)
    except Exception as exc:                        # noqa: BLE001
        check(False, "output ramdisk decompresses/parses", str(exc))
        result["unchanged_entries"] = 0
        result["expected_entries"] = 0
        return result
    check(bootimg.detect_compression(out.ramdisk) == codec,
          "ramdisk compression format preserved",
          f"{bootimg.detect_compression(out.ramdisk)} != {codec}")
    expected = {e.name: entry_digest(e) for e in expected_archive.entries}
    actual = {e.name: entry_digest(e) for e in archive_out.entries}
    check(set(expected) == set(actual), "entry path set matches expectation",
          f"missing={sorted(set(expected)-set(actual))[:5]} "
          f"extra={sorted(set(actual)-set(expected))[:5]}")
    bad = [p for p in expected.keys() & actual.keys()
           if expected[p] != actual[p]]
    check(not bad, "all entries match expected content/attributes",
          f"bad={bad[:5]}")
    for name in removed:
        check(name not in actual, f"deleted entry /{name} is gone")

    # untouched original entries: byte-identical data and same attributes
    unchanged = 0
    changed = 0
    for name, before in originals.items():
        if name not in actual:
            continue
        if actual[name] == before:
            unchanged += 1
        else:
            changed += 1
    result["unchanged_entries"] = unchanged
    result["changed_entries"] = changed
    result["expected_entries"] = len(expected)
    result["actual_entries"] = len(actual)
    result["raw_ramdisk_blob_md5"] = md5hex(out.ramdisk)
    result["new_kernel_md5"] = md5hex(out.kernel)
    return result


# --------------------------------------------------------------------------
# standalone verification mode (--verify OUT.img)
# --------------------------------------------------------------------------

def verify_image(args: argparse.Namespace) -> int:
    """Verify an already-built netrec image (no build, read-only)."""
    path = args.verify
    partition_size = int(args.partition_size)
    img = bootimg.BootImage.from_file(path)
    print(f"image           : {path}")
    print(f"size            : {human(len(img.data))}  md5 {md5hex(img.data)}")
    print(f"header          : v{img.header.header_version} page="
          f"{img.header.page_size} os_version=0x{img.header.os_version:08x} "
          f"id={'VALID' if img.id_valid() else 'MISMATCH'}")
    print(f"load addresses  : kernel=0x{img.header.kernel_addr:x} "
          f"ramdisk=0x{img.header.ramdisk_addr:x} "
          f"tags=0x{img.header.tags_addr:x}")
    print(f"cmdline         : {img.header.cmdline.rstrip(b'\x00').decode('utf-8','replace')}")
    for name in img.present_sections():
        blob = img.section(name)
        print(f"  {name:13s} off={img.offsets()[name]:>10d} "
              f"size={len(blob):>10d} md5={md5hex(blob)} "
              f"codec={bootimg.detect_compression(blob)}")
    print(f"sections end    : {img.sections_end} / partition {partition_size}")

    checks: List[Tuple[str, bool, str]] = []

    def add(what: str, good: bool, detail: str = "") -> None:
        checks.append((what, bool(good), detail))
        print(f"  [{'PASS' if good else 'FAIL'}] {what}"
              + (f" ({detail})" if detail and not good else ""))

    add("image is a valid Android boot image", True)
    add(f"size {len(img.data)} <= partition {partition_size}",
        len(img.data) <= partition_size,
        f"{len(img.data)} > {partition_size}")
    add("boot id self-consistent", img.id_valid())
    for name in img.present_sections():
        add(f"{name} offset page-aligned",
            img.offsets()[name] % img.header.page_size == 0)
    trailing = img.trailing_bytes()
    nonzero_tail = sum(1 for b in trailing if b)
    add("no unexpected trailing bytes",
        img.sections_end == len(img.data) or nonzero_tail == 0,
        f"sections_end={img.sections_end} file={len(img.data)} "
        f"nonzero_tail={nonzero_tail}")
    if trailing:
        print(f"  padding         : {len(trailing)} B trailing bytes "
              f"({nonzero_tail} non-zero B"
              + (", all-zero tail accepted)" if nonzero_tail == 0 else ")"))

    if args.expect_kernel:
        kimg = bootimg.BootImage.from_file(args.expect_kernel)
        expected = kimg.kernel
        add(f"kernel md5 == {args.expect_kernel}",
            img.kernel == expected,
            f"{md5hex(img.kernel)} != {md5hex(expected)}")
        print(f"    expected kernel md5: {md5hex(expected)}")

    try:
        codec = bootimg.detect_compression(img.ramdisk)
        cpio_data = bootimg.decompress(img.ramdisk, codec)
        arc = cpio_newc.CpioArchive.parse(cpio_data, strict=True)
        add(f"ramdisk unpacks ({codec}, {len(arc.entries)} entries, "
            f"{len(cpio_data)} B cpio)", True)
    except Exception as exc:                      # noqa: BLE001
        arc = None
        add("ramdisk unpacks", False, str(exc))
    if arc is not None:
        for req in args.require or []:
            rel = cpio_newc.normalize_path(req)
            add(f"required entry present: /{rel}", arc.get(rel) is not None)

    ok = all(good for _, good, _ in checks)
    print(f"verify          : {'OK — all checks passed' if ok else 'FAILED'}")
    return 0 if ok else 1


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="inject-netrec.py",
        description="Inject a Wi-Fi recovery payload into a stock recovery / "
                    "TWRP Android boot image (sagit mi6).",
        epilog=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--base",
                   help="base recovery image (stock recovery.img or TWRP image); "
                        "its header (cmdline/load addresses) is preserved")
    p.add_argument("--kernel-from", dest="kernel_from", metavar="IMAGE",
                   help="hybrid mode: take the kernel blob from another boot "
                        "image (e.g. --base twrp.img --kernel-from recovery.img "
                        "puts the stock kernel under the TWRP ramdisk)")
    p.add_argument("--verify", metavar="IMAGE",
                   help="standalone verification mode: parse/check an already "
                        "built image and exit (no build)")
    p.add_argument("--expect-kernel", dest="expect_kernel", metavar="IMAGE",
                   help="with --verify: compare the output kernel blob against "
                        "this image's kernel (e.g. stock recovery.img)")
    p.add_argument("--require", action="append", metavar="PATH",
                   help="with --verify: require this ramdisk path to exist "
                        "(repeatable, e.g. --require /sbin/qca_cld3_wlan.ko)")
    p.add_argument("--inject", help="payload directory overlaid onto the ramdisk")
    p.add_argument("-o", "--output", help="output image path (required unless --dry-run)")
    p.add_argument("--spec", help="JSON spec: per-path mode/uid/gid + delete/append")
    p.add_argument("--delete", action="append", metavar="PATTERN",
                   help="remove ramdisk entries matching a glob (repeatable)")
    p.add_argument("--append", action="append", metavar="SRC:TARGET",
                   help="append a host file to a ramdisk file (repeatable)")
    p.add_argument("--no-ensure-newline", action="store_true",
                   help="do not insert a newline before appended data")
    p.add_argument("--compress", default="auto",
                   choices=("auto", "gzip", "lz4-legacy", "lz4-frame", "xz",
                            "bzip2", "zstd"),
                   help="ramdisk codec of the output image (default: keep base)")
    p.add_argument("--partition-size", type=int,
                   default=DEFAULT_PARTITION_SIZE,
                   help=f"recovery partition size in B (default: "
                        f"{DEFAULT_PARTITION_SIZE} = 64 MiB)")
    p.add_argument("--pad", action="store_true",
                   help="zero-pad the image to the partition size")
    p.add_argument("--dry-run", action="store_true",
                   help="build + verify but do not write the output image")
    p.add_argument("--no-verify", action="store_true",
                   help="skip post-build verification (not recommended)")
    p.add_argument("--report", help="write a JSON build report here")
    return p


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.verify:
        try:
            return verify_image(args)
        except (InjectError, bootimg.BootImageError, cpio_newc.CpioError) as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2
    if not args.base:
        parser.error("--base is required (or use --verify IMAGE)")
    if not args.dry_run and not args.output:
        parser.error("-o/--output is required unless --dry-run is used")
    try:
        return run(args)
    except (InjectError, bootimg.BootImageError, cpio_newc.CpioError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
