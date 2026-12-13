#!/system/bin/sh
# root: 把 recovery 日志复制到 /cache（ext4 未加密，可被 adb pull），并落地输出到 /cache
OUT=/cache/logdump
mkdir -p "$OUT"
chmod 755 /cache "$OUT"
for f in /cache/netrec.log /cache/netrec.status /cache/recovery/last_log /cache/recovery/last_log.gz /cache/recovery/last_kmsg /cache/recovery/last_kmsg.1 /cache/netrec-tftp.log /cache/netrec-cnss.log; do
  if [ -f "$f" ]; then
    cp -f "$f" "$OUT/$(basename "$f")" 2>&1 && echo "copied $f"
  else
    echo "missing $f"
  fi
done
chmod 644 "$OUT"/* 2>/dev/null
echo "=== dump dir ==="
ls -l "$OUT"
echo "=== netrec.status ==="
cat "$OUT/netrec.status" 2>/dev/null
echo "=== netrec.log tail 150 ==="
tail -150 "$OUT/netrec.log" 2>/dev/null
echo "=== last_log tail 80 ==="
tail -80 "$OUT/last_log" 2>/dev/null
echo "=== last_kmsg netrec/init hits ==="
grep -aiE 'netrec|init: |msm_subsys|pil|modem|firmware|mount' "$OUT/last_kmsg" 2>/dev/null | tail -80
echo DONE
