#!/usr/bin/env python3
"""Extract every non-ASCII character used by the UI strings.

The output is passed to `lv_font_conv --symbols` so the generated CJK
fonts only carry the exact glyphs the GUI needs (a few dozen, not 20k).
Usage: extract_chars.py <file> [<file> ...]
"""
import sys

chars = set()
for path in sys.argv[1:]:
    with open(path, "r", encoding="utf-8") as f:
        for ch in f.read():
            if ord(ch) > 0x7F:
                chars.add(ch)
# deterministic order, drop newlines/control chars
out = "".join(sorted(c for c in chars if not c.isspace()))
sys.stdout.write(out)
