#!/system/bin/sh
# R6 需要的只读侦察：msm_subsys 状态、firmware_class 参数、pstore 早期日志、rfs 路径
echo "=== msm_subsys devices ==="
ls /sys/bus/msm_subsys/devices/ 2>&1
for d in /sys/bus/msm_subsys/devices/*/; do
  echo "-- $d"
  for f in "$d"*; do
    echo "  $(basename "$f")=$(cat "$f" 2>/dev/null)"
  done
done
echo "=== firmware_class params ==="
cat /sys/module/firmware_class/parameters/timeout 2>&1
cat /sys/module/firmware_class/parameters/path 2>&1
echo "=== pstore ==="
ls -l /sys/fs/pstore/ 2>&1
for f in /sys/fs/pstore/console-ramoops* /sys/fs/pstore/dmesg-ramoops*; do
  [ -f "$f" ] || continue
  echo "## $f  size=$(stat -c%s "$f" 2>/dev/null)"
  grep -aiE 'pil|mss|modem|subsys|msadp|ipc.router|firmware|mba|mpss' "$f" 2>/dev/null | head -100
done
echo "=== current dmesg ==="
dmesg 2>/dev/null | grep -iE 'msm_ipc_router|pil_boot|subsys|modem|mba|firmware' | head -80
echo "=== persist rfs shared ==="
ls -la /persist/rfs/shared/ 2>&1 | head -10
cat /persist/rfs/shared/server_info.txt 2>&1
echo "=== vendor rfs tree ==="
ls -la /vendor/rfs 2>&1 | head -5
ls -la /vendor/rfs/msm/mpss 2>&1 | head -10
ls -la /vendor/rfs/msm/mpss/readonly 2>&1 | head -5
echo "=== /firmware link targets ==="
ls -la /firmware /firmware/image 2>&1 | head -8
echo done
