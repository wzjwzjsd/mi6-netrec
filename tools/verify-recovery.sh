#!/usr/bin/env bash
# verify-recovery.sh — R5 只读校验工具：网络 recovery 镜像 + 设备侧 recovery 分区状态
#
# 用途：在刷写前确认「本地镜像结构合法」且「设备当前 recovery 分区 == 原始备份」，
#       证明写前状态可回滚。默认只做只读操作，不向任何分区写入一个字节。
#
# 用法：
#   ./verify-recovery.sh                          # 检查 artifacts/netrec.img + 设备
#   ./verify-recovery.sh --image path/to.img      # 校验指定镜像
#   ./verify-recovery.sh --skip-device            # 只做 host 侧镜像校验
#   ./verify-recovery.sh --no-root                # 跳过需要临时 root 的读分区操作
#   ./verify-recovery.sh --quick                  # 跳过整分区 64MiB md5 回读（快）
#
# 退出码：0=全部 PASS（允许 WARN）；1=有 FAIL；2=用法/环境错误。
#
# 依赖（host）：bash、adb、md5sum、file、python3（仅用于解析 bootimg 头）、stat。
# 设备端只读命令：md5sum / dd / blockdev --getsize64 / ls / df（root 经 CVE-2019-2215）。
#
# 重要：本脚本运行 root 只读命令时，exploit 会把 SELinux 全局置为 permissive（重启恢复），
#       这是设备临时 root 方案的既有副作用，与 SELinux 策略本身无关；本脚本绝无写操作。
#
# 实测记录（2026-12-12，见 docs/flash-rollback.md）：
#   - 设备 toybox dd 编译时禁用了 conv= / iflag= / oflag=（"conv option disabled"），
#     因此校验/回读一律用纯 dd + md5sum，刷写后另用 sync + blockdev --flushbufs 落盘。
#   - root 直接 `md5sum /dev/block/bootdevice/by-name/recovery` 可用（约 7s，64MiB）。
#   - 64B 头回读：`dd if=<part> bs=64 count=1 | md5sum` 与 host 备份前 64B md5 一致。
#
set -uo pipefail

# ---------------------------------------------------------------------------
# 默认配置（可用命令行或同名大写环境变量覆盖）
# ---------------------------------------------------------------------------
TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$TOOLS_DIR/.." && pwd)"

ADB_SERIAL="${ADB_SERIAL:-192.168.2.100:5555}"
ROOT_BIN="${ROOT_BIN:-/data/local/tmp/exploit1}"
PART_NAME="recovery"
PART_SYMLINK="/dev/block/bootdevice/by-name/recovery"
PART_DEV_EXPECTED="/dev/block/sda15"
PART_SIZE_EXPECTED=67108864
# hybrid 镜像硬约束（sagit netrec 工程）：stock 内核 + TWRP ramdisk 注入
EXPECTED_PAGE="${EXPECTED_PAGE:-4096}"
EXPECTED_KERNEL_SIZE="${EXPECTED_KERNEL_SIZE:-16682232}"
EXPECTED_KERNEL_VERSION="${EXPECTED_KERNEL_VERSION:-4.4.78-perf-g075c3f9}"
VERIFY_PROFILE="${VERIFY_PROFILE:-hybrid}"   # hybrid = stock 4.4.78 内核；nura = pmOS/Nura 6.0 主线内核
if [ "$VERIFY_PROFILE" = "nura" ]; then
  EXPECTED_KERNEL_SIZE=""                    # 主线内核大小不固定，跳过精确匹配
  EXPECTED_KERNEL_VERSION=""                 # 主线内核版本串改为宽松校验
fi
MAX_RAMDISK="${MAX_RAMDISK:-33554432}"   # 32MiB 硬上限
WARN_RAMDISK="${WARN_RAMDISK:-29360128}" # 28MiB 提示线
BACKUP_DIR="${MI6_BACKUP_DIR:-$HOME/mi6-backup}"
BACKUP_IMG="$BACKUP_DIR/partitions/recovery.img"
MANIFEST="$BACKUP_DIR/manifest_partitions.md5"
BOOT_BACKUP="$BACKUP_DIR/partitions/boot.img"
BOOT_SYMLINK="/dev/block/bootdevice/by-name/boot"
DEFAULT_IMAGE="$ROOT_DIR/artifacts/netrec.img"

IMAGE="$DEFAULT_IMAGE"
IMAGE_EXPLICIT=0
SKIP_DEVICE=0
NO_ROOT=0
QUICK=0

# 统计
N_PASS=0; N_FAIL=0; N_WARN=0; N_SKIP=0
declare -a FAILED_CHECKS=()

C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_CYA=$'\033[36m'; C_RST=$'\033[0m'
if [ ! -t 1 ]; then C_RED=""; C_GRN=""; C_YEL=""; C_CYA=""; C_RST=""; fi

sec()  { printf '\n%s== %s ==%s\n' "$C_CYA" "$1" "$C_RST"; }
pass() { N_PASS=$((N_PASS+1)); printf '  %sPASS%s  %s\n' "$C_GRN" "$C_RST" "$1"; }
warn() { N_WARN=$((N_WARN+1)); printf '  %sWARN%s  %s\n' "$C_YEL" "$C_RST" "$1"; }
skip() { N_SKIP=$((N_SKIP+1)); printf '  %sSKIP%s  %s\n' "$C_YEL" "$C_RST" "$1"; }
fail() { N_FAIL=$((N_FAIL+1)); FAILED_CHECKS+=("$2"); printf '  %sFAIL%s  %s\n' "$C_RED" "$C_RST" "$1"; }
info() { printf '        %s\n' "$1"; }
cmd()  { printf '        %s$ %s%s\n' "$C_CYA" "$1" "$C_RST"; }

usage() {
  sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --image) IMAGE="${2:?--image 需要路径}"; IMAGE_EXPLICIT=1; shift 2 ;;
    --backup) BACKUP_IMG="${2:?--backup 需要路径}"; shift 2 ;;
    --serial) ADB_SERIAL="${2:?--serial 需要值}"; shift 2 ;;
    --skip-device) SKIP_DEVICE=1; shift ;;
    --no-root) NO_ROOT=1; shift ;;
    --quick) QUICK=1; shift ;;
    -h|--help) usage ;;
    *) echo "未知参数: $1" >&2; usage ;;
  esac
done

# ---------------------------------------------------------------------------
# 工具函数
# ---------------------------------------------------------------------------
md5_of_file() { md5sum "$1" 2>/dev/null | awk '{print $1}'; }
md5_of_host_prefix() { # $1=file $2=bytes
  local f=$1 n=$2
  dd if="$f" bs=1 count="$n" 2>/dev/null | md5sum | awk '{print $1}'
}
size_of() { stat -c %s "$1" 2>/dev/null; }

adb_() { adb -s "$ADB_SERIAL" "$@" 2>&1; }

# 以临时 root 执行一条设备端命令（命令内不要用双引号，也不要出现需要外层展开的 $）
# 返回原始输出（包含 exploit 的日志行），调用方自行提取。
root_run() {
  local rcmd="$1"
  adb_ shell "/data/local/tmp/exploit1 0 \"$rcmd\""
}

# 提取一行 32 位小写 hex（md5），失败输出空串
extract_md5() {
  grep -oE '^[0-9a-f]{32}' | head -n 1
}

# 只读 root 命令带重试（exploit 偶发 clobber 失败；只读操作幂等，可安全重试）
root_read() {
  local i out
  for i in 1 2 3; do
    out=$(root_run "$1")
    if printf '%s' "$out" | grep -qF '[+] ROOT: uid=0'; then
      printf '%s\n' "$out"; return 0
    fi
    sleep 1
  done
  printf '%s\n' "$out"; return 1
}

# root 命令是否真的拿到 uid=0
root_available() {
  root_read 'id' | grep -qF '[+] ROOT: uid=0'
}

# 校验 Android bootimg 头（v0/v1/v2 通用基础字段），输出关键字段；FAIL 时返回 1
# 用 python3 解析，避免依赖 file/unpackbootimg。
parse_bootimg_header() {
  local img=$1
  python3 - "$img" <<'PY'
import struct, sys
p = sys.argv[1]
try:
    with open(p, 'rb') as f:
        h = f.read(4096)
except OSError as e:
    print("ERROR: %s" % e); sys.exit(1)
if len(h) < 608:
    print("ERROR: 文件太小，读不到 boot header"); sys.exit(1)
magic = h[:8]
f = struct.unpack('<10I', h[8:48])
ks, ka, rs, ra, ss, sa, ta, ps, hv, osv = f
name = h[48:64].split(b'\0')[0].decode('latin1')
cmdline = h[64:576].split(b'\0')[0].decode('latin1')
# v1: recovery_dtbo_size/offset（1632..1640）；v2: dtb_size（1648）
rdtbo_size = rdtbo_off = 0
if hv >= 1 and len(h) >= 1640:
    rdtbo_size, rdtbo_off = struct.unpack('<II', h[1632:1640])
dtb_size = 0
if hv >= 2 and len(h) >= 1652:
    dtb_size, dtb_addr = struct.unpack('<QQ', h[1648:1664])
print("MAGIC=%s" % (magic.decode('latin1') if magic == b'ANDROID!' else 'BAD:%r' % magic))
print("KERNEL_SIZE=%d" % ks)
print("RAMDISK_SIZE=%d" % rs)
print("SECOND_SIZE=%d" % ss)
print("PAGE_SIZE=%d" % ps)
print("HEADER_VERSION=%d" % hv)
print("OS_VERSION=0x%08x" % osv)
print("NAME=%s" % name)
print("CMDLINE=%s" % cmdline[:180])
print("RECOVERY_DTBO_SIZE=%d" % rdtbo_size)
print("DTB_SIZE=%d" % dtb_size)
print("KERNEL_ADDR=0x%x" % ka)
print("RAMDISK_ADDR=0x%x" % ra)
PY
}

# 解析镜像内核版本串：从 bootimg 头取 page/kernel_size，读内核 gzip 并解压，
# 在解压后的 Image 里找 "Linux version <ver>"。只读，不落临时文件。
parse_kernel_version() {
  local img=$1
  python3 - "$img" <<'PYINNER'
import struct, sys, zlib, re
p = sys.argv[1]
with open(p, 'rb') as f:
    h = f.read(4096)
if h[:8] != b'ANDROID!':
    print("ERROR=magic"); sys.exit(1)
ks, ka, rs, ra, ss, sa, ta, ps, hv, osv = struct.unpack('<10I', h[8:48])
with open(p, 'rb') as f:
    f.seek(ps)
    k = f.read(ks)
print("KERNEL_COMPRESSED=%s" % ('gzip' if k[:2] == b'\x1f\x8b' else 'raw'))
def scan(data):
    m = re.search(rb'Linux version ([^\s\x00(]+)', data)
    return m.group(1).decode('latin1') if m else None
try:
    if k[:2] == b'\x1f\x8b':
        dz = zlib.decompressobj(16 + zlib.MAX_WBITS)
        out = dz.decompress(k, 192 * 1024 * 1024)
        print("KERNEL_IMAGE_BYTES=%d" % len(out))
        ver = scan(out)
    else:
        ver = scan(k)
        print("KERNEL_IMAGE_BYTES=%d" % len(k))
except Exception as e:
    print("ERROR=decompress:%s" % e); sys.exit(1)
if ver is None:
    print("ERROR=no-version"); sys.exit(1)
print("KERNEL_VERSION=%s" % ver)
print("KERNEL_BAD_TWRP=%d" % (1 if '4.4.78-perf+' in ver else 0))
PYINNER
}

# ---------------------------------------------------------------------------
# Host 侧：备份镜像校验
# ---------------------------------------------------------------------------
check_backup() {
  sec "Host: 原始 recovery 备份"
  local ok=1
  if [ -f "$BACKUP_IMG" ]; then
    pass "备份文件存在: $BACKUP_IMG"
  else
    fail "备份文件不存在: $BACKUP_IMG（外置盘未挂载？）" backup-exists
    return 1
  fi

  local bsize; bsize=$(size_of "$BACKUP_IMG")
  info "大小: $bsize B (期望 $PART_SIZE_EXPECTED B)"
  if [ "$bsize" = "$PART_SIZE_EXPECTED" ]; then
    pass "备份大小 == 分区大小 ($PART_SIZE_EXPECTED B)"
  else
    fail "备份大小 != 分区大小 (got=$bsize want=$PART_SIZE_EXPECTED)" backup-size
    ok=0
  fi

  BACKUP_MD5=$(md5_of_file "$BACKUP_IMG")
  if [ -n "$BACKUP_MD5" ]; then
    pass "备份 md5: $BACKUP_MD5"
  else
    fail "无法计算备份 md5" backup-md5
    return 1
  fi

  if [ -f "$MANIFEST" ]; then
    local manifest_md5
    manifest_md5=$(awk -v n="recovery.img" '$2==n{print $1}' "$MANIFEST" | head -n1)
    if [ -n "$manifest_md5" ] && [ "$manifest_md5" = "$BACKUP_MD5" ]; then
      pass "备份 md5 与 manifest_partitions.md5 一致"
    elif [ -n "$manifest_md5" ]; then
      fail "备份 md5 ($BACKUP_MD5) 与 manifest ($manifest_md5) 不一致" backup-manifest
      ok=0
    else
      warn "manifest 中没有 recovery.img 条目，跳过清单比对"
    fi
  else
    warn "manifest 不存在，跳过清单比对: $MANIFEST"
  fi

  BACKUP_HEADER_MD5=$(md5_of_host_prefix "$BACKUP_IMG" 64)
  info "备份前 64B md5: $BACKUP_HEADER_MD5"
  [ $ok -eq 1 ] && return 0 || return 1
}

# ---------------------------------------------------------------------------
# Host 侧：待刷镜像结构校验
# ---------------------------------------------------------------------------
check_image() {
  sec "Host: 待刷镜像结构"
  if [ ! -f "$IMAGE" ]; then
    if [ "$IMAGE_EXPLICIT" = "1" ]; then
      fail "镜像不存在: $IMAGE" image-exists
      return 1
    fi
    skip "目标镜像尚未产出: $IMAGE（R4 流水线产物；--image 指定其他镜像可校验）"
    return 0
  fi

  local size; size=$(size_of "$IMAGE")
  pass "镜像存在: $IMAGE"
  info "大小: $size B (0x$(printf '%x' "$size" 2>/dev/null || echo '?'))"

  if [ "$size" -gt 0 ] && [ "$size" -le "$PART_SIZE_EXPECTED" ]; then
    pass "镜像大小 <= 分区上限 $PART_SIZE_EXPECTED B（余量 $((PART_SIZE_EXPECTED - size)) B）"
  else
    fail "镜像大小超限或为 0: $size B (上限 $PART_SIZE_EXPECTED B)" image-size
  fi

  if [ "$size" -eq "$PART_SIZE_EXPECTED" ]; then
    info "镜像 == 整分区大小（整分区 dump 风格；flash 脚本会跳过页对齐检查）"
  fi

  local ftype
  ftype=$(file -b "$IMAGE" 2>/dev/null)
  info "file: $ftype"

  # magic 直读（先做，magic 不对就不再解析无意义字段）
  local magic; magic=$(dd if="$IMAGE" bs=1 count=8 2>/dev/null)
  if [ "$magic" = "ANDROID!" ]; then
    pass "Android bootimg magic: ANDROID!"
  else
    fail "magic 不是 ANDROID!: $(printf '%s' "$magic" | od -An -c | head -1 || true)" image-magic
    return 1
  fi

  # 头字段解析
  local hdr
  hdr=$(parse_bootimg_header "$IMAGE")
  if [ $? -ne 0 ] || ! printf '%s\n' "$hdr" | grep -q '^MAGIC=ANDROID!$'; then
    fail "bootimg 头解析失败: $(printf '%s' "$hdr" | head -n 1)" image-header
    return 1
  fi
  local PAGE KSIZE RSIZE SSIZE HV TOTAL
  PAGE=$(printf '%s\n' "$hdr" | sed -n 's/^PAGE_SIZE=//p')
  KSIZE=$(printf '%s\n' "$hdr" | sed -n 's/^KERNEL_SIZE=//p')
  RSIZE=$(printf '%s\n' "$hdr" | sed -n 's/^RAMDISK_SIZE=//p')
  SSIZE=$(printf '%s\n' "$hdr" | sed -n 's/^SECOND_SIZE=//p')
  HV=$(printf '%s\n' "$hdr" | sed -n 's/^HEADER_VERSION=//p')

  info "kernel_size=$KSIZE  ramdisk_size=$RSIZE  second_size=$SSIZE  page_size=$PAGE  header_version=$HV"
  info "name=$(printf '%s\n' "$hdr" | sed -n 's/^NAME=//p')"
  info "cmdline=$(printf '%s\n' "$hdr" | sed -n 's/^CMDLINE=//p')"

  # --- hybrid 硬约束：page / kernel / ramdisk（netrec = stock 内核 + TWRP ramdisk 注入）---
  if [ "$PAGE" = "$EXPECTED_PAGE" ]; then
    pass "page_size == $EXPECTED_PAGE（sagit 约束）"
  else
    fail "page_size=$PAGE != 期望 $EXPECTED_PAGE" image-page
    return 1
  fi
  if [ "${KSIZE:-0}" -gt 0 ] && [ "${RSIZE:-0}" -gt 0 ]; then
    pass "kernel_size/ramdisk_size 均 > 0"
  else
    fail "kernel_size 或 ramdisk_size 为 0（kernel=$KSIZE ramdisk=$RSIZE）" image-sizes
  fi
  if [ -z "$EXPECTED_KERNEL_SIZE" ]; then
    pass "kernel_size=$KSIZE（profile=$VERIFY_PROFILE，跳过精确匹配）"
  elif [ "$KSIZE" = "$EXPECTED_KERNEL_SIZE" ]; then
    pass "kernel_size == $EXPECTED_KERNEL_SIZE（stock Image.gz 大小）"
  else
    fail "kernel_size=$KSIZE != stock 期望 $EXPECTED_KERNEL_SIZE（kernel 不是 stock 内核 / 非 hybrid 拼装）" image-kernel-size
  fi
  if [ "$RSIZE" -le "$MAX_RAMDISK" ]; then
    pass "ramdisk_size=$RSIZE ≤ 32MiB 硬上限"
    if [ "$RSIZE" -gt "$WARN_RAMDISK" ]; then
      warn "ramdisk_size=$RSIZE 接近 32MiB 上限（>28MiB），注意 64MiB 分区余量"
    fi
  else
    fail "ramdisk_size=$RSIZE 超过 32MiB 硬上限（$MAX_RAMDISK）" image-ramdisk-size
  fi

  # --- 内核版本串（关键：stock 内核 vs TWRP 原始内核）---
  local kinfo
  kinfo=$(parse_kernel_version "$IMAGE")
  if [ $? -ne 0 ]; then
    fail "无法解析镜像内核版本（解压/扫描失败）: $(printf '%s' "$kinfo" | tr '
' ' ')" image-kernel-parse
  else
    local kver kcomp kbytes kbad
    kver=$(printf '%s
' "$kinfo" | sed -n 's/^KERNEL_VERSION=//p')
    kcomp=$(printf '%s
' "$kinfo" | sed -n 's/^KERNEL_COMPRESSED=//p')
    kbytes=$(printf '%s
' "$kinfo" | sed -n 's/^KERNEL_IMAGE_BYTES=//p')
    kbad=$(printf '%s
' "$kinfo" | sed -n 's/^KERNEL_BAD_TWRP=//p')
    info "内核: $kcomp，解压后 ${kbytes:-?} B，版本串: ${kver:-未找到}"
    if [ "$VERIFY_PROFILE" = "nura" ]; then
      if [ "$kbad" = "1" ]; then
        fail "内核版本串 = $kver（TWRP 4.4.78-perf+）→ profile=nura 不允许 TWRP 内核" image-kernel-version
      elif printf '%s' "$kver" | grep -qE '^6\.'; then
        pass "内核版本串 = $kver（mainline 6.x ✓，profile=nura）"
      elif [ -n "$kver" ]; then
        warn "内核版本串 = $kver（不是 6.x，profile=nura 下请人工确认是否为 pmOS 6.0 内核）"
      else
        fail "无法从内核解压数据中解析版本串（profile=nura）" image-kernel-version
      fi
    elif [ "$kver" = "$EXPECTED_KERNEL_VERSION" ]; then
      pass "内核版本串 == $EXPECTED_KERNEL_VERSION（stock 内核 ✓，厂商 wlan.ko 才可能加载）"
    elif [ "$kbad" = "1" ] || printf '%s' "$kver" | grep -q '4\.4\.78-perf+'; then
      fail "内核版本串 = $kver（TWRP 原始内核 4.4.78-perf+）→ 拼装错误：hybrid 必须用 stock 内核 4.4.78-perf-g075c3f9" image-kernel-version
    else
      fail "内核版本串 = $kver，期望 $EXPECTED_KERNEL_VERSION" image-kernel-version
    fi
    # nura profile: kernel 段尾部必须有 append-dtb（FDT magic 0xd00dfeed），与 stock recovery 布局一致
    if [ "$VERIFY_PROFILE" = "nura" ]; then
      if python3 - "$IMAGE" "$PAGE" "$KSIZE" <<'PYD'
import sys,struct,zlib
img,page,ksize=sys.argv[1],int(sys.argv[2]),int(sys.argv[3])
d=open(img,'rb').read()
k=d[page:page+ksize]
z=zlib.decompressobj(16+zlib.MAX_WBITS)
out=z.decompress(k)
rest=k[len(k)-len(z.unused_data):]
ok=len(rest)>=8 and struct.unpack('>I',rest[:4])[0]==0xd00dfeed
print('APPEND_DTB=%s trailing=%d fdt_totalsize=%s' % ('yes' if ok else 'no', len(rest), struct.unpack('>I',rest[4:8])[0] if len(rest)>=8 else '?'))
sys.exit(0 if ok else 1)
PYD
      then
        pass "kernel 段含 append-dtb（FDT magic 0xd00dfeed，布局与 stock recovery 一致）"
      else
        fail "kernel 段尾部没有 FDT magic → append-dtb 缺失，ABL 可能拿不到 sagit DTB" image-append-dtb
      fi
    fi
  fi

  # 计算镜像实际占用（按 page 对齐累加，含 v1 recovery_dtbo / v2 dtb）
  local RDSIZE DTSIZE
  RDSIZE=$(printf '%s\n' "$hdr" | sed -n 's/^RECOVERY_DTBO_SIZE=//p')
  DTSIZE=$(printf '%s\n' "$hdr" | sed -n 's/^DTB_SIZE=//p')
  TOTAL=$(python3 - "$PAGE" "$KSIZE" "$RSIZE" "$SSIZE" "${RDSIZE:-0}" "${DTSIZE:-0}" <<'PY'
import sys
page, k, r, s, rdtbo, dtb = (int(x) for x in sys.argv[1:7])
def pages(n): return (n + page - 1)//page*page if n > 0 else 0
total = page + pages(k) + pages(r) + pages(s) + pages(rdtbo) + pages(dtb)
print(total)
PY
)
  info "按 boot header 计算的镜像占用: $TOTAL B"
  if [ "$TOTAL" -le "$PART_SIZE_EXPECTED" ]; then
    pass "计算占用 <= recovery 分区 $PART_SIZE_EXPECTED B"
  else
    fail "计算占用 $TOTAL B 超过 recovery 分区 $PART_SIZE_EXPECTED B" image-total
  fi
  if [ "$size" -lt "$TOTAL" ]; then
    fail "镜像被截断：文件只有 $size B，小于头计算占用 $TOTAL B（kernel/ramdisk 不完整）" image-truncated
  elif [ "$size" -ne "$TOTAL" ]; then
    warn "文件大小 $size != 头计算占用 $TOTAL（多出 $((size - TOTAL)) B 尾部数据；flash 脚本会按页对齐 pad）"
  fi

  IMAGE_MD5=$(md5_of_file "$IMAGE")
  info "镜像 md5: $IMAGE_MD5"

  return 0
}

# ---------------------------------------------------------------------------
# 设备侧检查
# ---------------------------------------------------------------------------
check_device() {
  sec "设备: 连接与身份"
  command -v adb >/dev/null 2>&1 || { fail "host 未安装 adb" adb-missing; return 1; }
  cmd "adb -s $ADB_SERIAL get-state"
  local state; state=$(adb_ get-state | head -n1)
  if [ "$state" = "device" ]; then
    pass "adb 设备在线: $ADB_SERIAL (state=device)"
  else
    fail "adb 设备不可用: state=$state（检查 192.168.2.100 网络/adb 5555）" adb-online
    return 1
  fi

  local dev model
  dev=$(adb_ shell getprop ro.product.device | tr -d '\r\n')
  model=$(adb_ shell getprop ro.product.model | tr -d '\r\n')
  info "ro.product.device=$dev ro.product.model=$model"
  if [ "$dev" = "sagit" ]; then
    pass "机型确认: sagit"
  else
    fail "机型不是 sagit: $dev" device-model
    return 1
  fi

  local selinux; selinux=$(adb_ shell getenforce | tr -d '\r\n')
  info "SELinux 当前: $selinux（root 只读命令会让 exploit 置 permissive，重启恢复）"

  sec "设备: recovery 分区只读校验"
  cmd "adb -s $ADB_SERIAL shell ls -l /dev/block/bootdevice/by-name/recovery"
  local link; link=$(adb_ shell "ls -l $PART_SYMLINK" | tr -d '\r')
  if printf '%s' "$link" | grep -q "$PART_DEV_EXPECTED"; then
    pass "by-name/recovery -> $PART_DEV_EXPECTED"
  else
    fail "by-name/recovery 未指向 $PART_DEV_EXPECTED: $link" part-link
  fi

  if [ "$NO_ROOT" = "1" ]; then
    skip "--no-root 指定，跳过需要临时 root 的读分区操作（无法核对分区 md5）"
    return 0
  fi

  if ! root_available; then
    fail "临时 root 不可用: $ROOT_BIN（exploit 失败/未推送？）" root-available
    return 1
  fi
  pass "临时 root 可用（CVE-2019-2215，per-process uid=0）"

  # 分区容量（root 才能 blockdev）
  cmd "adb -s $ADB_SERIAL shell '/data/local/tmp/exploit1 0 \"blockdev --getsize64 /dev/block/bootdevice/by-name/recovery\"'"
  local psize; psize=$(root_read "blockdev --getsize64 $PART_SYMLINK" | grep -E '^[0-9]+$' | head -n1)
  info "分区字节数: ${psize:-?}"
  if [ "$psize" = "$PART_SIZE_EXPECTED" ]; then
    pass "分区容量 == $PART_SIZE_EXPECTED B (64MiB)"
  else
    fail "分区容量异常: ${psize:-空} (期望 $PART_SIZE_EXPECTED)" part-size
  fi

  # 当前分区 md5（全程只读；不要写 /cache，直接 md5sum 块设备）
  cmd "adb -s $ADB_SERIAL shell '/data/local/tmp/exploit1 0 \"md5sum /dev/block/bootdevice/by-name/recovery\"'"
  local t0 t1 cur_md5
  t0=$(date +%s)
  cur_md5=$(root_read "md5sum $PART_SYMLINK" | extract_md5)
  t1=$(date +%s)
  if [ -z "$cur_md5" ]; then
    fail "无法读回 recovery 分区 md5（root 读取失败）" part-md5
    return 1
  fi
  pass "当前 recovery 分区 md5: $cur_md5（读取耗时 $((t1-t0))s）"
  CURRENT_MD5="$cur_md5"
  info "host 备份 md5: ${BACKUP_MD5:-<未校验>}"
  if [ -n "${BACKUP_MD5:-}" ] && [ "$cur_md5" = "$BACKUP_MD5" ]; then
    pass "写前状态 == 原始备份（可安全回滚）"
  elif [ -n "${BACKUP_MD5:-}" ]; then
    if [ "$VERIFY_PROFILE" = "nura" ]; then
      warn "写前状态 != 原始 stock 备份（nura 主线镜像替换属预期；回滚源仍是备份文件）"
    else
      warn "写前状态 != 原始备份（分区内容与备份不同；回滚源仍是备份文件，但请先确认这是预期状态）"
      FAILED_CHECKS+=("state-mismatch(非阻断)")
    fi
  fi

  # 64B 头 md5 精确比对（快速、最直观的“同一镜像”证据）
  cmd "adb -s $ADB_SERIAL shell '/data/local/tmp/exploit1 0 \"dd if=/dev/block/bootdevice/by-name/recovery bs=64 count=1 2>/dev/null | md5sum\"'"
  local dev_hdr img_hdr
  dev_hdr=$(root_read "dd if=$PART_SYMLINK bs=64 count=1 2>/dev/null | md5sum" | extract_md5)
  # first 64 bytes of the candidate image (bootimg header)
  img_hdr=$(dd if="$IMAGE" bs=64 count=1 2>/dev/null | md5sum | awk '{print $1}')
  if [ -n "$dev_hdr" ] && [ -n "$img_hdr" ] && [ "$dev_hdr" = "$img_hdr" ]; then
    pass "设备前 64B md5 == 待刷镜像前 64B md5 ($dev_hdr，设备已是该镜像)"
  elif [ -n "$dev_hdr" ] && [ -n "${BACKUP_HEADER_MD5:-}" ]; then
    if [ "$dev_hdr" = "$BACKUP_HEADER_MD5" ]; then
      pass "设备前 64B md5 == 备份前 64B md5 ($dev_hdr)"
    elif [ "$VERIFY_PROFILE" = "nura" ]; then
      warn "设备前 64B md5 ($dev_hdr) != stock 备份 (${BACKUP_HEADER_MD5})：设备当前是自定义/旧版主线 recovery（nura 替换路径，跳过 stock 头比对）"
    else
      fail "设备前 64B md5 ($dev_hdr) != 备份 ($BACKUP_HEADER_MD5)" header-compare
    fi
  else
    fail "前 64B md5 读取失败 (dev='$dev_hdr' backup='${BACKUP_HEADER_MD5:-}')" header-compare
  fi

  # boot 分区只读比对：boot 未被动过 = recovery 失败后还能长按电源回系统
  if [ "$QUICK" = "1" ]; then
    info "--quick：跳过 boot 分区 64MiB md5 比对"
  elif [ -f "$BOOT_BACKUP" ]; then
    local host_boot_md5 dev_boot_md5 t2 t3
    host_boot_md5=$(md5_of_file "$BOOT_BACKUP")
    cmd "adb -s $ADB_SERIAL shell '/data/local/tmp/exploit1 0 \"md5sum /dev/block/bootdevice/by-name/boot\"'"
    t2=$(date +%s)
    dev_boot_md5=$(root_read "md5sum $BOOT_SYMLINK" | extract_md5)
    t3=$(date +%s)
    info "boot md5: 设备=${dev_boot_md5:-?}  备份=$host_boot_md5  (耗时 $((t3-t2))s)"
    if [ -n "$dev_boot_md5" ] && [ "$dev_boot_md5" = "$host_boot_md5" ]; then
      pass "boot 分区 == 备份（启动链未改动；recovery 刷坏可长按电源回系统）"
    elif [ -n "$dev_boot_md5" ]; then
      fail "boot 分区 md5 与备份不一致（boot 被改过？先调查清楚再刷 recovery）" boot-mismatch
    else
      fail "boot 分区 md5 读取失败" boot-read
    fi
  else
    warn "boot 备份不存在，跳过 boot 分区比对: $BOOT_BACKUP"
  fi

  # 已 staged 的回滚镜像（先探测，供空间计算；SELinux enforcing 下 shell 读不到 /cache 时回退 root）
  staged_orig_md5=$(adb_ shell "md5sum /cache/recovery-orig.img" 2>/dev/null | extract_md5)
  if [ -z "$staged_orig_md5" ]; then
    staged_orig_md5=$(root_read "md5sum /cache/recovery-orig.img" | extract_md5)
  fi

  sec "设备: 空间与权限（为刷写准备）"
  local cache_avail_kb data_avail_kb
  cache_avail_kb=$(adb_ shell "df -k /cache" | awk 'NR==2{print $4}')
  data_avail_kb=$(adb_ shell "df -k /data" | awk 'NR==2{print $4}')
  info "/cache 可用: ${cache_avail_kb:-?} KB ($(( ${cache_avail_kb:-0} / 1024 )) MiB)"
  info "/data  可用: ${data_avail_kb:-?} KB ($(( ${data_avail_kb:-0} / 1024 )) MiB)"
  # 回滚源需要 64MiB（已 staging 则不占新增空间）+ 16MiB 余量
  local need_kb=16384
  if [ -n "${staged_orig_md5:-}" ] && [ -n "${BACKUP_MD5:-}" ] && [ "$staged_orig_md5" = "$BACKUP_MD5" ]; then
    info "回滚源已在 /cache，仅需 16MiB 余量"
  else
    need_kb=$((need_kb + PART_SIZE_EXPECTED / 1024))
  fi
  if [ "${cache_avail_kb:-0}" -ge "$need_kb" ]; then
    pass "/cache 空间足够（可用 ${cache_avail_kb} KB >= 需 $need_kb KB）"
  else
    fail "/cache 空间不足: ${cache_avail_kb:-?} KB < $need_kb KB（回滚源 staging 需要）" cache-space
  fi
  if [ "${data_avail_kb:-0}" -ge 131072 ]; then
    pass "/data 空间足够放 staging 副本（>=128MiB）"
  else
    fail "/data 空间不足: ${data_avail_kb:-?} KB" data-space
  fi

  # /cache 写权限（root，access 检查，不实际写）
  cmd "adb -s $ADB_SERIAL shell '/data/local/tmp/exploit1 0 \"[ -w /cache ] && echo CACHE_WRITABLE || echo CACHE_RO\"'"
  local cw; cw=$(root_read '[ -w /cache ] && echo CACHE_WRITABLE || echo CACHE_RO' | grep -E 'CACHE_(WRITABLE|RO)' | head -n1)
  if [ "$cw" = "CACHE_WRITABLE" ]; then
    pass "root 对 /cache 有写权限（staging 路径可用）"
  else
    fail "root 对 /cache 不可写: $cw" cache-writable
  fi

  if [ -n "$staged_orig_md5" ]; then
    if [ -n "${BACKUP_MD5:-}" ] && [ "$staged_orig_md5" = "$BACKUP_MD5" ]; then
      pass "设备 /cache/recovery-orig.img 已存在且 md5 == 备份（回滚无需再 push）"
    else
      warn "设备 /cache/recovery-orig.img 存在但 md5 与备份不一致: $staged_orig_md5"
    fi
  else
    info "/cache/recovery-orig.img 尚未 staging（flash --execute 会自动推送备份）"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
BACKUP_MD5=""; BACKUP_HEADER_MD5=""; CURRENT_MD5=""; IMAGE_MD5=""
CHECK_BACKUP_RC=0

printf '%s\n' "=============================================================="
printf 'R5 recovery 只读校验  %s\n' "$(date '+%F %T %z')"
printf '设备: %s   分区: %s (%s)\n' "$ADB_SERIAL" "$PART_SYMLINK" "$PART_DEV_EXPECTED"
printf '镜像: %s\n' "$IMAGE"
printf '%s\n' "=============================================================="

check_backup || CHECK_BACKUP_RC=1
check_image || true
if [ "$SKIP_DEVICE" = "1" ]; then
  sec "设备侧"
  skip "--skip-device 指定，跳过"
else
  check_device || true
fi

sec "汇总"
printf '  PASS=%d  WARN=%d  FAIL=%d  SKIP=%d\n' "$N_PASS" "$N_WARN" "$N_FAIL" "$N_SKIP"
if [ "$N_FAIL" -gt 0 ]; then
  printf '  %s有 %d 项失败：%s%s\n' "$C_RED" "$N_FAIL" "${FAILED_CHECKS[*]}" "$C_RST"
  printf '\n结论: %sFAIL%s — 不要刷写，先修复上述项。\n' "$C_RED" "$C_RST"
  exit 1
fi
printf '\n结论: %sPASS%s — 本地镜像结构合法、设备写前状态已核对。\n' "$C_GRN" "$C_RST"
printf '下一步（真正刷写，默认 dry-run）：\n  %s/flash-recovery.sh --image %s\n' "$TOOLS_DIR" "$IMAGE"
exit 0
