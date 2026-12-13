#!/usr/bin/env bash
# =============================================================================
# fb-screenshot.sh — 远程抓取 recovery 屏幕（/dev/fb0）成 PNG（主机侧，R15c）
#
# 用途：recovery 里的触屏 GUI（LVGL fbdev 后端）没有 VNC/不开网络服务时，
# 从主机 ssh 把 framebuffer 原样读回，转成 PNG 看当前画面——远程调 GUI 用。
#
#   ./tools/remote/fb-screenshot.sh                       # → artifacts/fb-<ts>.png
#   ./tools/remote/fb-screenshot.sh --out /tmp/shot.png --keep-raw
#   ./tools/remote/fb-screenshot.sh --format rgb565       # 16bpp 设备
#
# 原理：读 /sys/class/graphics/fb0/{virtual_size,bits_per_pixel,stride}，
#       ssh 'dd if=/dev/fb0 ... | head -c SIZE' 收回原始像素，主机 python3
#       用 zlib 写 PNG（不依赖 PIL/ImageMagick）。
# 像素格式（--format）：bgrx（默认，DRM XRGB8888 小端：B,G,R,X）
#                       xrgb（X,R,G,B） rgbx（R,G,B,X） rgb565（16bpp）
# 竖屏 1080x1920 x 4B = ~8 MiB，Wi-Fi 上 1-3 秒。
# =============================================================================
set -uo pipefail

RC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=remote-common.sh
. "$RC_DIR/remote-common.sh"

usage() { sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

OUT=""
KEEP_RAW=0
FORMAT="bgrx"
FB=""
KEEP_RAW_DIR="${KEEP_RAW_DIR:-$ARTIFACTS_DIR}"

while [ $# -gt 0 ]; do
    case "$1" in
        --out)       OUT="${2:?}"; shift 2 ;;
        --format)    FORMAT="${2:?}"; shift 2 ;;
        --fb)        FB="${2:?}"; shift 2 ;;
        --keep-raw)  KEEP_RAW=1; shift ;;
        --host)      REMOTE_HOST="${2:?}"; shift 2 ;;
        --port)      REMOTE_PORT="${2:?}"; shift 2 ;;
        --key)       SSH_KEY="${2:?}"; shift 2 ;;
        -h|--help)   usage ;;
        *) rc_say "未知参数: $1"; usage ;;
    esac
done
case "$FORMAT" in bgrx|xrgb|rgbx|rgb565|auto) ;; *) rc_say "--format 只能是 bgrx|xrgb|rgbx|rgb565|auto"; exit 2 ;; esac
rc_require_host_cmds python3

TS="$(date +%Y%m%d-%H%M%S)"
[ -n "$OUT" ] || OUT="$ARTIFACTS_DIR/fb-$TS.png"
mkdir -p "$(dirname -- "$OUT")" || rc_die "无法创建输出目录: $(dirname -- "$OUT")" 1
RAW="${OUT%.png}.raw"

rc_init_log fb-screenshot run
rc_step "1/4 连接 recovery"
rc_connect || exit 1
rc_print_remote_info

rc_step "2/4 读取 framebuffer 信息"
FBINFO="$(rc_send_script F="$([ -n "$FB" ] && rc_sq "$FB" || echo '')" <<'EOS' 2>/dev/null
#NETREC_RC=fbinfo v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
WANT=@F@
pick=""
if [ -n "$WANT" ] && [ -e "$WANT" ]; then
    pick="$WANT"
elif [ -e /dev/fb0 ]; then
    pick=/dev/fb0
elif [ -e /dev/fb1 ]; then
    pick=/dev/fb1
fi
[ -n "$pick" ] || { echo "FB_ERR=no fb device"; exit 1; }
n=${pick#/dev/}
S=/sys/class/graphics/$n
echo "FB=$pick"
echo "VIRTUAL=$(cat "$S/virtual_size" 2>/dev/null)"
echo "BPP=$(cat "$S/bits_per_pixel" 2>/dev/null)"
ST=$(cat "$S/stride" 2>/dev/null)
[ -n "$ST" ] || ST=$(cat "$S/line_length" 2>/dev/null)
echo "STRIDE=$ST"
echo "FBNAME=$(cat "$S/name" 2>/dev/null)"
echo "FB_DONE=1"
EOS
)"
FB_DEV=""; FB_VIRT=""; FB_BPP=""; FB_STRIDE=""; FB_NAME=""; FB_ERR=""
while IFS='=' read -r k v; do
    v="${v%$'\r'}"
    case "$k" in
        FB) FB_DEV="$v" ;;
        VIRTUAL) FB_VIRT="$v" ;;
        BPP) FB_BPP="$v" ;;
        STRIDE) FB_STRIDE="$v" ;;
        FBNAME) FB_NAME="$v" ;;
        FB_ERR) FB_ERR="$v" ;;
    esac
done <<<"$FBINFO"
if [ -z "$FB_DEV" ]; then
    rc_bad "设备上没有可用的 framebuffer（/dev/fb0 不存在）: ${FB_ERR:-?}"
    rc_info "GUI 用 fbdev 后端时才会出现 /dev/fb0；headless recovery 属正常。"
    rc_info "排查：ssh 进去 'ls -l /dev/fb*; ls /sys/class/graphics; dmesg | grep -i -E \"msm|fb0\"'"
    rc_summary
    exit 1
fi
case "$FB_VIRT" in
    *,*) FB_W="${FB_VIRT%%,*}"; FB_H="${FB_VIRT##*,}" ;;
    *x*) FB_W="${FB_VIRT%x*}"; FB_H="${FB_VIRT#*x}" ;;
    *)   rc_bad "无法解析 virtual_size: '$FB_VIRT'"; exit 1 ;;
esac
FB_W="${FB_W//[!0-9]/}"; FB_H="${FB_H//[!0-9]/}"
if [ -z "$FB_W" ] || [ -z "$FB_H" ] || [ "$FB_W" -le 0 ] 2>/dev/null || [ "$FB_H" -le 0 ] 2>/dev/null; then
    rc_bad "framebuffer 尺寸非法（virtual_size='$FB_VIRT'）"
    exit 1
fi
case "$FB_STRIDE" in ""|*[!0-9]*) FB_STRIDE=0 ;; esac
[ "$FB_STRIDE" -gt 0 ] || FB_STRIDE=$(( FB_W * (FB_BPP / 8) ))
[ "$FB_BPP" = "32" ] || [ "$FB_BPP" = "16" ] || { rc_bad "不支持的 bits_per_pixel=$FB_BPP"; exit 1; }
if [ "$FORMAT" = "auto" ]; then
    [ "$FB_BPP" = "16" ] && FORMAT="rgb565" || FORMAT="bgrx"
fi
FRAME_BYTES=$(( FB_STRIDE * FB_H ))
rc_ok "framebuffer $FB_DEV ${FB_W}x${FB_H} bpp=$FB_BPP stride=$FB_STRIDE name=${FB_NAME:-?}"
rc_info "帧大小 $(rc_hsize "$FRAME_BYTES")，格式 $FORMAT"

rc_step "3/4 拉取像素"
DD_BLOCKS=$(( (FRAME_BYTES + 4095) / 4096 ))
if ! rsh_raw "dd if=$FB_DEV bs=4096 count=$DD_BLOCKS 2>/dev/null | head -c $FRAME_BYTES" >"$RAW" 2>/dev/null; then
    rc_bad "framebuffer 读取失败"
    rm -f "$RAW"
    exit 1
fi
ACT="$(stat -c %s -- "$RAW" 2>/dev/null || echo 0)"
if [ "$ACT" != "$FRAME_BYTES" ]; then
    rc_bad "像素字节数不符：收到 $ACT B，期望 $FRAME_BYTES B"
    rm -f "$RAW"
    exit 1
fi
rc_ok "已接收 $ACT B"

rc_step "4/4 转 PNG"
python3 - "$RAW" "$OUT" "$FB_W" "$FB_H" "$FB_BPP" "$FB_STRIDE" "$FORMAT" <<'PYEOF' || { rc_bad "PNG 转换失败"; exit 1; }
import struct, sys, zlib

raw_path, out_path = sys.argv[1], sys.argv[2]
w, h, bpp, stride, fmt = (int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5]),
                          int(sys.argv[6]), sys.argv[7])
data = open(raw_path, 'rb').read()
if len(data) < stride * h:
    sys.exit('short framebuffer: %d < %d' % (len(data), stride * h))

rows = bytearray()
if bpp == 16:
    for y in range(h):
        base = y * stride
        row = bytearray()
        for x in range(w):
            o = base + x * 2
            v = data[o] | (data[o + 1] << 8)
            r = ((v >> 11) & 0x1F) * 255 // 31
            g = ((v >> 5) & 0x3F) * 255 // 63
            b = (v & 0x1F) * 255 // 31
            row += bytes((r, g, b))
        rows += b'\x00' + row
else:
    for y in range(h):
        base = y * stride
        row = bytearray(w * 3)
        j = 0
        for x in range(w):
            o = base + x * 4
            b0, b1, b2 = data[o], data[o + 1], data[o + 2]
            if fmt == 'bgrx':      # little-endian XRGB8888: B,G,R,X
                r, g, b = b2, b1, b0
            elif fmt == 'xrgb':    # big-endian XRGB8888: X,R,G,B
                r, g, b = b1, b2, data[o + 3]
            else:                  # rgbx: R,G,B,X
                r, g, b = b0, b1, b2
            row[j] = r; row[j + 1] = g; row[j + 2] = b
            j += 3
        rows += b'\x00' + row


def chunk(tag, payload):
    return (struct.pack('>I', len(payload)) + tag + payload
            + struct.pack('>I', zlib.crc32(tag + payload) & 0xFFFFFFFF))


png = (b'\x89PNG\r\n\x1a\n'
       + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
       + chunk(b'IDAT', zlib.compress(bytes(rows), 6))
       + chunk(b'IEND', b''))
open(out_path, 'wb').write(png)
print('png: %s (%d B, %dx%d)' % (out_path, len(png), w, h))
PYEOF
if [ "$KEEP_RAW" != "1" ]; then rm -f "$RAW"; else rc_info "原始像素保留: $RAW"; fi
[ -f "$OUT" ] || { rc_bad "PNG 未生成"; exit 1; }
rc_ok "截图完成: $OUT（$(rc_hsize "$(stat -c %s -- "$OUT")")）"
rc_info "本地看： xdg-open '$OUT'"
rc_summary
