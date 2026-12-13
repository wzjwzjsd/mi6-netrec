#!/usr/bin/env bash
# fetch-vendor.sh — (re)create the host-only third-party build inputs under
# gui/vendor/, which are deliberately NOT committed to git.
#
#   ./tools/fetch-vendor.sh            # fetch what is missing
#   FORCE=1 ./tools/fetch-vendor.sh    # re-fetch everything
#
# Contents:
#   vendor/lvgl/                 LVGL 8.3.11 (pruned: no demos/docs/tests/fonts)
#   vendor/fontconv/             lv_font_conv (only to regenerate CJK fonts)
#   vendor/sysroot-aarch64/      Alpine v3.24 aarch64 musl sysroot + libgcc
#   vendor/downloads/usr/..      lld 23.x extracted from the Arch package
#   vendor/toolchain/bin/ld.lld  wrapper so clang -fuse-ld=lld finds it
#   vendor/downloads/NotoSans*.otf  CJK font sources for gen-fonts.sh
#   vendor/downloads/MaterialIcons-Regular.ttf  icon font for gen-fonts.sh
#
# Mirrors: gitee (LVGL, fast in CN) / aliyun (Alpine, Arch) / gh-proxy (font).
set -euo pipefail
cd "$(dirname "$0")/.."

VENDOR=vendor
DL="$VENDOR/downloads"
FORCE="${FORCE:-0}"
mkdir -p "$DL" "$VENDOR/toolchain/bin"

fetch() { # fetch <url> <outfile>
    local url="$1" out="$2"
    if [ -s "$out" ] && [ "$FORCE" != "1" ]; then
        echo "  have $(basename "$out")"
        return 0
    fi
    echo "  GET $url"
    curl -fsSL --retry 2 --max-time 900 -o "$out.part" "$url"
    mv "$out.part" "$out"
}

# ---------------------------------------------------------------------------
# 1) LVGL 8.3.11 source (pruned to ~6 MB: no demos/examples/docs/tests/fonts)
# ---------------------------------------------------------------------------
if [ ! -d "$VENDOR/lvgl/src" ] || [ "$FORCE" = "1" ]; then
    echo "==> LVGL 8.3.11"
    TAR="$DL/lvgl-8.3.11.tar.gz"
    fetch "https://gitee.com/mirrors/lvgl/repository/archive/v8.3.11.tar.gz" "$TAR" ||
        fetch "https://gh-proxy.com/https://github.com/lvgl/lvgl/archive/refs/tags/v8.3.11.tar.gz" "$TAR"
    rm -rf "$VENDOR/lvgl" "$DL/lvgl-extract"
    mkdir -p "$DL/lvgl-extract"
    tar xzf "$TAR" -C "$DL/lvgl-extract"
    SRC="$(cd "$DL/lvgl-extract" && find . -maxdepth 1 -mindepth 1 -type d | head -1 | sed 's|^\./||')"
    SRC="$(cd "$DL/lvgl-extract/$SRC" && pwd)"
    mkdir -p "$VENDOR/lvgl"
    cp -a "$SRC/src" "$SRC/lvgl.h" "$SRC/lv_conf_template.h" "$SRC/lvgl.mk" \
          "$SRC/COPYING" "$SRC/README.md" "$VENDOR/lvgl/"
    # keep only the fonts we actually use (the rest is ~11 MB of dead weight)
    ( cd "$VENDOR/lvgl/src/font" &&
      rm -f *.c *.h *.ttf *.mk &&
      for f in lv_font.c lv_font.h lv_font_fmt_txt.c lv_font_fmt_txt.h \
               lv_font_loader.c lv_font_loader.h lv_font.mk lv_symbol_def.h; do
          cp "$SRC/src/font/$f" .
      done &&
      for n in 14 16 20 28; do cp "$SRC/src/font/lv_font_montserrat_$n.c" .; done )
    rm -rf "$DL/lvgl-extract"
    echo "  $(du -sh "$VENDOR/lvgl" | cut -f1) -> $VENDOR/lvgl"
fi

# ---------------------------------------------------------------------------
# 2) lv_font_conv (npm) — only needed when include/ui_strings.h changes
# ---------------------------------------------------------------------------
if [ ! -x "$VENDOR/fontconv/node_modules/.bin/lv_font_conv" ] || [ "$FORCE" = "1" ]; then
    echo "==> lv_font_conv"
    mkdir -p "$VENDOR/fontconv" "$VENDOR/npm-cache" "$VENDOR/npm-home"
    ( cd "$VENDOR/fontconv"
      if [ ! -f package.json ]; then npm init -y >/dev/null 2>&1; fi
      HOME="$PWD/../npm-home" npm_config_cache="$PWD/../npm-cache" \
          npm install --no-audit --no-fund lv_font_conv )
fi

# ---------------------------------------------------------------------------
# 3) Alpine aarch64 sysroot (musl headers/libs + libgcc + crtbegin for the
#    clang cross link).  Versions are resolved from APKINDEX, not hardcoded.
# ---------------------------------------------------------------------------
if [ ! -f "$VENDOR/sysroot-aarch64/usr/lib/libc.a" ] || [ "$FORCE" = "1" ]; then
    echo "==> Alpine v3.24 aarch64 sysroot"
    MIRROR="https://mirrors.aliyun.com/alpine/v3.24/main/aarch64"
    fetch "$MIRROR/APKINDEX.tar.gz" "$DL/APKINDEX-aarch64.tar.gz"
    rm -rf "$DL/idx" && mkdir -p "$DL/idx"
    tar xzf "$DL/APKINDEX-aarch64.tar.gz" -C "$DL/idx"
    VER=$(python3 - "$DL/idx/APKINDEX" <<'PY'
import re, sys
want = {"musl": None, "musl-dev": None, "linux-headers": None,
        "libgcc-static": None, "gcc": None}
txt = open(sys.argv[1], encoding="utf-8", errors="replace").read()
for block in txt.split("\n\n"):
    m = re.search(r"^P:(\S+)$", block, re.M)
    v = re.search(r"^V:(\S+)$", block, re.M)
    if m and v and m.group(1) in want:
        want[m.group(1)] = v.group(1)
for k, v in want.items():
    print(f"{k}={v}")
PY
)
    echo "$VER" | sed 's/^/  /'
    rm -rf "$VENDOR/sysroot-aarch64"
    mkdir -p "$VENDOR/sysroot-aarch64"
    for line in $VER; do
        pkg="${line%%=*}"; ver="${line#*=}"
        [ -z "$ver" ] && { echo "missing package version for $pkg" >&2; exit 1; }
        fetch "$MIRROR/$pkg-$ver.apk" "$DL/$pkg-$ver.apk"
        tar xzf "$DL/$pkg-$ver.apk" -C "$VENDOR/sysroot-aarch64" 2>/dev/null || true
    done
    rm -f "$VENDOR/sysroot-aarch64/.PKGINFO" "$VENDOR/sysroot-aarch64"/.SIGN.* \
          "$VENDOR/sysroot-aarch64"/.pre-install* "$VENDOR/sysroot-aarch64"/.post-install* \
          "$VENDOR/sysroot-aarch64"/.trigger 2>/dev/null || true
    find "$VENDOR/sysroot-aarch64" -name 'libgcc.a' | head -1
fi

# ---------------------------------------------------------------------------
# 4) lld from the Arch package (clang needs a linker for aarch64; Arch does
#    not ship ld.lld with the clang package)
# ---------------------------------------------------------------------------
if [ ! -x "$DL/usr/bin/ld.lld" ] || [ "$FORCE" = "1" ]; then
    echo "==> lld (Arch package)"
    LLD_VER="$(pacman -Si lld 2>/dev/null | awk -F': ' '/^版本|^Version/{print $2; exit}')"
    [ -n "$LLD_VER" ] || LLD_VER="23.1.7-1"
    fetch "https://mirrors.aliyun.com/archlinux/extra/os/x86_64/lld-${LLD_VER}-x86_64.pkg.tar.zst" \
          "$DL/lld.pkg.tar.zst"
    ( cd "$DL" && tar --zstd -xf lld.pkg.tar.zst )
fi
cat > "$VENDOR/toolchain/bin/ld.lld" <<'EOF'
#!/bin/sh
# wrapper: Arch ld.lld needs the libs that ship in the same package
DIR="$(cd "$(dirname "$0")/../../downloads" && pwd)"
LD_LIBRARY_PATH="$DIR/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    exec "$DIR/usr/bin/ld.lld" "$@"
EOF
chmod +x "$VENDOR/toolchain/bin/ld.lld"

# ---------------------------------------------------------------------------
# 5) CJK font sources for tools/gen-fonts.sh (only needed to regenerate fonts;
#    the generated C files are committed).  Regular comes from the Noto CJK
#    release; Bold is extracted from the host noto-fonts-cjk package because
#    lv_font_conv cannot read .ttc containers.
# ---------------------------------------------------------------------------
if ! ls "$DL"/NotoSans*.otf >/dev/null 2>&1; then
    echo "==> Noto Sans SC Regular (for font regeneration only)"
    fetch "https://gh-proxy.com/https://raw.githubusercontent.com/notofonts/noto-cjk/main/Sans/SubsetOTF/SC/NotoSansSC-Regular.otf" \
          "$DL/NotoSansSC-Regular.otf" || true
fi
if [ ! -f "$DL/NotoSansCJKsc-Bold.otf" ]; then
    for ttc in /usr/share/fonts/noto-cjk/NotoSansCJK-Bold.ttc \
               "$DL"/NotoSansCJK-Bold.ttc; do
        if [ -f "$ttc" ]; then
            echo "==> Noto Sans CJK SC Bold: $ttc -> $DL/NotoSansCJKsc-Bold.otf"
            python3 tools/extract-ttc.py "$ttc" "$DL/NotoSansCJKsc-Bold.otf" --match " SC" || true
            break
        fi
    done
    if [ ! -f "$DL/NotoSansCJKsc-Bold.otf" ]; then
        echo "  (no host NotoSansCJK-Bold.ttc; gen-fonts.sh will need it for titles)"
    fi
fi

# ---------------------------------------------------------------------------
# 6) Material Icons font (icon glyphs for the v2 Android-10 look)
# ---------------------------------------------------------------------------
if [ ! -f "$DL/MaterialIcons-Regular.ttf" ]; then
    echo "==> Material Icons font"
    fetch "https://gh-proxy.com/https://raw.githubusercontent.com/google/material-design-icons/master/font/MaterialIcons-Regular.ttf" \
          "$DL/MaterialIcons-Regular.ttf" || true
fi

echo
echo "done. next: ./tools/gen-fonts.sh (only after copy changes) / ./build.sh host / ./build.sh shots / ./build.sh aarch64"
