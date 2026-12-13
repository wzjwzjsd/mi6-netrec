#!/system/bin/sh
# 以 root(context=u:r:kernel:s0) 执行：固件/模块/分区侦察
echo "=== id ==="
id
echo "=== mounts(firm|vendor|modem) ==="
mount | grep -iE 'firm|vendor|modem|dsp' 2>&1
echo "=== /system/vendor/firmware ==="
ls -la /system/vendor/firmware 2>&1 | head -40
echo "=== /system/etc/firmware ==="
ls -la /system/etc/firmware 2>&1 | head -40
echo "=== find fw files ==="
for d in /system/etc/firmware /system/vendor/firmware /vendor/firmware_mnt /firmware /firmware/image; do
  [ -e "$d" ] && echo "## $d exists"
done
find / -xdev \( -iname 'athwlan.bin' -o -iname 'bdwlan*' -o -iname 'epping*' -o -iname 'WCNSS*' -o -iname '*qcom_cfg*' -o -iname 'wlan_mac.bin' \) 2>/dev/null | head -60
echo "=== by-name part list (recovery/boot/firmware) ==="
ls -l /dev/block/bootdevice/by-name/ 2>/dev/null | grep -iE 'recovery|boot|firmware|modem|bluetooth|misc' 
echo "=== dmesg wlan ==="
dmesg 2>/dev/null | grep -iE 'wlan|wcnss|qca|cnss|ath' | head -50
echo "=== wpa_supplicant config ==="
ls -la /system/vendor/etc/wifi 2>&1 | head -30
cat /system/vendor/etc/wifi/wpa_supplicant.conf 2>&1 | head -40
echo "=== wifi fw via sysfs ==="
ls -la /sys/module/ 2>/dev/null | grep -iE 'wlan|qca|wcnss|cnss'
sed -n '1,120p' /proc/modules 2>/dev/null
echo "=== kernel config ==="
zcat /proc/config.gz 2>/dev/null | grep -iE 'CONFIG_MODULE_SIG|CONFIG_MODULES=|CONFIG_CFG80211=|CONFIG_WLAN=|CONFIG_QCACLD|CONFIG_WCNSS|CONFIG_ATH10K|CONFIG_WIL6210' | head -30
ls -la /system/lib/modules/ 2>&1
echo "=== done ==="
