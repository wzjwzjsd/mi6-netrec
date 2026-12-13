#!/usr/bin/env python3
"""Extract one face out of a TrueType/OpenType Collection (.ttc) as a plain
.sfnt file that lv_font_conv / opentype.js can load.

lv_font_conv (opentype.js) refuses "ttcf" containers, and the host Arch
noto-fonts-cjk package ships its weights only as .ttc.  gen-fonts.sh uses
this helper to get a usable NotoSansCJKsc-Bold.otf for the bold title font
without any network access.

Usage:
    extract-ttc.py <in.ttc> <out.otf> [--face-index N] [--match SUBSTR]

--match picks the first face whose family/full name contains SUBSTR
(case-insensitive); the last --match wins.  Defaults to face 0.
"""
import struct
import sys


def read_sfnt_dir(data, off):
    """Return (sfnt_version, [(tag, checksum, offset, length), ...])."""
    (version, num_tables) = struct.unpack_from(">IH", data, off)
    tables = []
    p = off + 12
    for _ in range(num_tables):
        tag, checksum, toff, tlen = struct.unpack_from(">4sIII", data, p)
        tables.append((tag.decode("latin-1"), checksum, toff, tlen))
        p += 16
    return version, tables


def face_names(data, off):
    """Decode the 'name' table of a face -> list of strings (all nameIDs)."""
    names = []
    version, tables = read_sfnt_dir(data, off)
    name_tab = next((t for t in tables if t[0] == "name"), None)
    if not name_tab:
        return names
    _, _, noff, _ = name_tab
    count, string_off = struct.unpack_from(">HH", data, noff + 2)
    p = noff + 6
    for _ in range(count):
        pid, eid, lid, nid, length, soff = struct.unpack_from(">HHHHHH", data, p)
        p += 12
        if nid not in (1, 4, 16):
            continue
        raw = data[noff + string_off + soff: noff + string_off + soff + length]
        try:
            if pid == 3 or pid == 0:      # Windows/Unicode -> UTF-16BE
                names.append(raw.decode("utf-16-be", "replace"))
            elif pid == 1:                # Mac -> latin-1
                names.append(raw.decode("mac_roman", "replace"))
        except Exception:
            pass
    return names


def checksum(buf):
    """OpenType table checksum (sum of big-endian uint32 with zero padding)."""
    if len(buf) % 4:
        buf = buf + b"\0" * (4 - len(buf) % 4)
    total = 0
    for (v,) in struct.iter_unpack(">I", buf):
        total = (total + v) & 0xFFFFFFFF
    return total


def build_sfnt(data, off):
    version, tables = read_sfnt_dir(data, off)
    n = len(tables)
    tables = sorted(tables, key=lambda t: t[0].encode("latin-1"))
    # search params as specified by the OpenType spec
    entry = 0
    while (1 << (entry + 1)) <= n:
        entry += 1
    search_range = (1 << entry) * 16
    range_shift = n * 16 - search_range

    out = bytearray()
    out += struct.pack(">IHHHH", version, n, search_range, entry, range_shift)
    data_start = 12 + 16 * n
    body = bytearray()
    records = []
    for tag, _cs, toff, tlen in tables:
        chunk = bytearray(data[toff:toff + tlen])
        if tag == "head" and len(chunk) >= 12:
            # checkSumAdjustment is only valid for the whole font file
            struct.pack_into(">I", chunk, 8, 0)
        pad = (4 - (len(chunk) % 4)) % 4
        chunk += b"\0" * pad
        abs_off = data_start + len(body)
        records.append((tag, checksum(chunk), abs_off, tlen))
        body += chunk
    for tag, cs, abs_off, tlen in records:
        out += struct.pack(">4sIII", tag.encode("latin-1"), cs, abs_off, tlen)
    out += body
    return bytes(out)


def main(argv):
    args = [a for a in argv[1:]]
    face_index = 0
    match = None
    pos = []
    i = 0
    while i < len(args):
        if args[i] == "--face-index" and i + 1 < len(args):
            face_index = int(args[i + 1])
            i += 2
        elif args[i] == "--match" and i + 1 < len(args):
            match = args[i + 1].lower()
            i += 2
        else:
            pos.append(args[i])
            i += 1
    if len(pos) != 2:
        sys.stderr.write(__doc__)
        return 2
    src, dst = pos
    data = open(src, "rb").read()
    if data[:4] != b"ttcf":
        # already a plain sfnt: copy through (still rewrite to normalize head)
        out = build_sfnt(data, 0)
    else:
        (magic, major, minor, num_fonts) = struct.unpack_from(">4sHHI", data, 0)
        offsets = list(struct.unpack_from(">%dI" % num_fonts, data, 12))
        chosen = face_index
        if match is not None:
            for idx, off in enumerate(offsets):
                joined = " ".join(face_names(data, off)).lower()
                if match in joined:
                    chosen = idx
                    break
            else:
                sys.stderr.write("no face matching %r; faces:\n" % match)
                for idx, off in enumerate(offsets):
                    sys.stderr.write("  [%d] %s\n" %
                                     (idx, " | ".join(face_names(data, off))))
                return 1
        if not 0 <= chosen < num_fonts:
            sys.stderr.write("face index %d out of range (%d faces)\n" %
                             (chosen, num_fonts))
            return 1
        sys.stderr.write("extracting face [%d] %s\n" %
                         (chosen, " | ".join(face_names(data, offsets[chosen]))))
        out = build_sfnt(data, offsets[chosen])
    open(dst, "wb").write(out)
    sys.stderr.write("wrote %s (%d bytes)\n" % (dst, len(out)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
