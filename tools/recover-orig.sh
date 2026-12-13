#!/usr/bin/env bash
# recover-orig.sh — 用原始备份把 sagit 的 recovery 分区回滚到出厂状态（默认 dry-run，绝不写设备）
#
# 用途：刷了 netrec recovery 之后出现黑屏/循环/无网络时，把 recovery 分区写回原始镜像。
#       boot/system/modem 等分区一概不碰；只要 boot 没坏，随时可以长按电源回系统。
#
# 用法：
#   ./recover-orig.sh                        # dry-run：只做检查并打印将执行的命令
#   ./recover-orig.sh --execute              # 真回滚（交互输入 RECOVER 确认；或加 --yes）
#   ./recover-orig.sh --use-cache            # 不重新 push，直接用设备 /cache/recovery-orig.img（须 md5 一致）
#   ./recover-orig.sh --quick                # 跳过 boot 分区 64MiB md5 复核
#   ./recover-orig.sh --backup PATH --serial HOST:PORT --log-dir DIR
#
# 退出码：0=成功/dry-run 通过；1=前置检查失败（未写设备）；2=用法；
#         3=已尝试写但状态需人工确认；4=用户取消。
#
# 与 flash-recovery.sh 的关系：flash 写前会自动把原始备份 stage 到 /cache/recovery-orig.img，
# 所以本脚本通常可以直接 --use-cache --execute 秒回滚；若 /cache 被清过，则从 host 重新 push。
#
# 实测事实（2026-12-12，详见 docs/flash-rollback.md）：
#   * 设备 toybox dd 不支持 conv=/iflag=/oflag=（"conv option disabled"）：dd 后用
#     `sync` + `blockdev --flushbufs <分区>` + `sync` 落盘；
#   * 原始备份 recovery.img = 67108864 B，md5 <stock-recovery-md5>，与设备分区一致；
#   * root 读/写都用 CVE-2019-2215 临时 root（per-process；运行后 SELinux 变 permissive，重启恢复）。
#
set -uo pipefail

TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$TOOLS_DIR/.." && pwd)"

ADB_SERIAL="${ADB_SERIAL:-192.168.2.100:5555}"
ROOT_BIN="${ROOT_BIN:-/data/local/tmp/exploit1}"
PART_SYMLINK="/dev/block/bootdevice/by-name/recovery"
PART_DEV="/dev/block/sda15"
PART_SIZE=67108864
FORBIDDEN_PART_SYMLINKS="/dev/block/bootdevice/by-name/boot /dev/block/bootdevice/by-name/system /dev/block/bootdevice/by-name/modem /dev/block/sde40 /dev/block/sde41 /dev/block/sde43"

BACKUP_DIR="${MI6_BACKUP_DIR:-$HOME/mi6-backup}"
BACKUP_IMG="$BACKUP_DIR/partitions/recovery.img"
BOOT_BACKUP="$BACKUP_DIR/partitions/boot.img"
MANIFEST="$BACKUP_DIR/manifest_partitions.md5"
BOOT_SYMLINK="/dev/block/bootdevice/by-name/boot"

WORK_DIR="$ROOT_DIR/artifacts/stage"
LOG_DIR="$ROOT_DIR/artifacts"
BS=4096

CACHE_ORIG="/cache/recovery-orig.img"
TMP_ORIG="/data/local/tmp/r5-recovery-orig.img"

EXECUTE=0
USE_CACHE=0
ASSUME_YES=0
QUICK=0

N_PASS=0; N_WARN=0; PREFLIGHT_FAIL=0
BACKUP_MD5=""; BOOT_BACKUP_MD5=""; CURRENT_MD5=""; WRITE_ATTEMPTED=0
BACKUP_SIZE=0; BACKUP_PAGES=0

C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_CYA=$'\033[36m'; C_RST=$'\033[0m'
if [ ! -t 1 ]; then C_RED=""; C_GRN=""; C_YEL=""; C_CYA=""; C_RST=""; fi

LOG_FILE=""
init_log() {
  mkdir -p "$LOG_DIR" || { echo "无法创建日志目录: $LOG_DIR" >&2; exit 2; }
  local mode="dryrun"; [ "$EXECUTE" = "1" ] && mode="execute"
  LOG_FILE="$LOG_DIR/recover-orig-$(date +%Y%m%d-%H%M%S)-$mode.log"
  exec > >(tee -a "$LOG_FILE") 2>&1
  printf '################################################################\n'
  printf '# recover-orig.sh  %s\n' "$(date '+%F %T %z')"
  printf '# mode=%s  serial=%s  backup=%s  use_cache=%s\n' "$mode" "$ADB_SERIAL" "$BACKUP_IMG" "$USE_CACHE"
  printf '# 日志: %s\n' "$LOG_FILE"
  printf '################################################################\n'
}

step() { printf '\n%s==== %s ====%s\n' "$C_CYA" "$1" "$C_RST"; }
ok()   { N_PASS=$((N_PASS+1)); printf '  %sPASS%s  %s\n' "$C_GRN" "$C_RST" "$1"; }
warn() { N_WARN=$((N_WARN+1)); printf '  %sWARN%s  %s\n' "$C_YEL" "$C_RST" "$1"; }
bad()  { PREFLIGHT_FAIL=1; printf '  %sFAIL%s  %s\n' "$C_RED" "$C_RST" "$1"; }
info() { printf '        %s\n' "$1"; }
logcmd() { printf '        %s$ %s%s\n' "$C_CYA" "$1" "$C_RST"; }
raw_log() { printf '%s\n' "$1" | sed 's/^/        | /'; }
die() { printf '\n%sERROR: %s%s\n' "$C_RED" "$1" "$C_RST"; exit "${2:-2}"; }
usage() { sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --backup) BACKUP_IMG="${2:?--backup 需要路径}"; shift 2 ;;
    --serial) ADB_SERIAL="${2:?--serial 需要值}"; shift 2 ;;
    --execute) EXECUTE=1; shift ;;
    --use-cache) USE_CACHE=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --quick) QUICK=1; shift ;;
    --log-dir) LOG_DIR="${2:?--log-dir 需要目录}"; shift 2 ;;
    --bs) BS="${2:?--bs 需要值}"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "未知参数: $1" >&2; usage ;;
  esac
done
case "$BS" in ''|*[!0-9]*) die "--bs 必须是正整数: $BS" ;; esac
[ "$BS" -ge 512 ] || die "--bs 不能小于 512"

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
root_read() {
  local i out
  for i in 1 2 3; do
    out=$(root_run "$1")
    if printf '%s' "$out" | grep -qF '[+] ROOT: uid=0'; then printf '%s\n' "$out"; return 0; fi
    sleep 1
  done
  printf '%s\n' "$out"; return 1
}
extract_md5() { grep -oE '^[0-9a-f]{32}' | head -n1; }
md5_file() { md5sum "$1" 2>/dev/null | awk '{print $1}'; }
size_of() { stat -c %s "$1" 2>/dev/null; }
device_shell_md5() { adb -s "$ADB_SERIAL" shell "md5sum $1" 2>&1 | extract_md5; }
device_md5_any() {
  local m; m=$(device_shell_md5 "$1")
  if [ -z "$m" ]; then m=$(root_read "md5sum $1" | extract_md5); fi
  printf '%s' "$m"
}
show_adb() { logcmd "adb -s $ADB_SERIAL $1"; }
show_root() { logcmd "adb -s $ADB_SERIAL shell '$ROOT_BIN 0 \"$1\"'"; }

assert_target_is_recovery() {
  for f in $FORBIDDEN_PART_SYMLINKS; do
    [ "$PART_SYMLINK" = "$f" ] && die "内部断言失败：目标 $PART_SYMLINK 在禁写名单里（只允许 recovery）"
  done
  [ "$PART_SYMLINK" = "/dev/block/bootdevice/by-name/recovery" ] || \
    die "内部断言失败：PART_SYMLINK=$PART_SYMLINK 不是 recovery 分区链接"
}

# ---------------------------------------------------------------------------
# 1. 本地备份校验（回滚源必须可信）
# ---------------------------------------------------------------------------
check_backup() {
  step "回滚源：host 原始备份"
  if [ ! -f "$BACKUP_IMG" ]; then
    bad "原始备份不存在: $BACKUP_IMG（外置盘挂载了吗？没有备份无法回滚）"
    return
  fi
  BACKUP_SIZE=$(size_of "$BACKUP_IMG")
  info "备份: $BACKUP_IMG  大小: $BACKUP_SIZE B"
  if [ "$BACKUP_SIZE" = "$PART_SIZE" ]; then
    ok "备份大小 == 分区大小 ($PART_SIZE B)"
  else
    bad "备份大小异常: $BACKUP_SIZE != $PART_SIZE"
  fi
  BACKUP_MD5=$(md5_file "$BACKUP_IMG")
  info "备份 md5: $BACKUP_MD5"
  if [ -f "$MANIFEST" ]; then
    local mm; mm=$(awk -v n="recovery.img" '$2==n{print $1}' "$MANIFEST" | head -n1)
    if [ -n "$mm" ] && [ "$mm" = "$BACKUP_MD5" ]; then
      ok "备份 md5 与 manifest_partitions.md5 一致"
    elif [ -n "$mm" ]; then
      bad "备份 md5($BACKUP_MD5) != manifest($mm)：备份损坏，禁止回滚写设备"
    else
      warn "manifest 无 recovery.img 条目，跳过比对"
    fi
  else
    warn "manifest 不存在，跳过清单比对"
  fi
  local magic; magic=$(dd if="$BACKUP_IMG" bs=1 count=8 2>/dev/null)
  [ "$magic" = "ANDROID!" ] && ok "备份 magic ANDROID!" || bad "备份 magic 不是 ANDROID!（文件损坏？）"
  BACKUP_PAGES=$(( BACKUP_SIZE / BS ))
  if [ $((BACKUP_SIZE % BS)) -ne 0 ]; then
    bad "备份大小不是 $BS 整数倍，无法按页回读校验"
  fi
  [ -f "$BOOT_BACKUP" ] && BOOT_BACKUP_MD5=$(md5_file "$BOOT_BACKUP") || warn "boot 备份缺失，跳过写后 boot 复核"
}

# ---------------------------------------------------------------------------
# 2. 设备前置检查（只读）
# ---------------------------------------------------------------------------
check_device() {
  step "设备前置检查（只读）"
  command -v adb >/dev/null 2>&1 || { bad "host 未安装 adb"; return; }
  show_adb "get-state"
  local state; state=$(adb -s "$ADB_SERIAL" get-state 2>&1 | head -n1)
  [ "$state" = "device" ] && ok "adb 在线: $ADB_SERIAL" || { bad "adb 不在线: state=$state"; return; }

  local dev; dev=$(adb -s "$ADB_SERIAL" shell getprop ro.product.device 2>/dev/null | tr -d '\r\n')
  [ "$dev" = "sagit" ] && ok "机型: sagit" || bad "机型不是 sagit: $dev"

  local selinux; selinux=$(adb -s "$ADB_SERIAL" shell getenforce 2>/dev/null | tr -d '\r\n')
  info "SELinux 当前: $selinux"

  show_adb "shell ls -l $PART_SYMLINK"
  local link; link=$(adb -s "$ADB_SERIAL" shell "ls -l $PART_SYMLINK" 2>&1 | tr -d '\r')
  printf '%s' "$link" | grep -q "$PART_DEV" && ok "by-name/recovery -> $PART_DEV" || bad "by-name/recovery 未指向 $PART_DEV: $link"

  if ! root_ok; then bad "临时 root 不可用: $ROOT_BIN"; return; fi
  ok "临时 root 可用（CVE-2019-2215）"

  local bat
  bat=$(adb -s "$ADB_SERIAL" shell "dumpsys battery" 2>/dev/null | awk -F': *' '/ level:/{print $2}' | head -n1)
  info "电量: ${bat:-?}%"
  if [ "${bat:-0}" -ge 40 ]; then
    ok "电量 >= 40%"
  else
    bad "电量 ${bat:-?}% < 40%，禁止写设备：先充电"
  fi

  show_root "blockdev --getsize64 $PART_SYMLINK"
  local psize; psize=$(root_read "blockdev --getsize64 $PART_SYMLINK" | grep -E '^[0-9]+$' | head -n1)
  [ "$psize" = "$PART_SIZE" ] && ok "分区容量 $PART_SIZE B" || bad "分区容量异常: ${psize:-?}"

  show_root "md5sum $PART_SYMLINK"
  CURRENT_MD5=$(root_read "md5sum $PART_SYMLINK" | extract_md5)
  if [ -n "$CURRENT_MD5" ]; then
    ok "当前 recovery md5: $CURRENT_MD5"
    if [ -n "$BACKUP_MD5" ] && [ "$CURRENT_MD5" = "$BACKUP_MD5" ]; then
      ok "当前分区已经 == 原始备份（其实无需回滚）"
    fi
  else
    bad "当前 recovery md5 读取失败"
  fi

  local cache_kb
  cache_kb=$(adb -s "$ADB_SERIAL" shell "df -k /cache" 2>/dev/null | awk 'NR==2{print $4}')
  info "/cache 可用: ${cache_kb:-?} KB"
  local staged_md5; staged_md5=$(device_md5_any "$CACHE_ORIG")
  local need_kb=16384
  if [ "$USE_CACHE" = "1" ]; then
    if [ -n "$staged_md5" ] && [ "$staged_md5" = "$BACKUP_MD5" ]; then
      ok "设备 /cache/recovery-orig.img md5 == 备份（--use-cache 可用）"
    else
      bad "--use-cache 但设备 /cache/recovery-orig.img 不可用/md5 不符: ${staged_md5:-无}"
    fi
    info "--use-cache：不再 push，回滚源已在设备上"
  elif [ -n "$staged_md5" ] && [ "$staged_md5" = "$BACKUP_MD5" ]; then
    ok "设备已有正确 /cache/recovery-orig.img，无需 push（等价于 --use-cache）"
  else
    need_kb=$((need_kb + PART_SIZE / 1024))
    info "需要 push 备份（64MiB）到设备"
  fi
  info "本次 /cache 预计新增占用: ${need_kb} KiB"
  if [ "${cache_kb:-0}" -ge "$need_kb" ]; then
    ok "/cache 空间足够（可用 ${cache_kb} KiB >= 需 ${need_kb} KiB）"
  else
    bad "/cache 空间不足: ${cache_kb:-?} KiB < 需 ${need_kb} KiB"
  fi

  show_root "[ -w /cache ] && echo CACHE_WRITABLE || echo CACHE_RO"
  local cw; cw=$(root_read '[ -w /cache ] && echo CACHE_WRITABLE || echo CACHE_RO' | grep -E 'CACHE_(WRITABLE|RO)' | head -n1)
  [ "$cw" = "CACHE_WRITABLE" ] && ok "root 对 /cache 可写" || bad "root 对 /cache 不可写: $cw"

  local data_kb
  data_kb=$(adb -s "$ADB_SERIAL" shell "df -k /data" 2>/dev/null | awk 'NR==2{print $4}')
  if [ "${data_kb:-0}" -ge 65536 ]; then
    ok "/data 空间足够（push 需要 ~64MiB + 余量）"
  else
    bad "/data 空间不足: ${data_kb:-?} KB"
  fi
}

# ---------------------------------------------------------------------------
# 3. staging 回滚源到 /cache
# ---------------------------------------------------------------------------
stage_orig() {
  step "staging：确认回滚源已在 /cache/recovery-orig.img"
  local existing; existing=$(device_md5_any "$CACHE_ORIG")
  if [ -n "$existing" ] && [ "$existing" = "$BACKUP_MD5" ]; then
    ok "$CACHE_ORIG 已存在且 md5 == 备份，跳过 push"
    return 0
  fi
  if [ "$USE_CACHE" = "1" ]; then
    bad "--use-cache 但 $CACHE_ORIG 不可用，无法回滚"
    return 1
  fi
  if [ "$EXECUTE" != "1" ]; then
    show_adb "push $BACKUP_IMG $TMP_ORIG"
    show_root "cp $TMP_ORIG $CACHE_ORIG && chmod 644 $CACHE_ORIG"
    show_adb "shell md5sum $CACHE_ORIG"
    info "[DRY-RUN] 跳过 push/cp（未写设备）"
    return 0
  fi

  show_adb "push $BACKUP_IMG $TMP_ORIG（64MiB）"
  local push_out; push_out=$(adb -s "$ADB_SERIAL" push "$BACKUP_IMG" "$TMP_ORIG" 2>&1)
  raw_log "$push_out"
  if ! printf '%s' "$push_out" | grep -q '1 file pushed'; then
    bad "push 失败（未写任何分区）"
    return 1
  fi
  local pm; pm=$(device_shell_md5 "$TMP_ORIG")
  if [ "$pm" != "$BACKUP_MD5" ]; then
    bad "传后 md5 不一致: device=${pm:-?} host=$BACKUP_MD5（未写任何分区）"
    return 1
  fi
  ok "回滚源传后 md5 一致"

  show_root "cp $TMP_ORIG $CACHE_ORIG && chmod 644 $CACHE_ORIG"
  raw_log "$(root_run "cp $TMP_ORIG $CACHE_ORIG && chmod 644 $CACHE_ORIG")"
  local cm; cm=$(device_md5_any "$CACHE_ORIG")
  if [ "$cm" = "$BACKUP_MD5" ]; then
    ok "$CACHE_ORIG md5 校验通过: $cm"
  else
    bad "$CACHE_ORIG md5 不一致: device=${cm:-?} host=$BACKUP_MD5（未写任何分区）"
    return 1
  fi
  show_root "rm -f $TMP_ORIG"
  root_run "rm -f $TMP_ORIG" >/dev/null 2>&1 || true
  return 0
}

# ---------------------------------------------------------------------------
# 4. 写回 recovery 分区 + 回读校验
# ---------------------------------------------------------------------------
WRITE_CMD() {
  printf 'dd if=%s of=%s bs=%s && sync && blockdev --flushbufs %s && sync' \
    "$CACHE_ORIG" "$PART_SYMLINK" "$BS" "$PART_SYMLINK"
}
READBACK_CMD() {
  printf 'dd if=%s bs=%s count=%s 2>/dev/null | md5sum' "$PART_SYMLINK" "$BS" "$BACKUP_PAGES"
}

restore_partition() {
  step "写回 recovery 分区（唯一写操作）"
  assert_target_is_recovery
  show_root "$(WRITE_CMD)"
  info "设备 toybox dd 无 conv=fsync，落盘用 sync + blockdev --flushbufs"
  if [ "$EXECUTE" != "1" ]; then
    info "[DRY-RUN] 未执行写入；以上命令即 --execute 时会执行的确切内容"
    return 0
  fi
  WRITE_ATTEMPTED=1
  local out; out=$(root_run "$(WRITE_CMD)")
  raw_log "$out"
  local bytes; bytes=$(printf '%s' "$out" | grep -oE '^[0-9]+ bytes transferred' | head -n1 | awk '{print $1}')
  if ! printf '%s' "$out" | grep -qF '[+] ROOT: uid=0'; then
    bad "写入命令没有拿到 root（exploit 失败？）——状态不确定，按“部分写入”处理"
    return 1
  fi
  if [ "${bytes:-0}" != "$PART_SIZE" ]; then
    bad "dd 传输字节数异常: ${bytes:-?} != 期望 $PART_SIZE"
    return 1
  fi
  ok "dd 完成: $bytes B 已写回 $PART_SYMLINK 并 sync/flushbufs 落盘"
  return 0
}

verify_readback() {
  step "回读校验：是否恢复为原始备份"
  show_root "$(READBACK_CMD)"
  if [ "$EXECUTE" != "1" ]; then
    info "[DRY-RUN] 未执行回读（--execute 时与备份 md5 比对）"
    return 0
  fi
  local rb; rb=$(root_read "$(READBACK_CMD)" | extract_md5)
  if [ "$rb" = "$BACKUP_MD5" ]; then
    ok "回读 md5 == 备份 ($rb) —— recovery 分区已恢复为原始镜像"
    return 0
  fi
  bad "回读 md5 不一致: device=${rb:-?} backup=$BACKUP_MD5"
  return 1
}

verify_boot_untouched() {
  if [ "$QUICK" = "1" ] || [ -z "$BOOT_BACKUP_MD5" ] || [ "$EXECUTE" != "1" ]; then
    info "跳过 boot 分区复核（--quick / 无 boot 备份 / dry-run）"
    return 0
  fi
  step "复核：boot 分区未被改动"
  show_root "md5sum $BOOT_SYMLINK"
  local bmd5; bmd5=$(root_read "md5sum $BOOT_SYMLINK" | extract_md5)
  if [ "$bmd5" = "$BOOT_BACKUP_MD5" ]; then
    ok "boot 分区 md5 仍 == 备份（$bmd5）"
    return 0
  fi
  bad "boot 分区 md5 变了: device=${bmd5:-?} backup=$BOOT_BACKUP_MD5"
  return 1
}

print_ok() {
  step "完成"
  printf '\n%srecovery 分区已回滚为原始镜像并通过 md5 回读校验。%s\n' "$C_GRN" "$C_RST"
  printf '\n后续（二选一）：\n'
  printf '  * 继续用 Android 系统: adb -s %s shell reboot\n' "$ADB_SERIAL"
  printf '  * 进 recovery 验证:     adb -s %s shell reboot recovery\n' "$ADB_SERIAL"
  printf '\n设备 /cache/recovery-orig.img 保留（下次回滚可直接 --use-cache）。\n'
  printf '日志: %s\n' "$LOG_FILE"
}

print_fail_help() {
  printf '\n%s---------------- 状态不确定时怎么办 ----------------%s\n' "$C_RED" "$C_RST"
  printf '  * recovery 分区写坏了不会影响系统启动（boot 分区未动）：\n'
  printf '    长按电源键 10s 强制重启 → 正常进系统 → 再跑一次:\n'
  printf '      %s/recover-orig.sh --execute --yes\n' "$TOOLS_DIR"
  printf '  * 若 adb 还连着，先重跑本脚本（--execute）或直接用设备上回滚源：\n'
  printf "    adb -s %s shell '%s 0 \"dd if=%s of=%s bs=%s && sync && blockdev --flushbufs %s && sync\"'\n" \
    "$ADB_SERIAL" "$ROOT_BIN" "$CACHE_ORIG" "$PART_SYMLINK" "$BS" "$PART_SYMLINK"
  printf '  * 全程不要刷 boot/system/modem 分区。\n'
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
init_log "$@"

step "0. 配置与安全检查"
info "模式: $([ "$EXECUTE" = "1" ] && echo '--execute（会写 recovery 分区）' || echo 'DRY-RUN（默认，绝不写设备）')"
info "回滚源: $BACKUP_IMG"
info "分区: $PART_SYMLINK ($PART_DEV, $PART_SIZE B)"
assert_target_is_recovery
ok "目标分区断言通过：唯一允许写的是 recovery（$PART_DEV）"

if [ "$EXECUTE" = "1" ]; then
  printf '\n%s!! --execute：将用原始备份覆盖 recovery 分区 !!%s\n' "$C_RED" "$C_RST"
  printf '确认：\n  [ ] 电量 >= 40%%（会检查）\n  [ ] 手机没在 OTA/刷机中\n  [ ] 确实要回滚 recovery\n'
  if [ "$ASSUME_YES" != "1" ]; then
    if [ -t 0 ]; then
      printf '输入 RECOVER 继续（其他任意输入取消）: '
      read -r ans
      [ "$ans" = "RECOVER" ] || die "已取消，未写任何分区" 4
    else
      die "非交互环境需同时加 --yes；已取消，未写任何分区" 4
    fi
  else
    warn "--yes 已指定：跳过交互确认"
  fi
fi

check_backup
check_device
if [ "$PREFLIGHT_FAIL" -ne 0 ]; then
  printf '\n%s前置检查有 FAIL，已停止——没有写任何分区。%s\n' "$C_RED" "$C_RST"
  exit 1
fi

if ! stage_orig; then
  printf '\n%s回滚源 staging 失败，已停止——没有写任何分区。%s\n' "$C_RED" "$C_RST"
  exit 1
fi

if [ "$EXECUTE" != "1" ]; then
  step "DRY-RUN 计划（未执行任何写操作）"
  info "写入命令（--execute 时执行）:"
  info "  adb -s $ADB_SERIAL shell '$ROOT_BIN 0 \"$(WRITE_CMD)\"'"
  info "回读命令:"
  info "  adb -s $ADB_SERIAL shell '$ROOT_BIN 0 \"$(READBACK_CMD)\"'"
  printf '\n%sDRY-RUN 通过：回滚源与设备状态 OK，未写任何分区。%s\n' "$C_GRN" "$C_RST"
  printf '真正回滚: %s/recover-orig.sh --execute\n' "$TOOLS_DIR"
  printf '日志: %s\n' "$LOG_FILE"
  exit 0
fi

# 写失败时先判状态：只有确认「分区等于需要写回的目标（备份）」才算完成；否则重试，最多 3 次。
restore_ok=0
attempt=0
while [ "$attempt" -lt 3 ]; do
  attempt=$((attempt+1))
  if restore_partition; then restore_ok=1; break; fi
  local_cur=$(root_read "md5sum $PART_SYMLINK" | extract_md5)
  if [ -n "$local_cur" ] && [ "$local_cur" = "$BACKUP_MD5" ]; then
    ok "分区 md5 已 == 备份（写入实际已完成）"
    restore_ok=1; break
  fi
  if [ "$attempt" -lt 3 ]; then
    warn "回滚写入未成功（当前 md5 ${local_cur:-读失败}），2s 后重试第 $((attempt+1)) 次"
    sleep 2
  fi
done
if [ "$restore_ok" -ne 1 ]; then
  print_fail_help
  exit 3
fi
if ! verify_readback; then
  print_fail_help
  exit 3
fi
verify_boot_untouched || { print_fail_help; exit 3; }

print_ok
exit 0
