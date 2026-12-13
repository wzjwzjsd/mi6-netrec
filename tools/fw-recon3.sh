#!/system/bin/sh
# 以 root 执行：WLAN 参数/固件加载链/用户态二进制采集，结束前恢复 SELinux enforcing
OUT=/cache/rec
mkdir -p "$OUT"
chmod 755 /cache "$OUT" 2>/dev/null

echo "=== wlan module params ==="
for f in /sys/module/wlan/parameters/*; do
  echo "-- $f"
  cat "$f" 2>&1 | head -3
done
echo "=== firmware_class path ==="
cat /sys/module/firmware_class/parameters/path 2>&1
echo "=== mounts ==="
mount | grep -iE 'firmware|vendor|system|persist'
echo "=== vendor/firmware paths ==="
ls -ld /vendor /vendor/firmware /vendor/firmware/wlan /vendor/firmware_mnt /system/vendor/firmware_mnt /firmware /firmware/image 2>&1
echo "=== /vendor/etc/wifi ==="
ls -la /vendor/etc/wifi 2>&1
echo "=== dmesg wlan/fw (300) ==="
dmesg | grep -iE 'icnss|cnss|wlfw|wlan|subsys|pil|firmware|bdf' | head -300
echo "=== ps cnss/wpa ==="
ps -A 2>/dev/null | grep -iE 'cnss|wpa_supplicant|wifi_hal|wificond'
echo "=== /proc/modules wlan ==="
cat /proc/modules | grep -i wlan
echo "=== /vendor/etc/init ==="
ls -la /vendor/etc/init 2>&1 | head -20
grep -rn 'fwpath\|firmware_class\|WCNSS_qcom_cfg\|wlanmdsp' /vendor/etc/init /system/vendor/etc/init 2>/dev/null | head -20
echo "=== copy binaries ==="
cp -f /system/vendor/bin/hw/wpa_supplicant "$OUT/" 2>&1
cp -f /system/bin/iw "$OUT/" 2>&1
cp -f /system/bin/wpa_cli "$OUT/" 2>&1
cp -f /system/vendor/etc/wifi/WCNSS_qcom_cfg.ini "$OUT/" 2>&1
chmod 644 "$OUT"/* 2>/dev/null
ls -la "$OUT"
echo "=== restore selinux ==="
echo 1 > /sys/fs/selinux/enforce
cat /sys/fs/selinux/enforce
echo "=== done ==="
