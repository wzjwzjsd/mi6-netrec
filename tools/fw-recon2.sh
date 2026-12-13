#!/system/bin/sh
# 以 root 执行：固件/分区/WLAN 栈深度侦察，输出到 stdout
echo "=== id ==="; id
echo "=== paths ==="
ls -lad /firmware /firmware/image /vendor/firmware_mnt 2>&1
readlink -f /firmware 2>&1
readlink -f /vendor/firmware_mnt 2>&1
echo "=== /firmware/image ==="
ls -la /firmware/image 2>&1 | head -80
echo "=== wlan fw dirs ==="
ls -la /firmware/image/wlan 2>&1 | head -60
ls -la /firmware/image/wlan/qca_cld 2>&1 | head -40
echo "=== find fw ==="
find /firmware -maxdepth 5 \( -iname '*wlan*' -o -iname 'athwlan*' -o -iname 'bdwlan*' -o -iname 'epping*' -o -iname '*.b0*' \) 2>/dev/null | head -80
echo "=== sizes wlan ==="
du -a /firmware 2>/dev/null | grep -iE 'wlan|ath|bdw' | head -40
echo "=== by-name full ==="
ls -l /dev/block/bootdevice/by-name/
echo "=== mounts ==="
mount | grep -iE 'firmware|vendor|persist|modem'
echo "=== dmesg wlan fw ==="
dmesg | grep -iE 'icnss|wcn3990|wcnss|wlan.*(version|firmware|fw)|qca_cld|athwlan|hif_snoc' | head -100
echo "=== sys module wlan ==="
ls -la /sys/module/wlan/parameters/ 2>&1 | head
for f in /sys/module/wlan/parameters/*; do echo "-- $f"; cat "$f" 2>&1 | head -3; done
echo "=== wifi etc dir ==="
ls -la /system/vendor/etc/wifi/ 2>&1
echo "=== WCNSS cfg head ==="
head -50 /system/vendor/etc/wifi/WCNSS_qcom_cfg.ini 2>&1
echo "=== wpa conf ==="
for f in /system/vendor/etc/wifi/wpa_supplicant.conf /system/vendor/etc/wifi/wpa_supplicant_overlay.conf; do echo "-- $f"; cat "$f" 2>&1; done
echo "=== wlan props ==="
getprop | grep -iE 'wlan|wifi|icnss' | head -40
echo "=== cmdline ==="
cat /proc/cmdline
echo "=== recovery/boot/firmware part sizes ==="
cat /proc/partitions | grep -E 'sda15|sde40|sde32|sde41' 
echo "=== ls /dev/block/bootdevice/by-name | wc ==="
ls /dev/block/bootdevice/by-name/ | wc -l
echo "=== done ==="
