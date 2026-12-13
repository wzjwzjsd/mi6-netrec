#!/bin/bash
# 32 路并行 range 下载 TWRP sagit（支持断点续传/追加），完成后校验官方 sha256
set -u
OUT=$HOME/mi6-netrec/artifacts
D=$OUT/dl
mkdir -p "$D"
URL='https://dl.twrp.me/sagit/twrp-3.7.0_9-0-sagit.img'
UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36'
REF='https://dl.twrp.me/sagit/twrp-3.7.0_9-0-sagit.img.html'
SIZE=33452032
N=32
CHUNK=$(( (SIZE + N - 1) / N ))
cd "$D"
for i in $(seq 0 $((N-1))); do
  s=$((i*CHUNK)); e=$((s+CHUNK-1)); [ $e -ge $SIZE ] && e=$((SIZE-1))
  want=$((e-s+1))
  (
    f="part.$i"
    touch "$f"
    tries=0
    while :; do
      have=$(stat -c%s "$f" 2>/dev/null || echo 0)
      [ "$have" -ge "$want" ] && break
      tries=$((tries+1)); [ $tries -gt 200 ] && break
      start=$((s+have))
      curl -s -m 90 -A "$UA" -e "$REF" -r "$start-$e" "$URL" >> "$f" 2>/dev/null
      sleep 1
    done
  ) &
done
wait
echo "--- part sizes ---"
stat -c '%n %s' part.* | head -40
echo "--- concat ---"
cat $(for i in $(seq 0 $((N-1))); do echo "part.$i"; done) > twrp-3.7.0_9-0-sagit.img
ls -l twrp-3.7.0_9-0-sagit.img
sha256sum twrp-3.7.0_9-0-sagit.img
md5sum twrp-3.7.0_9-0-sagit.img
echo "want sha256 d9e0432688f2bc2d81783c51bb3567d0ed29834d62533878444a3c8e24ef60cc / md5 808d7a9d1d992460ca1079ec91738c32"
echo DONE
