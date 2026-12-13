#!/bin/bash
# 32 路并行 range 下载 TWRP sagit 镜像（dl.twrp.me 单连接被限速），完成后校验官方 sha256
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
rm -f part.*
for i in $(seq 0 $((N-1))); do
  s=$((i*CHUNK)); e=$((s+CHUNK-1)); [ $e -ge $SIZE ] && e=$((SIZE-1))
  ( for try in 1 2 3 4 5; do
      curl -s -m 120 -A "$UA" -e "$REF" -r "$s-$e" -o "part.$i" "$URL" && \
      [ "$(stat -c%s "part.$i" 2>/dev/null)" -eq $((e-s+1)) ] && break
      sleep 2
    done ) &
done
wait
echo "chunks:"; ls -l part.* | wc -l
cat $(for i in $(seq 0 $((N-1))); do echo "part.$i"; done) > twrp-3.7.0_9-0-sagit.img
ls -l twrp-3.7.0_9-0-sagit.img
sha256sum twrp-3.7.0_9-0-sagit.img
echo "want sha256: d9e0432688f2bc2d81783c51bb3567d0ed29834d62533878444a3c8e24ef60cc"
echo "want md5:    808d7a9d1d992460ca1079ec91738c32"
md5sum twrp-3.7.0_9-0-sagit.img
echo DONE
