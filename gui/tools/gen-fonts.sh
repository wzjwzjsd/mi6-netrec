#!/bin/bash
# Generate every font used by the LVGL GUI (host-only step, never on device).
#
#   tools/gen-fonts.sh          regenerate all fonts from the vendored sources
#
# Inputs:
#   vendor/fontconv/node_modules/.bin/lv_font_conv   (npm install lv_font_conv)
#   vendor/downloads/NotoSansCJKsc-Regular.otf        CJK body font
#   vendor/downloads/NotoSansCJKsc-Bold.otf           CJK title font
#       If the Bold OTF is missing it is extracted from the host's
#       /usr/share/fonts/noto-cjk/NotoSansCJK-Bold.ttc via tools/extract-ttc.py
#       (lv_font_conv cannot read .ttc containers), or fetched by
#       tools/fetch-vendor.sh with FORCE=1.
#   vendor/downloads/MaterialIcons-Regular.ttf        icon font (tools/icons.txt)
#
# Outputs (committed, small): src/font/*.c + include/ui_icons.h
#
# Typography mirrors the design doc (1 dp = 2 px on the 1080x1920 panel):
#   F_CAPTION  24 px regular    12 dp captions, log lines
#   F_BODY     28 px regular    14 dp body / list rows
#   F_BODY_B   28 px bold       14 dp emphasised values / buttons
#   F_HEAD     32 px bold       16 dp card headers, dialog titles
#   F_H1       56 px bold       28 dp large top-app-bar title
#   F_NUM      96 px digits     48 dp big percentage
#   icons      48 / 96 px       tools/icons.txt (hero glyphs at 96)
set -euo pipefail

GUI_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$GUI_DIR"

FONTCONV="vendor/fontconv/node_modules/.bin/lv_font_conv"
DL="vendor/downloads"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -x "$FONTCONV" ] || die "$FONTCONV missing — run gui/tools/fetch-vendor.sh"

# ---- sources ---------------------------------------------------------------
REG=""
for f in "$DL/NotoSansCJKsc-Regular.otf" "$DL/NotoSansSC-Regular.otf"; do
    [ -f "$f" ] && { REG="$f"; break; }
done
[ -n "$REG" ] || die "no regular CJK OTF under $DL (run tools/fetch-vendor.sh)"

BOLD="$DL/NotoSansCJKsc-Bold.otf"
if [ ! -f "$BOLD" ]; then
    HOST_TTC=/usr/share/fonts/noto-cjk/NotoSansCJK-Bold.ttc
    if [ -f "$HOST_TTC" ]; then
        echo "==> extracting bold face from $HOST_TTC"
        python3 tools/extract-ttc.py "$HOST_TTC" "$BOLD" --match " SC" || \
            die "TTC -> OTF extraction failed"
    else
        die "missing $BOLD: run gui/tools/fetch-vendor.sh FORCE=1 (or install noto-fonts-cjk)"
    fi
fi

ICON_FONT="$DL/MaterialIcons-Regular.ttf"
if [ ! -f "$ICON_FONT" ]; then
    echo "==> fetching Material Icons font"
    mkdir -p "$DL"
    curl -fsSL --retry 2 --max-time 300 -o "$ICON_FONT.part" \
        "https://gh-proxy.com/https://raw.githubusercontent.com/google/material-design-icons/master/font/MaterialIcons-Regular.ttf" \
        || die "could not download $ICON_FONT"
    mv "$ICON_FONT.part" "$ICON_FONT"
fi

# CJK glyph subset: every non-ASCII character the UI can display.
# R22: backend_shell.c forwards error=/message= text from netrec-ctl.sh to the
# UI, so the ctl script's own Chinese strings are part of the subset too.
SYMBOLS="$(python3 tools/extract_chars.py include/ui_strings.h src/ui.c src/backend_mock.c src/backend_shell.c scripts/netrec-ctl.sh 2>/dev/null || \
           python3 tools/extract_chars.py include/ui_strings.h src/ui.c)"
[ -n "$SYMBOLS" ] || die "no CJK glyphs extracted"
echo "CJK glyph subset (${#SYMBOLS} chars): $SYMBOLS"

python3 tools/gen-icons.py --header include/ui_icons.h
ICON_RANGES="$(python3 tools/gen-icons.py --ranges)"
ICON_RANGES_HERO="$(python3 tools/gen-icons.py --ranges-hero)"

mkdir -p src/font
rm -f src/font/ui_font_*.c

gen() { # gen <font-name> <font-desc...>
    local name="$1"
    shift
    local out="src/font/${name}.c"
    echo "==> $out"
    "$FONTCONV" --format lvgl --bpp 4 --no-compress --no-kerning \
        --lv-include lvgl.h --lv-font-name "$name" "$@" -o "$out"
}

# ---- CJK text fonts (regular body / bold titles) ---------------------------
for size in 24 28; do
    gen "ui_font_cjk_${size}" --font "$REG" --size "$size" \
        --range "0x20-0x7e" --symbols "$SYMBOLS"
done
for size in 28 32 40; do
    gen "ui_font_cjk_bold_${size}" --font "$BOLD" --size "$size" \
        --range "0x20-0x7e" --symbols "$SYMBOLS"
done
gen "ui_font_cjk_bold_56" --font "$BOLD" --size 56 \
    --range "0x20-0x7e" --symbols "$SYMBOLS"

# ---- big numeric fonts (progress percentage / connection code) ------------
gen "ui_font_num_96" --font "$REG" --size 96 \
    --range "0x20" --range "0x25" --range "0x2e" --range "0x30-0x39" \
    --range "0x3a"
gen "ui_font_num_128" --font "$BOLD" --size 128 \
    --range "0x20" --range "0x25" --range "0x2e" --range "0x30-0x39" \
    --range "0x3a"

# ---- Material icon fonts --------------------------------------------------
gen "ui_font_icon_32" --font "$ICON_FONT" --size 32 $ICON_RANGES
gen "ui_font_icon_48" --font "$ICON_FONT" --size 48 $ICON_RANGES
gen "ui_font_icon_96" --font "$ICON_FONT" --size 96 $ICON_RANGES_HERO

# ---- on-screen keyboard font (Wi-Fi password dialog, R18) -----------------
# LVGL's lv_keyboard default maps use LV_SYMBOL_* glyphs, which live at
# FontAwesome codepoints.  We remap the equivalent Material Icons glyphs onto
# those codepoints so the keyboard can render backspace / enter / arrows / OK
# with our font set and without tofu boxes:
#   F55A backspace, F053 left, F054 right, F00C ok, F8A2 new-line, F11C keyboard
gen "ui_font_kb_28" --font "$REG" --size 28 --range "0x20-0x7e" \
    --font "$ICON_FONT" \
    --range "0xe14a=>0xf55a" \
    --range "0xe5c4=>0xf053" \
    --range "0xe5c8=>0xf054" \
    --range "0xe5ca=>0xf00c" \
    --range "0xe31b=>0xf8a2" \
    --range "0xe312=>0xf11c"

echo "done."
