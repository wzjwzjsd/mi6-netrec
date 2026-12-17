#!/usr/bin/env bash
# flash-recovery.sh — 把网络 recovery 镜像刷进 sagit recovery 分区（默认 dry-run，绝不写设备）
#
# 设计红线：
#   * 默认 dry-run：只做只读前置检查 + 打印将要执行的命令，不 push、不 dd、不写任何分区；
#   * 只有显式 --execute（且交互输入 FLASH，或同时给 --yes）才会真正写 /dev/block/sda15；
#   * 只写 recovery 分区；boot / system / modem 分区一概不碰（脚本里有硬编码断言）；
#   * 写前保证设备 /cache 上已有 recovery-orig.img（原始备份）且 md5 校验通过，随时可回滚；
#   * 写后立即回读 md5 比对；任何一步异常都会停止并打印回滚指令（--auto-rollback 可自动回滚）。
#
# 用法：
#   ./flash-recovery.sh                          # dry-run：检查 + 打印计划
#   ./flash-recovery.sh --image netrec.img       # 指定镜像（默认 artifacts/netrec.img）
#   ./flash-recovery.sh --execute                # 真正刷写（需交互确认 FLASH）
#   ./flash-recovery.sh --execute --yes          # 真正刷写（非交互，自动化用）
#   ./flash-recovery.sh --rehearse               # 演练：真做 push/cp/md5 staging，但不 dd 写分区
#   ./flash-recovery.sh --execute --yes --auto-rollback   # 写/校验失败时自动用备份回滚
#   ./flash-recovery.sh --execute --skip-orig-stage       # 跳过 /cache/recovery-orig.img staging（不推荐）
#   ./flash-recovery.sh --quick                  # 跳过 boot 分区 64MiB md5 对比（省 ~5s）
#   ./flash-recovery.sh --log-dir DIR            # 日志目录（默认 artifacts/）
#
# 退出码：0=成功/ dry-run 通过；1=前置检查失败（未写设备）；2=用法；3=已尝试写但状态需人工确认；
#         4=用户取消；5=自动回滚后结束。
#
# 实测环境事实（2026-12-12，详见 docs/flash-rollback.md）：
#   * sagit recovery = /dev/block/sda15（64MiB），by-name 链接指向它；
#   * 设备 toybox dd 编译时禁用了 conv=/iflag=/oflag=（会报 "conv option disabled"），
#     所以本条流水线的写法是：dd ... bs=4096  →  sync  →  blockdev --flushbufs  →  sync，
#     再用 `dd ... bs=4096 count=N | md5sum` 回读比对；不要给这里加 conv=fsync（会直接失败）；
#   * 临时 root：/data/local/tmp/exploit1 0 "cmd"（per-process root；运行后 SELinux 变 permissive，
#     重启恢复；恢复命令 `echo 1 > /sys/selinux/enforce` 需 root，交给 lead 统一处理）；
#   * /cache 232MiB（可用 ~220MiB），放 netrec.img + recovery-orig.img 共 <128MiB 足够；
#     镜像先 adb push 到 /data/local/tmp（shell 可写），再由 root cp 进 /cache 并 chmod 644。
#
set -uo pipefail

# ---------------------------------------------------------------------------
# 默认配置
# ---------------------------------------------------------------------------
TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$TOOLS_DIR/.." && pwd)"

ADB_SERIAL="${ADB_SERIAL:-192.168.2.100:5555}"
ROOT_BIN="${ROOT_BIN:-/data/local/tmp/exploit1}"
PART_SYMLINK="/dev/block/bootdevice/by-name/recovery"
PART_DEV="/dev/block/sda15"
PART_SIZE=67108864
# 硬编码禁区：本脚本允许写的分区仅 recovery；下列断言用于防止手滑改错变量
FORBIDDEN_PART_SYMLINKS="/dev/block/bootdevice/by-name/boot /dev/block/bootdevice/by-name/system /dev/block/bootdevice/by-name/modem /dev/block/sde40 /dev/block/sde41 /dev/block/sde43"

BACKUP_DIR="${MI6_BACKUP_DIR:-$HOME/mi6-backup}"
BACKUP_IMG="$BACKUP_DIR/partitions/recovery.img"
BOOT_BACKUP="$BACKUP_DIR/partitions/boot.img"
MANIFEST="$BACKUP_DIR/manifest_partitions.md5"
BOOT_SYMLINK="/dev/block/bootdevice/by-name/boot"

DEFAULT_IMAGE="$ROOT_DIR/artifacts/netrec.img"
IMAGE="$DEFAULT_IMAGE"
IMAGE_EXPLICIT=0
WORK_DIR="$ROOT_DIR/artifacts/stage"
LOG_DIR="$ROOT_DIR/artifacts"
BS=4096

CACHE_IMG="/cache/netrec.img"
CACHE_ORIG="/cache/recovery-orig.img"
TMP_IMG="/data/local/tmp/r5-netrec.img"
TMP_ORIG="/data/local/tmp/r5-recovery-orig.img"

EXECUTE=0
REHEARSE=0
STAGE_MODE="dry"     # dry | execute（execute 表示允许做 push/cp 等设备文件写入）
ASSUME_YES=0
AUTO_ROLLBACK=0
SKIP_ORIG_STAGE=0
QUICK=0

# 统计/状态
N_PASS=0; N_WARN=0
STAGE_FILE=""; STAGE_SIZE=0; STAGE_MD5=""; STAGE_PAGES=0
IMAGE_MD5=""; IMAGE_SIZE=""; BACKUP_MD5=""; BOOT_BACKUP_MD5=""; CURRENT_MD5=""
PREFLIGHT_FAIL=0
WRITE_ATTEMPTED=0

C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_CYA=$'\033[36m'; C_RST=$'\033[0m'
if [ ! -t 1 ]; then C_RED=""; C_GRN=""; C_YEL=""; C_CYA=""; C_RST=""; fi

# ---------------------------------------------------------------------------
# 日志与输出
# ---------------------------------------------------------------------------
LOG_FILE=""
init_log() {
  mkdir -p "$LOG_DIR" || { echo "无法创建日志目录: $LOG_DIR" >&2; exit 2; }
  local mode="dryrun"
  [ "$REHEARSE" = "1" ] && mode="rehearse"
  [ "$EXECUTE" = "1" ] && mode="execute"
  LOG_FILE="$LOG_DIR/flash-$(date +%Y%m%d-%H%M%S)-$mode.log"
  exec > >(tee -a "$LOG_FILE") 2>&1
  printf '################################################################\n'
  printf '# flash-recovery.sh  %s\n' "$(date '+%F %T %z')"
  printf '# mode=%s  serial=%s  image=%s\n' "$mode" "$ADB_SERIAL" "$IMAGE"
  printf '# argv: %s\n' "$*"
  printf '# 日志: %s\n' "$LOG_FILE"
  printf '################################################################\n'
}
step() { printf '\n%s==== %s ====%s\n' "$C_CYA" "$1" "$C_RST"; }
ok()   { N_PASS=$((N_PASS+1)); printf '  %sPASS%s  %s\n' "$C_GRN" "$C_RST" "$1"; }
warn() { N_WARN=$((N_WARN+1)); printf '  %sWARN%s  %s\n' "$C_YEL" "$C_RST" "$1"; }
bad()  { PREFLIGHT_FAIL=1; printf '  %sFAIL%s  %s\n' "$C_RED" "$C_RST" "$1"; }
info() { printf '        %s\n' "$1"; }
# 打印可复制执行的命令（记录进日志）
logcmd() { printf '        %s$ %s%s\n' "$C_CYA" "$1" "$C_RST"; }
raw_log() { printf '%s\n' "$1" | sed 's/^/        | /'; }
die() { printf '\n%sERROR: %s%s\n' "$C_RED" "$1" "$C_RST"; exit "${2:-2}"; }

usage() { sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --image) IMAGE="${2:?--image 需要路径}"; IMAGE_EXPLICIT=1; shift 2 ;;
    --backup) BACKUP_IMG="${2:?--backup 需要路径}"; shift 2 ;;
    --serial) ADB_SERIAL="${2:?--serial 需要值}"; shift 2 ;;
    --execute) EXECUTE=1; shift ;;
    --rehearse) REHEARSE=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --auto-rollback) AUTO_ROLLBACK=1; shift ;;
    --skip-orig-stage) SKIP_ORIG_STAGE=1; shift ;;
    --quick) QUICK=1; shift ;;
    --log-dir) LOG_DIR="${2:?--log-dir 需要目录}"; shift 2 ;;
    --bs) BS="${2:?--bs 需要值}"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "未知参数: $1" >&2; usage ;;
  esac
done

if [ "$EXECUTE" = "1" ] && [ "$REHEARSE" = "1" ]; then
  die "--execute 与 --rehearse 互斥：演练模式不会写分区，请二选一"
fi
if [ "$EXECUTE" = "1" ] || [ "$REHEARSE" = "1" ]; then
  STAGE_MODE="execute"
fi

case "$BS" in
  ''|*[!0-9]*) die "--bs 必须是正整数: $BS" ;;
esac
[ "$BS" -ge 512 ] || die "--bs 不能小于 512" 

# 禁区分区断言（防止将来改错变量把 dd 写到 boot/system/modem）
assert_target_is_recovery() {
  for f in $FORBIDDEN_PART_SYMLINKS; do
    if [ "$PART_SYMLINK" = "$f" ]; then
      die "内部断言失败：目标 $PART_SYMLINK 在禁写名单里（只允许写 recovery）"
    fi
  done
  if [ "$PART_SYMLINK" != "/dev/block/bootdevice/by-name/recovery" ]; then
    die "内部断言失败：PART_SYMLINK=$PART_SYMLINK 不是 recovery 分区链接"
  fi
}

# ---------------------------------------------------------------------------
# 设备/本地工具函数
# ---------------------------------------------------------------------------
adb_() { adb -s "$ADB_SERIAL" "$@" 2>&1; }
root_run() { adb -s "$ADB_SERIAL" shell "/data/local/tmp/exploit1 0 \"$1\"" 2>&1; }
root_ok() {
  local i out
  for i in 1 2 3; do
    out=$(root_run 'id')
    printf '%s' "$out" | grep -qF '[+] ROOT: uid=0' && return 0
    sleep 1
  done
  return 1
}
# 只读 root 命令带重试（exploit 偶发 clobber 失败；读操作幂等，可安全重试）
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
extract_md5() { grep -oE '^[0-9a-f]{32}' | head -n 1; }
md5_file() { md5sum "$1" 2>/dev/null | awk '{print $1}'; }
size_of() { stat -c %s "$1" 2>/dev/null; }
device_shell_md5() { # $1=device path（shell 用户可读）
  adb -s "$ADB_SERIAL" shell "md5sum $1" 2>&1 | extract_md5
}
# shell 读不到时回退临时 root 只读（SELinux enforcing 下 shell 可能读不了 /cache）
device_md5_any() {
  local m
  m=$(device_shell_md5 "$1")
  if [ -z "$m" ]; then
    m=$(root_read "md5sum $1" | extract_md5)
  fi
  printf '%s' "$m"
}
show_adb() { logcmd "adb -s $ADB_SERIAL $1"; }
show_root() { logcmd "adb -s $ADB_SERIAL shell '$ROOT_BIN 0 \"$1\"'"; }

# 从 dd 输出解析实际传输字节数（成功打印字节数，失败返回 1）。
#   * BSD/macOS dd : "N bytes transferred in ..."
#   * Android toybox: "N bytes (38 M) copied, ..."（设备实际输出格式）
#   * GNU coreutils : "N bytes copied, ..."
#   * 兜底：没有 bytes 行时用 "N+M records in/out" * bs 估算（stage 已页对齐，M=0）
# 注意：这只是写后 md5 校验前的快速自检，最终以 verify_readback 的整段 md5 为准。
parse_dd_bytes() {
  local out="$1" bs="${2:-0}" clean n rec
  clean=$(printf '%s\n' "$out" | tr -d '\r')
  n=$(printf '%s\n' "$clean" | grep -oE '^[[:space:]]*[0-9]+ bytes transferred' | head -n1 | awk '{print $1}')
  if [ -z "$n" ]; then
    n=$(printf '%s\n' "$clean" | grep -oE '^[[:space:]]*[0-9]+ bytes( \([^)]*\))? copied' | head -n1 | awk '{print $1}')
  fi
  if [ -z "$n" ]; then
    rec=$(printf '%s\n' "$clean" | grep -oE '^[[:space:]]*[0-9]+\+[0-9]+ records out' | head -n1 | awk -F'+' '{print $1}')
    if [ -z "$rec" ]; then
      rec=$(printf '%s\n' "$clean" | grep -oE '^[[:space:]]*[0-9]+\+[0-9]+ records in' | head -n1 | awk -F'+' '{print $1}')
    fi
    rec="${rec//[!0-9]/}"; bs="${bs//[!0-9]/}"
    if [ -n "$rec" ] && [ -n "$bs" ] && [ "$bs" -gt 0 ]; then
      n=$((10#$rec * 10#$bs))
    fi
  fi
  case "${n:-}" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$n"
}

# ---------------------------------------------------------------------------
# 1. 前置检查：本地镜像与备份
# ---------------------------------------------------------------------------
check_local() {
  step "前置检查：本地镜像与备份"
  mkdir -p "$WORK_DIR" || { bad "无法创建 staging 目录: $WORK_DIR"; return; }

  # --- 镜像 ---
  if [ ! -f "$IMAGE" ]; then
    if [ "$IMAGE_EXPLICIT" = "1" ]; then
      bad "镜像不存在: $IMAGE"
    else
      bad "目标镜像尚未产出: $IMAGE（请用 --image 指定，或等 R4 流水线生成）"
    fi
    info "跳过镜像结构校验，继续校验备份与设备（仍未写任何分区）"
  else
    local size; size=$(size_of "$IMAGE")
    info "镜像: $IMAGE  大小: $size B"
    if [ "${size:-0}" -gt 0 ] && [ "$size" -le "$PART_SIZE" ]; then
      ok "镜像大小 $size <= 分区上限 $PART_SIZE（余量 $((PART_SIZE - size)) B）"
    else
      bad "镜像大小非法/超限: ${size:-?} B（上限 $PART_SIZE）"
    fi

    if [ -x "$TOOLS_DIR/verify-recovery.sh" ]; then
      info "调用 verify-recovery.sh 做镜像结构校验（host-only）:"
      local vlog="$WORK_DIR/verify-image.log"
      local vprof="hybrid"
      case "$IMAGE" in *nura*|*Nura*) vprof="nura" ;; esac
      info "镜像 profile: $vprof"
      if ADB_SERIAL="$ADB_SERIAL" VERIFY_PROFILE="$vprof" "$TOOLS_DIR/verify-recovery.sh" --skip-device --image "$IMAGE" >"$vlog" 2>&1; then
        tail -n 20 "$vlog" | sed 's/^/        | /'
        ok "verify-recovery.sh --skip-device 通过（镜像结构合法）"
      else
        tail -n 30 "$vlog" | sed 's/^/        | /'
        bad "verify-recovery.sh --skip-device 未通过（镜像结构有问题，禁止刷写）"
      fi
    else
      warn "verify-recovery.sh 不存在/不可执行，退化为内联基础检查"
      local magic; magic=$(dd if="$IMAGE" bs=1 count=8 2>/dev/null)
      [ "$magic" = "ANDROID!" ] && ok "magic ANDROID!" || bad "magic 不是 ANDROID!"
    fi

    IMAGE_SIZE=$size
    IMAGE_MD5=$(md5_file "$IMAGE")
    info "镜像 md5: $IMAGE_MD5"
  fi

  # --- 备份（回滚源，最重要） ---
  if [ ! -f "$BACKUP_IMG" ]; then
    bad "原始备份不存在: $BACKUP_IMG（外置盘挂载了吗？没有备份禁止刷写）"
    return
  fi
  local bsize; bsize=$(size_of "$BACKUP_IMG")
  if [ "$bsize" = "$PART_SIZE" ]; then
    ok "原始备份存在且大小 == 分区: $BACKUP_IMG"
  else
    bad "原始备份大小异常: $bsize != $PART_SIZE"
  fi
  BACKUP_MD5=$(md5_file "$BACKUP_IMG")
  info "原始备份 md5: $BACKUP_MD5"
  if [ -f "$MANIFEST" ]; then
    local mm; mm=$(awk -v n="recovery.img" '$2==n{print $1}' "$MANIFEST" | head -n1)
    if [ -n "$mm" ] && [ "$mm" = "$BACKUP_MD5" ]; then
      ok "备份 md5 与 manifest_partitions.md5 一致"
    elif [ -n "$mm" ]; then
      bad "备份 md5($BACKUP_MD5) != manifest($mm)：备份可能损坏，禁止刷写"
    else
      warn "manifest 无 recovery.img 条目，跳过比对"
    fi
  else
    warn "manifest 不存在，跳过 md5 清单比对: $MANIFEST"
  fi
  if [ -f "$BOOT_BACKUP" ]; then
    BOOT_BACKUP_MD5=$(md5_file "$BOOT_BACKUP")
  else
    warn "boot 备份不存在，无法在写后核对 boot 未被改动: $BOOT_BACKUP"
  fi

  # --- 工作目录 ---
  local wavail
  wavail=$(df -k "$WORK_DIR" 2>/dev/null | awk 'NR==2{print $4}')
  if [ "${wavail:-0}" -ge 131072 ]; then
    ok "host staging 目录空间足够: $WORK_DIR（可用 ${wavail} KB）"
  else
    bad "host staging 目录空间不足: ${wavail:-?} KB"
  fi
}

# ---------------------------------------------------------------------------
# 2. 前置检查：设备侧（全部只读）
# ---------------------------------------------------------------------------
check_device() {
  step "前置检查：设备侧（只读）"
  command -v adb >/dev/null 2>&1 || { bad "host 未安装 adb"; return; }

  show_adb "get-state"
  local state; state=$(adb -s "$ADB_SERIAL" get-state 2>&1 | head -n1)
  if [ "$state" = "device" ]; then ok "adb 在线: $ADB_SERIAL"; else
    bad "adb 不在线: state=$state"; return
  fi

  local dev; dev=$(adb -s "$ADB_SERIAL" shell getprop ro.product.device 2>/dev/null | tr -d '\r\n')
  [ "$dev" = "sagit" ] && ok "机型: sagit" || bad "机型不是 sagit: $dev"

  local selinux; selinux=$(adb -s "$ADB_SERIAL" shell getenforce 2>/dev/null | tr -d '\r\n')
  info "SELinux 当前: $selinux（跑 root 只读命令后 exploit 会置 permissive，重启恢复）"

  show_adb "shell ls -l $PART_SYMLINK"
  local link; link=$(adb -s "$ADB_SERIAL" shell "ls -l $PART_SYMLINK" 2>&1 | tr -d '\r')
  if printf '%s' "$link" | grep -q "$PART_DEV"; then
    ok "by-name/recovery -> $PART_DEV"
  else
    bad "by-name/recovery 未指向 $PART_DEV: $link"
  fi

  if ! root_ok; then
    bad "临时 root 不可用: $ROOT_BIN（exploit 未就绪？）"
    return
  fi
  ok "临时 root 可用（CVE-2019-2215）"

  local bat
  bat=$(adb -s "$ADB_SERIAL" shell "dumpsys battery" 2>/dev/null | awk -F': *' '/ level:/{print $2}' | head -n1)
  info "电量: ${bat:-?}%（刷写中途断电会留下半写状态，务必保持电量充足）"
  if [ "${bat:-0}" -ge 50 ]; then
    ok "电量 >= 50%"
  elif [ "${bat:-0}" -ge 40 ]; then
    warn "电量 ${bat}% 偏低（建议 >=50% 再刷；40~49% 仍允许但风险上升）"
  else
    bad "电量 ${bat:-?}% < 40%，禁止刷写：先充电"
  fi

  show_root "blockdev --getsize64 $PART_SYMLINK"
  local psize; psize=$(root_read "blockdev --getsize64 $PART_SYMLINK" | grep -E '^[0-9]+$' | head -n1)
  [ "$psize" = "$PART_SIZE" ] && ok "分区容量 $PART_SIZE B (64MiB)" || bad "分区容量异常: ${psize:-?}"

  show_root "md5sum $PART_SYMLINK"
  CURRENT_MD5=$(root_read "md5sum $PART_SYMLINK" | extract_md5)
  if [ -n "$CURRENT_MD5" ]; then
    ok "当前 recovery md5: $CURRENT_MD5"
    if [ -n "$BACKUP_MD5" ] && [ "$CURRENT_MD5" = "$BACKUP_MD5" ]; then
      ok "写前状态 == 原始备份（可安全回滚）"
    else
      warn "写前状态 != 原始备份（可能已刷过；回滚源仍是备份文件，继续前请确认这是预期）"
    fi
  else
    bad "当前 recovery md5 读取失败"
  fi

  if [ "$QUICK" = "0" ] && [ -n "$BOOT_BACKUP_MD5" ]; then
    show_root "md5sum $BOOT_SYMLINK"
    local bmd5; bmd5=$(root_read "md5sum $BOOT_SYMLINK" | extract_md5)
    if [ "$bmd5" = "$BOOT_BACKUP_MD5" ]; then
      ok "boot 分区 == 备份（启动链未动，recovery 刷坏可回系统）"
    else
      bad "boot 分区 md5 与备份不一致: ${bmd5:-读失败}（boot 被改过？先调查）"
    fi
  else
    info "--quick 或 boot 备份缺失：跳过 boot 分区 md5 核对"
  fi

  # 设备上已有的 staging 状态（只读；用于空间计算与幂等判断）
  local cimg_md5 corig_md5
  cimg_md5=$(device_md5_any "$CACHE_IMG")
  corig_md5=$(device_md5_any "$CACHE_ORIG")

  local cache_kb data_kb
  cache_kb=$(adb -s "$ADB_SERIAL" shell "df -k /cache" 2>/dev/null | awk 'NR==2{print $4}')
  data_kb=$(adb -s "$ADB_SERIAL" shell "df -k /data" 2>/dev/null | awk 'NR==2{print $4}')
  info "/cache 可用 ${cache_kb:-?} KB；/data 可用 ${data_kb:-?} KB"

  # 动态计算还需占用多少 /cache：已 stage 且 md5 匹配的部分可复用
  local need_kb=16384 img_kb
  if [ -n "$BACKUP_MD5" ] && [ "$corig_md5" = "$BACKUP_MD5" ]; then
    info "/cache 上已有正确回滚源 recovery-orig.img，无需再占 64MiB"
  else
    need_kb=$((need_kb + PART_SIZE / 1024))
  fi
  if [ -n "$IMAGE_SIZE" ]; then img_kb=$(( (IMAGE_SIZE + 4095) / 1024 )); else img_kb=$(( PART_SIZE / 1024 )); fi
  if [ -n "$IMAGE_MD5" ] && [ "$cimg_md5" = "$IMAGE_MD5" ]; then
    info "/cache 上已有同 md5 的 netrec.img，无需再占 ${img_kb} KiB"
  else
    need_kb=$((need_kb + img_kb + 4096))
  fi
  info "本次 staging 预计还需 /cache 空间: ${need_kb} KiB"
  if [ "${cache_kb:-0}" -ge "$need_kb" ]; then
    ok "/cache 空间足够（可用 ${cache_kb} KiB >= 需 ${need_kb} KiB）"
  else
    bad "/cache 空间不足: 可用 ${cache_kb:-?} KiB < 需 ${need_kb} KiB"
  fi
  if [ "${data_kb:-0}" -ge 131072 ]; then
    ok "/data 空间足够（>=128MiB staging）"
  else
    bad "/data 空间不足: ${data_kb:-?} KB"
  fi

  show_root "[ -w /cache ] && echo CACHE_WRITABLE || echo CACHE_RO"
  local cw; cw=$(root_read '[ -w /cache ] && echo CACHE_WRITABLE || echo CACHE_RO' | grep -E 'CACHE_(WRITABLE|RO)' | head -n1)
  [ "$cw" = "CACHE_WRITABLE" ] && ok "root 对 /cache 可写" || bad "root 对 /cache 不可写: $cw"
  if [ -n "$cimg_md5" ] && [ "$cimg_md5" = "$IMAGE_MD5" ]; then
    ok "设备已有同 md5 的 $CACHE_IMG（staging 可跳过 push）"
  elif [ -n "$cimg_md5" ]; then
    info "设备已有 $CACHE_IMG 但 md5($cimg_md5) 与本次镜像不同（会覆盖）"
  else
    info "$CACHE_IMG 尚未 staging"
  fi
  if [ -n "$corig_md5" ] && [ "$corig_md5" = "$BACKUP_MD5" ]; then
    ok "设备已有 $CACHE_ORIG 且 md5 == 备份（回滚源就绪）"
  elif [ -n "$corig_md5" ]; then
    warn "设备 $CACHE_ORIG 存在但 md5($corig_md5) != 备份($BACKUP_MD5)，会重新 staging"
  else
    info "$CACHE_ORIG 尚未 staging（--execute 时自动推送备份）"
  fi
}

# ---------------------------------------------------------------------------
# 3. staging：本地页对齐 → push → root cp /cache → md5 双向校验
# ---------------------------------------------------------------------------
prepare_stage_file() {
  step "staging 准备：本地镜像页对齐"
  STAGE_FILE="$WORK_DIR/netrec.stage.img"
  local size; size=$(size_of "$IMAGE")
  cp -f "$IMAGE" "$STAGE_FILE" || die "无法复制镜像到 staging: $STAGE_FILE"
  local pad=$(( (BS - size % BS) % BS ))
  if [ "$pad" -ne 0 ]; then
    info "镜像 $size B 非 $BS 对齐，尾部补 0x00 $pad B（bootloader 按 header 尺寸解析，忽略尾部填充）"
    dd if=/dev/zero bs=1 count="$pad" 2>/dev/null >> "$STAGE_FILE" || die "补 padding 失败"
  else
    info "镜像已 $BS 对齐（$size B）"
  fi
  STAGE_SIZE=$(size_of "$STAGE_FILE")
  STAGE_MD5=$(md5_file "$STAGE_FILE")
  STAGE_PAGES=$(( STAGE_SIZE / BS ))
  if [ $((STAGE_SIZE % BS)) -ne 0 ] || [ "$STAGE_PAGES" -eq 0 ]; then
    die "staging 文件未页对齐: size=$STAGE_SIZE bs=$BS"
  fi
  if [ "$STAGE_SIZE" -gt "$PART_SIZE" ]; then
    die "staging 大小 $STAGE_SIZE 超过分区 $PART_SIZE"
  fi
  ok "staging 文件: $STAGE_FILE ($STAGE_SIZE B, $STAGE_PAGES 块 @ $BS)"
  info "staging md5: $STAGE_MD5"
}

stage_netrec() {
  step "staging：推送 netrec 镜像到 /cache 并双向校验 md5"

  local existing; existing=$(device_md5_any "$CACHE_IMG")
  if [ -n "$existing" ] && [ "$existing" = "$STAGE_MD5" ]; then
    ok "$CACHE_IMG 已是目标 md5($STAGE_MD5)，跳过 push"
    return 0
  fi

  if [ "$STAGE_MODE" != "execute" ]; then
    show_adb "push $STAGE_FILE $TMP_IMG"
    show_root "cp $TMP_IMG $CACHE_IMG && chmod 644 $CACHE_IMG"
    show_adb "shell md5sum $TMP_IMG"
    show_adb "shell md5sum $CACHE_IMG"
    info "[DRY-RUN] 跳过 push/cp（未写设备）"
    return 0
  fi

  show_adb "push $STAGE_FILE $TMP_IMG"
  local push_out; push_out=$(adb -s "$ADB_SERIAL" push "$STAGE_FILE" "$TMP_IMG" 2>&1)
  raw_log "$push_out"
  if printf '%s' "$push_out" | grep -q '1 file pushed' && ! printf '%s' "$push_out" | grep -qi 'error\|failed'; then
    ok "push 完成: $TMP_IMG"
  else
    bad "push 失败（未写任何分区）"
    return 1
  fi

  local push_md5; push_md5=$(device_shell_md5 "$TMP_IMG")
  if [ "$push_md5" = "$STAGE_MD5" ]; then
    ok "传后 md5 一致: $push_md5"
  else
    bad "传后 md5 不一致: device=${push_md5:-?} local=$STAGE_MD5（未写任何分区）"
    return 1
  fi

  show_root "cp $TMP_IMG $CACHE_IMG && chmod 644 $CACHE_IMG"
  raw_log "$(root_run "cp $TMP_IMG $CACHE_IMG && chmod 644 $CACHE_IMG")"
  local cache_md5; cache_md5=$(device_md5_any "$CACHE_IMG")
  if [ "$cache_md5" = "$STAGE_MD5" ]; then
    ok "$CACHE_IMG md5 校验通过: $cache_md5"
  else
    bad "$CACHE_IMG md5 不一致: device=${cache_md5:-?} local=$STAGE_MD5（未写任何分区）"
    return 1
  fi

  show_root "rm -f $TMP_IMG"
  root_run "rm -f $TMP_IMG" >/dev/null 2>&1 || true
  ok "已清理 /data staging 副本 $TMP_IMG（/cache 副本保留作为写源）"
  return 0
}

stage_orig() {
  step "staging：把原始 recovery 备份放到 /cache/recovery-orig.img（回滚源）"
  if [ "$SKIP_ORIG_STAGE" = "1" ]; then
    warn "--skip-orig-stage：跳过回滚源 staging（不推荐；写前请确认 /cache/recovery-orig.img 已存在且 md5 正确）"
    local m; m=$(device_md5_any "$CACHE_ORIG")
    if [ "$m" = "$BACKUP_MD5" ]; then ok "设备已有正确回滚源: $CACHE_ORIG ($m)"; else bad "回滚源缺失/不一致: ${m:-无}"; return 1; fi
    return 0
  fi

  local existing; existing=$(device_md5_any "$CACHE_ORIG")
  if [ -n "$existing" ] && [ "$existing" = "$BACKUP_MD5" ]; then
    ok "$CACHE_ORIG 已存在且 md5 == 备份，跳过 push"
    return 0
  fi

  if [ "$STAGE_MODE" != "execute" ]; then
    show_adb "push $BACKUP_IMG $TMP_ORIG"
    show_root "cp $TMP_ORIG $CACHE_ORIG && chmod 644 $CACHE_ORIG"
    show_adb "shell md5sum $CACHE_ORIG"
    info "[DRY-RUN] 跳过 push/cp（未写设备）"
    return 0
  fi

  show_adb "push $BACKUP_IMG $TMP_ORIG（64MiB，需数十秒）"
  local push_out; push_out=$(adb -s "$ADB_SERIAL" push "$BACKUP_IMG" "$TMP_ORIG" 2>&1)
  raw_log "$push_out"
  if ! printf '%s' "$push_out" | grep -q '1 file pushed'; then
    bad "回滚源 push 失败（未写任何分区）"
    return 1
  fi
  local pm; pm=$(device_shell_md5 "$TMP_ORIG")
  if [ "$pm" != "$BACKUP_MD5" ]; then
    bad "回滚源传后 md5 不一致: device=${pm:-?} host=$BACKUP_MD5（未写任何分区）"
    return 1
  fi
  ok "回滚源传后 md5 一致"

  show_root "cp $TMP_ORIG $CACHE_ORIG && chmod 644 $CACHE_ORIG"
  raw_log "$(root_run "cp $TMP_ORIG $CACHE_ORIG && chmod 644 $CACHE_ORIG")"
  local cm; cm=$(device_md5_any "$CACHE_ORIG")
  if [ "$cm" = "$BACKUP_MD5" ]; then
    ok "$CACHE_ORIG md5 校验通过: $cm（随时可在设备上 dd 回滚）"
  else
    bad "$CACHE_ORIG md5 不一致: device=${cm:-?} host=$BACKUP_MD5（未写任何分区）"
    return 1
  fi
  show_root "rm -f $TMP_ORIG"
  root_run "rm -f $TMP_ORIG" >/dev/null 2>&1 || true
  ok "已清理 /data 回滚源副本（/cache 副本保留）"
  return 0
}

# ---------------------------------------------------------------------------
# 4. 写入 recovery 分区 + 落盘 + 回读校验
# ---------------------------------------------------------------------------
WRITE_CMD() {
  printf 'dd if=%s of=%s bs=%s && sync && blockdev --flushbufs %s && sync' \
    "$CACHE_IMG" "$PART_SYMLINK" "$BS" "$PART_SYMLINK"
}
READBACK_CMD() {
  printf 'dd if=%s bs=%s count=%s 2>/dev/null | md5sum' "$PART_SYMLINK" "$BS" "$STAGE_PAGES"
}

flash_partition() {
  step "写入 recovery 分区（唯一的写操作）"
  assert_target_is_recovery
  show_root "$(WRITE_CMD)"
  info "注意：设备 toybox dd 不支持 conv=fsync，落盘用 sync + blockdev --flushbufs 保证"

  if [ "$REHEARSE" = "1" ]; then
    info "[REHEARSE] staging 已完成，但未执行 dd；以上命令即 --execute 时会执行的确切内容"
    return 0
  fi
  if [ "$EXECUTE" != "1" ]; then
    info "[DRY-RUN] 未执行写入；以上命令即 --execute 时会执行的确切内容"
    return 0
  fi

  WRITE_ATTEMPTED=1
  local out; out=$(root_run "$(WRITE_CMD)")
  raw_log "$out"
  local bytes
  bytes=$(parse_dd_bytes "$out" "$BS" || true)
  if ! printf '%s' "$out" | grep -qF '[+] ROOT: uid=0'; then
    bad "写入命令没有拿到 root（exploit 失败？）——状态不确定，按“部分写入”处理"
    return 1
  fi
  if [ -z "$bytes" ]; then
    bad "dd 输出中找不到传输字节数（BSD 'bytes transferred' / toybox 'bytes (…) copied' / records in/out 均未匹配）"
    return 1
  fi
  if [ "$bytes" != "$STAGE_SIZE" ]; then
    bad "dd 传输字节数异常: $bytes != 期望 $STAGE_SIZE"
    return 1
  fi
  ok "dd 完成: $bytes B 已写入 $PART_SYMLINK 并 sync/flushbus 落盘"
  return 0
}

verify_readback() {
  step "回读校验：新镜像 md5"
  show_root "$(READBACK_CMD)"
  if [ "$REHEARSE" = "1" ]; then
    info "[REHEARSE] 未执行回读（写入后才需要）"
    return 0
  fi
  if [ "$EXECUTE" != "1" ]; then
    info "[DRY-RUN] 未执行回读（--execute 时这里会与 staging md5 比对）"
    return 0
  fi
  local rb; rb=$(root_read "$(READBACK_CMD)" | extract_md5)
  if [ -z "$rb" ]; then
    bad "回读 md5 失败"
    return 1
  fi
  if [ "$rb" = "$STAGE_MD5" ]; then
    ok "回读 md5 == 源 md5 ($rb) —— recovery 分区已正确写入"
    return 0
  else
    bad "回读 md5 不一致: device=$rb source=$STAGE_MD5"
    return 1
  fi
}

verify_boot_untouched() {
  step "复核：boot 分区未被改动"
  if [ "$REHEARSE" = "1" ]; then
    info "[REHEARSE] 未执行（--execute 成功后会再读 boot md5 与备份比对）"
    return 0
  fi
  if [ "$EXECUTE" != "1" ]; then
    info "[DRY-RUN] 未执行（--execute 成功后会再读 boot md5 与备份比对）"
    return 0
  fi
  if [ -z "$BOOT_BACKUP_MD5" ]; then
    warn "boot 备份 md5 未知，跳过核对"
    return 0
  fi
  show_root "md5sum $BOOT_SYMLINK"
  local bmd5; bmd5=$(root_run "md5sum $BOOT_SYMLINK" | extract_md5)
  if [ "$bmd5" = "$BOOT_BACKUP_MD5" ]; then
    ok "boot 分区 md5 仍 == 备份（$bmd5）"
    return 0
  fi
  bad "boot 分区 md5 变了: device=${bmd5:-?} backup=$BOOT_BACKUP_MD5（本脚本不写 boot，立即停止并排查）"
  return 1
}

# ---------------------------------------------------------------------------
# 5. 失败后的状态判定与回滚
# ---------------------------------------------------------------------------
assess_state() {
  step "状态判定（写操作异常后）"
  show_root "md5sum $PART_SYMLINK"
  local full; full=$(root_read "md5sum $PART_SYMLINK" | extract_md5)
  show_root "$(READBACK_CMD)"
  local prefix; prefix=$(root_read "$(READBACK_CMD)" | extract_md5)
  info "当前分区全量 md5: ${full:-读失败}"
  info "当前分区前 ${STAGE_PAGES} 块 md5: ${prefix:-读失败}"
  info "期望新镜像 md5: $STAGE_MD5"
  info "期望原始备份 md5: $BACKUP_MD5"
  if [ -n "$prefix" ] && [ "$prefix" = "$STAGE_MD5" ]; then
    printf '  %s判定：新镜像其实已完整写入（可能是命令输出丢失）→ 请再跑 verify-recovery.sh 复核%s\n' "$C_YEL" "$C_RST"
    STATE="likely-written"
  elif [ -n "$full" ] && [ "$full" = "$BACKUP_MD5" ]; then
    printf '  %s判定：分区仍是原始内容（写入未发生/未生效）→ 可择机重试%s\n' "$C_YEL" "$C_RST"
    STATE="original"
  else
    printf '  %s判定：部分写入/未知状态 → 建议立即回滚到原始备份%s\n' "$C_RED" "$C_RST"
    STATE="partial"
  fi
}

print_rollback_help() {
  printf '\n%s---------------- 回滚方法 ----------------%s\n' "$C_YEL" "$C_RST"
  printf '设备上已有回滚源: %s（md5 已校验 == 原始备份）\n' "$CACHE_ORIG"
  printf '方法 A（推荐，host 执行；默认 dry-run，加 --execute 才写）：\n'
  printf '    %s/recover-orig.sh --execute --yes\n' "$TOOLS_DIR"
  printf '方法 B（host 直接命令，设备仍能联网 adb 时）：\n'
  printf "    adb -s %s shell '%s 0 \"dd if=%s of=%s bs=%s && sync && blockdev --flushbufs %s && sync\"'\n" \
    "$ADB_SERIAL" "$ROOT_BIN" "$CACHE_ORIG" "$PART_SYMLINK" "$BS" "$PART_SYMLINK"
  printf '方法 C（设备已无法 adb、但只是 recovery 坏）：长按电源键 10s 强制重启 → 正常进系统\n'
  printf '        （boot 分区未动，系统一定能起来）→ 再跑 recover-orig.sh 回刷 recovery。\n'
}

try_auto_rollback() {
  if [ "$AUTO_ROLLBACK" != "1" ]; then
    print_rollback_help
    return 1
  fi
  step "自动回滚：用 /cache/recovery-orig.img 恢复原 recovery"
  if [ ! -x "$TOOLS_DIR/recover-orig.sh" ]; then
    bad "recover-orig.sh 不可执行，无法自动回滚"
    print_rollback_help
    return 1
  fi
  "$TOOLS_DIR/recover-orig.sh" --execute --yes --use-cache \
    --serial "$ADB_SERIAL" --backup "$BACKUP_IMG" --log-dir "$LOG_DIR"
  local rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '\n%s自动回滚完成：recovery 分区已恢复为原始镜像%s\n' "$C_GRN" "$C_RST"
    exit 5
  fi
  bad "自动回滚失败（rc=$rc），请按上面的方法人工处理"
  print_rollback_help
  return 1
}

# ---------------------------------------------------------------------------
# 6. 成功收尾
# ---------------------------------------------------------------------------
print_success() {
  step "完成：下一步操作"
  printf '\n%srecovery 已写入并通过 md5 回读校验。%s\n' "$C_GRN" "$C_RST"
  printf '\n现在重启进入 recovery（注意：此刻起 adb 会断开，Wi-Fi recovery 需要自己连上网络）：\n'
  printf '  1) adb -s %s shell reboot recovery\n' "$ADB_SERIAL"
  printf '  2) 等 60~120s，在手机屏幕/路由器 DHCP 里找新 IP；然后 host: adb connect <新IP>:5555\n'
  printf '  3) 进 recovery 后第一件事只验证「Wi-Fi + adb over Wi-Fi 通了」，不要先刷 ROM。\n'
  printf '\n如果 2 分钟内 recovery 无网络/黑屏/循环：\n'
  printf '  * 长按电源键 10s 强制重启 → 正常进系统（boot 分区未动）\n'
  printf '  * 进系统后跑: %s/recover-orig.sh --execute --yes\n' "$TOOLS_DIR"
  printf '\n回滚源仍在设备上: %s（原 recovery，md5 %s）\n' "$CACHE_ORIG" "$BACKUP_MD5"
  printf '日志: %s\n' "$LOG_FILE"
  printf '\nSELinux 提示：临时 root 已把 SELinux 置 permissive，重启后自动恢复；\n'
  printf '若要立刻恢复（root 下）：echo 1 > /sys/fs/selinux/enforce（lead 统一操作）\n'
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
# 允许测试脚本 source 本文件只取上述函数（如 parse_dd_bytes 的 fixture 单测）；
# 只有直接执行时才跑主流程。
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  return 0
fi
init_log "$@"

step "0. 配置与安全检查"
info "模式: $([ "$EXECUTE" = "1" ] && echo '--execute（会写 recovery 分区）' || echo 'DRY-RUN（默认，绝不写设备）')"
info "镜像: $IMAGE"
info "备份: $BACKUP_IMG"
info "分区: $PART_SYMLINK ($PART_DEV, $PART_SIZE B)"
assert_target_is_recovery
ok "目标分区断言通过：唯一允许写的是 recovery（$PART_DEV）"

if [ "$EXECUTE" = "1" ]; then
  printf '\n%s!! --execute：将真实写入 recovery 分区 !!%s\n' "$C_RED" "$C_RST"
  printf '写前请再次确认：\n'
  printf '  [ ] 电量 >= 50%%（当前会检查，但请人工确认没插着劣质充电器）\n'
  printf '  [ ] 没有 MIUI 系统更新在后台下载/安装\n'
  printf '  [ ] 真正想刷的是 artifacts/netrec.img（md5 与 R4 报告一致）\n'
  printf '  [ ] 已知晓失败回滚路径（recover-orig.sh / 长按电源回系统）\n'
  if [ "$ASSUME_YES" != "1" ]; then
    if [ -t 0 ]; then
      printf '输入 FLASH 继续（其他任意输入取消）: '
      read -r ans
      [ "$ans" = "FLASH" ] || die "已取消，未写任何分区" 4
    else
      die "非交互环境需同时加 --yes 才会执行写入；已取消，未写任何分区" 4
    fi
  else
    warn "--yes 已指定：跳过交互确认（自动化模式）"
  fi
fi

check_local
check_device

if [ "$PREFLIGHT_FAIL" -ne 0 ]; then
  printf '\n%s前置检查有 FAIL，已停止——没有写任何分区。%s\n' "$C_RED" "$C_RST"
  exit 1
fi

prepare_stage_file

if ! stage_orig; then
  printf '\n%s回滚源 staging 失败，已停止——没有写任何分区。%s\n' "$C_RED" "$C_RST"
  exit 1
fi
if ! stage_netrec; then
  printf '\n%s镜像 staging 失败，已停止——没有写任何分区。%s\n' "$C_RED" "$C_RST"
  exit 1
fi

if [ "$REHEARSE" = "1" ]; then
  step "REHEARSE 结果（staging 已真实执行，未写任何分区）"
  info "设备 /cache/netrec.img        md5: $(device_md5_any "$CACHE_IMG")"
  info "设备 /cache/recovery-orig.img md5: $(device_md5_any "$CACHE_ORIG")"
  info "staging 源 md5: $STAGE_MD5"
  info "写入命令（未执行）:"
  info "  adb -s $ADB_SERIAL shell '$ROOT_BIN 0 \"$(WRITE_CMD)\"'"
  info "回读命令（未执行）:"
  info "  adb -s $ADB_SERIAL shell '$ROOT_BIN 0 \"$(READBACK_CMD)\"'"
  printf '\n%sREHEARSE 通过：push/cp/md5 staging 链路可用，未写任何分区。%s\n' "$C_GRN" "$C_RST"
  printf '真正刷写: %s/flash-recovery.sh --image %s --execute\n' "$TOOLS_DIR" "$IMAGE"
  printf '日志: %s\n' "$LOG_FILE"
  exit 0
fi

if [ "$EXECUTE" != "1" ]; then
  step "DRY-RUN 计划（未执行任何写操作）"
  info "以下步骤在 --execute 时会按顺序执行："
  info "  1) 设备 /cache 上确保有 recovery-orig.img（md5 == 备份）"
  info "  2) push staging 镜像 -> /data/local/tmp，root cp 到 $CACHE_IMG（chmod 644），双向 md5 校验"
  info "  3) 写入: adb -s $ADB_SERIAL shell '$ROOT_BIN 0 \"$(WRITE_CMD)\"'"
  info "  4) 落盘: 上面命令里已含 sync + blockdev --flushbufs + sync"
  info "  5) 回读: adb -s $ADB_SERIAL shell '$ROOT_BIN 0 \"$(READBACK_CMD)\"' 与源 md5 比对"
  info "  6) 复核 boot 分区 md5 未变"
  info "  7) 提示 reboot recovery 与回滚命令"
  printf '\n%sDRY-RUN 通过：前置检查 OK，未写任何分区。%s\n' "$C_GRN" "$C_RST"
  printf '真正刷写: %s/flash-recovery.sh --image %s --execute\n' "$TOOLS_DIR" "$IMAGE"
  printf '日志: %s\n' "$LOG_FILE"
  exit 0
fi

# ---- 真正执行 ----
# 写操作失败时先判状态：只有确认「分区仍是原始内容、写入未发生」才允许重试；
# 部分写入/未知状态立即转入回滚，绝不盲目重复 dd。
write_ok=0
attempt=0
while [ "$attempt" -lt 3 ]; do
  attempt=$((attempt+1))
  if flash_partition; then write_ok=1; break; fi
  assess_state
  if [ "$STATE" = "likely-written" ]; then write_ok=1; break; fi
  if [ "$STATE" = "original" ] && [ "$attempt" -lt 3 ]; then
    warn "分区仍为原始内容（写入未发生），2s 后进行第 $((attempt+1)) 次尝试"
    sleep 2
    continue
  fi
  break
done
if [ "$write_ok" -ne 1 ]; then
  try_auto_rollback || true
  exit 3
fi
if ! verify_readback; then
  assess_state
  try_auto_rollback || true
  exit 3
fi
verify_boot_untouched || { bad "boot 核对失败，停止"; exit 3; }

print_success
exit 0
