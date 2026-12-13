#!/usr/bin/env bash
# remote-probe.sh — 从主机 ssh 进「Nura recovery」收集一次完整状态快照
# 用法: ./tools/remote-probe.sh [ip] [port]
# 输出: artifacts/remote-probe-<ts>/{status.txt,dmesg.txt,lsmod.txt,net.txt,logs.txt,remoteproc.txt}
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IP="${1:-192.168.2.240}"
PORT="${2:-22}"
KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
USER="${SSH_USER:-root}"
TS=$(date +%Y%m%d-%H%M%S)
OUT="$ROOT_DIR/artifacts/remote-probe-$TS"; mkdir -p "$OUT"
SSH=(ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
     -o ConnectTimeout=8 -i "$KEY" -p "$PORT" "$USER@$IP")
echo "=== remote-probe $TS -> $OUT ==="
"${SSH[@]}" 'uname -a; echo; cat /proc/cmdline; echo; cat /proc/uptime; echo; id' >"$OUT/status.txt" 2>&1 || { echo "ssh FAILED"; exit 1; }
"${SSH[@]}" 'dmesg' >"$OUT/dmesg.txt" 2>&1
"${SSH[@]}" 'lsmod; echo ---; cat /proc/modules | head -40' >"$OUT/lsmod.txt" 2>&1
"${SSH[@]}" 'ip addr; echo ---; ip route; echo ---; cat /proc/net/dev' >"$OUT/net.txt" 2>&1
"${SSH[@]}" 'cat /cache/nura-netrec.log 2>/dev/null; echo ===DMESGLOG===; cat /cache/nura-dmesg.log 2>/dev/null' >"$OUT/logs.txt" 2>&1
"${SSH[@]}" 'for d in /sys/class/remoteproc/*; do echo "== $d"; cat $d/name $d/state $d/firmware 2>/dev/null; done; echo; ls -l /sys/class/net; echo; cat /sys/kernel/debug/remoteproc/*/name 2>/dev/null' >"$OUT/remoteproc.txt" 2>&1
echo "--- summary ---"
grep -E 'Linux version|Machine model' "$OUT/status.txt" | head -3
grep -iE 'wlan|ath10k|icnss|qmi|wlfw|remoteproc|modem|qrtr|rproc' "$OUT/dmesg.txt" | tail -25
echo "--- net ---"; grep -E 'inet |state UP|wlan|eth' "$OUT/net.txt" | head -15
echo "files: $OUT"
