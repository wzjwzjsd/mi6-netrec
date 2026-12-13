#!/usr/bin/env bash
# nura-test.sh — 自动化「刷 Nura recovery 镜像 → 重启进 recovery → 验证 ssh/adb 网络」测试循环
#
# 设计：
#   * 默认 dry-run（只检查镜像/设备/打印计划），--execute 才真刷；
#   * 只写 recovery 分区（复用 tools/flash-recovery.sh 的硬断言）；
#   * 刷完用 Android root 写 misc=boot-recovery + sysrq 硬重启，进 recovery；
#   * 轮询 192.168.2.240:22（sshd）/:5555（若镜像带 adb）与 ping；
#   * 成功 → ssh 进去 dump 状态 + /cache/nura-*.log，保存到 artifacts/nura-test-<ts>/；
#   * 失败（超时）→ 等 Android adb 回来（镜像自带失败自动回滚 Android），用 root 拉 /cache/nura-*.log；
#   * 全程日志落 artifacts/nura-test-<ts>/test.log。
#
# 用法：
#   ./tools/nura-test.sh                     # dry-run
#   ./tools/nura-test.sh --execute --yes     # 真刷 + 测试
#   ./tools/nura-test.sh --image artifacts/nura/netrec-nura.img --execute --yes
#
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ADB_HOST="${ADB_HOST:-192.168.2.100:5555}"     # Android 系统上的 adb
NURA_IP="${NURA_IP:-192.168.2.240}"
ADB_TCP_PORT="${ADB_TCP_PORT:-5555}"
SSH_PORT="${SSH_PORT:-22}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
SSH_USER="${SSH_USER:-root}"
IMAGE="${IMAGE:-$ROOT_DIR/artifacts/nura/netrec-nura.img}"
FLASH="$ROOT_DIR/tools/flash-recovery.sh"
EXECUTE=0; YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    --image) IMAGE="$2"; shift 2 ;;
    --execute) EXECUTE=1; shift ;;
    --yes) YES=1; shift ;;
    *) echo "unknown arg: $1"; exit 2 ;;
  esac
done
TS=$(date +%Y%m%d-%H%M%S)
OUT="$ROOT_DIR/artifacts/nura-test-$TS"; mkdir -p "$OUT"
LOG="$OUT/test.log"
say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG"; }

say "=== nura-test $TS ==="
[ -f "$IMAGE" ] || { say "FAIL image not found: $IMAGE"; exit 1; }
SZ=$(stat -c %s "$IMAGE"); MD5=$(md5sum "$IMAGE" | cut -d' ' -f1)
say "image: $IMAGE size=$SZ md5=$MD5"
[ "$SZ" -lt 67108864 ] || { say "FAIL image >= 64MiB (recovery 分区 67,108,864 B)"; exit 1; }
say "size OK (<64MiB)"
if [ "$EXECUTE" = "0" ]; then
  say "DRY-RUN：将执行 $FLASH --image $IMAGE --execute --yes"
  say "然后：root 写 misc=boot-recovery + sysrq 重启；轮询 $NURA_IP:$SSH_PORT / :$ADB_TCP_PORT"
  exit 0
fi
[ "$YES" = "1" ] || { say "需要 --yes 才真刷"; exit 2; }

# 1) 刷写（只写 recovery，脚本内部有断言 + md5 回读）
say "--- flash ---"
bash "$FLASH" --image "$IMAGE" --execute --yes 2>&1 | tee -a "$LOG" | tail -20
RC=${PIPESTATUS[0]}
[ "$RC" = "0" ] || { say "FAIL flash rc=$RC"; exit 3; }

# 2) 进 recovery：misc=boot-recovery + sysrq（Android root exploit）
say "--- boot recovery ---"
adb connect "$ADB_HOST" >/dev/null 2>&1
adb -s "$ADB_HOST" wait-for-device >/dev/null 2>&1
adb -s "$ADB_HOST" shell "cd /data/local/tmp && ./exploit1 0 'printf boot-recovery | dd of=/dev/block/bootdevice/by-name/misc bs=1 count=13 2>&1; sync; echo b > /proc/sysrq-trigger'" 2>&1 | tee -a "$LOG" | tail -3
sleep 25

# 3) 等 recovery 网络（ssh/adb）最多 5 分钟
say "--- waiting $NURA_IP ssh:$SSH_PORT / adb:$ADB_TCP_PORT (max 300s) ---"
OK=0
for i in $(seq 1 60); do
  if timeout 2 bash -c "</dev/tcp/$NURA_IP/$SSH_PORT" 2>/dev/null; then say "[t+$((i*5))s] ssh port OPEN"; OK=1; break; fi
  if timeout 2 bash -c "</dev/tcp/$NURA_IP/$ADB_TCP_PORT" 2>/dev/null; then say "[t+$((i*5))s] adb port OPEN"; OK=1; break; fi
  sleep 5
done
if [ "$OK" = "1" ]; then
  say "SUCCESS: recovery 网络起来了"
  adb connect "$NURA_IP:$ADB_TCP_PORT" >/dev/null 2>&1 || true
  adb devices 2>&1 | tee -a "$LOG" | tail -4
  ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
      -i "$SSH_KEY" -p "$SSH_PORT" "$SSH_USER@$NURA_IP" 'uname -a; ip addr; cat /cache/nura-netrec.log 2>/dev/null | tail -80; dmesg | tail -80' \
      >"$OUT/recovery-status.txt" 2>>"$LOG" && say "ssh dump -> $OUT/recovery-status.txt"
  exit 0
fi

# 4) 失败：等 Android 回来（镜像应自己清 misc 重启），再拉 /cache 日志
say "--- timeout: waiting Android back ($ADB_HOST) ---"
BACK=0
for i in $(seq 1 60); do
  if timeout 2 bash -c "</dev/tcp/${ADB_HOST%%:*}/${ADB_HOST##*:}" 2>/dev/null; then say "[t+$((i*5))s] Android adb back"; BACK=1; break; fi
  sleep 5
done
if [ "$BACK" = "1" ]; then
  adb connect "$ADB_HOST" >/dev/null 2>&1
  adb -s "$ADB_HOST" shell "cd /data/local/tmp && ./exploit1 0 'cat /cache/nura-netrec.log 2>/dev/null; echo ===DMESG===; cat /cache/nura-dmesg.log 2>/dev/null; echo ===LS===; ls -l /cache 2>/dev/null'" >"$OUT/cache-logs.txt" 2>>"$LOG"
  say "cache logs -> $OUT/cache-logs.txt"
  adb -s "$ADB_HOST" shell "cd /data/local/tmp && ./exploit1 0 'echo 1 > /sys/fs/selinux/enforce'" >/dev/null 2>&1 || true
else
  say "FAIL: Android 也没回来（recovery 可能卡死/黑屏）→ 需要人工长按电源 10-15s"
fi
exit 4
