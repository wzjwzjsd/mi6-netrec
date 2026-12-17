#!/usr/bin/env bash
# =============================================================================
# test-flash-recovery-parse.sh — 离线 fixture 单测：tools/flash-recovery.sh 的
# dd 输出字节数解析（P1-10：BSD "bytes transferred" / toybox "bytes (...) copied"
# / records out/in 兜底；以及无法解析/截断输出的行为）。
#
# 只 source tools/flash-recovery.sh 取 parse_dd_bytes 函数，不跑主流程、不碰设备。
#
# 用法：./tools/remote/test/test-flash-recovery-parse.sh
# 退出码：0 全过；1 有失败。
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$HERE/../../.." && pwd)"
FIX="$HERE/fixtures"

# shellcheck source=/dev/null
. "$ROOT_DIR/tools/flash-recovery.sh"

PASS=0; FAIL=0
t_parse_ok() { # $1=name $2=fixture $3=bs $4=expected
    local name="$1" file="$2" bs="$3" want="$4" got
    got="$(parse_dd_bytes "$(cat "$file")" "$bs" 2>/dev/null || true)"
    if [ "$got" = "$want" ]; then
        PASS=$((PASS + 1)); printf 'PASS  %s -> %s\n' "$name" "$got"
    else
        FAIL=$((FAIL + 1)); printf 'FAIL  %s -> 解析得到 "%s"，期望 "%s"\n' "$name" "$got" "$want"
    fi
}
t_parse_fail() { # $1=name $2=fixture $3=bs
    local name="$1" file="$2" bs="$3" got
    got="$(parse_dd_bytes "$(cat "$file")" "$bs" 2>/dev/null || true)"
    if [ -z "$got" ]; then
        PASS=$((PASS + 1)); printf 'PASS  %s -> 解析失败(期望)\n' "$name"
    else
        FAIL=$((FAIL + 1)); printf 'FAIL  %s -> 不应解析出 "%s"\n' "$name" "$got"
    fi
}

WANT=39747584   # 9704 * 4096（真实 flash 日志里的 staging 大小）
t_parse_ok "BSD/macOS  'N bytes transferred'" "$FIX/dd-output-bsd-transferred.txt" 4096 "$WANT"
t_parse_ok "toybox     'N bytes (…) copied'"   "$FIX/dd-output-toybox-copied.txt" 4096 "$WANT"
t_parse_ok "GNU        'N bytes copied'"       "$FIX/dd-output-gnu-copied.txt" 4096 "$WANT"
t_parse_ok "records out 兜底"                  "$FIX/dd-output-records-only.txt" 4096 "$WANT"
t_parse_ok "records in 兜底"                   "$FIX/dd-output-records-in-only.txt" 4096 "$WANT"
t_parse_ok "截断输出解析出实际字节数(会触发异常)" "$FIX/dd-output-truncated.txt" 4096 "999424"
t_parse_fail "无匹配输出"                      "$FIX/dd-output-no-match.txt" 4096

# 不同 bs 下 records 兜底必须跟随 bs（避免把 4096 写死）
got="$(parse_dd_bytes "$(printf '4+0 records out\n')" 512 2>/dev/null || true)"
if [ "$got" = "2048" ]; then
    PASS=$((PASS + 1)); printf 'PASS  records 兜底跟随 bs=512 -> %s\n' "$got"
else
    FAIL=$((FAIL + 1)); printf 'FAIL  records 兜底跟随 bs=512 -> "%s"\n' "$got"
fi

# adb 输出可能带 CRLF：解析前必须去掉 \r
got="$(parse_dd_bytes "$(printf '39747584 bytes (38 M) copied, 0.413 s, 96 MB/s\r\n')" 4096 2>/dev/null || true)"
if [ "$got" = "39747584" ]; then
    PASS=$((PASS + 1)); printf 'PASS  CRLF toybox 输出 -> %s\n' "$got"
else
    FAIL=$((FAIL + 1)); printf 'FAIL  CRLF toybox 输出 -> "%s"\n' "$got"
fi

TOTAL=$((PASS + FAIL))
printf '\nflash-recovery dd parse: %d/%d PASS\n' "$PASS" "$TOTAL"
[ "$FAIL" -eq 0 ] || exit 1
printf 'RESULT: OK\n'
