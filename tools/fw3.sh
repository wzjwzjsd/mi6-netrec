#!/system/bin/sh
# root: 收集 WLAN 固件（modem 分区 /firmware/image）到 /cache/fw 供 host 拉取
set -eu
OUT=/cache/fw
mkdir -p "$OUT"
chmod 755 /cache "$OUT" 2>/dev/null || true
echo "== firmware listing (wlan related) ==" > "$OUT/listing.txt"
ls -la /firmware/image 2>&1 | grep -iE 'wlan|bdwlan|mbn|bdf|qca' >> "$OUT/listing.txt" 2>&1 || true
echo "== all mbn/bin sizes ==" >> "$OUT/listing.txt"
du -a /firmware/image 2>/dev/null | grep -iE 'wlan|bdwlan|mbn' >> "$OUT/listing.txt" 2>&1 || true

copy() {
  src="/firmware/image/$1"
  if [ -f "$src" ]; then
    cp -f "$src" "$OUT/$1" 2>&1 || echo "copy $1 failed" >> "$OUT/listing.txt"
    chmod 644 "$OUT/$1" 2>/dev/null || true
    echo "copied $1 $(ls -l "$src" | awk '{print $5}')" >> "$OUT/listing.txt"
  else
    echo "missing $1" >> "$OUT/listing.txt"
  fi
}
copy wlanmdsp.mbn
copy bdwlan.bin
copy bdwlan.b04
copy bdwlan.b07
copy bdwlan.b09
copy bdwlan.b0a
copy bdwlan.b0b
copy bdwlan.102
copy bdwlan.104
copy bdwlan.105
copy bdwlan.106
copy bdwlan.108
chmod 644 /cache/fw/* "$OUT/listing.txt" 2>/dev/null || true
ls -la "$OUT"
echo "=== selinux enforce before restore: $(cat /sys/fs/selinux/enforce) ==="
